use std::io;

use rune::{ContextError, Module};
use regex::Regex;

pub fn module() -> Result<Module, ContextError> {
    let mut m = Module::with_crate_item("glyph", ["util"])?;
    m.function("regex_is_match", regex_is_match).build()?;
    Ok(m)
}

fn regex_is_match(pattern: &str, text: &str) -> io::Result<bool> {
    let regex = Regex::new(pattern)
        .map_err(|error| io::Error::new(io::ErrorKind::InvalidInput, error.to_string()))?;
    Ok(regex.is_match(text))
}
