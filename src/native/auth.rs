use std::env;

use rune::{ContextError, Module};

/// Environment variables that carry session material. `process` removes these
/// from child environments so launchers and mods cannot read them.
pub const AUTH_ENV_VARS: &[&str] = &[
    "GLYPH_MINECRAFT_ACCESS_TOKEN",
    "GLYPH_MINECRAFT_UUID",
    "GLYPH_MINECRAFT_USERNAME",
    "GLYPH_MINECRAFT_XUID",
    "GLYPH_MINECRAFT_USER_TYPE",
    "GLYPH_MINECRAFT_CLIENT_ID",
];

pub fn module() -> Result<Module, ContextError> {
    let mut m = Module::with_crate_item("glyph", ["auth"])?;
    m.function("session_from_env", session_from_env).build()?;
    Ok(m)
}

/// Returns `(access_token, uuid, username, xuid, user_type, client_id)` when a
/// complete session is present in the environment. Values are never logged.
fn session_from_env() -> Option<(String, String, String, String, String, String)> {
    let access_token = non_empty("GLYPH_MINECRAFT_ACCESS_TOKEN")?;
    let uuid = non_empty("GLYPH_MINECRAFT_UUID")?;
    let username = non_empty("GLYPH_MINECRAFT_USERNAME")?;
    let xuid = env::var("GLYPH_MINECRAFT_XUID").unwrap_or_default();
    let user_type = non_empty("GLYPH_MINECRAFT_USER_TYPE").unwrap_or_else(|| "msa".to_string());
    let client_id = env::var("GLYPH_MINECRAFT_CLIENT_ID").unwrap_or_default();

    Some((access_token, uuid, username, xuid, user_type, client_id))
}

fn non_empty(name: &str) -> Option<String> {
    env::var(name).ok().filter(|value| !value.is_empty())
}
