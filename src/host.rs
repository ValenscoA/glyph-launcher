use std::env;
use std::path::PathBuf;
use std::process::ExitCode;
use std::sync::Arc;

use anyhow::{anyhow, Context as _, Result};
use rune::termcolor::{ColorChoice, StandardStream};
use rune::{Diagnostics, Source, Sources, Vm};
use tracing_subscriber::EnvFilter;

use crate::native::{self, platform};

pub async fn run_cli() -> ExitCode {
    init_tracing();
    match run().await {
        Ok(code) => ExitCode::from((code & 0xff) as u8),
        Err(error) => {
            eprintln!("error: {error:#}");
            ExitCode::FAILURE
        }
    }
}

async fn run() -> Result<i64> {
    let (rune_dir, args) = parse_host_args()?;
    let entrypoint = rune_dir.join("main.rn");
    let source = Source::from_path(&entrypoint)
        .with_context(|| format!("reading Rune entrypoint {}", entrypoint.display()))?;

    let mut context = rune_modules::default_context().context("building Rune context")?;
    native::install_all(&mut context).context("installing Glyph native modules")?;

    let mut sources = Sources::new();
    sources.insert(source)?;

    let mut diagnostics = Diagnostics::new();
    let build = rune::prepare(&mut sources)
        .with_context(&context)
        .with_diagnostics(&mut diagnostics)
        .build();

    if !diagnostics.is_empty() {
        let mut writer = StandardStream::stderr(ColorChoice::Auto);
        diagnostics.emit(&mut writer, &sources)?;
    }

    let unit = build.map_err(|error| anyhow!("compiling Rune launcher failed: {error}"))?;
    let runtime = Arc::new(context.runtime()?);
    let vm = Vm::new(runtime, Arc::new(unit));

    let host = HostInfo::detect();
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
    let filter = env::var("GLYPH_LOG")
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

struct HostInfo {
    data_dir: String,
    launcher_version: String,
    launcher_name: String,
    mc_os: String,
    mc_arch: String,
    os_version: String,
}

impl HostInfo {
    fn detect() -> Self {
        Self {
            data_dir: default_data_dir().to_string_lossy().into_owned(),
            launcher_version: env!("CARGO_PKG_VERSION").to_string(),
            launcher_name: "Glyph".to_string(),
            mc_os: platform::normalize_mc_os(env::consts::OS),
            mc_arch: platform::normalize_mc_arch(env::consts::ARCH),
            os_version: platform::detect_os_version(),
        }
    }
}

fn parse_host_args() -> Result<(PathBuf, Vec<String>)> {
    let mut rune_dir = env::var_os("GLYPH_RUNE_DIR").map(PathBuf::from);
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

    let rune_dir = match rune_dir {
        Some(path) => path,
        None => locate_rune_dir()?,
    };
    Ok((rune_dir, forwarded))
}

fn locate_rune_dir() -> Result<PathBuf> {
    let mut candidates = Vec::new();

    if let Ok(exe) = env::current_exe() {
        if let Some(dir) = exe.parent() {
            candidates.push(dir.join("rune"));
            candidates.push(dir.join("../share/glyph/rune"));
            candidates.push(dir.join("../rune"));
            candidates.push(dir.join("../../rune"));
        }
    }
    // Development builds may run from target/{debug,release}; the executable-relative
    // candidate above covers that layout. Only retain the manifest path for debug builds,
    // where trusting the build directory is acceptable and useful for cargo run/test.
    #[cfg(debug_assertions)]
    candidates.push(std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("rune"));

    for candidate in &candidates {
        if candidate.join("main.rn").is_file() {
            return Ok(candidate.clone());
        }
    }

    let searched = candidates
        .iter()
        .map(|path| path.display().to_string())
        .collect::<Vec<_>>()
        .join(", ");
    Err(anyhow!(
        "could not locate rune/main.rn (set GLYPH_RUNE_DIR or pass --rune-dir; searched: {searched})"
    ))
}

fn default_data_dir() -> PathBuf {
    if let Some(value) = env::var_os("GLYPH_DATA_DIR") {
        if !value.is_empty() {
            return PathBuf::from(value);
        }
    }

    if cfg!(target_os = "windows") {
        if let Some(appdata) = env::var_os("APPDATA") {
            return PathBuf::from(appdata).join("Glyph");
        }
        if let Some(home) = env::var_os("USERPROFILE") {
            return PathBuf::from(home).join("AppData/Roaming/Glyph");
        }
    } else if cfg!(target_os = "macos") {
        if let Some(home) = env::var_os("HOME") {
            return PathBuf::from(home).join("Library/Application Support/Glyph");
        }
    } else {
        if let Some(xdg) = env::var_os("XDG_DATA_HOME") {
            if !xdg.is_empty() {
                return PathBuf::from(xdg).join("glyph");
            }
        }
        if let Some(home) = env::var_os("HOME") {
            return PathBuf::from(home).join(".local/share/glyph");
        }
    }

    env::current_dir()
        .unwrap_or_else(|_| PathBuf::from("."))
        .join("glyph-data")
}
