use std::process::ExitCode;

#[tokio::main]
async fn main() -> ExitCode {
    glyph::host::run_cli().await
}
