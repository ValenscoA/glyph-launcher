#![allow(dead_code)]

use std::collections::{HashMap, HashSet};
use std::env;
use std::fs;
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Output, Stdio};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use serde_json::{json, Value};

pub const BUNDLED_CLIENT_ID: &str = "5754860b-7eec-470b-9c2f-87a49f5e1160";
pub const TEST_CLIENT_ID: &str = "00001111-aaaa-2222-bbbb-3333cccc4444";
pub const CUSTOM_CLIENT_ID: &str = "11111111-aaaa-2222-bbbb-3333cccc4444";

pub const TEST_UUID: &str = "0123456789abcdef0123456789abcdef";
pub const TEST_UUID_B: &str = "fedcba9876543210fedcba9876543210";
pub const TEST_UUID_C: &str = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";

pub const OFFLINE_STEVE_UUID: &str = "5627dd98e6be3c21b8a8e92344183641";
pub const OFFLINE_ALEX_UUID: &str = "36532b5ec4423dbba24cc7e55d0f979a";

pub const SECRET_MARKERS: &[&str] = &[
    "test-device-code-secret",
    "ms-access-secret",
    "ms-access-refreshed",
    "ms-refresh-secret",
    "ms-refresh-rotated",
    "mc-access-secret",
    "mc-access-refreshed-token",
    "xsts-token-secret",
    "xbl-token-secret",
    "mock-response-body-secret",
];

static TEMP_COUNTER: AtomicUsize = AtomicUsize::new(0);

pub struct TempDir {
    path: PathBuf,
}

impl TempDir {
    pub fn new(tag: &str) -> Self {
        let nonce = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let seq = TEMP_COUNTER.fetch_add(1, Ordering::Relaxed);
        let path = env::temp_dir().join(format!(
            "sigilnest-auth-{tag}-{}-{nonce}-{seq}",
            std::process::id()
        ));
        fs::create_dir_all(&path).unwrap();
        Self { path }
    }

    pub fn path(&self) -> &Path {
        &self.path
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.path);
    }
}

pub fn sha1_hex(bytes: &[u8]) -> String {
    use sha1::Digest;
    let digest = sha1::Sha1::digest(bytes);
    digest.iter().map(|byte| format!("{byte:02x}")).collect()
}

pub fn sha256_hex(bytes: &[u8]) -> String {
    use sha2::Digest;
    let digest = sha2::Sha256::digest(bytes);
    digest.iter().map(|byte| format!("{byte:02x}")).collect()
}

pub fn keyring_file(dir: &Path, service: &str, account: &str) -> PathBuf {
    let mut bytes = service.as_bytes().to_vec();
    bytes.push(0);
    bytes.extend_from_slice(account.as_bytes());
    dir.join(format!("{}.secret", sha1_hex(&bytes)))
}

pub fn portable_keyring_service(portable_root: &Path) -> String {
    let canonical = fs::canonicalize(portable_root).unwrap_or_else(|_| portable_root.to_path_buf());
    format!(
        "sigilnest-portable-{}",
        sha256_hex(canonical.to_string_lossy().as_bytes())
    )
}

pub fn escape_toml(value: &str) -> String {
    value.replace('\\', "\\\\").replace('"', "\\\"")
}

pub fn clear_project_env(command: &mut Command) {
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
}

pub fn run_binary(program: &Path, cwd: &Path, args: &[&str], extra_env: &[(&str, &str)]) -> Output {
    let mut command = Command::new(program);
    command.current_dir(cwd).args(args);
    clear_project_env(&mut command);
    command.env("SIGILNEST_LOG", "warn");
    for (key, value) in extra_env {
        command.env(key, value);
    }
    command.output().expect("run binary")
}

pub fn wait_child(mut child: Child, timeout: Duration, label: &str) -> Output {
    let deadline = Instant::now() + timeout;
    loop {
        match child.try_wait() {
            Ok(Some(_)) => return child.wait_with_output().expect("collect child output"),
            Ok(None) => {
                if Instant::now() >= deadline {
                    let _ = child.kill();
                    let _ = child.wait();
                    panic!("{label} did not finish within {timeout:?}");
                }
                thread::sleep(Duration::from_millis(20));
            }
            Err(error) => panic!("{label} wait failed: {error}"),
        }
    }
}

pub fn assert_success(output: &Output, context: &str) {
    assert!(
        output.status.success(),
        "{context} failed with status {:?}\nstdout:\n{}\nstderr:\n{}",
        output.status.code(),
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
}

pub fn assert_no_secrets(text: &str, label: &str) {
    for secret in SECRET_MARKERS {
        assert!(
            !text.contains(secret),
            "{label} leaked secret marker {secret}: {text}"
        );
    }
}

pub fn assert_output_clean(output: &Output, label: &str) {
    assert_no_secrets(&String::from_utf8_lossy(&output.stdout), label);
    assert_no_secrets(&String::from_utf8_lossy(&output.stderr), label);
}

pub fn scan_dir_for_secrets(dir: &Path, label: &str) {
    let entries = match fs::read_dir(dir) {
        Ok(entries) => entries,
        Err(_) => return,
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if path.is_dir() {
            scan_dir_for_secrets(&path, label);
        } else if let Ok(text) = fs::read_to_string(&path) {
            assert_no_secrets(&text, &format!("{label} ({})", path.display()));
        }
    }
}

pub fn microsoft_account(uuid: &str, name: &str, client_id: &str) -> Value {
    json!({
        "account_type": "microsoft",
        "account_id": uuid,
        "uuid": uuid,
        "name": name,
        "xuid": "1234567890123456",
        "user_type": "msa",
        "client_id": client_id,
        "minecraft_expires_at": 0,
        "owned_minecraft": true,
        "needs_reauth": false,
        "added_at": 1000,
        "skin_url": "",
        "skin_variant": ""
    })
}

pub fn offline_account(name: &str, uuid: &str) -> Value {
    json!({
        "account_type": "offline",
        "account_id": uuid,
        "uuid": uuid,
        "name": name,
        "xuid": "",
        "user_type": "offline",
        "client_id": "",
        "minecraft_expires_at": 0,
        "owned_minecraft": false,
        "needs_reauth": false,
        "added_at": 1000,
        "skin_url": "",
        "skin_variant": ""
    })
}

pub fn store_value(active: &str, accounts: Vec<Value>) -> Value {
    json!({
        "schema": 2,
        "active": active,
        "accounts": accounts
    })
}

pub struct TestEnv {
    pub temp: TempDir,
    pub data_dir: PathBuf,
    pub keyring_dir: PathBuf,
    pub jdk: PathBuf,
}

impl TestEnv {
    pub fn new(tag: &str) -> Self {
        let temp = TempDir::new(tag);
        let data_dir = temp.path().join("data");
        let keyring_dir = temp.path().join("keyring");
        fs::create_dir_all(&data_dir).unwrap();
        fs::create_dir_all(&keyring_dir).unwrap();
        let jdk = temp.path().join("jdk");
        let bin = jdk.join("bin");
        fs::create_dir_all(&bin).unwrap();
        let java = bin.join(if cfg!(windows) { "java.exe" } else { "java" });
        fs::copy(env!("SIGILNEST_TEST_HELPER"), &java).unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mut permissions = fs::metadata(&java).unwrap().permissions();
            permissions.set_mode(0o755);
            fs::set_permissions(&java, permissions).unwrap();
        }
        fs::write(
            jdk.join("release"),
            format!(
                "IMPLEMENTOR=\"SigilNest Tests\"\nJAVA_VERSION=\"17.0.2\"\nOS_ARCH=\"{}\"\n",
                env::consts::ARCH
            ),
        )
        .unwrap();
        Self {
            temp,
            data_dir,
            keyring_dir,
            jdk,
        }
    }

    pub fn data_dir(&self) -> &Path {
        &self.data_dir
    }

    pub fn keyring_dir(&self) -> &Path {
        &self.keyring_dir
    }

    pub fn java_path(&self) -> PathBuf {
        self.jdk
            .join("bin")
            .join(if cfg!(windows) { "java.exe" } else { "java" })
    }

    fn command(&self, args: &[&str], extra_env: &[(&str, &str)]) -> Command {
        let mut command = Command::new(env!("CARGO_BIN_EXE_sigilnest"));
        command
            .current_dir(env!("CARGO_MANIFEST_DIR"))
            .arg("--data-dir")
            .arg(&self.data_dir)
            .args(args);
        clear_project_env(&mut command);
        command.env("JAVA_HOME", &self.jdk);
        command.env("SIGILNEST_LOG", "warn");
        for (key, value) in extra_env {
            command.env(key, value);
        }
        command
    }

    pub fn run(&self, args: &[&str], extra_env: &[(&str, &str)]) -> Output {
        self.command(args, extra_env)
            .output()
            .expect("run sigilnest binary")
    }

    pub fn spawn(&self, args: &[&str], extra_env: &[(&str, &str)]) -> Child {
        let mut command = self.command(args, extra_env);
        command
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        command.spawn().expect("spawn sigilnest binary")
    }

    pub fn config_toml(&self, client_id: Option<&str>) -> String {
        let java_path = escape_toml(&self.java_path().to_string_lossy());
        let mut text = format!(
            "manifest_url = \"http://127.0.0.1:1/manifest.json\"\n\
             resource_base_url = \"http://127.0.0.1:1/assets\"\n\
             libraries_url = \"http://127.0.0.1:1/minecraft\"\n\
             fabric_meta_url = \"http://127.0.0.1:1/fabric/v2\"\n\
             quilt_meta_url = \"http://127.0.0.1:1/quilt/v3\"\n\
             forge_maven_url = \"http://127.0.0.1:1/forge\"\n\
             neoforge_maven_url = \"http://127.0.0.1:1/neoforge\"\n\
             java_path = \"{java_path}\"\n\
             java_auto_install = false\n\
             verify_on_launch = false\n\
             http_timeout_secs = 1\n\
             download_retries = 0\n"
        );
        if let Some(value) = client_id {
            text.push_str(&format!(
                "microsoft_client_id = \"{}\"\n",
                escape_toml(value)
            ));
        }
        text
    }

    pub fn write_config(&self, text: &str) {
        fs::write(self.data_dir.join("config.toml"), text).unwrap();
    }

    pub fn write_default_config(&self, client_id: Option<&str>) {
        self.write_config(&self.config_toml(client_id));
    }

    pub fn write_store(&self, store: &Value) {
        fs::write(
            self.data_dir.join("accounts.json"),
            serde_json::to_vec(store).unwrap(),
        )
        .unwrap();
    }

    pub fn read_store(&self) -> Value {
        serde_json::from_str(&fs::read_to_string(self.data_dir.join("accounts.json")).unwrap())
            .unwrap()
    }

    pub fn session_path(&self, service: &str, uuid: &str) -> PathBuf {
        keyring_file(&self.keyring_dir, service, &format!("account:{uuid}"))
    }

    pub fn write_session(&self, service: &str, uuid: &str, refresh: &str, access: &str) {
        let payload = json!({
            "schema": 1,
            "refresh_token": refresh,
            "minecraft_access_token": access
        });
        fs::write(
            self.session_path(service, uuid),
            serde_json::to_vec(&payload).unwrap(),
        )
        .unwrap();
    }

    pub fn write_raw_session(&self, service: &str, uuid: &str, text: &str) {
        fs::write(self.session_path(service, uuid), text).unwrap();
    }

    pub fn read_session(&self, service: &str, uuid: &str) -> Option<Value> {
        let text = fs::read_to_string(self.session_path(service, uuid)).ok()?;
        serde_json::from_str(&text).ok()
    }

    pub fn keyring_files(&self) -> Vec<PathBuf> {
        match fs::read_dir(&self.keyring_dir) {
            Ok(entries) => entries
                .flatten()
                .map(|entry| entry.path())
                .filter(|path| path.is_file())
                .collect(),
            Err(_) => Vec::new(),
        }
    }

    pub fn write_minimal_fixture(&self) {
        write_minimal_fixture_in(&self.data_dir);
    }

    pub fn write_minimal_fixture_with_config(&self, client_id: Option<&str>) {
        self.write_default_config(client_id);
        self.write_minimal_fixture();
    }

    pub fn auth_env<'a>(&self, server: &'a AuthMockServer) -> [(&'a str, String); 2] {
        [
            (
                "SIGILNEST_AUTH_TEST_BASE_URL",
                server.base_url().to_string(),
            ),
            (
                "SIGILNEST_KEYRING_TEST_DIR",
                self.keyring_dir.to_string_lossy().into_owned(),
            ),
        ]
    }
}

pub fn write_minimal_fixture_in(data_dir: &Path) {
    fs::create_dir_all(data_dir.join("meta/versions")).unwrap();
    fs::create_dir_all(data_dir.join("assets/indexes")).unwrap();
    fs::create_dir_all(data_dir.join("versions/test-release")).unwrap();
    fs::create_dir_all(data_dir.join("instances/fixture/minecraft")).unwrap();

    let asset_index = br#"{"objects":{}}"#.to_vec();
    fs::write(
        data_dir.join("assets/indexes/test-assets.json"),
        &asset_index,
    )
    .unwrap();

    let client = b"fixture-client-jar".to_vec();
    fs::write(data_dir.join("versions/test-release/client.jar"), &client).unwrap();

    let version = json!({
        "id": "test-release",
        "type": "release",
        "mainClass": "com.example.Main",
        "javaVersion": {"majorVersion": 17},
        "assetIndex": {
            "id": "test-assets",
            "url": "http://127.0.0.1:1/assets.json",
            "sha1": sha1_hex(&asset_index),
            "size": asset_index.len()
        },
        "downloads": {
            "client": {
                "url": "http://127.0.0.1:1/client.jar",
                "sha1": sha1_hex(&client),
                "size": client.len()
            }
        },
        "arguments": {
            "jvm": [
                "-Djava.library.path=${natives_directory}",
                "-cp",
                "${classpath}"
            ],
            "game": [
                "--username", "${auth_player_name}",
                "--accessToken", "${auth_access_token}",
                "--userType", "${user_type}"
            ]
        },
        "libraries": []
    });
    let version_bytes = serde_json::to_vec(&version).unwrap();
    fs::write(
        data_dir.join("meta/versions/test-release.json"),
        &version_bytes,
    )
    .unwrap();

    let manifest = json!({
        "latest": {"release": "test-release", "snapshot": "test-release"},
        "versions": [{
            "id": "test-release",
            "type": "release",
            "url": "http://127.0.0.1:1/version.json",
            "time": "2026-01-01T00:00:00+00:00",
            "releaseTime": "2026-01-01T00:00:00+00:00",
            "sha1": sha1_hex(&version_bytes),
            "complianceLevel": 1
        }]
    });
    fs::write(
        data_dir.join("meta/version_manifest_v2.json"),
        serde_json::to_vec(&manifest).unwrap(),
    )
    .unwrap();

    let instance = json!({
        "schema": 1,
        "name": "fixture",
        "version_id": "test-release",
        "version_type": "release",
        "main_class": "com.example.Main",
        "assets_index_id": "test-assets",
        "java_required": 17,
        "java_path": "",
        "java_major": 0,
        "created_unix": 1,
        "jvm_args": [],
        "window_width": 0,
        "window_height": 0
    });
    fs::write(
        data_dir.join("instances/fixture/instance.json"),
        serde_json::to_vec(&instance).unwrap(),
    )
    .unwrap();
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum PollStep {
    Pending,
    SlowDown,
    Success,
    Decline,
    Expired,
    Http500,
    Malformed,
    InvalidRequest,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum RefreshMode {
    Rotate,
    NoRotate,
    InvalidGrant,
    InvalidClient,
    Http500,
    Malformed,
    Close,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum SkinMode {
    Default,
    None,
    Url(String),
}

#[derive(Clone, Debug)]
pub struct MockConfig {
    pub accept_client_ids: Vec<String>,
    pub device_expires_in: i64,
    pub device_interval: i64,
    pub device_status: u16,
    pub device_raw_body: Option<String>,
    pub device_verification_uri: Option<String>,
    pub poll_script: Vec<PollStep>,
    pub refresh_mode: RefreshMode,
    pub refresh_delay_ms: u64,
    pub xbox_status: u16,
    pub xsts_error: Option<u64>,
    pub mc_login_status: u16,
    pub entitlements_status: u16,
    pub owned: bool,
    pub profile_status: u16,
    pub profile_id: String,
    pub profile_name: String,
    pub xuid: String,
    pub skin_mode: SkinMode,
}

impl Default for MockConfig {
    fn default() -> Self {
        Self {
            accept_client_ids: vec![
                BUNDLED_CLIENT_ID.to_string(),
                TEST_CLIENT_ID.to_string(),
                CUSTOM_CLIENT_ID.to_string(),
            ],
            device_expires_in: 60,
            device_interval: 1,
            device_status: 200,
            device_raw_body: None,
            device_verification_uri: None,
            poll_script: vec![PollStep::Success],
            refresh_mode: RefreshMode::Rotate,
            refresh_delay_ms: 0,
            xbox_status: 200,
            xsts_error: None,
            mc_login_status: 200,
            entitlements_status: 200,
            owned: true,
            profile_status: 200,
            profile_id: TEST_UUID.to_string(),
            profile_name: "AuthPlayer".to_string(),
            xuid: "1234567890123456".to_string(),
            skin_mode: SkinMode::Default,
        }
    }
}

#[derive(Clone, Debug)]
pub struct RecordedRequest {
    pub method: String,
    pub path: String,
    pub body: String,
    pub form: HashMap<String, String>,
    pub json: Option<Value>,
    pub authorization: String,
}

struct MockInner {
    config: MockConfig,
    device_polls: usize,
    poll_index: usize,
    refresh_calls: usize,
    refresh_started: usize,
    active_refresh: usize,
    max_concurrent_refresh: usize,
    launcher_logins: usize,
    xbox_calls: usize,
    xsts_calls: usize,
    entitlement_calls: usize,
    profile_calls: usize,
    requests: Vec<RecordedRequest>,
    ms_access_tokens: HashSet<String>,
    ms_refresh_tokens: HashSet<String>,
    mc_access_tokens: HashSet<String>,
    xbl_tokens: HashSet<String>,
    xsts_tokens: HashSet<String>,
    issued_rotations: usize,
    issued_device_codes: Vec<String>,
}

impl MockInner {
    fn new(config: MockConfig) -> Self {
        Self {
            config,
            device_polls: 0,
            poll_index: 0,
            refresh_calls: 0,
            refresh_started: 0,
            active_refresh: 0,
            max_concurrent_refresh: 0,
            launcher_logins: 0,
            xbox_calls: 0,
            xsts_calls: 0,
            entitlement_calls: 0,
            profile_calls: 0,
            requests: Vec::new(),
            ms_access_tokens: HashSet::new(),
            ms_refresh_tokens: HashSet::new(),
            mc_access_tokens: HashSet::new(),
            xbl_tokens: HashSet::new(),
            xsts_tokens: HashSet::new(),
            issued_rotations: 0,
            issued_device_codes: Vec::new(),
        }
    }
}

pub struct AuthMockServer {
    base_url: String,
    inner: Arc<Mutex<MockInner>>,
    stop: Arc<AtomicBool>,
    handle: Option<thread::JoinHandle<()>>,
}

impl AuthMockServer {
    pub fn start() -> Self {
        Self::start_with(MockConfig::default())
    }

    pub fn start_with(config: MockConfig) -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        listener.set_nonblocking(true).unwrap();
        let addr = listener.local_addr().unwrap();
        let base_url = format!("http://{addr}");
        let inner = Arc::new(Mutex::new(MockInner::new(config)));
        let stop = Arc::new(AtomicBool::new(false));
        let stop_thread = Arc::clone(&stop);
        let inner_thread = Arc::clone(&inner);
        let base_thread = base_url.clone();
        let handle = thread::spawn(move || {
            while !stop_thread.load(Ordering::Relaxed) {
                match listener.accept() {
                    Ok((stream, _)) => {
                        if stop_thread.load(Ordering::Relaxed) {
                            break;
                        }
                        let inner = Arc::clone(&inner_thread);
                        let base = base_thread.clone();
                        thread::spawn(move || handle_connection(stream, inner, base));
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
            base_url,
            inner,
            stop,
            handle: Some(handle),
        }
    }

    pub fn base_url(&self) -> &str {
        &self.base_url
    }

    pub fn configure<F: FnOnce(&mut MockConfig)>(&self, f: F) {
        let mut guard = self.inner.lock().unwrap();
        f(&mut guard.config);
    }

    pub fn refresh_calls(&self) -> usize {
        self.inner.lock().unwrap().refresh_calls
    }

    pub fn refresh_started(&self) -> usize {
        self.inner.lock().unwrap().refresh_started
    }

    pub fn max_concurrent_refresh(&self) -> usize {
        self.inner.lock().unwrap().max_concurrent_refresh
    }

    pub fn device_polls(&self) -> usize {
        self.inner.lock().unwrap().device_polls
    }

    pub fn launcher_logins(&self) -> usize {
        self.inner.lock().unwrap().launcher_logins
    }

    pub fn xbox_calls(&self) -> usize {
        self.inner.lock().unwrap().xbox_calls
    }

    pub fn entitlement_calls(&self) -> usize {
        self.inner.lock().unwrap().entitlement_calls
    }

    pub fn profile_calls(&self) -> usize {
        self.inner.lock().unwrap().profile_calls
    }

    pub fn requests(&self) -> Vec<RecordedRequest> {
        self.inner.lock().unwrap().requests.clone()
    }

    pub fn requests_for(&self, path: &str) -> Vec<RecordedRequest> {
        self.inner
            .lock()
            .unwrap()
            .requests
            .iter()
            .filter(|request| request.path == path)
            .cloned()
            .collect()
    }

    pub fn wait_for_refresh_started(&self, timeout: Duration) -> bool {
        let deadline = Instant::now() + timeout;
        loop {
            if self.refresh_started() >= 1 {
                return true;
            }
            if Instant::now() >= deadline {
                return false;
            }
            thread::sleep(Duration::from_millis(10));
        }
    }

    pub fn stop(&mut self) {
        self.stop.store(true, Ordering::Relaxed);
        if let Some(handle) = self.handle.take() {
            let _ = handle.join();
        }
    }
}

impl Drop for AuthMockServer {
    fn drop(&mut self) {
        self.stop();
    }
}

fn json_bytes(value: Value) -> Vec<u8> {
    serde_json::to_vec(&value).unwrap()
}

fn hex_value(byte: u8) -> Option<u8> {
    match byte {
        b'0'..=b'9' => Some(byte - b'0'),
        b'a'..=b'f' => Some(byte - b'a' + 10),
        b'A'..=b'F' => Some(byte - b'A' + 10),
        _ => None,
    }
}

fn percent_decode(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = Vec::new();
    let mut index = 0;
    while index < bytes.len() {
        match bytes[index] {
            b'+' => {
                out.push(b' ');
                index += 1;
            }
            b'%' if index + 2 < bytes.len() => {
                match (hex_value(bytes[index + 1]), hex_value(bytes[index + 2])) {
                    (Some(high), Some(low)) => {
                        out.push((high << 4) | low);
                        index += 3;
                    }
                    _ => {
                        out.push(bytes[index]);
                        index += 1;
                    }
                }
            }
            byte => {
                out.push(byte);
                index += 1;
            }
        }
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn parse_form(body: &str) -> HashMap<String, String> {
    let mut form = HashMap::new();
    for pair in body.split('&') {
        if pair.is_empty() {
            continue;
        }
        let (key, value) = match pair.split_once('=') {
            Some((key, value)) => (key, value),
            None => (pair, ""),
        };
        form.insert(percent_decode(key), percent_decode(value));
    }
    form
}

fn read_request(
    stream: &mut TcpStream,
) -> Option<(String, String, String, HashMap<String, String>)> {
    let _ = stream.set_read_timeout(Some(Duration::from_secs(5)));
    let mut request = Vec::new();
    let mut buffer = [0u8; 4096];
    let header_end;
    loop {
        match stream.read(&mut buffer) {
            Ok(0) => return None,
            Ok(read) => {
                request.extend_from_slice(&buffer[..read]);
                if let Some(position) = request.windows(4).position(|window| window == b"\r\n\r\n")
                {
                    header_end = position;
                    break;
                }
                if request.len() > 1024 * 1024 {
                    return None;
                }
            }
            Err(_) => return None,
        }
    }
    let headers_text = String::from_utf8_lossy(&request[..header_end]).into_owned();
    let mut headers = HashMap::new();
    for line in headers_text.lines().skip(1) {
        if let Some((key, value)) = line.split_once(':') {
            headers.insert(key.trim().to_ascii_lowercase(), value.trim().to_string());
        }
    }
    let content_length = headers
        .get("content-length")
        .and_then(|value| value.parse::<usize>().ok())
        .unwrap_or(0);
    let body_start = header_end + 4;
    let body_end = body_start.saturating_add(content_length);
    while request.len() < body_end {
        match stream.read(&mut buffer) {
            Ok(0) => break,
            Ok(read) => request.extend_from_slice(&buffer[..read]),
            Err(_) => break,
        }
    }
    let body =
        String::from_utf8_lossy(&request[body_start..body_end.min(request.len())]).into_owned();
    let first_line = headers_text.lines().next().unwrap_or("");
    let mut parts = first_line.split_whitespace();
    let method = parts.next().unwrap_or("").to_string();
    let target = parts.next().unwrap_or("/");
    let path = target.split('?').next().unwrap_or("/").to_string();
    Some((method, path, body, headers))
}

fn write_response(stream: &mut TcpStream, status: u16, content_type: &str, body: &[u8]) {
    let reason = match status {
        200 => "OK",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        500 => "Internal Server Error",
        503 => "Service Unavailable",
        _ => "Error",
    };
    let header = format!(
        "HTTP/1.1 {status} {reason}\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        body.len()
    );
    let _ = stream.write_all(header.as_bytes());
    let _ = stream.write_all(body);
    let _ = stream.flush();
}

fn handle_connection(mut stream: TcpStream, inner: Arc<Mutex<MockInner>>, base_url: String) {
    // Accepted sockets may inherit nonblocking mode from the listener on some
    // platforms (macOS), which makes read timeouts return WouldBlock immediately.
    let _ = stream.set_nonblocking(false);
    let Some((method, path, body, headers)) = read_request(&mut stream) else {
        return;
    };
    let form = parse_form(&body);
    let authorization = headers.get("authorization").cloned().unwrap_or_default();
    let json_body = serde_json::from_str::<Value>(&body).ok();
    let recorded = RecordedRequest {
        method: method.clone(),
        path: path.clone(),
        body: body.clone(),
        form: form.clone(),
        json: json_body.clone(),
        authorization: authorization.clone(),
    };

    if method == "GET" && path == "/skin.png" {
        write_response(&mut stream, 200, "image/png", b"fixture-skin-png-bytes");
        return;
    }

    if method == "POST" && path == "/devicecode" {
        let response = {
            let mut guard = inner.lock().unwrap();
            guard.requests.push(recorded);
            let cfg = guard.config.clone();
            let client_ok = cfg.accept_client_ids.iter().any(|id| {
                form.get("client_id")
                    .map(|value| value == id)
                    .unwrap_or(false)
            });
            if !client_ok {
                (
                    400,
                    "application/json",
                    json_bytes(json!({
                        "error": "invalid_client",
                        "detail": "mock-response-body-secret"
                    })),
                )
            } else if let Some(raw) = cfg.device_raw_body.clone() {
                (cfg.device_status, "application/json", raw.into_bytes())
            } else if cfg.device_status >= 400 {
                (
                    cfg.device_status,
                    "application/json",
                    json_bytes(json!({
                        "error": "temporarily_unavailable",
                        "detail": "mock-response-body-secret"
                    })),
                )
            } else {
                guard
                    .issued_device_codes
                    .push("test-device-code-secret".to_string());
                let uri = cfg
                    .device_verification_uri
                    .clone()
                    .unwrap_or_else(|| format!("{base_url}/device"));
                (
                    200,
                    "application/json",
                    json_bytes(json!({
                        "device_code": "test-device-code-secret",
                        "user_code": "TEST-CODE",
                        "verification_uri": uri,
                        "expires_in": cfg.device_expires_in,
                        "interval": cfg.device_interval,
                        "message": "Enter TEST-CODE"
                    })),
                )
            }
        };
        write_response(&mut stream, response.0, response.1, &response.2);
        return;
    }

    if method == "POST" && path == "/token" {
        let grant = form.get("grant_type").cloned().unwrap_or_default();
        if grant == "refresh_token" {
            let (mode, delay, client_ok, token_ok) = {
                let mut guard = inner.lock().unwrap();
                guard.refresh_calls += 1;
                guard.refresh_started += 1;
                guard.active_refresh += 1;
                if guard.active_refresh > guard.max_concurrent_refresh {
                    guard.max_concurrent_refresh = guard.active_refresh;
                }
                guard.requests.push(recorded);
                let cfg = guard.config.clone();
                let client_ok = cfg.accept_client_ids.iter().any(|id| {
                    form.get("client_id")
                        .map(|value| value == id)
                        .unwrap_or(false)
                });
                let refresh_token = form.get("refresh_token").cloned().unwrap_or_default();
                let token_ok = refresh_token == "ms-refresh-secret"
                    || guard.ms_refresh_tokens.contains(&refresh_token);
                (cfg.refresh_mode, cfg.refresh_delay_ms, client_ok, token_ok)
            };
            if delay > 0 {
                thread::sleep(Duration::from_millis(delay));
            }
            let response = {
                let mut guard = inner.lock().unwrap();
                guard.active_refresh = guard.active_refresh.saturating_sub(1);
                if !client_ok {
                    (
                        400,
                        "application/json",
                        json_bytes(json!({
                            "error": "invalid_client",
                            "detail": "mock-response-body-secret"
                        })),
                    )
                } else {
                    match mode {
                        RefreshMode::Close => {
                            drop(guard);
                            return;
                        }
                        RefreshMode::InvalidGrant => (
                            400,
                            "application/json",
                            json_bytes(json!({
                                "error": "invalid_grant",
                                "detail": "mock-response-body-secret"
                            })),
                        ),
                        RefreshMode::InvalidClient => (
                            400,
                            "application/json",
                            json_bytes(json!({
                                "error": "invalid_client",
                                "detail": "mock-response-body-secret"
                            })),
                        ),
                        RefreshMode::Http500 => (
                            503,
                            "application/json",
                            json_bytes(json!({
                                "error": "temporarily_unavailable",
                                "detail": "mock-response-body-secret"
                            })),
                        ),
                        RefreshMode::Malformed => (
                            200,
                            "application/json",
                            b"not-json mock-response-body-secret".to_vec(),
                        ),
                        RefreshMode::Rotate | RefreshMode::NoRotate => {
                            if !token_ok {
                                (
                                    400,
                                    "application/json",
                                    json_bytes(json!({
                                        "error": "invalid_grant",
                                        "detail": "mock-response-body-secret"
                                    })),
                                )
                            } else {
                                guard.issued_rotations += 1;
                                let rotation = guard.issued_rotations;
                                let access = if rotation == 1 {
                                    "ms-access-refreshed".to_string()
                                } else {
                                    format!("ms-access-refreshed-{rotation}")
                                };
                                guard.ms_access_tokens.insert(access.clone());
                                let payload = if mode == RefreshMode::Rotate {
                                    let refresh = if rotation == 1 {
                                        "ms-refresh-rotated".to_string()
                                    } else {
                                        format!("ms-refresh-rotated-{rotation}")
                                    };
                                    guard.ms_refresh_tokens.insert(refresh.clone());
                                    json!({
                                        "token_type": "Bearer",
                                        "expires_in": 3600,
                                        "access_token": access,
                                        "refresh_token": refresh
                                    })
                                } else {
                                    json!({
                                        "token_type": "Bearer",
                                        "expires_in": 3600,
                                        "access_token": access
                                    })
                                };
                                (200, "application/json", json_bytes(payload))
                            }
                        }
                    }
                }
            };
            write_response(&mut stream, response.0, response.1, &response.2);
            return;
        }

        let response = {
            let mut guard = inner.lock().unwrap();
            guard.device_polls += 1;
            guard.requests.push(recorded);
            let cfg = guard.config.clone();
            let client_ok = cfg.accept_client_ids.iter().any(|id| {
                form.get("client_id")
                    .map(|value| value == id)
                    .unwrap_or(false)
            });
            let code_ok = form
                .get("device_code")
                .map(|code| guard.issued_device_codes.contains(code))
                .unwrap_or(false);
            if !client_ok {
                (
                    400,
                    "application/json",
                    json_bytes(json!({
                        "error": "invalid_client",
                        "detail": "mock-response-body-secret"
                    })),
                )
            } else if !code_ok {
                (
                    400,
                    "application/json",
                    json_bytes(json!({
                        "error": "invalid_request",
                        "detail": "mock-response-body-secret"
                    })),
                )
            } else {
                let step = if guard.poll_index < cfg.poll_script.len() {
                    let step = cfg.poll_script[guard.poll_index].clone();
                    guard.poll_index += 1;
                    step
                } else {
                    PollStep::Success
                };
                match step {
                    PollStep::Pending => (
                        400,
                        "application/json",
                        json_bytes(json!({"error": "authorization_pending"})),
                    ),
                    PollStep::SlowDown => (
                        400,
                        "application/json",
                        json_bytes(json!({"error": "slow_down"})),
                    ),
                    PollStep::Decline => (
                        400,
                        "application/json",
                        json_bytes(json!({
                            "error": "authorization_declined",
                            "detail": "mock-response-body-secret"
                        })),
                    ),
                    PollStep::Expired => (
                        400,
                        "application/json",
                        json_bytes(json!({
                            "error": "expired_token",
                            "detail": "mock-response-body-secret"
                        })),
                    ),
                    PollStep::InvalidRequest => (
                        400,
                        "application/json",
                        json_bytes(json!({
                            "error": "invalid_request",
                            "detail": "mock-response-body-secret"
                        })),
                    ),
                    PollStep::Http500 => (
                        503,
                        "application/json",
                        json_bytes(json!({
                            "error": "temporarily_unavailable",
                            "detail": "mock-response-body-secret"
                        })),
                    ),
                    PollStep::Malformed => (
                        200,
                        "application/json",
                        b"not-json mock-response-body-secret".to_vec(),
                    ),
                    PollStep::Success => {
                        guard
                            .ms_access_tokens
                            .insert("ms-access-secret".to_string());
                        guard
                            .ms_refresh_tokens
                            .insert("ms-refresh-secret".to_string());
                        (
                            200,
                            "application/json",
                            json_bytes(json!({
                                "token_type": "Bearer",
                                "expires_in": 3600,
                                "access_token": "ms-access-secret",
                                "refresh_token": "ms-refresh-secret"
                            })),
                        )
                    }
                }
            }
        };
        write_response(&mut stream, response.0, response.1, &response.2);
        return;
    }

    if method == "POST" && path == "/user/authenticate" {
        let response = {
            let mut guard = inner.lock().unwrap();
            guard.xbox_calls += 1;
            guard.requests.push(recorded);
            let cfg = guard.config.clone();
            let ticket = json_body
                .as_ref()
                .and_then(|value| value["Properties"]["RpsTicket"].as_str())
                .unwrap_or("");
            let token = ticket.strip_prefix("d=").unwrap_or("");
            let valid = token == "ms-access-secret" || guard.ms_access_tokens.contains(token);
            if cfg.xbox_status != 200 {
                (
                    cfg.xbox_status,
                    "application/json",
                    json_bytes(json!({
                        "error": "service_unavailable",
                        "detail": "mock-response-body-secret"
                    })),
                )
            } else if valid {
                guard.xbl_tokens.insert("xbl-token-secret".to_string());
                (
                    200,
                    "application/json",
                    json_bytes(json!({
                        "Token": "xbl-token-secret",
                        "DisplayClaims": {"xui": [{"uhs": "userhash-value"}]}
                    })),
                )
            } else {
                (
                    401,
                    "application/json",
                    json_bytes(json!({
                        "error": "invalid_ticket",
                        "detail": "mock-response-body-secret"
                    })),
                )
            }
        };
        write_response(&mut stream, response.0, response.1, &response.2);
        return;
    }

    if method == "POST" && path == "/xsts/authorize" {
        let response = {
            let mut guard = inner.lock().unwrap();
            guard.xsts_calls += 1;
            guard.requests.push(recorded);
            let cfg = guard.config.clone();
            let token = json_body
                .as_ref()
                .and_then(|value| value["Properties"]["UserTokens"][0].as_str())
                .unwrap_or("");
            let relying = json_body
                .as_ref()
                .and_then(|value| value["RelyingParty"].as_str())
                .unwrap_or("");
            let sandbox = json_body
                .as_ref()
                .and_then(|value| value["Properties"]["SandboxId"].as_str())
                .unwrap_or("");
            let valid = guard.xbl_tokens.contains(token)
                && relying == "rp://api.minecraftservices.com/"
                && sandbox == "RETAIL";
            if let Some(code) = cfg.xsts_error {
                (
                    401,
                    "application/json",
                    json_bytes(json!({
                        "XErr": code,
                        "detail": "mock-response-body-secret"
                    })),
                )
            } else if valid {
                guard.xsts_tokens.insert("xsts-token-secret".to_string());
                (
                    200,
                    "application/json",
                    json_bytes(json!({
                        "Token": "xsts-token-secret",
                        "DisplayClaims": {
                            "xui": [{"uhs": "userhash-value", "xid": cfg.xuid}]
                        }
                    })),
                )
            } else {
                (
                    401,
                    "application/json",
                    json_bytes(json!({
                        "XErr": 2148916262u64,
                        "detail": "mock-response-body-secret"
                    })),
                )
            }
        };
        write_response(&mut stream, response.0, response.1, &response.2);
        return;
    }

    if method == "POST" && (path == "/launcher/login" || path == "/authentication/login_with_xbox")
    {
        let response = {
            let mut guard = inner.lock().unwrap();
            guard.launcher_logins += 1;
            guard.requests.push(recorded);
            let cfg = guard.config.clone();
            let identity = json_body
                .as_ref()
                .and_then(|value| {
                    if path == "/launcher/login" {
                        value["xtoken"].as_str()
                    } else {
                        value["identityToken"].as_str()
                    }
                })
                .unwrap_or("");
            let platform = json_body
                .as_ref()
                .and_then(|value| value["platform"].as_str())
                .unwrap_or("");
            let valid = identity == "XBL3.0 x=userhash-value;xsts-token-secret"
                && (path == "/authentication/login_with_xbox" || platform == "PC_LAUNCHER");
            if cfg.mc_login_status != 200 {
                (
                    cfg.mc_login_status,
                    "application/json",
                    json_bytes(json!({
                        "error": "service_unavailable",
                        "detail": "mock-response-body-secret"
                    })),
                )
            } else if valid {
                let count = guard.launcher_logins;
                let token = if count == 1 {
                    "mc-access-secret".to_string()
                } else if count == 2 {
                    "mc-access-refreshed-token".to_string()
                } else {
                    format!("mc-access-refreshed-token-{count}")
                };
                guard.mc_access_tokens.insert(token.clone());
                (
                    200,
                    "application/json",
                    json_bytes(json!({
                        "username": "00000000-0000-0000-0000-000000000000",
                        "roles": [],
                        "access_token": token,
                        "token_type": "Bearer",
                        "expires_in": 86400
                    })),
                )
            } else {
                (
                    401,
                    "application/json",
                    json_bytes(json!({
                        "error": "UNAUTHORIZED",
                        "detail": "mock-response-body-secret"
                    })),
                )
            }
        };
        write_response(&mut stream, response.0, response.1, &response.2);
        return;
    }

    if method == "GET" && (path == "/entitlements/license" || path == "/entitlements/mcstore") {
        let response = {
            let mut guard = inner.lock().unwrap();
            guard.entitlement_calls += 1;
            guard.requests.push(recorded);
            let cfg = guard.config.clone();
            let valid = authorization
                .strip_prefix("Bearer ")
                .map(|token| token == "mc-access-secret" || guard.mc_access_tokens.contains(token))
                .unwrap_or(false);
            if cfg.entitlements_status != 200 {
                (
                    cfg.entitlements_status,
                    "application/json",
                    json_bytes(json!({
                        "error": "service_unavailable",
                        "detail": "mock-response-body-secret"
                    })),
                )
            } else if !valid {
                (
                    401,
                    "application/json",
                    json_bytes(json!({
                        "error": "UNAUTHORIZED",
                        "detail": "mock-response-body-secret"
                    })),
                )
            } else if cfg.owned {
                (
                    200,
                    "application/json",
                    json_bytes(json!({
                        "items": [
                            {"name": "game_minecraft", "signature": "test"},
                            {"name": "product_minecraft", "signature": "test"}
                        ],
                        "signature": "test",
                        "keyId": "1"
                    })),
                )
            } else {
                (
                    200,
                    "application/json",
                    json_bytes(json!({"items": [], "signature": "test", "keyId": "1"})),
                )
            }
        };
        write_response(&mut stream, response.0, response.1, &response.2);
        return;
    }

    if method == "GET" && path == "/minecraft/profile" {
        let response = {
            let mut guard = inner.lock().unwrap();
            guard.profile_calls += 1;
            guard.requests.push(recorded);
            let cfg = guard.config.clone();
            let valid = authorization
                .strip_prefix("Bearer ")
                .map(|token| token == "mc-access-secret" || guard.mc_access_tokens.contains(token))
                .unwrap_or(false);
            if cfg.profile_status != 200 {
                (
                    cfg.profile_status,
                    "application/json",
                    json_bytes(json!({
                        "error": "service_unavailable",
                        "detail": "mock-response-body-secret"
                    })),
                )
            } else if !valid {
                (
                    401,
                    "application/json",
                    json_bytes(json!({
                        "error": "UNAUTHORIZED",
                        "detail": "mock-response-body-secret"
                    })),
                )
            } else if cfg.profile_id.is_empty() {
                (
                    404,
                    "application/json",
                    json_bytes(json!({
                        "error": "NOT_FOUND",
                        "detail": "mock-response-body-secret"
                    })),
                )
            } else {
                let skins = match &cfg.skin_mode {
                    SkinMode::Default => json!([{
                        "id": "1111111111111111111111111111111111111111",
                        "state": "ACTIVE",
                        "url": format!("{base_url}/skin.png"),
                        "variant": "CLASSIC"
                    }]),
                    SkinMode::None => json!([]),
                    SkinMode::Url(url) => json!([{
                        "state": "ACTIVE",
                        "url": url,
                        "variant": "CLASSIC"
                    }]),
                };
                (
                    200,
                    "application/json",
                    json_bytes(json!({
                        "id": cfg.profile_id,
                        "name": cfg.profile_name,
                        "skins": skins
                    })),
                )
            }
        };
        write_response(&mut stream, response.0, response.1, &response.2);
        return;
    }

    write_response(
        &mut stream,
        404,
        "application/json",
        &json_bytes(json!({"error": "not_found"})),
    );
}
