use rune::{ContextError, Module};

pub fn module() -> Result<Module, ContextError> {
    let mut m = Module::with_crate_item("glyph", ["log"])?;
    m.function("debug", |message: String| {
        tracing::debug!(target: "glyph::rune", "{message}");
    })
    .build()?;
    m.function("info", |message: String| {
        tracing::info!(target: "glyph::rune", "{message}");
    })
    .build()?;
    m.function("warn", |message: String| {
        tracing::warn!(target: "glyph::rune", "{message}");
    })
    .build()?;
    m.function("error", |message: String| {
        tracing::error!(target: "glyph::rune", "{message}");
    })
    .build()?;
    // Rune's standard library exposes `println!` but not `eprintln!`.
    m.function("eprintln", |message: String| {
        eprintln!("{message}");
    })
    .build()?;
    Ok(m)
}
