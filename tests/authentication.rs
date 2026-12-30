mod auth_fixtures;

use std::fs;
use std::path::Path;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use serde_json::{json, Value};

use auth_fixtures::*;

fn auth_env<'a>(env: &'a TestEnv, server: &'a AuthMockServer) -> [(&'a str, &'a str); 2] {
    [
        ("SIGILNEST_AUTH_TEST_BASE_URL", server.base_url()),
        (
            "SIGILNEST_KEYRING_TEST_DIR",
            env.keyring_dir().to_str().expect("keyring dir path"),
        ),
    ]
}

fn assert_status_header(output: &std::process::Output, id: &str, source: &str) {
    assert_success(output, "accounts status");
    let stdout = String::from_utf8_lossy(&output.stdout);
    let lines: Vec<&str> = stdout.lines().collect();
    assert!(
        lines.len() >= 2,
        "accounts status must print application ID lines, got: {stdout}"
    );
    let expected_id = format!("Microsoft application ID: {id}");
    let expected_source = format!("Microsoft application ID source: {source}");
    assert_eq!(lines[0], expected_id, "status stdout: {stdout}");
    assert_eq!(lines[1], expected_source, "status stdout: {stdout}");
}

#[test]
fn bundled_default_zero_config_login_and_status() {
    let env = TestEnv::new("bundled-login");
    let server = AuthMockServer::start();
    let extra = auth_env(&env, &server);

    let login = env.run(&["login"], &extra);
    assert_success(&login, "zero-config login");
    let output = format!(
        "{}\n{}",
        String::from_utf8_lossy(&login.stdout),
        String::from_utf8_lossy(&login.stderr)
    );
    assert!(output.contains("TEST-CODE"), "output: {output}");
    assert!(
        output.contains("Signed in as AuthPlayer"),
        "output: {output}"
    );
    assert!(
        output.contains("Minecraft ownership: verified"),
        "output: {output}"
    );
    assert!(
        output.contains("Active account selected."),
        "output: {output}"
    );
    assert_no_secrets(&output, "login output");

    let device_requests = server.requests_for("/devicecode");
    assert_eq!(device_requests.len(), 1, "device request count");
    assert_eq!(
        device_requests[0].form.get("client_id").map(String::as_str),
        Some(BUNDLED_CLIENT_ID),
        "zero-config login must use bundled client ID"
    );
    assert_eq!(
        device_requests[0].form.get("scope").map(String::as_str),
        Some("XboxLive.signin XboxLive.offline_access")
    );

    let store = env.read_store();
    assert_eq!(store["schema"], 2);
    assert_eq!(store["active"], TEST_UUID);
    let account = &store["accounts"][0];
    assert_eq!(account["account_type"], "microsoft");
    assert_eq!(account["account_id"], TEST_UUID);
    assert_eq!(account["uuid"], TEST_UUID);
    assert_eq!(account["name"], "AuthPlayer");
    assert_eq!(account["client_id"], BUNDLED_CLIENT_ID);
    assert_eq!(account["owned_minecraft"], true);
    assert_eq!(account["needs_reauth"], false);
    assert!(account["minecraft_expires_at"].as_i64().unwrap() > 0);

    let accounts_text = fs::read_to_string(env.data_dir().join("accounts.json")).unwrap();
    assert_no_secrets(&accounts_text, "accounts.json");
    assert!(!accounts_text.contains("refresh_token"));
    assert!(!accounts_text.contains("minecraft_access_token"));

    let session = env
        .read_session("sigilnest", TEST_UUID)
        .expect("stored session");
    let object = session.as_object().expect("session object");
    assert_eq!(
        object.len(),
        3,
        "session payload must be schema 1 only: {session}"
    );
    assert_eq!(session["schema"], 1);
    assert_eq!(session["refresh_token"], "ms-refresh-secret");
    assert_eq!(session["minecraft_access_token"], "mc-access-secret");

    let status = env.run(&["accounts", "status"], &extra);
    assert_status_header(&status, BUNDLED_CLIENT_ID, "bundled");
    let status_text = String::from_utf8_lossy(&status.stdout);
    assert!(
        status_text.contains(&format!("Active account: AuthPlayer ({TEST_UUID})")),
        "status: {status_text}"
    );
    assert!(status_text.contains("Accounts: 1"), "status: {status_text}");
    assert!(
        status_text.contains("Minecraft owned: true"),
        "status: {status_text}"
    );
    assert!(
        status_text.contains("Re-authentication required: false"),
        "status: {status_text}"
    );
    assert!(
        status_text.contains("Offline ready: true"),
        "status: {status_text}"
    );
    assert_no_secrets(&status_text, "accounts status");

    scan_dir_for_secrets(env.data_dir(), "data dir after login");
}

#[test]
fn client_id_precedence_status_and_sources() {
    let env = TestEnv::new("precedence");

    let fresh = env.run(&["accounts", "status"], &[]);
    assert_status_header(&fresh, BUNDLED_CLIENT_ID, "bundled");
    let fresh_text = String::from_utf8_lossy(&fresh.stdout);
    assert!(
        fresh_text.contains("Active account: none"),
        "status: {fresh_text}"
    );
    assert!(fresh_text.contains("Accounts: 0"), "status: {fresh_text}");

    env.write_config(&env.config_toml(Some(TEST_CLIENT_ID)));
    let config_status = env.run(&["accounts", "status"], &[]);
    assert_status_header(&config_status, TEST_CLIENT_ID, "config");

    env.write_config(&format!("microsoft_client_id = \"  {TEST_CLIENT_ID}  \"\n"));
    let trimmed = env.run(&["accounts", "status"], &[]);
    assert_status_header(&trimmed, TEST_CLIENT_ID, "config");

    env.write_config(&env.config_toml(Some(TEST_CLIENT_ID)));
    let env_status = env.run(
        &["accounts", "status"],
        &[("SIGILNEST_MICROSOFT_CLIENT_ID", CUSTOM_CLIENT_ID)],
    );
    assert_status_header(&env_status, CUSTOM_CLIENT_ID, "env");

    let legacy_status = env.run(
        &["accounts", "status"],
        &[("GLYPH_MICROSOFT_CLIENT_ID", CUSTOM_CLIENT_ID)],
    );
    assert_status_header(&legacy_status, CUSTOM_CLIENT_ID, "legacy_env");

    let blank_status = env.run(
        &["accounts", "status"],
        &[
            ("SIGILNEST_MICROSOFT_CLIENT_ID", "   "),
            ("GLYPH_MICROSOFT_CLIENT_ID", CUSTOM_CLIENT_ID),
        ],
    );
    assert_status_header(&blank_status, CUSTOM_CLIENT_ID, "legacy_env");

    let both_status = env.run(
        &["accounts", "status"],
        &[
            ("SIGILNEST_MICROSOFT_CLIENT_ID", TEST_CLIENT_ID),
            ("GLYPH_MICROSOFT_CLIENT_ID", CUSTOM_CLIENT_ID),
        ],
    );
    assert_status_header(&both_status, TEST_CLIENT_ID, "env");

    let padded = format!("  {CUSTOM_CLIENT_ID}  ");
    let env_trimmed = env.run(
        &["accounts", "status"],
        &[("SIGILNEST_MICROSOFT_CLIENT_ID", padded.as_str())],
    );
    assert_status_header(&env_trimmed, CUSTOM_CLIENT_ID, "env");

    let invalid_env = env.run(
        &["accounts", "status"],
        &[("SIGILNEST_MICROSOFT_CLIENT_ID", "not-a-guid")],
    );
    assert_eq!(invalid_env.status.code(), Some(1));
    let invalid_stderr = String::from_utf8_lossy(&invalid_env.stderr);
    let lower = invalid_stderr.to_lowercase();
    assert!(
        lower.contains("client id") || lower.contains("guid"),
        "stderr: {invalid_stderr}"
    );
    assert!(!invalid_stderr.contains("No Microsoft client ID is configured"));
    assert!(!String::from_utf8_lossy(&invalid_env.stdout).contains(BUNDLED_CLIENT_ID));

    env.write_config("microsoft_client_id = \"not-a-guid\"\n");
    let invalid_config = env.run(&["accounts", "status"], &[]);
    assert_eq!(invalid_config.status.code(), Some(1));
}

#[test]
fn client_id_flag_override_and_invalid_overrides_do_not_fall_back() {
    let env = TestEnv::new("flag-override");
    env.write_default_config(Some(TEST_CLIENT_ID));
    let server = AuthMockServer::start_with(MockConfig {
        accept_client_ids: vec![CUSTOM_CLIENT_ID.to_string()],
        ..MockConfig::default()
    });
    let mut extra = auth_env(&env, &server).to_vec();
    extra.push(("SIGILNEST_MICROSOFT_CLIENT_ID", TEST_CLIENT_ID));

    let invalid_flag = env.run(&["login", "--client-id", "not-a-guid"], &extra);
    assert_eq!(invalid_flag.status.code(), Some(1));
    assert!(
        server.requests().is_empty(),
        "invalid flag must not contact auth endpoints"
    );
    assert!(!String::from_utf8_lossy(&invalid_flag.stderr)
        .contains("No Microsoft client ID is configured"));

    let mut bad_env = auth_env(&env, &server).to_vec();
    bad_env.push(("SIGILNEST_MICROSOFT_CLIENT_ID", "not-a-guid"));
    let invalid_env = env.run(&["login"], &bad_env);
    assert_eq!(invalid_env.status.code(), Some(1));
    assert!(
        server.requests().is_empty(),
        "invalid env must not contact auth endpoints"
    );
    assert!(!String::from_utf8_lossy(&invalid_env.stderr)
        .contains("No Microsoft client ID is configured"));

    let login = env.run(&["login", "--client-id", CUSTOM_CLIENT_ID], &extra);
    assert_success(&login, "flag override login");
    assert_output_clean(&login, "flag override login output");
    let device = server.requests_for("/devicecode");
    assert_eq!(device.len(), 1);
    assert_eq!(
        device[0].form.get("client_id").map(String::as_str),
        Some(CUSTOM_CLIENT_ID),
        "flag client ID must win over env and config"
    );
    let store = env.read_store();
    assert_eq!(store["accounts"][0]["client_id"], CUSTOM_CLIENT_ID);
}

#[test]
fn refresh_uses_stored_client_id_and_updates_metadata() {
    let env = TestEnv::new("refresh-meta");
    let server = AuthMockServer::start();
    let mut account = microsoft_account(TEST_UUID, "OldName", TEST_CLIENT_ID);
    account["account_id"] = json!("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");
    account["added_at"] = json!(4242);
    account["skin_url"] = json!("https://example.invalid/existing.png");
    account["skin_variant"] = json!("SLIM");
    env.write_store(&store_value(TEST_UUID, vec![account]));
    env.write_session("sigilnest", TEST_UUID, "ms-refresh-secret", "old-mc-token");
    env.write_default_config(Some(CUSTOM_CLIENT_ID));
    server.configure(|cfg| {
        cfg.profile_id = TEST_UUID.to_string();
        cfg.profile_name = "NewName".to_string();
        cfg.xuid = "999".to_string();
        cfg.skin_mode = SkinMode::None;
    });
    let mut extra = auth_env(&env, &server).to_vec();
    extra.push(("SIGILNEST_MICROSOFT_CLIENT_ID", CUSTOM_CLIENT_ID));

    let refresh = env.run(&["accounts", "refresh", "OldName"], &extra);
    assert_success(&refresh, "forced refresh");
    assert_output_clean(&refresh, "refresh output");
    let token_requests = server.requests_for("/token");
    assert_eq!(token_requests.len(), 1);
    assert_eq!(
        token_requests[0].form.get("grant_type").map(String::as_str),
        Some("refresh_token")
    );
    assert_eq!(
        token_requests[0].form.get("client_id").map(String::as_str),
        Some(TEST_CLIENT_ID),
        "stored originating client_id must win over env/config"
    );
    assert_eq!(
        token_requests[0]
            .form
            .get("refresh_token")
            .map(String::as_str),
        Some("ms-refresh-secret")
    );

    let session = env.read_session("sigilnest", TEST_UUID).unwrap();
    assert_eq!(session["schema"], 1);
    assert_eq!(session["refresh_token"], "ms-refresh-rotated");
    assert!(session["minecraft_access_token"]
        .as_str()
        .unwrap()
        .starts_with("mc-access"));

    let store = env.read_store();
    let updated = &store["accounts"][0];
    assert_eq!(updated["account_type"], "microsoft");
    assert_eq!(updated["account_id"], "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");
    assert_eq!(updated["uuid"], TEST_UUID);
    assert_eq!(updated["name"], "NewName");
    assert_eq!(updated["xuid"], "999");
    assert_eq!(updated["client_id"], TEST_CLIENT_ID);
    assert_eq!(updated["added_at"], 4242);
    assert_eq!(updated["needs_reauth"], false);
    assert_eq!(updated["owned_minecraft"], true);
    assert!(updated["minecraft_expires_at"].as_i64().unwrap() > 0);
    assert_eq!(updated["skin_url"], "https://example.invalid/existing.png");
    assert_eq!(updated["skin_variant"], "SLIM");

    server.configure(|cfg| {
        cfg.skin_mode = SkinMode::Url("https://example.invalid/new-skin.png".to_string());
    });
    let refresh2 = env.run(&["accounts", "refresh", "NewName"], &extra);
    assert_success(&refresh2, "second forced refresh");
    assert_output_clean(&refresh2, "second refresh output");
    let tokens = server.requests_for("/token");
    assert_eq!(tokens.len(), 2);
    assert_eq!(
        tokens[1].form.get("refresh_token").map(String::as_str),
        Some("ms-refresh-rotated")
    );
    let session2 = env.read_session("sigilnest", TEST_UUID).unwrap();
    assert_eq!(session2["refresh_token"], "ms-refresh-rotated-2");
    let store2 = env.read_store();
    assert_eq!(
        store2["accounts"][0]["skin_url"],
        "https://example.invalid/new-skin.png"
    );
    assert_eq!(store2["accounts"][0]["skin_variant"], "CLASSIC");
}

#[test]
fn refresh_without_rotation_keeps_old_refresh_token_and_legacy_client_id_falls_back() {
    let env = TestEnv::new("refresh-legacy");
    let server = AuthMockServer::start_with(MockConfig {
        refresh_mode: RefreshMode::NoRotate,
        ..MockConfig::default()
    });
    env.write_store(&store_value(
        TEST_UUID,
        vec![microsoft_account(TEST_UUID, "LegacyName", "")],
    ));
    env.write_session("sigilnest", TEST_UUID, "ms-refresh-secret", "old-mc");
    env.write_default_config(Some(CUSTOM_CLIENT_ID));
    let extra = auth_env(&env, &server);

    let refresh = env.run(&["accounts", "refresh", "LegacyName"], &extra);
    assert_success(&refresh, "refresh legacy account");
    assert_output_clean(&refresh, "legacy refresh output");
    let tokens = server.requests_for("/token");
    assert_eq!(tokens.len(), 1);
    assert_eq!(
        tokens[0].form.get("client_id").map(String::as_str),
        Some(CUSTOM_CLIENT_ID),
        "empty legacy client_id must fall back to resolved config"
    );
    let session = env.read_session("sigilnest", TEST_UUID).unwrap();
    assert_eq!(
        session["refresh_token"], "ms-refresh-secret",
        "omitted refresh token must keep previous token"
    );
    let store = env.read_store();
    assert_eq!(store["accounts"][0]["client_id"], CUSTOM_CLIENT_ID);
    assert_eq!(store["accounts"][0]["needs_reauth"], false);
}

#[test]
fn invalid_stored_client_id_is_rejected_without_fallback() {
    let env = TestEnv::new("refresh-invalid-client");
    let server = AuthMockServer::start();
    env.write_store(&store_value(
        TEST_UUID,
        vec![microsoft_account(TEST_UUID, "BadClient", "not-a-guid")],
    ));
    env.write_session("sigilnest", TEST_UUID, "ms-refresh-secret", "old-mc");
    env.write_default_config(Some(CUSTOM_CLIENT_ID));
    let extra = auth_env(&env, &server);

    let refresh = env.run(&["accounts", "refresh", "BadClient"], &extra);
    assert_eq!(refresh.status.code(), Some(1));
    assert_eq!(
        server.refresh_calls(),
        0,
        "invalid stored client_id must not trigger a token exchange"
    );
    let stderr = String::from_utf8_lossy(&refresh.stderr);
    let lower = stderr.to_lowercase();
    assert!(
        lower.contains("client id") || lower.contains("guid") || lower.contains("client_id"),
        "stderr: {stderr}"
    );
    assert_output_clean(&refresh, "invalid stored client id output");
}

#[test]
fn downstream_failure_preserves_rotated_token_and_retry_succeeds() {
    let env = TestEnv::new("refresh-downstream");
    let server = AuthMockServer::start_with(MockConfig {
        entitlements_status: 503,
        ..MockConfig::default()
    });
    env.write_store(&store_value(
        TEST_UUID,
        vec![microsoft_account(TEST_UUID, "OldName", TEST_CLIENT_ID)],
    ));
    env.write_session("sigilnest", TEST_UUID, "ms-refresh-secret", "old-mc");
    env.write_default_config(None);
    let extra = auth_env(&env, &server);

    let failed = env.run(&["accounts", "refresh", "OldName"], &extra);
    assert_eq!(
        failed.status.code(),
        Some(1),
        "downstream failure must fail"
    );
    assert_output_clean(&failed, "downstream failure output");
    assert!(
        server.xbox_calls() > 0,
        "downstream chain should be attempted"
    );

    let session = env
        .read_session("sigilnest", TEST_UUID)
        .expect("rotated session must persist");
    assert_eq!(
        session["refresh_token"], "ms-refresh-rotated",
        "rotated token must be persisted before downstream calls"
    );
    assert_eq!(
        session["minecraft_access_token"], "",
        "early rotated persist clears access token"
    );
    let store = env.read_store();
    assert_eq!(store["accounts"][0]["name"], "OldName");
    assert_eq!(
        store["accounts"][0]["needs_reauth"], false,
        "downstream failure must not mark reauth"
    );
    assert_eq!(store["accounts"][0]["minecraft_expires_at"], 0);
    assert!(
        !env.data_dir()
            .join("accounts/.locks")
            .join(format!("{TEST_UUID}.lock"))
            .exists(),
        "refresh lock must be released after downstream failure"
    );

    server.configure(|cfg| cfg.entitlements_status = 200);
    let retry = env.run(&["accounts", "refresh", "OldName"], &extra);
    assert_success(&retry, "retry after downstream recovery");
    assert_output_clean(&retry, "retry output");
    let tokens = server.requests_for("/token");
    assert_eq!(tokens.len(), 2);
    assert_eq!(
        tokens[1].form.get("refresh_token").map(String::as_str),
        Some("ms-refresh-rotated")
    );
    let final_session = env.read_session("sigilnest", TEST_UUID).unwrap();
    assert_eq!(final_session["refresh_token"], "ms-refresh-rotated-2");
    let final_store = env.read_store();
    assert_eq!(final_store["accounts"][0]["name"], "AuthPlayer");
    assert_eq!(final_store["accounts"][0]["needs_reauth"], false);
    assert!(
        final_store["accounts"][0]["minecraft_expires_at"]
            .as_i64()
            .unwrap()
            > 0
    );
}

#[test]
fn refresh_reauth_vs_temporary_failure_classification() {
    let env = TestEnv::new("refresh-invalid-grant");
    let server = AuthMockServer::start_with(MockConfig {
        refresh_mode: RefreshMode::InvalidGrant,
        ..MockConfig::default()
    });
    env.write_store(&store_value(
        TEST_UUID,
        vec![microsoft_account(TEST_UUID, "AuthPlayer", TEST_CLIENT_ID)],
    ));
    env.write_session("sigilnest", TEST_UUID, "ms-refresh-secret", "old-mc");
    env.write_default_config(None);
    let extra = auth_env(&env, &server);

    let failed = env.run(&["accounts", "refresh", "AuthPlayer"], &extra);
    assert_eq!(failed.status.code(), Some(1));
    let stderr = String::from_utf8_lossy(&failed.stderr);
    assert!(
        stderr.contains("expired or revoked") || stderr.contains("sign in again"),
        "stderr: {stderr}"
    );
    assert_output_clean(&failed, "invalid_grant output");
    let store = env.read_store();
    assert_eq!(store["accounts"][0]["needs_reauth"], true);
    assert_eq!(store["accounts"][0]["minecraft_expires_at"], 0);
    let session = env.read_session("sigilnest", TEST_UUID).unwrap();
    assert_eq!(session["refresh_token"], "ms-refresh-secret");

    let status = env.run(&["accounts", "status"], &extra);
    assert_success(&status, "status after invalid_grant");
    let status_text = String::from_utf8_lossy(&status.stdout);
    assert!(
        status_text.contains("Re-authentication required: true"),
        "status: {status_text}"
    );
    assert!(
        status_text.contains("Offline ready: false"),
        "status: {status_text}"
    );

    for mode in [
        RefreshMode::InvalidClient,
        RefreshMode::Http500,
        RefreshMode::Close,
        RefreshMode::Malformed,
    ] {
        let env = TestEnv::new("refresh-temp");
        let server = AuthMockServer::start_with(MockConfig {
            refresh_mode: mode.clone(),
            ..MockConfig::default()
        });
        env.write_store(&store_value(
            TEST_UUID,
            vec![microsoft_account(TEST_UUID, "AuthPlayer", TEST_CLIENT_ID)],
        ));
        env.write_session("sigilnest", TEST_UUID, "ms-refresh-secret", "old-mc");
        env.write_default_config(None);
        let extra = auth_env(&env, &server);

        let failed = env.run(&["accounts", "refresh", "AuthPlayer"], &extra);
        assert_eq!(failed.status.code(), Some(1), "mode {mode:?} should fail");
        assert_output_clean(&failed, &format!("mode {mode:?} output"));
        let store = env.read_store();
        assert_eq!(
            store["accounts"][0]["needs_reauth"], false,
            "mode {mode:?} must not mark reauth"
        );
        assert_eq!(store["accounts"][0]["minecraft_expires_at"], 0);
        let session = env.read_session("sigilnest", TEST_UUID).unwrap();
        assert_eq!(
            session["refresh_token"], "ms-refresh-secret",
            "mode {mode:?} must not rotate session"
        );
    }
}

#[test]
fn refresh_profile_mismatch_does_not_overwrite_account() {
    let env = TestEnv::new("refresh-mismatch");
    let server = AuthMockServer::start_with(MockConfig {
        refresh_mode: RefreshMode::NoRotate,
        profile_id: TEST_UUID_B.to_string(),
        profile_name: "Other".to_string(),
        ..MockConfig::default()
    });
    let mut account = microsoft_account(TEST_UUID, "AuthPlayer", TEST_CLIENT_ID);
    account["added_at"] = json!(77);
    env.write_store(&store_value(TEST_UUID, vec![account]));
    env.write_session("sigilnest", TEST_UUID, "ms-refresh-secret", "old-mc");
    env.write_default_config(None);
    let extra = auth_env(&env, &server);

    let failed = env.run(&["accounts", "refresh", "AuthPlayer"], &extra);
    assert_eq!(failed.status.code(), Some(1));
    let stderr = String::from_utf8_lossy(&failed.stderr);
    assert!(
        stderr.to_lowercase().contains("profile"),
        "stderr: {stderr}"
    );
    assert_output_clean(&failed, "profile mismatch output");
    let store = env.read_store();
    assert_eq!(store["accounts"][0]["name"], "AuthPlayer");
    assert_eq!(store["accounts"][0]["uuid"], TEST_UUID);
    assert!(
        !env.data_dir()
            .join("accounts/.locks")
            .join(format!("{TEST_UUID}.lock"))
            .exists(),
        "refresh lock must be released after profile mismatch"
    );
    assert_eq!(store["accounts"][0]["added_at"], 77);
    assert_eq!(store["accounts"][0]["needs_reauth"], false);
    let session = env.read_session("sigilnest", TEST_UUID).unwrap();
    assert_eq!(session["refresh_token"], "ms-refresh-secret");
    assert_eq!(session["minecraft_access_token"], "old-mc");
}

#[test]
fn device_flow_pending_slow_down_then_success() {
    let env = TestEnv::new("device-slow");
    let server = AuthMockServer::start_with(MockConfig {
        poll_script: vec![PollStep::Pending, PollStep::SlowDown, PollStep::Success],
        ..MockConfig::default()
    });
    let extra = auth_env(&env, &server);

    let started = Instant::now();
    let login = env.run(&["login"], &extra);
    let elapsed = started.elapsed();
    assert_success(&login, "device slow_down login");
    assert_eq_polls(&server, 3);
    assert!(
        elapsed >= Duration::from_secs(6),
        "slow_down must increase polling interval (elapsed {elapsed:?})"
    );
    let output = format!(
        "{}\n{}",
        String::from_utf8_lossy(&login.stdout),
        String::from_utf8_lossy(&login.stderr)
    );
    assert!(output.contains("TEST-CODE"), "output: {output}");
    assert_output_clean(&login, "device slow_down output");
    assert_eq!(env.read_store()["accounts"][0]["name"], "AuthPlayer");
}

fn assert_eq_polls(server: &AuthMockServer, expected: usize) {
    assert_eq!(server.device_polls(), expected, "device poll count");
}

#[test]
fn device_flow_failures_do_not_persist_account() {
    let cases: Vec<(&str, MockConfig, &str)> = vec![
        (
            "decline",
            MockConfig {
                poll_script: vec![PollStep::Decline],
                ..MockConfig::default()
            },
            "declined",
        ),
        (
            "expired",
            MockConfig {
                device_expires_in: 1,
                poll_script: vec![PollStep::Success],
                ..MockConfig::default()
            },
            "expired",
        ),
        (
            "malformed",
            MockConfig {
                poll_script: vec![PollStep::Malformed],
                ..MockConfig::default()
            },
            "invalid json",
        ),
        (
            "service",
            MockConfig {
                poll_script: vec![PollStep::Http500],
                ..MockConfig::default()
            },
            "temporarily unavailable",
        ),
    ];
    for (label, config, expected) in cases {
        let env = TestEnv::new(&format!("device-{label}"));
        let server = AuthMockServer::start_with(config);
        let extra = auth_env(&env, &server);
        let login = env.run(&["login"], &extra);
        assert_eq!(
            login.status.code(),
            Some(1),
            "case {label} should fail: {}",
            String::from_utf8_lossy(&login.stdout)
        );
        let stderr = String::from_utf8_lossy(&login.stderr).to_lowercase();
        assert!(
            stderr.contains(expected) || stderr.contains("failed"),
            "case {label} stderr: {stderr}"
        );
        assert_output_clean(&login, &format!("device {label} output"));
        assert!(
            !env.data_dir().join("accounts.json").exists(),
            "case {label} must not save accounts.json"
        );
        assert!(
            env.keyring_files().is_empty(),
            "case {label} must not save credentials"
        );
        if label == "expired" {
            assert_eq!(
                server.device_polls(),
                0,
                "expired device code must not poll token endpoint"
            );
        }
    }
}

#[test]
fn device_response_validation_rejects_bad_payloads() {
    let cases: Vec<(&str, String, &str)> = vec![
        (
            "bad-uri",
            json!({
                "device_code": "test-device-code-secret",
                "user_code": "TEST-CODE",
                "verification_uri": "file:///etc/passwd",
                "expires_in": 60,
                "interval": 1
            })
            .to_string(),
            "verification",
        ),
        (
            "control",
            json!({
                "device_code": "test-device-code-secret",
                "user_code": "TEST-CODE",
                "verification_uri": "https://example.invalid/device\n",
                "expires_in": 60,
                "interval": 1
            })
            .to_string(),
            "control",
        ),
        (
            "missing",
            json!({"device_code": "test-device-code-secret"}).to_string(),
            "missing",
        ),
        (
            "expiry",
            json!({
                "device_code": "test-device-code-secret",
                "user_code": "TEST-CODE",
                "verification_uri": "https://example.invalid/device",
                "expires_in": 0,
                "interval": 1
            })
            .to_string(),
            "expiry",
        ),
        (
            "expiry-high",
            json!({
                "device_code": "test-device-code-secret",
                "user_code": "TEST-CODE",
                "verification_uri": "https://example.invalid/device",
                "expires_in": 86401,
                "interval": 1
            })
            .to_string(),
            "expiry",
        ),
        (
            "oversized-device",
            json!({
                "device_code": "d".repeat(4097),
                "user_code": "TEST-CODE",
                "verification_uri": "https://example.invalid/device",
                "expires_in": 60,
                "interval": 1
            })
            .to_string(),
            "oversized",
        ),
        (
            "oversized-user",
            json!({
                "device_code": "test-device-code-secret",
                "user_code": "C".repeat(129),
                "verification_uri": "https://example.invalid/device",
                "expires_in": 60,
                "interval": 1
            })
            .to_string(),
            "oversized",
        ),
        (
            "oversized-uri",
            json!({
                "device_code": "test-device-code-secret",
                "user_code": "TEST-CODE",
                "verification_uri": format!("https://example.invalid/{}", "a".repeat(2050)),
                "expires_in": 60,
                "interval": 1
            })
            .to_string(),
            "oversized",
        ),
        (
            "malformed",
            "not-json mock-response-body-secret".to_string(),
            "invalid json",
        ),
    ];
    for (label, body, expected) in cases {
        let env = TestEnv::new(&format!("device-validate-{label}"));
        let server = AuthMockServer::start_with(MockConfig {
            device_raw_body: Some(body),
            ..MockConfig::default()
        });
        let extra = auth_env(&env, &server);
        let login = env.run(&["login"], &extra);
        assert_eq!(login.status.code(), Some(1), "case {label} should fail");
        let stderr = String::from_utf8_lossy(&login.stderr).to_lowercase();
        assert!(
            stderr.contains(expected) || stderr.contains("invalid"),
            "case {label} stderr: {stderr}"
        );
        assert_output_clean(&login, &format!("device validation {label}"));
        assert!(
            server.requests_for("/token").is_empty(),
            "case {label} must not poll token endpoint"
        );
        assert!(!env.data_dir().join("accounts.json").exists());
    }

    let env = TestEnv::new("device-500");
    let server = AuthMockServer::start_with(MockConfig {
        device_status: 503,
        ..MockConfig::default()
    });
    let extra = auth_env(&env, &server);
    let login = env.run(&["login"], &extra);
    assert_eq!(login.status.code(), Some(1));
    assert_output_clean(&login, "device 500 output");
    assert!(server.requests_for("/token").is_empty());
}

#[test]
fn refresh_lock_busy_stale_and_two_process_single_exchange() {
    let env = TestEnv::new("lock-busy");
    let server = AuthMockServer::start();
    env.write_store(&store_value(
        TEST_UUID,
        vec![microsoft_account(TEST_UUID, "AuthPlayer", TEST_CLIENT_ID)],
    ));
    env.write_session("sigilnest", TEST_UUID, "ms-refresh-secret", "old-mc");
    env.write_default_config(None);
    let extra = auth_env(&env, &server);
    let lock_dir = env
        .data_dir()
        .join("accounts/.locks")
        .join(format!("{TEST_UUID}.lock"));
    fs::create_dir_all(&lock_dir).unwrap();

    let busy = wait_child(
        env.spawn(&["accounts", "refresh", "AuthPlayer"], &extra),
        Duration::from_secs(15),
        "busy lock refresh",
    );
    assert_eq!(
        busy.status.code(),
        Some(1),
        "fresh lock must reject concurrent refresh"
    );
    assert_eq!(server.refresh_calls(), 0);
    assert_output_clean(&busy, "busy lock output");
    let session = env.read_session("sigilnest", TEST_UUID).unwrap();
    assert_eq!(session["refresh_token"], "ms-refresh-secret");
    fs::remove_dir_all(&lock_dir).unwrap();

    #[cfg(unix)]
    {
        use std::fs::FileTimes;
        fs::create_dir_all(&lock_dir).unwrap();
        let file = fs::File::open(&lock_dir).unwrap();
        let old = SystemTime::now() - Duration::from_secs(3600);
        file.set_times(FileTimes::new().set_modified(old)).unwrap();
        let stale = wait_child(
            env.spawn(&["accounts", "refresh", "AuthPlayer"], &extra),
            Duration::from_secs(15),
            "stale lock refresh",
        );
        assert_success(&stale, "stale lock recovery");
        assert_eq!(server.refresh_calls(), 1);
        assert!(!lock_dir.exists(), "lock directory should be released");
        assert_output_clean(&stale, "stale lock output");
    }

    let env2 = TestEnv::new("lock-concurrent");
    let server2 = AuthMockServer::start_with(MockConfig {
        refresh_delay_ms: 800,
        ..MockConfig::default()
    });
    env2.write_minimal_fixture_with_config(None);
    env2.write_store(&store_value(
        TEST_UUID,
        vec![microsoft_account(TEST_UUID, "AuthPlayer", TEST_CLIENT_ID)],
    ));
    env2.write_session("sigilnest", TEST_UUID, "ms-refresh-secret", "old-mc");
    let extra2 = auth_env(&env2, &server2);

    let first = env2.spawn(&["launch", "fixture"], &extra2);
    assert!(
        server2.wait_for_refresh_started(Duration::from_secs(10)),
        "first process did not start refresh"
    );
    let second = env2.spawn(&["launch", "fixture"], &extra2);
    let first_out = wait_child(first, Duration::from_secs(30), "first concurrent launch");
    let second_out = wait_child(second, Duration::from_secs(30), "second concurrent launch");
    assert_success(&first_out, "first concurrent launch");
    assert_eq!(
        server2.refresh_calls(),
        1,
        "only one refresh exchange may occur"
    );
    assert_eq!(server2.max_concurrent_refresh(), 1);
    assert_output_clean(&first_out, "first launch output");
    assert_output_clean(&second_out, "second launch output");
    assert!(
        String::from_utf8_lossy(&first_out.stdout).contains("Minecraft process exited with code 0")
    );
    if second_out.status.success() {
        assert!(String::from_utf8_lossy(&second_out.stdout)
            .contains("Minecraft process exited with code 0"));
    } else {
        let second_err = String::from_utf8_lossy(&second_out.stderr).to_lowercase();
        assert!(
            second_err.contains("refreshed by another")
                || second_err.contains("being refreshed")
                || second_err.contains("refresh lock")
                || second_err.contains("retry"),
            "second process must either use the cached token or fail with a clear busy error: {second_err}"
        );
    }
    let store = env2.read_store();
    assert!(
        store["accounts"][0]["minecraft_expires_at"]
            .as_i64()
            .unwrap()
            > 0
    );
    assert_eq!(store["accounts"][0]["needs_reauth"], false);
    assert!(!env2
        .data_dir()
        .join("accounts/.locks")
        .join(format!("{TEST_UUID}.lock"))
        .exists());
}

#[test]
fn schema_migration_mixed_accounts_legacy_keyring_and_logout() {
    let env = TestEnv::new("migration");
    let server = AuthMockServer::start();
    let legacy = json!({
        "schema": 1,
        "active": TEST_UUID,
        "accounts": [
            {
                "uuid": TEST_UUID,
                "name": "LegacyMS",
                "xuid": "1111",
                "user_type": "msa",
                "client_id": "",
                "minecraft_expires_at": 0,
                "owned_minecraft": true,
                "needs_reauth": false,
                "added_at": 11
            },
            {
                "account_type": "offline",
                "account_id": OFFLINE_STEVE_UUID,
                "uuid": OFFLINE_STEVE_UUID,
                "name": "Steve",
                "client_id": "",
                "owned_minecraft": false,
                "added_at": 12
            }
        ]
    });
    fs::write(
        env.data_dir().join("accounts.json"),
        serde_json::to_vec(&legacy).unwrap(),
    )
    .unwrap();
    env.write_session(
        "glyph-launcher",
        TEST_UUID,
        "ms-refresh-secret",
        "legacy-mc-token",
    );

    let list = env.run(&["accounts", "list"], &[]);
    assert_success(&list, "list legacy store");
    let list_text = String::from_utf8_lossy(&list.stdout);
    assert!(list_text.contains("LegacyMS"), "list: {list_text}");
    assert!(list_text.contains("Steve"), "list: {list_text}");
    assert_output_clean(&list, "list output");

    let select = env.run(&["accounts", "select", "Steve"], &[]);
    assert_success(&select, "select offline in legacy store");
    let store = env.read_store();
    assert_eq!(store["schema"], 2);
    assert_eq!(store["active"], OFFLINE_STEVE_UUID);
    let accounts = store["accounts"].as_array().unwrap();
    assert_eq!(accounts.len(), 2);
    let microsoft = accounts
        .iter()
        .find(|item| item["name"] == "LegacyMS")
        .unwrap();
    assert_eq!(microsoft["account_type"], "microsoft");
    assert_eq!(microsoft["account_id"], TEST_UUID);
    assert_eq!(microsoft["client_id"], "");
    assert_eq!(microsoft["added_at"], 11);
    assert_eq!(microsoft["owned_minecraft"], true);
    let offline = accounts
        .iter()
        .find(|item| item["name"] == "Steve")
        .unwrap();
    assert_eq!(offline["account_type"], "offline");
    assert_eq!(offline["account_id"], OFFLINE_STEVE_UUID);
    assert_eq!(offline["uuid"], OFFLINE_STEVE_UUID);
    assert_eq!(offline["client_id"], "");

    let select_ms = env.run(&["accounts", "select", "LegacyMS"], &[]);
    assert_success(&select_ms, "select microsoft account");
    let extra = auth_env(&env, &server);
    let refresh = env.run(&["accounts", "refresh", "LegacyMS"], &extra);
    assert_success(&refresh, "refresh legacy keyring account");
    assert_output_clean(&refresh, "legacy migration refresh");
    assert!(
        !env.session_path("glyph-launcher", TEST_UUID).exists(),
        "legacy keyring entry must be removed after migration"
    );
    let migrated = env
        .read_session("sigilnest", TEST_UUID)
        .expect("migrated session");
    assert_eq!(migrated["refresh_token"], "ms-refresh-rotated");

    let logout_ms = env.run(&["logout", TEST_UUID], &extra);
    assert_success(&logout_ms, "logout microsoft account");
    let after_logout = env.read_store();
    assert_eq!(after_logout["accounts"].as_array().unwrap().len(), 1);
    assert_eq!(after_logout["active"], OFFLINE_STEVE_UUID);
    assert_eq!(env.keyring_files().len(), 0);

    let remove = env.run(&["accounts", "remove", "Steve"], &[]);
    assert_success(&remove, "remove offline account");
    let empty = env.read_store();
    assert_eq!(empty["accounts"].as_array().unwrap().len(), 0);
    assert_eq!(empty["active"], "");
    assert_eq!(env.keyring_files().len(), 0);
}

#[test]
fn keyring_failure_leaves_no_persisted_account_or_update() {
    let env = TestEnv::new("keyring-fail-login");
    let server = AuthMockServer::start();
    let blocker = env.temp.path().join("keyring-blocker");
    fs::write(&blocker, b"not-a-directory").unwrap();
    let blocker_str = blocker.to_string_lossy().into_owned();
    let extra = [
        ("SIGILNEST_AUTH_TEST_BASE_URL", server.base_url()),
        ("SIGILNEST_KEYRING_TEST_DIR", blocker_str.as_str()),
    ];
    let login = env.run(&["login"], &extra);
    assert_eq!(
        login.status.code(),
        Some(1),
        "keyring write failure must fail login"
    );
    assert!(
        !env.data_dir().join("accounts.json").exists(),
        "failed keyring write must not persist account"
    );
    assert_eq!(fs::read(&blocker).unwrap(), b"not-a-directory");
    assert_output_clean(&login, "keyring failure login");

    let env2 = TestEnv::new("keyring-fail-refresh");
    let server2 = AuthMockServer::start();
    env2.write_store(&store_value(
        TEST_UUID,
        vec![microsoft_account(TEST_UUID, "AuthPlayer", TEST_CLIENT_ID)],
    ));
    let blocker2 = env2.temp.path().join("keyring-blocker");
    fs::write(&blocker2, b"not-a-directory").unwrap();
    let blocker2_str = blocker2.to_string_lossy().into_owned();
    let extra2 = [
        ("SIGILNEST_AUTH_TEST_BASE_URL", server2.base_url()),
        ("SIGILNEST_KEYRING_TEST_DIR", blocker2_str.as_str()),
    ];
    let refresh = env2.run(&["accounts", "refresh", "AuthPlayer"], &extra2);
    assert_eq!(refresh.status.code(), Some(1));
    assert_eq!(server2.refresh_calls(), 0);
    let store = env2.read_store();
    assert_eq!(store["accounts"][0]["name"], "AuthPlayer");
    assert_eq!(store["accounts"][0]["minecraft_expires_at"], 0);
    assert_eq!(store["accounts"][0]["needs_reauth"], false);
    assert_output_clean(&refresh, "keyring failure refresh");
}

#[test]
fn portable_keyring_service_uses_sha256_of_portable_root() {
    let env = TestEnv::new("portable-keyring");
    let server = AuthMockServer::start();
    let portable_root = env.temp.path().join("Portable App");
    fs::create_dir_all(&portable_root).unwrap();
    let binary_name = if cfg!(windows) {
        "sigilnest.exe"
    } else {
        "sigilnest"
    };
    let portable_bin = portable_root.join(binary_name);
    fs::copy(env!("CARGO_BIN_EXE_sigilnest"), &portable_bin).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mut permissions = fs::metadata(&portable_bin).unwrap().permissions();
        permissions.set_mode(0o755);
        fs::set_permissions(&portable_bin, permissions).unwrap();
    }
    fs::write(
        portable_root.join("portable.marker"),
        "sigilnest-portable-v1\n",
    )
    .unwrap();
    let portable_data = portable_root.join("data");
    fs::create_dir_all(&portable_data).unwrap();
    fs::write(
        portable_data.join("accounts.json"),
        serde_json::to_vec(&store_value(
            TEST_UUID,
            vec![microsoft_account(TEST_UUID, "AuthPlayer", TEST_CLIENT_ID)],
        ))
        .unwrap(),
    )
    .unwrap();
    let service = portable_keyring_service(&portable_root);
    let session_path = keyring_file(env.keyring_dir(), &service, &format!("account:{TEST_UUID}"));
    fs::write(
        &session_path,
        serde_json::to_vec(&json!({
            "schema": 1,
            "refresh_token": "ms-refresh-secret",
            "minecraft_access_token": "old-mc"
        }))
        .unwrap(),
    )
    .unwrap();
    let extra = [
        ("SIGILNEST_AUTH_TEST_BASE_URL", server.base_url()),
        (
            "SIGILNEST_KEYRING_TEST_DIR",
            env.keyring_dir().to_str().unwrap(),
        ),
    ];

    let refresh = run_binary(
        &portable_bin,
        Path::new(env!("CARGO_MANIFEST_DIR")),
        &["--portable", "accounts", "refresh", "AuthPlayer"],
        &extra,
    );
    assert_success(&refresh, "portable refresh");
    assert_output_clean(&refresh, "portable refresh output");
    assert_eq!(server.refresh_calls(), 1);
    let session: Value = serde_json::from_str(&fs::read_to_string(&session_path).unwrap()).unwrap();
    assert_eq!(session["refresh_token"], "ms-refresh-rotated");
    let store: Value =
        serde_json::from_str(&fs::read_to_string(portable_data.join("accounts.json")).unwrap())
            .unwrap();
    assert_eq!(store["accounts"][0]["name"], "AuthPlayer");
    assert!(
        !env.session_path("sigilnest", TEST_UUID).exists(),
        "portable mode must not use the non-portable keyring service"
    );
}

#[test]
fn reauthenticate_requires_uuid_match_and_clears_needs_reauth() {
    let env = TestEnv::new("reauth");
    let server = AuthMockServer::start();
    let mut account_a = microsoft_account(TEST_UUID, "Primary", TEST_CLIENT_ID);
    account_a["added_at"] = json!(111);
    let mut account_b = microsoft_account(TEST_UUID_B, "NeedsAgain", CUSTOM_CLIENT_ID);
    account_b["needs_reauth"] = json!(true);
    account_b["minecraft_expires_at"] = json!(0);
    account_b["added_at"] = json!(222);
    env.write_store(&store_value(TEST_UUID, vec![account_a, account_b]));
    let extra = auth_env(&env, &server);
    server.configure(|cfg| {
        cfg.profile_id = TEST_UUID_B.to_string();
        cfg.profile_name = "RenamedB".to_string();
    });

    let reauth = env.run(&["accounts", "reauthenticate", "NeedsAgain"], &extra);
    assert_success(&reauth, "reauthenticate matching uuid");
    assert_output_clean(&reauth, "reauth output");
    let device = server.requests_for("/devicecode");
    assert_eq!(device.len(), 1);
    assert_eq!(
        device[0].form.get("client_id").map(String::as_str),
        Some(CUSTOM_CLIENT_ID),
        "reauth must use stored account client_id"
    );
    let store = env.read_store();
    assert_eq!(
        store["active"], TEST_UUID,
        "reauth must not change active account"
    );
    let accounts = store["accounts"].as_array().unwrap();
    let b = accounts
        .iter()
        .find(|item| item["uuid"] == TEST_UUID_B)
        .unwrap();
    assert_eq!(b["name"], "RenamedB");
    assert_eq!(b["needs_reauth"], false);
    assert_eq!(b["client_id"], CUSTOM_CLIENT_ID);
    assert_eq!(b["added_at"], 222);
    assert!(b["minecraft_expires_at"].as_i64().unwrap() > 0);
    let session_b = env
        .read_session("sigilnest", TEST_UUID_B)
        .expect("reauth session saved");
    assert_eq!(session_b["refresh_token"], "ms-refresh-secret");

    let mut account_c = microsoft_account(TEST_UUID_C, "Mismatch", TEST_CLIENT_ID);
    account_c["needs_reauth"] = json!(true);
    account_c["added_at"] = json!(333);
    let mut store = env.read_store();
    let mut accounts = store["accounts"].as_array().unwrap().clone();
    accounts.push(account_c);
    store["accounts"] = json!(accounts);
    env.write_store(&store);
    let mismatch = env.run(&["accounts", "reauthenticate", "Mismatch"], &extra);
    assert_eq!(mismatch.status.code(), Some(1), "uuid mismatch must fail");
    assert_output_clean(&mismatch, "reauth mismatch output");
    let after = env.read_store();
    let c = after["accounts"]
        .as_array()
        .unwrap()
        .iter()
        .find(|item| item["uuid"] == TEST_UUID_C)
        .unwrap();
    assert_eq!(c["name"], "Mismatch");
    assert_eq!(c["needs_reauth"], true);
    assert_eq!(c["added_at"], 333);
    assert!(
        !env.session_path("sigilnest", TEST_UUID_C).exists(),
        "mismatch must not save a session"
    );
}

#[test]
fn gui_dispatch_auth_actions_state_and_config_reset() {
    let env = TestEnv::new("gui-auth");
    let server = AuthMockServer::start();
    let extra = auth_env(&env, &server);
    let mut needs = microsoft_account(TEST_UUID, "NeedsAgain", TEST_CLIENT_ID);
    needs["needs_reauth"] = json!(true);
    let mut fresh = microsoft_account(TEST_UUID_B, "RefreshMe", TEST_CLIENT_ID);
    fresh["minecraft_expires_at"] = json!(0);
    env.write_store(&store_value(TEST_UUID, vec![needs, fresh]));
    env.write_session("sigilnest", TEST_UUID_B, "ms-refresh-secret", "old-mc");
    env.write_default_config(Some(CUSTOM_CLIENT_ID));

    let state = env.run(
        &["gui-dispatch", &json!({"action": "state"}).to_string()],
        &extra,
    );
    assert_success(&state, "gui state");
    assert_output_clean(&state, "gui state output");
    let value: Value = serde_json::from_slice(&state.stdout).unwrap();
    assert_eq!(value["ok"], true);
    let account_state = &value["state"]["account"];
    assert_eq!(account_state["needs_reauth"], true);
    let summaries = account_state["accounts"].as_array().unwrap();
    assert_eq!(summaries.len(), 2);
    let needs_summary = summaries
        .iter()
        .find(|item| item["uuid"] == TEST_UUID)
        .unwrap();
    assert_eq!(needs_summary["needs_reauth"], true);
    let fresh_summary = summaries
        .iter()
        .find(|item| item["uuid"] == TEST_UUID_B)
        .unwrap();
    assert_eq!(fresh_summary["needs_reauth"], false);
    assert_eq!(
        value["state"]["config"]["microsoft_client_id"],
        CUSTOM_CLIENT_ID
    );

    let reset = env.run(
        &[
            "gui-dispatch",
            &json!({"action": "config_update", "config": {"microsoft_client_id": ""}}).to_string(),
        ],
        &extra,
    );
    assert_success(&reset, "gui config reset");
    let reset_value: Value = serde_json::from_slice(&reset.stdout).unwrap();
    assert_eq!(reset_value["state"]["config"]["microsoft_client_id"], "");
    let config_text = fs::read_to_string(env.data_dir().join("config.toml")).unwrap();
    assert!(
        !config_text.contains(CUSTOM_CLIENT_ID),
        "config still contains custom client ID: {config_text}"
    );

    server.configure(|cfg| {
        cfg.profile_id = TEST_UUID_B.to_string();
        cfg.profile_name = "Refreshed".to_string();
    });
    let refresh = env.run(
        &[
            "gui-dispatch",
            &json!({"action": "account_refresh", "selector": TEST_UUID_B}).to_string(),
        ],
        &extra,
    );
    assert_success(&refresh, "gui account_refresh");
    assert_output_clean(&refresh, "gui refresh output");
    let refresh_value: Value = serde_json::from_slice(&refresh.stdout).unwrap();
    assert_eq!(refresh_value["ok"], true);
    let refreshed = refresh_value["state"]["account"]["accounts"]
        .as_array()
        .unwrap()
        .iter()
        .find(|item| item["uuid"] == TEST_UUID_B)
        .unwrap();
    assert_eq!(refreshed["name"], "Refreshed");
    assert_eq!(refreshed["needs_reauth"], false);
    assert_eq!(server.refresh_calls(), 1);

    server.configure(|cfg| {
        cfg.profile_id = TEST_UUID.to_string();
        cfg.profile_name = "Reauthed".to_string();
    });
    let reauth = env.run(
        &[
            "gui-dispatch",
            &json!({"action": "account_reauthenticate", "selector": TEST_UUID}).to_string(),
        ],
        &extra,
    );
    assert_success(&reauth, "gui account_reauthenticate");
    assert_output_clean(&reauth, "gui reauth output");
    let reauth_value: Value = serde_json::from_slice(&reauth.stdout).unwrap();
    assert_eq!(reauth_value["ok"], true);
    let reauthed = reauth_value["state"]["account"]["accounts"]
        .as_array()
        .unwrap()
        .iter()
        .find(|item| item["uuid"] == TEST_UUID)
        .unwrap();
    assert_eq!(reauthed["name"], "Reauthed");
    assert_eq!(reauthed["needs_reauth"], false);
    assert_eq!(reauth_value["state"]["account"]["needs_reauth"], false);
    scan_dir_for_secrets(env.data_dir(), "gui data dir");
}

#[test]
fn offline_regressions_no_keyring_no_silent_downgrade() {
    let fresh = TestEnv::new("offline-add");
    let fresh_server = AuthMockServer::start();
    let fresh_extra = auth_env(&fresh, &fresh_server);
    let add = fresh.run(&["accounts", "add-offline", "Steve"], &fresh_extra);
    assert_success(&add, "offline account creation without config");
    assert_output_clean(&add, "offline add output");
    assert!(fresh.keyring_files().is_empty());
    assert_eq!(fresh_server.requests().len(), 0);

    let env = TestEnv::new("offline-auth");
    let server = AuthMockServer::start();
    env.write_minimal_fixture_with_config(None);
    let mut needs = microsoft_account(TEST_UUID_B, "NeedsAgain", TEST_CLIENT_ID);
    needs["needs_reauth"] = json!(true);
    needs["owned_minecraft"] = json!(true);
    env.write_store(&store_value(
        OFFLINE_STEVE_UUID,
        vec![offline_account("Steve", OFFLINE_STEVE_UUID), needs],
    ));
    let extra = auth_env(&env, &server);

    let capture = env.temp.path().join("offline-capture.txt");
    let capture_str = capture.to_string_lossy().into_owned();
    let mut offline_env = extra.to_vec();
    offline_env.push(("SIGILNEST_MINECRAFT_ACCESS_TOKEN", "override-secret-token"));
    offline_env.push((
        "SIGILNEST_MINECRAFT_UUID",
        "11111111111111111111111111111111",
    ));
    offline_env.push(("SIGILNEST_MINECRAFT_USERNAME", "OverrideUser"));
    offline_env.push(("SIGILNEST_TEST_CAPTURE", capture_str.as_str()));
    offline_env.push(("SIGILNEST_TEST_EXIT", "0"));
    let launch = env.run(&["launch", "fixture", "--offline"], &offline_env);
    assert_success(&launch, "offline launch with offline account");
    assert_output_clean(&launch, "offline launch output");
    let captured = fs::read_to_string(&capture).unwrap();
    assert!(captured.lines().any(|line| line == "ARG=Steve"));
    assert!(captured.lines().any(|line| line == "ARG=0"));
    assert!(!captured.contains("OverrideUser"));
    assert!(!captured.contains("override-secret-token"));
    assert_eq_no_requests(&server);
    assert!(
        env.keyring_files().is_empty(),
        "offline account must not use keyring"
    );

    let refresh_offline = env.run(&["accounts", "refresh", "Steve"], &extra);
    assert_eq!(refresh_offline.status.code(), Some(1));
    let stderr = String::from_utf8_lossy(&refresh_offline.stderr).to_lowercase();
    assert!(stderr.contains("offline"), "stderr: {stderr}");
    assert_eq!(server.refresh_calls(), 0);
    assert!(env.keyring_files().is_empty());

    let select = env.run(&["accounts", "select", "NeedsAgain"], &[]);
    assert_success(&select, "select needs_reauth account");
    let online = env.run(&["launch", "fixture"], &extra);
    assert_eq!(
        online.status.code(),
        Some(1),
        "needs_reauth account must not launch online"
    );
    let online_err = String::from_utf8_lossy(&online.stderr).to_lowercase();
    assert!(
        online_err.contains("sign in again")
            || online_err.contains("re-authenticate")
            || online_err.contains("reauth"),
        "stderr: {online_err}"
    );
    assert!(
        !online_err.contains("offline"),
        "needs_reauth must not silently downgrade to offline: {online_err}"
    );
    assert_eq!(server.refresh_calls(), 0);

    let explicit_offline = env.run(&["launch", "fixture", "--offline"], &extra);
    assert_eq!(
        explicit_offline.status.code(),
        Some(1),
        "needs_reauth account is not offline eligible"
    );

    // Temporary failure on an offline-eligible account must not silently downgrade;
    // it reports explicit fallback and only succeeds with --offline.
    env.write_store(&store_value(
        TEST_UUID,
        vec![microsoft_account(TEST_UUID, "TempFail", TEST_CLIENT_ID)],
    ));
    env.write_session("sigilnest", TEST_UUID, "ms-refresh-secret", "old-mc");
    server.configure(|cfg| cfg.refresh_mode = RefreshMode::Http500);
    let temp_fail = env.run(&["launch", "fixture"], &extra);
    assert_eq!(temp_fail.status.code(), Some(1));
    let temp_err = String::from_utf8_lossy(&temp_fail.stderr);
    assert!(
        temp_err.contains("can launch offline"),
        "temporary failure must offer explicit offline fallback: {temp_err}"
    );
    let fallback_capture = env.temp.path().join("fallback-capture.txt");
    let fallback_capture_str = fallback_capture.to_string_lossy().into_owned();
    let mut fallback_env = extra.to_vec();
    fallback_env.push(("SIGILNEST_TEST_CAPTURE", fallback_capture_str.as_str()));
    fallback_env.push(("SIGILNEST_TEST_EXIT", "0"));
    let explicit_fallback = env.run(&["launch", "fixture", "--offline"], &fallback_env);
    assert_success(&explicit_fallback, "explicit offline fallback launch");
    assert_output_clean(&explicit_fallback, "explicit offline fallback output");
    assert!(fallback_capture.is_file());
    assert_eq!(
        server.refresh_calls(),
        1,
        "only the online attempt refreshes"
    );

    env.write_default_config(None);
    let config_on = env.run(&["config", "set", "offline_mode", "true"], &[]);
    assert_success(&config_on, "enable offline mode");
    let requests_before_login = server.requests().len();
    let login = env.run(&["login"], &extra);
    assert_eq!(login.status.code(), Some(1));
    assert!(String::from_utf8_lossy(&login.stderr)
        .to_lowercase()
        .contains("offline mode"));
    assert_eq!(
        server.requests().len(),
        requests_before_login,
        "offline mode must not contact auth server"
    );
}

fn assert_eq_no_requests(server: &AuthMockServer) {
    assert_eq!(server.requests().len(), 0, "unexpected auth requests");
}

#[test]
fn secret_hygiene_across_plan_launch_errors_and_files() {
    let env = TestEnv::new("secret-hygiene");
    let server = AuthMockServer::start();
    env.write_minimal_fixture_with_config(None);
    env.write_store(&store_value(
        TEST_UUID,
        vec![microsoft_account(TEST_UUID, "AuthPlayer", TEST_CLIENT_ID)],
    ));
    env.write_session(
        "sigilnest",
        TEST_UUID,
        "ms-refresh-secret",
        "mc-access-secret",
    );
    let mut store = env.read_store();
    store["accounts"][0]["minecraft_expires_at"] = json!(
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_secs() as i64
            + 3600
    );
    env.write_store(&store);
    let extra = auth_env(&env, &server);

    let plan = env.run(&["plan", "fixture"], &extra);
    assert_success(&plan, "plan dry-run");
    assert_output_clean(&plan, "plan output");
    let plan_text = String::from_utf8_lossy(&plan.stdout);
    assert!(plan_text.contains("<redacted>"), "plan: {plan_text}");
    assert!(plan_text.contains("--accessToken"), "plan: {plan_text}");
    assert!(!plan_text.contains("mc-access-secret"));

    for args in [
        vec!["accounts", "status"],
        vec!["accounts", "list"],
        vec!["accounts", "info", "AuthPlayer"],
    ] {
        let output = env.run(&args, &extra);
        assert_success(&output, &format!("command {args:?}"));
        assert_output_clean(&output, &format!("command {args:?}"));
    }

    let state = env.run(
        &["gui-dispatch", &json!({"action": "state"}).to_string()],
        &extra,
    );
    assert_success(&state, "gui state secret");
    assert_output_clean(&state, "gui state secret");

    let capture = env.temp.path().join("launch-capture.txt");
    let capture_str = capture.to_string_lossy().into_owned();
    let mut launch_env = extra.to_vec();
    launch_env.push(("SIGILNEST_TEST_CAPTURE", capture_str.as_str()));
    launch_env.push(("SIGILNEST_TEST_EXIT", "0"));
    let launch = env.run(&["launch", "fixture"], &launch_env);
    assert_success(&launch, "launch cached session");
    assert_output_clean(&launch, "launch output");
    let captured = fs::read_to_string(&capture).unwrap();
    assert!(
        captured.lines().any(|line| line == "ARG=mc-access-secret"),
        "Minecraft token should be passed only to child args: {captured}"
    );
    for secret in SECRET_MARKERS {
        if *secret == "mc-access-secret" {
            continue;
        }
        assert!(
            !captured.contains(secret),
            "child args leaked {secret}: {captured}"
        );
    }

    server.configure(|cfg| cfg.refresh_mode = RefreshMode::InvalidGrant);
    let mut store = env.read_store();
    store["accounts"][0]["minecraft_expires_at"] = json!(0);
    env.write_store(&store);
    let failed = env.run(&["accounts", "refresh", "AuthPlayer"], &extra);
    assert_eq!(failed.status.code(), Some(1));
    assert_output_clean(&failed, "refresh error output");

    scan_dir_for_secrets(env.data_dir(), "data dir after auth operations");
    for path in env.keyring_files() {
        let name = path.file_name().unwrap().to_string_lossy();
        assert_no_secrets(&name, "keyring filename");
    }
}
