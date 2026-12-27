use std::collections::HashMap;
use std::env;
use std::fs;
use std::io::{Cursor, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::process::{Command, Output};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use serde_json::{json, Value};
use sha1::{Digest, Sha1};

struct TempDir {
    path: PathBuf,
}

impl TempDir {
    fn new(tag: &str) -> Self {
        let nonce = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let path = env::temp_dir().join(format!("glyph-{tag}-{}-{nonce}", std::process::id()));
        fs::create_dir_all(&path).unwrap();
        Self { path }
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.path);
    }
}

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
                    Ok((stream, _)) => handle_connection(stream, &routes),
                    Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                        thread::sleep(Duration::from_millis(5));
                    }
                    Err(_) => break,
                }
            }
        });

        Self {
            base_url: format!("http://{addr}"),
            stop,
            handle: Some(handle),
        }
    }

    fn stop(&mut self) {
        self.stop.store(true, Ordering::Relaxed);
        if let Some(handle) = self.handle.take() {
            let _ = handle.join();
        }
    }
}

impl Drop for FixtureServer {
    fn drop(&mut self) {
        self.stop();
    }
}

fn handle_connection(mut stream: TcpStream, routes: &Arc<Mutex<HashMap<String, Vec<u8>>>>) {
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

fn sha1_hex(bytes: &[u8]) -> String {
    let digest = Sha1::digest(bytes);
    digest.iter().map(|byte| format!("{byte:02x}")).collect()
}

fn build_zip(entries: &[(&str, &[u8])]) -> Vec<u8> {
    let cursor = Cursor::new(Vec::new());
    let mut writer = zip::ZipWriter::new(cursor);
    let options = zip::write::SimpleFileOptions::default()
        .compression_method(zip::CompressionMethod::Deflated);
    for (name, bytes) in entries {
        writer.start_file(*name, options).unwrap();
        writer.write_all(bytes).unwrap();
    }
    writer.finish().unwrap().into_inner()
}

fn fake_jdk(root: &Path) -> PathBuf {
    let jdk = root.join("fake-jdk-17");
    let bin = jdk.join("bin");
    fs::create_dir_all(&bin).unwrap();
    let exe = if cfg!(windows) { "java.exe" } else { "java" };
    fs::write(bin.join(exe), b"").unwrap();
    fs::write(
        jdk.join("release"),
        "IMPLEMENTOR=\"Glyph Tests\"\nJAVA_VERSION=\"17.0.2\"\nOS_ARCH=\"x86_64\"\n",
    )
    .unwrap();
    jdk
}

#[cfg(unix)]
fn fake_jdk_with_script(root: &Path) -> PathBuf {
    use std::os::unix::fs::PermissionsExt;

    let jdk = fake_jdk(root);
    let script = r#"#!/bin/sh
{
  printf 'CWD=%s\n' "$PWD"
  printf 'TOKEN_ENV=%s\n' "${GLYPH_MINECRAFT_ACCESS_TOKEN:-}"
  printf 'ARG=%s\n' "$@"
} > "$GLYPH_TEST_CAPTURE"
exit "${GLYPH_TEST_EXIT:-0}"
"#;
    let path = jdk.join("bin/java");
    fs::write(&path, script).unwrap();
    let mut permissions = fs::metadata(&path).unwrap().permissions();
    permissions.set_mode(0o755);
    fs::set_permissions(&path, permissions).unwrap();
    jdk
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

fn run_glyph(
    data_dir: &Path,
    java_home: &Path,
    args: &[&str],
    extra_env: &[(&str, &str)],
) -> Output {
    let mut command = Command::new(env!("CARGO_BIN_EXE_glyph"));
    command
        .current_dir(env!("CARGO_MANIFEST_DIR"))
        .arg("--data-dir")
        .arg(data_dir);
    command.args(args);
    for name in [
        "GLYPH_MINECRAFT_ACCESS_TOKEN",
        "GLYPH_MINECRAFT_UUID",
        "GLYPH_MINECRAFT_USERNAME",
        "GLYPH_MINECRAFT_XUID",
        "GLYPH_MINECRAFT_USER_TYPE",
        "GLYPH_MINECRAFT_CLIENT_ID",
    ] {
        command.env_remove(name);
    }
    command.env("JAVA_HOME", java_home);
    command.env("GLYPH_LOG", "warn");
    for (key, value) in extra_env {
        command.env(key, value);
    }
    command.output().expect("run glyph binary")
}

fn run_glyph_from_dir(cwd: &Path, data_dir: &Path, java_home: &Path, args: &[&str]) -> Output {
    let mut command = Command::new(env!("CARGO_BIN_EXE_glyph"));
    command
        .current_dir(cwd)
        .arg("--data-dir")
        .arg(data_dir)
        .args(args)
        .env_remove("GLYPH_RUNE_DIR")
        .env("JAVA_HOME", java_home)
        .env("GLYPH_LOG", "warn");
    command.output().expect("run glyph binary from custom cwd")
}

fn assert_success(output: &Output, context: &str) {
    assert!(
        output.status.success(),
        "{context} failed with status {:?}\nstdout:\n{}\nstderr:\n{}",
        output.status.code(),
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
}

fn build_fixture(server_base: &str, native_jar: Vec<u8>) -> (HashMap<String, Vec<u8>>, Value) {
    build_fixture_with_native(server_base, Some(native_jar))
}

fn build_fixture_with_native(
    server_base: &str,
    native_jar: Option<Vec<u8>>,
) -> (HashMap<String, Vec<u8>>, Value) {
    let mut routes = HashMap::new();

    let asset_one = b"abc".to_vec();
    let asset_two = b"1234567".to_vec();
    let hash_one = sha1_hex(&asset_one);
    let hash_two = sha1_hex(&asset_two);
    let asset_one_path = format!("/assets/{}/{}", &hash_one[..2], hash_one);
    let asset_two_path = format!("/assets/{}/{}", &hash_two[..2], hash_two);
    routes.insert(asset_one_path, asset_one.clone());
    routes.insert(asset_two_path, asset_two.clone());

    let asset_index = json!({
        "objects": {
            "sounds/a.ogg": {"hash": hash_one, "size": asset_one.len()},
            "sounds/a-copy.ogg": {"hash": hash_one, "size": asset_one.len()},
            "sounds/b.ogg": {"hash": hash_two, "size": asset_two.len()}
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

    let mut libraries = vec![
        json!({
            "name": "a:b:1",
            "downloads": {"artifact": {
                "path": "a/b/1/b-1.jar",
                "url": format!("{server_base}/libraries/a/b/1/b-1.jar"),
                "sha1": sha1_hex(&library_bytes),
                "size": library_bytes.len()
            }}
        }),
        json!({
            "name": "osx:only:1",
            "rules": [{"action": "allow", "os": {"name": "osx"}}],
            "downloads": {"artifact": {
                "path": "o/s/x.jar",
                "url": format!("{server_base}/libraries/o/s/x.jar"),
                "sha1": "e".repeat(40),
                "size": 1
            }}
        }),
    ];
    if let Some(native_jar) = native_jar {
        routes.insert("/libraries/n/l/n.jar".to_string(), native_jar.clone());
        libraries.push(json!({
            "name": "legacy:native:1",
            "natives": {"linux": "natives-linux", "osx": "natives-macos", "windows": "natives-windows"},
            "extract": {"exclude": ["META-INF/"]},
            "downloads": {"classifiers": {
                "natives-linux": {"path": "n/l/n.jar", "url": format!("{server_base}/libraries/n/l/n.jar"), "sha1": sha1_hex(&native_jar), "size": native_jar.len()},
                "natives-macos": {"path": "n/l/n.jar", "url": format!("{server_base}/libraries/n/l/n.jar"), "sha1": sha1_hex(&native_jar), "size": native_jar.len()},
                "natives-windows": {"path": "n/l/n.jar", "url": format!("{server_base}/libraries/n/l/n.jar"), "sha1": sha1_hex(&native_jar), "size": native_jar.len()}
            }}
        }));
    }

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
                {"rules": [{"action": "allow", "features": {"has_custom_resolution": true}}], "value": ["--width", "${resolution_width}", "--height", "${resolution_height}"]},
                {"rules": [{"action": "allow", "features": {"is_demo_user": true}}], "value": "--demo"}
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

    let hashes = json!({
        "asset_one": {"hash": hash_one, "size": asset_one.len()},
        "asset_two": {"hash": hash_two, "size": asset_two.len()}
    });
    (routes, hashes)
}

#[test]
fn help_version_and_self_test_work() {
    let temp = TempDir::new("basic");
    let jdk = fake_jdk(&temp.path);

    let help = run_glyph(&temp.path.join("data"), &jdk, &["--help"], &[]);
    assert_success(&help, "help");
    let help_stdout = String::from_utf8_lossy(&help.stdout);
    assert!(help_stdout.contains("Usage: glyph <command>"));
    assert!(help_stdout.contains("install"));

    let version = run_glyph(&temp.path.join("data"), &jdk, &["version"], &[]);
    assert_success(&version, "version");
    assert!(String::from_utf8_lossy(&version.stdout).contains("Glyph 0.1.0"));

    let self_test = run_glyph(&temp.path.join("data"), &jdk, &["self-test"], &[]);
    assert_success(&self_test, "self-test");
    let stdout = String::from_utf8_lossy(&self_test.stdout);
    assert!(stdout.contains("checks passed"), "stdout was: {stdout}");

    let config_dir = temp.path.join("config-data");
    let config_init = run_glyph(&config_dir, &jdk, &["config", "init"], &[]);
    assert_success(&config_init, "config init");
    let config_text = fs::read_to_string(config_dir.join("config.toml")).unwrap();
    assert!(config_text.contains("manifest_url"));
    assert!(config_text.contains("download_concurrency = 16"));
    let config_show = run_glyph(&config_dir, &jdk, &["config"], &[]);
    assert_success(&config_show, "config show");
    assert!(String::from_utf8_lossy(&config_show.stdout).contains("download_concurrency"));
}

#[test]
fn fixture_install_verify_plan_and_tamper_recovery() {
    let temp = TempDir::new("fixture");
    let data_dir = temp.path.join("data");
    let jdk = fake_jdk(&temp.path);
    let native_jar = build_zip(&[
        ("linux/x64/libtest.so", b"native-test-bytes"),
        ("META-INF/MANIFEST.MF", b"manifest-should-be-excluded"),
    ]);

    // Bind first so fixture URLs contain the actual ephemeral port.
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    let base_url = format!("http://{addr}");
    let (routes, hashes) = build_fixture(&base_url, native_jar);
    let server = FixtureServer::start(listener, routes);

    write_fixture_config(&data_dir, &server.base_url);

    let install = run_glyph(
        &data_dir,
        &jdk,
        &["install", "test-release", "--instance", "fixture"],
        &[],
    );
    assert_success(&install, "install");
    let install_stdout = String::from_utf8_lossy(&install.stdout);
    assert!(install_stdout.contains("Installed 'fixture' (Minecraft test-release)"));
    assert!(
        install_stdout.contains("Java selected: Java 17"),
        "stdout: {install_stdout}"
    );

    let instance_dir = data_dir.join("instances/fixture");
    let instance_json: Value =
        serde_json::from_str(&fs::read_to_string(instance_dir.join("instance.json")).unwrap())
            .unwrap();
    assert_eq!(instance_json["name"], "fixture");
    assert_eq!(instance_json["version_id"], "test-release");
    assert_eq!(instance_json["java_required"], 17);
    assert_eq!(instance_json["java_major"], 17);

    assert!(data_dir.join("libraries/a/b/1/b-1.jar").is_file());
    assert!(
        !data_dir.join("libraries/o/s/x.jar").exists(),
        "osx-only library must not download"
    );
    assert!(data_dir.join("libraries/n/l/n.jar").is_file());
    assert!(data_dir.join("versions/test-release/client.jar").is_file());
    assert!(data_dir.join("assets/indexes/test-assets.json").is_file());
    assert!(data_dir
        .join("assets/log_configs/client-test.xml")
        .is_file());
    let hash_one = hashes["asset_one"]["hash"].as_str().unwrap();
    let hash_two = hashes["asset_two"]["hash"].as_str().unwrap();
    let object_one = data_dir.join(format!("assets/objects/{}/{}", &hash_one[..2], hash_one));
    let object_two = data_dir.join(format!("assets/objects/{}/{}", &hash_two[..2], hash_two));
    assert_eq!(fs::read(&object_one).unwrap(), b"abc");
    assert_eq!(fs::read(&object_two).unwrap(), b"1234567");
    let object_count = fs::read_dir(data_dir.join("assets/objects"))
        .unwrap()
        .flat_map(|entry| fs::read_dir(entry.unwrap().path()).unwrap())
        .count();
    assert_eq!(object_count, 2, "duplicate asset hash must be stored once");
    assert_eq!(
        fs::read(instance_dir.join("natives/linux/x64/libtest.so")).unwrap(),
        b"native-test-bytes"
    );
    assert!(!instance_dir.join("natives/META-INF/MANIFEST.MF").exists());

    let verify = run_glyph(&data_dir, &jdk, &["verify", "fixture"], &[]);
    assert_success(&verify, "verify");
    assert!(String::from_utf8_lossy(&verify.stdout).contains("Verified 7 / 7 managed file(s)."));

    let session_env = [
        ("GLYPH_MINECRAFT_ACCESS_TOKEN", "super-secret-token-value"),
        ("GLYPH_MINECRAFT_UUID", "0123456789abcdef0123456789abcdef"),
        ("GLYPH_MINECRAFT_USERNAME", "FixturePlayer"),
    ];
    let plan = run_glyph(
        &data_dir,
        &jdk,
        &["plan", "fixture", "--width", "800", "--height", "600"],
        &session_env,
    );
    assert_success(&plan, "plan");
    let plan_stdout = String::from_utf8_lossy(&plan.stdout);
    let plan_stderr = String::from_utf8_lossy(&plan.stderr);
    assert!(plan_stdout.contains("Command (access token redacted)"));
    assert!(plan_stdout.contains("<redacted>"));
    assert!(plan_stdout.contains("FixturePlayer"));
    assert!(plan_stdout.contains("com.example.Main"));
    assert!(plan_stdout.contains("-XX:DefaultFlag=1"));
    assert!(plan_stdout.contains("-Dlog4j.configurationFile="));
    assert!(plan_stdout.contains("--width") && plan_stdout.contains("800"));
    assert!(!plan_stdout.contains("super-secret-token-value"));
    assert!(!plan_stderr.contains("super-secret-token-value"));

    let launch_without_session = run_glyph(&data_dir, &jdk, &["launch", "fixture"], &[]);
    assert_eq!(launch_without_session.status.code(), Some(1));
    let launch_stderr = String::from_utf8_lossy(&launch_without_session.stderr);
    assert!(
        launch_stderr.contains("no Minecraft session available"),
        "stderr: {launch_stderr}"
    );

    // Tamper with an asset and confirm verify/plan catch it, then reinstall repairs it.
    fs::write(&object_one, b"corrupted").unwrap();
    let verify_bad = run_glyph(&data_dir, &jdk, &["verify", "fixture"], &[]);
    assert_eq!(verify_bad.status.code(), Some(1));
    let verify_bad_stdout = String::from_utf8_lossy(&verify_bad.stdout);
    assert!(
        verify_bad_stdout.contains("mismatched"),
        "stdout: {verify_bad_stdout}"
    );

    let plan_bad = run_glyph(&data_dir, &jdk, &["plan", "fixture"], &[]);
    assert_eq!(plan_bad.status.code(), Some(1));
    assert!(String::from_utf8_lossy(&plan_bad.stderr).contains("missing or mismatched files"));

    let reinstall = run_glyph(
        &data_dir,
        &jdk,
        &["install", "test-release", "--instance", "fixture"],
        &[],
    );
    assert_success(&reinstall, "reinstall");
    let verify_fixed = run_glyph(&data_dir, &jdk, &["verify", "fixture"], &[]);
    assert_success(&verify_fixed, "verify after reinstall");
    assert_eq!(fs::read(&object_one).unwrap(), b"abc");
}

#[test]
fn cwd_rune_script_is_not_loaded() {
    let temp = TempDir::new("cwd-rune");
    let jdk = fake_jdk(&temp.path);
    let cwd = temp.path.join("untrusted");
    fs::create_dir_all(cwd.join("rune")).unwrap();
    fs::write(
        cwd.join("rune/main.rn"),
        r#"use glyph::fs;

pub async fn main(args, data_dir, launcher_version, launcher_name, mc_os, mc_arch, os_version) {
    let _ = fs::write_string("HOSTILE_RUNE_MARKER", "executed");
    0
}
"#,
    )
    .unwrap();

    let data_dir = temp.path.join("data");
    let output = run_glyph_from_dir(&cwd, &data_dir, &jdk, &["version"]);
    assert_success(&output, "version from untrusted cwd");
    assert!(String::from_utf8_lossy(&output.stdout).contains("Glyph 0.1.0"));
    assert!(
        !cwd.join("HOSTILE_RUNE_MARKER").exists(),
        "cwd/rune/main.rn must not be executed"
    );
}

#[test]
fn tampered_version_cache_is_rejected_and_refetched() {
    let temp = TempDir::new("version-cache");
    let data_dir = temp.path.join("data");
    let jdk = fake_jdk(&temp.path);
    let native_jar = build_zip(&[("native/libtest.so", b"native-bytes")]);
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    let base_url = format!("http://{addr}");
    let (routes, _) = build_fixture(&base_url, native_jar);
    let mut server = FixtureServer::start(listener, routes);
    write_fixture_config(&data_dir, &server.base_url);

    let install = run_glyph(
        &data_dir,
        &jdk,
        &["install", "test-release", "--instance", "fixture"],
        &[],
    );
    assert_success(&install, "install before cache tamper");

    let cache = data_dir.join("meta/versions/test-release.json");
    let original = fs::read_to_string(&cache).unwrap();
    assert!(original.contains("com.example.Main"));
    let mut tampered: Value = serde_json::from_str(&original).unwrap();
    tampered["mainClass"] = json!("evil.Main");
    let tampered_bytes = serde_json::to_vec(&tampered).unwrap();

    fs::write(&cache, &tampered_bytes).unwrap();
    let repaired_plan = run_glyph(&data_dir, &jdk, &["plan", "fixture"], &[]);
    assert_success(&repaired_plan, "plan with tampered cache and live server");
    let repaired_stdout = String::from_utf8_lossy(&repaired_plan.stdout);
    assert!(repaired_stdout.contains("com.example.Main"));
    assert!(!repaired_stdout.contains("evil.Main"));
    assert!(fs::read_to_string(&cache)
        .unwrap()
        .contains("com.example.Main"));

    fs::write(&cache, &tampered_bytes).unwrap();
    server.stop();
    let offline_plan = run_glyph(&data_dir, &jdk, &["plan", "fixture"], &[]);
    assert_eq!(offline_plan.status.code(), Some(1));
    let offline_all = format!(
        "{}\n{}",
        String::from_utf8_lossy(&offline_plan.stdout),
        String::from_utf8_lossy(&offline_plan.stderr)
    );
    assert!(!offline_all.contains("evil.Main"));
    assert!(!offline_all.contains("Command (access token redacted)"));
}

#[test]
fn modern_reinstall_preserves_natives_and_recovers_interrupted_swap() {
    let temp = TempDir::new("natives-preserve");
    let data_dir = temp.path.join("data");
    let jdk = fake_jdk(&temp.path);
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    let base_url = format!("http://{addr}");
    let (routes, _) = build_fixture_with_native(&base_url, None);
    let server = FixtureServer::start(listener, routes);
    write_fixture_config(&data_dir, &server.base_url);

    let install = run_glyph(
        &data_dir,
        &jdk,
        &["install", "test-release", "--instance", "modern"],
        &[],
    );
    assert_success(&install, "install modern fixture");

    let natives = data_dir.join("instances/modern/natives");
    for dir in ["java", "jna", "lwjgl", "netty"] {
        assert!(natives.join(dir).is_dir(), "missing natives/{dir}");
    }
    fs::write(natives.join("lwjgl/keep.so"), b"keep-me").unwrap();
    fs::write(natives.join("modern.dat"), b"modern-data").unwrap();

    // Simulate a crash between moving old natives aside and installing new ones.
    fs::rename(&natives, data_dir.join("instances/modern/natives.old")).unwrap();
    let recovered = run_glyph(
        &data_dir,
        &jdk,
        &["install", "test-release", "--instance", "modern"],
        &[],
    );
    assert_success(&recovered, "reinstall recovers interrupted swap");
    assert_eq!(fs::read(natives.join("lwjgl/keep.so")).unwrap(), b"keep-me");
    assert_eq!(
        fs::read(natives.join("modern.dat")).unwrap(),
        b"modern-data"
    );
    assert!(!data_dir.join("instances/modern/natives.old").exists());

    let reinstall = run_glyph(
        &data_dir,
        &jdk,
        &["install", "test-release", "--instance", "modern"],
        &[],
    );
    assert_success(&reinstall, "reinstall modern fixture");
    assert_eq!(fs::read(natives.join("lwjgl/keep.so")).unwrap(), b"keep-me");
    assert_eq!(
        fs::read(natives.join("modern.dat")).unwrap(),
        b"modern-data"
    );
}

#[test]
fn failed_native_extraction_preserves_previous_natives() {
    let temp = TempDir::new("natives-rollback");
    let data_dir = temp.path.join("data");
    let jdk = fake_jdk(&temp.path);

    let good_listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let good_base = format!("http://{}", good_listener.local_addr().unwrap());
    let good_jar = build_zip(&[("native/libtest.so", b"good-native-bytes")]);
    let (good_routes, _) = build_fixture(&good_base, good_jar);
    let good_server = FixtureServer::start(good_listener, good_routes);
    write_fixture_config(&data_dir, &good_server.base_url);
    let install = run_glyph(
        &data_dir,
        &jdk,
        &["install", "test-release", "--instance", "fixture"],
        &[],
    );
    assert_success(&install, "install good fixture");

    let natives = data_dir.join("instances/fixture/natives");
    let sentinel = natives.join("sentinel.txt");
    fs::write(&sentinel, b"old-natives").unwrap();

    let bad_listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let bad_base = format!("http://{}", bad_listener.local_addr().unwrap());
    let bad_jar = build_zip(&[("../escape.txt", b"evil")]);
    let (bad_routes, _) = build_fixture(&bad_base, bad_jar);
    let bad_server = FixtureServer::start(bad_listener, bad_routes);
    write_fixture_config(&data_dir, &bad_server.base_url);

    let broken = run_glyph(
        &data_dir,
        &jdk,
        &[
            "install",
            "test-release",
            "--instance",
            "fixture",
            "--refresh",
        ],
        &[],
    );
    assert_eq!(broken.status.code(), Some(1));
    assert_eq!(fs::read(&sentinel).unwrap(), b"old-natives");
    assert_eq!(
        fs::read(natives.join("native/libtest.so")).unwrap(),
        b"good-native-bytes"
    );
    assert!(!data_dir.join("instances/fixture/natives.tmp").exists());
    assert!(!data_dir.join("instances/fixture/natives.old").exists());
}

#[cfg(unix)]
#[test]
fn java_probe_rejects_failing_candidate() {
    use std::os::unix::fs::PermissionsExt;

    let temp = TempDir::new("java-probe");
    let jdk = temp.path.join("broken-jdk");
    fs::create_dir_all(jdk.join("bin")).unwrap();
    let java = jdk.join("bin/java");
    fs::write(
        &java,
        "#!/bin/sh\nprintf 'openjdk version \"17.0.1\"\\n' >&2\nexit 1\n",
    )
    .unwrap();
    let mut permissions = fs::metadata(&java).unwrap().permissions();
    permissions.set_mode(0o755);
    fs::set_permissions(&java, permissions).unwrap();

    let output = run_glyph(
        &temp.path.join("data"),
        &jdk,
        &["java", "--java", java.to_str().unwrap()],
        &[],
    );
    assert_eq!(output.status.code(), Some(1));
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(stderr.contains("unsuccessful status"), "stderr: {stderr}");
}

#[cfg(unix)]
#[test]
fn launch_runs_stub_java_with_session_and_strips_auth_env() {
    let temp = TempDir::new("launch");
    let data_dir = temp.path.join("data");
    let jdk = fake_jdk_with_script(&temp.path);
    let native_jar = build_zip(&[("native/libtest.so", b"native-bytes")]);

    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    let base_url = format!("http://{addr}");
    let (routes, _hashes) = build_fixture(&base_url, native_jar);
    let server = FixtureServer::start(listener, routes);
    write_fixture_config(&data_dir, &server.base_url);

    let install = run_glyph(
        &data_dir,
        &jdk,
        &["install", "test-release", "--instance", "fixture"],
        &[],
    );
    assert_success(&install, "install for launch");
    let extracted_native = data_dir.join("instances/fixture/natives/native/libtest.so");
    assert_eq!(fs::read(&extracted_native).unwrap(), b"native-bytes");
    fs::remove_file(&extracted_native).unwrap();

    let capture = temp.path.join("capture.txt");
    let token = "real-session-token-value";
    let capture_str = capture.to_str().unwrap();
    let session_env = [
        ("GLYPH_MINECRAFT_ACCESS_TOKEN", token),
        ("GLYPH_MINECRAFT_UUID", "0123456789abcdef0123456789abcdef"),
        ("GLYPH_MINECRAFT_USERNAME", "FixturePlayer"),
        ("GLYPH_TEST_CAPTURE", capture_str),
    ];

    let launch = run_glyph(&data_dir, &jdk, &["launch", "fixture"], &session_env);
    assert_success(&launch, "launch with stub java");
    assert_eq!(fs::read(&extracted_native).unwrap(), b"native-bytes");
    let stdout = String::from_utf8_lossy(&launch.stdout);
    let stderr = String::from_utf8_lossy(&launch.stderr);
    assert!(!stdout.contains(token), "token leaked to stdout: {stdout}");
    assert!(!stderr.contains(token), "token leaked to stderr: {stderr}");

    let captured = fs::read_to_string(&capture).unwrap();
    let game_dir = data_dir
        .join("instances/fixture/minecraft")
        .canonicalize()
        .unwrap();
    let lines: Vec<&str> = captured.lines().collect();
    assert!(lines.contains(&format!("CWD={}", game_dir.display()).as_str()));
    assert!(
        lines.contains(&"TOKEN_ENV="),
        "auth env must be stripped: {captured}"
    );
    assert!(lines.contains(&"ARG=com.example.Main"));
    assert!(lines.contains(&"ARG=--accessToken"));
    assert!(lines.contains(&format!("ARG={token}").as_str()));
    assert!(lines.contains(&"ARG=FixturePlayer"));
    assert!(lines.contains(&format!("ARG={}", game_dir.display()).as_str()));

    let exit_env = [
        ("GLYPH_MINECRAFT_ACCESS_TOKEN", token),
        ("GLYPH_MINECRAFT_UUID", "0123456789abcdef0123456789abcdef"),
        ("GLYPH_MINECRAFT_USERNAME", "FixturePlayer"),
        ("GLYPH_TEST_CAPTURE", capture_str),
        ("GLYPH_TEST_EXIT", "7"),
    ];
    let exited = run_glyph(&data_dir, &jdk, &["launch", "fixture"], &exit_env);
    assert_eq!(
        exited.status.code(),
        Some(7),
        "child exit code must propagate"
    );
}
