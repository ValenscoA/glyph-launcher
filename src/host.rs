use std::env;
use std::fs;
use std::io::{self, IsTerminal, Write as _};
use std::path::{Path, PathBuf};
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
const PORTABLE_MARKER: &str = "portable.marker";
const PORTABLE_MARKER_MAGIC: &str = "sigilnest-portable-v1";
const MAX_PORTABLE_MARKER_BYTES: u64 = 4096;

#[derive(Clone, Debug)]
pub(crate) struct LaunchPaths {
    pub(crate) data_dir: PathBuf,
    pub(crate) native_frame: bool,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum RuneSource {
    Embedded,
    Directory(PathBuf),
}

pub fn run_cli() -> ExitCode {
    init_tracing();
    let raw_args: Vec<String> = env::args().skip(1).collect();
    let (rune_source, args, cli_native_frame) = match parse_host_args(&raw_args) {
        Ok(value) => value,
        Err(error) => {
            eprintln!("error: {error:#}");
            return ExitCode::FAILURE;
        }
    };
    if let Some(gui) = gui_invocation(&args, cli_native_frame) {
        return finish_gui_launch(rune_source, gui);
    }
    if cfg!(target_os = "macos") && bundle_gui_launch(&raw_args) {
        return finish_gui_launch(rune_source, resolve_launch_paths(&args, cli_native_frame));
    }
    let launch_paths = match resolve_launch_paths(&args, cli_native_frame) {
        Ok(paths) => paths,
        Err(error) => {
            eprintln!("error: {error:#}");
            return ExitCode::FAILURE;
        }
    };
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
    match runtime.block_on(run_rune_cli(rune_source, args, launch_paths)) {
        Ok(code) => ExitCode::from((code & 0xff) as u8),
        Err(error) => {
            eprintln!("error: {error:#}");
            ExitCode::FAILURE
        }
    }
}

/// Entry point for the Windows GUI-subsystem binary. It accepts only GUI
/// options (and no console-only commands) and shows startup errors in a
/// native message box on Windows instead of silently disappearing.
pub fn run_gui_entry() -> ExitCode {
    init_tracing();
    let result = (|| -> Result<()> {
        let raw_args: Vec<String> = env::args().skip(1).collect();
        let (rune_source, args, cli_native_frame) = parse_host_args(&raw_args)?;
        let paths = parse_gui_args(&args, cli_native_frame)?;
        let host = HostInfo::from_launch_paths(paths);
        crate::gui::run_gui(rune_source, host)
    })();
    match result {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            let message = format!("{error:#}");
            crate::native::platform::show_gui_error("SigilNest", &message);
            ExitCode::FAILURE
        }
    }
}

fn finish_gui_launch(rune_source: RuneSource, paths: Result<LaunchPaths>) -> ExitCode {
    match paths.and_then(|paths| {
        let host = HostInfo::from_launch_paths(paths);
        crate::gui::run_gui(rune_source, host)
    }) {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("error: {error:#}");
            ExitCode::FAILURE
        }
    }
}

/// Returns true when a macOS `.app` bundle executable was opened implicitly
/// (Finder/LaunchServices or a non-interactive caller) without CLI intent.
/// Explicit `gui`/`--gui` is handled before this classification.
fn is_bundle_gui_launch(exe: &Path, args: &[String], stdin_is_tty: bool) -> bool {
    if crate::native::macos::app_bundle_root_for_exe(exe).is_none() {
        return false;
    }
    if args.is_empty() {
        return !stdin_is_tty;
    }
    is_host_gui_args(args)
}

fn bundle_gui_launch(args: &[String]) -> bool {
    let Ok(exe) = env::current_exe() else {
        return false;
    };
    let exe = fs::canonicalize(&exe).unwrap_or(exe);
    is_bundle_gui_launch(&exe, args, io::stdin().is_terminal())
}

fn is_host_gui_args(args: &[String]) -> bool {
    let mut index = 0;
    while index < args.len() {
        let arg = &args[index];
        if arg == "--data-dir" || arg == "--rune-dir" {
            if index + 1 >= args.len() {
                return false;
            }
            index += 2;
            continue;
        }
        if arg.starts_with("--data-dir=")
            || arg.starts_with("--rune-dir=")
            || arg == "--portable"
            || arg == "--native-frame"
        {
            index += 1;
            continue;
        }
        return false;
    }
    true
}

fn gui_invocation(args: &[String], cli_native_frame: bool) -> Option<Result<LaunchPaths>> {
    let mut saw_gui = false;
    let mut index = 0;
    while index < args.len() {
        let arg = &args[index];
        if arg == "--data-dir" {
            index += 1;
            if index >= args.len() {
                if saw_gui {
                    return Some(Err(anyhow!("--data-dir requires a directory path")));
                }
                return None;
            }
            index += 1;
            continue;
        }
        if arg.starts_with("--data-dir=") || arg == "--portable" {
            index += 1;
            continue;
        }
        if arg == "gui" || arg == "--gui" {
            if saw_gui {
                return Some(Err(anyhow!("gui command specified more than once")));
            }
            saw_gui = true;
            index += 1;
            continue;
        }
        if saw_gui {
            return Some(Err(anyhow!("unknown GUI argument '{arg}'")));
        }
        return None;
    }
    if saw_gui {
        Some(resolve_launch_paths(args, cli_native_frame))
    } else {
        None
    }
}

fn is_gui_only_args(args: &[String]) -> bool {
    let mut index = 0;
    while index < args.len() {
        let arg = &args[index];
        if arg == "--data-dir" {
            index += 2;
            continue;
        }
        if arg.starts_with("--data-dir=") || arg == "--portable" || arg == "--gui" || arg == "gui" {
            index += 1;
            continue;
        }
        return false;
    }
    index >= args.len()
}

fn parse_gui_args(args: &[String], cli_native_frame: bool) -> Result<LaunchPaths> {
    if !is_gui_only_args(args) {
        return Err(anyhow!(
            "sigilnest-gui.exe accepts only --data-dir <path>, --portable, and --gui"
        ));
    }
    resolve_launch_paths(args, cli_native_frame)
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

async fn run_rune_cli(
    rune_source: RuneSource,
    args: Vec<String>,
    launch_paths: LaunchPaths,
) -> Result<i64> {
    let (runtime, unit) = compile_launcher(&rune_source)?;
    let vm = Vm::new(runtime, unit);

    let host = HostInfo::from_launch_paths(launch_paths);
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
    pub(crate) native_frame: bool,
}

impl HostInfo {
    #[cfg(test)]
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
            launcher_version: option_env!("SIGILNEST_LAUNCHER_VERSION")
                .unwrap_or(env!("CARGO_PKG_VERSION"))
                .to_string(),
            launcher_name: "SigilNest".to_string(),
            mc_os: platform::normalize_mc_os(env::consts::OS),
            mc_arch: platform::normalize_mc_arch(env::consts::ARCH),
            os_version: platform::detect_os_version(),
            native_frame: false,
        }
    }

    pub(crate) fn from_launch_paths(paths: LaunchPaths) -> Self {
        let mut host = Self::from_data_dir(paths.data_dir);
        host.native_frame = paths.native_frame;
        host
    }
}

fn parse_host_args(raw_args: &[String]) -> Result<(RuneSource, Vec<String>, bool)> {
    let mut rune_dir = env::var_os("SIGILNEST_RUNE_DIR")
        .or_else(|| env::var_os("GLYPH_RUNE_DIR"))
        .filter(|value| !value.is_empty())
        .map(PathBuf::from);
    let mut forwarded = Vec::new();
    let mut native_frame = false;
    let mut iter = raw_args.iter();

    while let Some(arg) = iter.next() {
        if arg == "--rune-dir" {
            let value = iter
                .next()
                .ok_or_else(|| anyhow!("--rune-dir requires a directory path"))?;
            rune_dir = Some(PathBuf::from(value));
        } else if let Some(value) = arg.strip_prefix("--rune-dir=") {
            rune_dir = Some(PathBuf::from(value));
        } else if arg == "--native-frame" {
            native_frame = true;
        } else {
            forwarded.push(arg.clone());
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
    Ok((rune_source, forwarded, native_frame))
}

fn data_dir_from_args(args: &[String]) -> Result<Option<PathBuf>> {
    let mut data_dir = None;
    let mut index = 0;
    while index < args.len() {
        let arg = &args[index];
        if arg == "--data-dir" {
            index += 1;
            let value = args
                .get(index)
                .ok_or_else(|| anyhow!("--data-dir requires a directory path"))?;
            if value.is_empty() {
                return Err(anyhow!("--data-dir requires a non-empty directory path"));
            }
            data_dir = Some(PathBuf::from(value));
        } else if let Some(value) = arg.strip_prefix("--data-dir=") {
            if value.is_empty() {
                return Err(anyhow!("--data-dir requires a non-empty directory path"));
            }
            data_dir = Some(PathBuf::from(value));
        }
        index += 1;
    }
    Ok(data_dir)
}

fn has_flag(args: &[String], flag: &str) -> bool {
    args.iter().any(|arg| arg == flag)
}

fn env_data_dir() -> Option<PathBuf> {
    ["SIGILNEST_DATA_DIR", "GLYPH_DATA_DIR"]
        .into_iter()
        .find_map(|name| {
            env::var_os(name)
                .filter(|value| !value.is_empty())
                .map(PathBuf::from)
        })
}

fn parse_env_bool(value: &str) -> Option<bool> {
    match value.trim().to_ascii_lowercase().as_str() {
        "1" | "true" | "yes" | "on" => Some(true),
        "0" | "false" | "no" | "off" => Some(false),
        _ => None,
    }
}

fn resolve_native_frame(
    cli_native_frame: bool,
    is_macos: bool,
    sigilnest_value: Option<&str>,
    glyph_value: Option<&str>,
) -> bool {
    if cli_native_frame {
        return true;
    }
    match sigilnest_value
        .and_then(parse_env_bool)
        .or_else(|| glyph_value.and_then(parse_env_bool))
    {
        Some(value) => value,
        None => is_macos,
    }
}

fn executable_directory() -> Result<PathBuf> {
    let exe = env::current_exe().context("resolving current executable path")?;
    let exe = fs::canonicalize(&exe).unwrap_or(exe);
    exe.parent()
        .map(Path::to_path_buf)
        .ok_or_else(|| anyhow!("current executable has no parent directory"))
}

fn portable_marker_root() -> Result<Option<PathBuf>> {
    let root = executable_directory()?;
    let marker = root.join(PORTABLE_MARKER);
    let metadata = match fs::symlink_metadata(&marker) {
        Ok(metadata) => metadata,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(error) => {
            return Err(anyhow!(
                "cannot inspect portable marker '{}': {error}",
                marker.display()
            ))
        }
    };
    if metadata.file_type().is_symlink() || !metadata.file_type().is_file() {
        return Err(anyhow!(
            "invalid portable marker '{}': must be a regular file",
            marker.display()
        ));
    }
    if metadata.len() > MAX_PORTABLE_MARKER_BYTES {
        return Err(anyhow!(
            "invalid portable marker '{}': file is too large",
            marker.display()
        ));
    }
    let text = fs::read_to_string(&marker).map_err(|error| {
        anyhow!(
            "cannot read portable marker '{}': {error}",
            marker.display()
        )
    })?;
    let lines: Vec<&str> = text
        .lines()
        .map(str::trim)
        .filter(|line| !line.is_empty())
        .collect();
    if lines != [PORTABLE_MARKER_MAGIC] {
        return Err(anyhow!(
            "invalid portable marker '{}': expected a single line '{PORTABLE_MARKER_MAGIC}'",
            marker.display()
        ));
    }
    Ok(Some(root))
}

fn validate_portable_data_dir(data_dir: &Path) -> Result<()> {
    match fs::symlink_metadata(data_dir) {
        Ok(metadata) => {
            if metadata.file_type().is_symlink() || !metadata.file_type().is_dir() {
                return Err(anyhow!(
                    "portable data path '{}' is not a directory",
                    data_dir.display()
                ));
            }
        }
        Err(error) if error.kind() == io::ErrorKind::NotFound => {
            fs::create_dir_all(data_dir).map_err(|error| {
                anyhow!(
                    "cannot create portable data directory '{}': {error}",
                    data_dir.display()
                )
            })?;
        }
        Err(error) => {
            return Err(anyhow!(
                "cannot inspect portable data directory '{}': {error}",
                data_dir.display()
            ))
        }
    }
    let nonce = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|duration| duration.as_nanos())
        .unwrap_or(0);
    let probe = data_dir.join(format!(
        ".sigilnest-write-test-{}-{nonce}",
        std::process::id()
    ));
    let result = (|| -> io::Result<()> {
        let mut file = fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&probe)?;
        file.write_all(b"probe")?;
        file.flush()?;
        drop(file);
        fs::remove_file(&probe)
    })();
    if let Err(error) = result {
        let _ = fs::remove_file(&probe);
        return Err(anyhow!(
            "portable data directory '{}' is not writable: {error}",
            data_dir.display()
        ));
    }
    Ok(())
}

/// macOS application bundles are code-signed, immutable distributions: the
/// launcher must never store user data (or a Windows-style portable data dir)
/// inside `SigilNest.app`. Explicit `--data-dir`/`--portable`/environment
/// overrides that resolve into any `*.app` bundle are rejected on macOS.
fn validate_data_dir_outside_app_bundle(path: &Path, is_macos: bool) -> Result<()> {
    if is_macos && platform::path_resolves_inside_app_bundle(path) {
        return Err(anyhow!(
            "data directory '{}' must not be inside a macOS application bundle; choose a writable user directory outside SigilNest.app",
            path.display()
        ));
    }
    Ok(())
}

fn resolve_launch_paths(args: &[String], cli_native_frame: bool) -> Result<LaunchPaths> {
    let portable_flag = has_flag(args, "--portable");
    let native_frame = resolve_native_frame(
        cli_native_frame,
        cfg!(target_os = "macos"),
        env::var("SIGILNEST_NATIVE_FRAME").ok().as_deref(),
        env::var("GLYPH_NATIVE_FRAME").ok().as_deref(),
    );
    let explicit_data_dir = data_dir_from_args(args)?;
    let marker_root = portable_marker_root()?;

    if portable_flag && explicit_data_dir.is_some() {
        return Err(anyhow!(
            "--portable cannot be combined with --data-dir; choose one data-directory mode"
        ));
    }
    if portable_flag && env_data_dir().is_some() {
        return Err(anyhow!(
            "--portable cannot be combined with SIGILNEST_DATA_DIR/GLYPH_DATA_DIR; unset the override or omit --portable"
        ));
    }

    let portable_active = portable_flag || marker_root.is_some();
    let portable_root = if portable_active {
        Some(marker_root.unwrap_or(executable_directory()?))
    } else {
        None
    };
    if let Some(root) = &portable_root {
        validate_data_dir_outside_app_bundle(root, cfg!(target_os = "macos"))?;
    }

    let data_dir = if let Some(path) = explicit_data_dir {
        path
    } else if let Some(path) = env_data_dir() {
        path
    } else if portable_active {
        let root = portable_root
            .as_ref()
            .expect("portable root is available when portable mode is active");
        let data = root.join("data");
        validate_portable_data_dir(&data)?;
        data
    } else {
        crate::migration::resolve_default_data_dir()?
    };
    validate_data_dir_outside_app_bundle(&data_dir, cfg!(target_os = "macos"))?;

    platform::set_portable_root(portable_root);
    Ok(LaunchPaths {
        data_dir,
        native_frame,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn args(values: &[&str]) -> Vec<String> {
        values.iter().map(|value| (*value).to_string()).collect()
    }

    #[test]
    fn rejects_macos_data_dirs_inside_application_bundles() {
        let inside = PathBuf::from("/Applications/SigilNest.app/Contents/MacOS");
        let inside_data = PathBuf::from("/Applications/SigilNest.app/Contents/Resources/data");
        let outside = std::env::temp_dir().join("sigilnest-host-data");
        assert!(validate_data_dir_outside_app_bundle(&inside, true).is_err());
        assert!(validate_data_dir_outside_app_bundle(&inside_data, true).is_err());
        assert!(validate_data_dir_outside_app_bundle(&outside, true).is_ok());
        assert!(validate_data_dir_outside_app_bundle(&inside, false).is_ok());
    }

    #[test]
    fn resolves_native_frame_defaults_and_env_precedence() {
        assert!(resolve_native_frame(false, true, None, None));
        assert!(!resolve_native_frame(false, false, None, None));
        assert!(resolve_native_frame(true, false, Some("0"), Some("0")));
        assert!(resolve_native_frame(true, true, Some("off"), Some("off")));

        for value in ["0", "false", "FALSE", "no", "off", " off "] {
            assert!(
                !resolve_native_frame(false, true, Some(value), None),
                "SIGILNEST_NATIVE_FRAME={value:?} should disable native frame on macOS"
            );
            assert!(
                !resolve_native_frame(false, true, None, Some(value)),
                "GLYPH_NATIVE_FRAME={value:?} should disable native frame on macOS"
            );
        }
        for value in ["1", "true", "yes", "on"] {
            assert!(resolve_native_frame(false, false, Some(value), None));
            assert!(resolve_native_frame(false, true, Some(value), None));
        }

        assert!(!resolve_native_frame(false, true, Some("0"), Some("1")));
        assert!(resolve_native_frame(false, true, Some("1"), Some("0")));
        assert!(!resolve_native_frame(false, true, Some(""), Some("0")));
        assert!(resolve_native_frame(false, true, Some(""), None));
        assert!(!resolve_native_frame(
            false,
            true,
            Some("unexpected"),
            Some("0")
        ));
        assert!(resolve_native_frame(false, true, None, Some("1")));
        assert!(!resolve_native_frame(false, false, Some("0"), Some("1")));
        assert!(resolve_native_frame(false, false, None, Some("1")));
    }

    #[test]
    fn classifies_macos_bundle_gui_launches() {
        let bundled = Path::new("/Applications/SigilNest.app/Contents/MacOS/sigilnest");
        assert!(is_bundle_gui_launch(bundled, &[], false));
        assert!(!is_bundle_gui_launch(bundled, &[], true));

        for values in [
            &["--data-dir", "/tmp/sigilnest"][..],
            &["--data-dir=/tmp/sigilnest"][..],
            &["--portable"][..],
            &["--native-frame"][..],
            &["--rune-dir", "/tmp/rune"][..],
            &["--rune-dir=/tmp/rune"][..],
            &["--native-frame", "--portable", "--data-dir=/tmp/sigilnest"][..],
        ] {
            assert!(
                is_bundle_gui_launch(bundled, &args(values), true),
                "host GUI flags should launch the bundle GUI: {values:?}"
            );
            assert!(is_bundle_gui_launch(bundled, &args(values), false));
        }

        for values in [
            &["version"][..],
            &["--help"][..],
            &["-h"][..],
            &["--version"][..],
            &["self-test"][..],
            &["config"][..],
            &["accounts"][..],
            &["plan"][..],
            &["gui"][..],
            &["--gui"][..],
            &["--data-dir", "/tmp/sigilnest", "version"][..],
            &["--data-dir", "/tmp/sigilnest", "self-test"][..],
            &["--portable", "version"][..],
            &["--rune-dir", "/tmp/rune", "version"][..],
            &["--data-dir"][..],
            &["--rune-dir"][..],
            &["--unknown"][..],
        ] {
            assert!(
                !is_bundle_gui_launch(bundled, &args(values), false),
                "CLI/subcommand args must stay CLI: {values:?}"
            );
        }

        for exe in [
            "/usr/bin/sigilnest",
            "/Applications/SigilNest.app/Contents/MacOS/",
            "/Applications/SigilNest.app/Contents/MacOS/../sigilnest",
            "/Applications/.app/Contents/MacOS/sigilnest",
            "/Applications/SigilNest.app/Contents/MacOS/extra/sigilnest",
        ] {
            assert!(
                !is_bundle_gui_launch(Path::new(exe), &[], false),
                "{exe:?} is not a bundle executable"
            );
        }
    }
}
