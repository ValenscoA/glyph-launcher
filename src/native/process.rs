use std::io;
use std::process::Stdio;
use std::sync::Arc;
use std::time::{Duration, Instant};

use rune::{ContextError, Module};
use tokio::io::{AsyncBufReadExt, AsyncRead, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::sync::Mutex;

use crate::native::auth::AUTH_ENV_VARS;

const MAX_CAPTURE_BYTES: usize = 64 * 1024;
const MAX_STREAM_LINE_BYTES: usize = 64 * 1024;

pub fn module() -> Result<Module, ContextError> {
    let mut m = Module::with_crate_item("sigilnest", ["process"])?;
    m.function("run_captured", run_captured).build()?;
    m.function("run_inherited", run_inherited).build()?;
    m.function("run_streaming", run_streaming).build()?;
    Ok(m)
}

fn build_command(
    program: String,
    args: Vec<String>,
    cwd: Option<String>,
    env: Vec<String>,
    hide_window: bool,
) -> io::Result<tokio::process::Command> {
    let mut command = tokio::process::Command::new(program);
    command.args(args);
    #[cfg(target_os = "windows")]
    if hide_window {
        command.creation_flags(0x08000000);
    }
    #[cfg(not(target_os = "windows"))]
    let _ = hide_window;
    if let Some(cwd) = cwd {
        if !cwd.is_empty() {
            command.current_dir(cwd);
        }
    }
    let mut sensitive_keys = Vec::new();
    for (key, _) in std::env::vars_os() {
        let key_text = key.to_string_lossy();
        if is_sensitive_env(&key_text) {
            sensitive_keys.push(key);
        }
    }
    for entry in env {
        let Some((key, value)) = entry.split_once('=') else {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "environment entries must use KEY=VALUE",
            ));
        };
        if key.is_empty() {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "environment variable name must not be empty",
            ));
        }
        if is_sensitive_env(key) {
            continue;
        }
        command.env(key, value);
    }
    for key in sensitive_keys {
        command.env_remove(key);
    }
    for name in AUTH_ENV_VARS {
        command.env_remove(name);
    }
    Ok(command)
}

fn is_sensitive_env(key: &str) -> bool {
    // The portable Rust test helper needs its explicit SIGILNEST_TEST_* knobs;
    // everything else carrying a SigilNest/Glyph prefix is launcher configuration
    // or credentials and must never reach child processes.
    if key.starts_with("SIGILNEST_TEST_") {
        return false;
    }
    AUTH_ENV_VARS.contains(&key) || key.starts_with("SIGILNEST_") || key.starts_with("GLYPH_")
}

async fn run_captured(
    program: String,
    args: Vec<String>,
    cwd: Option<String>,
    env: Vec<String>,
    timeout_secs: i64,
) -> io::Result<(i64, bool, String, String)> {
    let mut command = build_command(program, args, cwd, env, true)?;
    command
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);

    let mut child = command.spawn()?;
    let _job = crate::native::win32::ProcessJob::attach(&child);
    let stdout = child
        .stdout
        .take()
        .ok_or_else(|| io::Error::other("captured stdout pipe missing"))?;
    let stderr = child
        .stderr
        .take()
        .ok_or_else(|| io::Error::other("captured stderr pipe missing"))?;
    let limit = Duration::from_secs(timeout_secs.clamp(1, 300) as u64);
    let capture = async {
        let (stdout_result, stderr_result, status_result) =
            tokio::join!(read_limited(stdout), read_limited(stderr), child.wait());
        let (stdout, stdout_overflow) = stdout_result?;
        let (stderr, stderr_overflow) = stderr_result?;
        let status = status_result?;
        if stdout_overflow || stderr_overflow {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                format!("captured process output exceeded {MAX_CAPTURE_BYTES} bytes"),
            ));
        }
        let code = status.code().map(i64::from).unwrap_or(-1);
        let stdout = String::from_utf8_lossy(&stdout).into_owned();
        let stderr = String::from_utf8_lossy(&stderr).into_owned();
        Ok((code, status.success(), stdout, stderr))
    };
    match tokio::time::timeout(limit, capture).await {
        Ok(result) => result,
        Err(_) => {
            let _ = child.kill().await;
            Err(io::Error::new(
                io::ErrorKind::TimedOut,
                "captured process timed out",
            ))
        }
    }
}

async fn read_limited<R>(mut reader: R) -> io::Result<(Vec<u8>, bool)>
where
    R: tokio::io::AsyncRead + Unpin,
{
    let mut output = Vec::new();
    let mut buffer = [0u8; 8 * 1024];
    loop {
        let read = reader.read(&mut buffer).await?;
        if read == 0 {
            return Ok((output, false));
        }
        if output.len().saturating_add(read) > MAX_CAPTURE_BYTES {
            return Ok((output, true));
        }
        output.extend_from_slice(&buffer[..read]);
    }
}

struct StreamOptions {
    log_path: Option<String>,
    redactions: Vec<String>,
    timeout: Option<Duration>,
}

fn parse_stream_options(options: &[String]) -> io::Result<StreamOptions> {
    let mut parsed = StreamOptions {
        log_path: None,
        redactions: Vec::new(),
        timeout: None,
    };
    for option in options {
        if let Some(path) = option.strip_prefix("log=") {
            if path.is_empty() || parsed.log_path.is_some() {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidInput,
                    "stream log option must contain one non-empty path",
                ));
            }
            parsed.log_path = Some(path.to_string());
        } else if let Some(secret) = option.strip_prefix("redact=") {
            if !secret.is_empty() {
                parsed.redactions.push(secret.to_string());
            }
        } else if let Some(seconds) = option.strip_prefix("timeout_secs=") {
            let seconds = seconds.parse::<u64>().map_err(|_| {
                io::Error::new(
                    io::ErrorKind::InvalidInput,
                    "stream timeout option must be an integer between 1 and 3600 seconds",
                )
            })?;
            if !(1..=3600).contains(&seconds) || parsed.timeout.is_some() {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidInput,
                    "stream timeout option must be an integer between 1 and 3600 seconds",
                ));
            }
            parsed.timeout = Some(Duration::from_secs(seconds));
        } else {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "stream options must use log=<path>, redact=<value>, or timeout_secs=<seconds>",
            ));
        }
    }
    Ok(parsed)
}

fn redact_text(text: &str, secrets: &[String]) -> String {
    let mut redacted = text.to_string();
    for secret in secrets {
        if !secret.is_empty() && redacted.contains(secret) {
            redacted = redacted.replace(secret, "<redacted>");
        }
    }
    redacted
}

fn truncate_utf8(text: &str, max_bytes: usize) -> &str {
    if text.len() <= max_bytes {
        return text;
    }
    let mut end = max_bytes;
    while end > 0 && !text.is_char_boundary(end) {
        end -= 1;
    }
    &text[..end]
}

async fn emit_stream_line(
    stream: &'static str,
    bytes: &[u8],
    truncated: bool,
    secrets: &[String],
    log: &Option<Arc<Mutex<tokio::fs::File>>>,
) -> io::Result<()> {
    let text = String::from_utf8_lossy(bytes);
    // Redact before truncating so a secret that straddles the display limit is
    // still replaced instead of leaking a prefix at the cut boundary.
    let redacted = redact_text(&text, secrets);
    let overflow = truncated || redacted.len() > MAX_STREAM_LINE_BYTES;
    let mut out = truncate_utf8(&redacted, MAX_STREAM_LINE_BYTES).to_string();
    if overflow {
        out.push_str(" [line truncated]");
    }
    crate::native::ui::emit_log(stream, &out);
    if let Some(log) = log {
        let mut file = log.lock().await;
        file.write_all(out.as_bytes()).await?;
        file.write_all(b"\n").await?;
    }
    Ok(())
}

async fn stream_pipe<R>(
    reader: R,
    stream: &'static str,
    secrets: Vec<String>,
    log: Option<Arc<Mutex<tokio::fs::File>>>,
) -> io::Result<()>
where
    R: AsyncRead + Unpin,
{
    let mut reader = BufReader::with_capacity(16 * 1024, reader);
    let max_secret_len = secrets
        .iter()
        .map(|secret| secret.len())
        .max()
        .unwrap_or(0)
        .min(8192);
    let line_cap = MAX_STREAM_LINE_BYTES.saturating_add(max_secret_len);
    let mut line = Vec::new();
    let mut truncated = false;
    loop {
        let available = reader.fill_buf().await?;
        if available.is_empty() {
            if !line.is_empty() || truncated {
                emit_stream_line(stream, &line, truncated, &secrets, &log).await?;
            }
            return Ok(());
        }
        let mut consumed = 0;
        for &byte in available {
            consumed += 1;
            if byte == b'\n' {
                emit_stream_line(stream, &line, truncated, &secrets, &log).await?;
                line.clear();
                truncated = false;
            } else if byte != b'\r' {
                if line.len() < line_cap {
                    line.push(byte);
                } else {
                    truncated = true;
                }
            }
        }
        reader.consume(consumed);
    }
}

async fn run_streaming(
    program: String,
    args: Vec<String>,
    cwd: Option<String>,
    env: Vec<String>,
    options: Vec<String>,
) -> io::Result<i64> {
    run_streaming_with_cancel(program, args, cwd, env, options, || {
        crate::native::ui::should_cancel()
    })
    .await
}

async fn run_streaming_with_cancel<F>(
    program: String,
    args: Vec<String>,
    cwd: Option<String>,
    env: Vec<String>,
    options: Vec<String>,
    is_cancelled: F,
) -> io::Result<i64>
where
    F: Fn() -> bool + Send,
{
    let parsed = parse_stream_options(&options)?;
    if is_cancelled() {
        return Err(io::Error::new(
            io::ErrorKind::Interrupted,
            "process cancelled",
        ));
    }
    let log = match parsed.log_path {
        Some(path) => Some(Arc::new(Mutex::new(
            tokio::fs::OpenOptions::new()
                .create(true)
                .append(true)
                .open(&path)
                .await
                .map_err(|error| {
                    io::Error::new(
                        error.kind(),
                        format!("cannot open process log '{path}': {error}"),
                    )
                })?,
        ))),
        None => None,
    };
    let mut command = build_command(program, args, cwd, env, true)?;
    command
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
    let mut child = command.spawn()?;
    let _job = crate::native::win32::ProcessJob::attach(&child);
    let stdout = child
        .stdout
        .take()
        .ok_or_else(|| io::Error::other("streamed stdout pipe missing"))?;
    let stderr = child
        .stderr
        .take()
        .ok_or_else(|| io::Error::other("streamed stderr pipe missing"))?;
    let stdout_task = tokio::spawn(stream_pipe(
        stdout,
        "stdout",
        parsed.redactions.clone(),
        log.clone(),
    ));
    let stderr_task = tokio::spawn(stream_pipe(stderr, "stderr", parsed.redactions, log));

    let mut ticker = tokio::time::interval(Duration::from_millis(50));
    ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    let deadline = parsed.timeout.map(|timeout| Instant::now() + timeout);
    let status = loop {
        tokio::select! {
            result = child.wait() => break result?,
            _ = ticker.tick() => {
                if is_cancelled() {
                    let _ = child.kill().await;
                    let _ = child.wait().await;
                    return Err(io::Error::new(
                        io::ErrorKind::Interrupted,
                        "process cancelled",
                    ));
                }
                if deadline.is_some_and(|deadline| Instant::now() >= deadline) {
                    let _ = child.kill().await;
                    let _ = child.wait().await;
                    return Err(io::Error::new(
                        io::ErrorKind::TimedOut,
                        "process exceeded its timeout",
                    ));
                }
            }
        }
    };
    stdout_task
        .await
        .map_err(|error| io::Error::other(error.to_string()))??;
    stderr_task
        .await
        .map_err(|error| io::Error::other(error.to_string()))??;
    Ok(status.code().map(i64::from).unwrap_or(-1))
}

async fn run_inherited(
    program: String,
    args: Vec<String>,
    cwd: Option<String>,
    env: Vec<String>,
) -> io::Result<i64> {
    let mut command = build_command(program, args, cwd, env, false)?;
    command
        .stdin(Stdio::inherit())
        .stdout(Stdio::inherit())
        .stderr(Stdio::inherit());

    let status = command.status().await?;
    Ok(status.code().map(i64::from).unwrap_or(-1))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn helper() -> String {
        env!("SIGILNEST_TEST_HELPER").to_string()
    }

    #[tokio::test]
    async fn captures_output_and_exit_code() {
        let (code, success, stdout, _stderr) = run_captured(
            helper(),
            Vec::new(),
            None,
            vec!["SIGILNEST_TEST_STDOUT=sigilnest".to_string()],
            10,
        )
        .await
        .expect("spawn portable helper");
        assert_eq!(code, 0);
        assert!(success);
        assert_eq!(stdout, "sigilnest");
    }

    #[tokio::test]
    async fn rejects_malformed_environment_entries() {
        let error = run_captured(
            helper(),
            Vec::new(),
            None,
            vec!["NOT_A_PAIR".to_string()],
            10,
        )
        .await
        .expect_err("malformed env must fail");
        assert_eq!(error.kind(), io::ErrorKind::InvalidInput);
    }

    #[tokio::test]
    async fn times_out_long_running_processes() {
        let started = std::time::Instant::now();
        let error = run_captured(
            helper(),
            Vec::new(),
            None,
            vec!["SIGILNEST_TEST_SLEEP_MS=5000".to_string()],
            1,
        )
        .await
        .expect_err("sleep should time out");
        assert_eq!(error.kind(), io::ErrorKind::TimedOut);
        assert!(started.elapsed() < Duration::from_secs(4));
    }

    #[tokio::test]
    async fn stream_timeout_option_terminates_process() {
        let started = std::time::Instant::now();
        let error = run_streaming(
            helper(),
            Vec::new(),
            None,
            vec!["SIGILNEST_TEST_SLEEP_MS=5000".to_string()],
            vec!["timeout_secs=1".to_string()],
        )
        .await
        .expect_err("stream timeout must terminate process");
        assert_eq!(error.kind(), io::ErrorKind::TimedOut);
        assert!(started.elapsed() < Duration::from_secs(4));
    }

    #[tokio::test]
    async fn streams_redacted_output_to_log_file() {
        let root =
            std::env::temp_dir().join(format!("sigilnest-process-stream-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        std::fs::create_dir_all(&root).unwrap();
        let log_path = root.join("latest.log");
        let code = run_streaming(
            helper(),
            Vec::new(),
            None,
            vec![
                "SIGILNEST_TEST_STDOUT=hello secret-token\n".to_string(),
                "SIGILNEST_TEST_STDERR=oops secret-token\n".to_string(),
            ],
            vec![
                format!("log={}", log_path.display()),
                "redact=secret-token".to_string(),
            ],
        )
        .await
        .unwrap();
        assert_eq!(code, 0);
        let text = std::fs::read_to_string(&log_path).unwrap();
        assert!(text.contains("hello <redacted>"));
        assert!(text.contains("oops <redacted>"));
        assert!(!text.contains("secret-token"));
        std::fs::remove_dir_all(&root).unwrap();
    }

    #[tokio::test]
    async fn redacts_secrets_straddling_the_stream_truncation_boundary() {
        let root = std::env::temp_dir().join(format!(
            "sigilnest-process-redact-truncate-{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&root);
        std::fs::create_dir_all(&root).unwrap();
        let log_path = root.join("latest.log");
        let secret = "SUPER_SECRET_TOKEN_123";
        let prefix = "a".repeat(MAX_STREAM_LINE_BYTES - 4);
        let code = run_streaming(
            helper(),
            Vec::new(),
            None,
            vec![format!("SIGILNEST_TEST_STDOUT={prefix}{secret}\n")],
            vec![
                format!("log={}", log_path.display()),
                format!("redact={secret}"),
            ],
        )
        .await
        .unwrap();
        assert_eq!(code, 0);
        let text = std::fs::read_to_string(&log_path).unwrap();
        assert!(!text.contains(secret));
        assert!(!text.contains("SUPER_SECRET"));
        assert!(text.contains("[line truncated]"));
        std::fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn strips_launcher_prefixes_except_test_helper_vars() {
        assert!(is_sensitive_env("SIGILNEST_DATA_DIR"));
        assert!(is_sensitive_env("GLYPH_DATA_DIR"));
        assert!(is_sensitive_env("SIGILNEST_MICROSOFT_CLIENT_ID"));
        assert!(is_sensitive_env("GLYPH_AUTH_TEST_BASE_URL"));
        assert!(!is_sensitive_env("SIGILNEST_TEST_CAPTURE"));
        assert!(!is_sensitive_env("PATH"));
    }

    #[tokio::test]
    async fn cancels_streaming_process_without_global_state() {
        use std::sync::atomic::{AtomicBool, Ordering};
        use std::time::Instant;

        let cancelled = Arc::new(AtomicBool::new(false));
        let cancelled_thread = cancelled.clone();
        let trigger = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(100));
            cancelled_thread.store(true, Ordering::SeqCst);
        });
        let started = Instant::now();
        let error = run_streaming_with_cancel(
            helper(),
            Vec::new(),
            None,
            vec!["SIGILNEST_TEST_SLEEP_MS=10000".to_string()],
            Vec::new(),
            move || cancelled.load(Ordering::SeqCst),
        )
        .await
        .expect_err("streaming process should be cancelled");
        assert_eq!(error.kind(), io::ErrorKind::Interrupted);
        assert!(started.elapsed() < Duration::from_secs(3));
        trigger.join().unwrap();
    }

    #[tokio::test]
    async fn rejects_invalid_stream_options() {
        let error = run_streaming(
            helper(),
            Vec::new(),
            None,
            Vec::new(),
            vec!["unknown=value".to_string()],
        )
        .await
        .unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::InvalidInput);
    }

    #[tokio::test]
    async fn rejects_oversized_captured_output() {
        let error = run_captured(
            helper(),
            Vec::new(),
            None,
            vec!["SIGILNEST_TEST_STDOUT_BYTES=200000".to_string()],
            10,
        )
        .await
        .expect_err("large output should be rejected");
        assert_eq!(error.kind(), io::ErrorKind::InvalidData);
    }
}
