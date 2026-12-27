use std::io;
use std::process::Stdio;

use rune::{ContextError, Module};

use crate::native::auth::AUTH_ENV_VARS;

pub fn module() -> Result<Module, ContextError> {
    let mut m = Module::with_crate_item("glyph", ["process"])?;
    m.function("run_captured", run_captured).build()?;
    m.function("run_inherited", run_inherited).build()?;
    Ok(m)
}

fn build_command(
    program: String,
    args: Vec<String>,
    cwd: Option<String>,
    env: Vec<String>,
) -> io::Result<tokio::process::Command> {
    let mut command = tokio::process::Command::new(program);
    command.args(args);
    if let Some(cwd) = cwd {
        if !cwd.is_empty() {
            command.current_dir(cwd);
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
        command.env(key, value);
    }
    for name in AUTH_ENV_VARS {
        command.env_remove(name);
    }
    Ok(command)
}

async fn run_captured(
    program: String,
    args: Vec<String>,
    cwd: Option<String>,
    env: Vec<String>,
) -> io::Result<(i64, bool, String, String)> {
    let mut command = build_command(program, args, cwd, env)?;
    command
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);

    let output = command.output().await?;
    let code = output.status.code().map(i64::from).unwrap_or(-1);
    let stdout = String::from_utf8_lossy(&output.stdout).into_owned();
    let stderr = String::from_utf8_lossy(&output.stderr).into_owned();
    Ok((code, output.status.success(), stdout, stderr))
}

async fn run_inherited(
    program: String,
    args: Vec<String>,
    cwd: Option<String>,
    env: Vec<String>,
) -> io::Result<i64> {
    let mut command = build_command(program, args, cwd, env)?;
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

    #[tokio::test]
    async fn captures_output_and_exit_code() {
        let (code, success, stdout, _stderr) = run_captured(
            "sh".to_string(),
            vec!["-c".to_string(), "printf glyph".to_string()],
            None,
            Vec::new(),
        )
        .await
        .expect("spawn sh");
        assert_eq!(code, 0);
        assert!(success);
        assert_eq!(stdout, "glyph");
    }

    #[tokio::test]
    async fn rejects_malformed_environment_entries() {
        let error = run_captured(
            "sh".to_string(),
            vec!["-c".to_string(), "true".to_string()],
            None,
            vec!["NOT_A_PAIR".to_string()],
        )
        .await
        .expect_err("malformed env must fail");
        assert_eq!(error.kind(), io::ErrorKind::InvalidInput);
    }
}
