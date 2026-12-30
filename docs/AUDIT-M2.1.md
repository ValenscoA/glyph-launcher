# M2.1 Microsoft authentication security audit

Status: **Wave 4 final independent read-only review complete — no Critical/High
issues remain.** H1–H3, M1–M8 (Unix; Windows debug ACL residual N4), L4/L5/L7/L10,
N-H1, N1, N3, and the redaction/truncation fix are resolved by code inspection
plus lead-reported local gates (fmt, clippy `-D warnings`, cargo test 63 unit /
20 auth / 31 CLI, selftest 264, release build, MSRV 1.95 check, Linux native
smoke 26 pass/1 optional GUI skip, actionlint/shellcheck/PowerShell parse, `git
diff --check`). Hosted CI runs `52676954242` (commit `7e06b73`) and
`52682843841` (post-merge commit `50b177a`) passed all seven jobs and all six
artifacts were checksum-verified. The project owner has confirmed live Microsoft
authentication on Linux x86_64 with the bundled public client ID (reported by
the owner; not re-executed by agents). Automatic token rotation, GUI sign-in,
custom client-ID override precedence, authenticated Minecraft launch,
portable/offline-mode live checks, Linux aarch64, and Windows/macOS live
authentication remain unverified. Remaining residuals:
L1/L2/L3 Open Low, N2, N4 (Windows debug-only), N6 verification gap, N7,
L6/L8/L9. Agent 5 ran no builds, tests, live authentication, or real keyring
inspection.

Base: `241a496` on branch `feature/m2.1-authentication` (worktree
`/home/valensco/SigilNest-M2.1`). Contract: `/tmp/sigilnest-m21-coord/CONTRACT.md`
(lead-owned, never committed).

## Scope

This audit covers the M2.1 Microsoft authentication surface:

- OAuth device-code flow and token refresh (`rune/auth.rn`, `rune/accounts.rn`).
- Microsoft account schema, credential association, keyring storage, migration
  and rotation (`rune/accounts.rn`, `src/native/keyring.rs`).
- CLI authentication and account commands (`rune/commands.rn`).
- GUI authentication actions, JSON state, logging and dialog flow
  (`rune/gui.rn`, `src/gui.rs`, `src/native/ui.rs`, `ui/main.slint`,
  Agent 3 views).
- Launch/session handling, dry-run redaction, argument files, child
  environment and output redaction (`rune/launch.rn`, `rune/launch_flow.rn`,
  `src/native/process.rs`).
- Offline-mode separation, portable-mode isolation, debug/release test hooks
  (`rune/offline.rn`, `rune/config.rn`, `rune/portable.rn`, `src/host.rs`,
  `src/native/platform.rs`).
- CI secret exposure and release-artifact handling
  (`.github/workflows/*`, packaging/verification scripts).
- Prior audit context (`docs/AUDIT-M4.4.1.md`, `docs/AUDIT-M4.4.2.md`).

## Trust boundaries

- **User account and data directory:** `accounts.json` and `config.toml` are
  non-secret metadata. Access/refresh tokens belong only in the OS keyring
  (`sigilnest`, portable `sigilnest-portable-<sha256(portable_root)>`, legacy
  `glyph-launcher`); never in files, arguments, environment, logs, or GUI JSON.
- **Microsoft endpoints:** production OAuth/Xbox/Minecraft endpoints are fixed
  HTTPS URLs. Debug-only test endpoint overrides (`SIGILNEST_AUTH_TEST_BASE_URL`,
  legacy `GLYPH_AUTH_TEST_BASE_URL`) must never be evaluated by release builds.
- **Public client:** SigilNest uses a public OAuth client ID only. There is no
  client secret, no password handling, no Graph scope, and no remote auth
  proxy.
- **GUI/CLI host boundary:** Rune owns auth policy; Rust UI/native layers render
  state, forward intents and provide OS primitives. GUI request/response JSON
  and UI properties must not contain tokens or Authorization headers.
- **Minecraft child process:** receives the Minecraft access token only in
  child arguments (unavoidable for the launcher protocol, documented residual);
  refresh token is never passed. Sensitive launcher/auth environment variables
  are stripped from the child.
- **CI/artifacts:** no real accounts, tokens, or keyring entries; no GitHub
  secrets; artifacts must contain only distribution binaries/docs/checksums.

## Methodology

- **Static inspection only** in Wave 1: file reads, grep/line references,
  contract comparison, and review of existing tests/selftests/workflows.
- **Synthetic reasoning only:** no live Microsoft authentication, no real
  user keyrings/credentials inspected, no network auth calls.
- **No builds/tests run by Agent 5** in Wave 1; lead coordinates builds and
  final verification. Wave 3 will record observed verification only.
- **Severity calibration:** Critical = remote credential compromise/privilege
  escalation; High = credential loss/security boundary breach or core contract
  blocker; Medium = meaningful defense-in-depth/contract gap; Low = limited
  impact/robustness; Info = verified control or accepted residual.

## Findings register

| ID | Severity | Area | Primary location | Current status |
| --- | --- | --- | --- | --- |
| H1 | High | Refresh-token rotation durability | `rune/accounts.rn:1270-1273` | Resolved |
| H2 | High | Per-account refresh/store concurrency | `rune/accounts.rn:1117-1153,1193-1240` | Resolved (Low residual N2) |
| H3 | High | Bundled client ID / zero-config login | `rune/auth.rn:8-10,84-158` | Resolved (Info N5) |
| M1 | Medium | Device response validation (HTTP/bounds) | `rune/auth.rn:225-302,321` | Resolved (N1 fixed; minor test gap N6) |
| M2 | Medium | Reauth vs temporary error classification | `rune/accounts.rn:746-800,1251-1258` | Resolved |
| M3 | Medium | Stored `client_id` validation/fallback | `rune/accounts.rn:240-256`; `rune/auth.rn:149-158` | Resolved |
| M4 | Medium | `save_authenticated` overwrites stable `account_id` | `rune/accounts.rn:970-1011,1082` | Resolved |
| M5 | Medium/Low | Child env allowlist vs prefixes; redaction/truncation order | `src/native/process.rs:77-88,217-248,263-291` | Resolved |
| M6 | Medium/Low | CLI `--help` exposes data directory | `rune/commands.rn:18-80` | Resolved (N-H1 tests fixed) |
| M7 | Medium | GUI contract/security gaps (`needs_reauth`, dialog, user code log) | `rune/gui.rn:26-101,720-800`; `src/gui.rs:529-565,643-675,886-899` | Resolved |
| M8 | Low/Medium | Debug keyring test backend plaintext permissions | `src/native/keyring.rs:114-152` | Resolved on Unix; Windows residual N4 |
| L1 | Low | Logout/delete keyring-before-store partial state | `rune/accounts.rn:561-579`; `rune/commands.rn:1414-1424` | Open |
| L2 | Low | Refresh session save before store, no rollback | `rune/accounts.rn:1270-1287,1341` | Open |
| L3 | Low | Session parser schema/empty-token leniency | `rune/accounts.rn:802-819` | Open |
| L4 | Low | `accounts info` direct `owned_minecraft` access | `rune/commands.rn:1629-1633` | Resolved |
| L5 | Low | Env session username validation gap | `rune/launch.rn:133-145` | Resolved |
| L6 | Low | CLI inherited child output not redacted | `rune/launch_flow.rn:378-396` | Accepted residual |
| L7 | Low | Device polling cancel/timeout edge cases | `rune/auth.rn:365-425` | Resolved |
| L8 | Info/Low | Release `--rune-dir`/`SIGILNEST_RUNE_DIR` override | `src/host.rs:365-405,269` | Accepted residual |
| L9 | Info | Keyring backend error text passthrough | `src/native/keyring.rs:87-90` | Accepted residual |
| L10 | Info | Avatar cache error may log skin URL | `rune/accounts.rn:101-104` | Resolved (generic warning) |
| N-H1 | High (regression) | M6 help removal breaks six `tests/cli.rs` assertions | `tests/cli.rs:1919-2285` | Resolved (tests updated; 31/31 CLI pass lead-reported) |
| N1 | Low/Medium | Unbounded device `expires_in` → GUI cast/Instant overflow | `rune/auth.rn:282-285`; `src/gui.rs:537-549` | Resolved (cap 1..86400; GUI clamp 0..86400) |
| N2 | Low | Lock stale-recovery race; login/reauth not lock-serialized | `rune/accounts.rn:1121-1145,984-1115` | Residual |
| N3 | Low | Non-string stored `client_id` normalized to empty | `rune/accounts.rn:240-256` | Resolved (non-string rejected) |
| N4 | Low | Windows debug keyring test file ACL / file symlink | `src/native/keyring.rs:134-152` | Residual (debug-only) |
| N5 | Info | `client_registration_help()` removed rather than rewritten | `rune/auth.rn:84-91` | Accepted (dead code removed; intent preserved) |
| N6 | Info | M1 integration tests lack oversized-field/production-http cases | `tests/authentication.rs:690-770` | Verification gap (minor) |

## Detailed findings

### H1 — Rotated refresh token is lost on downstream failure (High)

- **Location:** `rune/accounts.rn:989-1018` (`resolve_session`).
- **Impact:** If Microsoft rotates the refresh token and a subsequent
  Xbox/XSTS/Minecraft/ownership/profile call fails or the profile UUID does not
  match, the rotated token is discarded while the old token may already be
  invalidated. The user is forced to sign in again; credential rotation
  durability is broken.
- **Evidence:** `refresh_tokens` returns `new_refresh` at 1001; the value is
  only written by `save_session` at 1018, after `authenticate_with_ms_token`
  (1002-1007) and the profile check (1010-1012). Contract §3 step 3 requires
  immediate persistence before any downstream call.
- **Remediation (Agent 2):** Immediately persist
  `{schema:1, refresh_token:new, minecraft_access_token: old_or_empty}` when the
  token endpoint returns a new refresh token (or unconditionally with the
  returned/fallback token), verify keyring readback, and abort on keyring
  failure before downstream calls. Keep the previous refresh token when the
  response omits `refresh_token`. Do not mark `needs_reauth` for temporary or
  downstream failures.
- **Verification:** Synthetic mock server rotates on refresh then fails
  `/user/authenticate` (500); assert keyring contains rotated token and a
  subsequent refresh succeeds; assert `needs_reauth` remains false for
  temporary/downstream failures. No live auth.

### H2 — No per-account refresh/session synchronization (High)

- **Location:** `rune/accounts.rn:955-1068` (`resolve_session`),
  `rune/accounts.rn:760-783` (`save_session`), `rune/accounts.rn:319-329`
  (`save_store`).
- **Impact:** Concurrent CLI/GUI/launch refreshes can exchange the same
  refresh token, race server rotation, and last-writer-wins; one process can
  overwrite another's rotated token or accounts metadata. Concurrent store
  mutations can lose accounts or active selection. No per-account lock exists.
- **Evidence:** No `data_dir/accounts/.locks/<uuid>.lock` creation in
  `resolve_session` or account mutations. Existing lock pattern exists in
  `rune/instance.rn:392-424` and `rune/java.rn:933-967` using
  `fs::create_dir`, `fs::modified_unix`, `fs::remove_dir_all`.
- **Remediation (Agent 2):** Implement per-account lock directory under
  `data_dir/accounts/.locks/<uuid>.lock` using existing `sigilnest::fs`
  primitives and stale recovery. Acquire before token exchange; re-read the
  session after acquiring and return a valid cached token if another process
  already refreshed; release in every path. Busy should return a clear error
  or valid cached token, never concurrent overwrite. Consider serializing
  account-store mutations.
- **Verification:** Synthetic concurrency test (two processes/threads) with a
  mock server; assert no duplicate overwrite/corruption, one rotated token
  preserved, and clear busy/cached behavior. No live auth.

### H3 — Bundled official client ID missing; zero-config login fails (High — contract blocker)

- **Location:** `rune/auth.rn:78-80` (`client_registration_help`),
  `rune/auth.rn:90-106` (`resolve_client_id`), callers
  `rune/commands.rn:1324`, `rune/gui.rn:719`; tests pin old behavior at
  `tests/cli.rs:2649-2660` and GUI comment `src/gui.rs:3664`.
- **Impact:** Normal `sigilnest login` and GUI “Add Microsoft Account” fail
  when no client ID is configured, showing obsolete Entra setup instructions.
  Violates contract §1/§5/§6 zero-configuration requirement. Not a credential
  leak.
- **Evidence:** `resolve_client_id` returns `Err(client_registration_help())`
  when flag/env/config are empty; help text says “No Microsoft client ID is
  configured…”. No `bundled_client_id()`, `client_id_source()`, or
  `resolve_account_client_id()`.
- **Remediation (Agent 1):** Add `pub fn bundled_client_id()` returning the
  official public OAuth client ID `5754860b-7eec-470b-9c2f-87a49f5e1160`.
  Resolution precedence: non-blank `--client-id` override → non-blank
  `SIGILNEST_MICROSOFT_CLIENT_ID` → non-blank legacy
  `GLYPH_MICROSOFT_CLIENT_ID` (only when current prefix absent/blank) → non-blank
  `config.microsoft_client_id` → bundled ID. Trim whitespace; absent/empty/
  whitespace-only = missing; explicit invalid override is an error and never
  silently falls back. Add `client_id_source()` (`flag|env|legacy_env|config|
  bundled|""`) and `resolve_account_client_id(account, config)` (non-empty
  stored `client_id` validated and used; empty legacy uses
  `resolve_client_id("", config)`; invalid stored value is an error). Rewrite
  `client_registration_help` to describe optional custom registration and
  invalid configuration, never the old missing-ID message. Update CLI/GUI
  tests/selftests that pin the old error.
- **Verification:** Release binary `accounts status` in an isolated temp data
  dir reports bundled official ID with source `bundled`; synthetic CLI login
  with no env/config reaches mock device endpoint with official ID; invalid
  `--client-id` errors without fallback; config invalid value still rejected.

### M1 — Device response accepts `http://` in production and lacks bounded lengths (Medium)

- **Location:** `rune/auth.rn:174-233` (`parse_device_response`), especially
  `190-212` (required/control checks), `193` (allows `http://`), `214-226`
  (expiry/interval); called from `request_device_code` at `252`.
- **Impact:** A compromised/tampered response could downgrade the interactive
  verification URI to plaintext HTTP (phishing/MITM), or return oversized
  `device_code`/`user_code`/`verification_uri` values that flood console/UI/log
  memory. Contract §4 requires HTTPS in production, HTTP only for debug test
  endpoints (`endpoints["is_test"] == true`), and bounded lengths.
- **Evidence:** Scheme check accepts `https://` or `http://` unconditionally;
  no length caps on device fields; control-character checks cover URI and
  `user_code` but not `device_code`; `expires_in` has no upper bound;
  `interval` lower clamp is implicit default 5.
- **Remediation (Agent 1):** Pass endpoint test context into validation (or
  validate after endpoint selection); require `https://` unless `is_test`;
  enforce bounded lengths (e.g. device_code/URI ≤ 2048, user_code ≤ 64,
  bounded expiry) and reject control characters in all fields; clamp interval
  1..300 including after `slow_down`; add selftest/fixture cases for production
  `http://`, oversized fields, and slow-down cap.
- **Verification:** Rune selftests / synthetic authentication tests only; no
  live network.

### M2 — Reauth vs temporary error classification incomplete (Medium)

- **Location:** `rune/accounts.rn:992-998` (`resolve_session` marks reauth only
  on `error.contains("expired or revoked")`), `rune/accounts.rn:718-736`
  (`temporary_auth_error`), `rune/auth.rn:150-171` (`oauth_error_message`).
- **Impact:** `interaction_required`, `consent_required`, and
  `authorization_declined` are not marked `needs_reauth`;
  `temporarily_unavailable`/`server_error` are not classified transient, so
  launch does not offer cached-offline fallback for temporary service outages.
  Account state can remain stuck or fail without clear recovery.
- **Evidence:** `oauth_error_message` maps these to messages without “expired or
  revoked” or transient substrings; `temporary_auth_error` checks only
  “request failed for”, “fetching”, “timed out/timeout”, “network”,
  “connection”, “http 5”. Contract §3 requires `is_reauth_error` for
  `invalid_grant`/“expired or revoked”/`interaction_required`/
  `consent_required`/`authorization_declined`/“authorization was denied”,
  excluding `invalid_client`, temporary network/5xx, and downstream failures.
- **Remediation (Agent 2):** Add `is_reauth_error(error)` with the contract
  classification and use it in `resolve_session`; extend
  `temporary_auth_error` for transient service/network failures; ensure
  `invalid_client` is not reauth; preserve explicit offline fallback in
  `launch_flow`.
- **Verification:** Error-matrix synthetic tests for each OAuth error code and
  downstream failure; assert `needs_reauth` and temporary classification.

### M3 — Stored `client_id` validation gap and whitespace fallback (Medium)

- **Location:** `rune/accounts.rn:203-255` (`validate_account_entry`
  Microsoft branch), `rune/accounts.rn:983-987` (`resolve_session`),
  `rune/auth.rn:90-106` (`resolve_client_id`).
- **Impact:** `accounts.json` may carry invalid/non-string/whitespace-only
  `client_id`; validation accepts it and `resolve_client_id` trims whitespace
  to empty and silently falls back to env/config/bundled ID. Refresh tokens are
  bound to the originating OAuth app; silent replacement causes `invalid_client`
  or wrong-app behavior. Contract §1/§2 requires validation of stored non-empty
  client IDs and error on invalid.
- **Evidence:** Microsoft branch of `validate_account_entry` does not inspect
  `client_id`; `resolve_client_id` trims `override_id` before checking empty;
  `util::opt_str` treats non-string values as absent.
- **Remediation (Agent 1 + Agent 2):** In `validate_account_entry`, trim and
  validate Microsoft `client_id`: allow `""` or GUID, reject anything else and
  preserve the normalized value. Add/use `resolve_account_client_id(account,
  config)` that validates non-empty stored value, treats empty as legacy and
  falls back to `resolve_client_id("", config)`, and errors on invalid stored
  value. Ensure `save_authenticated` stores the validated used ID.
- **Verification:** Load/save tests for invalid, whitespace-only, and
  non-string stored client IDs; assert error (no silent fallback) and legacy
  empty fallback behavior.

### M4 — `save_authenticated` overwrites existing stable `account_id` (Medium/Low)

- **Location:** `rune/accounts.rn:895-953`, especially `920-923`
  (`"account_id": normalized_uuid`); `upsert_account` matches by `uuid`.
- **Impact:** Re-login of a legacy Microsoft account with a distinct stable
  `account_id` replaces it with the normalized profile UUID, changing identity
  and active references; contract §2 requires preserving/validating
  `account_id` on Microsoft entries.
- **Evidence:** `resolve_session` preserves `stable_id` via
  `account_id(existing)` at `1049-1052`, while `save_authenticated` uses
  `normalized_uuid` at 920-923.
- **Remediation (Agent 2):** Look up existing account by UUID/account ID and
  preserve its stable `account_id` (and `added_at`); only generate UUID for new
  accounts.
- **Verification:** Legacy fixture with distinct `account_id`; re-login via
  mock server; assert `account_id` preserved.

### M5 — Child env allowlist and redaction-before-truncation (Medium/Low)

- **Location:** `src/native/process.rs:77-88` (`is_sensitive_env`),
  `52-73` (`build_command`), `src/native/auth.rs:6-19` (`AUTH_ENV_VARS`);
  redaction/truncation order at `src/native/process.rs:232` and
  `262-272` (`stream_pipe` truncates before `emit_stream_line` calls
  `redact_text`).
- **Impact:** Known auth vars/test hooks/client ID are stripped from child env,
  but other `SIGILNEST_*`/`GLYPH_*` variables (e.g. data dir, rune dir, log
  filter) remain visible to Minecraft/mods; future auth variables added outside
  the fixed list would leak. Truncating a line before redaction can leave a
  partial token in output/log if a token spans the truncation boundary.
  Contract §7 expects sensitive-prefix stripping and no token leakage.
- **Evidence:** `is_sensitive_env` is a fixed match list; `stream_pipe` stops
  appending at `MAX_STREAM_LINE_BYTES` and marks `truncated`, then
  `emit_stream_line` redacts the already-truncated line. Existing process tests
  use `SIGILNEST_TEST_*` helper env, so blanket prefix stripping must preserve
  explicitly allowed test/helper names.
- **Remediation (lead):** Define and implement prefix policy (strip all
  `SIGILNEST_*`/`GLYPH_*` sensitive prefixes, preserving only explicitly
  allowed non-sensitive test helper names), add regression test; redact
  sensitive values before truncation or retain enough boundary context to
  redact partial tokens, then truncate; test token spanning line boundary.
- **Verification:** Native process helper test printing env; assert sensitive
  prefixes absent and helper env still works; streaming test with token across
  truncation boundary asserts no token fragment in output/log.

### M6 — CLI `--help` exposes user data directory (Medium/Low)

- **Location:** `rune/commands.rn:70` (`Data directory:` line); env var names
  listed at `72-75`; duplicate `instance shortcut` lines at `45-48`.
- **Impact:** Contract §5 says `--help`/version must not expose user config or
  credentials. The data directory path is user configuration (not a secret);
  duplicate help line is a quality issue.
- **Evidence:** `print_help` prints `env["data_dir"]`; no gating.
- **Remediation (lead):** Remove `Data directory:` from help or gate behind an
  explicit config/verbose command; fix duplicate line. Keep public env variable
  names if desired (names only, no values).
- **Verification:** CLI help snapshot with custom `--data-dir`; assert path
  absent and version unaffected.

### M7 — GUI contract/security gaps (Medium)

- **Location:** `rune/gui.rn:26-100` (`account_state` summaries/top-level omit
  `needs_reauth`); `rune/gui.rn:713-755` (`action_account_login` logs
  `user_code` at 729, only two status strings, no expires-in); `rune/gui.rn:1006`
  dispatch lacks `account_refresh`/`account_reauthenticate`; `src/gui.rs:519-525`
  (`DeviceCode` lacks `expires_in`); `src/gui.rs:603-613` (`finish_error` closes
  login dialog on failure); `src/gui.rs:3664` test pins old fail-closed client
  ID behavior.
- **Impact:** GUI cannot surface `needs_reauth` explicitly, force refresh, or
  reauthenticate; failed login closes dialog instead of allowing Retry; no
  device-code expiry countdown or Copy Code primitive; temporary `user_code` is
  written into the in-memory GUI console log, contrary to contract §7 (“user_code
  only in temporary interactive dialog/CLI prompt”).
- **Evidence:** `account_state` fields end at `owned_minecraft`/`avatar`/
  `has_skin` without `needs_reauth`; `ui::log("app", \`Microsoft sign-in: open
  ${uri} and enter code ${code}\`)` at `gui.rn:729`; `finish_error` clears
  `login_dialog_open`/`login_uri`/`login_code` for `account_login`.
- **Remediation (lead + Agent 3):** Add `needs_reauth` bool to top-level and
  account summaries; implement `account_refresh` and `account_reauthenticate`
  actions and UI; keep login dialog open on failure for Retry; add
  `expires_in` to `ui::device_code` and countdown; add
  `platform::copy_to_clipboard` and copy only temporary code; remove user code
  from `ui::log` (log sign-in started or URI only); move optional client ID
  override to Advanced with Reset to Default; update GUI tests/snapshots.
- **Verification:** Headless GUI tests for `needs_reauth`, failure/Retry dialog
  state, device-code event payload, no token/user_code in JSON/logs; Slint
  snapshots at 900x620, 1000x720, 1120x760, 1280x800.

### M8 — Debug keyring test backend writes plaintext with late permission tightening (Low/Medium)

- **Location:** `src/native/keyring.rs:94-102` (`test_backend_dir` gated by
  `cfg!(debug_assertions)`), `124-137` (`test_set`: `fs::write` then chmod 0600
  on Unix; Windows no ACL hardening), `20-28` (`available` returns Ok when test
  dir set), `src/native/process.rs:81-82` strips test-dir env from children.
- **Impact:** Debug builds with `SIGILNEST_KEYRING_TEST_DIR`/legacy env set
  store secrets in plaintext `.secret` files; Unix has a brief create→chmod
  window subject to umask; Windows relies on default ACL. Release builds never
  evaluate the hook. Debug-only test hook; no release exposure.
- **Evidence:** `test_set` uses `fs::write` then `fs::set_permissions`; release
  compile-time gate exists at 95-96.
- **Remediation (lead):** On Unix create with `OpenOptionsExt::mode(0o600)` (or
  temp with 0600 then rename); on Windows restrict ACL or document temp-dir
  requirement; reject symlinked test dir; keep release compile-time gating and
  child env stripping.
- **Verification:** Unix unit test asserting 0600 at creation; release source
  check/test that env var is ignored; no real keyring use.

### Low findings

- **L1 — Logout/delete keyring-before-store partial state (Low; Open).**
  `rune/accounts.rn:561-579` deletes session at 570 before store save at 573-574;
  `rune/commands.rn:1414-1424` deletes sessions per target before final
  `save_store`. If store save fails, account remains without credentials or
  partial logout. Remediation: save store first then delete credentials or add
  rollback; verify failure ordering with synthetic keyring/store failure.
- **L2 — Refresh session save before store without rollback (Low; Open).**
  `rune/accounts.rn:1018` saves session before `save_store` at 1066; unlike
  `save_authenticated` (`941-949`), store failure does not remove/restore
  session. Metadata can be stale relative to token. Remediation: align rollback
  or document; test store failure.
- **L3 — Session parser schema/empty-token leniency (Low; Open).**
  `rune/accounts.rn:738-758` accepts any object with string `refresh_token` and
  `minecraft_access_token`, including empty strings; ignores `schema` and extra
  fields. Contract allows tolerant extra/absent optional fields but requires
  both token strings; tighten empty/schema handling or document tolerance; test.
- **L4 — `accounts info` direct field access (Low; Resolved in Wave 3 — lead).**
  `rune/commands.rn:1538` reads `account["owned_minecraft"]` directly and can
  error on a legacy Microsoft record missing the field; other paths use
  `opt_bool` (`1460`). Use optional fallback; test legacy record.
- **L5 — Env session username validation gap (Low; Resolved in Wave 3 — lead).**
  `rune/launch.rn:118-145` (`session_fields`) validates UUID but only non-empty
  username; `offline_auth_fields` (`147-168`) rejects CR/LF/NUL. Env-provided
  username can inject newlines into plan logs/args (args array-passed, Windows
  argfile rejects newline). Validate username consistently (controls/length);
  test env override with newline rejected.
- **L6 — CLI inherited child output not redacted (Low; Accepted residual).**
  `rune/launch_flow.rn:378-396` (`run_inherited`) vs GUI `run_streaming`
  (`337-376`) which passes `redact=` tokens. CLI child inherits terminal; if
  Minecraft/loader prints token it is not redacted. Token otherwise only in
  child args. Document residual; optional future streaming redaction for CLI.
- **L7 — Device polling cancel/timeout edge cases (Low; Resolved in Wave 3 — Agent 1).**
  `rune/auth.rn:290-339`: cancellation checked before loop, each sleep second,
  after sleep, but not immediately after HTTP response; `slow_down` adds 5s
  without re-clamp to 300 (`331`); timeout checked at loop top so request can be
  sent after sleeping to expiry. Tighten per contract §4; test cancellation
  after request and slow_down clamp.
- **L8 — Release `--rune-dir`/`SIGILNEST_RUNE_DIR` override (Info/Low; Accepted
  residual).** `src/host.rs:365-405,269` honors directory Rune override in
  release; documented developer-only in `docs/ARCHITECTURE.md` and
  `docs/AUDIT-M4.4.1.md`. Requires local env/args control, but allows arbitrary
  Rune with native modules; not debug-gated. Track as residual; consider
  debug-only gating or explicit opt-in in a later hardening milestone.
- **L9 — Keyring backend error text passthrough (Info; Accepted residual).**
  `src/native/keyring.rs:87-90` formats `OS keyring operation failed: {error}`;
  assumes backend errors contain no secret. Native backends are OS-only
  (`Cargo.toml:18`; `Cargo.lock` keyring 4.2.0 with apple/windows/zbus
  secret-service stores), no plaintext fallback. Consider sanitizing backend
  detail if a backend could include entry data.
- **L10 — Avatar cache error may log skin URL (Info; Resolved in Wave 4).**
  Wave 1 observed `rune/accounts.rn:120-125` logging
  `failed to cache account avatar: ${error}` (network errors can include URL).
  Resolved in Wave 4: `rune/accounts.rn:101-104` now logs only the generic
  `failed to cache account avatar` message without URL/error detail.

### Informational — positive controls verified (Wave 1 static)

- **No client secret/password/Graph scopes/remote proxy:** `rune/auth.rn:4-6`
  scope is only `XboxLive.signin XboxLive.offline_access`; form bodies
  (`encode_form`, `form_body`, device/refresh requests at `111-118`, `236-250`,
  `341-365`) contain only `client_id`, `device_code`, `refresh_token`, `scope`,
  `grant_type`. `refresh_tokens` keeps previous refresh token when omitted
  (`355-358`).
- **Keyring names/payload/ordering:** `rune/accounts.rn:12-24` matches contract
  services and `account:<uuid>`; `save_authenticated` payload `schema:1` with
  only `refresh_token`/`minecraft_access_token` (`936-940`); keyring write +
  readback before store (`760-783`, `941-949`); legacy migration
  read/write/readback/delete (`785-825`); OS-native keyring backends only
  (`Cargo.toml:18`, `Cargo.lock`).
- **Dry-run/streaming redaction:** `rune/launch.rn:170-198` (`redacted_auth`),
  `147-168` (`offline_auth_fields`), `rune/launch_flow.rn:53-69,253-258`;
  CLI `--dry-run` prints redacted command args (`commands.rn:1277-1285`); GUI
  `action_plan` logs redacted args (`gui.rn:884-890`); process streaming
  redacts tokens in child output/log (`src/native/process.rs:211-235`,
  `rune/launch_flow.rn:350-355`). M5 covers truncation-order hardening.
- **Debug/release hook separation:** `rune/auth.rn:37-48` gates test endpoint
  base on `platform::is_debug_build()` (`src/native/platform.rs:557-559`,
  `cfg!(debug_assertions)`); `src/native/keyring.rs:94-102` gates test backend
  on `cfg!(debug_assertions)`; both read env only after gate; child env strips
  them. Release ignores both.
- **Offline state separation:** `rune/launch_flow.rn:43-52` offline branch
  precedes env-session override; `rune/accounts.rn:955-961` rejects offline
  accounts for Microsoft sessions; `accounts.rn:215-236` enforces offline
  `client_id:""`, no keyring; `delete_account` only touches keyring for
  Microsoft (`561-572`); `offline.rn` reads only store/status (`108-145`);
  `offline_launch_profile` requires `offline_eligible` (`707-716`).
- **Portable mode isolation:** `rune/accounts.rn:12-24` hashes portable root for
  keyring service and disables legacy service; `src/host.rs:462-558` validates
  marker type/size/magic, rejects symlinked/malformed markers and symlinked data
  dir, probes writability; `platform::portable_root` set after path resolution
  (`host.rs:600`); no plaintext credentials in portable folder.
- **Windows argument files:** `rune/launch.rn:209-221` rejects CR/LF/NUL and
  escapes backslash/quote; `225-277` keeps `--accessToken`/`--session` and
  token-bearing args direct, non-secret args in argfiles;
  `launch_flow.rn:295-335` writes UUID-named files under `data_dir/tmp` and
  cleans after spawn/exit; tokens never in argfiles. Cleanup residual documented.
- **CI secret posture:** `.github/workflows/ci.yml` and `windows.yml` use
  `permissions: contents: read`, no `secrets.` references, pinned action SHAs,
  `persist-credentials: false`, no `pull_request_target`; credential-manager
  test uses synthetic namespace and reports status only
  (`scripts/test-windows-credentials.ps1`); artifacts contain only
  binary/LICENSE/THIRD-PARTY/testing docs/smoke/build-info/checksums
  (`scripts/package-ci-artifact.sh`); portable test rejects sensitive filenames
  (`scripts/test-windows-portable.ps1:129-135`); no release/signing workflow.
  Diagnostics upload includes visual/report files; keep fixtures synthetic.

## Wave 3 post-integration verification (Agent 5, static review)

Lead-reported integration state at review time: code compiles; Rune self-test
264 checks pass; 20/20 `tests/authentication.rs` pass; 63 Rust unit tests pass;
full `tests/cli.rs` 31/31 passed. Agent 5 did not run builds/tests/live auth;
verification below is code inspection plus available synthetic test coverage.

### Resolved / verified findings

- **H1 — Resolved.** `rune/accounts.rn:1261-1273` compares returned vs previous
  refresh token and immediately calls `save_session(uuid,
  session_payload(new_refresh, ""))` before `authenticate_with_ms_token`
  (`1274-1280`). Keyring failure aborts before downstream. Final session is
  saved after profile check (`1286-1287`). Test:
  `tests/authentication.rs:406` (`downstream_failure_preserves_rotated_token_and_retry_succeeds`);
  also profile mismatch test `551`. No `needs_reauth` on downstream failure
  (code at `1251-1258` only marks on `is_reauth_error`).
- **H2 — Resolved (refresh path).** Per-account lock
  `data_dir/accounts/.locks/<uuid>.lock` (`accounts.rn:1117-1153`), acquired
  before exchange (`1193`), locked refresh re-reads store/session
  (`1222-1240`), busy path re-reads and returns valid cached token
  (`1195-1214`), released on all results (`1217-1219`). Test:
  `tests/authentication.rs:774` (`refresh_lock_busy_stale_and_two_process_single_exchange`)
  covers busy lock, stale recovery, and single exchange across two processes.
  Residual N2 below.
- **H3 — Resolved.** `bundled_client_id()` (`auth.rn:8-10`) returns official
  public ID; precedence/trim/validation in `validate_client_id`/`select_client_id`
  (`84-147`); `client_id_source` (`137-142`); `resolve_account_client_id`
  (`149-158`); callers in CLI/GUI/accounts; old missing-ID help removed.
  Tests: `tests/authentication.rs:36,132,210`; selftest `rune/selftest.rn:662-692`;
  CI release-default `accounts status` check in `.github/workflows/ci.yml`.
  N5 notes helper removal.
- **M1 — Resolved (core).** `auth.rn:225-302` adds bounded lengths
  (`267`), control-character rejection for all three fields (`270`), HTTPS-only
  unless `is_test` (`273-281`), interval clamp 1..300 (`286-295`);
  `request_device_code` passes `endpoints["is_test"]` (`321`). Selftest covers
  production `http://` rejection, test `http://` acceptance, interval clamps
  (`rune/selftest.rn:679-692`); integration tests cover bad scheme/control/
  missing/expiry/malformed (`tests/authentication.rs:690`). N1 resolved in
  Wave 4; minor test gap N6 remains.
- **M2 — Resolved.** `accounts.rn:746-763` `is_reauth_error` (invalid_client
  false; invalid_grant/expired or revoked/interaction/consent/declined/denied
  true); `765-800` `temporary_auth_error` extended for 429/5xx/temporarily
  unavailable/try again later; `1251-1258` uses `is_reauth_error`; `auth.rn`
  maps 429/5xx via `temporary_status_message`. Tests:
  `tests/authentication.rs:475`; selftest classification checks.
- **M3 — Resolved (core).** `accounts.rn:240-251` validates/trims Microsoft
  `client_id` (empty or GUID; invalid string errors) and preserves normalized
  value; `auth.rn:149-158` rejects invalid stored non-empty value without
  fallback; empty legacy falls back. Test:
  `tests/authentication.rs:378` (`invalid_stored_client_id_is_rejected_without_fallback`);
  selftest stored/legacy checks. N3 resolved in Wave 4.
- **M4 — Resolved.** `accounts.rn:970-1011` `existing_account_id` preserves
  existing valid stable `account_id` in `save_authenticated`;
  `save_reauthenticated` preserves via `account_id(target)` (`1082`). Test:
  `tests/authentication.rs:254-308` (legacy account id
  `aaaaaaaa...` preserved after refresh/update); metadata tests `886-955`.
- **M5 — Resolved.** `src/native/process.rs:77-88` strips all `SIGILNEST_*`/
  `GLYPH_*` except explicit `SIGILNEST_TEST_*` helper knobs; `build_command`
  removes parent sensitive env and skips injected sensitive entries. Redaction
  now occurs before truncation (`217-248`), with line cap including max secret
  length (`263-291`). Unit tests added at `src/native/process.rs:521-565`
  (straddling secret, prefix stripping). Residual low: secrets >8192 bytes
  exceed the added line cap margin.
- **M6 — Resolved in code; N-H1 resolved in Wave 4.** `rune/commands.rn:18-80`
  no longer prints `Data directory:`; duplicate shortcut help line removed;
  new `accounts` usage/help text updated. Wave 3's six `tests/cli.rs` assertions
  were updated in Wave 4 (N-H1 resolved; 31/31 CLI pass lead-reported).
- **M7 — Resolved.** `rune/gui.rn:32-101` adds `needs_reauth` to top-level and
  account summaries; `720-800` implements login/reauth/refresh actions,
  device-code `expires_in`, progress statuses, no user-code log; dispatch
  `1064-1068` adds `account_refresh`/`account_reauthenticate`. `src/gui.rs`
  handles `DeviceCode.expires_in`/deadline countdown (`529-565`), keeps dialog
  open on login failure for Retry and clears on cancel (`643-675`), clears
  login state on success (`886-899`), wires copy/retry/refresh/reauth/open URL
  (`3010-3125`); `src/native/platform.rs:583-655` adds bounded printable
  `copy_to_clipboard`; `ui/main.slint`/views expose Advanced optional client ID
  override + Reset to Default and LoginDialog copy/retry/countdown. Tests:
  `tests/authentication.rs:1188` (GUI dispatch state/needs_reauth/config reset/
  refresh/reauth), `1428` secret hygiene. N1 resolved in Wave 4; physical GUI
  unverified.
- **M8 — Resolved on Unix; Windows residual N4.** `src/native/keyring.rs:114-145`
  rejects symlinked test dir; Unix opens with mode 0600 at creation and resets
  0600; non-Unix still `fs::write` default ACL. Debug-only, release ignores
  env, child env strips test dir. Residual N4.
- **L4 — Resolved.** `rune/commands.rn:1629-1633` uses `opt_bool` fallback for
  `owned_minecraft` in `accounts info`.
- **L5 — Resolved.** `rune/launch.rn:133-145` validates env username length
  (≤64) and rejects control characters.
- **L7 — Resolved.** `rune/auth.rn:365-425` checks expiry after sleep before
  request, checks cancellation after HTTP response and on error, clamps
  `slow_down` interval to 300.
- **Redaction-before-truncation — Resolved.** `src/native/process.rs:217-248,
  263-291`; unit test at `521-545`.

### New findings from Wave 3 review

- **N-H1 — High (test/integration regression; not a credential vulnerability).**
  M6 removed `Data directory:` from `print_help`, but six `tests/cli.rs` tests
  still assert that line: `1924`, `1955`, `2116`, `2225`, `2253`, `2267`.
  Full `tests/cli.rs` will fail six tests. **Remediation:** update those tests
  to assert data-dir resolution via an observable that is not `--help` (e.g.,
  `config init` file location or another config/status output), preserving
  contract §5 help privacy; or explicitly revisit contract if help should show
  data dir. **Verification:** run those six tests plus help snapshot. Owner:
  lead. Status: Resolved in Wave 4 (tests updated; 31/31 CLI pass
  lead-reported).
- **N1 — Low/Medium.** `parse_device_response` (`rune/auth.rn:282-285`) accepts
  any positive `expires_in` with no upper bound. `src/gui.rs:541-546` casts to
  `i32` and computes `Instant::now() + Duration::from_secs(expires_in as u64)`,
  which can truncate/misdisplay or panic on overflow for an extreme value;
  `poll_device_code` also computes `now + expires_in`. Endpoint is trusted
  HTTPS in production, so risk is defense-in-depth/debug mock. **Remediation:**
  cap `expires_in` in `parse_device_response` (e.g., sane upper bound such as
  86400s), and use checked/saturating deadline arithmetic in `src/gui.rs` and
  poll; add selftest/fixture. Owner: Agent 1/lead. Status: Resolved in Wave 4
  (device `expires_in` capped 1..86400; GUI clamps 0..86400 before i32/Duration).
- **N2 — Low residual (H2).** Stale lock recovery removes an old lock directory
  then recreates it (`accounts.rn:1121-1145`); two processes racing stale
  recovery can both proceed (existing instance/java pattern). Also
  `save_authenticated`/`save_reauthenticated` (`984-1115`) are not serialized
  by the per-account refresh lock, so a concurrent login/reauth can race a
  refresh's keyring/store write. **Remediation:** atomic lock ownership
  token/rename claim, or serialize all account writes; at minimum document.
  Status: Residual.
- **N3 — Low residual (M3).** `validate_account_entry` uses `util::opt_str` for
  `client_id` (`accounts.rn:240-251`); a non-string JSON value is treated as
  absent and normalized to `""` rather than rejected. Invalid string values
  are rejected. **Remediation:** reject non-string `client_id` explicitly
  (type-check field) if strict schema validation is desired. Status: Resolved
  in Wave 4 (non-string `client_id` rejected at `accounts.rn:240-248`).
- **N4 — Low residual (M8, debug-only).** Non-Unix (Windows) `test_set` still
  uses `fs::write` with default ACL (`keyring.rs:124-145`); file path inside a
  test directory is not checked for symlink; existing files are chmodded after
  write. Release never evaluates this backend and child env strips the hook.
  **Remediation:** Windows ACL/create-new + file symlink check; document temp
  dir requirements. Status: Residual (debug-only; Windows branch unchanged in
  Wave 4).
- **N5 — Info.** `client_registration_help()` was removed rather than
  rewritten (`auth.rn:84-91` now starts with `validate_client_id`); no callers
  or tests reference it, and invalid custom configuration produces a clear
  GUID validation error. Contract letter says "rewritten"; record as accepted
  API/doc deviation or restore a helper if external compatibility is needed.
  Status: Accepted/Info.
- **N6 — Info (verification gap).** `tests/authentication.rs:690-770` covers
  file://, control chars, missing fields, zero expiry, malformed JSON, and 503,
  but not explicit oversized fields or production `http://` rejection (the
  latter is covered in `rune/selftest.rn:686`). Add integration cases for
  oversized `device_code`/`user_code`/`verification_uri` and production HTTP
  when practical. Status: Verification gap.
- **N7 — Info (pre-existing).** `parse_ms_token_response` and
  `parse_minecraft_login` still do not length/control-character validate
  access/refresh tokens; net response size is bounded and HTTP header
  validation rejects CR/LF. No token logging observed; residual low.

## Wave 4 final verification (Agent 5, read-only)

Lead-reported local fixes reviewed in current diff:

- **N-H1 — Resolved.** `tests/cli.rs:1919-2285` now asserts `--help` does **not**
  contain `Data directory:` and verifies data-dir resolution via `config`
  output (`data_dir=...`) for fresh/legacy/both-present/explicit/env paths.
  Lead reports full CLI suite 31/31 pass.
- **N1 — Resolved.** `rune/auth.rn:282-285` caps device `expires_in` to
  `1..86400`; `src/gui.rs:537-549` clamps to `0..86400` before `as i32` and
  `Instant + Duration`, eliminating overflow/panic path.
- **N3 — Resolved.** `rune/accounts.rn:240-256` rejects non-string `client_id`
  explicitly (`if !(value is String) { return Err(...) }`); invalid string GUIDs
  remain rejected; empty legacy remains allowed.
- **M8 — Resolved on Unix; Windows residual N4.** Unix `test_set` creates with
  `OpenOptionsExt::mode(0o600)` and symlinked test dir rejected
  (`keyring.rs:113-147`); Windows debug branch still `fs::write` default ACL
  (documented residual).
- **M6/N5 — Resolved/Accepted.** `Data directory:` removed from help; unused
  `client_registration_help()` dead code removed; contract intent (no
  obsolete missing-client-ID message, bundled default) preserved.
- **L10 — Resolved.** `rune/accounts.rn:101-104` logs generic `failed to cache
  account avatar` without URL/error detail.

Lead-reported gates (not run by Agent 5): `cargo fmt --check`, clippy `-D
warnings`, `cargo test` (63 unit / 20 auth / 31 CLI), selftest 264, release
build, MSRV 1.95 check, Linux native smoke 26 pass/1 optional GUI skip,
actionlint v1.7.12 + shellcheck 0.10.0, PowerShell 7.4.6 parse of new step,
`git diff --check`. Hosted CI has not run for M2.1.

**Final assessment:** no new Critical or High issues found in the integrated
diff. Remaining items are Low/Info residuals only (L1/L2/L3, N2, N4, N6, N7,
L6/L8/L9) plus unverified live/physical/hosted CI scope.

## Contract compliance matrix

Wave 4 status (static review; observed test counts are lead-reported):

| Contract section | Requirement summary | Wave 4 status |
| --- | --- | --- |
| §1 Canonical client ID | Bundled official ID, precedence, validation, source, help, reset default | **Compliant** — H3/M3/N3 resolved; N5 accepted dead-code removal |
| §2 Account schema / keyring | Schema 2, fields, keyring names, payload schema 1, save ordering | **Compliant** — M3/M4 resolved; keyring names/payload/ordering unchanged; N2 residual; L1/L2/L3 open Low |
| §3 Refresh lifecycle/errors | Lock, immediate rotated-token persist, reauth vs temporary, refresh_account | **Compliant** — H1/H2/M2 resolved; N2 residual; `refresh_account` implemented |
| §4 Auth protocol | Device validation (HTTPS/is_test, bounds), polling/cancel, debug-only override | **Compliant** — M1/L7/N1 resolved; N6 minor test gap; debug gating verified |
| §5 CLI | Zero-config login, accounts status/refresh/reauthenticate, help privacy | **Compliant** — H3/M6/L4/N-H1 resolved; 31/31 CLI pass lead-reported |
| §6 GUI | No manual client ID, Advanced override/reset, account manager, login dialog, needs_reauth, actions, no tokens | **Compliant** — M7/N1 resolved; physical GUI deferred M4.4.5 |
| §7 Logging/redaction | No tokens/user_code in logs/GUI; dry-run redaction; child env prefixes | **Compliant** — M5/M7/L10 resolved; residual L6/N7; user_code not logged in GUI |
| §8 Native additions | `copy_to_clipboard`, `ui::device_code(expires_in)`, no auth policy in Rust | **Compliant** — `platform.rs:583-655`, `ui.rs:21-25,105-112`; policy stays Rune |
| §9 File ownership | Only owner files edited; coordination files not committed | **Compliant** — Agent 5 edited only `docs/AUDIT-M2.1.md`; coordination dir untracked |
| §10 Testing/CI | Synthetic tests, debug-only hooks, release bundled `accounts status`, six platform jobs + MSRV | **Compliant / hosted verified** — local gates pass (lead-reported); CI release check added; hosted M2.1 CI runs `52676954242` and `52682843841` passed all seven jobs and six artifacts were checksum-verified |

## Residual risks / explicitly unverified

- **Live Microsoft authentication (owner-confirmed on Linux x86_64; other
  scenarios unverified):** the project owner confirmed live Microsoft
  authentication on Linux x86_64 with the bundled public client ID (reported by
  the owner; not re-executed by agents). Automatic token rotation, GUI sign-in,
  custom client-ID override precedence, authenticated Minecraft launch,
  portable/offline-mode live checks, Linux aarch64, and Windows/macOS live
  authentication remain unverified. CI never uses real accounts, tokens,
  client secrets, or production keyring entries.
- **Real OS keyring backends (Medium):** Linux D-Bus secret-service, Windows
  Credential Manager, and macOS Keychain behavior require native/hosted/physical
  verification. Debug keyring test backend is file-backed plaintext (M8,
  debug-only; Unix permissions hardened, Windows ACL residual N4).
- **Physical Windows/macOS verification (Medium):** native keyring/GUI,
  HiDPI/titlebar, portable/installer lifecycle, and Windows argument-file
  execution on physical devices are deferred to M4.4.5; hosted CI covers
  compilation/tests only.
- **Hosted CI observed for M2.1:** Local gates pass (fmt, clippy `-D warnings`,
  cargo test 63 unit / 20 auth / 31 CLI, selftest 264, release build, MSRV
  1.95 check, Linux native smoke 26 pass/1 optional GUI skip,
  actionlint/shellcheck/PowerShell parse, `git diff --check`). Hosted run
  `52674369377` exposed Windows Clippy/macOS mock-server issues (fixed in
  `7e06b73`); run `52676954242` (commit `7e06b73`) passed all seven jobs,
  including the release-default `accounts status` bundled-ID assertion, and
  all six artifacts were checksum-verified.
- **CLI inherited child output (Low):** not redacted (L6); token appears in
  child arguments by Minecraft protocol necessity and is documented.
- **Debug keyring backend (Low/Medium):** plaintext test files when explicitly
  enabled in debug builds; Unix creates 0600 and rejects symlinked test dir,
  Windows retains default ACL/file-symlink residual (N4); release ignores env
  and child env strips it (M8).
- **`--rune-dir`/`SIGILNEST_RUNE_DIR` (Info/Low):** release binary honors
  developer Rune override; documented developer-only (L8).
- **Unsigned artifacts / signing (Medium, expected):** development binaries are
  unsigned/unnotarized; signing/notarization is a later milestone.
- **Keyring error text logging (Info):** L9 accepted residual. L10 (avatar
  warning URL/error detail) resolved in Wave 4 (`accounts.rn:101-104`).
- **Remaining Wave 4 residuals (Low/Info only):** N2 stale-lock race/login-vs-
  refresh serialization; N4 Windows debug keyring ACL/file symlink; N6 M1
  integration test gap (oversized-field/production-http; production http is in
  selftest); N7 token-response validation leniency; L1/L2/L3 open Low.
  N-H1/N1/N3/L10 resolved; N5 accepted dead-code removal.
- **Rotation concurrency testing:** synthetic concurrency tests must avoid
  flakiness and live credentials; deterministic mock server + temp data dirs.
- **M6/N-H1:** help privacy regression resolved by updating tests to use
  `config` `data_dir=...`; do not restore user-config exposure in help.

## Verification checklist (for lead/Wave 3)

Lead-reported at Wave 4 final review: fmt, clippy `-D warnings`, cargo test
(63 unit / 20 auth / 31 CLI), selftest 264, release build, MSRV 1.95 check,
Linux native smoke 26 pass/1 optional GUI skip, actionlint v1.7.12 + shellcheck
0.10.0, PowerShell 7.4.6 parse, `git diff --check` all pass. Agent 5 ran none
of these checks. Hosted CI was subsequently observed in run `52676954242`
(commit `7e06b73`): all seven jobs passed and all six artifacts were
checksum-verified.

- [ ] Static/synthetic security tests in `tests/authentication.rs`:
      - [ ] H3 bundled client ID precedence/source; invalid explicit override
        errors; `accounts status` reports bundled official ID + `bundled` in
        release binary with isolated temp data dir.
      - [ ] H1 rotated refresh token persisted immediately before downstream
        failure; downstream failure leaves rotated token and no `needs_reauth`.
      - [ ] H2 per-account lock: concurrent refresh does not duplicate exchange
        or corrupt token/store; busy/cached behavior clear.
      - [ ] M1 device response rejects production `http://`, oversized fields,
        controls, invalid expiry; accepts `http://` only when `is_test`; interval
        clamp 1..300 including `slow_down`.
      - [ ] M2 error matrix: reauth errors mark `needs_reauth`; temporary errors
        do not and preserve offline fallback; `invalid_client` not reauth.
      - [ ] M3 invalid/whitespace/non-string stored `client_id` rejected;
        legacy empty falls back; valid stored used for refresh.
      - [ ] M4 legacy stable `account_id` preserved on re-login.
      - [ ] M5 child env strips sensitive prefixes; token spanning truncation
        boundary not leaked; helper env still works.
      - [ ] M6 `--help`/version do not expose data directory/credentials.
      - [ ] M7 GUI JSON has `needs_reauth`, no tokens/user_code in logs/JSON;
        login failure keeps dialog open for Retry; `device_code` includes
        `expires_in`; Copy Code copies only temporary code.
      - [ ] M8 Unix debug keyring files created 0600; release ignores test env.
      - [ ] L4 legacy record without `owned_minecraft` handled; L5 env username
        controls rejected; L7 cancel-after-request and slow-down cap.
- [ ] Rune self-tests (`cargo run --locked -- --data-dir .ci-selftest
      self-test`) updated for client ID, device validation, error classification.
- [ ] `cargo test --locked` cross-platform via CI (all six platform jobs + MSRV
      + `windows.yml`) with no real secrets/network.
- [ ] `cargo fmt --check`, `cargo clippy --locked --all-targets -- -D warnings`.
- [ ] Release-default check: release binary `accounts status` isolated data dir
      reports bundled client ID/source `bundled`; no network/secrets.
- [ ] GUI headless visual/accessibility checks at 900x620, 1000x720, 1120x760,
      1280x800; login dialog keyboard/copy/cancel/retry.
- [ ] Offline/portable/Windows argfile/redaction regression checks remain green.
- [ ] Confirm no coordination files under `/tmp/sigilnest-m21-coord` committed;
      only authorized owner files changed.
- [ ] Update findings statuses/evidence in this document from observed results
      only; do not claim live Microsoft verification beyond the owner-confirmed
      Linux x86_64 bundled-ID authentication; mark untested scenarios unverified.

## Owner-controlled live verification checklist reference

Owner-confirmed live Microsoft authentication on Linux x86_64 with the bundled
public client ID is recorded in `docs/AUTHENTICATION.md` (reported by the owner;
not re-executed by agents). Automatic token rotation, GUI sign-in, custom
client-ID override precedence, authenticated Minecraft launch, portable/offline
live checks, Linux aarch64, and Windows/macOS live authentication remain
unverified there. Agents do not execute live verification and do not use real
accounts, tokens, or keyrings.

## Revision log

- **Wave 1 (base `241a496`):** Independent static security review completed;
  H1–H3, M1–M8, L1–L10, and positive-control observations recorded; findings
  accepted by lead and remediation assigned (Agent 1: H3/M1/M3 auth/L7; Agent 2:
  H1/H2/M2/M3 stored/M4; lead: M5/M6/M7/M8/L4/L5; residuals L6/L8/L9/L10).
  No implementation files edited; no builds/tests/live auth run by Agent 5.
- **Wave 2 (base `241a496` + integrated diff):** Document created; owners
  implemented H1–H3/M1–M8/L4/L5/L7 and redaction/truncation; Agent 5 reviewed
  integrated diff.
- **Wave 3 (post-integration, static):** Independent review completed; H1–H3,
  M1–M5, M7, L4/L5/L7, redaction-before-truncation verified resolved; M6 code
  resolved but six `tests/cli.rs` help assertions broken (N-H1, flagged to
  lead immediately); M8 Unix resolved with Windows debug residual; new N1–N7
  classified; contract matrix and residual risks updated. No implementation
  files edited by Agent 5; no builds/tests/live auth/keyring inspection run by
  Agent 5.
- **Wave 4 (final verification, read-only):** Reviewed fixes for N-H1 (tests/cli
  help privacy assertions updated), N1 (device expiry cap 1..86400 + GUI clamp),
  N3 (non-string stored client_id rejected), M8 (Unix 0600 + symlink dir
  rejection; Windows debug ACL residual), M6/N5 (help privacy; unused helper
  removed), L10 (generic avatar warning). No new Critical/High issues; H1–H3,
  M1–M8 (Unix), L4/L5/L7/L10, N-H1/N1/N3 resolved; residuals L1/L2/L3/N2/N4/
  N6/N7/L6/L8/L9 documented. Lead-reported local gates pass; hosted CI/live/
  physical verification still pending. Only `docs/AUDIT-M2.1.md` edited by
  Agent 5.
- **Post-integration (owner report):** Project owner confirmed live Microsoft
  authentication on Linux x86_64 with the bundled public client ID. This
  resolves the previous live-auth milestone blocker; automatic token rotation,
  GUI sign-in, custom client-ID override precedence, authenticated Minecraft
  launch, portable/offline-mode live checks, Linux aarch64, and Windows/macOS
  live authentication remain unverified. Docs updated; no implementation
  changes.
