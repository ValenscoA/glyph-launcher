use rune::{ContextError, Module};

pub fn module() -> Result<Module, ContextError> {
    let mut m = Module::with_crate_item("sigilnest", ["log"])?;
    m.function("debug", |message: String| {
        tracing::debug!(target: "sigilnest::rune", "{message}");
    })
    .build()?;
    m.function("info", |message: String| {
        tracing::info!(target: "sigilnest::rune", "{message}");
    })
    .build()?;
    m.function("warn", |message: String| {
        tracing::warn!(target: "sigilnest::rune", "{message}");
    })
    .build()?;
    m.function("error", |message: String| {
        tracing::error!(target: "sigilnest::rune", "{message}");
    })
    .build()?;
    // Rune's standard library exposes `println!` but not `eprintln!`.
    m.function("eprintln", |message: String| {
        eprintln!("{message}");
    })
    .build()?;
    Ok(m)
}
