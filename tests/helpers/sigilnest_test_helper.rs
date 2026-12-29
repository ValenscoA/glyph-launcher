use std::env;
use std::fs;
use std::io::{self, Write};
use std::path::Path;
use std::process;
use std::thread;
use std::time::Duration;

fn main() {
    let args: Vec<String> = env::args().skip(1).collect();

    if let Some(capture) = env::var_os("SIGILNEST_TEST_CAPTURE") {
        let cwd = env::current_dir()
            .map(|path| path.to_string_lossy().into_owned())
            .unwrap_or_default();
        let mut out = String::new();
        out.push_str(&format!("CWD={cwd}\n"));
        out.push_str(&format!(
            "TOKEN_ENV={}\n",
            env::var("SIGILNEST_MINECRAFT_ACCESS_TOKEN").unwrap_or_default()
        ));
        out.push_str(&format!(
            "LEGACY_TOKEN_ENV={}\n",
            env::var("GLYPH_MINECRAFT_ACCESS_TOKEN").unwrap_or_default()
        ));
        out.push_str(&format!(
            "AUTH_BASE_ENV={}\n",
            env::var("GLYPH_AUTH_TEST_BASE_URL").unwrap_or_default()
        ));
        out.push_str(&format!(
            "KEYRING_ENV={}\n",
            env::var("GLYPH_KEYRING_TEST_DIR").unwrap_or_default()
        ));
        for arg in &args {
            out.push_str(&format!("ARG={arg}\n"));
            if let Some(file_path) = arg.strip_prefix('@') {
                if let Ok(text) = fs::read_to_string(file_path) {
                    out.push_str("ATFILE_PRESENT=1\n");
                    for line in text.lines() {
                        out.push_str(&format!("ATFILE_LINE={line}\n"));
                    }
                }
            }
        }
        if let Some(parent) = Path::new(&capture).parent() {
            let _ = fs::create_dir_all(parent);
        }
        fs::write(&capture, out).expect("write test capture");
    }

    let mut previous = String::new();
    let mut failed = false;
    let mut root = None;
    for arg in &args {
        if previous == "--output" {
            if let Some(parent) = Path::new(arg).parent() {
                let _ = fs::create_dir_all(parent);
            }
            let content = if arg.contains("mappings") {
                "fixture-mappings\n"
            } else if arg.contains("official") {
                "fixture-official\n"
            } else if arg.contains("client") {
                "fixture-patched-client\n"
            } else if arg.contains("slim") {
                "fixture-slim\n"
            } else if arg.contains("extra") {
                "fixture-extra\n"
            } else {
                "fixture-output\n"
            };
            fs::write(arg, content).expect("write processor output");
        }
        if arg == "--fail" {
            failed = true;
        }
        if previous == "--root" {
            root = Some(arg.clone());
        }
        previous = arg.clone();
    }
    if let Some(root) = root {
        let _ = fs::create_dir_all(&root);
        let log = Path::new(&root).join("processor-args.log");
        let mut text = fs::read_to_string(&log).unwrap_or_default();
        for arg in &args {
            text.push_str(arg);
            text.push('\n');
        }
        fs::write(log, text).expect("write processor args log");
    }

    if let Some(value) = env::var_os("SIGILNEST_TEST_SLEEP_MS") {
        if let Ok(ms) = value.to_string_lossy().parse::<u64>() {
            thread::sleep(Duration::from_millis(ms));
        }
    }
    if let Some(value) = env::var_os("SIGILNEST_TEST_STDOUT_BYTES") {
        if let Ok(count) = value.to_string_lossy().parse::<usize>() {
            let mut stdout = io::stdout().lock();
            let data = vec![b'x'; count];
            let _ = stdout.write_all(&data);
            let _ = stdout.flush();
        }
    }
    if env::var_os("SIGILNEST_TEST_ECHO_ARGS").is_some() {
        let joined = args.join(" ");
        println!("java-stdout:{joined}");
        eprintln!("java-stderr:{joined}");
    }
    if let Ok(text) = env::var("SIGILNEST_TEST_STDOUT") {
        print!("{text}");
        let _ = io::stdout().flush();
    }
    if let Ok(text) = env::var("SIGILNEST_TEST_STDERR") {
        eprint!("{text}");
        let _ = io::stderr().flush();
    }
    if failed {
        eprintln!("fixture processor failure");
        process::exit(3);
    }
    if let Some(value) = env::var_os("SIGILNEST_TEST_EXIT") {
        if let Ok(code) = value.to_string_lossy().parse::<i32>() {
            process::exit(code);
        }
    }
}
