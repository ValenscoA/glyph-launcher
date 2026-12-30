use std::env;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;

fn collect_rune_sources(
    root: &Path,
    relative: &Path,
    out: &mut Vec<String>,
) -> std::io::Result<()> {
    let dir = root.join(relative);
    let mut entries: Vec<_> = fs::read_dir(&dir)?.collect::<Result<_, _>>()?;
    entries.sort_by_key(|entry| entry.file_name());
    for entry in entries {
        let path = entry.path();
        let file_name = entry.file_name();
        let rel = relative.join(&file_name);
        if path.is_dir() {
            collect_rune_sources(root, &rel, out)?;
        } else if path.extension().and_then(|value| value.to_str()) == Some("rn") {
            let key = rel.to_string_lossy().replace('\\', "/");
            out.push(key);
            println!("cargo:rerun-if-changed={}", path.display());
        }
    }
    Ok(())
}

fn generate_embedded_rune(out_dir: &Path) -> std::io::Result<()> {
    let manifest_dir = PathBuf::from(env::var_os("CARGO_MANIFEST_DIR").expect("manifest dir"));
    let rune_root = manifest_dir.join("rune");
    println!("cargo:rerun-if-changed={}", rune_root.display());
    let mut keys = Vec::new();
    collect_rune_sources(&rune_root, Path::new(""), &mut keys)?;
    let mut generated = String::from("pub const RUNE_SOURCES: &[(&str, &str)] = &[\n");
    for key in keys {
        generated.push_str(&format!(
            "    ({key:?}, include_str!(concat!(env!(\"CARGO_MANIFEST_DIR\"), \"/rune/{key}\"))),\n"
        ));
    }
    generated.push_str("];\n");
    fs::write(out_dir.join("rune_embedded.rs"), generated)
}

fn build_test_helper(out_dir: &Path) -> std::io::Result<()> {
    let manifest_dir = PathBuf::from(env::var_os("CARGO_MANIFEST_DIR").expect("manifest dir"));
    let source = manifest_dir.join("tests/helpers/sigilnest_test_helper.rs");
    println!("cargo:rerun-if-changed={}", source.display());
    let extension = if cfg!(target_os = "windows") {
        ".exe"
    } else {
        ""
    };
    let output = out_dir.join(format!("sigilnest-test-helper{extension}"));
    let rustc = env::var_os("RUSTC").unwrap_or_else(|| "rustc".into());
    let status = Command::new(rustc)
        .arg("--edition=2021")
        .arg(&source)
        .arg("-o")
        .arg(&output)
        .status()?;
    if !status.success() {
        return Err(std::io::Error::other("failed to compile test helper"));
    }
    println!("cargo:rustc-env=SIGILNEST_TEST_HELPER={}", output.display());
    Ok(())
}

fn launcher_version() -> String {
    let version = env::var("SIGILNEST_PACKAGE_VERSION")
        .ok()
        .filter(|value| !value.trim().is_empty())
        .unwrap_or_else(|| env::var("CARGO_PKG_VERSION").expect("package version"));
    let version = version.trim().to_string();
    let valid = !version.is_empty()
        && version.len() <= 64
        && version
            .chars()
            .all(|ch| ch.is_ascii_alphanumeric() || matches!(ch, '.' | '-' | '+'))
        && version.chars().next().is_some_and(|ch| ch.is_ascii_digit());
    if !valid {
        panic!(
            "SIGILNEST_PACKAGE_VERSION/Cargo version is not a safe semantic version: {version:?}"
        );
    }
    version
}

fn numeric_version(version: &str) -> [u16; 4] {
    let core = version.split(['-', '+']).next().unwrap_or(version);
    let mut parts = core.split('.');
    let mut numeric = [0u16; 4];
    for (index, value) in parts.by_ref().take(3).enumerate() {
        numeric[index] = value
            .parse::<u16>()
            .unwrap_or_else(|_| panic!("version component {value:?} is not a 16-bit number"));
    }
    if parts.next().is_some() {
        panic!("version {version:?} has more than three numeric components");
    }
    if let Some(prerelease) = version
        .split_once('-')
        .map(|(_, suffix)| suffix.split('+').next().unwrap_or(suffix))
    {
        let build = prerelease
            .rsplit('.')
            .find_map(|part| part.parse::<u16>().ok())
            .unwrap_or(0);
        numeric[3] = build;
    }
    numeric
}

fn packed_version(numeric: [u16; 4]) -> u64 {
    (u64::from(numeric[0]) << 48)
        | (u64::from(numeric[1]) << 32)
        | (u64::from(numeric[2]) << 16)
        | u64::from(numeric[3])
}

fn generate_manifest(out_dir: &Path, manifest_dir: &Path, numeric: [u16; 4]) -> PathBuf {
    let template_path = manifest_dir.join("assets/windows/app.manifest.in");
    println!("cargo:rerun-if-changed={}", template_path.display());
    let template = fs::read_to_string(&template_path).expect("read Windows manifest template");
    assert!(
        template.starts_with("<?xml"),
        "Windows manifest template must begin with the XML declaration"
    );
    let version = format!(
        "{}.{}.{}.{}",
        numeric[0], numeric[1], numeric[2], numeric[3]
    );
    let manifest = template.replace("@VERSION@", &version);
    assert!(
        manifest.starts_with("<?xml"),
        "Windows manifest template must begin with the XML declaration"
    );
    assert!(
        manifest.trim_end().ends_with("</assembly>"),
        "Windows manifest template must end with the assembly element"
    );
    let generated = out_dir.join("sigilnest.manifest");
    fs::write(&generated, &manifest).expect("write generated Windows manifest");
    generated
}

fn compile_windows_resources(manifest_path: &Path, version: &str, numeric: [u16; 4]) {
    println!("cargo:rerun-if-changed=assets/branding/sigilnest.ico");
    let prerelease = version.contains('-');
    for (binary, original_filename) in [
        ("sigilnest", "sigilnest.exe"),
        ("sigilnest-gui", "sigilnest-gui.exe"),
    ] {
        let mut resource = winresource::WindowsResource::new();
        resource.set_icon("assets/branding/sigilnest.ico");
        // winresource's set_manifest() emits each line as a quoted RC string
        // with surrounding spaces. That is valid for assembly-only manifests,
        // but our manifest begins with an XML declaration, which must be the
        // first byte of the resource. Embed the generated file verbatim.
        resource.set_manifest_file(
            &manifest_path
                .to_str()
                .expect("generated manifest path must be UTF-8")
                .replace('\\', "/"),
        );
        resource.set_language(0x0409);
        resource.set("ProductName", "SigilNest");
        resource.set(
            "FileDescription",
            "Open-source Minecraft launcher built with Rune and Rust",
        );
        resource.set("CompanyName", "SigilNest Contributors");
        resource.set(
            "LegalCopyright",
            "Copyright (c) SigilNest Contributors. Licensed under GPL-3.0-only.",
        );
        resource.set("OriginalFilename", original_filename);
        resource.set("InternalName", binary);
        resource.set("FileVersion", version);
        resource.set("ProductVersion", version);
        resource.set("Comments", "https://sigilnest.com");
        let packed = packed_version(numeric);
        resource.set_version_info(winresource::VersionInfo::FILEVERSION, packed);
        resource.set_version_info(winresource::VersionInfo::PRODUCTVERSION, packed);
        resource.set_version_info(
            winresource::VersionInfo::FILEFLAGS,
            if prerelease {
                winresource::VersionInfo::VS_FF_PRERELEASE
            } else {
                0
            },
        );
        resource
            .compile_for(binary)
            .unwrap_or_else(|error| panic!("compile Windows resources for {binary}: {error}"));
    }
}

fn main() {
    println!("cargo:rerun-if-env-changed=SIGILNEST_PACKAGE_VERSION");
    println!("cargo:rerun-if-changed=assets/windows/app.manifest.in");
    let out_dir = PathBuf::from(env::var_os("OUT_DIR").expect("out dir"));
    let manifest_dir = PathBuf::from(env::var_os("CARGO_MANIFEST_DIR").expect("manifest dir"));
    generate_embedded_rune(&out_dir).expect("generate embedded Rune sources");
    build_test_helper(&out_dir).expect("build portable test helper");

    let version = launcher_version();
    println!("cargo:rustc-env=SIGILNEST_LAUNCHER_VERSION={version}");
    let numeric = numeric_version(&version);
    let manifest = generate_manifest(&out_dir, &manifest_dir, numeric);
    if env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("windows") {
        // Slint's Windows winit/software startup needs more than the MSVC
        // default 1 MiB main-thread stack; the release GUI binary otherwise
        // terminates with STATUS_STACK_OVERFLOW before showing its window.
        match env::var("CARGO_CFG_TARGET_ENV").as_deref() {
            Ok("msvc") => println!("cargo:rustc-link-arg-bins=/STACK:8388608"),
            Ok("gnu") => println!("cargo:rustc-link-arg-bins=-Wl,--stack,8388608"),
            _ => {}
        }
        compile_windows_resources(&manifest, &version, numeric);
    }

    let config = slint_build::CompilerConfiguration::new().with_debug_info(cfg!(debug_assertions));
    slint_build::compile_with_config("ui/main.slint", config).expect("failed to compile Slint UI");
}
