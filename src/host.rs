use std::env;
use std::path::PathBuf;
use std::process::ExitCode;
use std::sync::Arc;

use anyhow::{anyhow, Context as _, Result};
use rune::runtime::RuntimeContext;
use rune::termcolor::{ColorChoice, StandardStream};
use rune::{Diagnostics, Source, Sources, Unit, Vm};
use tracing_subscriber::EnvFilter;

use crate::native::{self, platform};

mod embedded_rune {
    include!(concat!(env!("OUT_DIR"), "/rune_embedded.rs"));
}

pub(crate) const EMBEDDED_MAIN: &str = "main.rn";

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum RuneSource {
    Embedded,
    Directory(PathBuf),
}

pub fn run_cli() -> ExitCode {
    init_tracing();
    let (rune_source, args) = match parse_host_args() {
        Ok(value) => value,
        Err(error) => {
            eprintln!("error: {error:#}");
            return ExitCode::FAILURE;
        }
    };
    if let Some(gui) = gui_invocation(&args) {
        return match gui {
            Ok(data_dir_override) => {
                let host = match HostInfo::detect(data_dir_override) {
                    Ok(host) => host,
                    Err(error) => {
                        eprintln!("error: {error:#}");
                        return ExitCode::FAILURE;
                    }
                };
                match crate::gui::run_gui(rune_source, host) {
                    Ok(()) => ExitCode::SUCCESS,
                    Err(error) => {
                        eprintln!("error: {error:#}");
                        ExitCode::FAILURE
                    }
                }
            }
            Err(error) => {
                eprintln!("error: {error:#}");
                ExitCode::FAILURE
            }
        };
    }
    let runtime = match tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
    {
        Ok(runtime) => runtime,
        Err(error) => {
            eprintln!("error: failed to create async runtime: {error}");
            return ExitCode::FAILURE;
        }
    };
    match runtime.block_on(run_rune_cli(rune_source, args)) {
        Ok(code) => ExitCode::from((code & 0xff) as u8),
        Err(error) => {
            eprintln!("error: {error:#}");
            ExitCode::FAILURE
        }
    }
}

fn gui_invocation(args: &[String]) -> Option<Result<Option<PathBuf>>> {
    let mut data_dir = None;
    let mut is_gui = false;
    let mut index = 0;
    while index < args.len() {
        let arg = &args[index];
        if arg == "--data-dir" {
            index += 1;
            if index >= args.len() {
                if is_gui {
                    return Some(Err(anyhow!("--data-dir requires a directory path")));
                }
                return None;
            }
            data_dir = Some(PathBuf::from(&args[index]));
            index += 1;
            continue;
        }
        if let Some(value) = arg.strip_prefix("--data-dir=") {
            data_dir = Some(PathBuf::from(value));
            index += 1;
            continue;
        }
        if arg == "gui" || arg == "--gui" {
            if is_gui {
                return Some(Err(anyhow!("gui command specified more than once")));
            }
            is_gui = true;
            index += 1;
            continue;
        }
        if is_gui {
            return Some(Err(anyhow!("unknown GUI argument '{arg}'")));
        }
        return None;
    }
    if is_gui {
        Some(Ok(data_dir))
    } else {
        None
    }
}

struct EmbeddedRuneLoader;

impl rune::compile::SourceLoader for EmbeddedRuneLoader {
    fn load(
        &mut self,
        _root: &rune::alloc::path::Path,
        item: &rune::Item,
        span: &dyn rune::ast::Spanned,
    ) -> Result<Source, rune::compile::Error> {
        let mut parts = Vec::new();
        for component in item {
            match component {
                rune::item::ComponentRef::Str(value) => parts.push(value.to_string()),
                _ => {
                    return Err(rune::compile::Error::msg(
                        span,
                        "embedded Rune modules support named path components only",
                    ))
                }
            }
        }
        let joined = parts.join("/");
        let candidates = [format!("{joined}.rn"), format!("{joined}/mod.rn")];
        for candidate in candidates {
            if let Some((_, contents)) = embedded_rune::RUNE_SOURCES
                .iter()
                .find(|(key, _)| *key == candidate)
            {
                return Source::with_path(
                    format!("rune/{candidate}"),
                    *contents,
                    candidate.clone(),
                )
                .map_err(|error| {
                    rune::compile::Error::msg(
                        span,
                        format!("loading embedded Rune source '{}': {error}", candidate),
                    )
                });
            }
        }
        Err(rune::compile::Error::msg(
            span,
            format!("embedded Rune module not found: {joined}"),
        ))
    }
}

fn compile_sources(
    source: Source,
    mut source_loader: Option<&mut dyn rune::compile::SourceLoader>,
) -> Result<(Arc<RuntimeContext>, Arc<Unit>)> {
    let mut context = rune_modules::default_context().context("building Rune context")?;
    native::install_all(&mut context).context("installing SigilNest native modules")?;

    let mut sources = Sources::new();
    sources.insert(source)?;

    let mut diagnostics = Diagnostics::new();
    let mut prepared = rune::prepare(&mut sources)
        .with_context(&context)
        .with_diagnostics(&mut diagnostics);
    if let Some(loader) = source_loader.take() {
        prepared = prepared.with_source_loader(loader);
    }
    let build = prepared.build();

    if !diagnostics.is_empty() {
        let mut writer = StandardStream::stderr(ColorChoice::Auto);
        diagnostics.emit(&mut writer, &sources)?;
    }

    let unit = build.map_err(|error| anyhow!("compiling Rune launcher failed: {error}"))?;
    let runtime = Arc::new(context.runtime()?);
    Ok((runtime, Arc::new(unit)))
}

pub(crate) fn compile_launcher(
    rune_source: &RuneSource,
) -> Result<(Arc<RuntimeContext>, Arc<Unit>)> {
    match rune_source {
        RuneSource::Embedded => {
            let contents = embedded_rune::RUNE_SOURCES
                .iter()
                .find(|(key, _)| *key == EMBEDDED_MAIN)
                .map(|(_, contents)| *contents)
                .ok_or_else(|| anyhow!("embedded Rune entrypoint is missing"))?;
            let source = Source::with_path("rune/main.rn", contents, EMBEDDED_MAIN)
                .map_err(|error| anyhow!("preparing embedded Rune entrypoint: {error}"))?;
            let mut loader = EmbeddedRuneLoader;
            compile_sources(source, Some(&mut loader))
        }
        RuneSource::Directory(rune_dir) => {
            let entrypoint = rune_dir.join("main.rn");
            let source = Source::from_path(&entrypoint)
                .with_context(|| format!("reading Rune entrypoint {}", entrypoint.display()))?;
            compile_sources(source, None)
        }
    }
}

async fn run_rune_cli(rune_source: RuneSource, args: Vec<String>) -> Result<i64> {
    let (runtime, unit) = compile_launcher(&rune_source)?;
    let vm = Vm::new(runtime, unit);

    let explicit_data_dir = args
        .iter()
        .any(|arg| arg == "--data-dir" || arg.starts_with("--data-dir="));
    let host = if explicit_data_dir {
        // Rune owns --data-dir parsing; host only avoids auto-migration for an
        // explicit CLI override.
        HostInfo::from_data_dir(crate::migration::default_new_data_dir())
    } else {
        HostInfo::detect(None)?
    };
    let execution = vm
        .send_execute(
            ["main"],
            (
                args,
                host.data_dir,
                host.launcher_version,
                host.launcher_name,
                host.mc_os,
                host.mc_arch,
                host.os_version,
            ),
        )
        .map_err(|error| anyhow!("starting Rune main failed: {error}"))?;

    let value = execution
        .async_complete()
        .await
        .into_result()
        .map_err(|error| anyhow!("Rune execution failed: {error}"))?;
    let code: i64 = rune::from_value(value).context("Rune main must return an exit code")?;
    Ok(code)
}

fn init_tracing() {
    let filter = env::var("SIGILNEST_LOG")
        .or_else(|_| env::var("GLYPH_LOG"))
        .ok()
        .and_then(|value| EnvFilter::try_new(value).ok())
        .or_else(|| EnvFilter::try_from_default_env().ok())
        .unwrap_or_else(|| EnvFilter::new("info"));

    let _ = tracing_subscriber::fmt()
        .with_env_filter(filter)
        .with_writer(std::io::stderr)
        .with_target(false)
        .with_ansi(false)
        .try_init();
}

pub(crate) struct HostInfo {
    pub(crate) data_dir: String,
    pub(crate) launcher_version: String,
    pub(crate) launcher_name: String,
    pub(crate) mc_os: String,
    pub(crate) mc_arch: String,
    pub(crate) os_version: String,
}

impl HostInfo {
    pub(crate) fn detect(data_dir_override: Option<PathBuf>) -> Result<Self> {
        let data_dir = match data_dir_override {
            Some(path) => path,
            None => crate::migration::resolve_default_data_dir()?,
        };
        Ok(Self::from_data_dir(data_dir))
    }

    pub(crate) fn from_data_dir(data_dir: PathBuf) -> Self {
        Self {
            data_dir: data_dir.to_string_lossy().into_owned(),
            launcher_version: env!("CARGO_PKG_VERSION").to_string(),
            launcher_name: "SigilNest".to_string(),
            mc_os: platform::normalize_mc_os(env::consts::OS),
            mc_arch: platform::normalize_mc_arch(env::consts::ARCH),
            os_version: platform::detect_os_version(),
        }
    }
}

fn parse_host_args() -> Result<(RuneSource, Vec<String>)> {
    let mut rune_dir = env::var_os("SIGILNEST_RUNE_DIR")
        .or_else(|| env::var_os("GLYPH_RUNE_DIR"))
        .filter(|value| !value.is_empty())
        .map(PathBuf::from);
    let mut forwarded = Vec::new();
    let mut iter = env::args().skip(1);

    while let Some(arg) = iter.next() {
        if arg == "--rune-dir" {
            let value = iter
                .next()
                .ok_or_else(|| anyhow!("--rune-dir requires a directory path"))?;
            rune_dir = Some(PathBuf::from(value));
        } else if let Some(value) = arg.strip_prefix("--rune-dir=") {
            rune_dir = Some(PathBuf::from(value));
        } else {
            forwarded.push(arg);
        }
    }

    let rune_source = match rune_dir {
        Some(path) => {
            if !path.join("main.rn").is_file() {
                return Err(anyhow!(
                    "Rune override directory does not contain main.rn: {}",
                    path.display()
                ));
            }
            RuneSource::Directory(path)
        }
        None => RuneSource::Embedded,
    };
    Ok((rune_source, forwarded))
}
