use std::env;

use rune::{ContextError, Module};

/// Environment variables that carry project or session configuration. `process`
/// removes both the current and legacy prefixes from child environments so
/// launchers and mods cannot read session material or test hooks.
pub const AUTH_ENV_VARS: &[&str] = &[
    "SIGILNEST_MINECRAFT_ACCESS_TOKEN",
    "SIGILNEST_MINECRAFT_UUID",
    "SIGILNEST_MINECRAFT_USERNAME",
    "SIGILNEST_MINECRAFT_XUID",
    "SIGILNEST_MINECRAFT_USER_TYPE",
    "SIGILNEST_MINECRAFT_CLIENT_ID",
    "GLYPH_MINECRAFT_ACCESS_TOKEN",
    "GLYPH_MINECRAFT_UUID",
    "GLYPH_MINECRAFT_USERNAME",
    "GLYPH_MINECRAFT_XUID",
    "GLYPH_MINECRAFT_USER_TYPE",
    "GLYPH_MINECRAFT_CLIENT_ID",
];

const NEW_SESSION_VARS: &[&str] = &[
    "SIGILNEST_MINECRAFT_ACCESS_TOKEN",
    "SIGILNEST_MINECRAFT_UUID",
    "SIGILNEST_MINECRAFT_USERNAME",
    "SIGILNEST_MINECRAFT_XUID",
    "SIGILNEST_MINECRAFT_USER_TYPE",
    "SIGILNEST_MINECRAFT_CLIENT_ID",
];

const LEGACY_SESSION_VARS: &[&str] = &[
    "GLYPH_MINECRAFT_ACCESS_TOKEN",
    "GLYPH_MINECRAFT_UUID",
    "GLYPH_MINECRAFT_USERNAME",
    "GLYPH_MINECRAFT_XUID",
    "GLYPH_MINECRAFT_USER_TYPE",
    "GLYPH_MINECRAFT_CLIENT_ID",
];

pub fn module() -> Result<Module, ContextError> {
    let mut m = Module::with_crate_item("sigilnest", ["auth"])?;
    m.function("session_from_env", session_from_env).build()?;
    Ok(m)
}

/// Returns `(access_token, uuid, username, xuid, user_type, client_id)` when a
/// complete session is present in the environment. Values are never logged.
///
/// If any `SIGILNEST_MINECRAFT_*` variable is present, only that prefix is
/// considered; legacy `GLYPH_MINECRAFT_*` variables are used only when no
/// current-prefix variable exists. Partial credentials from different prefixes
/// are never combined.
fn session_from_env() -> Option<(String, String, String, String, String, String)> {
    let prefix_vars = if any_present(NEW_SESSION_VARS) {
        NEW_SESSION_VARS
    } else if any_present(LEGACY_SESSION_VARS) {
        LEGACY_SESSION_VARS
    } else {
        return None;
    };
    let access_token = non_empty(prefix_vars[0])?;
    let uuid = non_empty(prefix_vars[1])?;
    let username = non_empty(prefix_vars[2])?;
    let xuid = env::var(prefix_vars[3]).unwrap_or_default();
    let user_type = non_empty(prefix_vars[4]).unwrap_or_else(|| "msa".to_string());
    let client_id = env::var(prefix_vars[5]).unwrap_or_default();

    Some((access_token, uuid, username, xuid, user_type, client_id))
}

fn any_present(names: &[&str]) -> bool {
    names.iter().any(|name| env::var_os(name).is_some())
}

fn non_empty(name: &str) -> Option<String> {
    env::var(name).ok().filter(|value| !value.is_empty())
}
