use std::env;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{SystemTime, UNIX_EPOCH};

use rune::{ContextError, Module};

const MAX_SCAN_DEPTH: usize = 4;
const MAX_CANDIDATES: usize = 256;

pub fn module() -> Result<Module, ContextError> {
    let mut m = Module::with_crate_item("sigilnest", ["platform"])?;
    m.function("java_candidates", java_candidates).build()?;
    m.function("path_separator", path_separator).build()?;
    m.function("now_unix", now_unix).build()?;
    m.function("random_uuid_v4", random_uuid_v4).build()?;
    m.function("env_var", env_var).build()?;
    m.function("is_debug_build", is_debug_build).build()?;
    m.function("executable_path", executable_path).build()?;
    m.function("open_path", open_path).build()?;
    Ok(m)
}

pub fn normalize_mc_os(os: &str) -> String {
    match os {
        "macos" => "osx".to_string(),
        other => other.to_string(),
    }
}

pub fn normalize_mc_arch(arch: &str) -> String {
    match arch {
        "x86_64" | "amd64" | "x64" => "x86_64".to_string(),
        "x86" | "i386" | "i586" | "i686" => "x86".to_string(),
        "aarch64" | "arm64" => "arm64".to_string(),
        "arm" | "armv7" | "armv7l" => "arm32".to_string(),
        other => other.to_string(),
    }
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
        if let Ok(output) = std::process::Command::new("cmd")
            .args(["/C", "ver"])
            .output()
        {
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

fn java_candidates() -> Vec<String> {
    let exe = if cfg!(target_os = "windows") {
        "java.exe"
    } else {
        "java"
    };
    let mut candidates = Vec::new();

    for env_name in ["SIGILNEST_JAVA_HOME", "GLYPH_JAVA_HOME", "JAVA_HOME"] {
        if let Some(home) = env::var_os(env_name) {
            push_if_file(&mut candidates, PathBuf::from(home).join("bin").join(exe));
        }
    }

    if let Some(path) = env::var_os("PATH") {
        for dir in env::split_paths(&path) {
            push_if_file(&mut candidates, dir.join(exe));
        }
    }

    let mut roots = platform_java_roots();
    for root in roots.drain(..) {
        walk_for_java(&root, exe, 0, &mut candidates);
    }

    candidates
}

fn platform_java_roots() -> Vec<PathBuf> {
    let home = env::var_os("HOME").map(PathBuf::from);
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
    }

    roots
}

fn walk_for_java(dir: &Path, exe: &str, depth: usize, out: &mut Vec<String>) {
    if depth > MAX_SCAN_DEPTH || out.len() >= MAX_CANDIDATES {
        return;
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
        if out.len() >= MAX_CANDIDATES {
            break;
        }
        let Ok(metadata) = fs::metadata(&path) else {
            continue;
        };
        if !metadata.is_dir() {
            continue;
        }

        push_if_file(out, path.join("bin").join(exe));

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

fn push_if_file(out: &mut Vec<String>, path: PathBuf) {
    if out.len() < MAX_CANDIDATES && path.is_file() {
        let value = path.to_string_lossy().into_owned();
        if !out.contains(&value) {
            out.push(value);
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
    open_path(url)
}

fn open_path(path: &str) -> std::io::Result<()> {
    if path.is_empty() || path.contains('\n') || path.contains('\r') || path.contains('\0') {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidInput,
            "open path must be non-empty and contain no control characters",
        ));
    }
    let (program, arg) = if cfg!(target_os = "macos") {
        ("open", path)
    } else if cfg!(target_os = "windows") {
        ("explorer", path)
    } else {
        ("xdg-open", path)
    };
    let mut child = Command::new(program)
        .arg(arg)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()?;
    std::thread::spawn(move || {
        let _ = child.wait();
    });
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn normalizes_minecraft_platform_names() {
        assert_eq!(normalize_mc_os("macos"), "osx");
        assert_eq!(normalize_mc_os("linux"), "linux");
        assert_eq!(normalize_mc_arch("aarch64"), "arm64");
        assert_eq!(normalize_mc_arch("x86_64"), "x86_64");
        assert_eq!(normalize_mc_arch("x86"), "x86");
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
    }

    #[test]
    fn walks_java_candidates_in_nested_roots() {
        let root = std::env::temp_dir().join(format!("sigilnest-platform-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        let exe = if cfg!(target_os = "windows") {
            "java.exe"
        } else {
            "java"
        };
        let jdk = root.join("vendor/jdk-25");
        fs::create_dir_all(jdk.join("bin")).unwrap();
        fs::write(jdk.join("bin").join(exe), b"").unwrap();
        fs::create_dir_all(root.join("not-a-jdk")).unwrap();

        let mut found = Vec::new();
        walk_for_java(&root, exe, 0, &mut found);
        assert!(found.contains(&jdk.join("bin").join(exe).to_string_lossy().into_owned()));
        assert_eq!(found.len(), 1);
        fs::remove_dir_all(&root).unwrap();
    }
}
