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

fn test_keyring_secret_path(dir: &Path, service: &str, account: &str) -> PathBuf {
    let mut bytes = service.as_bytes().to_vec();
    bytes.push(0);
    bytes.extend_from_slice(account.as_bytes());
    dir.join(format!("{}.secret", sha1_hex(&bytes)))
}

fn sha256_hex(bytes: &[u8]) -> String {
    let digest = <Sha256 as sha2::Digest>::digest(bytes);
    digest.iter().map(|byte| format!("{byte:02x}")).collect()
}

fn host_adoptium_os() -> &'static str {
    if cfg!(target_os = "windows") {
        "windows"
    } else if cfg!(target_os = "macos") {
        "mac"
    } else {
        "linux"
    }
}

fn host_adoptium_arch() -> &'static str {
    match std::env::consts::ARCH {
        "x86_64" => "x64",
        "aarch64" => "aarch64",
        "x86" => "x86",
        "arm" => "arm",
        other => other,
    }
}

fn build_fake_jdk_archive(major: u32) -> (String, Vec<u8>) {
    let release = format!(
        "IMPLEMENTOR=\"Eclipse Adoptium\"\nJAVA_VERSION=\"{major}.0.1\"\nOS_ARCH=\"{}\"\n",
        std::env::consts::ARCH
    );
    let helper_bytes = fs::read(env!("SIGILNEST_TEST_HELPER")).unwrap();
    if cfg!(target_os = "windows") {
        let name = format!(
            "OpenJDK{major}U-jdk_test_windows_{}_hotspot.zip",
            host_adoptium_arch()
        );
        let bytes = build_zip(&[
            ("jdk-test/release", release.as_bytes()),
            ("jdk-test/bin/java.exe", helper_bytes.as_slice()),
        ]);
        return (name, bytes);
    }
    let name = format!(
        "OpenJDK{major}U-jdk_test_{}_hotspot.tar.gz",
        host_adoptium_arch()
    );
    let encoder = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::default());
    let mut builder = tar::Builder::new(encoder);
    {
        let mut add = |path: &str, data: &[u8], mode: u32| {
            let mut header = tar::Header::new_gnu();
            header.set_path(path).unwrap();
            header.set_size(data.len() as u64);
            header.set_mode(mode);
            header.set_cksum();
            builder.append(&header, data).unwrap();
        };
        add("jdk-test/release", release.as_bytes(), 0o644);
        add("jdk-test/bin/java", &helper_bytes, 0o755);
        add(
            "jdk-test/legal/java.base/LICENSE",
            b"fixture-license",
            0o644,
        );
    }
    let mut link = tar::Header::new_gnu();
    link.set_path("jdk-test/legal/java.xml/LICENSE").unwrap();
    link.set_entry_type(tar::EntryType::Symlink);
    link.set_link_name("../java.base/LICENSE").unwrap();
    link.set_size(0);
    link.set_mode(0o777);
    link.set_cksum();
    builder.append(&link, &[][..]).unwrap();
    let bytes = builder.into_inner().unwrap().finish().unwrap();
    (name, bytes)
}

fn add_adoptium_fixture(
    routes: &mut HashMap<String, Vec<u8>>,
    server_base: &str,
    major: u32,
    tamper_checksum: bool,
) {
    let (name, archive) = build_fake_jdk_archive(major);
    let archive_path = format!("/jdk/{major}/{name}");
    routes.insert(archive_path.clone(), archive.clone());
    let checksum = if tamper_checksum {
        "0".repeat(64)
    } else {
        sha256_hex(&archive)
    };
    let asset = json!([{
        "release_name": format!("jdk-{major}.0.1+1"),
        "version": {
            "major": major,
            "openjdk_version": format!("{major}.0.1")
        },
        "binary": {
            "os": host_adoptium_os(),
            "architecture": host_adoptium_arch(),
            "image_type": "jdk",
            "package": {
                "name": name,
                "link": format!("{server_base}{archive_path}"),
                "size": archive.len(),
                "checksum": checksum,
                "checksum_link": format!("{server_base}{archive_path}.sha256.txt")
            }
        }
    }]);
    routes.insert(
        format!("/v3/assets/latest/{major}/hotspot"),
        serde_json::to_vec(&asset).unwrap(),
    );
}

fn enable_fixture_managed_java(data_dir: &Path, server_base: &str) {
    let path = data_dir.join("config.toml");
    let mut text = fs::read_to_string(&path).unwrap();
    text.push_str(&format!(
        "adoptium_api_url = \"{server_base}/v3\"\njava_auto_install = true\n"
    ));
    fs::write(path, text).unwrap();
}

fn count_files(dir: &Path) -> usize {
    match fs::read_dir(dir) {
        Ok(entries) => entries.count(),
        Err(_) => 0,
    }
}

fn assert_no_secrets(text: &str, label: &str) {
    for secret in [
        "test-device-code-secret",
        "ms-access-secret",
        "ms-refresh-secret",
        "mc-access-secret",
        "xsts-token-secret",
        "xbl-token-secret",
        "ms-refresh-rotated",
        "mc-access-refreshed-token",
    ] {
        assert!(
            !text.contains(secret),
            "{label} leaked secret marker {secret}: {text}"
        );
    }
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
            "IMPLEMENTOR=\"SigilNest Tests\"\nJAVA_VERSION=\"17.0.2\"\nOS_ARCH=\"{}\"\n",
            std::env::consts::ARCH
        ),
    )
    .unwrap();
    jdk
}

fn fake_jdk_with_script(root: &Path) -> PathBuf {
    fake_jdk(root)
}

fn fake_processor_jdk(root: &Path) -> PathBuf {
    fake_jdk(root)
}

fn jdk_java(jdk: &Path) -> PathBuf {
    jdk.join("bin")
        .join(if cfg!(windows) { "java.exe" } else { "java" })
}

fn add_sidecars(routes: &mut HashMap<String, Vec<u8>>, path: &str, bytes: &[u8]) {
    routes.insert(path.to_string(), bytes.to_vec());
    routes.insert(format!("{path}.sha1"), sha1_hex(bytes).into_bytes());
    routes.insert(format!("{path}.sha256"), sha256_hex(bytes).into_bytes());
}

fn enable_fixture_loaders(data_dir: &Path, server_base: &str) {
    let path = data_dir.join("config.toml");
    let mut text = fs::read_to_string(&path).unwrap();
    text.push_str(&format!(
        "fabric_meta_url = \"{server_base}/fabric/v2\"\n\
         quilt_meta_url = \"{server_base}/quilt/v3\"\n\
         forge_maven_url = \"{server_base}/forge\"\n\
         neoforge_maven_url = \"{server_base}/neoforge\"\n\
         libraries_url = \"{server_base}/minecraft-libs\"\n"
    ));
    fs::write(path, text).unwrap();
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
    base_url: &str,
    loader: &str,
    mc: &str,
    versions: &[(&str, bool)],
    bad_inherits: Option<&str>,
) {
    let lower = loader.to_lowercase();
    let list_entries = versions
        .iter()
        .map(|(version, stable)| {
            if loader == "Fabric" {
                json!({"loader": {"version": version, "stable": stable}})
            } else {
                json!({"loader": {"version": version}})
            }
        })
        .collect::<Vec<_>>();
    routes.insert(
        format!(
            "/{lower}/v{}/versions/loader/{mc}",
            if loader == "Fabric" { "2" } else { "3" }
        ),
        serde_json::to_vec(&list_entries).unwrap(),
    );
    let artifact_dir = format!("/{lower}-libs");
    let a_bytes = format!("{lower}-artifact-a").into_bytes();
    let b_bytes = format!("{lower}-artifact-b").into_bytes();
    let a_path = format!("{artifact_dir}/example/{lower}-a/1.0/{lower}-a-1.0.jar");
    let b_path = format!("{artifact_dir}/example/{lower}-b/1.0/{lower}-b-1.0.jar");
    add_sidecars(routes, &a_path, &a_bytes);
    add_sidecars(routes, &b_path, &b_bytes);
    for (version, _stable) in versions {
        let profile_id = if loader == "Fabric" {
            format!("fabric-loader-{version}-{mc}")
        } else {
            format!("quilt-loader-{version}-{mc}")
        };
        let inherits = bad_inherits.unwrap_or(mc);
        let profile = json!({
            "id": profile_id,
            "inheritsFrom": inherits,
            "mainClass": if loader == "Fabric" {
                "net.fabricmc.loader.impl.launch.knot.KnotClient"
            } else {
                "org.quiltmc.loader.impl.launch.knot.KnotClient"
            },
            "type": "release",
            "releaseTime": "2026-01-01T00:00:00+00:00",
            "time": "2026-01-01T00:00:00+00:00",
            "arguments": {
                "game": [],
                "jvm": [format!("-D{lower}LoaderFixture=true")]
            },
            "libraries": [
                {
                    "name": format!("example:{lower}-a:1.0"),
                    "url": format!("{base_url}{artifact_dir}/"),
                    "sha1": sha1_hex(&a_bytes),
                    "size": a_bytes.len()
                },
                {
                    "name": format!("example:{lower}-b:1.0"),
                    "url": format!("{base_url}{artifact_dir}/")
                }
            ]
        });
        routes.insert(
            format!(
                "/{lower}/v{}/versions/loader/{mc}/{version}/profile/json",
                if loader == "Fabric" { "2" } else { "3" }
            ),
            serde_json::to_vec(&profile).unwrap(),
        );
    }
}

fn sha1_of(text: &[u8]) -> String {
    sha1_hex(text)
}

fn add_processor_loader_fixture(
    routes: &mut HashMap<String, Vec<u8>>,
    base_url: &str,
    loader: &str,
    mc: &str,
    artifact_version: &str,
    profile_id: &str,
    fail_processor: bool,
) {
    let mappings = b"fixture-mappings\n";
    let official = b"fixture-official\n";
    let patched = b"fixture-patched-client\n";
    let processor_bytes = build_zip(&[(
        "META-INF/MANIFEST.MF",
        b"Manifest-Version: 1.0\nMain-Class: fixture.ProcessorMain\n".as_slice(),
    )]);
    let toolinput_bytes = b"fixture-toolinput-zip";
    let loader_lib_bytes = b"fixture-loader-lib";
    let fixture_lib_prefix = if loader == "Forge" {
        "/forge-libs"
    } else {
        "/neoforge-libs"
    };
    let processor_path = format!("{fixture_lib_prefix}/example/processor/1.0/processor-1.0.jar");
    let toolinput_path = format!("{fixture_lib_prefix}/example/toolinput/1.0/toolinput-1.0.zip");
    let loader_lib_path = format!("{fixture_lib_prefix}/example/loader-lib/2.0/loader-lib-2.0.jar");
    add_sidecars(routes, &processor_path, &processor_bytes);
    add_sidecars(routes, &toolinput_path, toolinput_bytes);
    add_sidecars(routes, &loader_lib_path, loader_lib_bytes);
    let generated_path = format!("example/forge/{profile_id}/forge-{profile_id}-client.jar");
    let mappings_sha = sha1_of(mappings);
    let official_sha = sha1_of(official);
    let patched_sha = sha1_of(patched);
    let mut processor_args = vec![
        "--input".to_string(),
        "[example:toolinput:1.0@zip]".to_string(),
        "--patch".to_string(),
        "{BINPATCH}".to_string(),
        "--installer".to_string(),
        "{INSTALLER}".to_string(),
        "--minecraft".to_string(),
        "{MINECRAFT_JAR}".to_string(),
        "--side".to_string(),
        "{SIDE}".to_string(),
        "--root".to_string(),
        "{ROOT}".to_string(),
        "--output".to_string(),
        "{MOJMAPS}".to_string(),
        "--output".to_string(),
        "{MC_OFF}".to_string(),
        "--output".to_string(),
        "{PATCHED}".to_string(),
    ];
    if fail_processor {
        processor_args.push("--fail".to_string());
    }
    let processor = json!({
        "jar": "example:processor:1.0",
        "classpath": ["example:processor:1.0"],
        "args": processor_args,
        "outputs": {
            "{MOJMAPS}": "{MOJMAPS_SHA}",
            "{MC_OFF}": "{MC_OFF_SHA}",
            "{PATCHED}": "{PATCHED_SHA}"
        }
    });
    let server_processor = json!({
        "sides": ["server"],
        "jar": "example:processor:1.0",
        "classpath": ["example:processor:1.0"],
        "args": ["--server-only", "--fail", "--output", "{SERVER_ONLY}"]
    });
    let install_profile = json!({
        "spec": 1,
        "profile": if loader == "Forge" { "forge" } else { "NeoForge" },
        "version": profile_id,
        "minecraft": mc,
        "json": "/version.json",
        "libraries": [
            {
                "name": "example:processor:1.0",
                "downloads": {"artifact": {
                    "path": "example/processor/1.0/processor-1.0.jar",
                    "url": format!("{base_url}{processor_path}"),
                    "sha1": sha1_of(&processor_bytes),
                    "size": processor_bytes.len()
                }}
            },
            {
                "name": "example:toolinput:1.0@zip",
                "downloads": {"artifact": {
                    "path": "example/toolinput/1.0/toolinput-1.0.zip",
                    "url": format!("{base_url}{toolinput_path}"),
                    "sha1": sha1_of(toolinput_bytes),
                    "size": toolinput_bytes.len()
                }}
            }
        ],
        "processors": [processor, server_processor],
        "data": {
            "BINPATCH": {"client": "/data/client.bin", "server": "/data/server.bin"},
            "MOJMAPS": {"client": format!("[example:client:{mc}:mappings@txt]")},
            "MOJMAPS_SHA": {"client": format!("'{mappings_sha}'")},
            "MC_OFF": {"client": format!("[example:client:{mc}:official]")},
            "MC_OFF_SHA": {"client": format!("'{official_sha}'")},
            "PATCHED": {"client": format!("[example:forge:{profile_id}:client]")},
            "PATCHED_SHA": {"client": format!("'{patched_sha}'")},
            "SERVER_ONLY": {"client": format!("[example:server:{mc}:only]")},
            "SERVER_ONLY_SHA": {"client": format!("'{}'", "1".repeat(40))}
        }
    });
    let version = json!({
        "id": profile_id,
        "inheritsFrom": mc,
        "mainClass": "com.example.LoaderMain",
        "type": "release",
        "releaseTime": "2026-01-01T00:00:00+00:00",
        "time": "2026-01-01T00:00:00+00:00",
        "arguments": {
            "game": ["--loader-marker", "${version_name}"],
            "jvm": ["-DloaderFixture=true"]
        },
        "libraries": [
            {
                "name": format!("example:forge:{profile_id}:client"),
                "downloads": {"artifact": {
                    "path": generated_path,
                    "url": "",
                    "sha1": patched_sha,
                    "size": patched.len()
                }}
            },
            {
                "name": "example:loader-lib:2.0",
                "downloads": {"artifact": {
                    "path": "example/loader-lib/2.0/loader-lib-2.0.jar",
                    "url": format!("{base_url}{loader_lib_path}"),
                    "sha1": sha1_of(loader_lib_bytes),
                    "size": loader_lib_bytes.len()
                }}
            }
        ]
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
        ("data/client.bin", b"fixture-patch"),
    ]);
    let (installer_path, metadata_path) = if loader == "Forge" {
        (
            format!("/forge/net/minecraftforge/forge/{artifact_version}/forge-{artifact_version}-installer.jar"),
            "/forge/net/minecraftforge/forge/maven-metadata.xml".to_string(),
        )
    } else {
        (
            format!("/neoforge/net/neoforged/forge/{artifact_version}/forge-{artifact_version}-installer.jar"),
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
    let versions_refs: Vec<&str> = metadata_versions.iter().map(String::as_str).collect();
    routes.insert(metadata_path, maven_metadata_xml(&versions_refs));
}

fn add_forge_legacy_1_12_fixture(
    routes: &mut HashMap<String, Vec<u8>>,
    base_url: &str,
    mc: &str,
    artifact_version: &str,
    profile_id: &str,
) {
    let universal = b"legacy-forge-1.12-universal";
    let legacy_lib = b"legacy-lib-content";
    let lib_path = "/legacy-libs/example/legacy-lib/1.0/legacy-lib-1.0.jar";
    add_sidecars(routes, lib_path, legacy_lib);
    let coords = format!("net.minecraftforge:forge:{artifact_version}");
    let forge_rel =
        format!("net/minecraftforge/forge/{artifact_version}/forge-{artifact_version}.jar");
    let version = json!({
        "id": profile_id,
        "inheritsFrom": mc,
        "mainClass": "net.minecraft.launchwrapper.Launch",
        "type": "release",
        "time": "2026-01-01T00:00:00+00:00",
        "releaseTime": "2026-01-01T00:00:00+00:00",
        "minecraftArguments": "--username ${auth_player_name} --version ${version_name} --gameDir ${game_directory} --assetsDir ${assets_root} --assetIndex ${assets_index_name} --uuid ${auth_uuid} --accessToken ${auth_access_token} --tweakClass fixture.Tweaker",
        "libraries": [
            {
                "name": coords,
                "downloads": {"artifact": {
                    "path": forge_rel,
                    "url": "",
                    "sha1": sha1_of(universal),
                    "size": universal.len()
                }}
            },
            {
                "name": "example:legacy-lib:1.0",
                "url": format!("{base_url}/legacy-libs/"),
                "sha1": sha1_of(legacy_lib)
            }
        ]
    });
    let install_profile = json!({
        "spec": 0,
        "profile": "forge",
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
        (format!("maven/{forge_rel}").as_str(), universal.as_slice()),
    ]);
    let installer_path = format!(
        "/forge/net/minecraftforge/forge/{artifact_version}/forge-{artifact_version}-installer.jar"
    );
    add_sidecars(routes, &installer_path, &installer);
    let universal_path = format!(
        "/forge/net/minecraftforge/forge/{artifact_version}/forge-{artifact_version}-universal.jar"
    );
    add_sidecars(routes, &universal_path, universal);
    let metadata_path = "/forge/net/minecraftforge/forge/maven-metadata.xml".to_string();
    let mut versions = Vec::new();
    if let Some(existing) = routes.get(&metadata_path) {
        let text = String::from_utf8_lossy(existing).to_string();
        for line in text.lines() {
            if let Some(start) = line.find("<version>") {
                if let Some(end) = line.find("</version>") {
                    versions.push(line[start + 9..end].to_string());
                }
            }
        }
    }
    if !versions.iter().any(|item| item == artifact_version) {
        versions.push(artifact_version.to_string());
    }
    let refs: Vec<&str> = versions.iter().map(String::as_str).collect();
    routes.insert(metadata_path, maven_metadata_xml(&refs));
}

fn add_forge_legacy_1_7_fixture(
    routes: &mut HashMap<String, Vec<u8>>,
    base_url: &str,
    mc: &str,
    artifact_version: &str,
    profile_id: &str,
) {
    let universal = b"legacy-forge-1.7-universal";
    let old_lib = b"old-lib-content";
    let old_lib_path = "/minecraft-libs/example/old-lib/1.0/old-lib-1.0.jar";
    add_sidecars(routes, old_lib_path, old_lib);
    let file_name = format!("forge-{artifact_version}-universal.jar");
    let coordinate = format!("net.minecraftforge:forge:{artifact_version}");
    let version_info = json!({
        "id": profile_id,
        "inheritsFrom": mc,
        "jar": mc,
        "mainClass": "net.minecraft.launchwrapper.Launch",
        "type": "release",
        "time": "2026-01-01T00:00:00+00:00",
        "releaseTime": "2026-01-01T00:00:00+00:00",
        "minecraftArguments": "--username ${auth_player_name} --version ${version_name} --gameDir ${game_directory} --assetsDir ${assets_root} --assetIndex ${assets_index_name} --uuid ${auth_uuid} --accessToken ${auth_access_token} --userProperties ${user_properties} --userType ${user_type} --tweakClass fixture.LegacyTweaker",
        "libraries": [
            {"name": coordinate, "url": format!("{base_url}/forge/")},
            {"name": "example:old-lib:1.0"}
        ]
    });
    let install_profile = json!({
        "install": {
            "profileName": "Forge",
            "target": profile_id,
            "path": coordinate,
            "version": "Forge fixture",
            "filePath": file_name,
            "minecraft": mc
        },
        "versionInfo": version_info
    });
    let installer = build_zip(&[
        (
            "install_profile.json",
            serde_json::to_vec(&install_profile).unwrap().as_slice(),
        ),
        (file_name.as_str(), universal.as_slice()),
    ]);
    let installer_path = format!(
        "/forge/net/minecraftforge/forge/{artifact_version}/forge-{artifact_version}-installer.jar"
    );
    add_sidecars(routes, &installer_path, &installer);
    let universal_path = format!(
        "/forge/net/minecraftforge/forge/{artifact_version}/forge-{artifact_version}-universal.jar"
    );
    add_sidecars(routes, &universal_path, universal);
    let metadata_path = "/forge/net/minecraftforge/forge/maven-metadata.xml".to_string();
    let mut versions = Vec::new();
    if let Some(existing) = routes.get(&metadata_path) {
        let text = String::from_utf8_lossy(existing).to_string();
        for line in text.lines() {
            if let Some(start) = line.find("<version>") {
                if let Some(end) = line.find("</version>") {
                    versions.push(line[start + 9..end].to_string());
                }
            }
        }
    }
    if !versions.iter().any(|item| item == artifact_version) {
        versions.push(artifact_version.to_string());
    }
    let refs: Vec<&str> = versions.iter().map(String::as_str).collect();
    routes.insert(metadata_path, maven_metadata_xml(&refs));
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

fn run_sigilnest_from_dir(cwd: &Path, data_dir: &Path, java_home: &Path, args: &[&str]) -> Output {
    let mut command = Command::new(env!("CARGO_BIN_EXE_sigilnest"));
    command
        .current_dir(cwd)
        .arg("--data-dir")
        .arg(data_dir)
        .args(args);
    clear_project_env(&mut command, java_home);
    command
        .output()
        .expect("run sigilnest binary from custom cwd")
}

fn default_data_base(home: &Path, xdg_data: &Path) -> PathBuf {
    if cfg!(windows) {
        xdg_data.to_path_buf()
    } else if cfg!(target_os = "macos") {
        home.join("Library").join("Application Support")
    } else {
        xdg_data.to_path_buf()
    }
}

fn toml_escaped_path(path: &Path) -> String {
    path.to_string_lossy()
        .replace('\\', "\\\\")
        .replace('"', "\\\"")
}

fn toml_contains_value(text: &str, value: &str) -> bool {
    let escaped = value.replace('\\', "\\\\").replace('"', "\\\"");
    text.contains(&escaped) || text.contains(value)
}

fn default_app_names() -> (&'static str, &'static str) {
    if cfg!(windows) || cfg!(target_os = "macos") {
        ("SigilNest", "Glyph")
    } else {
        ("sigilnest", "glyph")
    }
}

fn run_sigilnest_default(
    home: &Path,
    data_base: &Path,
    java_home: &Path,
    args: &[&str],
    extra_env: &[(&str, &str)],
) -> Output {
    let mut command = Command::new(env!("CARGO_BIN_EXE_sigilnest"));
    command.current_dir(env!("CARGO_MANIFEST_DIR")).args(args);
    clear_project_env(&mut command, java_home);
    command.env("HOME", home).env("USERPROFILE", home);
    if cfg!(windows) {
        command
            .env("APPDATA", data_base)
            .env("LOCALAPPDATA", home.join("AppData").join("Local"));
    } else if cfg!(target_os = "macos") {
        // macOS uses HOME/Library/Application Support; HOME is sufficient.
    } else {
        command
            .env("XDG_DATA_HOME", data_base)
            .env("XDG_CONFIG_HOME", home.join(".config"))
            .env("XDG_CACHE_HOME", home.join(".cache"));
    }
    for (key, value) in extra_env {
        command.env(key, value);
    }
    command
        .output()
        .expect("run sigilnest binary with default data dir")
}

fn seed_legacy_data_dir(legacy: &Path) {
    fs::create_dir_all(legacy.join("instances/migrated/minecraft/saves/world")).unwrap();
    fs::create_dir_all(legacy.join("instances/migrated/minecraft/mods")).unwrap();
    fs::create_dir_all(legacy.join("cache/avatars")).unwrap();
    fs::create_dir_all(legacy.join("java/21/legal")).unwrap();
    fs::create_dir_all(legacy.join("logs")).unwrap();
    fs::write(legacy.join("config.toml"), "ui_theme = \"dark\"\n").unwrap();
    fs::write(
        legacy.join("accounts.json"),
        "{\"active\":\"\",\"accounts\":[]}\n",
    )
    .unwrap();
    fs::write(
        legacy.join("instances/migrated/instance.json"),
        "{\"name\":\"migrated\",\"version_id\":\"1.21.1\"}\n",
    )
    .unwrap();
    fs::write(
        legacy.join("instances/migrated/minecraft/saves/world/level.dat"),
        b"world-data",
    )
    .unwrap();
    fs::write(
        legacy.join("instances/migrated/minecraft/mods/example.jar"),
        b"mod-data",
    )
    .unwrap();
    fs::write(legacy.join("cache/avatars/avatar.png"), b"avatar").unwrap();
    fs::write(legacy.join("java/21/.glyph-java.json"), "{\"schema\":1}\n").unwrap();
    fs::write(legacy.join("java/21/legal/LICENSE"), "license").unwrap();
    fs::write(legacy.join("logs/latest.log"), "old log\n").unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(
            legacy.join("accounts.json"),
            fs::Permissions::from_mode(0o600),
        )
        .unwrap();
        std::os::unix::fs::symlink("../legal/LICENSE", legacy.join("java/21/legal/link")).unwrap();
    }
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
    build_fixture_with_java(server_base, native_jar, 17)
}

fn build_fixture_with_java(
    server_base: &str,
    native_jar: Option<Vec<u8>>,
    java_major: u32,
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
    let osx_only_bytes = b"x".to_vec();
    let logging_bytes = b"<Configuration/>".to_vec();
    routes.insert("/client.jar".to_string(), client_bytes.clone());
    routes.insert(
        "/libraries/a/b/1/b-1.jar".to_string(),
        library_bytes.clone(),
    );
    routes.insert("/libraries/o/s/x.jar".to_string(), osx_only_bytes.clone());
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
                "sha1": sha1_hex(&osx_only_bytes),
                "size": osx_only_bytes.len()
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
        "javaVersion": {"majorVersion": java_major},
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
                "--xuid", "${auth_xuid}",
                {"rules": [{"action": "allow", "features": {"has_custom_resolution": true}}], "value": ["--width", "${resolution_width}", "--height", "${resolution_height}"]},
                {"rules": [{"action": "allow", "features": {"has_quick_plays_support": true}}], "value": ["--quickPlayPath", "${quickPlayPath}"]},
                {"rules": [{"action": "allow", "features": {"is_quick_play_singleplayer": true}}], "value": ["--quickPlaySingleplayer", "${quickPlaySingleplayer}"]},
                {"rules": [{"action": "allow", "features": {"is_quick_play_multiplayer": true}}], "value": ["--quickPlayMultiplayer", "${quickPlayMultiplayer}"]},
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

const TEST_CLIENT_ID: &str = "00001111-aaaa-2222-bbbb-3333cccc4444";

struct AuthMockState {
    device_polls: usize,
    refresh_calls: usize,
    launcher_logins: usize,
    profile_id: String,
    profile_name: String,
    xuid: String,
    decline_device: bool,
    reject_refresh: bool,
    disable_primary_login: bool,
}

struct AuthMockServer {
    base_url: String,
    state: Arc<Mutex<AuthMockState>>,
    stop: Arc<AtomicBool>,
    handle: Option<thread::JoinHandle<()>>,
}

impl AuthMockServer {
    fn start() -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        listener.set_nonblocking(true).unwrap();
        let addr = listener.local_addr().unwrap();
        let base_url = format!("http://{addr}");
        let state = Arc::new(Mutex::new(AuthMockState {
            device_polls: 0,
            refresh_calls: 0,
            launcher_logins: 0,
            profile_id: "0123456789abcdef0123456789abcdef".to_string(),
            profile_name: "AuthPlayer".to_string(),
            xuid: "1234567890123456".to_string(),
            decline_device: false,
            reject_refresh: false,
            disable_primary_login: false,
        }));
        let stop = Arc::new(AtomicBool::new(false));
        let stop_thread = Arc::clone(&stop);
        let state_thread = Arc::clone(&state);
        let base_thread = base_url.clone();
        let handle = thread::spawn(move || {
            while !stop_thread.load(Ordering::Relaxed) {
                match listener.accept() {
                    Ok((stream, _)) => {
                        if stop_thread.load(Ordering::Relaxed) {
                            break;
                        }
                        let state = Arc::clone(&state_thread);
                        let base_url = base_thread.clone();
                        thread::spawn(move || handle_auth_connection(stream, &state, &base_url));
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
            state,
            stop,
            handle: Some(handle),
        }
    }

    fn set_profile(&self, id: &str, name: &str, xuid: &str) {
        let mut state = self.state.lock().unwrap();
        state.profile_id = id.to_string();
        state.profile_name = name.to_string();
        state.xuid = xuid.to_string();
    }

    fn set_decline_device(&self, value: bool) {
        self.state.lock().unwrap().decline_device = value;
    }

    fn set_reject_refresh(&self, value: bool) {
        self.state.lock().unwrap().reject_refresh = value;
    }

    fn set_disable_primary_login(&self, value: bool) {
        self.state.lock().unwrap().disable_primary_login = value;
    }

    fn refresh_calls(&self) -> usize {
        self.state.lock().unwrap().refresh_calls
    }

    fn stop(&mut self) {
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

fn auth_response(status: u16, value: Value) -> (u16, String) {
    (status, value.to_string())
}

fn test_skin_png() -> Vec<u8> {
    let mut image = image::RgbaImage::from_pixel(64, 64, image::Rgba([0, 0, 0, 0]));
    for y in 8..16u32 {
        for x in 8..16u32 {
            let color = if y < 11 {
                [0x3b, 0x2a, 0x1e, 0xff]
            } else if (x == 10 || x == 13) && (11..=12).contains(&y) {
                [0x5f, 0x8a, 0x3f, 0xff]
            } else if y >= 14 {
                [0x7a, 0x4a, 0x36, 0xff]
            } else {
                [0xd4, 0x9a, 0x6a, 0xff]
            };
            image.put_pixel(x, y, image::Rgba(color));
        }
    }
    for x in 40..48u32 {
        image.put_pixel(x, 8, image::Rgba([0x92, 0xe3, 0x58, 0xff]));
    }
    let mut cursor = Cursor::new(Vec::new());
    image::DynamicImage::ImageRgba8(image)
        .write_to(&mut cursor, image::ImageFormat::Png)
        .unwrap();
    cursor.into_inner()
}

fn handle_auth_connection(
    mut stream: TcpStream,
    state: &Arc<Mutex<AuthMockState>>,
    base_url: &str,
) {
    let _ = stream.set_nonblocking(false);
    let _ = stream.set_read_timeout(Some(Duration::from_secs(2)));
    let mut request = Vec::new();
    let mut buffer = [0u8; 4096];
    let mut header_end = None;
    while header_end.is_none() {
        match stream.read(&mut buffer) {
            Ok(0) => return,
            Ok(read) => {
                request.extend_from_slice(&buffer[..read]);
                if let Some(position) = request.windows(4).position(|window| window == b"\r\n\r\n")
                {
                    header_end = Some(position);
                }
            }
            Err(_) => return,
        }
    }
    let header_end = header_end.unwrap();
    let headers_text = String::from_utf8_lossy(&request[..header_end]).into_owned();
    let content_length = headers_text
        .lines()
        .find_map(|line| {
            let (key, value) = line.split_once(':')?;
            if key.eq_ignore_ascii_case("content-length") {
                value.trim().parse::<usize>().ok()
            } else {
                None
            }
        })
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
    let method = parts.next().unwrap_or("");
    let target = parts.next().unwrap_or("/");
    let path = target.split('?').next().unwrap_or("/");
    let authorization = headers_text
        .lines()
        .find_map(|line| {
            let (key, value) = line.split_once(':')?;
            if key.eq_ignore_ascii_case("authorization") {
                Some(value.trim().to_string())
            } else {
                None
            }
        })
        .unwrap_or_default();

    if method == "GET" && path == "/skin.png" {
        let body = test_skin_png();
        let header = format!(
            "HTTP/1.1 200 OK\r\nContent-Type: image/png\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
            body.len()
        );
        let _ = stream.write_all(header.as_bytes());
        let _ = stream.write_all(&body);
        let _ = stream.flush();
        return;
    }

    let (status, response_body) = if method == "POST" && path == "/devicecode" {
        let accepted_client = body.contains("client_id=00001111-aaaa-2222-bbbb-3333cccc4444")
            || body.contains("client_id=5754860b-7eec-470b-9c2f-87a49f5e1160");
        if !accepted_client || !body.contains("scope=XboxLive.signin%20XboxLive.offline_access") {
            auth_response(400, json!({"error": "invalid_request"}))
        } else {
            auth_response(
                200,
                json!({
                    "device_code": "test-device-code-secret",
                    "user_code": "TEST-CODE",
                    "verification_uri": format!("{base_url}/device"),
                    "expires_in": 60,
                    "interval": 1,
                    "message": "Enter TEST-CODE"
                }),
            )
        }
    } else if method == "POST" && path == "/token" {
        let mut guard = state.lock().unwrap();
        if body.contains("grant_type=refresh_token") {
            guard.refresh_calls += 1;
            if guard.reject_refresh {
                auth_response(400, json!({"error": "invalid_grant"}))
            } else if body.contains("refresh_token=ms-refresh-secret")
                || body.contains("refresh_token=ms-refresh-rotated")
            {
                auth_response(
                    200,
                    json!({
                        "token_type": "Bearer",
                        "expires_in": 3600,
                        "access_token": "ms-access-refreshed",
                        "refresh_token": "ms-refresh-rotated"
                    }),
                )
            } else {
                auth_response(400, json!({"error": "invalid_grant"}))
            }
        } else if body.contains("grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Adevice_code")
        {
            if guard.decline_device {
                auth_response(400, json!({"error": "authorization_declined"}))
            } else {
                guard.device_polls += 1;
                if guard.device_polls == 1 {
                    auth_response(400, json!({"error": "authorization_pending"}))
                } else {
                    auth_response(
                        200,
                        json!({
                            "token_type": "Bearer",
                            "expires_in": 3600,
                            "access_token": "ms-access-secret",
                            "refresh_token": "ms-refresh-secret"
                        }),
                    )
                }
            }
        } else {
            auth_response(400, json!({"error": "invalid_request"}))
        }
    } else if method == "POST" && path == "/user/authenticate" {
        let parsed: Value = serde_json::from_str(&body).unwrap_or(Value::Null);
        let ticket = parsed["Properties"]["RpsTicket"].as_str().unwrap_or("");
        if ticket == "d=ms-access-secret" || ticket == "d=ms-access-refreshed" {
            auth_response(
                200,
                json!({
                    "Token": "xbl-token-secret",
                    "DisplayClaims": {"xui": [{"uhs": "userhash-value"}]}
                }),
            )
        } else {
            auth_response(401, json!({"error": "invalid_ticket"}))
        }
    } else if method == "POST" && path == "/xsts/authorize" {
        let parsed: Value = serde_json::from_str(&body).unwrap_or(Value::Null);
        let token = parsed["Properties"]["UserTokens"][0].as_str().unwrap_or("");
        let relying = parsed["RelyingParty"].as_str().unwrap_or("");
        let sandbox = parsed["Properties"]["SandboxId"].as_str().unwrap_or("");
        if token == "xbl-token-secret"
            && relying == "rp://api.minecraftservices.com/"
            && sandbox == "RETAIL"
        {
            let guard = state.lock().unwrap();
            auth_response(
                200,
                json!({
                    "Token": "xsts-token-secret",
                    "DisplayClaims": {"xui": [{"uhs": "userhash-value", "xid": guard.xuid}]}
                }),
            )
        } else {
            auth_response(401, json!({"XErr": 2148916262u64}))
        }
    } else if method == "POST"
        && path == "/launcher/login"
        && state.lock().unwrap().disable_primary_login
    {
        auth_response(404, json!({"error": "not_found"}))
    } else if method == "POST"
        && (path == "/launcher/login" || path == "/authentication/login_with_xbox")
    {
        let parsed: Value = serde_json::from_str(&body).unwrap_or(Value::Null);
        let identity = if path == "/launcher/login" {
            parsed["xtoken"].as_str().unwrap_or("")
        } else {
            parsed["identityToken"].as_str().unwrap_or("")
        };
        let platform = parsed["platform"].as_str().unwrap_or("");
        if identity == "XBL3.0 x=userhash-value;xsts-token-secret"
            && (path == "/authentication/login_with_xbox" || platform == "PC_LAUNCHER")
        {
            let mut guard = state.lock().unwrap();
            guard.launcher_logins += 1;
            let token = if guard.launcher_logins == 1 {
                "mc-access-secret"
            } else {
                "mc-access-refreshed-token"
            };
            auth_response(
                200,
                json!({
                    "username": "00000000-0000-0000-0000-000000000000",
                    "roles": [],
                    "access_token": token,
                    "token_type": "Bearer",
                    "expires_in": 86400
                }),
            )
        } else {
            auth_response(401, json!({"error": "UNAUTHORIZED"}))
        }
    } else if method == "GET"
        && (path == "/entitlements/license" || path == "/entitlements/mcstore")
    {
        if authorization == "Bearer mc-access-secret"
            || authorization == "Bearer mc-access-refreshed-token"
        {
            auth_response(
                200,
                json!({
                    "items": [
                        {"name": "game_minecraft", "signature": "test"},
                        {"name": "product_minecraft", "signature": "test"}
                    ],
                    "signature": "test",
                    "keyId": "1"
                }),
            )
        } else {
            auth_response(401, json!({"path": path}))
        }
    } else if method == "GET" && path == "/minecraft/profile" {
        if authorization == "Bearer mc-access-secret"
            || authorization == "Bearer mc-access-refreshed-token"
        {
            let guard = state.lock().unwrap();
            if guard.profile_id.is_empty() {
                auth_response(404, json!({"error": "NOT_FOUND"}))
            } else {
                auth_response(
                    200,
                    json!({
                        "id": guard.profile_id,
                        "name": guard.profile_name,
                        "skins": [{
                            "id": "1111111111111111111111111111111111111111",
                            "state": "ACTIVE",
                            "url": format!("{base_url}/skin.png"),
                            "variant": "CLASSIC"
                        }]
                    }),
                )
            }
        } else {
            auth_response(401, json!({"path": path}))
        }
    } else {
        auth_response(404, json!({"error": "not_found"}))
    };

    let reason = match status {
        200 => "200 OK",
        400 => "400 Bad Request",
        401 => "401 Unauthorized",
        403 => "403 Forbidden",
        404 => "404 Not Found",
        _ => "500 Internal Server Error",
    };
    let mut response = format!(
        "HTTP/1.1 {reason}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        response_body.len()
    )
    .into_bytes();
    response.extend_from_slice(response_body.as_bytes());
    let _ = stream.write_all(&response);
    let _ = stream.flush();
}

#[test]
fn help_version_and_self_test_work() {
    let temp = TempDir::new("basic");
    let jdk = fake_jdk(&temp.path);

    let help = run_sigilnest(&temp.path.join("data"), &jdk, &["--help"], &[]);
    assert_success(&help, "help");
    let help_stdout = String::from_utf8_lossy(&help.stdout);
    assert!(help_stdout.contains("Usage: sigilnest <command>"));
    assert!(help_stdout.contains("install"));

    let version = run_sigilnest(&temp.path.join("data"), &jdk, &["version"], &[]);
    assert_success(&version, "version");
    assert!(String::from_utf8_lossy(&version.stdout).contains("SigilNest 0.1.0"));

    let self_test = run_sigilnest(&temp.path.join("data"), &jdk, &["self-test"], &[]);
    assert_success(&self_test, "self-test");
    let stdout = String::from_utf8_lossy(&self_test.stdout);
    assert!(stdout.contains("checks passed"), "stdout was: {stdout}");

    let config_dir = temp.path.join("config-data");
    let config_init = run_sigilnest(&config_dir, &jdk, &["config", "init"], &[]);
    assert_success(&config_init, "config init");
    let config_text = fs::read_to_string(config_dir.join("config.toml")).unwrap();
    assert!(config_text.contains("manifest_url"));
    assert!(config_text.contains("download_concurrency = 16"));
    let config_show = run_sigilnest(&config_dir, &jdk, &["config"], &[]);
    assert_success(&config_show, "config show");
    assert!(String::from_utf8_lossy(&config_show.stdout).contains("download_concurrency"));
}

#[test]
fn isolated_binary_runs_without_repository_or_rune_override() {
    let temp = TempDir::new("isolated-binary");
    let isolated = temp.path.join("outside/repo");
    fs::create_dir_all(&isolated).unwrap();
    let binary_name = if cfg!(windows) {
        "sigilnest.exe"
    } else {
        "sigilnest"
    };
    let binary = isolated.join(binary_name);
    fs::copy(env!("CARGO_BIN_EXE_sigilnest"), &binary).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(&binary, fs::Permissions::from_mode(0o755)).unwrap();
    }
    let unrelated_cwd = temp.path.join("unrelated-cwd");
    fs::create_dir_all(&unrelated_cwd).unwrap();
    let data_dir = temp.path.join("isolated data with spaces");
    let run = |args: &[&str]| {
        let mut command = Command::new(&binary);
        command
            .current_dir(&unrelated_cwd)
            .arg("--data-dir")
            .arg(&data_dir)
            .args(args);
        clear_project_env(&mut command, &fake_jdk(&temp.path));
        for (key, _) in env::vars_os() {
            let text = key.to_string_lossy();
            if text == "SIGILNEST_RUNE_DIR" || text == "GLYPH_RUNE_DIR" {
                command.env_remove(key);
            }
        }
        command.output().expect("run isolated binary")
    };

    let version = run(&["version"]);
    assert_success(&version, "isolated version");
    assert!(String::from_utf8_lossy(&version.stdout).contains("SigilNest"));

    let help = run(&["--help"]);
    assert_success(&help, "isolated help");
    assert!(String::from_utf8_lossy(&help.stdout).contains("Usage: sigilnest <command>"));

    let self_test = run(&["self-test"]);
    assert_success(&self_test, "isolated self-test");
    assert!(String::from_utf8_lossy(&self_test.stdout).contains("checks passed"));

    let init = run(&["config", "init"]);
    assert_success(&init, "isolated config init");
    assert!(data_dir.join("config.toml").is_file());

    let add = run(&["accounts", "add-offline", "IsolatedPlayer"]);
    assert_success(&add, "isolated offline account add");
    let list = run(&["accounts", "list"]);
    assert_success(&list, "isolated offline account list");
    assert!(String::from_utf8_lossy(&list.stdout).contains("IsolatedPlayer"));
}

#[test]
fn portable_marker_uses_portable_data_rebases_java_and_validates_markers() {
    let temp = TempDir::new("portable-mode");
    let jdk = fake_jdk(&temp.path);
    let binary_name = if cfg!(windows) {
        "sigilnest.exe"
    } else {
        "sigilnest"
    };
    let java_exe = if cfg!(windows) { "java.exe" } else { "java" };
    let isolated_home = temp.path.join("isolated-home");
    let isolated_appdata = temp.path.join("isolated-appdata");
    let isolated_local = temp.path.join("isolated-local");
    let isolated_xdg = temp.path.join("isolated-xdg");
    let unrelated_cwd = temp.path.join("unrelated-cwd");
    fs::create_dir_all(&isolated_home).unwrap();
    fs::create_dir_all(&isolated_appdata).unwrap();
    fs::create_dir_all(&isolated_local).unwrap();
    fs::create_dir_all(&isolated_xdg).unwrap();
    fs::create_dir_all(&unrelated_cwd).unwrap();

    let make_portable_dir = |name: &str, marker: Option<&str>| -> PathBuf {
        let dir = temp.path.join(name);
        fs::create_dir_all(&dir).unwrap();
        let exe = dir.join(binary_name);
        fs::copy(env!("CARGO_BIN_EXE_sigilnest"), &exe).unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mut permissions = fs::metadata(&exe).unwrap().permissions();
            permissions.set_mode(0o755);
            fs::set_permissions(&exe, permissions).unwrap();
        }
        if let Some(marker_text) = marker {
            fs::write(dir.join("portable.marker"), marker_text).unwrap();
        }
        dir
    };
    let run_in = |exe: &Path, args: &[&str], env_extra: &[(&str, &str)]| -> Output {
        let mut command = Command::new(exe);
        command.current_dir(&unrelated_cwd);
        command.args(args);
        clear_project_env(&mut command, &jdk);
        command.env("HOME", &isolated_home);
        command.env("USERPROFILE", &isolated_home);
        command.env("APPDATA", &isolated_appdata);
        command.env("LOCALAPPDATA", &isolated_local);
        command.env("XDG_DATA_HOME", &isolated_xdg);
        command.env("XDG_CONFIG_HOME", &isolated_xdg);
        command.env("XDG_CACHE_HOME", &isolated_xdg);
        for (key, value) in env_extra {
            command.env(key, value);
        }
        command.output().expect("run portable binary")
    };
    let normal_data_dir = if cfg!(windows) {
        isolated_appdata.join("SigilNest")
    } else if cfg!(target_os = "macos") {
        isolated_home.join("Library/Application Support/SigilNest")
    } else {
        isolated_xdg.join("sigilnest")
    };
    let assert_normal_data_absent = || {
        assert!(
            !normal_data_dir.exists(),
            "portable mode must not write normal data directory {}",
            normal_data_dir.display()
        );
    };

    let portable_root = make_portable_dir("Portable Test", Some("sigilnest-portable-v1\n"));
    let exe = portable_root.join(binary_name);
    let portable_data = portable_root.join("data");

    let version = run_in(&exe, &["version"], &[]);
    assert_success(&version, "portable version");
    assert!(String::from_utf8_lossy(&version.stdout).contains("SigilNest"));
    let init = run_in(&exe, &["config", "init"], &[]);
    assert_success(&init, "portable config init");
    assert!(portable_data.join("config.toml").is_file());
    let add = run_in(&exe, &["accounts", "add-offline", "PortableTester"], &[]);
    assert_success(&add, "portable offline account add");
    let select = run_in(&exe, &["accounts", "select", "PortableTester"], &[]);
    assert_success(&select, "portable offline account select");
    let offline = run_in(&exe, &["config", "set", "offline_mode", "true"], &[]);
    assert_success(&offline, "portable offline mode");
    assert!(portable_data.join("accounts.json").is_file());
    assert_normal_data_absent();

    let instance_dir = portable_data.join("instances/pdemo");
    fs::create_dir_all(instance_dir.join("minecraft/saves/world1")).unwrap();
    fs::write(
        instance_dir.join("minecraft/saves/world1/level.dat"),
        b"world",
    )
    .unwrap();
    let fake_java = portable_data.join("java/21/bin").join(java_exe);
    fs::create_dir_all(fake_java.parent().unwrap()).unwrap();
    fs::write(&fake_java, b"fake-java").unwrap();
    let instance = json!({
        "schema": 1,
        "name": "pdemo",
        "version_id": "1.21.1",
        "version_type": "release",
        "java_required": 21,
        "java_path": fake_java.to_string_lossy(),
        "java_major": 21
    });
    fs::write(instance_dir.join("instance.json"), instance.to_string()).unwrap();
    let config_path = portable_data.join("config.toml");
    let config_text = fs::read_to_string(&config_path).unwrap();
    let stale_literal = fake_java.to_string_lossy().replace('\'', "");
    let mut replaced = false;
    let updated_config = config_text
        .lines()
        .map(|line| {
            if line.trim_start().starts_with("java_path") {
                replaced = true;
                format!("java_path = '{stale_literal}'")
            } else {
                line.to_string()
            }
        })
        .collect::<Vec<_>>()
        .join("\n");
    assert!(replaced, "config.toml should contain java_path");
    fs::write(&config_path, format!("{updated_config}\n")).unwrap();

    let moved_root = temp.path.join("Moved Portable Ünïcode 2");
    let mut rename_attempts = 0;
    loop {
        match fs::rename(&portable_root, &moved_root) {
            Ok(()) => break,
            Err(error)
                if cfg!(windows)
                    && error.kind() == std::io::ErrorKind::PermissionDenied
                    && rename_attempts < 50 =>
            {
                rename_attempts += 1;
                std::thread::sleep(std::time::Duration::from_millis(100));
            }
            Err(error) => panic!("rename portable directory failed: {error}"),
        }
    }
    let moved_exe = moved_root.join(binary_name);
    let moved_data = moved_root.join("data");
    let moved_java = fs::canonicalize(moved_data.join("java/21/bin").join(java_exe)).unwrap();
    let accounts = run_in(&moved_exe, &["accounts", "list"], &[]);
    assert_success(&accounts, "moved portable accounts");
    assert!(String::from_utf8_lossy(&accounts.stdout).contains("PortableTester"));
    let instances = run_in(&moved_exe, &["instances"], &[]);
    assert_success(&instances, "moved portable instances");
    assert!(String::from_utf8_lossy(&instances.stdout).contains("pdemo"));
    assert_eq!(
        fs::read(moved_data.join("instances/pdemo/minecraft/saves/world1/level.dat")).unwrap(),
        b"world"
    );
    let moved_config = fs::read_to_string(moved_data.join("config.toml")).unwrap();
    assert!(
        toml_contains_value(&moved_config, &moved_java.to_string_lossy()),
        "portable config Java path was not rebased: {moved_config}"
    );
    let moved_metadata: Value = serde_json::from_str(
        &fs::read_to_string(moved_data.join("instances/pdemo/instance.json")).unwrap(),
    )
    .unwrap();
    assert_eq!(
        moved_metadata["java_path"],
        json!(moved_java.to_string_lossy())
    );
    assert_normal_data_absent();

    let explicit_dir = temp.path.join("explicit data");
    let explicit = run_in(
        &moved_exe,
        &[
            "--data-dir",
            explicit_dir.to_str().unwrap(),
            "config",
            "init",
        ],
        &[],
    );
    assert_success(&explicit, "explicit data dir in portable install");
    assert!(explicit_dir.join("config.toml").is_file());

    let env_dir = temp.path.join("env data");
    let env_override = run_in(
        &moved_exe,
        &["config", "init"],
        &[("SIGILNEST_DATA_DIR", env_dir.to_str().unwrap())],
    );
    assert_success(&env_override, "env override in portable install");
    assert!(env_dir.join("config.toml").is_file());

    let conflict = run_in(
        &moved_exe,
        &[
            "--portable",
            "--data-dir",
            explicit_dir.to_str().unwrap(),
            "version",
        ],
        &[],
    );
    assert_eq!(conflict.status.code(), Some(1));
    assert!(String::from_utf8_lossy(&conflict.stderr).contains("cannot be combined"));

    let markerless_root = make_portable_dir("markerless", None);
    let markerless_exe = markerless_root.join(binary_name);
    let markerless = run_in(&markerless_exe, &["--portable", "config", "init"], &[]);
    assert_success(&markerless, "explicit --portable without marker");
    assert!(markerless_root.join("data/config.toml").is_file());

    let invalid_root = make_portable_dir("invalid-marker", Some("wrong-marker\n"));
    let invalid_exe = invalid_root.join(binary_name);
    let invalid = run_in(&invalid_exe, &["version"], &[]);
    assert_eq!(invalid.status.code(), Some(1));
    assert!(String::from_utf8_lossy(&invalid.stderr).contains("portable marker"));
    assert_normal_data_absent();

    let not_dir_root = make_portable_dir("not-dir-marker", Some("sigilnest-portable-v1\n"));
    fs::write(not_dir_root.join("data"), b"blocking file").unwrap();
    let not_dir_exe = not_dir_root.join(binary_name);
    let not_dir = run_in(&not_dir_exe, &["version"], &[]);
    assert_eq!(not_dir.status.code(), Some(1));
    assert!(String::from_utf8_lossy(&not_dir.stderr).contains("portable data path"));
    assert_normal_data_absent();
}

#[test]
fn fresh_default_install_uses_sigilnest_directory() {
    let temp = TempDir::new("fresh-default");
    let jdk = fake_jdk(&temp.path);
    let home = temp.path.join("home");
    let xdg = temp.path.join("xdg-data");
    let base = default_data_base(&home, &xdg);
    let (new_name, legacy_name) = default_app_names();
    fs::create_dir_all(&home).unwrap();

    let help = run_sigilnest_default(&home, &base, &jdk, &["--help"], &[]);
    assert_success(&help, "fresh default help");
    let expected = base.join(new_name);
    let help_text = String::from_utf8_lossy(&help.stdout);
    assert!(
        !help_text.contains("Data directory:"),
        "help must not expose user data directory: {help_text}"
    );
    let config = run_sigilnest_default(&home, &base, &jdk, &["config"], &[]);
    assert_success(&config, "fresh default config");
    assert!(String::from_utf8_lossy(&config.stdout)
        .contains(&format!("data_dir={}", expected.display())));
    assert!(!base.join(legacy_name).exists());

    let init = run_sigilnest_default(&home, &base, &jdk, &["config", "init"], &[]);
    assert_success(&init, "fresh default config init");
    assert!(expected.join("config.toml").is_file());
    assert!(!base.join(legacy_name).exists());
}

#[test]
fn legacy_default_install_migrates_preserving_data_and_permissions() {
    let temp = TempDir::new("legacy-migrate");
    let jdk = fake_jdk(&temp.path);
    let home = temp.path.join("home");
    let xdg = temp.path.join("xdg-data");
    fs::create_dir_all(&home).unwrap();
    let base = default_data_base(&home, &xdg);
    let (new_name, legacy_name) = default_app_names();
    let legacy = base.join(legacy_name);
    let current = base.join(new_name);
    seed_legacy_data_dir(&legacy);
    let unrelated = base.join(format!("{legacy_name}-unrelated"));
    fs::create_dir_all(&unrelated).unwrap();
    fs::write(unrelated.join("keep.txt"), "unrelated").unwrap();

    let help = run_sigilnest_default(&home, &base, &jdk, &["--help"], &[]);
    assert_success(&help, "legacy migration help");
    assert!(!String::from_utf8_lossy(&help.stdout).contains("Data directory:"));
    let config = run_sigilnest_default(&home, &base, &jdk, &["config"], &[]);
    assert_success(&config, "legacy migration config");
    assert!(String::from_utf8_lossy(&config.stdout)
        .contains(&format!("data_dir={}", current.display())));
    assert!(!legacy.exists(), "legacy directory should be renamed");
    assert_eq!(
        fs::read_to_string(current.join("config.toml")).unwrap(),
        "ui_theme = \"dark\"\n"
    );
    assert_eq!(
        fs::read(current.join("instances/migrated/minecraft/saves/world/level.dat")).unwrap(),
        b"world-data"
    );
    assert_eq!(
        fs::read(current.join("instances/migrated/minecraft/mods/example.jar")).unwrap(),
        b"mod-data"
    );
    assert_eq!(
        fs::read(current.join("cache/avatars/avatar.png")).unwrap(),
        b"avatar"
    );
    assert_eq!(
        fs::read_to_string(current.join("logs/latest.log")).unwrap(),
        "old log\n"
    );
    assert!(
        current.join("java/21/.glyph-java.json").is_file(),
        "legacy managed Java marker must move with the data directory"
    );
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = fs::metadata(current.join("accounts.json"))
            .unwrap()
            .permissions()
            .mode()
            & 0o777;
        assert_eq!(mode, 0o600);
        assert_eq!(
            fs::read_link(current.join("java/21/legal/link")).unwrap(),
            PathBuf::from("../legal/LICENSE")
        );
    }
    assert_eq!(
        fs::read_to_string(unrelated.join("keep.txt")).unwrap(),
        "unrelated"
    );
    assert!(!current.join("unrelated").exists());

    // Repeated startup after migration is stable.
    let repeat = run_sigilnest_default(&home, &base, &jdk, &["--help"], &[]);
    assert_success(&repeat, "repeated startup after migration");
    assert_eq!(
        fs::read_to_string(current.join("config.toml")).unwrap(),
        "ui_theme = \"dark\"\n"
    );
    assert!(!legacy.exists());
}

#[test]
fn migration_rewrites_stored_java_paths_and_shortcuts() {
    let temp = TempDir::new("migrate-paths");
    let jdk = fake_jdk(&temp.path);
    let home = temp.path.join("home");
    let xdg = temp.path.join("xdg-data");
    fs::create_dir_all(&home).unwrap();
    let base = default_data_base(&home, &xdg);
    let (new_name, legacy_name) = default_app_names();
    let legacy = base.join(legacy_name);
    let current = base.join(new_name);
    seed_legacy_data_dir(&legacy);
    let old_java = legacy.join("java/21/bin/java");
    fs::create_dir_all(old_java.parent().unwrap()).unwrap();
    fs::write(&old_java, b"fake-java").unwrap();
    fs::write(
        legacy.join("config.toml"),
        format!(
            "ui_theme = \"dark\"\njava_path = \"{}\"\n",
            toml_escaped_path(&old_java)
        ),
    )
    .unwrap();
    fs::write(
        legacy.join("instances/migrated/instance.json"),
        serde_json::to_vec(&json!({
            "schema": 1,
            "name": "migrated",
            "version_id": "1.21.1",
            "java_path": old_java.to_string_lossy(),
            "java_major": 21
        }))
        .unwrap(),
    )
    .unwrap();
    fs::create_dir_all(legacy.join("shortcuts")).unwrap();
    let shortcut_path = legacy.join("shortcuts/migrated.desktop");
    fs::write(
        &shortcut_path,
        format!(
            "[Desktop Entry]\nType=Application\nVersion=1.0\nName=Glyph - migrated\nComment=Launch migrated with Glyph\nExec=\"/opt/sigilnest\" --data-dir \"{}\" launch \"migrated\"\nTerminal=false\nCategories=Game;\n",
            legacy.display()
        ),
    )
    .unwrap();
    let stale_java = legacy.join("java/99/bin/java");

    let help = run_sigilnest_default(&home, &base, &jdk, &["--help"], &[]);
    assert_success(&help, "migration path rewrite help");
    assert!(!legacy.exists());
    let new_java = current.join("java/21/bin/java");
    assert_eq!(fs::read(&new_java).unwrap(), b"fake-java");
    let config_text = fs::read_to_string(current.join("config.toml")).unwrap();
    assert!(
        toml_contains_value(&config_text, &new_java.to_string_lossy()),
        "config java_path should be rewritten: {config_text}"
    );
    assert!(!toml_contains_value(
        &config_text,
        &legacy.to_string_lossy()
    ));
    let instance: Value = serde_json::from_slice(
        &fs::read(current.join("instances/migrated/instance.json")).unwrap(),
    )
    .unwrap();
    assert_eq!(instance["java_path"], new_java.to_string_lossy().as_ref());
    assert_eq!(instance["version_id"], "1.21.1");
    let shortcut = fs::read_to_string(current.join("shortcuts/migrated.desktop")).unwrap();
    assert!(shortcut.contains("Name=SigilNest - migrated"), "{shortcut}");
    assert!(
        shortcut.contains("Comment=Launch migrated with SigilNest"),
        "{shortcut}"
    );
    assert!(
        shortcut.contains(&current.display().to_string()),
        "shortcut data dir should be rewritten: {shortcut}"
    );
    assert!(!shortcut.contains(&legacy.display().to_string()));
    assert!(
        !current.join(".sigilnest-migration.json").exists(),
        "migration marker must be removed after path rewrite"
    );
    assert!(!stale_java.exists());
}

#[test]
fn both_default_directories_present_are_not_overwritten() {
    let temp = TempDir::new("both-defaults");
    let jdk = fake_jdk(&temp.path);
    let home = temp.path.join("home");
    let xdg = temp.path.join("xdg-data");
    fs::create_dir_all(&home).unwrap();
    let base = default_data_base(&home, &xdg);
    let (new_name, legacy_name) = default_app_names();
    let legacy = base.join(legacy_name);
    let current = base.join(new_name);
    seed_legacy_data_dir(&legacy);
    fs::create_dir_all(&current).unwrap();
    fs::write(current.join("current-marker.txt"), "new-install").unwrap();

    let help = run_sigilnest_default(&home, &base, &jdk, &["--help"], &[]);
    assert_success(&help, "both present help");
    assert!(!String::from_utf8_lossy(&help.stdout).contains("Data directory:"));
    let config = run_sigilnest_default(&home, &base, &jdk, &["config"], &[]);
    assert_success(&config, "both present config");
    assert!(String::from_utf8_lossy(&config.stdout)
        .contains(&format!("data_dir={}", current.display())));
    assert_eq!(
        fs::read_to_string(current.join("current-marker.txt")).unwrap(),
        "new-install"
    );
    assert!(legacy.join("config.toml").is_file());
    assert!(!current.join("config.toml").exists());
}

#[test]
fn interrupted_migration_is_recovered_and_idempotent() {
    let temp = TempDir::new("interrupted-migration");
    let jdk = fake_jdk(&temp.path);
    let home = temp.path.join("home");
    let xdg = temp.path.join("xdg-data");
    fs::create_dir_all(&home).unwrap();
    let base = default_data_base(&home, &xdg);
    let (new_name, legacy_name) = default_app_names();
    let legacy = base.join(legacy_name);
    let current = base.join(new_name);
    seed_legacy_data_dir(&legacy);
    let stale_staging = base.join(".sigilnest-migrating-interrupted");
    fs::create_dir_all(stale_staging.join("partial")).unwrap();
    fs::write(stale_staging.join("partial/file"), "partial").unwrap();
    fs::write(base.join(".sigilnest-migration.lock"), "pid=999999\n").unwrap();

    let help = run_sigilnest_default(&home, &base, &jdk, &["--help"], &[]);
    assert_success(&help, "recover interrupted migration");
    assert!(!stale_staging.exists(), "stale staging must be cleaned");
    assert!(!legacy.exists());
    assert_eq!(
        fs::read_to_string(current.join("config.toml")).unwrap(),
        "ui_theme = \"dark\"\n"
    );
    assert!(
        fs::metadata(base.join(".sigilnest-migration.lock")).is_ok(),
        "lock file is left in place after crash-safe locking"
    );

    let repeat = run_sigilnest_default(&home, &base, &jdk, &["--help"], &[]);
    assert_success(&repeat, "idempotent repeated startup");
    assert!(!legacy.exists());
    assert!(current.join("config.toml").is_file());
}

#[cfg(unix)]
#[test]
fn failed_migration_preserves_legacy_data_and_can_retry() {
    let temp = TempDir::new("failed-migration");
    let jdk = fake_jdk(&temp.path);
    let home = temp.path.join("home");
    let xdg = temp.path.join("xdg-data");
    fs::create_dir_all(&home).unwrap();
    let base = default_data_base(&home, &xdg);
    let (new_name, legacy_name) = default_app_names();
    let legacy = base.join(legacy_name);
    let current = base.join(new_name);
    seed_legacy_data_dir(&legacy);
    std::os::unix::fs::symlink("/etc/passwd", legacy.join("escape")).unwrap();

    let failed = run_sigilnest_default(&home, &base, &jdk, &["--help"], &[]);
    assert_eq!(failed.status.code(), Some(1));
    let stderr = String::from_utf8_lossy(&failed.stderr);
    assert!(
        stderr.contains("symlink"),
        "expected unsafe symlink error, got: {stderr}"
    );
    assert!(legacy.join("config.toml").is_file());
    assert!(legacy.join("escape").symlink_metadata().is_ok());
    assert!(!current.exists());
    assert!(fs::read_dir(&base).unwrap().all(|entry| !entry
        .unwrap()
        .file_name()
        .to_string_lossy()
        .starts_with(".sigilnest-migrating-")));

    fs::remove_file(legacy.join("escape")).unwrap();
    let recovered = run_sigilnest_default(&home, &base, &jdk, &["--help"], &[]);
    assert_success(&recovered, "retry after failed migration");
    assert!(!legacy.exists());
    assert_eq!(
        fs::read_to_string(current.join("config.toml")).unwrap(),
        "ui_theme = \"dark\"\n"
    );
}

#[test]
fn explicit_data_dir_and_environment_overrides_skip_migration_and_new_wins() {
    let temp = TempDir::new("override-migration");
    let jdk = fake_jdk(&temp.path);
    let home = temp.path.join("home");
    let xdg = temp.path.join("xdg-data");
    fs::create_dir_all(&home).unwrap();
    let base = default_data_base(&home, &xdg);
    let (new_name, legacy_name) = default_app_names();
    let legacy = base.join(legacy_name);
    let current = base.join(new_name);
    seed_legacy_data_dir(&legacy);
    let custom = temp.path.join("custom-data");

    let explicit_help = run_sigilnest_default(
        &home,
        &base,
        &jdk,
        &["--data-dir", custom.to_str().unwrap(), "--help"],
        &[],
    );
    assert_success(&explicit_help, "explicit --data-dir help");
    let explicit_help_text = String::from_utf8_lossy(&explicit_help.stdout);
    assert!(!explicit_help_text.contains("Data directory:"));
    assert!(!explicit_help_text.contains(&custom.display().to_string()));
    let explicit = run_sigilnest_default(
        &home,
        &base,
        &jdk,
        &["--data-dir", custom.to_str().unwrap(), "config"],
        &[],
    );
    assert_success(&explicit, "explicit --data-dir config");
    assert!(String::from_utf8_lossy(&explicit.stdout)
        .contains(&format!("data_dir={}", custom.display())));
    assert!(legacy.join("config.toml").is_file());
    assert!(!current.exists());
    let init = run_sigilnest_default(
        &home,
        &base,
        &jdk,
        &["--data-dir", custom.to_str().unwrap(), "config", "init"],
        &[],
    );
    assert_success(&init, "explicit --data-dir config init");
    assert!(custom.join("config.toml").is_file());
    assert!(!current.exists());

    let new_override = temp.path.join("new-env-data");
    let legacy_override = temp.path.join("legacy-env-data");
    let precedence = run_sigilnest_default(
        &home,
        &base,
        &jdk,
        &["config"],
        &[
            ("SIGILNEST_DATA_DIR", new_override.to_str().unwrap()),
            ("GLYPH_DATA_DIR", legacy_override.to_str().unwrap()),
        ],
    );
    assert_success(&precedence, "new env precedence");
    assert!(String::from_utf8_lossy(&precedence.stdout)
        .contains(&format!("data_dir={}", new_override.display())));
    assert!(!legacy_override.exists());
    assert!(!current.exists());
    assert!(legacy.join("config.toml").is_file());

    let legacy_env = run_sigilnest_default(
        &home,
        &base,
        &jdk,
        &["config"],
        &[("GLYPH_DATA_DIR", legacy_override.to_str().unwrap())],
    );
    assert_success(&legacy_env, "legacy env fallback");
    assert!(String::from_utf8_lossy(&legacy_env.stdout)
        .contains(&format!("data_dir={}", legacy_override.display())));
    assert!(!current.exists());
    assert!(legacy.join("config.toml").is_file());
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

    let install = run_sigilnest(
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
    let osx_only_library = data_dir.join("libraries/o/s/x.jar");
    if cfg!(target_os = "macos") {
        assert!(
            osx_only_library.is_file(),
            "osx-only library must download on macOS"
        );
    } else {
        assert!(
            !osx_only_library.exists(),
            "osx-only library must not download"
        );
    }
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

    let verify = run_sigilnest(&data_dir, &jdk, &["verify", "fixture"], &[]);
    assert_success(&verify, "verify");
    let managed_count = if cfg!(target_os = "macos") { 8 } else { 7 };
    assert!(String::from_utf8_lossy(&verify.stdout).contains(&format!(
        "Verified {managed_count} / {managed_count} managed file(s)."
    )));

    let session_env = [
        (
            "SIGILNEST_MINECRAFT_ACCESS_TOKEN",
            "super-secret-token-value",
        ),
        (
            "SIGILNEST_MINECRAFT_UUID",
            "0123456789abcdef0123456789abcdef",
        ),
        ("SIGILNEST_MINECRAFT_USERNAME", "FixturePlayer"),
    ];
    let plan = run_sigilnest(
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

    let launch_without_session = run_sigilnest(&data_dir, &jdk, &["launch", "fixture"], &[]);
    assert_eq!(launch_without_session.status.code(), Some(1));
    let launch_stderr = String::from_utf8_lossy(&launch_without_session.stderr);
    assert!(
        launch_stderr.contains("no Minecraft session available"),
        "stderr: {launch_stderr}"
    );

    // Tamper with an asset and confirm verify/plan catch it, then reinstall repairs it.
    fs::write(&object_one, b"corrupted").unwrap();
    let verify_bad = run_sigilnest(&data_dir, &jdk, &["verify", "fixture"], &[]);
    assert_eq!(verify_bad.status.code(), Some(1));
    let verify_bad_stdout = String::from_utf8_lossy(&verify_bad.stdout);
    assert!(
        verify_bad_stdout.contains("mismatched"),
        "stdout: {verify_bad_stdout}"
    );

    let plan_bad = run_sigilnest(&data_dir, &jdk, &["plan", "fixture"], &[]);
    assert_eq!(plan_bad.status.code(), Some(1));
    assert!(String::from_utf8_lossy(&plan_bad.stderr).contains("missing or mismatched files"));

    let reinstall = run_sigilnest(
        &data_dir,
        &jdk,
        &["install", "test-release", "--instance", "fixture"],
        &[],
    );
    assert_success(&reinstall, "reinstall");
    let verify_fixed = run_sigilnest(&data_dir, &jdk, &["verify", "fixture"], &[]);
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
        r#"use sigilnest::fs;

pub async fn main(args, data_dir, launcher_version, launcher_name, mc_os, mc_arch, os_version) {
    let _ = fs::write_string("HOSTILE_RUNE_MARKER", "executed");
    0
}
"#,
    )
    .unwrap();

    let data_dir = temp.path.join("data");
    let output = run_sigilnest_from_dir(&cwd, &data_dir, &jdk, &["version"]);
    assert_success(&output, "version from untrusted cwd");
    assert!(String::from_utf8_lossy(&output.stdout).contains("SigilNest 0.1.0"));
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

    let install = run_sigilnest(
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
    let repaired_plan = run_sigilnest(&data_dir, &jdk, &["plan", "fixture"], &[]);
    assert_success(&repaired_plan, "plan with tampered cache and live server");
    let repaired_stdout = String::from_utf8_lossy(&repaired_plan.stdout);
    assert!(repaired_stdout.contains("com.example.Main"));
    assert!(!repaired_stdout.contains("evil.Main"));
    assert!(fs::read_to_string(&cache)
        .unwrap()
        .contains("com.example.Main"));

    fs::write(&cache, &tampered_bytes).unwrap();
    server.stop();
    let offline_plan = run_sigilnest(&data_dir, &jdk, &["plan", "fixture"], &[]);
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

    let install = run_sigilnest(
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
    let recovered = run_sigilnest(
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

    let reinstall = run_sigilnest(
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
    let install = run_sigilnest(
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

    let broken = run_sigilnest(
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

#[test]
fn java_probe_rejects_failing_candidate() {
    let temp = TempDir::new("java-probe");
    let jdk = temp.path.join("broken-jdk");
    fs::create_dir_all(jdk.join("bin")).unwrap();
    let java = jdk_java(&jdk);
    fs::copy(env!("SIGILNEST_TEST_HELPER"), &java).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(&java, fs::Permissions::from_mode(0o755)).unwrap();
    }

    let output = run_sigilnest(
        &temp.path.join("data"),
        &jdk,
        &["java", "--java", java.to_str().unwrap()],
        &[
            ("SIGILNEST_TEST_STDERR", "openjdk version \"17.0.1\"\n"),
            ("SIGILNEST_TEST_EXIT", "1"),
        ],
    );
    assert_eq!(output.status.code(), Some(1));
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(stderr.contains("unsuccessful status"), "stderr: {stderr}");
}

#[test]
fn auth_login_accounts_selection_and_logout() {
    let temp = TempDir::new("auth-accounts");
    let data_dir = temp.path.join("data");
    let keyring_dir = temp.path.join("keyring");
    let keyring_str = keyring_dir.to_str().unwrap();
    let jdk = fake_jdk(&temp.path);
    let server = AuthMockServer::start();
    let auth_env = [
        ("SIGILNEST_AUTH_TEST_BASE_URL", server.base_url.as_str()),
        ("SIGILNEST_KEYRING_TEST_DIR", keyring_str),
        ("SIGILNEST_MICROSOFT_CLIENT_ID", TEST_CLIENT_ID),
    ];

    server.set_decline_device(true);
    let declined = run_sigilnest(&data_dir, &jdk, &["login"], &auth_env);
    assert_eq!(declined.status.code(), Some(1));
    let declined_stderr = String::from_utf8_lossy(&declined.stderr);
    assert!(
        declined_stderr.contains("declined"),
        "stderr: {declined_stderr}"
    );
    assert!(!data_dir.join("accounts.json").exists());
    assert_eq!(count_files(&keyring_dir), 0);
    server.set_decline_device(false);

    // Zero-configuration login uses the bundled SigilNest public client ID.
    let zero_config = run_sigilnest(
        &data_dir,
        &jdk,
        &["login"],
        &[
            ("SIGILNEST_AUTH_TEST_BASE_URL", server.base_url.as_str()),
            ("SIGILNEST_KEYRING_TEST_DIR", keyring_str),
        ],
    );
    assert_success(&zero_config, "zero-config login");
    let zero_all = format!(
        "{}\n{}",
        String::from_utf8_lossy(&zero_config.stdout),
        String::from_utf8_lossy(&zero_config.stderr)
    );
    assert!(zero_all.contains("TEST-CODE"));
    assert!(zero_all.contains("Signed in as AuthPlayer"));
    assert!(zero_all.contains("Minecraft ownership: verified"));
    assert_no_secrets(&zero_all, "zero-config login output");
    let zero_store: Value =
        serde_json::from_str(&fs::read_to_string(data_dir.join("accounts.json")).unwrap()).unwrap();
    assert_eq!(
        zero_store["accounts"][0]["client_id"],
        "5754860b-7eec-470b-9c2f-87a49f5e1160"
    );
    assert_eq!(count_files(&keyring_dir), 1);

    let login = run_sigilnest(&data_dir, &jdk, &["login"], &auth_env);
    assert_success(&login, "first login");
    let login_all = format!(
        "{}\n{}",
        String::from_utf8_lossy(&login.stdout),
        String::from_utf8_lossy(&login.stderr)
    );
    assert!(login_all.contains("TEST-CODE"));
    assert!(login_all.contains("Signed in as AuthPlayer"));
    assert!(login_all.contains("Minecraft ownership: verified"));
    assert_no_secrets(&login_all, "login output");
    let custom_store: Value =
        serde_json::from_str(&fs::read_to_string(data_dir.join("accounts.json")).unwrap()).unwrap();
    assert_eq!(custom_store["accounts"][0]["client_id"], TEST_CLIENT_ID);

    let accounts_text = fs::read_to_string(data_dir.join("accounts.json")).unwrap();
    assert!(accounts_text.contains("AuthPlayer"));
    assert!(accounts_text.contains("0123456789abcdef0123456789abcdef"));
    assert!(accounts_text.contains("skin_url"));
    assert!(accounts_text.contains("skin.png"));
    assert_no_secrets(&accounts_text, "accounts.json");
    let cached_avatar = data_dir.join("cache/avatars/0123456789abcdef0123456789abcdef.png");
    assert!(
        cached_avatar.is_file(),
        "login should cache the profile skin"
    );
    assert_eq!(fs::read(&cached_avatar).unwrap(), test_skin_png());
    let state = run_sigilnest(
        &data_dir,
        &jdk,
        &["gui-dispatch", &json!({"action": "state"}).to_string()],
        &auth_env,
    );
    assert_success(&state, "auth account gui state");
    let state_text = String::from_utf8_lossy(&state.stdout);
    assert_no_secrets(&state_text, "auth account gui state");
    let state_json: Value = serde_json::from_slice(&state.stdout).unwrap();
    assert_eq!(
        state_json["state"]["account"]["accounts"][0]["has_skin"],
        true
    );
    assert!(state_json["state"]["account"]["accounts"][0]["avatar"]
        .as_str()
        .unwrap_or("")
        .ends_with("0123456789abcdef0123456789abcdef.png"));
    let avatar_request = json!({"action": "avatar_cache", "refresh": true}).to_string();
    let avatar_output = run_sigilnest(
        &data_dir,
        &jdk,
        &["gui-dispatch", &avatar_request],
        &auth_env,
    );
    assert_success(&avatar_output, "gui dispatch avatar cache");
    let avatar_json: Value = serde_json::from_slice(&avatar_output.stdout).unwrap();
    assert_eq!(avatar_json["ok"], true);
    assert_eq!(avatar_json["result"]["cached"], json!(1));
    assert_eq!(avatar_json["result"]["failed"], json!(0));
    assert!(avatar_json["state"]["account"]["avatar"]
        .as_str()
        .unwrap_or("")
        .ends_with("0123456789abcdef0123456789abcdef.png"));
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = fs::metadata(data_dir.join("accounts.json"))
            .unwrap()
            .permissions()
            .mode()
            & 0o777;
        assert_eq!(mode, 0o600);
    }
    assert_eq!(count_files(&keyring_dir), 1);
    let keyring_text: String = fs::read_dir(&keyring_dir)
        .unwrap()
        .map(|entry| fs::read_to_string(entry.unwrap().path()).unwrap())
        .collect();
    assert!(keyring_text.contains("ms-refresh-secret"));
    assert!(
        keyring_text.contains("mc-access-secret")
            || keyring_text.contains("mc-access-refreshed-token")
    );

    let list = run_sigilnest(&data_dir, &jdk, &["accounts"], &auth_env);
    assert_success(&list, "accounts list");
    let list_stdout = String::from_utf8_lossy(&list.stdout);
    assert!(list_stdout.contains("*"));
    assert!(list_stdout.contains("AuthPlayer"));
    assert!(list_stdout.contains("0123456789abcdef0123456789abcdef"));
    assert_no_secrets(&list_stdout, "accounts list");

    server.set_profile(
        "fedcba9876543210fedcba9876543210",
        "SecondPlayer",
        "9876543210",
    );
    server.set_disable_primary_login(true);
    let login_second = run_sigilnest(&data_dir, &jdk, &["login"], &auth_env);
    assert_success(&login_second, "second login");
    assert_eq!(count_files(&keyring_dir), 2);
    let store: Value =
        serde_json::from_str(&fs::read_to_string(data_dir.join("accounts.json")).unwrap()).unwrap();
    assert_eq!(store["accounts"].as_array().unwrap().len(), 2);
    assert_eq!(store["active"], "fedcba9876543210fedcba9876543210");

    let list_two = run_sigilnest(&data_dir, &jdk, &["account", "list"], &auth_env);
    assert_success(&list_two, "account alias list");
    let list_two_stdout = String::from_utf8_lossy(&list_two.stdout);
    assert!(list_two_stdout.contains("*"));
    assert!(list_two_stdout.contains("SecondPlayer"));
    assert!(list_two_stdout.contains("AuthPlayer"));

    let select = run_sigilnest(
        &data_dir,
        &jdk,
        &["accounts", "select", "AuthPlayer"],
        &auth_env,
    );
    assert_success(&select, "select first account");
    let store: Value =
        serde_json::from_str(&fs::read_to_string(data_dir.join("accounts.json")).unwrap()).unwrap();
    assert_eq!(store["active"], "0123456789abcdef0123456789abcdef");

    let logout = run_sigilnest(&data_dir, &jdk, &["logout"], &auth_env);
    assert_success(&logout, "logout active");
    let store: Value =
        serde_json::from_str(&fs::read_to_string(data_dir.join("accounts.json")).unwrap()).unwrap();
    assert_eq!(store["accounts"].as_array().unwrap().len(), 1);
    assert_eq!(store["active"], "fedcba9876543210fedcba9876543210");
    assert_eq!(count_files(&keyring_dir), 1);

    let logout_all = run_sigilnest(&data_dir, &jdk, &["logout", "--all"], &auth_env);
    assert_success(&logout_all, "logout all");
    let store: Value =
        serde_json::from_str(&fs::read_to_string(data_dir.join("accounts.json")).unwrap()).unwrap();
    assert_eq!(store["accounts"].as_array().unwrap().len(), 0);
    assert_eq!(store["active"], "");
    assert_eq!(count_files(&keyring_dir), 0);

    server.set_profile("", "", "");
    let no_profile = run_sigilnest(&data_dir, &jdk, &["login"], &auth_env);
    assert_eq!(no_profile.status.code(), Some(1));
    let no_profile_stderr = String::from_utf8_lossy(&no_profile.stderr);
    assert!(
        no_profile_stderr.contains("no Minecraft profile"),
        "stderr: {no_profile_stderr}"
    );
    assert_eq!(count_files(&keyring_dir), 0);
    let store: Value =
        serde_json::from_str(&fs::read_to_string(data_dir.join("accounts.json")).unwrap()).unwrap();
    assert_eq!(store["accounts"].as_array().unwrap().len(), 0);
}

#[test]
fn stored_account_plan_and_refresh_on_launch() {
    let temp = TempDir::new("auth-launch");
    let data_dir = temp.path.join("data");
    let keyring_dir = temp.path.join("keyring");
    let keyring_str = keyring_dir.to_str().unwrap();
    let jdk = fake_jdk_with_script(&temp.path);

    let native_jar = build_zip(&[("native/libtest.so", b"native-bytes")]);
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    let base_url = format!("http://{addr}");
    let (routes, _) = build_fixture(&base_url, native_jar);
    let asset_server = FixtureServer::start(listener, routes);
    write_fixture_config(&data_dir, &asset_server.base_url);

    let install = run_sigilnest(
        &data_dir,
        &jdk,
        &["install", "test-release", "--instance", "fixture"],
        &[],
    );
    assert_success(&install, "install fixture for account launch");

    let auth_server = AuthMockServer::start();
    let auth_env = [
        (
            "SIGILNEST_AUTH_TEST_BASE_URL",
            auth_server.base_url.as_str(),
        ),
        ("SIGILNEST_KEYRING_TEST_DIR", keyring_str),
        ("SIGILNEST_MICROSOFT_CLIENT_ID", TEST_CLIENT_ID),
    ];
    let login = run_sigilnest(&data_dir, &jdk, &["login"], &auth_env);
    assert_success(&login, "login for account launch");

    let plan = run_sigilnest(&data_dir, &jdk, &["plan", "fixture"], &auth_env);
    assert_success(&plan, "plan with stored account");
    let plan_stdout = String::from_utf8_lossy(&plan.stdout);
    assert!(plan_stdout.contains("AuthPlayer"));
    assert!(plan_stdout.contains("0123456789abcdef0123456789abcdef"));
    assert!(plan_stdout.contains("<redacted>"));
    assert!(plan_stdout.contains("1234567890123456"));
    assert!(plan_stdout.contains(TEST_CLIENT_ID));
    assert_no_secrets(&plan_stdout, "plan output");
    assert_eq!(auth_server.refresh_calls(), 0);

    let capture_fresh = temp.path.join("capture-fresh.txt");
    let mut fresh_env = auth_env.to_vec();
    fresh_env.push(("SIGILNEST_TEST_CAPTURE", capture_fresh.to_str().unwrap()));
    fresh_env.push(("SIGILNEST_TEST_EXIT", "0"));
    let launch_fresh = run_sigilnest(&data_dir, &jdk, &["launch", "fixture"], &fresh_env);
    assert_success(&launch_fresh, "launch with fresh stored token");
    let launch_fresh_all = format!(
        "{}\n{}",
        String::from_utf8_lossy(&launch_fresh.stdout),
        String::from_utf8_lossy(&launch_fresh.stderr)
    );
    assert_no_secrets(&launch_fresh_all, "fresh launch output");
    assert_eq!(auth_server.refresh_calls(), 0);
    let captured_fresh = fs::read_to_string(&capture_fresh).unwrap();
    assert!(captured_fresh
        .lines()
        .any(|line| line == "ARG=mc-access-secret"));
    assert!(captured_fresh.lines().any(|line| line == "ARG=AuthPlayer"));
    assert!(captured_fresh
        .lines()
        .any(|line| line == "ARG=1234567890123456"));
    assert!(captured_fresh
        .lines()
        .any(|line| line == format!("ARG={TEST_CLIENT_ID}").as_str()));

    let accounts_path = data_dir.join("accounts.json");
    let mut store: Value =
        serde_json::from_str(&fs::read_to_string(&accounts_path).unwrap()).unwrap();
    store["accounts"][0]["minecraft_expires_at"] = json!(0);
    fs::write(&accounts_path, serde_json::to_vec(&store).unwrap()).unwrap();

    let capture_refresh = temp.path.join("capture-refresh.txt");
    let mut refresh_env = auth_env.to_vec();
    refresh_env.push(("SIGILNEST_TEST_CAPTURE", capture_refresh.to_str().unwrap()));
    refresh_env.push(("SIGILNEST_TEST_EXIT", "0"));
    let launch_refresh = run_sigilnest(&data_dir, &jdk, &["launch", "fixture"], &refresh_env);
    assert_success(&launch_refresh, "launch with refreshed token");
    let launch_refresh_all = format!(
        "{}\n{}",
        String::from_utf8_lossy(&launch_refresh.stdout),
        String::from_utf8_lossy(&launch_refresh.stderr)
    );
    assert_no_secrets(&launch_refresh_all, "refresh launch output");
    assert_eq!(auth_server.refresh_calls(), 1);
    let captured_refresh = fs::read_to_string(&capture_refresh).unwrap();
    assert!(captured_refresh
        .lines()
        .any(|line| line == "ARG=mc-access-refreshed-token"));
    assert!(captured_refresh
        .lines()
        .any(|line| line == "ARG=AuthPlayer"));
    assert!(captured_refresh
        .lines()
        .any(|line| line == "ARG=1234567890123456"));
    assert!(captured_refresh
        .lines()
        .any(|line| line == format!("ARG={TEST_CLIENT_ID}").as_str()));
    let store: Value = serde_json::from_str(&fs::read_to_string(&accounts_path).unwrap()).unwrap();
    assert!(
        store["accounts"][0]["minecraft_expires_at"]
            .as_i64()
            .unwrap()
            > 0
    );
    assert_eq!(store["accounts"][0]["needs_reauth"], false);
    assert_eq!(count_files(&keyring_dir), 1);
    let keyring_text = fs::read_dir(&keyring_dir)
        .unwrap()
        .map(|entry| fs::read_to_string(entry.unwrap().path()).unwrap())
        .collect::<String>();
    assert!(keyring_text.contains("ms-refresh-rotated"));
    assert!(keyring_text.contains("mc-access-refreshed-token"));

    let mut store: Value =
        serde_json::from_str(&fs::read_to_string(&accounts_path).unwrap()).unwrap();
    store["accounts"][0]["minecraft_expires_at"] = json!(0);
    fs::write(&accounts_path, serde_json::to_vec(&store).unwrap()).unwrap();
    auth_server.set_reject_refresh(true);
    let capture_fail = temp.path.join("capture-fail.txt");
    let mut fail_env = auth_env.to_vec();
    fail_env.push(("SIGILNEST_TEST_CAPTURE", capture_fail.to_str().unwrap()));
    let launch_fail = run_sigilnest(&data_dir, &jdk, &["launch", "fixture"], &fail_env);
    assert_eq!(launch_fail.status.code(), Some(1));
    let launch_fail_stderr = String::from_utf8_lossy(&launch_fail.stderr);
    assert!(
        launch_fail_stderr.contains("expired or revoked"),
        "stderr: {launch_fail_stderr}"
    );
    assert_no_secrets(&launch_fail_stderr, "refresh failure output");
    assert!(!capture_fail.exists());
    let store: Value = serde_json::from_str(&fs::read_to_string(&accounts_path).unwrap()).unwrap();
    assert_eq!(store["accounts"][0]["needs_reauth"], true);
    assert_eq!(auth_server.refresh_calls(), 2);

    let launch_reauth = run_sigilnest(&data_dir, &jdk, &["launch", "fixture"], &auth_env);
    assert_eq!(launch_reauth.status.code(), Some(1));
    let reauth_stderr = String::from_utf8_lossy(&launch_reauth.stderr);
    assert!(reauth_stderr.contains("needs to sign in again"));
    assert_eq!(auth_server.refresh_calls(), 2);
}

#[cfg(target_os = "windows")]
#[test]
fn windows_long_jvm_args_use_argument_files_without_credentials_and_clean_up() {
    let temp = TempDir::new("win-argfile");
    let data_dir = temp.path.join("data");
    let jdk = fake_jdk_with_script(&temp.path);
    let native_jar = build_zip(&[("native/libtest.so", b"native-bytes")]);
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    let base_url = format!("http://{addr}");
    let (routes, _hashes) = build_fixture(&base_url, native_jar);
    let server = FixtureServer::start(listener, routes);
    write_fixture_config(&data_dir, &server.base_url);
    let install = run_sigilnest(
        &data_dir,
        &jdk,
        &["install", "test-release", "--instance", "fixture"],
        &[],
    );
    assert_success(&install, "install fixture for Windows argument-file launch");

    let metadata_path = data_dir.join("instances/fixture/instance.json");
    let mut metadata: Value =
        serde_json::from_str(&fs::read_to_string(&metadata_path).unwrap()).unwrap();
    let long_args: Vec<String> = (0..40)
        .map(|index| format!("-Dlong{index}={}", "x".repeat(800)))
        .collect();
    metadata["jvm_args"] = json!(long_args);
    fs::write(&metadata_path, metadata.to_string()).unwrap();

    let token = "windows-arg-file-secret-token";
    let base_env = [
        ("SIGILNEST_MINECRAFT_ACCESS_TOKEN", token),
        (
            "SIGILNEST_MINECRAFT_UUID",
            "0123456789abcdef0123456789abcdef",
        ),
        ("SIGILNEST_MINECRAFT_USERNAME", "ArgFilePlayer"),
    ];
    let capture = temp.path.join("capture.txt");
    let mut success_env = base_env.to_vec();
    success_env.push(("SIGILNEST_TEST_CAPTURE", capture.to_str().unwrap()));
    let launch = run_sigilnest(&data_dir, &jdk, &["launch", "fixture"], &success_env);
    assert_success(&launch, "launch with argument files");
    let stdout = String::from_utf8_lossy(&launch.stdout);
    let stderr = String::from_utf8_lossy(&launch.stderr);
    assert!(!stdout.contains(token));
    assert!(!stderr.contains(token));
    let captured = fs::read_to_string(&capture).unwrap();
    let lines: Vec<&str> = captured.lines().collect();
    assert!(
        lines.contains(&"ATFILE_PRESENT=1"),
        "argument file was not passed: {captured}"
    );
    let file_lines: Vec<&str> = lines
        .iter()
        .filter_map(|line| line.strip_prefix("ATFILE_LINE="))
        .collect();
    assert!(
        file_lines.iter().any(|line| line.contains("-Dlong0=")),
        "argument file did not contain long JVM args: {captured}"
    );
    assert!(
        file_lines.iter().all(|line| !line.contains(token)),
        "credentials must not be written to Java argument files"
    );
    assert!(lines.contains(&"ARG=--accessToken"));
    assert!(lines.contains(&format!("ARG={token}").as_str()));
    let tmp = data_dir.join("tmp");
    if tmp.is_dir() {
        let leftover = fs::read_dir(&tmp)
            .unwrap()
            .filter_map(Result::ok)
            .filter(|entry| {
                entry
                    .file_name()
                    .to_string_lossy()
                    .starts_with(".sigilnest-java-args-")
            })
            .count();
        assert_eq!(leftover, 0, "argument files must be cleaned after launch");
    }

    // A failed launch must also clean up its temporary argument files.
    let capture_fail = temp.path.join("capture-fail.txt");
    let mut fail_env = base_env.to_vec();
    fail_env.push(("SIGILNEST_TEST_CAPTURE", capture_fail.to_str().unwrap()));
    fail_env.push(("SIGILNEST_TEST_EXIT", "9"));
    let failed = run_sigilnest(&data_dir, &jdk, &["launch", "fixture"], &fail_env);
    assert_eq!(failed.status.code(), Some(9));
    if tmp.is_dir() {
        let leftover = fs::read_dir(&tmp)
            .unwrap()
            .filter_map(Result::ok)
            .filter(|entry| {
                entry
                    .file_name()
                    .to_string_lossy()
                    .starts_with(".sigilnest-java-args-")
            })
            .count();
        assert_eq!(
            leftover, 0,
            "argument files must be cleaned after failed launch"
        );
    }
}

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

    let install = run_sigilnest(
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
        ("SIGILNEST_MINECRAFT_ACCESS_TOKEN", token),
        (
            "SIGILNEST_MINECRAFT_UUID",
            "0123456789abcdef0123456789abcdef",
        ),
        ("SIGILNEST_MINECRAFT_USERNAME", "FixturePlayer"),
        ("GLYPH_MINECRAFT_ACCESS_TOKEN", "legacy-session-secret"),
        ("GLYPH_AUTH_TEST_BASE_URL", "http://legacy.invalid"),
        ("GLYPH_KEYRING_TEST_DIR", "/tmp/legacy-keyring"),
        ("SIGILNEST_TEST_CAPTURE", capture_str),
    ];

    let launch = run_sigilnest(&data_dir, &jdk, &["launch", "fixture"], &session_env);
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
    let captured_cwd = lines
        .iter()
        .find_map(|line| line.strip_prefix("CWD="))
        .expect("captured process cwd");
    assert_eq!(
        PathBuf::from(captured_cwd).canonicalize().unwrap(),
        game_dir
    );
    assert!(
        lines.contains(&"TOKEN_ENV="),
        "auth env must be stripped: {captured}"
    );
    assert!(
        lines.contains(&"LEGACY_TOKEN_ENV="),
        "legacy auth env must be stripped: {captured}"
    );
    assert!(
        lines.contains(&"AUTH_BASE_ENV=") && lines.contains(&"KEYRING_ENV="),
        "debug test hooks must be stripped: {captured}"
    );
    assert!(lines.contains(&"ARG=com.example.Main"));
    assert!(lines.contains(&"ARG=--accessToken"));
    assert!(lines.contains(&format!("ARG={token}").as_str()));
    assert!(lines.contains(&"ARG=FixturePlayer"));
    assert!(lines.contains(&format!("ARG={}", game_dir.display()).as_str()));

    let exit_env = [
        ("SIGILNEST_MINECRAFT_ACCESS_TOKEN", token),
        (
            "SIGILNEST_MINECRAFT_UUID",
            "0123456789abcdef0123456789abcdef",
        ),
        ("SIGILNEST_MINECRAFT_USERNAME", "FixturePlayer"),
        ("SIGILNEST_TEST_CAPTURE", capture_str),
        ("SIGILNEST_TEST_EXIT", "7"),
    ];
    let exited = run_sigilnest(&data_dir, &jdk, &["launch", "fixture"], &exit_env);
    assert_eq!(
        exited.status.code(),
        Some(7),
        "child exit code must propagate"
    );
}

#[test]
fn session_env_prefix_precedence_and_legacy_fallback() {
    let temp = TempDir::new("env-prefix");
    let data_dir = temp.path.join("data");
    let jdk = fake_jdk_with_script(&temp.path);
    let native_jar = build_zip(&[("native/libtest.so", b"native-bytes")]);
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    let base_url = format!("http://{addr}");
    let (routes, _) = build_fixture(&base_url, native_jar);
    let server = FixtureServer::start(listener, routes);
    write_fixture_config(&data_dir, &server.base_url);
    let install = run_sigilnest(
        &data_dir,
        &jdk,
        &["install", "test-release", "--instance", "fixture"],
        &[],
    );
    assert_success(&install, "install for env prefix test");

    let capture_legacy = temp.path.join("capture-legacy.txt");
    let legacy_env = [
        ("GLYPH_MINECRAFT_ACCESS_TOKEN", "legacy-token-value"),
        ("GLYPH_MINECRAFT_UUID", "11111111111111111111111111111111"),
        ("GLYPH_MINECRAFT_USERNAME", "LegacyPlayer"),
        ("SIGILNEST_TEST_CAPTURE", capture_legacy.to_str().unwrap()),
    ];
    let legacy_launch = run_sigilnest(&data_dir, &jdk, &["launch", "fixture"], &legacy_env);
    assert_success(&legacy_launch, "legacy env launch");
    let legacy_all = format!(
        "{}\n{}",
        String::from_utf8_lossy(&legacy_launch.stdout),
        String::from_utf8_lossy(&legacy_launch.stderr)
    );
    assert_no_secrets(&legacy_all, "legacy env launch output");
    let legacy_capture = fs::read_to_string(&capture_legacy).unwrap();
    assert!(legacy_capture
        .lines()
        .any(|line| line == "ARG=legacy-token-value"));
    assert!(legacy_capture
        .lines()
        .any(|line| line == "ARG=LegacyPlayer"));

    let capture_mixed = temp.path.join("capture-mixed.txt");
    let mixed_env = [
        ("SIGILNEST_MINECRAFT_ACCESS_TOKEN", "new-partial-token"),
        ("GLYPH_MINECRAFT_ACCESS_TOKEN", "legacy-token-value"),
        ("GLYPH_MINECRAFT_UUID", "11111111111111111111111111111111"),
        ("GLYPH_MINECRAFT_USERNAME", "LegacyPlayer"),
        ("SIGILNEST_TEST_CAPTURE", capture_mixed.to_str().unwrap()),
    ];
    let mixed_launch = run_sigilnest(&data_dir, &jdk, &["launch", "fixture"], &mixed_env);
    assert_eq!(mixed_launch.status.code(), Some(1));
    let mixed_stderr = String::from_utf8_lossy(&mixed_launch.stderr);
    assert!(
        mixed_stderr.contains("no Minecraft session available"),
        "partial new prefix must not combine with legacy: {mixed_stderr}"
    );
    assert!(!capture_mixed.exists());

    let capture_new = temp.path.join("capture-new.txt");
    let new_env = [
        ("SIGILNEST_MINECRAFT_ACCESS_TOKEN", "new-token-value"),
        (
            "SIGILNEST_MINECRAFT_UUID",
            "22222222222222222222222222222222",
        ),
        ("SIGILNEST_MINECRAFT_USERNAME", "NewPlayer"),
        ("GLYPH_MINECRAFT_ACCESS_TOKEN", "legacy-token-value"),
        ("GLYPH_MINECRAFT_UUID", "11111111111111111111111111111111"),
        ("GLYPH_MINECRAFT_USERNAME", "LegacyPlayer"),
        ("SIGILNEST_TEST_CAPTURE", capture_new.to_str().unwrap()),
    ];
    let new_launch = run_sigilnest(&data_dir, &jdk, &["launch", "fixture"], &new_env);
    assert_success(&new_launch, "new env launch");
    let new_all = format!(
        "{}\n{}",
        String::from_utf8_lossy(&new_launch.stdout),
        String::from_utf8_lossy(&new_launch.stderr)
    );
    assert_no_secrets(&new_all, "new env launch output");
    let new_capture = fs::read_to_string(&capture_new).unwrap();
    assert!(new_capture
        .lines()
        .any(|line| line == "ARG=new-token-value"));
    assert!(new_capture.lines().any(|line| line == "ARG=NewPlayer"));
    assert!(!new_capture.contains("legacy-token-value"));
}

#[test]
fn keyring_credentials_migrate_from_legacy_service_and_preserve_accounts() {
    let temp = TempDir::new("keyring-migration");
    let data_dir = temp.path.join("data");
    let keyring_dir = temp.path.join("keyring");
    let keyring_str = keyring_dir.to_str().unwrap();
    let jdk = fake_jdk_with_script(&temp.path);

    let native_jar = build_zip(&[("native/libtest.so", b"native-bytes")]);
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    let base_url = format!("http://{addr}");
    let (routes, _) = build_fixture(&base_url, native_jar);
    let asset_server = FixtureServer::start(listener, routes);
    write_fixture_config(&data_dir, &asset_server.base_url);
    let install = run_sigilnest(
        &data_dir,
        &jdk,
        &["install", "test-release", "--instance", "fixture"],
        &[],
    );
    assert_success(&install, "install fixture for keyring migration");

    let auth_server = AuthMockServer::start();
    let auth_env = [
        (
            "SIGILNEST_AUTH_TEST_BASE_URL",
            auth_server.base_url.as_str(),
        ),
        ("SIGILNEST_KEYRING_TEST_DIR", keyring_str),
        ("SIGILNEST_MICROSOFT_CLIENT_ID", TEST_CLIENT_ID),
    ];
    let login = run_sigilnest(&data_dir, &jdk, &["login"], &auth_env);
    assert_success(&login, "login for keyring migration");

    let account_uuid = "0123456789abcdef0123456789abcdef";
    let account_key = format!("account:{account_uuid}");
    let new_secret_path = test_keyring_secret_path(&keyring_dir, "sigilnest", &account_key);
    let legacy_secret_path = test_keyring_secret_path(&keyring_dir, "glyph-launcher", &account_key);
    assert!(new_secret_path.is_file());
    let secret = fs::read_to_string(&new_secret_path).unwrap();
    let accounts_before = fs::read_to_string(data_dir.join("accounts.json")).unwrap();
    let store_before: Value = serde_json::from_str(&accounts_before).unwrap();
    assert_eq!(store_before["active"], account_uuid);

    // Missing legacy credentials fail cleanly without inventing a secret.
    fs::remove_file(&new_secret_path).unwrap();
    let missing = run_sigilnest(&data_dir, &jdk, &["launch", "fixture"], &auth_env);
    assert_eq!(missing.status.code(), Some(1));
    let missing_stderr = String::from_utf8_lossy(&missing.stderr);
    assert!(
        missing_stderr.contains("stored credentials for 'AuthPlayer' are missing"),
        "stderr: {missing_stderr}"
    );
    assert_eq!(count_files(&keyring_dir), 0);

    // An unavailable test keyring reports a clean error and leaves legacy credentials intact.
    fs::write(&legacy_secret_path, &secret).unwrap();
    let bad_keyring = temp.path.join("bad-keyring-path");
    fs::write(&bad_keyring, b"not a directory").unwrap();
    let unavailable_env = [
        (
            "SIGILNEST_AUTH_TEST_BASE_URL",
            auth_server.base_url.as_str(),
        ),
        ("SIGILNEST_KEYRING_TEST_DIR", bad_keyring.to_str().unwrap()),
        ("SIGILNEST_MICROSOFT_CLIENT_ID", TEST_CLIENT_ID),
    ];
    let unavailable = run_sigilnest(&data_dir, &jdk, &["launch", "fixture"], &unavailable_env);
    assert_eq!(unavailable.status.code(), Some(1));
    let unavailable_stderr = String::from_utf8_lossy(&unavailable.stderr);
    assert!(
        unavailable_stderr.contains("keyring"),
        "stderr: {unavailable_stderr}"
    );
    assert_eq!(fs::read_to_string(&legacy_secret_path).unwrap(), secret);

    // Successful migration: new service first, legacy cleanup only after readback verification.
    let capture = temp.path.join("capture-migrated.txt");
    let mut migrate_env = auth_env.to_vec();
    migrate_env.push(("SIGILNEST_TEST_CAPTURE", capture.to_str().unwrap()));
    migrate_env.push(("SIGILNEST_TEST_EXIT", "0"));
    let migrated = run_sigilnest(&data_dir, &jdk, &["launch", "fixture"], &migrate_env);
    assert_success(&migrated, "launch migrates legacy credentials");
    let migrated_all = format!(
        "{}\n{}",
        String::from_utf8_lossy(&migrated.stdout),
        String::from_utf8_lossy(&migrated.stderr)
    );
    assert_no_secrets(&migrated_all, "credential migration output");
    assert!(!legacy_secret_path.exists());
    assert!(new_secret_path.is_file());
    assert_eq!(fs::read_to_string(&new_secret_path).unwrap(), secret);
    assert_eq!(
        fs::read_to_string(data_dir.join("accounts.json")).unwrap(),
        accounts_before
    );
    let captured = fs::read_to_string(&capture).unwrap();
    assert!(captured.lines().any(|line| line == "ARG=mc-access-secret"));

    // Repeated startup uses the new service without recreating the legacy entry.
    let repeated = run_sigilnest(&data_dir, &jdk, &["launch", "fixture"], &migrate_env);
    assert_success(&repeated, "repeated launch after credential migration");
    assert!(!legacy_secret_path.exists());
    assert_eq!(fs::read_to_string(&new_secret_path).unwrap(), secret);

    // Logout clears both current and legacy service entries.
    fs::write(&legacy_secret_path, &secret).unwrap();
    let logout = run_sigilnest(&data_dir, &jdk, &["logout"], &auth_env);
    assert_success(&logout, "logout after credential migration");
    assert_eq!(count_files(&keyring_dir), 0);
    assert!(!new_secret_path.exists());
    assert!(!legacy_secret_path.exists());
}

#[test]
fn gui_dispatch_plan_and_launch_redacts_logs() {
    let temp = TempDir::new("m3-gui-dispatch");
    let data_dir = temp.path.join("data");
    let jdk = fake_jdk(&temp.path);
    let native_jar = build_zip(&[("native/libtest.so", b"native-bytes")]);
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    let base = format!("http://{addr}");
    let (routes, _) = build_fixture(&base, native_jar);
    let server = FixtureServer::start(listener, routes);
    write_fixture_config(&data_dir, &server.base_url);

    let install = run_sigilnest(
        &data_dir,
        &jdk,
        &["install", "test-release", "--instance", "fixture"],
        &[],
    );
    assert_success(&install, "fixture install with echoing JDK");

    let state_request = json!({"action": "state"}).to_string();
    let state_output = run_sigilnest(&data_dir, &jdk, &["gui-dispatch", &state_request], &[]);
    assert_success(&state_output, "gui dispatch state");
    let state_json: Value = serde_json::from_slice(&state_output.stdout).unwrap();
    assert_eq!(state_json["ok"], true);
    assert_eq!(
        state_json["state"]["instances"].as_array().unwrap().len(),
        1
    );
    assert_eq!(state_json["state"]["instances"][0]["name"], "fixture");
    assert!(state_json["state"]["versions"]["versions"]
        .as_array()
        .unwrap()
        .iter()
        .any(|item| item["id"] == "test-release"));

    let refresh_request = json!({"action": "refresh_versions"}).to_string();
    let refresh_output = run_sigilnest(&data_dir, &jdk, &["gui-dispatch", &refresh_request], &[]);
    assert_success(&refresh_output, "gui dispatch refresh versions");
    let refresh_json: Value = serde_json::from_slice(&refresh_output.stdout).unwrap();
    assert_eq!(refresh_json["ok"], true);
    assert!(refresh_json["state"]["versions"]["versions"]
        .as_array()
        .unwrap()
        .iter()
        .any(|item| item["id"] == "test-release"));

    let create_request = json!({
        "action": "instance_create",
        "name": "gui-created",
        "version_id": "test-release"
    })
    .to_string();
    let create_output = run_sigilnest(&data_dir, &jdk, &["gui-dispatch", &create_request], &[]);
    assert_success(&create_output, "gui dispatch instance create");
    let create_json: Value = serde_json::from_slice(&create_output.stdout).unwrap();
    assert_eq!(create_json["ok"], true);
    assert!(data_dir
        .join("instances/gui-created/instance.json")
        .is_file());

    let config_request = json!({
        "action": "config_update",
        "config": {
            "verify_on_launch": false,
            "download_concurrency": 8,
            "ui_instance_view": "list",
            "ui_group_instances": false,
            "ui_theme": "light",
            "ui_accent": "#64b5ff",
            "ui_watermark": false,
            "ui_transparency": true
        }
    })
    .to_string();
    let config_output = run_sigilnest(&data_dir, &jdk, &["gui-dispatch", &config_request], &[]);
    assert_success(&config_output, "gui dispatch config update");
    let config_json: Value = serde_json::from_slice(&config_output.stdout).unwrap();
    assert_eq!(config_json["ok"], true);
    assert_eq!(config_json["state"]["config"]["ui_instance_view"], "list");
    assert_eq!(config_json["state"]["config"]["ui_group_instances"], false);
    assert_eq!(config_json["state"]["config"]["ui_theme"], "light");
    assert_eq!(config_json["state"]["config"]["ui_accent"], "#64b5ff");
    assert_eq!(config_json["state"]["config"]["ui_watermark"], false);
    assert_eq!(config_json["state"]["config"]["ui_transparency"], true);
    let config_text = fs::read_to_string(data_dir.join("config.toml")).unwrap();
    assert!(
        config_text.contains("verify_on_launch = false"),
        "config: {config_text}"
    );
    assert!(
        config_text.contains("download_concurrency = 8"),
        "config: {config_text}"
    );
    assert!(
        config_text.contains("ui_instance_view = \"list\""),
        "config: {config_text}"
    );
    assert!(
        config_text.contains("ui_group_instances = false"),
        "config: {config_text}"
    );
    assert!(
        config_text.contains("ui_theme = \"light\""),
        "config: {config_text}"
    );
    assert!(
        config_text.contains("ui_accent = \"#64b5ff\""),
        "config: {config_text}"
    );
    assert!(
        config_text.contains("ui_watermark = false"),
        "config: {config_text}"
    );
    assert!(
        config_text.contains("ui_transparency = true"),
        "config: {config_text}"
    );

    let icon_request = json!({
        "action": "instance_settings",
        "name": "fixture",
        "icon": "snapshot"
    })
    .to_string();
    let icon_output = run_sigilnest(&data_dir, &jdk, &["gui-dispatch", &icon_request], &[]);
    assert_success(&icon_output, "gui dispatch instance icon");
    let icon_json: Value = serde_json::from_slice(&icon_output.stdout).unwrap();
    assert_eq!(icon_json["ok"], true);
    assert_eq!(icon_json["state"]["instances"][0]["icon"], "snapshot");
    let bad_icon_request = json!({
        "action": "instance_settings",
        "name": "fixture",
        "icon": "neon"
    })
    .to_string();
    let bad_icon_output = run_sigilnest(&data_dir, &jdk, &["gui-dispatch", &bad_icon_request], &[]);
    let bad_icon_json: Value = serde_json::from_slice(&bad_icon_output.stdout).unwrap();
    assert_eq!(bad_icon_json["ok"], false);
    assert!(bad_icon_json["error"]
        .as_str()
        .unwrap_or("")
        .contains("instance icon"));

    let bad_url_request = json!({"action": "open_url", "url": "file:///etc/passwd"}).to_string();
    let bad_url_output = run_sigilnest(&data_dir, &jdk, &["gui-dispatch", &bad_url_request], &[]);
    assert_success(&bad_url_output, "gui dispatch invalid open url");
    let bad_url_json: Value = serde_json::from_slice(&bad_url_output.stdout).unwrap();
    assert_eq!(bad_url_json["ok"], false);
    assert!(bad_url_json["error"]
        .as_str()
        .unwrap_or("")
        .contains("HTTP(S)"));

    let java_probe_path = jdk_java(&jdk).to_string_lossy().into_owned();
    let probe_request = json!({
        "action": "java_probe",
        "path": java_probe_path
    })
    .to_string();
    let probe_output = run_sigilnest(&data_dir, &jdk, &["gui-dispatch", &probe_request], &[]);
    assert_success(&probe_output, "gui dispatch java probe");
    let probe_json: Value = serde_json::from_slice(&probe_output.stdout).unwrap();
    assert_eq!(probe_json["ok"], true);
    assert_eq!(probe_json["result"]["major"], json!(17));

    let token = "gui-secret-token-123";
    let session_env = [
        ("SIGILNEST_TEST_ECHO_ARGS", "1"),
        ("SIGILNEST_MINECRAFT_ACCESS_TOKEN", token),
        (
            "SIGILNEST_MINECRAFT_UUID",
            "0123456789abcdef0123456789abcdef",
        ),
        ("SIGILNEST_MINECRAFT_USERNAME", "GuiPlayer"),
        ("SIGILNEST_MINECRAFT_XUID", "1234567890123456"),
    ];
    let plan_request = json!({
        "action": "plan",
        "name": "fixture",
        "server": "mc.example.org:25565"
    })
    .to_string();
    let plan_output = run_sigilnest(
        &data_dir,
        &jdk,
        &["gui-dispatch", &plan_request],
        &session_env,
    );
    assert_success(&plan_output, "gui dispatch plan");
    assert_no_secrets(
        &format!(
            "{}{}",
            String::from_utf8_lossy(&plan_output.stdout),
            String::from_utf8_lossy(&plan_output.stderr)
        ),
        "gui plan output",
    );
    let plan_json: Value = serde_json::from_slice(&plan_output.stdout).unwrap();
    assert_eq!(plan_json["ok"], true);
    let args = plan_json["result"]["command_args"].as_array().unwrap();
    let rendered: Vec<String> = args
        .iter()
        .map(|value| value.as_str().unwrap_or("").to_string())
        .collect();
    assert!(rendered.contains(&"<redacted>".to_string()));
    assert!(!rendered.contains(&token.to_string()));
    assert!(rendered.contains(&"--quickPlayMultiplayer".to_string()));
    assert!(rendered.contains(&"mc.example.org:25565".to_string()));
    assert!(rendered.contains(&"--quickPlayPath".to_string()));
    assert!(rendered.contains(&"quickplay.log".to_string()));

    let launch_request = json!({
        "action": "launch",
        "name": "fixture",
        "server": "mc.example.org:25565"
    })
    .to_string();
    let launch_output = run_sigilnest(
        &data_dir,
        &jdk,
        &["gui-dispatch", &launch_request],
        &session_env,
    );
    assert_success(&launch_output, "gui dispatch launch");
    let combined = format!(
        "{}{}",
        String::from_utf8_lossy(&launch_output.stdout),
        String::from_utf8_lossy(&launch_output.stderr)
    );
    assert_no_secrets(&combined, "gui launch output");
    let launch_json: Value = serde_json::from_slice(&launch_output.stdout).unwrap();
    assert_eq!(launch_json["ok"], true);
    assert_eq!(launch_json["result"]["exit_code"], 0);
    let log_path = data_dir.join("instances/fixture/logs/latest.log");
    let log_text = fs::read_to_string(&log_path).unwrap();
    assert!(log_text.contains("java-stdout:"), "log: {log_text}");
    assert!(log_text.contains("<redacted>"), "log: {log_text}");
    assert!(!log_text.contains(token), "log leaked token: {log_text}");
    assert!(
        log_text.contains("--quickPlayMultiplayer"),
        "log: {log_text}"
    );
    assert!(log_text.contains("mc.example.org:25565"), "log: {log_text}");
    let played_metadata: Value = serde_json::from_str(
        &fs::read_to_string(data_dir.join("instances/fixture/instance.json")).unwrap(),
    )
    .unwrap();
    assert!(
        played_metadata["last_played_unix"].as_i64().unwrap_or(0) > 0,
        "launch should record last_played_unix: {played_metadata}"
    );
    assert!(
        played_metadata["playtime_secs"].as_i64().unwrap_or(-1) >= 0,
        "launch should record playtime_secs: {played_metadata}"
    );
    assert!(
        launch_json["state"]["instances"][0]["last_played_unix"]
            .as_i64()
            .unwrap_or(0)
            > 0,
        "GUI state should expose last_played_unix: {launch_json}"
    );

    let java_text = jdk_java(&jdk).to_string_lossy().into_owned();
    let java_request = json!({
        "action": "instance_java",
        "name": "fixture",
        "java_path": java_text
    })
    .to_string();
    let java_output = run_sigilnest(&data_dir, &jdk, &["gui-dispatch", &java_request], &[]);
    assert_success(&java_output, "gui dispatch instance java");
    let metadata: Value = serde_json::from_str(
        &fs::read_to_string(data_dir.join("instances/fixture/instance.json")).unwrap(),
    )
    .unwrap();
    assert_eq!(metadata["java_major"], json!(17));
}

#[test]
fn instance_management_settings_quick_play_and_java_manager() {
    let temp = TempDir::new("m3-instance");
    let data_dir = temp.path.join("data");
    let jdk = fake_jdk(&temp.path);
    let native_jar = build_zip(&[("native/libtest.so", b"native-bytes")]);
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    let base = format!("http://{addr}");
    let (routes, _) = build_fixture(&base, native_jar);
    let server = FixtureServer::start(listener, routes);
    write_fixture_config(&data_dir, &server.base_url);

    let install = run_sigilnest(
        &data_dir,
        &jdk,
        &["install", "test-release", "--instance", "fixture"],
        &[],
    );
    assert_success(&install, "fixture install");

    let java_bin = if cfg!(windows) {
        jdk.join("bin/java.exe")
    } else {
        jdk.join("bin/java")
    };
    assert!(java_bin.is_file());
    let java_text = java_bin.to_string_lossy().into_owned();
    let java_canonical = fs::canonicalize(&java_bin)
        .unwrap()
        .to_string_lossy()
        .into_owned();

    let settings = run_sigilnest(
        &data_dir,
        &jdk,
        &[
            "instance",
            "settings",
            "fixture",
            "--java",
            &java_text,
            "--jvm-arg",
            "-Xmx1G",
            "--jvm-arg",
            "-Dsigilnest.test=1",
            "--width",
            "1280",
            "--height",
            "720",
            "--icon",
            "modded",
        ],
        &[],
    );
    assert_success(&settings, "instance settings");
    let settings_out = String::from_utf8_lossy(&settings.stdout);
    assert!(
        settings_out.contains("-Xmx1G"),
        "settings output: {settings_out}"
    );
    assert!(
        settings_out.contains("1280x720"),
        "settings output: {settings_out}"
    );
    assert!(
        settings_out.contains("major 17"),
        "settings output: {settings_out}"
    );
    assert!(
        settings_out.contains("Icon: modded"),
        "settings output: {settings_out}"
    );

    let metadata_path = data_dir.join("instances/fixture/instance.json");
    let metadata: Value =
        serde_json::from_str(&fs::read_to_string(&metadata_path).unwrap()).unwrap();
    assert_eq!(
        metadata["jvm_args"],
        json!(["-Xmx1G", "-Dsigilnest.test=1"])
    );
    assert_eq!(metadata["java_path"], json!(java_canonical));
    assert_eq!(metadata["java_major"], json!(17));
    assert_eq!(metadata["window_width"], json!(1280));
    assert_eq!(metadata["window_height"], json!(720));
    assert_eq!(metadata["icon"], json!("modded"));
    let bad_icon = run_sigilnest(
        &data_dir,
        &jdk,
        &["instance", "settings", "fixture", "--icon", "neon"],
        &[],
    );
    assert_eq!(bad_icon.status.code(), Some(1));
    assert!(String::from_utf8_lossy(&bad_icon.stderr).contains("instance icon"));

    let plan = run_sigilnest(&data_dir, &jdk, &["plan", "fixture"], &[]);
    assert_success(&plan, "plan with instance settings");
    let plan_out = String::from_utf8_lossy(&plan.stdout);
    assert!(plan_out.contains("-Xmx1G"), "plan: {plan_out}");
    assert!(plan_out.contains("-Dsigilnest.test=1"), "plan: {plan_out}");
    assert!(plan_out.contains("1280"), "plan: {plan_out}");
    assert!(plan_out.contains("720"), "plan: {plan_out}");
    assert!(!plan_out.contains("-XX:DefaultFlag=1"), "plan: {plan_out}");

    let server_plan = run_sigilnest(
        &data_dir,
        &jdk,
        &["plan", "fixture", "--server", "mc.example.org:25565"],
        &[],
    );
    assert_success(&server_plan, "quick play server plan");
    let server_out = String::from_utf8_lossy(&server_plan.stdout);
    assert!(
        server_out.contains("--quickPlayMultiplayer"),
        "plan: {server_out}"
    );
    assert!(
        server_out.contains("mc.example.org:25565"),
        "plan: {server_out}"
    );
    assert!(server_out.contains("--quickPlayPath"), "plan: {server_out}");
    assert!(server_out.contains("quickplay.log"), "plan: {server_out}");

    let world_plan = run_sigilnest(
        &data_dir,
        &jdk,
        &["plan", "fixture", "--world", "World One"],
        &[],
    );
    assert_success(&world_plan, "quick play world plan");
    let world_out = String::from_utf8_lossy(&world_plan.stdout);
    assert!(
        world_out.contains("--quickPlaySingleplayer"),
        "plan: {world_out}"
    );
    assert!(world_out.contains("World One"), "plan: {world_out}");

    let both = run_sigilnest(
        &data_dir,
        &jdk,
        &[
            "plan",
            "fixture",
            "--server",
            "example.org",
            "--world",
            "World",
        ],
        &[],
    );
    assert_eq!(both.status.code(), Some(1));
    assert!(String::from_utf8_lossy(&both.stderr)
        .contains("--server and --world cannot be used together"));

    let bad_world = run_sigilnest(
        &data_dir,
        &jdk,
        &["plan", "fixture", "--world", "../escape"],
        &[],
    );
    assert_eq!(bad_world.status.code(), Some(1));

    let copy = run_sigilnest(
        &data_dir,
        &jdk,
        &["instance", "copy", "fixture", "copy1"],
        &[],
    );
    assert_success(&copy, "instance copy");
    let copied_meta: Value = serde_json::from_str(
        &fs::read_to_string(data_dir.join("instances/copy1/instance.json")).unwrap(),
    )
    .unwrap();
    assert_eq!(copied_meta["name"], "copy1");
    assert_eq!(
        copied_meta["jvm_args"],
        json!(["-Xmx1G", "-Dsigilnest.test=1"])
    );

    let export_path = temp.path.join("exported-copy");
    let export = run_sigilnest(
        &data_dir,
        &jdk,
        &["instance", "export", "copy1", export_path.to_str().unwrap()],
        &[],
    );
    assert_success(&export, "instance export");
    assert!(export_path.join("instance.json").is_file());
    assert!(export_path.join("minecraft").is_dir());
    let export_again = run_sigilnest(
        &data_dir,
        &jdk,
        &["instance", "export", "copy1", export_path.to_str().unwrap()],
        &[],
    );
    assert_eq!(export_again.status.code(), Some(1));

    let shortcut_path = if cfg!(windows) {
        temp.path.join("copy1-shortcut.lnk")
    } else {
        temp.path.join("copy1-shortcut")
    };
    let shortcut = run_sigilnest(
        &data_dir,
        &jdk,
        &[
            "instance",
            "shortcut",
            "copy1",
            shortcut_path.to_str().unwrap(),
        ],
        &[],
    );
    assert_success(&shortcut, "instance shortcut");
    if cfg!(windows) {
        let bytes = fs::read(&shortcut_path).unwrap();
        assert!(
            bytes.starts_with(&[0x4c, 0x00, 0x00, 0x00]),
            "expected a Windows Shell Link"
        );
    } else {
        let shortcut_text = fs::read_to_string(&shortcut_path).unwrap();
        if cfg!(target_os = "linux") {
            assert!(
                shortcut_text.contains("[Desktop Entry]"),
                "shortcut: {shortcut_text}"
            );
            assert!(
                shortcut_text.contains("launch \\\"copy1\\\"")
                    || shortcut_text.contains("launch \"copy1\""),
                "shortcut: {shortcut_text}"
            );
        } else {
            assert!(
                shortcut_text.starts_with("#!/bin/sh"),
                "shortcut: {shortcut_text}"
            );
        }
    }

    let source_dir = data_dir.join("instances/copy1");
    let import = run_sigilnest(
        &data_dir,
        &jdk,
        &[
            "instance",
            "import",
            "imported",
            "--from",
            source_dir.to_str().unwrap(),
        ],
        &[],
    );
    assert_success(&import, "instance import");
    let imported_meta: Value = serde_json::from_str(
        &fs::read_to_string(data_dir.join("instances/imported/instance.json")).unwrap(),
    )
    .unwrap();
    assert_eq!(imported_meta["name"], "imported");
    assert_eq!(
        imported_meta["jvm_args"],
        json!(["-Xmx1G", "-Dsigilnest.test=1"])
    );

    let delete_guard = run_sigilnest(&data_dir, &jdk, &["instance", "delete", "imported"], &[]);
    assert_eq!(delete_guard.status.code(), Some(1));
    assert!(data_dir.join("instances/imported").is_dir());

    for target in ["imported", "copy1"] {
        let deleted = run_sigilnest(
            &data_dir,
            &jdk,
            &["instance", "delete", target, "--yes"],
            &[],
        );
        assert_success(&deleted, "instance delete");
        assert!(!data_dir.join("instances").join(target).exists());
    }

    let created = run_sigilnest(
        &data_dir,
        &jdk,
        &["instance", "create", "created", "--version", "test-release"],
        &[],
    );
    assert_success(&created, "instance create");
    assert!(data_dir.join("instances/created/instance.json").is_file());
    let duplicate = run_sigilnest(
        &data_dir,
        &jdk,
        &["instance", "create", "created", "--version", "test-release"],
        &[],
    );
    assert_eq!(duplicate.status.code(), Some(1));
    assert!(String::from_utf8_lossy(&duplicate.stderr).contains("already exists"));

    let set_java = run_sigilnest(&data_dir, &jdk, &["java", "set", &java_text], &[]);
    assert_success(&set_java, "java set");
    let config_text = fs::read_to_string(data_dir.join("config.toml")).unwrap();
    assert!(
        toml_contains_value(&config_text, &java_canonical),
        "config: {config_text}"
    );
    let auto_java = run_sigilnest(&data_dir, &jdk, &["java", "auto"], &[]);
    assert_success(&auto_java, "java auto");
    let config_text = fs::read_to_string(data_dir.join("config.toml")).unwrap();
    assert!(
        config_text.contains("java_path = \"\""),
        "config: {config_text}"
    );
}

#[test]
fn managed_java_runtime_install_repair_remove_and_auto_selection() {
    let temp = TempDir::new("m4-java");
    let data_dir = temp.path.join("data");
    let jdk = fake_jdk(&temp.path);
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    let base = format!("http://{addr}");
    let (mut routes, _) = build_fixture_with_java(&base, None, 99);
    add_adoptium_fixture(&mut routes, &base, 99, false);
    add_adoptium_fixture(&mut routes, &base, 22, false);
    add_adoptium_fixture(&mut routes, &base, 23, true);
    add_adoptium_fixture(&mut routes, &base, 24, false);
    let server = FixtureServer::start(listener, routes);
    write_fixture_config(&data_dir, &server.base_url);
    enable_fixture_managed_java(&data_dir, &server.base_url);

    let java_exe = if cfg!(windows) {
        "bin/java.exe"
    } else {
        "bin/java"
    };

    // No local/system runtime satisfies Java 99, so instance creation auto-installs Temurin 99.
    let create = run_sigilnest(
        &data_dir,
        &jdk,
        &["instance", "create", "auto99", "--version", "test-release"],
        &[],
    );
    assert_success(&create, "instance create with auto Java install");
    let metadata_path = data_dir.join("instances/auto99/instance.json");
    let metadata: Value =
        serde_json::from_str(&fs::read_to_string(&metadata_path).unwrap()).unwrap();
    assert_eq!(metadata["java_major"], json!(99));
    let managed_99_exe = data_dir.join("java/99").join(java_exe);
    assert!(managed_99_exe.is_file());
    let managed_99_canonical = fs::canonicalize(&managed_99_exe)
        .unwrap()
        .to_string_lossy()
        .into_owned();
    assert_eq!(metadata["java_path"], json!(managed_99_canonical));
    assert!(data_dir.join("java/99/.sigilnest-java.json").is_file());
    assert!(data_dir.join("java/99/release").is_file());

    let list = run_sigilnest(&data_dir, &jdk, &["java"], &[]);
    assert_success(&list, "java list after auto install");
    let list_out = String::from_utf8_lossy(&list.stdout);
    assert!(list_out.contains("Java 99"), "list: {list_out}");
    assert!(list_out.contains("[managed]"), "list: {list_out}");
    fs::rename(
        data_dir.join("java/99/.sigilnest-java.json"),
        data_dir.join("java/99/.glyph-java.json"),
    )
    .unwrap();
    let legacy_list = run_sigilnest(&data_dir, &jdk, &["java"], &[]);
    assert_success(&legacy_list, "java list with legacy marker");
    let legacy_out = String::from_utf8_lossy(&legacy_list.stdout);
    assert!(
        legacy_out.contains("Java 99") && legacy_out.contains("[managed]"),
        "legacy marker should remain managed: {legacy_out}"
    );
    assert!(
        !legacy_out.contains("needs repair"),
        "legacy marker runtime should be healthy: {legacy_out}"
    );

    let install = run_sigilnest(&data_dir, &jdk, &["java", "install", "22"], &[]);
    assert_success(&install, "java install 22");
    let install_out = String::from_utf8_lossy(&install.stdout);
    assert!(
        install_out.contains("Java 22 runtime ready"),
        "install: {install_out}"
    );
    let repeated = run_sigilnest(&data_dir, &jdk, &["java", "install", "22"], &[]);
    assert_success(&repeated, "java install repeated");
    assert!(data_dir.join("java/22/.sigilnest-java.json").is_file());

    let healthy = run_sigilnest(&data_dir, &jdk, &["java", "repair", "22"], &[]);
    assert_success(&healthy, "java repair healthy");
    assert!(String::from_utf8_lossy(&healthy.stdout).contains("is healthy"));

    fs::write(data_dir.join("java/22/release"), b"corrupt-release").unwrap();
    let damaged_list = run_sigilnest(&data_dir, &jdk, &["java"], &[]);
    assert_success(&damaged_list, "java list with damaged runtime");
    let damaged_out = String::from_utf8_lossy(&damaged_list.stdout);
    assert!(
        damaged_out.contains("needs repair"),
        "damaged list: {damaged_out}"
    );

    let repair = run_sigilnest(&data_dir, &jdk, &["java", "repair", "22"], &[]);
    assert_success(&repair, "java repair damaged runtime");
    let repair_out = String::from_utf8_lossy(&repair.stdout);
    assert!(
        repair_out.contains("Repaired managed Java 22 runtime"),
        "repair: {repair_out}"
    );
    let release = fs::read_to_string(data_dir.join("java/22/release")).unwrap();
    assert!(release.contains("JAVA_VERSION=\"22.0.1\""));

    let java_22_exe = data_dir.join("java/22").join(java_exe);
    let java_22_text = fs::canonicalize(&java_22_exe)
        .unwrap()
        .to_string_lossy()
        .into_owned();
    let set = run_sigilnest(&data_dir, &jdk, &["java", "set", &java_22_text], &[]);
    assert_success(&set, "java set managed runtime");
    let remove = run_sigilnest(&data_dir, &jdk, &["java", "remove", "22"], &[]);
    assert_success(&remove, "java remove managed runtime");
    let remove_out = String::from_utf8_lossy(&remove.stdout);
    assert!(
        remove_out.contains("Removed managed Java 22 runtime"),
        "remove: {remove_out}"
    );
    assert!(
        remove_out.contains("Cleared global Java override"),
        "remove: {remove_out}"
    );
    assert!(!data_dir.join("java/22").exists());
    let config_text = fs::read_to_string(data_dir.join("config.toml")).unwrap();
    assert!(
        config_text.contains("java_path = \"\""),
        "config: {config_text}"
    );

    let remove_99 = run_sigilnest(&data_dir, &jdk, &["java", "remove", "99"], &[]);
    assert_success(&remove_99, "java remove auto-installed runtime");
    let remove_99_out = String::from_utf8_lossy(&remove_99.stdout);
    assert!(
        remove_99_out.contains("Cleared Java selection for 1 instance"),
        "remove 99: {remove_99_out}"
    );
    let metadata_after: Value =
        serde_json::from_str(&fs::read_to_string(&metadata_path).unwrap()).unwrap();
    assert_eq!(metadata_after["java_path"], json!(""));
    assert_eq!(metadata_after["java_major"], json!(0));

    let mismatch = run_sigilnest(&data_dir, &jdk, &["java", "install", "23"], &[]);
    assert_eq!(mismatch.status.code(), Some(1));
    let mismatch_err = String::from_utf8_lossy(&mismatch.stderr);
    assert!(
        mismatch_err.contains("SHA-256"),
        "checksum error: {mismatch_err}"
    );
    assert!(!data_dir.join("java/23").exists());
    let leftovers = fs::read_dir(data_dir.join("java"))
        .unwrap()
        .filter_map(Result::ok)
        .map(|entry| entry.file_name().to_string_lossy().into_owned())
        .filter(|name| name.starts_with(".work-") || name.starts_with(".backup-"))
        .collect::<Vec<_>>();
    assert!(leftovers.is_empty(), "leftover work dirs: {leftovers:?}");

    let missing = run_sigilnest(&data_dir, &jdk, &["java", "remove", "23"], &[]);
    assert_eq!(missing.status.code(), Some(1));
    assert!(String::from_utf8_lossy(&missing.stderr).contains("not installed"));

    let lock_path = data_dir.join("java/.lock");
    fs::create_dir_all(&lock_path).unwrap();
    let blocked = run_sigilnest(&data_dir, &jdk, &["java", "install", "24"], &[]);
    assert_eq!(blocked.status.code(), Some(1));
    assert!(String::from_utf8_lossy(&blocked.stderr).contains("in progress"));
    assert!(!data_dir.join("java/24").exists());
    fs::remove_dir_all(&lock_path).unwrap();

    let gui_install = run_sigilnest(
        &data_dir,
        &jdk,
        &[
            "gui-dispatch",
            &json!({"action": "java_install", "major": 24}).to_string(),
        ],
        &[],
    );
    assert_success(&gui_install, "gui dispatch java install");
    let gui_install_json: Value = serde_json::from_slice(&gui_install.stdout).unwrap();
    assert_eq!(gui_install_json["ok"], true);
    assert_eq!(gui_install_json["result"]["managed"], true);
    assert_eq!(gui_install_json["result"]["healthy"], true);
    assert_eq!(gui_install_json["result"]["major"], json!(24));
    let managed_24_exe = data_dir.join("java/24").join(java_exe);
    assert!(managed_24_exe.is_file());
    let managed_24_canonical = fs::canonicalize(&managed_24_exe)
        .unwrap()
        .to_string_lossy()
        .into_owned();
    let gui_remove = run_sigilnest(
        &data_dir,
        &jdk,
        &[
            "gui-dispatch",
            &json!({"action": "java_remove", "path": managed_24_canonical}).to_string(),
        ],
        &[],
    );
    assert_success(&gui_remove, "gui dispatch java remove");
    let gui_remove_json: Value = serde_json::from_slice(&gui_remove.stdout).unwrap();
    assert_eq!(gui_remove_json["ok"], true);
    assert_eq!(gui_remove_json["result"]["removed"], true);
    assert!(!data_dir.join("java/24").exists());

    let unmanaged_repair = run_sigilnest(
        &data_dir,
        &jdk,
        &[
            "gui-dispatch",
            &json!({"action": "java_repair", "path": "/usr/bin/java"}).to_string(),
        ],
        &[],
    );
    assert_success(&unmanaged_repair, "gui dispatch unmanaged repair");
    let unmanaged_json: Value = serde_json::from_slice(&unmanaged_repair.stdout).unwrap();
    assert_eq!(unmanaged_json["ok"], false);
    assert!(unmanaged_json["error"]
        .as_str()
        .unwrap_or("")
        .contains("not managed"));

    #[cfg(unix)]
    {
        let outside = temp.path.join("outside-java");
        fs::create_dir_all(&outside).unwrap();
        fs::write(outside.join("keep.txt"), b"keep").unwrap();
        std::os::unix::fs::symlink(&outside, data_dir.join("java/25")).unwrap();
        let symlink_remove = run_sigilnest(&data_dir, &jdk, &["java", "remove", "25"], &[]);
        assert_eq!(symlink_remove.status.code(), Some(1));
        assert!(String::from_utf8_lossy(&symlink_remove.stderr).contains("symlink"));
        assert!(outside.join("keep.txt").is_file());
        fs::remove_file(data_dir.join("java/25")).unwrap();
    }

    // M-5: with automatic management disabled, missing Java fails install nonzero without saving metadata.
    let no_auto_dir = temp.path.join("data-no-auto");
    write_fixture_config(&no_auto_dir, &server.base_url);
    let config_path = no_auto_dir.join("config.toml");
    let mut config_text = fs::read_to_string(&config_path).unwrap();
    config_text.push_str(&format!(
        "adoptium_api_url = \"{}/v3\"\njava_auto_install = false\n",
        server.base_url
    ));
    fs::write(&config_path, config_text).unwrap();
    let failed = run_sigilnest(
        &no_auto_dir,
        &jdk,
        &["instance", "create", "no-auto", "--version", "test-release"],
        &[],
    );
    assert_eq!(failed.status.code(), Some(1));
    let failed_err = String::from_utf8_lossy(&failed.stderr);
    assert!(
        failed_err.contains("Java runtime selection failed"),
        "error: {failed_err}"
    );
    assert!(!no_auto_dir.join("instances/no-auto/instance.json").exists());
    assert!(!no_auto_dir.join("java/99").exists());
}

#[test]
fn mod_loader_fixtures_install_update_repair_remove_and_legacy() {
    let temp = TempDir::new("m42-loader");
    let data_dir = temp.path.join("data");
    let jdk = fake_processor_jdk(&temp.path);
    let java_path = jdk_java(&jdk).to_string_lossy().into_owned();
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let base = format!("http://{}", listener.local_addr().unwrap());
    let (mut routes, _) = build_fixture_with_native(&base, None);
    add_meta_loader_fixture(
        &mut routes,
        &base,
        "Fabric",
        "test-release",
        &[("0.20.1", true), ("0.21.0-beta.1", false)],
        None,
    );
    add_meta_loader_fixture(
        &mut routes,
        &base,
        "Quilt",
        "test-release",
        &[("0.27.1", true), ("0.28.0-beta.1", false)],
        None,
    );
    add_processor_loader_fixture(
        &mut routes,
        &base,
        "Forge",
        "test-release",
        "test-release-47.4.32",
        "test-release-forge-47.4.32",
        false,
    );
    add_processor_loader_fixture(
        &mut routes,
        &base,
        "Forge",
        "test-release",
        "test-release-48.0.1",
        "test-release-forge-48.0.1",
        true,
    );
    add_forge_legacy_1_12_fixture(
        &mut routes,
        &base,
        "test-release",
        "test-release-14.23.5.2860",
        "test-release-forge-14.23.5.2860",
    );
    add_forge_legacy_1_7_fixture(
        &mut routes,
        &base,
        "test-release",
        "test-release-10.13.4.1614-test-release",
        "test-release-Forge10.13.4.1614-test-release",
    );
    add_processor_loader_fixture(
        &mut routes,
        &base,
        "NeoForge",
        "test-release",
        "test-release-47.1.106",
        "test-release-forge-47.1.106",
        false,
    );
    let server = FixtureServer::start(listener, routes);
    write_fixture_config(&data_dir, &server.base_url);
    enable_fixture_loaders(&data_dir, &server.base_url);

    let stable = run_sigilnest(
        &data_dir,
        &jdk,
        &["loader", "list", "fabric", "test-release", "--stable"],
        &[],
    );
    assert_success(&stable, "fabric stable list");
    let stable_out = String::from_utf8_lossy(&stable.stdout);
    assert!(stable_out.contains("0.20.1"), "output: {stable_out}");
    assert!(
        !stable_out.contains("0.21.0-beta.1"),
        "output: {stable_out}"
    );
    let all = run_sigilnest(
        &data_dir,
        &jdk,
        &["loader", "list", "fabric", "test-release"],
        &[],
    );
    assert_success(&all, "fabric all list");
    let all_out = String::from_utf8_lossy(&all.stdout);
    assert!(all_out.contains("0.20.1"));
    assert!(all_out.contains("0.21.0-beta.1"));

    let create = run_sigilnest(
        &data_dir,
        &jdk,
        &[
            "instance",
            "create",
            "fabric-inst",
            "--version",
            "test-release",
            "--loader",
            "Fabric",
            "--loader-version",
            "0.20.1",
            "--java",
            &java_path,
        ],
        &[],
    );
    assert_success(&create, "create fabric instance");
    let create_out = String::from_utf8_lossy(&create.stdout);
    assert!(create_out.contains("Fabric 0.20.1"), "output: {create_out}");
    let meta_path = data_dir.join("instances/fabric-inst/instance.json");
    let meta: Value = serde_json::from_slice(&fs::read(&meta_path).unwrap()).unwrap();
    assert_eq!(meta["loader"], json!("Fabric"));
    assert_eq!(meta["loader_version"], json!("0.20.1"));
    assert_eq!(
        meta["loader_id"],
        json!("fabric-loader-0.20.1-test-release")
    );
    assert_eq!(
        meta["main_class"],
        json!("net.fabricmc.loader.impl.launch.knot.KnotClient")
    );
    assert!(data_dir
        .join("meta/loaders/test-release/fabric-loader-0.20.1-test-release.json")
        .is_file());
    assert!(data_dir
        .join("libraries/example/fabric-a/1.0/fabric-a-1.0.jar")
        .is_file());
    assert!(data_dir
        .join("libraries/example/fabric-b/1.0/fabric-b-1.0.jar")
        .is_file());

    let fabric_verify = run_sigilnest(&data_dir, &jdk, &["verify", "fabric-inst"], &[]);
    assert_success(&fabric_verify, "verify fabric");
    assert!(String::from_utf8_lossy(&fabric_verify.stdout).contains("Verified"));
    let fabric_plan = run_sigilnest(&data_dir, &jdk, &["plan", "fabric-inst", "--dry-run"], &[]);
    assert_success(&fabric_plan, "plan fabric");
    let fabric_plan_out = String::from_utf8_lossy(&fabric_plan.stdout);
    assert!(fabric_plan_out.contains("net.fabricmc.loader.impl.launch.knot.KnotClient"));
    assert!(fabric_plan_out.contains("-DfabricLoaderFixture=true"));
    assert!(fabric_plan_out.contains("fabric-loader-0.20.1-test-release"));

    let mods = data_dir.join("instances/fabric-inst/minecraft/mods");
    fs::create_dir_all(&mods).unwrap();
    fs::write(mods.join("keep.jar"), b"keep-mod").unwrap();
    let saves = data_dir.join("instances/fabric-inst/minecraft/saves/world");
    fs::create_dir_all(&saves).unwrap();
    fs::write(saves.join("level.dat"), b"keep-world").unwrap();

    let quilt_install = run_sigilnest(
        &data_dir,
        &jdk,
        &[
            "loader",
            "install",
            "fabric-inst",
            "Quilt",
            "--version",
            "0.27.1",
            "--java",
            &java_path,
        ],
        &[],
    );
    assert_success(&quilt_install, "install quilt on fabric instance");
    let meta: Value = serde_json::from_slice(&fs::read(&meta_path).unwrap()).unwrap();
    assert_eq!(meta["loader"], json!("Quilt"));
    assert_eq!(meta["loader_version"], json!("0.27.1"));
    assert_eq!(
        meta["main_class"],
        json!("org.quiltmc.loader.impl.launch.knot.KnotClient")
    );
    assert_eq!(fs::read(mods.join("keep.jar")).unwrap(), b"keep-mod");
    assert_eq!(fs::read(saves.join("level.dat")).unwrap(), b"keep-world");
    let quilt_update = run_sigilnest(
        &data_dir,
        &jdk,
        &[
            "loader",
            "install",
            "fabric-inst",
            "Quilt",
            "--version",
            "0.28.0-beta.1",
            "--java",
            &java_path,
        ],
        &[],
    );
    assert_success(&quilt_update, "update quilt version");
    let meta: Value = serde_json::from_slice(&fs::read(&meta_path).unwrap()).unwrap();
    assert_eq!(meta["loader_version"], json!("0.28.0-beta.1"));
    assert_eq!(fs::read(mods.join("keep.jar")).unwrap(), b"keep-mod");

    let vanilla_install = |name: &str| {
        let output = run_sigilnest(
            &data_dir,
            &jdk,
            &[
                "install",
                "test-release",
                "--instance",
                name,
                "--java",
                &java_path,
            ],
            &[],
        );
        assert_success(&output, &format!("install vanilla {name}"));
    };

    vanilla_install("forge-inst");
    let forge_mods = data_dir.join("instances/forge-inst/minecraft/mods");
    fs::create_dir_all(&forge_mods).unwrap();
    fs::write(forge_mods.join("keep.jar"), b"forge-keep").unwrap();
    let forge_install = run_sigilnest(
        &data_dir,
        &jdk,
        &[
            "loader",
            "install",
            "forge-inst",
            "Forge",
            "--version",
            "test-release-47.4.32",
            "--java",
            &java_path,
        ],
        &[],
    );
    assert_success(&forge_install, "install forge fixture");
    let forge_meta_path = data_dir.join("instances/forge-inst/instance.json");
    let forge_meta: Value = serde_json::from_slice(&fs::read(&forge_meta_path).unwrap()).unwrap();
    assert_eq!(forge_meta["loader"], json!("Forge"));
    assert_eq!(forge_meta["loader_version"], json!("test-release-47.4.32"));
    assert_eq!(forge_meta["loader_id"], json!("test-release-forge-47.4.32"));
    assert_eq!(forge_meta["main_class"], json!("com.example.LoaderMain"));
    let generated = data_dir.join(
        "libraries/example/forge/test-release-forge-47.4.32/forge-test-release-forge-47.4.32-client.jar",
    );
    assert_eq!(fs::read(&generated).unwrap(), b"fixture-patched-client\n");
    let processor_log =
        fs::read_to_string(data_dir.join("instances/forge-inst/minecraft/processor-args.log"))
            .unwrap();
    assert!(processor_log.contains("client"), "log: {processor_log}");
    assert!(
        processor_log.contains("installer.jar"),
        "log: {processor_log}"
    );
    assert!(processor_log.contains("client.jar"), "log: {processor_log}");
    assert!(
        processor_log.contains("toolinput-1.0.zip"),
        "log: {processor_log}"
    );
    assert!(
        processor_log
            .replace('\\', "/")
            .contains("extracted/data/client.bin"),
        "log: {processor_log}"
    );
    assert!(
        !processor_log.contains("--server-only"),
        "log: {processor_log}"
    );
    assert!(!processor_log.contains("{SIDE}"), "log: {processor_log}");
    assert_eq!(
        fs::read(forge_mods.join("keep.jar")).unwrap(),
        b"forge-keep"
    );

    let forge_verify = run_sigilnest(&data_dir, &jdk, &["verify", "forge-inst"], &[]);
    assert_success(&forge_verify, "verify forge");
    let forge_plan = run_sigilnest(&data_dir, &jdk, &["plan", "forge-inst", "--dry-run"], &[]);
    assert_success(&forge_plan, "plan forge");
    let forge_plan_out = String::from_utf8_lossy(&forge_plan.stdout);
    assert!(forge_plan_out.contains("com.example.LoaderMain"));
    assert!(forge_plan_out.replace('\\', "/").contains(
        "example/forge/test-release-forge-47.4.32/forge-test-release-forge-47.4.32-client.jar"
    ));
    assert!(forge_plan_out.contains("--loader-marker"));
    assert!(forge_plan_out.contains("test-release-forge-47.4.32"));

    fs::write(&generated, b"corrupt").unwrap();
    let corrupt_verify = run_sigilnest(&data_dir, &jdk, &["verify", "forge-inst"], &[]);
    assert_eq!(corrupt_verify.status.code(), Some(1));
    let forge_repair = run_sigilnest(
        &data_dir,
        &jdk,
        &["loader", "repair", "forge-inst", "--java", &java_path],
        &[],
    );
    assert_success(&forge_repair, "repair forge");
    assert_eq!(fs::read(&generated).unwrap(), b"fixture-patched-client\n");
    let forge_verify = run_sigilnest(&data_dir, &jdk, &["verify", "forge-inst"], &[]);
    assert_success(&forge_verify, "verify repaired forge");

    let failed_update = run_sigilnest(
        &data_dir,
        &jdk,
        &[
            "loader",
            "install",
            "forge-inst",
            "Forge",
            "--version",
            "test-release-48.0.1",
            "--java",
            &java_path,
        ],
        &[],
    );
    assert_eq!(failed_update.status.code(), Some(1));
    let failed_err = String::from_utf8_lossy(&failed_update.stderr);
    assert!(
        failed_err.contains("fixture processor failure"),
        "error: {failed_err}"
    );
    let forge_meta_after: Value =
        serde_json::from_slice(&fs::read(&forge_meta_path).unwrap()).unwrap();
    assert_eq!(
        forge_meta_after["loader_version"],
        json!("test-release-47.4.32")
    );
    assert_eq!(
        forge_meta_after["loader_profile_sha256"],
        forge_meta["loader_profile_sha256"]
    );
    assert_eq!(fs::read(&generated).unwrap(), b"fixture-patched-client\n");
    assert!(!data_dir.join("instances/.locks/forge-inst.lock").exists());
    assert!(!data_dir
        .join("cache/loaders")
        .read_dir()
        .unwrap()
        .any(|entry| entry
            .unwrap()
            .file_name()
            .to_string_lossy()
            .starts_with(".work-")));

    let forged_remove = run_sigilnest(&data_dir, &jdk, &["loader", "remove", "forge-inst"], &[]);
    assert_success(&forged_remove, "remove forge");
    let removed_meta: Value = serde_json::from_slice(&fs::read(&forge_meta_path).unwrap()).unwrap();
    assert_eq!(removed_meta["loader"], json!("Vanilla"));
    assert_eq!(removed_meta["main_class"], json!("com.example.Main"));
    assert_eq!(
        fs::read(forge_mods.join("keep.jar")).unwrap(),
        b"forge-keep"
    );
    let vanilla_verify = run_sigilnest(&data_dir, &jdk, &["verify", "forge-inst"], &[]);
    assert_success(&vanilla_verify, "verify vanilla after loader removal");

    vanilla_install("legacy112");
    let legacy112 = run_sigilnest(
        &data_dir,
        &jdk,
        &[
            "loader",
            "install",
            "legacy112",
            "Forge",
            "--version",
            "test-release-14.23.5.2860",
            "--java",
            &java_path,
        ],
        &[],
    );
    assert_success(&legacy112, "install legacy forge 1.12 format");
    let legacy112_plan = run_sigilnest(&data_dir, &jdk, &["plan", "legacy112", "--dry-run"], &[]);
    assert_success(&legacy112_plan, "plan legacy 1.12");
    let legacy112_out = String::from_utf8_lossy(&legacy112_plan.stdout);
    assert!(legacy112_out.contains("net.minecraft.launchwrapper.Launch"));
    assert!(legacy112_out.contains("fixture.Tweaker"));
    assert!(data_dir
        .join("libraries/net/minecraftforge/forge/test-release-14.23.5.2860/forge-test-release-14.23.5.2860.jar")
        .is_file());
    assert!(data_dir
        .join("libraries/example/legacy-lib/1.0/legacy-lib-1.0.jar")
        .is_file());
    let legacy112_verify = run_sigilnest(&data_dir, &jdk, &["verify", "legacy112"], &[]);
    assert_success(&legacy112_verify, "verify legacy 1.12");

    vanilla_install("legacy17");
    let legacy17 = run_sigilnest(
        &data_dir,
        &jdk,
        &[
            "loader",
            "install",
            "legacy17",
            "Forge",
            "--version",
            "test-release-10.13.4.1614-test-release",
            "--java",
            &java_path,
        ],
        &[],
    );
    assert_success(&legacy17, "install legacy forge 1.7 format");
    let legacy17_plan = run_sigilnest(&data_dir, &jdk, &["plan", "legacy17", "--dry-run"], &[]);
    assert_success(&legacy17_plan, "plan legacy 1.7");
    let legacy17_out = String::from_utf8_lossy(&legacy17_plan.stdout);
    assert!(legacy17_out.contains("fixture.LegacyTweaker"));
    assert!(legacy17_out.contains("net.minecraft.launchwrapper.Launch"));
    assert!(data_dir
        .join("libraries/example/old-lib/1.0/old-lib-1.0.jar")
        .is_file());
    let legacy17_verify = run_sigilnest(&data_dir, &jdk, &["verify", "legacy17"], &[]);
    assert_success(&legacy17_verify, "verify legacy 1.7");

    vanilla_install("neo-inst");
    let neo = run_sigilnest(
        &data_dir,
        &jdk,
        &[
            "loader",
            "install",
            "neo-inst",
            "NeoForge",
            "--version",
            "test-release-47.1.106",
            "--java",
            &java_path,
        ],
        &[],
    );
    assert_success(&neo, "install neoforge fixture");
    let neo_meta: Value = serde_json::from_slice(
        &fs::read(data_dir.join("instances/neo-inst/instance.json")).unwrap(),
    )
    .unwrap();
    assert_eq!(neo_meta["loader"], json!("NeoForge"));
    assert_eq!(neo_meta["loader_version"], json!("test-release-47.1.106"));
    assert_eq!(neo_meta["main_class"], json!("com.example.LoaderMain"));
    let neo_log =
        fs::read_to_string(data_dir.join("instances/neo-inst/minecraft/processor-args.log"))
            .unwrap();
    assert!(!neo_log.contains("--server-only"), "log: {neo_log}");
    let neo_verify = run_sigilnest(&data_dir, &jdk, &["verify", "neo-inst"], &[]);
    assert_success(&neo_verify, "verify neoforge fixture");
    let neo_plan = run_sigilnest(&data_dir, &jdk, &["plan", "neo-inst", "--dry-run"], &[]);
    assert_success(&neo_plan, "plan neoforge fixture");
    assert!(String::from_utf8_lossy(&neo_plan.stdout).contains("--loader-marker"));

    let bad_create = run_sigilnest(
        &data_dir,
        &jdk,
        &[
            "instance",
            "create",
            "bad-forge",
            "--version",
            "test-release",
            "--loader",
            "Forge",
            "--loader-version",
            "test-release-48.0.1",
            "--java",
            &java_path,
        ],
        &[],
    );
    assert_eq!(bad_create.status.code(), Some(1));
    assert!(String::from_utf8_lossy(&bad_create.stderr).contains("loader installation failed"));
    assert!(!data_dir.join("instances/bad-forge").exists());
    let install_with_loader = run_sigilnest(
        &data_dir,
        &jdk,
        &[
            "install",
            "test-release",
            "--instance",
            "install-loader",
            "--loader",
            "Fabric",
            "--loader-version",
            "0.20.1",
            "--java",
            &java_path,
        ],
        &[],
    );
    assert_success(&install_with_loader, "install command with loader");
    let installed_meta: Value = serde_json::from_slice(
        &fs::read(data_dir.join("instances/install-loader/instance.json")).unwrap(),
    )
    .unwrap();
    assert_eq!(installed_meta["loader"], json!("Fabric"));
    assert_eq!(installed_meta["loader_version"], json!("0.20.1"));
    let lock = data_dir.join("instances/.locks/neo-inst.lock");
    fs::create_dir_all(&lock).unwrap();
    let locked = run_sigilnest(
        &data_dir,
        &jdk,
        &["loader", "repair", "neo-inst", "--java", &java_path],
        &[],
    );
    assert_eq!(locked.status.code(), Some(1));
    assert!(String::from_utf8_lossy(&locked.stderr).contains("locked"));
    fs::remove_dir_all(&lock).unwrap();
    let repaired = run_sigilnest(
        &data_dir,
        &jdk,
        &["loader", "repair", "neo-inst", "--java", &java_path],
        &[],
    );
    assert_success(&repaired, "repair after lock release");
}

#[test]
fn mod_loader_rejects_malicious_metadata_and_wires_gui_actions() {
    let temp = TempDir::new("m42-security");
    let data_dir = temp.path.join("data");
    let jdk = fake_processor_jdk(&temp.path);
    let java_path = jdk_java(&jdk).to_string_lossy().into_owned();
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let base = format!("http://{}", listener.local_addr().unwrap());
    let (mut routes, _) = build_fixture_with_native(&base, None);
    add_meta_loader_fixture(
        &mut routes,
        &base,
        "Fabric",
        "test-release",
        &[
            ("0.20.1", true),
            ("0.99.0-bad", false),
            ("0.98.0-evil", false),
        ],
        None,
    );
    let bad_profile_key = "/fabric/v2/versions/loader/test-release/0.99.0-bad/profile/json";
    let bad_profile = json!({
        "id": "fabric-loader-0.99.0-bad-test-release",
        "inheritsFrom": "wrong-base",
        "mainClass": "net.fabricmc.loader.impl.launch.knot.KnotClient",
        "libraries": []
    });
    routes.insert(
        bad_profile_key.to_string(),
        serde_json::to_vec(&bad_profile).unwrap(),
    );
    let evil_profile_key = "/fabric/v2/versions/loader/test-release/0.98.0-evil/profile/json";
    let evil_profile = json!({
        "id": "fabric-loader-0.98.0-evil-test-release",
        "inheritsFrom": "test-release",
        "mainClass": "net.fabricmc.loader.impl.launch.knot.KnotClient",
        "libraries": [{
            "name": "../escape:bad:1.0",
            "url": format!("{base}/fabric-libs/")
        }]
    });
    routes.insert(
        evil_profile_key.to_string(),
        serde_json::to_vec(&evil_profile).unwrap(),
    );
    add_processor_loader_fixture(
        &mut routes,
        &base,
        "Forge",
        "test-release",
        "test-release-49.0.0",
        "test-release-forge-49.0.0",
        false,
    );
    let installer_path = "/forge/net/minecraftforge/forge/test-release-49.0.0/forge-test-release-49.0.0-installer.jar";
    routes.insert(
        format!("{installer_path}.sha256"),
        "0".repeat(64).into_bytes(),
    );
    routes.insert(
        format!("{installer_path}.sha1"),
        "0".repeat(40).into_bytes(),
    );
    let server = FixtureServer::start(listener, routes);
    write_fixture_config(&data_dir, &server.base_url);
    enable_fixture_loaders(&data_dir, &server.base_url);

    let install_vanilla = run_sigilnest(
        &data_dir,
        &jdk,
        &[
            "install",
            "test-release",
            "--instance",
            "secure-inst",
            "--java",
            &java_path,
        ],
        &[],
    );
    assert_success(&install_vanilla, "install secure fixture base");
    let meta_path = data_dir.join("instances/secure-inst/instance.json");
    let keep = data_dir.join("instances/secure-inst/minecraft/keep.txt");
    fs::write(&keep, b"preserve").unwrap();

    for version in ["0.99.0-bad", "0.98.0-evil"] {
        let failed = run_sigilnest(
            &data_dir,
            &jdk,
            &[
                "loader",
                "install",
                "secure-inst",
                "Fabric",
                "--version",
                version,
                "--java",
                &java_path,
            ],
            &[],
        );
        assert_eq!(failed.status.code(), Some(1));
        let meta: Value = serde_json::from_slice(&fs::read(&meta_path).unwrap()).unwrap();
        assert_eq!(meta["loader"], json!("Vanilla"));
        assert!(!data_dir.join("instances/.locks/secure-inst.lock").exists());
    }

    let mismatch = run_sigilnest(
        &data_dir,
        &jdk,
        &[
            "loader",
            "install",
            "secure-inst",
            "Forge",
            "--version",
            "test-release-49.0.0",
            "--java",
            &java_path,
        ],
        &[],
    );
    assert_eq!(mismatch.status.code(), Some(1));
    let mismatch_err = String::from_utf8_lossy(&mismatch.stderr);
    assert!(
        mismatch_err.contains("SHA-256 mismatch"),
        "error: {mismatch_err}"
    );
    let meta: Value = serde_json::from_slice(&fs::read(&meta_path).unwrap()).unwrap();
    assert_eq!(meta["loader"], json!("Vanilla"));
    assert!(!data_dir.join("instances/.locks/secure-inst.lock").exists());
    assert!(!data_dir.join("instances/escape").exists());

    let lock = data_dir.join("instances/.locks/secure-inst.lock");
    fs::create_dir_all(&lock).unwrap();
    let locked = run_sigilnest(
        &data_dir,
        &jdk,
        &[
            "loader",
            "install",
            "secure-inst",
            "Fabric",
            "--version",
            "0.20.1",
            "--java",
            &java_path,
        ],
        &[],
    );
    assert_eq!(locked.status.code(), Some(1));
    assert!(String::from_utf8_lossy(&locked.stderr).contains("locked"));
    fs::remove_dir_all(&lock).unwrap();

    let versions_request = json!({
        "action": "loader_versions",
        "loader": "Fabric",
        "minecraft_version": "test-release",
        "stable": true
    })
    .to_string();
    let versions_output = run_sigilnest(&data_dir, &jdk, &["gui-dispatch", &versions_request], &[]);
    assert_success(&versions_output, "gui loader versions");
    let versions_json: Value = serde_json::from_slice(&versions_output.stdout).unwrap();
    assert_eq!(versions_json["ok"], json!(true));
    let listed = versions_json["result"]["versions"].as_array().unwrap();
    assert_eq!(listed.len(), 1);
    assert_eq!(listed[0]["version"], json!("0.20.1"));

    let gui_install = run_sigilnest(
        &data_dir,
        &jdk,
        &[
            "gui-dispatch",
            &json!({
                "action": "instance_loader_install",
                "name": "secure-inst",
                "loader": "Fabric",
                "version": "0.20.1",
                "java_path": java_path
            })
            .to_string(),
        ],
        &[],
    );
    assert_success(&gui_install, "gui loader install");
    let gui_install_json: Value = serde_json::from_slice(&gui_install.stdout).unwrap();
    assert_eq!(gui_install_json["ok"], json!(true));
    assert_eq!(
        gui_install_json["state"]["instances"][0]["loader"],
        json!("Fabric")
    );
    assert_eq!(
        gui_install_json["state"]["instances"][0]["loader_version"],
        json!("0.20.1")
    );
    assert_eq!(fs::read(&keep).unwrap(), b"preserve");

    let gui_repair = run_sigilnest(
        &data_dir,
        &jdk,
        &[
            "gui-dispatch",
            &json!({
                "action": "instance_loader_repair",
                "name": "secure-inst",
                "java_path": java_path,
                "refresh": true
            })
            .to_string(),
        ],
        &[],
    );
    assert_success(&gui_repair, "gui loader repair");
    let gui_repair_json: Value = serde_json::from_slice(&gui_repair.stdout).unwrap();
    assert_eq!(gui_repair_json["ok"], json!(true));

    let gui_remove = run_sigilnest(
        &data_dir,
        &jdk,
        &[
            "gui-dispatch",
            &json!({"action": "instance_loader_remove", "name": "secure-inst"}).to_string(),
        ],
        &[],
    );
    assert_success(&gui_remove, "gui loader remove");
    let gui_remove_json: Value = serde_json::from_slice(&gui_remove.stdout).unwrap();
    assert_eq!(gui_remove_json["ok"], json!(true));
    assert_eq!(
        gui_remove_json["state"]["instances"][0]["loader"],
        json!("Vanilla")
    );
    assert_eq!(fs::read(&keep).unwrap(), b"preserve");

    let gui_create = run_sigilnest(
        &data_dir,
        &jdk,
        &[
            "gui-dispatch",
            &json!({
                "action": "instance_create",
                "name": "gui-loader-create",
                "version_id": "test-release",
                "loader": "Fabric",
                "loader_version": "0.20.1",
                "java_path": java_path
            })
            .to_string(),
        ],
        &[],
    );
    assert_success(&gui_create, "gui create loader instance");
    let gui_create_json: Value = serde_json::from_slice(&gui_create.stdout).unwrap();
    assert_eq!(gui_create_json["ok"], json!(true));
    assert!(gui_create_json["state"]["instances"]
        .as_array()
        .unwrap()
        .iter()
        .any(|item| item["name"] == "gui-loader-create" && item["loader"] == "Fabric"));
    assert!(!data_dir
        .join("instances/.locks/gui-loader-create.lock")
        .exists());
}

#[test]
fn offline_local_accounts_launch_without_network_and_ignore_online_env_overrides() {
    let temp = TempDir::new("offline-local");
    let data_dir = temp.path.join("data");
    let keyring_dir = temp.path.join("keyring");
    let keyring_str = keyring_dir.to_str().unwrap();
    let jdk = fake_jdk_with_script(&temp.path);
    let native_jar = build_zip(&[("native/libtest.so", b"native-bytes")]);
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    let base_url = format!("http://{addr}");
    let (routes, _) = build_fixture(&base_url, native_jar);
    let server = FixtureServer::start(listener, routes);
    write_fixture_config(&data_dir, &server.base_url);
    let install = run_sigilnest(
        &data_dir,
        &jdk,
        &["install", "test-release", "--instance", "fixture"],
        &[],
    );
    assert_success(&install, "install fixture for offline local account");
    let keyring_env = [("SIGILNEST_KEYRING_TEST_DIR", keyring_str)];

    let add = run_sigilnest(
        &data_dir,
        &jdk,
        &["accounts", "add-offline", "Steve"],
        &keyring_env,
    );
    assert_success(&add, "add offline account");
    assert_eq!(count_files(&keyring_dir), 0);
    let store: Value =
        serde_json::from_str(&fs::read_to_string(data_dir.join("accounts.json")).unwrap()).unwrap();
    assert_eq!(store["schema"], json!(2));
    assert_eq!(store["accounts"][0]["account_type"], json!("offline"));
    assert_eq!(store["accounts"][0]["name"], json!("Steve"));
    assert_eq!(
        store["accounts"][0]["uuid"],
        json!("5627dd98e6be3c21b8a8e92344183641")
    );
    assert_eq!(
        store["accounts"][0]["account_id"], store["active"],
        "offline account selected by stable id"
    );
    assert_eq!(store["accounts"][0]["owned_minecraft"], json!(false));
    let stable_id = store["accounts"][0]["account_id"]
        .as_str()
        .unwrap()
        .to_string();

    let short = run_sigilnest(
        &data_dir,
        &jdk,
        &["accounts", "add-offline", "A"],
        &keyring_env,
    );
    assert_eq!(short.status.code(), Some(1));
    let duplicate = run_sigilnest(
        &data_dir,
        &jdk,
        &["accounts", "add-offline", "steve"],
        &keyring_env,
    );
    assert_eq!(duplicate.status.code(), Some(1));
    let info = run_sigilnest(
        &data_dir,
        &jdk,
        &["accounts", "info", "Steve"],
        &keyring_env,
    );
    assert_success(&info, "offline account info");
    let info_stdout = String::from_utf8_lossy(&info.stdout);
    assert!(info_stdout.contains("Type:               offline"));
    assert!(info_stdout.contains("Offline eligible:   true"));

    let world = data_dir.join("instances/fixture/minecraft/saves/world/level.dat");
    fs::create_dir_all(world.parent().unwrap()).unwrap();
    fs::write(&world, b"world-preserved").unwrap();
    let rename = run_sigilnest(
        &data_dir,
        &jdk,
        &["accounts", "rename", &stable_id, "Alex"],
        &keyring_env,
    );
    assert_success(&rename, "rename offline account");
    let store: Value =
        serde_json::from_str(&fs::read_to_string(data_dir.join("accounts.json")).unwrap()).unwrap();
    assert_eq!(store["accounts"][0]["name"], json!("Alex"));
    assert_eq!(store["accounts"][0]["account_id"], json!(stable_id));
    assert_eq!(
        store["accounts"][0]["uuid"],
        json!("36532b5ec4423dbba24cc7e55d0f979a")
    );
    assert_eq!(store["active"], json!(stable_id));
    assert_eq!(fs::read(&world).unwrap(), b"world-preserved");
    assert_eq!(count_files(&keyring_dir), 0);

    let remove = run_sigilnest(
        &data_dir,
        &jdk,
        &["accounts", "remove", "Alex"],
        &keyring_env,
    );
    assert_success(&remove, "remove offline account");
    let store: Value =
        serde_json::from_str(&fs::read_to_string(data_dir.join("accounts.json")).unwrap()).unwrap();
    assert_eq!(store["accounts"].as_array().unwrap().len(), 0);
    assert_eq!(store["active"], json!(""));
    assert_eq!(count_files(&keyring_dir), 0);
    assert_eq!(fs::read(&world).unwrap(), b"world-preserved");

    let add = run_sigilnest(
        &data_dir,
        &jdk,
        &["accounts", "add-offline", "Steve"],
        &keyring_env,
    );
    assert_success(&add, "re-add offline account");
    let online_plan = run_sigilnest(&data_dir, &jdk, &["plan", "fixture"], &keyring_env);
    assert_eq!(online_plan.status.code(), Some(1));
    let online_stderr = String::from_utf8_lossy(&online_plan.stderr);
    assert!(
        online_stderr.contains("cannot launch online") || online_stderr.contains("use --offline"),
        "stderr: {online_stderr}"
    );

    let override_env = [
        ("SIGILNEST_KEYRING_TEST_DIR", keyring_str),
        ("SIGILNEST_MINECRAFT_ACCESS_TOKEN", "override-secret-token"),
        (
            "SIGILNEST_MINECRAFT_UUID",
            "fedcba9876543210fedcba9876543210",
        ),
        ("SIGILNEST_MINECRAFT_USERNAME", "OverrideUser"),
    ];
    let requests_before = server.requests();
    let offline_plan = run_sigilnest(
        &data_dir,
        &jdk,
        &["plan", "fixture", "--offline"],
        &override_env,
    );
    assert_success(&offline_plan, "offline plan with env override present");
    let plan_stdout = String::from_utf8_lossy(&offline_plan.stdout);
    assert!(
        plan_stdout.contains("Mode:      offline"),
        "stdout: {plan_stdout}"
    );
    assert!(plan_stdout.contains("Steve"));
    assert!(plan_stdout.contains("5627dd98e6be3c21b8a8e92344183641"));
    assert!(plan_stdout.contains("<redacted>"));
    assert!(!plan_stdout.contains("OverrideUser"));
    assert!(!plan_stdout.contains("override-secret-token"));
    assert_eq!(
        server.requests(),
        requests_before,
        "offline plan made no network request"
    );

    let capture = temp.path.join("offline-local-capture.txt");
    let mut launch_env = override_env.to_vec();
    launch_env.push(("SIGILNEST_TEST_CAPTURE", capture.to_str().unwrap()));
    launch_env.push(("SIGILNEST_TEST_EXIT", "0"));
    let launch = run_sigilnest(
        &data_dir,
        &jdk,
        &["launch", "fixture", "--offline"],
        &launch_env,
    );
    assert_success(&launch, "offline local launch");
    assert_eq!(
        server.requests(),
        requests_before,
        "offline launch made no network request"
    );
    let captured = fs::read_to_string(&capture).unwrap();
    assert!(captured.lines().any(|line| line == "ARG=Steve"));
    assert!(captured
        .lines()
        .any(|line| line == "ARG=5627dd98e6be3c21b8a8e92344183641"));
    assert!(captured.lines().any(|line| line == "ARG=0"));
    assert!(!captured.contains("OverrideUser"));
    assert!(!captured.contains("override-secret-token"));
    assert!(captured.lines().any(|line| line == "TOKEN_ENV="));

    let config_on = run_sigilnest(
        &data_dir,
        &jdk,
        &["config", "set", "offline_mode", "true"],
        &override_env,
    );
    assert_success(&config_on, "enable offline mode");
    let config_text = fs::read_to_string(data_dir.join("config.toml")).unwrap();
    assert!(config_text.contains("offline_mode = true"));
    let requests_before = server.requests();
    let offline_plan = run_sigilnest(&data_dir, &jdk, &["plan", "fixture"], &override_env);
    assert_success(&offline_plan, "global offline_mode plan");
    let plan_stdout = String::from_utf8_lossy(&offline_plan.stdout);
    assert!(plan_stdout.contains("Mode:      offline"));
    assert!(plan_stdout.contains("Steve"));
    assert!(!plan_stdout.contains("OverrideUser"));

    for args in [
        vec!["manifest", "--refresh"],
        vec!["versions", "--refresh"],
        vec!["login"],
        vec!["java", "install", "21"],
        vec!["loader", "list", "Fabric", "test-release"],
        vec!["install", "test-release", "--instance", "blocked-offline"],
    ] {
        let output = run_sigilnest(&data_dir, &jdk, &args, &override_env);
        assert_eq!(output.status.code(), Some(1), "args: {args:?}");
        let stderr = String::from_utf8_lossy(&output.stderr);
        assert!(
            stderr.contains("offline mode is enabled"),
            "args {args:?} stderr: {stderr}"
        );
    }
    assert_eq!(
        server.requests(),
        requests_before,
        "offline mode blocked all fixture network requests"
    );

    let config_off = run_sigilnest(
        &data_dir,
        &jdk,
        &["config", "set", "offline_mode", "false"],
        &override_env,
    );
    assert_success(&config_off, "disable offline mode");
    let refresh = run_sigilnest(&data_dir, &jdk, &["manifest", "--refresh"], &[]);
    assert_success(&refresh, "manifest refresh after disabling offline mode");
    assert!(server.requests() > requests_before);
}

#[test]
fn offline_loader_readiness_and_prepare_offline_repair_cached_resources() {
    let temp = TempDir::new("offline-ready");
    let data_dir = temp.path.join("data");
    let keyring_dir = temp.path.join("keyring");
    let keyring_str = keyring_dir.to_str().unwrap();
    let jdk = fake_jdk(&temp.path);
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    let base_url = format!("http://{addr}");
    let (mut routes, _) = build_fixture_with_native(&base_url, None);
    add_meta_loader_fixture(
        &mut routes,
        &base_url,
        "Fabric",
        "test-release",
        &[("0.20.1", true)],
        None,
    );
    let server = FixtureServer::start(listener, routes);
    write_fixture_config(&data_dir, &server.base_url);
    enable_fixture_loaders(&data_dir, &server.base_url);
    let java_path = jdk_java(&jdk).to_string_lossy().into_owned();
    let install = run_sigilnest(
        &data_dir,
        &jdk,
        &[
            "install",
            "test-release",
            "--instance",
            "fixture",
            "--loader",
            "Fabric",
            "--loader-version",
            "0.20.1",
            "--java",
            &java_path,
        ],
        &[],
    );
    assert_success(&install, "install Fabric fixture for offline readiness");
    let keyring_env = [("SIGILNEST_KEYRING_TEST_DIR", keyring_str)];
    let add = run_sigilnest(
        &data_dir,
        &jdk,
        &["accounts", "add-offline", "ReadyPlayer"],
        &keyring_env,
    );
    assert_success(&add, "add offline account for readiness");

    let ready = run_sigilnest(
        &data_dir,
        &jdk,
        &["instance", "offline-ready", "fixture"],
        &keyring_env,
    );
    assert_success(&ready, "offline readiness with Fabric");
    let ready_stdout = String::from_utf8_lossy(&ready.stdout);
    assert!(ready_stdout.contains("[ok"), "stdout: {ready_stdout}");
    assert!(ready_stdout.contains("metadata"), "stdout: {ready_stdout}");
    assert!(ready_stdout.contains("loader"), "stdout: {ready_stdout}");
    assert!(
        ready_stdout.contains("ready for offline play"),
        "stdout: {ready_stdout}"
    );

    let world = data_dir.join("instances/fixture/minecraft/saves/world/level.dat");
    fs::create_dir_all(world.parent().unwrap()).unwrap();
    fs::write(&world, b"offline-world").unwrap();
    let profile = data_dir.join("meta/loaders/test-release/fabric-loader-0.20.1-test-release.json");
    let loader_library = data_dir.join("libraries/example/fabric-b/1.0/fabric-b-1.0.jar");
    assert!(profile.is_file());
    assert!(loader_library.is_file());
    fs::remove_file(&profile).unwrap();
    fs::remove_file(&loader_library).unwrap();

    let requests_before = server.requests();
    let not_ready = run_sigilnest(
        &data_dir,
        &jdk,
        &["instance", "offline-ready", "fixture"],
        &keyring_env,
    );
    assert_eq!(not_ready.status.code(), Some(1));
    let not_ready_stdout = String::from_utf8_lossy(&not_ready.stdout);
    assert!(
        not_ready_stdout.contains("missing"),
        "stdout: {not_ready_stdout}"
    );
    assert_eq!(
        server.requests(),
        requests_before,
        "readiness check made no network request"
    );

    let prepare = run_sigilnest(
        &data_dir,
        &jdk,
        &[
            "instance",
            "prepare-offline",
            "fixture",
            "--java",
            &java_path,
        ],
        &keyring_env,
    );
    assert_success(
        &prepare,
        "prepare offline repairs cached loader and library",
    );
    let prepare_stdout = String::from_utf8_lossy(&prepare.stdout);
    assert!(
        prepare_stdout.contains("Prepared 'fixture' for offline play"),
        "stdout: {prepare_stdout}"
    );
    assert!(profile.is_file());
    assert!(loader_library.is_file());
    assert_eq!(fs::read(&world).unwrap(), b"offline-world");
    assert!(server.requests() > requests_before);

    let ready_again = run_sigilnest(
        &data_dir,
        &jdk,
        &["instance", "offline-ready", "fixture"],
        &keyring_env,
    );
    assert_success(&ready_again, "readiness after prepare-offline");
    let config_on = run_sigilnest(
        &data_dir,
        &jdk,
        &["config", "set", "offline_mode", "true"],
        &keyring_env,
    );
    assert_success(&config_on, "enable offline mode for readiness");
    let blocked_prepare = run_sigilnest(
        &data_dir,
        &jdk,
        &["instance", "prepare-offline", "fixture"],
        &keyring_env,
    );
    assert_eq!(blocked_prepare.status.code(), Some(1));
    let stderr = String::from_utf8_lossy(&blocked_prepare.stderr);
    assert!(
        stderr.contains("offline mode is enabled"),
        "stderr: {stderr}"
    );
    let ready_offline = run_sigilnest(
        &data_dir,
        &jdk,
        &["instance", "offline-ready", "fixture"],
        &keyring_env,
    );
    assert_success(
        &ready_offline,
        "readiness works while offline_mode is enabled",
    );
}

#[test]
fn cached_microsoft_profile_offline_play_and_no_silent_downgrade() {
    let temp = TempDir::new("offline-msa");
    let data_dir = temp.path.join("data");
    let keyring_dir = temp.path.join("keyring");
    let keyring_str = keyring_dir.to_str().unwrap();
    let jdk = fake_jdk_with_script(&temp.path);
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    let base_url = format!("http://{addr}");
    let (routes, _) = build_fixture(
        &base_url,
        build_zip(&[("native/libtest.so", b"native-bytes")]),
    );
    let asset_server = FixtureServer::start(listener, routes);
    write_fixture_config(&data_dir, &asset_server.base_url);
    let install = run_sigilnest(
        &data_dir,
        &jdk,
        &["install", "test-release", "--instance", "fixture"],
        &[],
    );
    assert_success(&install, "install fixture for cached Microsoft account");

    let auth_server = AuthMockServer::start();
    let auth_env = [
        (
            "SIGILNEST_AUTH_TEST_BASE_URL",
            auth_server.base_url.as_str(),
        ),
        ("SIGILNEST_KEYRING_TEST_DIR", keyring_str),
        ("SIGILNEST_MICROSOFT_CLIENT_ID", TEST_CLIENT_ID),
    ];
    let login = run_sigilnest(&data_dir, &jdk, &["login"], &auth_env);
    assert_success(&login, "login for cached Microsoft offline test");
    let accounts_path = data_dir.join("accounts.json");
    let store: Value = serde_json::from_str(&fs::read_to_string(&accounts_path).unwrap()).unwrap();
    let account_uuid = store["accounts"][0]["uuid"].as_str().unwrap().to_string();
    assert_eq!(account_uuid, "0123456789abcdef0123456789abcdef");
    assert_eq!(store["accounts"][0]["account_type"], json!("microsoft"));
    let secret_path = test_keyring_secret_path(
        &keyring_dir,
        "sigilnest",
        &format!("account:{account_uuid}"),
    );
    let secret_bytes = fs::read(&secret_path).unwrap();
    fs::remove_file(&secret_path).unwrap();

    // Offline play from a cached verified profile must not need keyring credentials or network.
    let asset_requests = asset_server.requests();
    let refresh_before = auth_server.refresh_calls();
    let plan = run_sigilnest(
        &data_dir,
        &jdk,
        &["plan", "fixture", "--offline"],
        &auth_env,
    );
    assert_success(
        &plan,
        "offline plan for cached Microsoft profile without keyring secret",
    );
    let plan_stdout = String::from_utf8_lossy(&plan.stdout);
    assert!(
        plan_stdout.contains("Mode:      offline"),
        "stdout: {plan_stdout}"
    );
    assert!(plan_stdout.contains("AuthPlayer"));
    assert!(plan_stdout.contains(&account_uuid));
    assert!(plan_stdout.contains("<redacted>"));
    let capture = temp.path.join("msa-offline-capture.txt");
    let mut offline_env = auth_env.to_vec();
    offline_env.push(("SIGILNEST_TEST_CAPTURE", capture.to_str().unwrap()));
    offline_env.push(("SIGILNEST_TEST_EXIT", "0"));
    let launch = run_sigilnest(
        &data_dir,
        &jdk,
        &["launch", "fixture", "--offline"],
        &offline_env,
    );
    assert_success(
        &launch,
        "offline launch for cached Microsoft profile without keyring secret",
    );
    assert_eq!(asset_server.requests(), asset_requests);
    assert_eq!(auth_server.refresh_calls(), refresh_before);
    let captured = fs::read_to_string(&capture).unwrap();
    assert!(captured.lines().any(|line| line == "ARG=AuthPlayer"));
    assert!(captured
        .lines()
        .any(|line| line == format!("ARG={account_uuid}").as_str()));
    assert!(captured.lines().any(|line| line == "ARG=0"));
    fs::write(&secret_path, secret_bytes).unwrap();

    // Expired token plus unreachable auth service: online launch fails without an implicit fallback.
    let mut store: Value =
        serde_json::from_str(&fs::read_to_string(&accounts_path).unwrap()).unwrap();
    store["accounts"][0]["minecraft_expires_at"] = json!(0);
    fs::write(&accounts_path, serde_json::to_vec(&store).unwrap()).unwrap();
    let outage_env = [
        ("SIGILNEST_AUTH_TEST_BASE_URL", "http://127.0.0.1:1"),
        ("SIGILNEST_KEYRING_TEST_DIR", keyring_str),
        ("SIGILNEST_MICROSOFT_CLIENT_ID", TEST_CLIENT_ID),
    ];
    let failed_capture = temp.path.join("msa-outage-capture.txt");
    let mut online_env = outage_env.to_vec();
    online_env.push(("SIGILNEST_TEST_CAPTURE", failed_capture.to_str().unwrap()));
    online_env.push(("SIGILNEST_TEST_EXIT", "0"));
    let online = run_sigilnest(&data_dir, &jdk, &["launch", "fixture"], &online_env);
    assert_eq!(
        online.status.code(),
        Some(1),
        "online outage must not silently launch"
    );
    let online_stderr = String::from_utf8_lossy(&online.stderr);
    assert!(
        online_stderr.contains("online authentication failed")
            && online_stderr.contains("can launch offline"),
        "stderr: {online_stderr}"
    );
    assert!(
        !failed_capture.exists(),
        "no process launched without offline confirmation"
    );
    let gui_launch = run_sigilnest(
        &data_dir,
        &jdk,
        &[
            "gui-dispatch",
            &json!({"action": "launch", "name": "fixture"}).to_string(),
        ],
        &outage_env,
    );
    assert_success(&gui_launch, "gui launch reports offline fallback offer");
    let gui_launch_json: Value = serde_json::from_slice(&gui_launch.stdout).unwrap();
    assert_eq!(gui_launch_json["ok"], json!(true));
    assert_eq!(gui_launch_json["offline_fallback"], json!(true));
    assert!(gui_launch_json["message"]
        .as_str()
        .unwrap()
        .contains("can launch offline"));
    let explicit_capture = temp.path.join("msa-outage-offline-capture.txt");
    let mut explicit_env = outage_env.to_vec();
    explicit_env.push(("SIGILNEST_TEST_CAPTURE", explicit_capture.to_str().unwrap()));
    explicit_env.push(("SIGILNEST_TEST_EXIT", "0"));
    let explicit = run_sigilnest(
        &data_dir,
        &jdk,
        &["launch", "fixture", "--offline"],
        &explicit_env,
    );
    assert_success(
        &explicit,
        "explicit offline launch after temporary auth outage",
    );
    let explicit_captured = fs::read_to_string(&explicit_capture).unwrap();
    assert!(explicit_captured
        .lines()
        .any(|line| line == "ARG=AuthPlayer"));
    assert!(explicit_captured.lines().any(|line| line == "ARG=0"));

    // Failed ownership verification must also refuse offline play without fabricating authority.
    let mut store: Value =
        serde_json::from_str(&fs::read_to_string(&accounts_path).unwrap()).unwrap();
    store["accounts"][0]["owned_minecraft"] = json!(false);
    store["accounts"][0]["needs_reauth"] = json!(false);
    fs::write(&accounts_path, serde_json::to_vec(&store).unwrap()).unwrap();
    let no_entitlement_capture = temp.path.join("msa-no-entitlement-capture.txt");
    let mut no_entitlement_env = outage_env.to_vec();
    no_entitlement_env.push((
        "SIGILNEST_TEST_CAPTURE",
        no_entitlement_capture.to_str().unwrap(),
    ));
    no_entitlement_env.push(("SIGILNEST_TEST_EXIT", "0"));
    let no_entitlement = run_sigilnest(
        &data_dir,
        &jdk,
        &["launch", "fixture", "--offline"],
        &no_entitlement_env,
    );
    assert_eq!(no_entitlement.status.code(), Some(1));
    let no_entitlement_stderr = String::from_utf8_lossy(&no_entitlement.stderr);
    assert!(
        no_entitlement_stderr.contains("cannot launch offline"),
        "stderr: {no_entitlement_stderr}"
    );
    assert!(!no_entitlement_capture.exists());
    let mut store: Value =
        serde_json::from_str(&fs::read_to_string(&accounts_path).unwrap()).unwrap();
    store["accounts"][0]["owned_minecraft"] = json!(true);
    store["accounts"][0]["needs_reauth"] = json!(false);
    store["accounts"][0]["minecraft_expires_at"] = json!(0);
    fs::write(&accounts_path, serde_json::to_vec(&store).unwrap()).unwrap();

    // Explicit revocation/expired grant must not offer or silently perform offline play.
    auth_server.set_reject_refresh(true);
    let revoke_capture = temp.path.join("msa-revoke-capture.txt");
    let mut revoke_env = auth_env.to_vec();
    revoke_env.push(("SIGILNEST_TEST_CAPTURE", revoke_capture.to_str().unwrap()));
    revoke_env.push(("SIGILNEST_TEST_EXIT", "0"));
    let revoked = run_sigilnest(&data_dir, &jdk, &["launch", "fixture"], &revoke_env);
    assert_eq!(revoked.status.code(), Some(1));
    let revoked_stderr = String::from_utf8_lossy(&revoked.stderr);
    assert!(
        revoked_stderr.contains("expired or revoked"),
        "stderr: {revoked_stderr}"
    );
    assert!(!revoke_capture.exists());
    let store: Value = serde_json::from_str(&fs::read_to_string(&accounts_path).unwrap()).unwrap();
    assert_eq!(store["accounts"][0]["needs_reauth"], json!(true));
    let offline_revoked = run_sigilnest(
        &data_dir,
        &jdk,
        &["launch", "fixture", "--offline"],
        &revoke_env,
    );
    assert_eq!(offline_revoked.status.code(), Some(1));
    let offline_revoked_stderr = String::from_utf8_lossy(&offline_revoked.stderr);
    assert!(
        offline_revoked_stderr.contains("cannot launch offline"),
        "stderr: {offline_revoked_stderr}"
    );
    assert!(!revoke_capture.exists());
    assert_eq!(auth_server.refresh_calls(), 1);
}

#[test]
fn m431_offline_accounts_multi_select_persist_rename_remove_and_unavailable_keyring() {
    let temp = TempDir::new("m431-accounts");
    let data_dir = temp.path.join("data");
    let jdk = fake_jdk(&temp.path);
    fs::create_dir_all(data_dir.join("instances/keepme/minecraft/saves/world")).unwrap();
    let world = data_dir.join("instances/keepme/minecraft/saves/world/level.dat");
    fs::write(&world, b"preserve-this-world").unwrap();
    fs::write(
        data_dir.join("accounts.json"),
        r#"{"schema":1,"active":"11111111111111111111111111111111","accounts":[{"uuid":"11111111111111111111111111111111","name":"LegacyMS","xuid":"1","user_type":"msa","client_id":"00001111-aaaa-2222-bbbb-3333cccc4444","minecraft_expires_at":0,"owned_minecraft":true,"needs_reauth":false,"added_at":1}]}"#,
    )
    .unwrap();
    let keyring_blocker = temp.path.join("keyring-blocker");
    fs::write(&keyring_blocker, b"not-a-directory").unwrap();
    let keyring_block = keyring_blocker.to_str().unwrap();
    let blocked_keyring = [("SIGILNEST_KEYRING_TEST_DIR", keyring_block)];

    let info = run_sigilnest(
        &data_dir,
        &jdk,
        &["accounts", "info", "LegacyMS"],
        &blocked_keyring,
    );
    assert_success(
        &info,
        "legacy Microsoft account info with unavailable keyring",
    );
    let info_stdout = String::from_utf8_lossy(&info.stdout);
    assert!(info_stdout.contains("Type:               microsoft"));
    assert!(info_stdout.contains("Offline eligible:   true"));
    assert_no_secrets(&info_stdout, "account info");

    let select_legacy = run_sigilnest(
        &data_dir,
        &jdk,
        &["accounts", "select", "LegacyMS"],
        &blocked_keyring,
    );
    assert_success(&select_legacy, "select legacy Microsoft account");
    let store: Value =
        serde_json::from_str(&fs::read_to_string(data_dir.join("accounts.json")).unwrap()).unwrap();
    assert_eq!(store["schema"], json!(2));
    assert_eq!(store["accounts"][0]["account_type"], json!("microsoft"));
    assert_eq!(
        store["accounts"][0]["account_id"],
        json!("11111111111111111111111111111111")
    );

    let add_steve = run_sigilnest(
        &data_dir,
        &jdk,
        &["accounts", "add-offline", "Steve"],
        &blocked_keyring,
    );
    assert_success(
        &add_steve,
        "add first offline account with unavailable keyring",
    );
    let add_alex = run_sigilnest(
        &data_dir,
        &jdk,
        &["accounts", "add-offline", "Alex"],
        &blocked_keyring,
    );
    assert_success(
        &add_alex,
        "add second offline account with unavailable keyring",
    );
    let duplicate_microsoft_name = run_sigilnest(
        &data_dir,
        &jdk,
        &["accounts", "add-offline", "LegacyMS"],
        &blocked_keyring,
    );
    assert_eq!(duplicate_microsoft_name.status.code(), Some(1));
    let duplicate_case = run_sigilnest(
        &data_dir,
        &jdk,
        &["accounts", "add-offline", "steve"],
        &blocked_keyring,
    );
    assert_eq!(duplicate_case.status.code(), Some(1));

    let store: Value =
        serde_json::from_str(&fs::read_to_string(data_dir.join("accounts.json")).unwrap()).unwrap();
    assert_eq!(store["accounts"].as_array().unwrap().len(), 3);
    let steve_id = store["accounts"][1]["account_id"]
        .as_str()
        .unwrap()
        .to_string();
    let alex_id = store["accounts"][2]["account_id"]
        .as_str()
        .unwrap()
        .to_string();
    assert_eq!(store["accounts"][0]["account_type"], json!("microsoft"));
    assert_eq!(store["accounts"][1]["account_type"], json!("offline"));
    assert_eq!(store["accounts"][2]["account_type"], json!("offline"));
    assert_eq!(
        store["accounts"][1]["uuid"],
        json!("5627dd98e6be3c21b8a8e92344183641")
    );
    assert_eq!(
        store["accounts"][2]["uuid"],
        json!("36532b5ec4423dbba24cc7e55d0f979a")
    );
    assert_eq!(store["active"], json!(alex_id));
    assert_eq!(store["accounts"][1]["owned_minecraft"], json!(false));
    assert_eq!(store["accounts"][1]["xuid"], json!(""));
    assert_eq!(store["accounts"][1]["client_id"], json!(""));
    assert!(!store.to_string().contains("refresh_token"));
    assert!(!store.to_string().contains("access_token"));
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = fs::metadata(data_dir.join("accounts.json"))
            .unwrap()
            .permissions()
            .mode()
            & 0o777;
        assert_eq!(mode, 0o600);
    }
    assert_eq!(fs::read(&keyring_blocker).unwrap(), b"not-a-directory");

    // New process reads persisted accounts and selects by name, stable id, and UUID.
    let list = run_sigilnest(&data_dir, &jdk, &["accounts", "list"], &blocked_keyring);
    assert_success(&list, "list multiple accounts after restart");
    let list_stdout = String::from_utf8_lossy(&list.stdout);
    assert!(list_stdout.contains("LegacyMS"));
    assert!(list_stdout.contains("Steve"));
    assert!(list_stdout.contains("Alex"));
    assert!(list_stdout.contains("[microsoft]"));
    assert!(list_stdout.contains("[offline]"));
    assert_no_secrets(&list_stdout, "accounts list");

    let select_steve = run_sigilnest(
        &data_dir,
        &jdk,
        &["accounts", "select", "Steve"],
        &blocked_keyring,
    );
    assert_success(&select_steve, "select offline account by name");
    let select_alex_id = run_sigilnest(
        &data_dir,
        &jdk,
        &["accounts", "select", &alex_id],
        &blocked_keyring,
    );
    assert_success(&select_alex_id, "select offline account by stable id");
    let select_legacy = run_sigilnest(
        &data_dir,
        &jdk,
        &["accounts", "select", "11111111111111111111111111111111"],
        &blocked_keyring,
    );
    assert_success(&select_legacy, "select Microsoft account by UUID");
    let select_alex = run_sigilnest(
        &data_dir,
        &jdk,
        &["accounts", "select", "Alex"],
        &blocked_keyring,
    );
    assert_success(&select_alex, "reselect offline account");
    let store: Value =
        serde_json::from_str(&fs::read_to_string(data_dir.join("accounts.json")).unwrap()).unwrap();
    assert_eq!(store["active"], json!(alex_id));

    let rename = run_sigilnest(
        &data_dir,
        &jdk,
        &["accounts", "rename", &steve_id, "SteveTwo"],
        &blocked_keyring,
    );
    assert_success(&rename, "rename offline account by stable id");
    let store: Value =
        serde_json::from_str(&fs::read_to_string(data_dir.join("accounts.json")).unwrap()).unwrap();
    assert_eq!(store["accounts"][1]["name"], json!("SteveTwo"));
    assert_eq!(store["accounts"][1]["account_id"], json!(steve_id));
    assert_ne!(
        store["accounts"][1]["uuid"],
        json!("5627dd98e6be3c21b8a8e92344183641")
    );
    assert_eq!(
        store["active"],
        json!(alex_id),
        "rename preserves active account"
    );
    assert_eq!(fs::read(&world).unwrap(), b"preserve-this-world");

    let remove_nonactive = run_sigilnest(
        &data_dir,
        &jdk,
        &["accounts", "remove", "SteveTwo"],
        &blocked_keyring,
    );
    assert_success(&remove_nonactive, "remove non-active offline account");
    let store: Value =
        serde_json::from_str(&fs::read_to_string(data_dir.join("accounts.json")).unwrap()).unwrap();
    assert_eq!(
        store["active"],
        json!(alex_id),
        "removing non-active account keeps active account"
    );
    assert_eq!(store["accounts"].as_array().unwrap().len(), 2);

    let remove_active = run_sigilnest(
        &data_dir,
        &jdk,
        &["accounts", "remove", "Alex"],
        &blocked_keyring,
    );
    assert_success(&remove_active, "remove active offline account");
    let store: Value =
        serde_json::from_str(&fs::read_to_string(data_dir.join("accounts.json")).unwrap()).unwrap();
    assert_eq!(store["active"], json!("11111111111111111111111111111111"));
    assert_eq!(store["accounts"].as_array().unwrap().len(), 1);

    let add_final = run_sigilnest(
        &data_dir,
        &jdk,
        &["accounts", "add-offline", "FinalLocal"],
        &blocked_keyring,
    );
    assert_success(&add_final, "add local account with unavailable keyring");
    let remove_final = run_sigilnest(
        &data_dir,
        &jdk,
        &["accounts", "remove", "FinalLocal"],
        &blocked_keyring,
    );
    assert_success(
        &remove_final,
        "remove local account with unavailable keyring",
    );
    let store: Value =
        serde_json::from_str(&fs::read_to_string(data_dir.join("accounts.json")).unwrap()).unwrap();
    assert_eq!(store["active"], json!("11111111111111111111111111111111"));

    // Removing a Microsoft account still requires keyring cleanup; an unavailable keyring
    // fails cleanly without dropping metadata while credentials may remain.
    let remove_microsoft = run_sigilnest(
        &data_dir,
        &jdk,
        &["accounts", "remove", "LegacyMS"],
        &blocked_keyring,
    );
    assert_eq!(remove_microsoft.status.code(), Some(1));
    let store: Value =
        serde_json::from_str(&fs::read_to_string(data_dir.join("accounts.json")).unwrap()).unwrap();
    assert_eq!(store["accounts"].as_array().unwrap().len(), 1);
    assert_eq!(store["accounts"][0]["account_type"], json!("microsoft"));
    assert_eq!(store["active"], json!("11111111111111111111111111111111"));
    assert_eq!(fs::read(&world).unwrap(), b"preserve-this-world");
    assert_eq!(fs::read(&keyring_blocker).unwrap(), b"not-a-directory");
    assert_eq!(count_files(&temp.path.join("keyring")), 0);
}

#[cfg(target_os = "linux")]
fn run_sigilnest_netns(
    data_dir: &Path,
    java_home: &Path,
    args: &[&str],
    extra_env: &[(&str, &str)],
) -> Output {
    let mut command = Command::new("unshare");
    command
        .current_dir(env!("CARGO_MANIFEST_DIR"))
        .args(["-Urn", env!("CARGO_BIN_EXE_sigilnest")])
        .arg("--data-dir")
        .arg(data_dir);
    command.args(args);
    clear_project_env(&mut command, java_home);
    for (key, value) in extra_env {
        command.env(key, value);
    }
    command
        .output()
        .expect("run sigilnest inside isolated network namespace")
}

#[cfg(target_os = "linux")]
#[test]
fn m431_offline_operations_succeed_inside_network_namespace_without_network() {
    let probe = Command::new("unshare").args(["-Urn", "true"]).status();
    if !probe.map(|status| status.success()).unwrap_or(false) {
        return;
    }
    let temp = TempDir::new("m431-netns");
    let data_dir = temp.path.join("data");
    let jdk = fake_jdk_with_script(&temp.path);
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    let base_url = format!("http://{addr}");
    let (routes, _) = build_fixture(
        &base_url,
        build_zip(&[("native/libtest.so", b"native-bytes")]),
    );
    let server = FixtureServer::start(listener, routes);
    write_fixture_config(&data_dir, &server.base_url);
    let install = run_sigilnest(
        &data_dir,
        &jdk,
        &["install", "test-release", "--instance", "fixture"],
        &[],
    );
    assert_success(&install, "install fixture before network-namespace test");
    let requests_before = server.requests();
    let netns_env = [
        ("SIGILNEST_KEYRING_TEST_DIR", "/dev/null"),
        ("SIGILNEST_MINECRAFT_ACCESS_TOKEN", "override-secret-token"),
        (
            "SIGILNEST_MINECRAFT_UUID",
            "fedcba9876543210fedcba9876543210",
        ),
        ("SIGILNEST_MINECRAFT_USERNAME", "OverrideUser"),
    ];

    let add = run_sigilnest_netns(
        &data_dir,
        &jdk,
        &["accounts", "add-offline", "Steve"],
        &netns_env,
    );
    assert_success(&add, "offline account creation inside network namespace");
    let list = run_sigilnest_netns(&data_dir, &jdk, &["accounts", "list"], &netns_env);
    assert_success(&list, "offline account list inside network namespace");
    assert!(String::from_utf8_lossy(&list.stdout).contains("Steve"));

    let ready = run_sigilnest_netns(
        &data_dir,
        &jdk,
        &["instance", "offline-ready", "fixture"],
        &netns_env,
    );
    assert_success(&ready, "offline readiness inside network namespace");
    let plan = run_sigilnest_netns(
        &data_dir,
        &jdk,
        &["plan", "fixture", "--offline"],
        &netns_env,
    );
    assert_success(&plan, "offline plan inside network namespace");
    let plan_stdout = String::from_utf8_lossy(&plan.stdout);
    assert!(plan_stdout.contains("Mode:      offline"));
    assert!(plan_stdout.contains("Steve"));
    assert!(!plan_stdout.contains("OverrideUser"));
    assert!(!plan_stdout.contains("override-secret-token"));

    let capture = temp.path.join("netns-capture.txt");
    let mut launch_env = netns_env.to_vec();
    launch_env.push(("SIGILNEST_TEST_CAPTURE", capture.to_str().unwrap()));
    launch_env.push(("SIGILNEST_TEST_EXIT", "0"));
    let launch = run_sigilnest_netns(
        &data_dir,
        &jdk,
        &["launch", "fixture", "--offline"],
        &launch_env,
    );
    assert_success(&launch, "offline launch inside network namespace");
    let captured = fs::read_to_string(&capture).unwrap();
    assert!(captured.lines().any(|line| line == "ARG=Steve"));
    assert!(captured.lines().any(|line| line == "ARG=0"));
    assert!(!captured.contains("OverrideUser"));

    let prepare = run_sigilnest_netns(
        &data_dir,
        &jdk,
        &["instance", "prepare-offline", "fixture"],
        &netns_env,
    );
    assert_success(
        &prepare,
        "prepare-offline from cached resources without network",
    );

    let config_on = run_sigilnest_netns(
        &data_dir,
        &jdk,
        &["config", "set", "offline_mode", "true"],
        &netns_env,
    );
    assert_success(&config_on, "enable offline mode inside network namespace");
    let blocked = run_sigilnest_netns(&data_dir, &jdk, &["manifest", "--refresh"], &netns_env);
    assert_eq!(blocked.status.code(), Some(1));
    let blocked_stderr = String::from_utf8_lossy(&blocked.stderr);
    assert!(blocked_stderr.contains("offline mode is enabled"));
    assert_eq!(
        server.requests(),
        requests_before,
        "isolated offline operations must not contact fixture server"
    );
}
