use std::collections::HashMap;
use std::env;
use std::fs;
use std::io::{Cursor, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::process::{Command, Output};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use serde_json::{json, Value};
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
        let path = env::temp_dir().join(format!("sigilnest-{tag}-{}-{nonce}", std::process::id()));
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
    requests: Arc<AtomicUsize>,
    handle: Option<thread::JoinHandle<()>>,
}

impl FixtureServer {
    fn start(listener: TcpListener, routes: HashMap<String, Vec<u8>>) -> Self {
        listener.set_nonblocking(true).unwrap();
        let addr = listener.local_addr().unwrap();
        let routes = Arc::new(Mutex::new(routes));
        let stop = Arc::new(AtomicBool::new(false));
        let requests = Arc::new(AtomicUsize::new(0));
        let stop_thread = Arc::clone(&stop);
        let requests_thread = Arc::clone(&requests);

        let handle = thread::spawn(move || {
            while !stop_thread.load(Ordering::Relaxed) {
                match listener.accept() {
                    Ok((stream, _)) => {
                        if stop_thread.load(Ordering::Relaxed) {
                            break;
                        }
                        requests_thread.fetch_add(1, Ordering::SeqCst);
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
            requests,
            handle: Some(handle),
        }
    }

    fn requests(&self) -> usize {
        self.requests.load(Ordering::SeqCst)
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

fn sha1_hex(bytes: &[u8]) -> String {
    let digest = Sha1::digest(bytes);
    digest.iter().map(|byte| format!("{byte:02x}")).collect()
}

fn sha256_hex(bytes: &[u8]) -> String {
    let digest = <Sha256 as sha2::Digest>::digest(bytes);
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

fn fake_jdk(root: &Path, major: u32) -> PathBuf {
    let jdk = root.join(format!("fake-jdk-{major}"));
    let bin = jdk.join("bin");
    fs::create_dir_all(&bin).unwrap();
    let exe = if cfg!(windows) { "java.exe" } else { "java" };
    let target = bin.join(exe);
    fs::copy(env!("SIGILNEST_TEST_HELPER"), &target).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(&target, fs::Permissions::from_mode(0o755)).unwrap();
    }
    fs::write(
        jdk.join("release"),
        format!(
            "IMPLEMENTOR=\"SigilNest Tests\"\nJAVA_VERSION=\"{major}.0.2\"\nOS_ARCH=\"{}\"\n",
            std::env::consts::ARCH
        ),
    )
    .unwrap();
    jdk
}

fn jdk_java(jdk: &Path) -> PathBuf {
    jdk.join("bin")
        .join(if cfg!(windows) { "java.exe" } else { "java" })
}

fn write_fixture_config(data_dir: &Path, base_url: &str) {
    fs::create_dir_all(data_dir).unwrap();
    fs::write(
        data_dir.join("config.toml"),
        format!(
            "manifest_url = \"{base_url}/manifest.json\"\n\
             resource_base_url = \"{base_url}/assets/\"\n\
             download_concurrency = 4\n\
             download_retries = 1\n\
             http_timeout_secs = 10\n\
             download_timeout_secs = 30\n\
             java_path = \"\"\n\
             jvm_args = []\n\
             verify_on_launch = true\n\
             fabric_meta_url = \"{base_url}/fabric/v2\"\n\
             quilt_meta_url = \"{base_url}/quilt/v3\"\n\
             forge_maven_url = \"{base_url}/forge\"\n\
             neoforge_maven_url = \"{base_url}/neoforge\"\n\
             libraries_url = \"{base_url}/libraries\"\n"
        ),
    )
    .unwrap();
}

fn clear_project_env(command: &mut Command, java_home: &Path) {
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
    command.env("JAVA_HOME", java_home);
    command.env("SIGILNEST_LOG", "warn");
}

fn run_sigilnest(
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
    clear_project_env(&mut command, java_home);
    for (key, value) in extra_env {
        command.env(key, value);
    }
    command.output().expect("run sigilnest binary")
}

fn assert_success(output: &Output, context: &str) {
    assert!(
        output.status.success(),
        "{context} failed: status={:?}\nstdout:\n{}\nstderr:\n{}",
        output.status.code(),
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
}

fn auth_env() -> [(&'static str, &'static str); 3] {
    [
        ("SIGILNEST_MINECRAFT_ACCESS_TOKEN", "fixture-secret-token"),
        (
            "SIGILNEST_MINECRAFT_UUID",
            "0123456789abcdef0123456789abcdef",
        ),
        ("SIGILNEST_MINECRAFT_USERNAME", "FixturePlayer"),
    ]
}

fn lib_artifact(
    routes: &mut HashMap<String, Vec<u8>>,
    base: &str,
    relative: &str,
    bytes: &[u8],
) -> Value {
    routes.insert(format!("/libs/{relative}"), bytes.to_vec());
    json!({
        "path": relative,
        "url": format!("{base}/libs/{relative}"),
        "sha1": sha1_hex(bytes),
        "size": bytes.len(),
    })
}

fn add_version(
    routes: &mut HashMap<String, Vec<u8>>,
    base: &str,
    version: Value,
    entries: &mut Vec<Value>,
) {
    let id = version["id"].as_str().unwrap().to_string();
    let version_bytes = serde_json::to_vec(&version).unwrap();
    routes.insert(
        format!("/versions/{id}/version.json"),
        version_bytes.clone(),
    );
    entries.push(json!({
        "id": id,
        "type": "release",
        "url": format!("{base}/versions/{id}/version.json"),
        "time": "2026-01-01T00:00:00+00:00",
        "releaseTime": "2026-01-01T00:00:00+00:00",
        "sha1": sha1_hex(&version_bytes),
        "complianceLevel": 1
    }));
}

fn install_manifest(routes: &mut HashMap<String, Vec<u8>>, entries: &[Value]) {
    let latest = entries
        .last()
        .map(|entry| entry["id"].clone())
        .unwrap_or(Value::String(String::new()));
    let manifest = json!({
        "latest": {"release": latest, "snapshot": latest},
        "versions": entries
    });
    routes.insert(
        "/manifest.json".to_string(),
        serde_json::to_vec(&manifest).unwrap(),
    );
}

fn add_assets_and_client(
    routes: &mut HashMap<String, Vec<u8>>,
    base: &str,
    tag: &str,
) -> (Value, Value) {
    let asset_one = b"abc".to_vec();
    let hash_one = sha1_hex(&asset_one);
    routes.insert(
        format!("/assets/{}/{}", &hash_one[..2], hash_one),
        asset_one.clone(),
    );
    let asset_index = json!({
        "objects": {
            "sounds/a.ogg": {"hash": hash_one, "size": asset_one.len()}
        }
    });
    let asset_index_bytes = serde_json::to_vec(&asset_index).unwrap();
    let asset_path = format!("/{tag}/assets.json");
    routes.insert(asset_path.clone(), asset_index_bytes.clone());
    let client_bytes = format!("{tag}-client-jar").into_bytes();
    let client_path = format!("/{tag}/client.jar");
    routes.insert(client_path.clone(), client_bytes.clone());
    (
        json!({
            "id": format!("{tag}-assets"),
            "url": format!("{base}{asset_path}"),
            "sha1": sha1_hex(&asset_index_bytes),
            "size": asset_index_bytes.len()
        }),
        json!({
            "url": format!("{base}{client_path}"),
            "sha1": sha1_hex(&client_bytes),
            "size": client_bytes.len()
        }),
    )
}

fn add_legacy_version(
    routes: &mut HashMap<String, Vec<u8>>,
    base: &str,
    id: &str,
    native_jar: &[u8],
    entries: &mut Vec<Value>,
) {
    let (asset_index, client) = add_assets_and_client(routes, base, id);
    let lwjgl = lib_artifact(
        routes,
        base,
        "org/lwjgl/lwjgl/lwjgl/2.9.4-nightly-20150209/lwjgl-2.9.4-nightly-20150209.jar",
        b"fixture-lwjgl2",
    );
    let natives = lib_artifact(
        routes,
        base,
        "org/lwjgl/lwjgl/lwjgl-platform/2.9.4-nightly-20150209/lwjgl-platform-2.9.4-nightly-20150209-natives.jar",
        native_jar,
    );
    let objc = lib_artifact(routes, base, "o/s/objc.jar", b"fixture-objc-bridge");
    let version = json!({
        "id": id,
        "type": "release",
        "mainClass": "net.minecraft.client.main.Main",
        "javaVersion": {"majorVersion": 8},
        "assetIndex": asset_index,
        "downloads": {"client": client},
        "minecraftArguments": "--username ${auth_player_name} --version ${version_name} --gameDir ${game_directory} --assetsDir ${assets_root} --assetIndex ${assets_index_name} --uuid ${auth_uuid} --accessToken ${auth_access_token} --userType ${user_type}",
        "libraries": [
            {
                "name": "org.lwjgl.lwjgl:lwjgl:2.9.4-nightly-20150209",
                "downloads": {"artifact": lwjgl}
            },
            {
                "name": "org.lwjgl.lwjgl:lwjgl-platform:2.9.4-nightly-20150209",
                "natives": {"linux": "natives-linux", "osx": "natives-osx", "windows": "natives-windows"},
                "extract": {"exclude": ["META-INF/"]},
                "downloads": {"classifiers": {
                    "natives-linux": natives.clone(),
                    "natives-osx": natives.clone(),
                    "natives-windows": natives
                }}
            },
            {
                "name": "ca.weblite:java-objc-bridge:1.0.0",
                "rules": [{"action": "allow", "os": {"name": "osx"}}],
                "downloads": {"artifact": objc}
            }
        ]
    });
    add_version(routes, base, version, entries);
}

fn add_modern_version(
    routes: &mut HashMap<String, Vec<u8>>,
    base: &str,
    id: &str,
    include_osx_flag: bool,
    java_major: u32,
    entries: &mut Vec<Value>,
) {
    let (asset_index, client) = add_assets_and_client(routes, base, id);
    let osx_rule = json!([{"action": "allow", "os": {"name": "osx"}}]);
    let libraries = vec![
        json!({
            "name": "a:b:1",
            "downloads": {"artifact": lib_artifact(routes, base, "a/b/1/b-1.jar", b"fixture-library")}
        }),
        json!({
            "name": "org.lwjgl:lwjgl:3.3.3",
            "downloads": {"artifact": lib_artifact(routes, base, "org/lwjgl/lwjgl/3.3.3/lwjgl-3.3.3.jar", b"fixture-lwjgl3")}
        }),
        json!({
            "name": "org.lwjgl:lwjgl:3.3.3:natives-macos",
            "rules": osx_rule.clone(),
            "downloads": {"artifact": lib_artifact(routes, base, "org/lwjgl/lwjgl/3.3.3/lwjgl-3.3.3-natives-macos.jar", b"fixture-lwjgl3-x64-native")}
        }),
        json!({
            "name": "org.lwjgl:lwjgl:3.3.3:natives-macos-arm64",
            "rules": osx_rule.clone(),
            "downloads": {"artifact": lib_artifact(routes, base, "org/lwjgl/lwjgl/3.3.3/lwjgl-3.3.3-natives-macos-arm64.jar", b"fixture-lwjgl3-arm64-native")}
        }),
        json!({
            "name": "org.lwjgl:lwjgl-freetype:3.3.3:natives-macos-patch",
            "rules": osx_rule.clone(),
            "downloads": {"artifact": lib_artifact(routes, base, "org/lwjgl/lwjgl-freetype/3.3.3/lwjgl-freetype-3.3.3-natives-macos-patch.jar", b"fixture-freetype-x64-native")}
        }),
        json!({
            "name": "io.netty:netty-transport-native-kqueue:4.4.1.Final:osx-aarch_64",
            "rules": osx_rule.clone(),
            "downloads": {"artifact": lib_artifact(routes, base, "io/netty/netty-transport-native-kqueue/4.4.1.Final/netty-transport-native-kqueue-4.4.1.Final-osx-aarch_64.jar", b"fixture-netty-arm64")}
        }),
        json!({
            "name": "io.netty:netty-transport-native-kqueue:4.4.1.Final:osx-x86_64",
            "rules": osx_rule.clone(),
            "downloads": {"artifact": lib_artifact(routes, base, "io/netty/netty-transport-native-kqueue/4.4.1.Final/netty-transport-native-kqueue-4.4.1.Final-osx-x86_64.jar", b"fixture-netty-x64")}
        }),
    ];
    let mut jvm = Vec::new();
    if include_osx_flag {
        jvm.push(json!({
            "rules": [{"action": "allow", "os": {"name": "osx"}}],
            "value": ["-XstartOnFirstThread"]
        }));
    }
    jvm.push(json!("-Djava.library.path=${natives_directory}"));
    jvm.push(json!("-cp"));
    jvm.push(json!("${classpath}"));
    let version = json!({
        "id": id,
        "type": "release",
        "mainClass": "net.minecraft.client.main.Main",
        "javaVersion": {"majorVersion": java_major},
        "assetIndex": asset_index,
        "downloads": {"client": client},
        "arguments": {
            "default-user-jvm": ["-XX:DefaultFlag=1"],
            "jvm": jvm,
            "game": [
                "--username", "${auth_player_name}",
                "--version", "${version_name}",
                "--gameDir", "${game_directory}",
                "--accessToken", "${auth_access_token}"
            ]
        },
        "libraries": libraries
    });
    add_version(routes, base, version, entries);
}

fn maven_metadata_xml(versions: &[&str]) -> Vec<u8> {
    let body = versions
        .iter()
        .map(|version| format!("<version>{version}</version>"))
        .collect::<Vec<_>>()
        .join("\n");
    format!(
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<metadata><versioning><versions>\n{body}\n</versions></versioning></metadata>\n"
    )
    .into_bytes()
}

fn add_meta_loader_fixture(
    routes: &mut HashMap<String, Vec<u8>>,
    base: &str,
    loader: &str,
    mc: &str,
    version: &str,
) {
    let lower = loader.to_lowercase();
    let version_api = if loader == "Fabric" { "2" } else { "3" };
    routes.insert(
        format!("/{lower}/v{version_api}/versions/loader/{mc}"),
        serde_json::to_vec(&json!([{"loader": {"version": version, "stable": true}}])).unwrap(),
    );
    let lib_bytes = format!("{lower}-loader-lib").into_bytes();
    let relative = format!("example/{lower}-lib/1.0/{lower}-lib-1.0.jar");
    routes.insert(format!("/libraries/{relative}"), lib_bytes.clone());
    let profile_id = format!("{lower}-loader-{version}-{mc}");
    let profile = json!({
        "id": profile_id,
        "inheritsFrom": mc,
        "mainClass": if loader == "Fabric" {
            "net.fabricmc.loader.impl.launch.knot.KnotClient"
        } else {
            "org.quiltmc.loader.impl.launch.knot.KnotClient"
        },
        "type": "release",
        "releaseTime": "2026-01-01T00:00:00+00:00",
        "time": "2026-01-01T00:00:00+00:00",
        "arguments": {
            "game": ["--loader-marker", "${version_name}"],
            "jvm": [format!("-D{lower}LoaderFixture=true")]
        },
        "libraries": [
            {
                "name": format!("example:{lower}-lib:1.0"),
                "url": format!("{base}/libraries/"),
                "sha1": sha1_hex(&lib_bytes),
                "size": lib_bytes.len()
            }
        ]
    });
    routes.insert(
        format!("/{lower}/v{version_api}/versions/loader/{mc}/{version}/profile/json"),
        serde_json::to_vec(&profile).unwrap(),
    );
}

fn add_sidecars(routes: &mut HashMap<String, Vec<u8>>, path: &str, bytes: &[u8]) {
    routes.insert(path.to_string(), bytes.to_vec());
    routes.insert(format!("{path}.sha1"), sha1_hex(bytes).into_bytes());
    routes.insert(format!("{path}.sha256"), sha256_hex(bytes).into_bytes());
}

fn add_processor_loader_lite_fixture(
    routes: &mut HashMap<String, Vec<u8>>,
    base: &str,
    loader: &str,
    mc: &str,
    artifact_version: &str,
    profile_id: &str,
) {
    let lib_bytes = format!("{loader}-lite-lib").into_bytes();
    let lib_path = format!(
        "example/{}lite/1.0/{}lite-1.0.jar",
        loader.to_lowercase(),
        loader.to_lowercase()
    );
    let artifact = lib_artifact(routes, base, &lib_path, &lib_bytes);
    let legacy_base = mc.contains("1.12.2") || mc.contains("1.7.10");
    let mut version = json!({
        "id": profile_id,
        "inheritsFrom": mc,
        "mainClass": format!("com.example.{loader}LiteMain"),
        "type": "release",
        "releaseTime": "2026-01-01T00:00:00+00:00",
        "time": "2026-01-01T00:00:00+00:00",
        "libraries": [
            {
                "name": format!("example:{}lite:1.0", loader.to_lowercase()),
                "downloads": {"artifact": artifact}
            }
        ]
    });
    if legacy_base {
        version["minecraftArguments"] =
            json!("--username ${auth_player_name} --loader-marker ${version_name} --tweakClass com.example.ForgeTweaker");
    } else {
        version["arguments"] = json!({
            "game": ["--loader-marker", "${version_name}"],
            "jvm": ["-DloaderFixture=true"]
        });
    }
    let install_profile = json!({
        "spec": 1,
        "profile": if loader == "Forge" { "forge" } else { "NeoForge" },
        "version": profile_id,
        "minecraft": mc,
        "json": "/version.json",
        "libraries": [],
        "processors": [],
        "data": {}
    });
    let installer = build_zip(&[
        (
            "install_profile.json",
            serde_json::to_vec(&install_profile).unwrap().as_slice(),
        ),
        (
            "version.json",
            serde_json::to_vec(&version).unwrap().as_slice(),
        ),
    ]);
    let (installer_path, metadata_path) = if loader == "Forge" {
        let path = format!(
            "/forge/net/minecraftforge/forge/{artifact_version}/forge-{artifact_version}-installer.jar"
        );
        (
            path,
            "/forge/net/minecraftforge/forge/maven-metadata.xml".to_string(),
        )
    } else {
        let path = format!(
            "/neoforge/net/neoforged/forge/{artifact_version}/forge-{artifact_version}-installer.jar"
        );
        (
            path,
            "/neoforge/net/neoforged/forge/maven-metadata.xml".to_string(),
        )
    };
    add_sidecars(routes, &installer_path, &installer);
    let mut metadata_versions = Vec::new();
    if let Some(existing) = routes.get(&metadata_path) {
        let text = String::from_utf8_lossy(existing).to_string();
        for line in text.lines() {
            if let Some(start) = line.find("<version>") {
                if let Some(end) = line.find("</version>") {
                    metadata_versions.push(line[start + 9..end].to_string());
                }
            }
        }
    }
    if !metadata_versions
        .iter()
        .any(|item| item == artifact_version)
    {
        metadata_versions.push(artifact_version.to_string());
    }
    let refs: Vec<&str> = metadata_versions.iter().map(String::as_str).collect();
    routes.insert(metadata_path, maven_metadata_xml(&refs));
}

fn legacy_native_jar() -> Vec<u8> {
    build_zip(&[
        ("liblwjgl.dylib", b"fixture-dylib"),
        ("liblwjgl.so", b"fixture-so"),
        ("META-INF/MANIFEST.MF", b"Manifest-Version: 1.0\n"),
    ])
}

#[test]
fn legacy_macos_metadata_installs_and_plans() {
    let temp = TempDir::new("m443-legacy");
    let data_dir = temp.path.join("data");
    let jdk = fake_jdk(&temp.path, 21);
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let base = format!("http://{}", listener.local_addr().unwrap());
    let mut routes = HashMap::new();
    let native_jar = legacy_native_jar();
    let mut entries = Vec::new();
    add_legacy_version(&mut routes, &base, "1.12.2-lite", &native_jar, &mut entries);
    install_manifest(&mut routes, &entries);
    let server = FixtureServer::start(listener, routes);
    write_fixture_config(&data_dir, &server.base_url);

    let install = run_sigilnest(
        &data_dir,
        &jdk,
        &["install", "1.12.2-lite", "--instance", "legacy"],
        &[],
    );
    assert_success(&install, "install legacy fixture");
    assert!(data_dir
        .join("instances/legacy/natives/liblwjgl.dylib")
        .is_file());
    assert!(data_dir
        .join("instances/legacy/natives/liblwjgl.so")
        .is_file());
    assert!(!data_dir
        .join("instances/legacy/natives/META-INF/MANIFEST.MF")
        .exists());

    let plan = run_sigilnest(
        &data_dir,
        &jdk,
        &["plan", "legacy", "--dry-run"],
        &auth_env(),
    );
    assert_success(&plan, "plan legacy fixture");
    let out = String::from_utf8_lossy(&plan.stdout);
    assert!(out.contains("net.minecraft.client.main.Main"));
    assert!(out.contains("FixturePlayer"));
    assert!(out.contains("<redacted>"));
    assert!(!out.contains("fixture-secret-token"));
    assert!(!out.contains("-XstartOnFirstThread"));
    assert!(out.contains("-Djava.library.path="));
    let osx_only = data_dir.join("libraries/o/s/objc.jar");
    if cfg!(target_os = "macos") {
        assert!(osx_only.is_file(), "osx-only library must install on macOS");
        assert!(out.contains(&format!(
            "{}:",
            data_dir.join("libraries/org/lwjgl/lwjgl/lwjgl/2.9.4-nightly-20150209/lwjgl-2.9.4-nightly-20150209.jar").display()
        )));
    } else {
        assert!(
            !osx_only.exists(),
            "osx-only library must not install elsewhere"
        );
    }
    assert!(server.requests() > 0);
    drop(server);
    let _ = fs::remove_dir_all(&data_dir);
}

#[test]
fn modern_macos_metadata_injects_first_thread_and_selects_native_arch() {
    let temp = TempDir::new("m443-modern");
    let data_dir = temp.path.join("data");
    let jdk = fake_jdk(&temp.path, 21);
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let base = format!("http://{}", listener.local_addr().unwrap());
    let mut routes = HashMap::new();
    let mut entries = Vec::new();
    add_modern_version(&mut routes, &base, "1.20.4-lite", false, 17, &mut entries);
    add_modern_version(&mut routes, &base, "1.21.1-lite", true, 21, &mut entries);
    install_manifest(&mut routes, &entries);
    let server = FixtureServer::start(listener, routes);
    write_fixture_config(&data_dir, &server.base_url);

    for (version, instance) in [
        ("1.20.4-lite", "modern-injected"),
        ("1.21.1-lite", "modern-flag"),
    ] {
        let install = run_sigilnest(
            &data_dir,
            &jdk,
            &["install", version, "--instance", instance],
            &[],
        );
        assert_success(&install, "install modern fixture");
        let plan = run_sigilnest(
            &data_dir,
            &jdk,
            &["plan", instance, "--dry-run"],
            &auth_env(),
        );
        assert_success(&plan, "plan modern fixture");
        let out = String::from_utf8_lossy(&plan.stdout);
        assert!(out.contains("net.minecraft.client.main.Main"));
        assert!(out.contains("FixturePlayer"));
        assert!(out.contains("<redacted>"));
        assert!(!out.contains("fixture-secret-token"));
        let flag_count = out.matches("-XstartOnFirstThread").count();
        let arm64_native =
            data_dir.join("libraries/org/lwjgl/lwjgl/3.3.3/lwjgl-3.3.3-natives-macos-arm64.jar");
        let x64_native =
            data_dir.join("libraries/org/lwjgl/lwjgl/3.3.3/lwjgl-3.3.3-natives-macos.jar");
        let patch_native = data_dir.join(
            "libraries/org/lwjgl/lwjgl-freetype/3.3.3/lwjgl-freetype-3.3.3-natives-macos-patch.jar",
        );
        let netty_arm64 = data_dir.join(
            "libraries/io/netty/netty-transport-native-kqueue/4.4.1.Final/netty-transport-native-kqueue-4.4.1.Final-osx-aarch_64.jar",
        );
        let netty_x64 = data_dir.join(
            "libraries/io/netty/netty-transport-native-kqueue/4.4.1.Final/netty-transport-native-kqueue-4.4.1.Final-osx-x86_64.jar",
        );
        if cfg!(target_os = "macos") {
            assert_eq!(
                flag_count, 1,
                "macOS must pass -XstartOnFirstThread once: {out}"
            );
            assert!(out.contains(":"));
            if cfg!(target_arch = "aarch64") {
                assert!(arm64_native.is_file());
                assert!(!x64_native.exists());
                assert!(!patch_native.exists());
                assert!(netty_arm64.is_file());
                assert!(!netty_x64.exists());
                assert!(out.contains("lwjgl-3.3.3-natives-macos-arm64.jar"));
                assert!(!out.contains("lwjgl-3.3.3-natives-macos.jar"));
                assert!(out.contains("netty-transport-native-kqueue-4.4.1.Final-osx-aarch_64.jar"));
                assert!(!out.contains("netty-transport-native-kqueue-4.4.1.Final-osx-x86_64.jar"));
            } else {
                assert!(x64_native.is_file());
                assert!(patch_native.is_file());
                assert!(!arm64_native.exists());
                assert!(netty_x64.is_file());
                assert!(!netty_arm64.exists());
                assert!(out.contains("lwjgl-3.3.3-natives-macos.jar"));
                assert!(!out.contains("lwjgl-3.3.3-natives-macos-arm64.jar"));
                assert!(out.contains("lwjgl-freetype-3.3.3-natives-macos-patch.jar"));
                assert!(out.contains("netty-transport-native-kqueue-4.4.1.Final-osx-x86_64.jar"));
                assert!(!out.contains("netty-transport-native-kqueue-4.4.1.Final-osx-aarch_64.jar"));
            }
        } else {
            assert_eq!(
                flag_count, 0,
                "non-macOS must not pass -XstartOnFirstThread"
            );
            assert!(!arm64_native.exists());
            assert!(!x64_native.exists());
            assert!(!patch_native.exists());
            assert!(!netty_arm64.exists());
            assert!(!netty_x64.exists());
            assert!(!out.contains("natives-macos"));
        }
    }
    drop(server);
    let _ = fs::remove_dir_all(&data_dir);
}

#[test]
fn mod_loader_lite_macos_plans() {
    let temp = TempDir::new("m443-loaders");
    let data_dir = temp.path.join("data");
    let jdk = fake_jdk(&temp.path, 21);
    let java_path = jdk_java(&jdk).to_string_lossy().into_owned();
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let base = format!("http://{}", listener.local_addr().unwrap());
    let mut routes = HashMap::new();
    let native_jar = legacy_native_jar();
    let mut entries = Vec::new();
    add_modern_version(&mut routes, &base, "1.21.1-lite", true, 21, &mut entries);
    add_legacy_version(&mut routes, &base, "1.12.2-lite", &native_jar, &mut entries);
    add_meta_loader_fixture(&mut routes, &base, "Fabric", "1.21.1-lite", "0.20.1");
    add_meta_loader_fixture(&mut routes, &base, "Quilt", "1.21.1-lite", "0.30.2");
    add_processor_loader_lite_fixture(
        &mut routes,
        &base,
        "Forge",
        "1.21.1-lite",
        "1.21.1-lite-47.4.32",
        "1.21.1-lite-forge-47.4.32",
    );
    add_processor_loader_lite_fixture(
        &mut routes,
        &base,
        "NeoForge",
        "1.21.1-lite",
        "1.21.1-lite-47.1.106",
        "1.21.1-lite-forge-47.1.106",
    );
    add_processor_loader_lite_fixture(
        &mut routes,
        &base,
        "Forge",
        "1.12.2-lite",
        "1.12.2-lite-14.23.5.2864",
        "1.12.2-lite-forge-14.23.5.2864",
    );
    install_manifest(&mut routes, &entries);
    let server = FixtureServer::start(listener, routes);
    write_fixture_config(&data_dir, &server.base_url);

    for (instance, version) in [
        ("fabric-inst", "1.21.1-lite"),
        ("quilt-inst", "1.21.1-lite"),
        ("forge-inst", "1.21.1-lite"),
        ("neoforge-inst", "1.21.1-lite"),
        ("forge-legacy", "1.12.2-lite"),
    ] {
        let install = run_sigilnest(
            &data_dir,
            &jdk,
            &["install", version, "--instance", instance],
            &[],
        );
        assert_success(&install, "install loader base instance");
    }

    let loaders = [
        (
            "fabric-inst",
            "Fabric",
            "0.20.1",
            "net.fabricmc.loader.impl.launch.knot.KnotClient",
            "-DfabricLoaderFixture=true",
            true,
        ),
        (
            "quilt-inst",
            "Quilt",
            "0.30.2",
            "org.quiltmc.loader.impl.launch.knot.KnotClient",
            "-DquiltLoaderFixture=true",
            true,
        ),
        (
            "forge-inst",
            "Forge",
            "1.21.1-lite-47.4.32",
            "com.example.ForgeLiteMain",
            "-DloaderFixture=true",
            true,
        ),
        (
            "neoforge-inst",
            "NeoForge",
            "1.21.1-lite-47.1.106",
            "com.example.NeoForgeLiteMain",
            "-DloaderFixture=true",
            true,
        ),
        (
            "forge-legacy",
            "Forge",
            "1.12.2-lite-14.23.5.2864",
            "com.example.ForgeLiteMain",
            "--tweakClass",
            false,
        ),
    ];
    for (instance, loader, version, main_class, marker, modern) in loaders {
        let install = run_sigilnest(
            &data_dir,
            &jdk,
            &[
                "loader",
                "install",
                instance,
                loader,
                "--version",
                version,
                "--java",
                &java_path,
            ],
            &[],
        );
        assert_success(&install, "install loader-lite fixture");
        let plan = run_sigilnest(
            &data_dir,
            &jdk,
            &["plan", instance, "--dry-run"],
            &auth_env(),
        );
        assert_success(&plan, "plan loader-lite fixture");
        let out = String::from_utf8_lossy(&plan.stdout);
        assert!(
            out.contains(main_class),
            "plan output missing {main_class}: {out}"
        );
        assert!(out.contains(marker), "plan output missing {marker}: {out}");
        assert!(!out.contains("fixture-secret-token"));
        let flag_count = out.matches("-XstartOnFirstThread").count();
        if cfg!(target_os = "macos") && modern {
            assert_eq!(
                flag_count, 1,
                "{instance} must pass -XstartOnFirstThread once: {out}"
            );
        } else {
            assert_eq!(
                flag_count, 0,
                "{instance} must not pass -XstartOnFirstThread: {out}"
            );
        }
    }
    drop(server);
    let _ = fs::remove_dir_all(&data_dir);
}
