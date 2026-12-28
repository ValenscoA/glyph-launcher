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

fn main() {
    let out_dir = PathBuf::from(env::var_os("OUT_DIR").expect("out dir"));
    generate_embedded_rune(&out_dir).expect("generate embedded Rune sources");
    build_test_helper(&out_dir).expect("build portable test helper");
    let config = slint_build::CompilerConfiguration::new().with_debug_info(cfg!(debug_assertions));
    slint_build::compile_with_config("ui/main.slint", config).expect("failed to compile Slint UI");
}
