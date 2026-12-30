//! macOS architecture compatibility matrix tests (Apple Silicon, Intel, and
//! Rosetta 2 semantics) using deterministic local fake JDKs and an isolated
//! data directory. No external network access is used.
//!
//! Production behavior under test (`rune/java.rn`, `rune/launch_flow.rn`):
//! * Java runtime architecture compatibility is compared against the launcher
//!   *process* architecture (`platform::process_arch()` / `env["arch"]`), not
//!   the hardware architecture. An x86_64 launcher process under Rosetta 2 on
//!   Apple Silicon therefore requires an x86_64 JDK and rejects arm64.
//! * Managed runtimes (`.sigilnest-java.json` and legacy `.glyph-java.json`
//!   markers) whose marker or probed runtime architecture mismatches the
//!   launcher process architecture are listed as `[managed, needs repair]`
//!   and `java repair` refuses offline repair.
//! * Unmanaged/explicit `java --java <path>` candidates are not rejected by
//!   the probe; their normalized architecture is reported in the description
//!   (`Java <major> (<arch>) <path>`). On macOS the launch plan emits an
//!   architecture diagnostic (logged as a warning) when the selected runtime
//!   differs from the host process architecture.

use std::collections::HashMap;
use std::env;
use std::fs;
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::process::{Command, Output};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use serde_json::json;
use sha1::{Digest, Sha1};
use sha2::Sha256;

struct TempDir {
    path: PathBuf,
}

impl TempDir {
    fn new(tag: &str) -> Self {
        let nonce = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let path = env::temp_dir().join(format!(
            "sigilnest-arch-{tag}-{}-{nonce}",
            std::process::id()
        ));
        fs::create_dir_all(path.join("home/tmp")).unwrap();
        Self { path }
    }

    fn home(&self) -> PathBuf {
        self.path.join("home")
    }

    fn tmp(&self) -> PathBuf {
        self.path.join("home/tmp")
    }

    fn data_dir(&self) -> PathBuf {
        self.path.join("data")
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.path);
    }
}

fn normalize_arch(arch: &str) -> String {
    match arch.trim().to_ascii_lowercase().as_str() {
        "x86_64" | "amd64" | "x64" => "x86_64".to_string(),
        "aarch64" | "arm64" => "arm64".to_string(),
        "x86" | "i386" | "i586" | "i686" => "x86".to_string(),
        "arm" | "armv7" | "armv7l" => "arm32".to_string(),
        other => other.to_string(),
    }
}

/// Launcher process architecture token on supported hosts, mirroring
/// `platform::process_arch()` (derived from `std::env::consts::ARCH`).
fn host_process_arch() -> Option<&'static str> {
    match normalize_arch(env::consts::ARCH).as_str() {
        "x86_64" => Some("x86_64"),
        "arm64" => Some("arm64"),
        _ => None,
    }
}

fn other_arch(arch: &str) -> &'static str {
    if arch == "x86_64" {
        "arm64"
    } else {
        "x86_64"
    }
}

/// Raw `os.arch`/`OS_ARCH` spelling used by real JDKs; must normalize to the
/// `arm64`/`x86_64` token vocabulary.
fn raw_arch(arch: &str) -> &'static str {
    if arch == "x86_64" {
        "amd64"
    } else {
        "aarch64"
    }
}

fn java_exe_name() -> &'static str {
    if cfg!(windows) {
        "java.exe"
    } else {
        "java"
    }
}

fn sha1_hex(bytes: &[u8]) -> String {
    let digest = Sha1::digest(bytes);
    digest.iter().map(|byte| format!("{byte:02x}")).collect()
}

fn sha256_hex(bytes: &[u8]) -> String {
    let digest = <Sha256 as sha2::Digest>::digest(bytes);
    digest.iter().map(|byte| format!("{byte:02x}")).collect()
}

fn clear_project_env(command: &mut Command, temp: &TempDir, java_home: &Path) {
    let keys: Vec<std::ffi::OsString> = env::vars_os()
        .map(|(key, _)| key)
        .filter(|key| {
            let text = key.to_string_lossy();
            text.starts_with("SIGILNEST_") || text.starts_with("GLYPH_")
        })
        .collect();
    for key in keys {
        command.env_remove(key);
    }
    command.env("HOME", temp.home());
    command.env("TMPDIR", temp.tmp());
    command.env("TEMP", temp.tmp());
    command.env("TMP", temp.tmp());
    command.env("JAVA_HOME", java_home);
    command.env("SIGILNEST_LOG", "warn");
}

fn run_sigilnest(
    temp: &TempDir,
    data_dir: &Path,
    java_home: &Path,
    args: &[&str],
    extra_env: &[(&str, &str)],
) -> Output {
    let mut command = Command::new(env!("CARGO_BIN_EXE_sigilnest"));
    command
        .current_dir(env!("CARGO_MANIFEST_DIR"))
        .arg("--data-dir")
        .arg(data_dir);
    command.args(args);
    clear_project_env(&mut command, temp, java_home);
    for (key, value) in extra_env {
        command.env(key, value);
    }
    command.output().expect("run sigilnest binary")
}

fn assert_success(output: &Output, label: &str) {
    assert!(
        output.status.success(),
        "{label} failed (status {:?})\nstdout: {}\nstderr: {}",
        output.status.code(),
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
}

fn combined_output(output: &Output) -> String {
    format!(
        "{}\n{}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    )
}

fn listing_line(output: &Output, major: u32) -> String {
    let stdout = String::from_utf8_lossy(&output.stdout);
    let prefix = format!("Java {major} (");
    stdout
        .lines()
        .find(|line| line.starts_with(&prefix))
        .unwrap_or("")
        .to_string()
}

fn copy_helper(destination: &Path) {
    if let Some(parent) = destination.parent() {
        fs::create_dir_all(parent).unwrap();
    }
    fs::copy(env!("SIGILNEST_TEST_HELPER"), destination).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(destination, fs::Permissions::from_mode(0o755)).unwrap();
    }
}

fn create_fake_jdk(temp: &TempDir, name: &str, major: u32, release_arch: Option<&str>) -> PathBuf {
    let jdk = temp.path.join(name);
    let bin = jdk.join("bin");
    copy_helper(&bin.join(java_exe_name()));
    let mut release = format!(
        "IMPLEMENTOR=\"SigilNest Tests\"\nJAVA_VERSION=\"{major}.0.2\"\nOS_NAME=\"Mac OS X\"\n"
    );
    if let Some(arch) = release_arch {
        release.push_str(&format!("OS_ARCH=\"{arch}\"\n"));
    }
    fs::write(jdk.join("release"), release).unwrap();
    jdk
}

/// Realistic stderr/stdout content for `java -XshowSettings:properties -version`
/// as parsed by `rune/java.rn::property_value`/`quoted_version`.
fn properties_output(major: u32, probed_arch: &str) -> String {
    format!(
        "Property settings:\n\
         \x20   java.home = /opt/fake-jdk\n\
         \x20   java.version = {major}.0.2\n\
         \x20   java.vendor = SigilNest Tests\n\
         \x20   os.arch = {probed_arch}\n\
         \x20   os.name = Mac OS X\n\
         \x20   os.version = 15.0\n\
         openjdk version \"{major}.0.2\" 2026-01-01\n\
         OpenJDK Runtime Environment SigilNest Tests (build {major}.0.2+1)\n"
    )
}

fn jdk_java(jdk: &Path) -> PathBuf {
    jdk.join("bin").join(java_exe_name())
}

/// Builds a healthy managed runtime under `<data_dir>/java/<major>` with the
/// marker name, marker architecture, release OS_ARCH (optional), and probe
/// properties architecture requested. Hashes match the fixture files so only
/// the architecture checks under test can make it unhealthy.
fn create_managed_runtime(
    data_dir: &Path,
    major: u32,
    marker_arch: &str,
    release_arch: Option<&str>,
    marker_name: &str,
) -> PathBuf {
    let root = data_dir.join("java").join(major.to_string());
    let home = root.join("Contents").join("Home");
    let bin = home.join("bin");
    copy_helper(&bin.join(java_exe_name()));
    let mut release = format!(
        "IMPLEMENTOR=\"SigilNest Tests\"\nJAVA_VERSION=\"{major}.0.2\"\nOS_NAME=\"Mac OS X\"\n"
    );
    if let Some(arch) = release_arch {
        release.push_str(&format!("OS_ARCH=\"{arch}\"\n"));
    }
    fs::write(home.join("release"), &release).unwrap();
    let release_sha = sha256_hex(release.as_bytes());
    let exe_sha = sha256_hex(&fs::read(bin.join(java_exe_name())).unwrap());
    let marker = json!({
        "schema": 1,
        "major": major,
        "version": format!("{major}.0.2"),
        "vendor": "SigilNest Tests",
        "arch": marker_arch,
        "home": "Contents/Home",
        "executable": format!("bin/{}", java_exe_name()),
        "archive_url": format!("https://example.invalid/fake-jdk-{major}.tar.gz"),
        "archive_sha256": "0".repeat(64),
        "archive_size": 12345,
        "archive_format": "tar.gz",
        "file_count": 2,
        "release_sha256": release_sha,
        "executable_sha256": exe_sha
    });
    fs::write(
        root.join(marker_name),
        serde_json::to_string_pretty(&marker).unwrap(),
    )
    .unwrap();
    root
}

#[test]
fn matching_arch_probe_and_set_are_accepted() {
    let Some(host) = host_process_arch() else {
        return;
    };
    let temp = TempDir::new("matching");
    let data_dir = temp.data_dir();
    let jdk = create_fake_jdk(&temp, "jdk-41", 41, Some(raw_arch(host)));
    let java = jdk_java(&jdk);
    let java_text = java.to_string_lossy().into_owned();
    let props = properties_output(41, raw_arch(host));

    let probe = run_sigilnest(
        &temp,
        &data_dir,
        &jdk,
        &["java", "--java", &java_text],
        &[("SIGILNEST_TEST_STDOUT", &props)],
    );
    assert_success(&probe, "java --java matching architecture");
    let probe_stdout = String::from_utf8_lossy(&probe.stdout);
    assert!(
        probe_stdout
            .trim()
            .starts_with(&format!("Java 41 ({host}) ")),
        "expected normalized host architecture in probe output: {probe_stdout}"
    );

    let set = run_sigilnest(&temp, &data_dir, &jdk, &["java", "set", &java_text], &[]);
    assert_success(&set, "java set matching architecture");
    let set_stdout = String::from_utf8_lossy(&set.stdout);
    assert!(
        set_stdout.contains(&format!("Global Java set to Java 41 ({host}) ")),
        "unexpected java set output: {set_stdout}"
    );
    let config = fs::read_to_string(data_dir.join("config.toml")).unwrap();
    // Windows paths are written as TOML literal strings (single quotes), other
    // platforms as basic strings; assert the configured value either way.
    let java_path_line = config
        .lines()
        .find(|line| line.trim_start().starts_with("java_path ="))
        .unwrap_or_default();
    assert!(
        java_path_line.contains("jdk-41")
            && !java_path_line.ends_with("\"\"")
            && !java_path_line.ends_with("''"),
        "java_path should be set: {config}"
    );

    let clear = run_sigilnest(&temp, &data_dir, &jdk, &["java", "auto"], &[]);
    assert_success(&clear, "java auto");
    assert!(String::from_utf8_lossy(&clear.stdout).contains("Global Java override cleared"));
}

#[test]
fn probe_reads_os_arch_property_when_release_omits_arch() {
    let Some(host) = host_process_arch() else {
        return;
    };
    let other = other_arch(host);
    let temp = TempDir::new("properties");
    let data_dir = temp.data_dir();

    let matching = create_fake_jdk(&temp, "jdk-props-match", 42, None);
    let matching_java = jdk_java(&matching);
    let matching_java_text = matching_java.to_string_lossy().into_owned();
    let matching_props = properties_output(42, raw_arch(host));
    let matching_out = run_sigilnest(
        &temp,
        &data_dir,
        &matching,
        &["java", "--java", &matching_java_text],
        &[("SIGILNEST_TEST_STDOUT", &matching_props)],
    );
    assert_success(&matching_out, "properties probe matching arch");
    assert!(
        String::from_utf8_lossy(&matching_out.stdout)
            .trim()
            .starts_with(&format!("Java 42 ({host}) ")),
        "expected os.arch property normalized to host: {}",
        combined_output(&matching_out)
    );

    let mismatched = create_fake_jdk(&temp, "jdk-props-other", 43, None);
    let mismatched_java = jdk_java(&mismatched);
    let mismatched_java_text = mismatched_java.to_string_lossy().into_owned();
    let mismatched_props = properties_output(43, raw_arch(other));
    let mismatched_out = run_sigilnest(
        &temp,
        &data_dir,
        &mismatched,
        &["java", "--java", &mismatched_java_text],
        &[("SIGILNEST_TEST_STDOUT", &mismatched_props)],
    );
    assert_success(&mismatched_out, "properties probe other arch");
    assert!(
        String::from_utf8_lossy(&mismatched_out.stdout)
            .trim()
            .starts_with(&format!("Java 43 ({other}) ")),
        "expected os.arch property normalized to {other}: {}",
        combined_output(&mismatched_out)
    );
}

#[test]
fn explicit_unmanaged_mismatch_reports_arch_token_without_managed_flag() {
    let Some(host) = host_process_arch() else {
        return;
    };
    let other = other_arch(host);
    let temp = TempDir::new("unmanaged-mismatch");
    let data_dir = temp.data_dir();
    let jdk = create_fake_jdk(&temp, "jdk-43", 43, Some(raw_arch(other)));
    let java = jdk_java(&jdk);
    let java_text = java.to_string_lossy().into_owned();

    // Explicit --java candidates are probed and described, not rejected:
    // the process-architecture enforcement path for the launcher is managed
    // runtimes (needs-repair) plus launch-plan diagnostics on macOS.
    let probe = run_sigilnest(&temp, &data_dir, &jdk, &["java", "--java", &java_text], &[]);
    assert_success(&probe, "java --java mismatched unmanaged runtime");
    let stdout = String::from_utf8_lossy(&probe.stdout);
    assert!(
        stdout.trim().starts_with(&format!("Java 43 ({other}) ")),
        "mismatched runtime must report its own normalized architecture: {stdout}"
    );

    // Discovered (unmanaged) runtime: listed with architecture token and no
    // managed needs-repair marker.
    let listing = run_sigilnest(&temp, &data_dir, &jdk, &["java"], &[]);
    assert_success(&listing, "java listing with unmanaged mismatched runtime");
    let line = listing_line(&listing, 43);
    assert!(
        line.contains(&format!("Java 43 ({other}) ")),
        "expected unmanaged listing with normalized arch: {line}\n{}",
        combined_output(&listing)
    );
    assert!(
        !line.contains("[managed"),
        "unmanaged runtime must not carry a managed flag: {line}"
    );
}

#[test]
fn managed_matching_runtime_is_healthy_and_repairs_healthy() {
    let Some(host) = host_process_arch() else {
        return;
    };
    let temp = TempDir::new("managed-match");
    let data_dir = temp.data_dir();
    create_managed_runtime(
        &data_dir,
        51,
        host,
        Some(raw_arch(host)),
        ".sigilnest-java.json",
    );
    let jdk = create_fake_jdk(&temp, "jdk-fallback", 17, Some(raw_arch(host)));

    let listing = run_sigilnest(&temp, &data_dir, &jdk, &["java"], &[]);
    assert_success(&listing, "java listing with matching managed runtime");
    let line = listing_line(&listing, 51);
    assert!(
        line.contains(&format!("Java 51 ({host}) ")) && line.ends_with(" [managed]"),
        "expected healthy matching managed runtime, got: {line}\n{}",
        combined_output(&listing)
    );
    assert!(
        !line.contains("needs repair"),
        "healthy matching runtime must not need repair: {line}"
    );

    let offline = run_sigilnest(
        &temp,
        &data_dir,
        &jdk,
        &["config", "set", "offline_mode", "true"],
        &[],
    );
    assert_success(&offline, "enable offline mode");
    let repair = run_sigilnest(&temp, &data_dir, &jdk, &["java", "repair", "51"], &[]);
    assert_success(&repair, "java repair healthy runtime");
    assert!(
        String::from_utf8_lossy(&repair.stdout).contains("Managed Java 51 runtime is healthy"),
        "expected healthy repair confirmation: {}",
        combined_output(&repair)
    );
}

#[test]
fn managed_marker_arch_mismatch_needs_repair() {
    let Some(host) = host_process_arch() else {
        return;
    };
    let other = other_arch(host);
    let temp = TempDir::new("managed-marker-mismatch");
    let data_dir = temp.data_dir();
    create_managed_runtime(
        &data_dir,
        52,
        other,
        Some(raw_arch(other)),
        ".sigilnest-java.json",
    );
    let jdk = create_fake_jdk(&temp, "jdk-fallback", 17, Some(raw_arch(host)));

    let listing = run_sigilnest(&temp, &data_dir, &jdk, &["java"], &[]);
    assert_success(&listing, "java listing with marker mismatch");
    let line = listing_line(&listing, 52);
    assert!(
        line.contains(&format!("Java 52 ({other}) ")) && line.ends_with(" [managed, needs repair]"),
        "expected marker arch mismatch flagged needs repair, got: {line}\n{}",
        combined_output(&listing)
    );

    let offline = run_sigilnest(
        &temp,
        &data_dir,
        &jdk,
        &["config", "set", "offline_mode", "true"],
        &[],
    );
    assert_success(&offline, "enable offline mode");
    let repair = run_sigilnest(&temp, &data_dir, &jdk, &["java", "repair", "52"], &[]);
    assert_eq!(
        repair.status.code(),
        Some(1),
        "needs-repair runtime must not repair offline: {}",
        combined_output(&repair)
    );
    assert!(
        combined_output(&repair).contains(
            "offline mode is enabled; repairing a managed Java runtime requires network access"
        ),
        "mismatched runtime should be treated as needs-repair: {}",
        combined_output(&repair)
    );
}

#[test]
fn managed_probed_arch_mismatch_needs_repair() {
    let Some(host) = host_process_arch() else {
        return;
    };
    let other = other_arch(host);
    let temp = TempDir::new("managed-probe-mismatch");
    let data_dir = temp.data_dir();
    // Marker claims host architecture; release omits OS_ARCH and the runtime
    // probe reports the opposite os.arch, so only execution can catch it.
    create_managed_runtime(&data_dir, 53, host, None, ".sigilnest-java.json");
    let jdk = create_fake_jdk(&temp, "jdk-fallback", 17, Some(raw_arch(host)));
    let props = properties_output(53, raw_arch(other));

    let listing = run_sigilnest(
        &temp,
        &data_dir,
        &jdk,
        &["java"],
        &[("SIGILNEST_TEST_STDOUT", &props)],
    );
    assert_success(&listing, "java listing with probed arch mismatch");
    let line = listing_line(&listing, 53);
    assert!(
        line.contains(&format!("Java 53 ({other}) ")) && line.ends_with(" [managed, needs repair]"),
        "expected probe-reported arch mismatch flagged needs repair, got: {line}\n{}",
        combined_output(&listing)
    );
}

#[test]
fn legacy_glyph_marker_arch_is_checked() {
    let Some(host) = host_process_arch() else {
        return;
    };
    let other = other_arch(host);
    let temp = TempDir::new("legacy-marker");
    let data_dir = temp.data_dir();
    create_managed_runtime(
        &data_dir,
        61,
        host,
        Some(raw_arch(host)),
        ".glyph-java.json",
    );
    create_managed_runtime(
        &data_dir,
        62,
        other,
        Some(raw_arch(other)),
        ".glyph-java.json",
    );
    let jdk = create_fake_jdk(&temp, "jdk-fallback", 17, Some(raw_arch(host)));

    let listing = run_sigilnest(&temp, &data_dir, &jdk, &["java"], &[]);
    assert_success(&listing, "java listing with legacy markers");
    let matching = listing_line(&listing, 61);
    assert!(
        matching.contains(&format!("Java 61 ({host}) ")) && matching.ends_with(" [managed]"),
        "legacy matching marker should be healthy: {matching}\n{}",
        combined_output(&listing)
    );
    let mismatched = listing_line(&listing, 62);
    assert!(
        mismatched.contains(&format!("Java 62 ({other}) "))
            && mismatched.ends_with(" [managed, needs repair]"),
        "legacy mismatched marker should need repair: {mismatched}\n{}",
        combined_output(&listing)
    );
}

#[test]
fn runtime_arch_compatibility_uses_process_arch_for_rosetta_rule() {
    let Some(host) = host_process_arch() else {
        return;
    };
    // Process architecture, not hardware architecture, decides Java runtime
    // compatibility. On an x86_64 process (including Rosetta 2 on Apple
    // Silicon) x86_64 Java is accepted even on arm64 hardware; on a native
    // arm64 process the reverse holds. This test asserts both directions via
    // the process arch token on every host.
    let other = other_arch(host);
    let temp = TempDir::new("process-arch-rule");
    let data_dir = temp.data_dir();
    create_managed_runtime(
        &data_dir,
        71,
        host,
        Some(raw_arch(host)),
        ".sigilnest-java.json",
    );
    create_managed_runtime(
        &data_dir,
        72,
        other,
        Some(raw_arch(other)),
        ".sigilnest-java.json",
    );
    let jdk = create_fake_jdk(&temp, "jdk-fallback", 17, Some(raw_arch(host)));

    let listing = run_sigilnest(&temp, &data_dir, &jdk, &["java"], &[]);
    assert_success(&listing, "java listing for process-arch rule");
    let accepted = listing_line(&listing, 71);
    assert!(
        accepted.contains(&format!("Java 71 ({host}) ")) && accepted.ends_with(" [managed]"),
        "runtime matching launcher process arch must be accepted: {accepted}\n{}",
        combined_output(&listing)
    );
    let rejected = listing_line(&listing, 72);
    assert!(
        rejected.contains(&format!("Java 72 ({other}) "))
            && rejected.ends_with(" [managed, needs repair]"),
        "runtime not matching launcher process arch must be flagged: {rejected}\n{}",
        combined_output(&listing)
    );
}

#[cfg(target_os = "macos")]
#[test]
fn macos_process_arch_matches_uname_m() {
    let Some(host) = host_process_arch() else {
        return;
    };
    let output = Command::new("uname").arg("-m").output().unwrap();
    assert!(output.status.success(), "uname -m failed");
    let uname_token = normalize_arch(String::from_utf8_lossy(&output.stdout).trim());
    assert_eq!(
        uname_token, host,
        "uname -m must report the launcher process architecture (x86_64 under Rosetta, arm64 native)"
    );
}

// --- Minimal local fixture server for plan/launch diagnostics --------------

struct FixtureServer {
    base_url: String,
    stop: Arc<AtomicBool>,
    handle: Option<thread::JoinHandle<()>>,
}

impl FixtureServer {
    fn start(listener: TcpListener, routes: HashMap<String, Vec<u8>>) -> Self {
        listener.set_nonblocking(true).unwrap();
        let addr = listener.local_addr().unwrap();
        let routes = Arc::new(Mutex::new(routes));
        let stop = Arc::new(AtomicBool::new(false));
        let stop_thread = Arc::clone(&stop);
        let handle = thread::spawn(move || {
            while !stop_thread.load(Ordering::Relaxed) {
                match listener.accept() {
                    Ok((stream, _)) => {
                        if stop_thread.load(Ordering::Relaxed) {
                            break;
                        }
                        let routes = Arc::clone(&routes);
                        thread::spawn(move || handle_connection(stream, &routes));
                    }
                    Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                        thread::sleep(Duration::from_millis(5));
                    }
                    Err(error) if error.kind() == std::io::ErrorKind::Interrupted => {}
                    Err(_) => {
                        if stop_thread.load(Ordering::Relaxed) {
                            break;
                        }
                        thread::sleep(Duration::from_millis(5));
                    }
                }
            }
        });
        Self {
            base_url: format!("http://{addr}"),
            stop,
            handle: Some(handle),
        }
    }
}

impl Drop for FixtureServer {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Relaxed);
        if let Some(handle) = self.handle.take() {
            let _ = handle.join();
        }
    }
}

fn handle_connection(mut stream: TcpStream, routes: &Arc<Mutex<HashMap<String, Vec<u8>>>>) {
    let _ = stream.set_nonblocking(false);
    let _ = stream.set_read_timeout(Some(Duration::from_secs(2)));
    let mut buffer = [0u8; 4096];
    let mut request = Vec::new();
    loop {
        match stream.read(&mut buffer) {
            Ok(0) => return,
            Ok(read) => {
                request.extend_from_slice(&buffer[..read]);
                if request.windows(4).any(|window| window == b"\r\n\r\n") {
                    break;
                }
            }
            Err(_) => return,
        }
    }
    let text = String::from_utf8_lossy(&request);
    let path = text
        .lines()
        .next()
        .and_then(|line| line.split_whitespace().nth(1))
        .unwrap_or("/")
        .split('?')
        .next()
        .unwrap_or("/")
        .to_string();

    let body = routes.lock().unwrap().get(&path).cloned();
    let response = match body {
        Some(bytes) => {
            let mut response = format!(
                "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                bytes.len()
            )
            .into_bytes();
            response.extend_from_slice(&bytes);
            response
        }
        None => {
            b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".to_vec()
        }
    };
    let _ = stream.write_all(&response);
    let _ = stream.flush();
}

fn fixture_routes(server_base: &str) -> HashMap<String, Vec<u8>> {
    let mut routes = HashMap::new();

    let asset_one = b"abc".to_vec();
    let hash_one = sha1_hex(&asset_one);
    let asset_one_path = format!("/assets/{}/{}", &hash_one[..2], hash_one);
    routes.insert(asset_one_path, asset_one.clone());

    let asset_index = json!({
        "objects": {
            "sounds/a.ogg": {"hash": hash_one, "size": asset_one.len()}
        }
    });
    let asset_index_bytes = serde_json::to_vec(&asset_index).unwrap();
    routes.insert("/assets.json".to_string(), asset_index_bytes.clone());

    let client_bytes = b"fixture-client-jar".to_vec();
    let library_bytes = b"fixture-library-jar".to_vec();
    let logging_bytes = b"<Configuration/>".to_vec();
    routes.insert("/client.jar".to_string(), client_bytes.clone());
    routes.insert(
        "/libraries/a/b/1/b-1.jar".to_string(),
        library_bytes.clone(),
    );
    routes.insert("/logs/client.xml".to_string(), logging_bytes.clone());

    let libraries = vec![json!({
        "name": "a:b:1",
        "downloads": {"artifact": {
            "path": "a/b/1/b-1.jar",
            "url": format!("{server_base}/libraries/a/b/1/b-1.jar"),
            "sha1": sha1_hex(&library_bytes),
            "size": library_bytes.len()
        }}
    })];

    let version = json!({
        "id": "test-release",
        "type": "release",
        "mainClass": "com.example.Main",
        "javaVersion": {"majorVersion": 17},
        "assetIndex": {
            "id": "test-assets",
            "url": format!("{server_base}/assets.json"),
            "sha1": sha1_hex(&asset_index_bytes),
            "size": asset_index_bytes.len()
        },
        "downloads": {
            "client": {
                "url": format!("{server_base}/client.jar"),
                "sha1": sha1_hex(&client_bytes),
                "size": client_bytes.len()
            }
        },
        "logging": {
            "client": {
                "argument": "-Dlog4j.configurationFile=${path}",
                "file": {
                    "id": "client-test.xml",
                    "url": format!("{server_base}/logs/client.xml"),
                    "sha1": sha1_hex(&logging_bytes),
                    "size": logging_bytes.len()
                }
            }
        },
        "arguments": {
            "default-user-jvm": ["-XX:DefaultFlag=1"],
            "jvm": [
                "-Djava.library.path=${natives_directory}",
                "-cp",
                "${classpath}"
            ],
            "game": [
                "--username", "${auth_player_name}",
                "--version", "${version_name}",
                "--gameDir", "${game_directory}",
                "--assetsDir", "${assets_root}",
                "--assetIndex", "${assets_index_name}",
                "--uuid", "${auth_uuid}",
                "--accessToken", "${auth_access_token}",
                "--clientId", "${clientid}",
                "--xuid", "${auth_xuid}"
            ]
        },
        "libraries": libraries
    });
    let version_bytes = serde_json::to_vec(&version).unwrap();
    routes.insert("/version.json".to_string(), version_bytes.clone());

    let manifest = json!({
        "latest": {"release": "test-release", "snapshot": "test-release"},
        "versions": [{
            "id": "test-release",
            "type": "release",
            "url": format!("{server_base}/version.json"),
            "time": "2026-01-01T00:00:00+00:00",
            "releaseTime": "2026-01-01T00:00:00+00:00",
            "sha1": sha1_hex(&version_bytes),
            "complianceLevel": 1
        }]
    });
    routes.insert(
        "/manifest.json".to_string(),
        serde_json::to_vec(&manifest).unwrap(),
    );
    routes
}

fn write_fixture_config(data_dir: &Path, base_url: &str) {
    fs::create_dir_all(data_dir).unwrap();
    fs::write(
        data_dir.join("config.toml"),
        format!(
            "manifest_url = \"{base_url}/manifest.json\"\n\
             resource_base_url = \"{base_url}/assets\"\n\
             download_concurrency = 4\n\
             download_retries = 1\n\
             http_timeout_secs = 10\n\
             download_timeout_secs = 30\n\
             java_path = \"\"\n\
             jvm_args = []\n\
             verify_on_launch = true\n"
        ),
    )
    .unwrap();
}

#[test]
fn plan_reports_runtime_arch_and_warns_on_macos() {
    let Some(host) = host_process_arch() else {
        return;
    };
    let other = other_arch(host);
    let temp = TempDir::new("plan-arch");
    let data_dir = temp.data_dir();
    let matching = create_fake_jdk(&temp, "jdk-match", 17, Some(raw_arch(host)));
    let mismatched = create_fake_jdk(&temp, "jdk-other", 17, Some(raw_arch(other)));

    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    let base_url = format!("http://{addr}");
    let routes = fixture_routes(&base_url);
    let server = FixtureServer::start(listener, routes);
    write_fixture_config(&data_dir, &server.base_url);

    let install = run_sigilnest(
        &temp,
        &data_dir,
        &matching,
        &["install", "test-release", "--instance", "fixture"],
        &[],
    );
    assert_success(&install, "fixture install");

    let matching_java = jdk_java(&matching).to_string_lossy().into_owned();
    let mismatched_java = jdk_java(&mismatched).to_string_lossy().into_owned();
    let session_env = [
        ("SIGILNEST_MINECRAFT_ACCESS_TOKEN", "fixture-token-value"),
        (
            "SIGILNEST_MINECRAFT_UUID",
            "0123456789abcdef0123456789abcdef",
        ),
        ("SIGILNEST_MINECRAFT_USERNAME", "FixturePlayer"),
    ];

    let plan_matching = run_sigilnest(
        &temp,
        &data_dir,
        &matching,
        &["plan", "fixture", "--java", &matching_java],
        &session_env,
    );
    assert_success(&plan_matching, "plan with matching runtime arch");
    let matching_stdout = String::from_utf8_lossy(&plan_matching.stdout);
    assert!(
        matching_stdout.contains(&format!("Java: Java 17 ({host}) ")),
        "matching plan should report host arch: {matching_stdout}"
    );
    assert!(
        !matching_stdout.contains("fixture-token-value"),
        "plan must redact the access token"
    );

    let plan_mismatched = run_sigilnest(
        &temp,
        &data_dir,
        &matching,
        &["plan", "fixture", "--java", &mismatched_java],
        &session_env,
    );
    assert_success(&plan_mismatched, "plan with mismatched runtime arch");
    let mismatched_stdout = String::from_utf8_lossy(&plan_mismatched.stdout);
    assert!(
        mismatched_stdout.contains(&format!("Java: Java 17 ({other}) ")),
        "plan should report selected runtime architecture token: {mismatched_stdout}"
    );
    assert!(
        !mismatched_stdout.contains("fixture-token-value"),
        "plan must redact the access token"
    );

    #[cfg(target_os = "macos")]
    {
        let matching_stderr = String::from_utf8_lossy(&plan_matching.stderr);
        assert!(
            !matching_stderr.contains("differs from this macOS host architecture"),
            "matching runtime must not emit a macOS architecture warning: {matching_stderr}"
        );
        let mismatched_stderr = String::from_utf8_lossy(&plan_mismatched.stderr);
        let expected = format!(
            "selected Java runtime architecture '{other}' differs from this macOS host architecture '{host}'"
        );
        assert!(
            mismatched_stderr.contains(&expected),
            "mismatched runtime must emit the macOS architecture diagnostic: {mismatched_stderr}"
        );
        if host == "arm64" && other == "x86_64" {
            assert!(
                mismatched_stderr.contains("Rosetta 2"),
                "arm64 launcher with x86_64 Java should mention Rosetta 2: {mismatched_stderr}"
            );
        }
    }
}
