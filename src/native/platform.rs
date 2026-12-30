use std::env;
use std::fs;
use std::io;
use std::io::Write;
use std::path::{Component, Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::OnceLock;
use std::time::{SystemTime, UNIX_EPOCH};

use rune::{ContextError, Module};

const MAX_SCAN_DEPTH: usize = 4;
const MAX_CANDIDATES: usize = 256;
const APP_USER_MODEL_ID: &str = "com.sigilnest.launcher";

static PORTABLE_ROOT: OnceLock<PathBuf> = OnceLock::new();

pub fn module() -> Result<Module, ContextError> {
    let mut m = Module::with_crate_item("sigilnest", ["platform"])?;
    m.function("java_candidates", java_candidates).build()?;
    m.function("path_separator", path_separator).build()?;
    m.function("os_name", os_name).build()?;
    m.function("process_arch", process_arch).build()?;
    m.function("native_arch", native_arch).build()?;
    m.function("exe_suffix", exe_suffix).build()?;
    m.function("standard_dir", standard_dir).build()?;
    m.function("now_unix", now_unix).build()?;
    m.function("random_uuid_v4", random_uuid_v4).build()?;
    m.function("env_var", env_var).build()?;
    m.function("is_debug_build", is_debug_build).build()?;
    m.function("executable_path", executable_path).build()?;
    m.function("open_path", open_path).build()?;
    m.function("copy_to_clipboard", copy_to_clipboard).build()?;
    m.function("portable_root", portable_root).build()?;
    m.function("create_windows_shortcut", create_windows_shortcut)
        .build()?;
    Ok(m)
}

pub(crate) fn set_portable_root(root: Option<PathBuf>) {
    if let Some(root) = root {
        let _ = PORTABLE_ROOT.set(root);
    }
}

pub fn portable_root() -> String {
    PORTABLE_ROOT
        .get()
        .map(|path| path.to_string_lossy().into_owned())
        .unwrap_or_default()
}

pub(crate) fn init_windows_gui_identity() -> io::Result<()> {
    crate::native::win32::set_app_user_model_id(APP_USER_MODEL_ID)
}

pub(crate) fn show_gui_error(title: &str, message: &str) {
    #[cfg(target_os = "windows")]
    {
        crate::native::win32::show_message_box(title, message);
    }
    #[cfg(not(target_os = "windows"))]
    {
        let _ = title;
        eprintln!("error: {message}");
    }
}

fn create_windows_shortcut(
    destination: &str,
    target: &str,
    arguments: &str,
    working_dir: &str,
    description: &str,
) -> io::Result<()> {
    for value in [destination, target, arguments, working_dir, description] {
        if value.contains('\0') || value.contains('\n') || value.contains('\r') {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "Windows shortcut fields must not contain control characters",
            ));
        }
    }
    if destination.is_empty() || target.is_empty() {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "Windows shortcut destination and target must not be empty",
        ));
    }
    crate::native::win32::create_shell_link(&crate::native::win32::ShellLinkSpec {
        destination,
        target,
        arguments,
        working_dir,
        icon_path: target,
        description,
        app_id: APP_USER_MODEL_ID,
    })
}

pub fn normalize_mc_os(os: &str) -> String {
    match os {
        "macos" => "osx".to_string(),
        other => other.to_string(),
    }
}

pub fn normalize_mc_arch(arch: &str) -> String {
    match arch.to_ascii_lowercase().as_str() {
        "x86_64" | "amd64" | "x64" => "x86_64".to_string(),
        "x86" | "i386" | "i586" | "i686" => "x86".to_string(),
        "aarch64" | "arm64" => "arm64".to_string(),
        "arm" | "armv7" | "armv7l" => "arm32".to_string(),
        other => other.to_string(),
    }
}

pub fn os_name() -> String {
    env::consts::OS.to_string()
}

pub fn process_arch() -> String {
    normalize_mc_arch(env::consts::ARCH)
}

// macOS hardware architecture (Apple Silicon vs Intel hardware) is owned by the
// native macOS primitives so process arch (Rosetta-aware) and hardware arch
// stay separate.
#[cfg(target_os = "macos")]
pub(crate) fn native_arch() -> String {
    crate::native::macos::native_arch()
}

#[cfg(not(target_os = "macos"))]
pub(crate) fn native_arch() -> String {
    #[cfg(target_os = "windows")]
    {
        for key in ["PROCESSOR_ARCHITEW6432", "PROCESSOR_ARCHITECTURE"] {
            if let Ok(value) = env::var(key) {
                let normalized = normalize_mc_arch(value.trim());
                if !normalized.is_empty() {
                    return normalized;
                }
            }
        }
    }
    process_arch()
}

pub fn exe_suffix() -> String {
    if cfg!(target_os = "windows") {
        ".exe".to_string()
    } else {
        String::new()
    }
}

fn non_empty_env_path(name: &str) -> Option<PathBuf> {
    env::var_os(name)
        .filter(|value| !value.is_empty())
        .map(PathBuf::from)
}

fn home_dir() -> Option<PathBuf> {
    non_empty_env_path("HOME").or_else(|| non_empty_env_path("USERPROFILE"))
}

/// Returns true when `path` has any component ending in `.app`
/// (case-insensitively), for example `SigilNest.app/Contents/MacOS/sigilnest`.
///
/// macOS application bundles are code-signed, immutable directories; mutable
/// user data must never resolve inside one. This is a purely lexical check that
/// does not touch the filesystem or follow symlinks. It deliberately does not
/// let `..` components "escape" a bundle lexically because symlink resolution
/// can make such paths resolve back inside or outside unpredictably. Use
/// [`path_resolves_inside_app_bundle`] for symlink-aware validation.
pub(crate) fn path_is_inside_app_bundle(path: &Path) -> bool {
    path.components().any(|component| match component {
        Component::Normal(segment) => {
            let bytes = segment.as_encoded_bytes();
            bytes.len() >= 4 && bytes[bytes.len() - 4..].eq_ignore_ascii_case(b".app")
        }
        _ => false,
    })
}

/// Like [`path_is_inside_app_bundle`], but also resolves symlinks in the
/// longest existing prefix of `path` so a symlinked home/cache/temp directory
/// that points into a bundle is caught. Resolution errors (missing permission,
/// symlink loop) fall back to the lexical check and never panic.
pub(crate) fn path_resolves_inside_app_bundle(path: &Path) -> bool {
    if path_is_inside_app_bundle(path) {
        return true;
    }
    let absolute = if path.is_absolute() {
        path.to_path_buf()
    } else {
        match env::current_dir() {
            Ok(cwd) => cwd.join(path),
            Err(_) => return false,
        }
    };
    let mut current = absolute.as_path();
    let mut suffix: Vec<std::ffi::OsString> = Vec::new();
    loop {
        if let Ok(canonical) = fs::canonicalize(current) {
            let mut resolved = canonical;
            for part in suffix.iter().rev() {
                resolved.push(part);
            }
            return path_is_inside_app_bundle(&resolved);
        }
        let Some(name) = current.file_name() else {
            return false;
        };
        suffix.push(name.to_os_string());
        match current.parent() {
            Some(parent) if !parent.as_os_str().is_empty() && parent != current => {
                current = parent;
            }
            _ => return false,
        }
    }
}

/// Home directory for macOS defaults, refusing a home that resolves inside an
/// application bundle. Non-macOS platforms keep the existing precedence.
fn home_dir_for_macos() -> Option<PathBuf> {
    for name in ["HOME", "USERPROFILE"] {
        if let Some(home) = non_empty_env_path(name) {
            if !cfg!(target_os = "macos") || !path_resolves_inside_app_bundle(&home) {
                return Some(home);
            }
        }
    }
    None
}

/// Fallback base when no platform data directory is usable. On macOS prefer the
/// working directory unless it resolves inside an application bundle, then the
/// per-user temp directory (or `/tmp` if even that is inside a bundle).
fn default_data_fallback_base() -> PathBuf {
    let cwd = env::current_dir().unwrap_or_else(|_| PathBuf::from("."));
    if !cfg!(target_os = "macos") || !path_resolves_inside_app_bundle(&cwd) {
        return cwd;
    }
    let temp = env::temp_dir();
    if !path_resolves_inside_app_bundle(&temp) {
        return temp;
    }
    PathBuf::from("/tmp")
}

fn os_config_base() -> Option<PathBuf> {
    if cfg!(target_os = "windows") {
        non_empty_env_path("APPDATA")
            .or_else(|| home_dir().map(|home| home.join("AppData").join("Roaming")))
    } else if cfg!(target_os = "macos") {
        home_dir_for_macos()
            .map(|home| home.join("Library").join("Application Support"))
            .filter(|base| !path_resolves_inside_app_bundle(base))
    } else {
        non_empty_env_path("XDG_CONFIG_HOME")
            .or_else(|| home_dir().map(|home| home.join(".config")))
    }
}

fn os_cache_base() -> Option<PathBuf> {
    if cfg!(target_os = "windows") {
        non_empty_env_path("LOCALAPPDATA")
            .or_else(|| home_dir().map(|home| home.join("AppData").join("Local")))
    } else if cfg!(target_os = "macos") {
        home_dir_for_macos()
            .map(|home| home.join("Library").join("Caches"))
            .filter(|base| !path_resolves_inside_app_bundle(base))
    } else {
        non_empty_env_path("XDG_CACHE_HOME").or_else(|| home_dir().map(|home| home.join(".cache")))
    }
}

fn app_dir_name() -> &'static str {
    if cfg!(target_os = "windows") || cfg!(target_os = "macos") {
        "SigilNest"
    } else {
        "sigilnest"
    }
}

pub(crate) fn default_data_dirs() -> (PathBuf, PathBuf) {
    let (new_name, legacy_name) = if cfg!(target_os = "windows") || cfg!(target_os = "macos") {
        ("SigilNest", "Glyph")
    } else {
        ("sigilnest", "glyph")
    };
    let base = if cfg!(target_os = "windows") {
        non_empty_env_path("APPDATA")
            .or_else(|| home_dir().map(|home| home.join("AppData").join("Roaming")))
    } else if cfg!(target_os = "macos") {
        home_dir_for_macos()
            .map(|home| home.join("Library").join("Application Support"))
            .filter(|base| !path_resolves_inside_app_bundle(base))
    } else {
        non_empty_env_path("XDG_DATA_HOME")
            .or_else(|| home_dir().map(|home| home.join(".local").join("share")))
    };
    if let Some(base) = base {
        let new_dir = base.join(new_name);
        let legacy_dir = base.join(legacy_name);
        if !cfg!(target_os = "macos")
            || (!path_resolves_inside_app_bundle(&new_dir)
                && !path_resolves_inside_app_bundle(&legacy_dir))
        {
            return (new_dir, legacy_dir);
        }
    }
    let base = default_data_fallback_base();
    (
        base.join(format!("{}-data", new_name)),
        base.join(format!("{}-data", legacy_name)),
    )
}

pub fn standard_dir(kind: &str) -> std::io::Result<String> {
    let path = match kind {
        "data" => default_data_dirs().0,
        "legacy_data" => default_data_dirs().1,
        "config" => match os_config_base() {
            Some(base) => base.join(app_dir_name()),
            None => {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::NotFound,
                    "could not determine the platform configuration directory",
                ))
            }
        },
        "cache" => match os_cache_base() {
            Some(base) => base.join(app_dir_name()),
            None => {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::NotFound,
                    "could not determine the platform cache directory",
                ))
            }
        },
        "temp" => {
            let temp = env::temp_dir();
            if cfg!(target_os = "macos") && path_resolves_inside_app_bundle(&temp) {
                PathBuf::from("/tmp")
            } else {
                temp
            }
        }
        _ => {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidInput,
                "standard directory kind must be data, legacy_data, config, cache, or temp",
            ))
        }
    };
    Ok(path.to_string_lossy().into_owned())
}

pub fn detect_os_version() -> String {
    if cfg!(target_os = "linux") {
        return fs::read_to_string("/proc/sys/kernel/osrelease")
            .map(|value| value.trim().to_string())
            .unwrap_or_default();
    }

    if cfg!(target_os = "macos") {
        if let Ok(output) = std::process::Command::new("sw_vers")
            .arg("-productVersion")
            .output()
        {
            if output.status.success() {
                return String::from_utf8_lossy(&output.stdout).trim().to_string();
            }
        }
        return String::new();
    }

    if cfg!(target_os = "windows") {
        let mut command = std::process::Command::new("cmd");
        command.args(["/C", "ver"]);
        #[cfg(target_os = "windows")]
        {
            use std::os::windows::process::CommandExt;
            command.creation_flags(0x08000000);
        }
        if let Ok(output) = command.output() {
            let text = String::from_utf8_lossy(&output.stdout);
            let mut version = String::new();
            let mut started = false;
            for ch in text.chars() {
                if ch.is_ascii_digit() {
                    started = true;
                    version.push(ch);
                } else if started && (ch == '.' || ch == ' ') {
                    if ch == ' ' {
                        break;
                    }
                    version.push(ch);
                } else if started {
                    break;
                }
            }
            if !version.is_empty() {
                return version;
            }
        }
    }

    String::new()
}

fn macos_bundle_java_path(root: &Path, exe: &str) -> PathBuf {
    root.join("Contents").join("Home").join("bin").join(exe)
}

fn normalize_lexical_path(path: &Path) -> PathBuf {
    let mut normalized = PathBuf::new();
    for component in path.components() {
        match component {
            Component::CurDir => {}
            Component::ParentDir => {
                normalized.pop();
            }
            other => normalized.push(other.as_os_str()),
        }
    }
    normalized
}

fn is_macos_java_stub(path: &Path) -> bool {
    // `/usr/bin/java` on macOS is a launcher stub that delegates to
    // `/usr/libexec/java_home`; it cannot run a JVM on its own.
    normalize_lexical_path(path) == Path::new("/usr/bin/java")
}

fn parse_java_home_output(output: &str) -> Vec<PathBuf> {
    let mut roots: Vec<PathBuf> = Vec::new();
    for line in output.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let candidate = if trimmed.starts_with('/') {
            trimmed
        } else if let Some(index) = trimmed.rfind("\" /") {
            trimmed[index + 2..].trim()
        } else if let Some(index) = trimmed.rfind(" /") {
            trimmed[index + 1..].trim()
        } else {
            continue;
        };
        if !candidate.starts_with('/') || candidate.contains('\0') {
            continue;
        }
        let path = PathBuf::from(candidate);
        if !roots.contains(&path) {
            roots.push(path);
        }
    }
    roots
}

#[cfg(unix)]
#[derive(Clone, PartialEq, Eq)]
enum FileIdentity {
    Inode { dev: u64, ino: u64 },
    Canonical(String),
}

#[cfg(not(unix))]
#[derive(Clone, PartialEq, Eq)]
struct FileIdentity(String);

fn file_identity(path: &Path, metadata: &fs::Metadata) -> FileIdentity {
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        let (dev, ino) = (metadata.dev(), metadata.ino());
        if ino != 0 {
            FileIdentity::Inode { dev, ino }
        } else {
            FileIdentity::Canonical(
                fs::canonicalize(path)
                    .unwrap_or_else(|_| path.to_path_buf())
                    .to_string_lossy()
                    .to_ascii_lowercase(),
            )
        }
    }
    #[cfg(not(unix))]
    {
        let _ = metadata;
        FileIdentity(
            fs::canonicalize(path)
                .unwrap_or_else(|_| path.to_path_buf())
                .to_string_lossy()
                .to_ascii_lowercase(),
        )
    }
}

fn metadata_is_executable(metadata: &fs::Metadata) -> bool {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        metadata.permissions().mode() & 0o111 != 0
    }
    #[cfg(not(unix))]
    {
        let _ = metadata;
        true
    }
}

#[derive(Default)]
struct JavaCandidateList {
    paths: Vec<String>,
    identities: Vec<FileIdentity>,
}

impl JavaCandidateList {
    fn push_if_file(&mut self, path: PathBuf) {
        if self.paths.len() >= MAX_CANDIDATES {
            return;
        }
        if cfg!(target_os = "macos") && is_macos_java_stub(&path) {
            return;
        }
        let Ok(metadata) = fs::metadata(&path) else {
            return;
        };
        if !metadata.is_file() {
            return;
        }
        if cfg!(target_os = "macos") && !metadata_is_executable(&metadata) {
            return;
        }
        let identity = file_identity(&path, &metadata);
        if self.identities.contains(&identity) {
            return;
        }
        let value = path.to_string_lossy().into_owned();
        if self.paths.contains(&value) {
            return;
        }
        self.identities.push(identity);
        self.paths.push(value);
    }
}

fn java_candidates() -> Vec<String> {
    let exe = if cfg!(target_os = "windows") {
        "java.exe"
    } else {
        "java"
    };
    let mut candidates = JavaCandidateList::default();

    for env_name in ["SIGILNEST_JAVA_HOME", "GLYPH_JAVA_HOME", "JAVA_HOME"] {
        if let Some(home) = env::var_os(env_name) {
            let home = PathBuf::from(home);
            if cfg!(target_os = "macos") {
                candidates.push_if_file(macos_bundle_java_path(&home, exe));
            }
            candidates.push_if_file(home.join("bin").join(exe));
        }
    }

    if let Some(path) = env::var_os("PATH") {
        for dir in env::split_paths(&path) {
            candidates.push_if_file(dir.join(exe));
        }
    }

    let mut roots = platform_java_roots();
    for root in roots.drain(..) {
        walk_for_java(&root, exe, 0, &mut candidates);
    }

    candidates.paths
}

fn platform_java_roots() -> Vec<PathBuf> {
    let home = home_dir();
    let mut roots = Vec::new();

    if cfg!(target_os = "linux") {
        roots.extend([
            PathBuf::from("/usr/lib/jvm"),
            PathBuf::from("/usr/lib64/jvm"),
            PathBuf::from("/usr/java"),
            PathBuf::from("/usr/local/lib/jvm"),
            PathBuf::from("/opt"),
        ]);
        if let Some(home) = &home {
            roots.extend([
                home.join(".jdks"),
                home.join(".sdkman/candidates/java"),
                home.join(".asdf/installs/java"),
                home.join(".local/share/JDKs"),
                home.join(".local/share/sigilnest/java"),
                home.join(".local/share/glyph/java"),
            ]);
        }
    } else if cfg!(target_os = "macos") {
        roots.extend([
            PathBuf::from("/Library/Java/JavaVirtualMachines"),
            PathBuf::from("/System/Library/Java/JavaVirtualMachines"),
            PathBuf::from("/opt/homebrew/opt"),
            PathBuf::from("/usr/local/opt"),
        ]);
        if let Some(home) = &home {
            roots.extend([
                home.join("Library/Java/JavaVirtualMachines"),
                home.join(".sdkman/candidates/java"),
                home.join(".asdf/installs/java"),
                home.join(".jdks"),
            ]);
        }
        roots.extend(macos_java_home_roots());
    } else if cfg!(target_os = "windows") {
        for env_name in ["ProgramFiles", "ProgramFiles(x86)", "LOCALAPPDATA"] {
            if let Some(base) = env::var_os(env_name) {
                let base = PathBuf::from(base);
                roots.extend([
                    base.join("Java"),
                    base.join("Eclipse Adoptium"),
                    base.join("Eclipse Foundation"),
                    base.join("Microsoft"),
                    base.join("Zulu"),
                    base.join("BellSoft"),
                    base.join("Amazon Corretto"),
                    base.join("Programs/Eclipse Adoptium"),
                    base.join("Programs/Microsoft"),
                ]);
            }
        }
        if let Some(home) = &home {
            roots.extend([
                home.join(".jdks"),
                home.join(".sdkman/candidates/java"),
                home.join("scoop/apps"),
            ]);
        }
        #[cfg(target_os = "windows")]
        {
            roots.extend(windows_registry_java_roots());
        }
    }

    roots
}

fn macos_java_home_roots() -> Vec<PathBuf> {
    let mut roots = Vec::new();
    let mut identities: Vec<FileIdentity> = Vec::new();
    if let Ok(output) = Command::new("/usr/libexec/java_home").arg("-V").output() {
        let combined = format!(
            "{}\n{}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
        for path in parse_java_home_output(&combined) {
            let Ok(metadata) = fs::metadata(&path) else {
                continue;
            };
            if !metadata.is_dir() {
                continue;
            }
            let identity = file_identity(&path, &metadata);
            if identities.contains(&identity) {
                continue;
            }
            identities.push(identity);
            roots.push(path);
        }
    }
    roots
}

#[cfg(target_os = "windows")]
fn windows_registry_java_roots() -> Vec<PathBuf> {
    let mut roots = Vec::new();
    let keys = [
        r"HKLM\SOFTWARE\JavaSoft\JDK",
        r"HKLM\SOFTWARE\JavaSoft\Java Development Kit",
        r"HKLM\SOFTWARE\JavaSoft\Java Runtime Environment",
        r"HKLM\SOFTWARE\Eclipse Adoptium\JDK",
        r"HKLM\SOFTWARE\Eclipse Foundation\JDK",
    ];
    for key in keys {
        let mut command = Command::new("reg");
        command.args(["query", key, "/s", "/v", "JavaHome"]);
        use std::os::windows::process::CommandExt;
        command.creation_flags(0x08000000);
        let Ok(output) = command.output() else {
            continue;
        };
        if !output.status.success() {
            continue;
        }
        for line in String::from_utf8_lossy(&output.stdout).lines() {
            if let Some(index) = line.find("REG_SZ") {
                let value = line[index + "REG_SZ".len()..].trim();
                if !value.is_empty() {
                    let path = PathBuf::from(value);
                    if path.is_dir() && !roots.contains(&path) {
                        roots.push(path);
                    }
                }
            }
        }
    }
    roots
}

fn walk_for_java(dir: &Path, exe: &str, depth: usize, out: &mut JavaCandidateList) {
    if depth > MAX_SCAN_DEPTH || out.paths.len() >= MAX_CANDIDATES {
        return;
    }
    if cfg!(target_os = "macos") {
        out.push_if_file(macos_bundle_java_path(dir, exe));
        out.push_if_file(dir.join("bin").join(exe));
    }
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    let mut paths: Vec<PathBuf> = entries
        .filter_map(Result::ok)
        .map(|entry| entry.path())
        .collect();
    paths.sort();

    for path in paths {
        if out.paths.len() >= MAX_CANDIDATES {
            break;
        }
        let Ok(metadata) = fs::metadata(&path) else {
            continue;
        };
        if !metadata.is_dir() {
            continue;
        }

        if cfg!(target_os = "macos") {
            out.push_if_file(macos_bundle_java_path(&path, exe));
        }
        out.push_if_file(path.join("bin").join(exe));

        let is_symlink = fs::symlink_metadata(&path)
            .map(|meta| meta.file_type().is_symlink())
            .unwrap_or(true);
        let name = path
            .file_name()
            .and_then(|name| name.to_str())
            .unwrap_or("");
        let skip = matches!(
            name,
            "bin" | "lib" | "share" | "include" | "man" | "legal" | "jmods" | "modules" | "conf"
        );
        if depth < MAX_SCAN_DEPTH && !is_symlink && !skip && !name.starts_with('.') {
            walk_for_java(&path, exe, depth + 1, out);
        }
    }
}

fn path_separator() -> String {
    if cfg!(target_os = "windows") {
        ";".to_string()
    } else {
        ":".to_string()
    }
}

fn now_unix() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|duration| duration.as_secs() as i64)
        .unwrap_or(0)
}

fn random_uuid_v4() -> std::io::Result<String> {
    let mut bytes = [0u8; 16];
    getrandom::fill(&mut bytes)
        .map_err(|error| std::io::Error::other(format!("random source failed: {error}")))?;
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    let hex = crate::native::crypto::hex_encode(&bytes);
    Ok(format!(
        "{}-{}-{}-{}-{}",
        &hex[0..8],
        &hex[8..12],
        &hex[12..16],
        &hex[16..20],
        &hex[20..32]
    ))
}

fn env_var(name: &str) -> Option<String> {
    env::var(name).ok()
}

fn is_debug_build() -> bool {
    cfg!(debug_assertions)
}

fn executable_path() -> std::io::Result<String> {
    env::current_exe().map(|path| path.to_string_lossy().into_owned())
}

fn spawn_opener(program: &str, args: &[&str]) -> std::io::Result<()> {
    let mut command = Command::new(program);
    command
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    #[cfg(target_os = "windows")]
    {
        use std::os::windows::process::CommandExt;
        command.creation_flags(0x08000000);
    }
    let mut child = command.spawn()?;
    std::thread::spawn(move || {
        let _ = child.wait();
    });
    Ok(())
}

/// Copies a short, printable text value (for example a device code) to the OS
/// clipboard. This is a generic OS primitive; launcher policy stays in Rune.
pub(crate) fn copy_to_clipboard(text: &str) -> io::Result<()> {
    if text.is_empty() {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "clipboard text must not be empty",
        ));
    }
    if text.len() > 4096 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "clipboard text is too long",
        ));
    }
    if text.bytes().any(|byte| byte < 32 || byte == 127) {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "clipboard text must contain no control characters",
        ));
    }
    let candidates: &[(&str, &[&str])] = if cfg!(target_os = "macos") {
        &[("pbcopy", &[])]
    } else if cfg!(target_os = "windows") {
        &[("clip", &[])]
    } else {
        &[
            ("wl-copy", &[]),
            ("xclip", &["-selection", "clipboard"]),
            ("xsel", &["--clipboard", "--input"]),
        ]
    };
    let mut last_error = None;
    for (program, args) in candidates {
        let mut child = match Command::new(program)
            .args(*args)
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
        {
            Ok(child) => child,
            Err(error) if error.kind() == io::ErrorKind::NotFound => continue,
            Err(error) => {
                last_error = Some(error);
                continue;
            }
        };
        if let Some(mut stdin) = child.stdin.take() {
            if let Err(error) = stdin.write_all(text.as_bytes()) {
                last_error = Some(error);
                let _ = child.kill();
                let _ = child.wait();
                continue;
            }
        }
        match child.wait() {
            Ok(status) if status.success() => return Ok(()),
            Ok(_) => {
                last_error = Some(io::Error::other(format!(
                    "clipboard utility '{program}' exited unsuccessfully"
                )));
            }
            Err(error) => last_error = Some(error),
        }
    }
    Err(last_error.unwrap_or_else(|| {
        io::Error::other(
            "no OS clipboard utility is available (install wl-clipboard, xclip, or xsel)",
        )
    }))
}

pub(crate) fn open_http_url(url: &str) -> std::io::Result<()> {
    if !(url.starts_with("https://") || url.starts_with("http://")) {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidInput,
            "open URL must use HTTP or HTTPS",
        ));
    }
    if url.bytes().any(|byte| byte < 32 || byte == 127) {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidInput,
            "open URL must contain no control characters",
        ));
    }
    if cfg!(target_os = "windows") {
        return spawn_opener("rundll32", &["url.dll,FileProtocolHandler", url]);
    }
    open_path(url)
}

fn open_path(path: &str) -> std::io::Result<()> {
    if path.is_empty() || path.contains('\n') || path.contains('\r') || path.contains('\0') {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidInput,
            "open path must be non-empty and contain no control characters",
        ));
    }
    spawn_opener(opener_program(), &[path])
}

fn opener_program() -> &'static str {
    if cfg!(target_os = "macos") {
        "open"
    } else if cfg!(target_os = "windows") {
        "explorer"
    } else {
        "xdg-open"
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn normalizes_minecraft_platform_names() {
        assert_eq!(normalize_mc_os("macos"), "osx");
        assert_eq!(normalize_mc_os("linux"), "linux");
        assert_eq!(normalize_mc_arch("aarch64"), "arm64");
        assert_eq!(normalize_mc_arch("ARM64"), "arm64");
        assert_eq!(normalize_mc_arch("AMD64"), "x86_64");
        assert_eq!(normalize_mc_arch("x86_64"), "x86_64");
        assert_eq!(normalize_mc_arch("x86"), "x86");
        assert_eq!(os_name(), env::consts::OS);
        assert!(["x86_64", "arm64", "x86", "arm32"].contains(&process_arch().as_str()));
        assert!(["x86_64", "arm64", "x86", "arm32"].contains(&native_arch().as_str()));
        assert_eq!(exe_suffix(), if cfg!(windows) { ".exe" } else { "" });
    }

    #[test]
    fn standard_directories_are_non_empty_and_kind_validated() {
        for kind in ["data", "legacy_data", "config", "cache", "temp"] {
            let value = standard_dir(kind).unwrap_or_else(|error| {
                panic!("standard_dir({kind}) failed: {error}");
            });
            assert!(!value.is_empty());
        }
        let error = standard_dir("unknown").unwrap_err();
        assert_eq!(error.kind(), std::io::ErrorKind::InvalidInput);
    }

    #[test]
    fn generates_version_four_uuids() {
        let value = random_uuid_v4().unwrap();
        assert_eq!(value.len(), 36);
        let parts: Vec<&str> = value.split('-').collect();
        assert_eq!(
            parts.iter().map(|part| part.len()).collect::<Vec<_>>(),
            vec![8, 4, 4, 4, 12]
        );
        assert_eq!(&parts[2][0..1], "4");
        assert!(matches!(&parts[3][0..1], "8" | "9" | "a" | "b"));
        assert!(value.chars().all(|ch| ch == '-' || ch.is_ascii_hexdigit()));
    }

    #[test]
    fn reports_executable_path_and_validates_open_path() {
        let exe = executable_path().unwrap();
        assert!(!exe.is_empty());
        assert!(open_path("").is_err());
        assert!(open_path("/tmp/bad\npath").is_err());
        assert!(open_path("/tmp/bad\0path").is_err());
        assert!(open_http_url("").is_err());
        assert!(open_http_url("file:///etc/passwd").is_err());
        assert!(open_http_url("javascript:alert(1)").is_err());
        assert!(open_http_url("https://example.invalid/bad\nurl").is_err());
        assert!(open_http_url("https://example.invalid/bad\turl").is_err());
        assert!(copy_to_clipboard("").is_err());
        assert!(copy_to_clipboard("ABCD\nEFGH").is_err());
        assert!(copy_to_clipboard("ABCD\0EFGH").is_err());
        let oversized = "A".repeat(4097);
        assert!(copy_to_clipboard(&oversized).is_err());
    }

    fn temp_root(tag: &str) -> PathBuf {
        let root =
            std::env::temp_dir().join(format!("sigilnest-platform-{}-{tag}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        fs::create_dir_all(&root).unwrap();
        root
    }

    fn java_exe_for_test() -> &'static str {
        if cfg!(target_os = "windows") {
            "java.exe"
        } else {
            "java"
        }
    }

    #[cfg(unix)]
    fn make_executable(path: &Path) {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(path, fs::Permissions::from_mode(0o755)).unwrap();
    }

    #[cfg(not(unix))]
    fn make_executable(_path: &Path) {}

    #[test]
    fn walks_java_candidates_in_nested_roots() {
        let root = temp_root("nested");
        let exe = java_exe_for_test();
        let jdk = root.join("vendor").join("jdk-25");
        fs::create_dir_all(jdk.join("bin")).unwrap();
        let java = jdk.join("bin").join(exe);
        fs::write(&java, b"").unwrap();
        make_executable(&java);
        let bundle_jdk = root.join("vendor").join("jdk-21.jdk");
        let bundle_java = bundle_jdk
            .join("Contents")
            .join("Home")
            .join("bin")
            .join(exe);
        fs::create_dir_all(bundle_java.parent().unwrap()).unwrap();
        fs::write(&bundle_java, b"").unwrap();
        make_executable(&bundle_java);
        fs::create_dir_all(root.join("not-a-jdk")).unwrap();

        let mut found = JavaCandidateList::default();
        walk_for_java(&root, exe, 0, &mut found);
        assert!(found.paths.contains(&java.to_string_lossy().into_owned()));
        assert!(found
            .paths
            .contains(&bundle_java.to_string_lossy().into_owned()));
        assert_eq!(found.paths.len(), 2);
        fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn detects_paths_inside_app_bundles() {
        assert!(path_is_inside_app_bundle(Path::new(
            "/Applications/SigilNest.app/Contents/MacOS/sigilnest"
        )));
        assert!(path_is_inside_app_bundle(Path::new(
            "/Applications/SigilNest.app"
        )));
        assert!(path_is_inside_app_bundle(Path::new(
            "/Applications/SIGILNEST.APP/Contents/Resources"
        )));
        assert!(path_is_inside_app_bundle(Path::new(
            "relative/SigilNest.app/Contents/Home"
        )));
        // Conservative: `..` is not trusted to escape a bundle lexically.
        assert!(path_is_inside_app_bundle(Path::new(
            "/Applications/SigilNest.app/../Other"
        )));
        assert!(!path_is_inside_app_bundle(Path::new(
            "/Users/me/Library/Application Support/SigilNest"
        )));
        assert!(!path_is_inside_app_bundle(Path::new(
            "/tmp/SigilNest.app-data/data"
        )));
        assert!(!path_is_inside_app_bundle(Path::new(
            "/tmp/apple/SigilNest"
        )));
        assert!(!path_is_inside_app_bundle(Path::new(
            "/Applications/MyApp.apple"
        )));
        assert!(!path_is_inside_app_bundle(Path::new("")));
    }

    #[cfg(unix)]
    #[test]
    fn detects_non_utf8_app_bundle_components() {
        use std::ffi::OsStr;
        use std::os::unix::ffi::OsStrExt;
        let path = Path::new(OsStr::from_bytes(b"/tmp/Bad\xff.app/Contents/data"));
        assert!(path_is_inside_app_bundle(path));
    }

    #[cfg(unix)]
    #[test]
    fn resolves_symlinked_paths_inside_app_bundles() {
        use std::os::unix::fs::symlink;
        let root = temp_root("app-bundle-link");
        let bundle = root.join("Real").join("Inner.app");
        fs::create_dir_all(bundle.join("Contents")).unwrap();
        let alias = root.join("alias");
        symlink(&bundle, &alias).unwrap();
        let alias_data = alias.join("Contents").join("data");
        assert!(!path_is_inside_app_bundle(&alias_data));
        assert!(path_resolves_inside_app_bundle(&alias_data));
        assert!(path_resolves_inside_app_bundle(&alias.join("Contents")));
        assert!(!path_resolves_inside_app_bundle(
            &root.join("plain").join("data")
        ));
        fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn normalizes_lexical_paths_and_detects_macos_java_stub() {
        assert_eq!(
            normalize_lexical_path(Path::new("/usr/./bin/../bin/java")),
            PathBuf::from("/usr/bin/java")
        );
        assert_eq!(
            normalize_lexical_path(Path::new("a/b/../c")),
            PathBuf::from("a/c")
        );
        assert!(is_macos_java_stub(Path::new("/usr/bin/java")));
        assert!(is_macos_java_stub(Path::new("/usr/bin/../bin/java")));
        assert!(!is_macos_java_stub(Path::new("/usr/local/bin/java")));
        assert!(!is_macos_java_stub(Path::new("/usr/bin/java2")));
        assert!(!is_macos_java_stub(Path::new("usr/bin/java")));
        assert_eq!(
            macos_bundle_java_path(Path::new("/Library/Java/Foo.jdk"), "java"),
            PathBuf::from("/Library/Java/Foo.jdk/Contents/Home/bin/java")
        );
    }

    #[test]
    fn parses_java_home_output_with_spaces_and_unicode() {
        let output = "\
Matching Java Virtual Machines (3):
    21.0.5 (arm64) \"Eclipse Adoptium\" - \"OpenJDK 21.0.5\" /Library/Java/JavaVirtualMachines/temurin-21.jdk/Contents/Home
    17.0.12 (arm64) \"Home\" - \"JDK\" /Users/Jane Doe/Library/Java/JDK Ünïcode.jdk/Contents/Home
/System/Library/Java/JavaVirtualMachines/1.6.0.jdk/Contents/Home
/Library/Java/JavaVirtualMachines/temurin-21.jdk/Contents/Home
not a path line
";
        assert_eq!(
            parse_java_home_output(output),
            vec![
                PathBuf::from("/Library/Java/JavaVirtualMachines/temurin-21.jdk/Contents/Home"),
                PathBuf::from("/Users/Jane Doe/Library/Java/JDK Ünïcode.jdk/Contents/Home"),
                PathBuf::from("/System/Library/Java/JavaVirtualMachines/1.6.0.jdk/Contents/Home"),
            ]
        );
    }

    #[test]
    fn dedups_java_candidates_by_file_identity() {
        let root = temp_root("java-dedup");
        let exe = java_exe_for_test();
        let bundle_java = root
            .join("vendor")
            .join("jdk-25")
            .join("Contents")
            .join("Home")
            .join("bin")
            .join(exe);
        fs::create_dir_all(bundle_java.parent().unwrap()).unwrap();
        fs::write(&bundle_java, b"").unwrap();
        make_executable(&bundle_java);

        let mut found = JavaCandidateList::default();
        found.push_if_file(bundle_java.clone());
        found.push_if_file(bundle_java.clone());
        #[cfg(unix)]
        {
            let link = root.join("linked-java");
            std::os::unix::fs::symlink(&bundle_java, &link).unwrap();
            found.push_if_file(link);
        }
        assert_eq!(found.paths.len(), 1);
        assert_eq!(found.paths[0], bundle_java.to_string_lossy().into_owned());
        fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn detects_executable_metadata() {
        let root = temp_root("exec-bit");
        let file = root.join("java");
        fs::write(&file, b"").unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(&file, fs::Permissions::from_mode(0o644)).unwrap();
            assert!(!metadata_is_executable(&fs::metadata(&file).unwrap()));
            fs::set_permissions(&file, fs::Permissions::from_mode(0o755)).unwrap();
            assert!(metadata_is_executable(&fs::metadata(&file).unwrap()));
        }
        #[cfg(not(unix))]
        {
            assert!(metadata_is_executable(&fs::metadata(&file).unwrap()));
        }
        fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn selects_platform_opener_command() {
        let expected = if cfg!(target_os = "macos") {
            "open"
        } else if cfg!(target_os = "windows") {
            "explorer"
        } else {
            "xdg-open"
        };
        assert_eq!(opener_program(), expected);
    }
}
