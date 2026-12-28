use std::io;

use regex::Regex;
use rune::{ContextError, Module};

pub fn module() -> Result<Module, ContextError> {
    let mut m = Module::with_crate_item("sigilnest", ["util"])?;
    m.function("regex_is_match", regex_is_match).build()?;
    Ok(m)
}

fn regex_is_match(pattern: &str, text: &str) -> io::Result<bool> {
    let regex = Regex::new(pattern)
        .map_err(|error| io::Error::new(io::ErrorKind::InvalidInput, error.to_string()))?;
    Ok(regex.is_match(text))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn matches_and_rejects_invalid_patterns() {
        assert!(regex_is_match("^10\\.0", "10.0.19045").unwrap());
        assert!(!regex_is_match("^10\\.0", "11.0.1").unwrap());
        let error = regex_is_match("(", "text").expect_err("invalid regex must fail");
        assert_eq!(error.kind(), io::ErrorKind::InvalidInput);
    }
}
