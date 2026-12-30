# SigilNest authentication and accounts (M2.1)

Status: **M2.1 implementation**. Automated verification uses deterministic local fixtures, mock endpoints, and a debug-only keyring test backend. The project owner has confirmed live Microsoft authentication on Linux x86_64 with the bundled public client ID (reported by the owner; not re-executed by agents or CI). GUI sign-in, automatic token rotation, custom client-ID override precedence, authenticated Minecraft launch/in-game login, portable/offline-mode live checks, Linux aarch64, and Windows/macOS live authentication remain unverified (see [Owner-controlled live verification checklist](#owner-controlled-live-verification-checklist-af)); Windows/macOS physical desktop verification remains deferred to M4.4.5.

This document covers the Microsoft OAuth device-code flow, bundled and custom client ID configuration, credential storage, refresh/re-authentication, account migration, CLI/GUI behavior, troubleshooting, and the live verification checklist. Offline-mode launch rules and cached offline eligibility are documented in [docs/OFFLINE.md](OFFLINE.md); architecture decisions are in [docs/ARCHITECTURE.md](ARCHITECTURE.md) (ADR-008).

## Quick start (zero configuration)

SigilNest ships with its official public OAuth client ID, so ordinary sign-in requires no Entra setup, no client secret, and no configuration file.

CLI:

```sh
sigilnest login
sigilnest accounts status
sigilnest accounts
sigilnest plan latest --dry-run
sigilnest launch latest
```

`sigilnest login` requests a Microsoft device code, prints the verification URL and short user code, and waits while you complete sign-in in a browser on any device. It then runs Xbox Live, XSTS, Minecraft Services login, Minecraft ownership, and profile verification before saving the account. The public output lines are preserved:

```text
Minecraft ownership: verified
Signed in as <name> (<uuid>).
Active account selected.
```

No tokens are printed. Cancelling (Ctrl+C), declining, or letting the code expire leaves no account or partial credential behind.

GUI:

1. Open `sigilnest gui`.
2. Go to **Settings → Accounts** and choose **Add Microsoft Account** (primary action).
3. The **Sign in with Microsoft** dialog shows the device code, a **Copy Code** button, an **Open Browser** button, an expiration countdown, progress status, **Cancel Sign-in**, and **Retry** after a failure.
4. Complete sign-in in the browser. The dialog closes with feedback after the account is saved and selected.

The optional client ID override is not needed for ordinary sign-in. It lives under **Settings → Advanced** as **Microsoft client ID override (optional)** (see [Custom client ID and resolution precedence](#custom-client-id-and-resolution-precedence)).

## Bundled official public client ID

The canonical bundled client ID is:

```text
5754860b-7eec-470b-9c2f-87a49f5e1160
```

- It is a **public identifier**, not a secret. It is defined in `rune/auth.rn` by `bundled_client_id()`.
- Never add a client secret, password, Graph permission, or remote authentication proxy. The flow is the public-client OAuth 2.0 device authorization grant with scopes `XboxLive.signin XboxLive.offline_access` in the `consumers` tenant.
- Ordinary login works with zero configuration and must never show "No Microsoft client ID is configured" or require Entra registration.
- The bundled ID belongs to SigilNest's own official application. Do not replace it with another launcher's client ID.

### Custom client ID and resolution precedence

Custom Microsoft Entra public client IDs remain supported for developers, testers, or users who prefer their own registration. The effective application ID is resolved in this order:

1. Non-blank `--client-id` flag (`sigilnest login --client-id ID`)
2. Non-blank `SIGILNEST_MICROSOFT_CLIENT_ID` environment variable
3. Non-blank legacy `GLYPH_MICROSOFT_CLIENT_ID` environment variable, **only** when the current `SIGILNEST_MICROSOFT_CLIENT_ID` is absent or blank
4. Non-blank `microsoft_client_id` in `<data_dir>/config.toml`
5. Bundled official ID (`5754860b-7eec-470b-9c2f-87a49f5e1160`)

Rules:

- Values are trimmed of surrounding whitespace. Absent, empty, or whitespace-only values mean "missing".
- Any selected explicit value must match the GUID form `xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx`. An invalid explicit override is an error and never silently falls back to the bundled ID.
- `config::validate` trims `microsoft_client_id`; whitespace-only is accepted as empty; config load/save normalizes the trimmed value.
- `config.microsoft_client_id = ""` is the default and means "use the bundled official ID".
- `accounts status` reports the effective application ID and its source (`flag`, `env`, `legacy_env`, `config`, or `bundled`). Diagnostics expose the same source via `auth::client_id_source()`.
- In the GUI, `config_state.microsoft_client_id` remains the raw configured override (`""` means default). **Settings → Advanced** contains the field labelled **Microsoft client ID override (optional)**, placeholder **Default (SigilNest)**, help text explaining that empty uses SigilNest's bundled public application, and a **Reset to Default** button that clears the field to `""` and saves.
- Each Microsoft account stores the validated `client_id` actually used for its login. Refresh uses that stored originating `client_id` when non-empty; legacy accounts with an empty stored `client_id` resolve using the current precedence; an invalid stored `client_id` is an error, never a silent replacement. A custom-ID account therefore continues to refresh with its originating registration, and is not silently switched to the bundled ID.

### Optional custom Entra application registration

Only needed if you want to use your own client ID instead of the bundled official one:

1. In the Microsoft Entra admin center, register a public-client application that supports personal Microsoft accounts (or accounts in any organizational directory and personal accounts). No client secret is needed.
2. Under **Authentication**, enable **Allow public client flows**. Device-code flow does not use a redirect URI.
3. No Microsoft Graph permissions are required.
4. Applications created after May 2023 must request Minecraft Java Edition API access at <https://aka.ms/mce-reviewappid> and wait for Mojang approval before Minecraft Services accepts the XSTS token. See [Minecraft Help: Java Edition Game Service API Review or Application Process](https://help.minecraft.net/hc/en-us/articles/16254801392141). The bundled official SigilNest application is the zero-configuration default; custom applications are not automatically approved.
5. Do not reuse another launcher's client ID.
6. Supply the application (client) ID through one of the supported overrides, for example:

```toml
# <data_dir>/config.toml
microsoft_client_id = "00000000-0000-0000-0000-000000000000"
```

```sh
SIGILNEST_MICROSOFT_CLIENT_ID=00000000-0000-0000-0000-000000000000 sigilnest login
sigilnest login --client-id 00000000-0000-0000-0000-000000000000
```

Verify the effective choice with `sigilnest accounts status` (application ID and source). To return to the bundled official application, clear `microsoft_client_id` to `""` (or use **Reset to Default** in Settings → Advanced) and remove/blank the environment/flag overrides.

## Account schema and migration

`<data_dir>/accounts.json` is schema 2. Legacy schema 1 files are normalized to schema 2 on load/save; no new required fields were added.

Microsoft account record fields:

| Field | Meaning |
| --- | --- |
| `account_type` | `"microsoft"` |
| `account_id` | Stable 32-hex account identifier |
| `uuid` | Normalized 32-hex Minecraft profile UUID |
| `name` | Minecraft profile name |
| `xuid` | Xbox user id from XSTS `DisplayClaims.xui[0].xid` (may be empty) |
| `user_type` | `"msa"` |
| `client_id` | Non-secret originating OAuth application GUID used for sign-in; may be `""` on legacy records |
| `minecraft_expires_at` | Unix expiry of the cached Minecraft access token (`0` when expired/missing or `needs_reauth`) |
| `owned_minecraft` | Whether Minecraft entitlement was verified |
| `needs_reauth` | Whether the refresh authorization is revoked/expired and sign-in again is required |
| `added_at` | Account creation timestamp |
| `skin_url` | Optional non-secret HTTP(S) profile skin URL (bounded, no control characters) |
| `skin_variant` | Optional `SLIM`/`CLASSIC` skin variant |

Offline local accounts are unchanged: `account_type: "offline"`, `client_id: ""`, never keyring-backed, never presented as Microsoft/verified ownership.

- `save_authenticated` stores the validated `client_id` actually used for login.
- `validate_account_entry` preserves/validates `client_id` (empty or GUID), `account_id`, `added_at`, `xuid`, `skin_url`, and `skin_variant`.
- `save_authenticated` and `save_reauthenticated` reload/merge the latest on-disk store when `accounts.json` already exists (ignoring a stale passed store for merge), so concurrent/stale callers do not overwrite newer accounts.
- `save_reauthenticated` targets an existing Microsoft account, requires the profile UUID to match, preserves `account_id`/`added_at`/`account_type`, clears `needs_reauth`, updates the session/record, and does **not** change the active account selection.

### Legacy Glyph data and keyring migration

- Default data-directory migration (`glyph`/`Glyph` to `sigilnest`/`SigilNest`) is unchanged and preserves accounts, config, assets, worlds, mods, and loader profiles; explicit `--data-dir`/environment overrides never trigger automatic migration. See [docs/REBRANDING.md](REBRANDING.md).
- Account records from legacy schema 1 gain `account_type: "microsoft"` and a stable `account_id` equal to their normalized profile UUID. Legacy Microsoft records may have `client_id: ""`; they resolve the effective client ID from current configuration/bundled default until re-authenticated or refreshed.
- Legacy keyring service `glyph-launcher` credentials are migrated to `sigilnest` on read: validate the legacy secret, write the new service, read it back and compare, and only then delete the legacy entry. If the keyring is unavailable/locked or write/readback fails, the legacy credential is preserved and no plaintext file is written. Logout clears both service entries.
- Offline accounts remain keyring-free during migration.

## Credential storage and security model

### OS keyring

Refresh tokens and Minecraft access tokens are stored only in the OS keyring through the minimal native `sigilnest::keyring` boundary (`keyring 4.2.0`, v1 API: Secret Service on Linux via D-Bus/zbus, Keychain on macOS, Credential Manager on Windows). There is no plaintext fallback.

- Keyring service names:
  - Normal installation: `sigilnest`
  - Portable installation: `sigilnest-portable-<sha256(portable_root)>`
  - Legacy migration source: `glyph-launcher`
- Account key: `account:<uuid>` (normalized 32-hex profile UUID).
- Session payload is JSON schema 1:

```json
{ "schema": 1, "refresh_token": "...", "minecraft_access_token": "..." }
```

Do not add `client_id` or other metadata to the keyring payload; `accounts.json` metadata is the source of truth. The parser stays tolerant of extra/absent optional fields but requires both token strings. Corrupt payloads produce a sanitized error asking the user to sign in again.

### macOS Keychain (M4.4.3)

M4.4.3 packages `SigilNest.app` as an ad-hoc-signed development build and uses
the existing `keyring 4.2.0` v1 `apple-native` backend (generic passwords in
the user's default Keychain). No new keychain dependency, Apple account,
certificate, or secret is added.

- **Bundled client ID preserved**: the official public client ID
  `5754860b-7eec-470b-9c2f-87a49f5e1160` remains the release default; the
  macOS workflow's release-default check requires `accounts status` to print
  the exact ID and source `bundled` with no token-like fields.
- **Service names**: normal macOS installs use `sigilnest` with account key
  `account:<uuid>`; legacy `glyph-launcher` entries are migrated in Rune only
  after validate, write-new, readback-verify, then delete (see above).
  Offline local accounts never touch the Keychain. There is no supported
  portable distribution mode for the macOS `.app`; portable service naming is
  inherited from the cross-platform launcher for unpacked layouts only.
- **Availability and errors**: `sigilnest::keyring::available()` only
  constructs an `Entry`; Keychain lock/denial errors surface on the first
  `set_secret`/`get_secret`/`delete_secret` operation and are mapped to
  sanitized `OS keyring operation failed: ...` errors (never secret material
  or plaintext fallback). Release builds ignore the debug
  `SIGILNEST_KEYRING_TEST_DIR` hook.
- **Disposable Keychain CI test**: `scripts/macos/test-keychain.sh` (invoked
  with `--app dist/macos/SigilNest.app` in `macos-package`) creates a
  disposable temporary Keychain (`$WORK/sigilnest-ci.keychain-db`), with a
  random password, temporarily makes it the default/search-list Keychain,
  restores the user's saved default Keychain/search list, and deletes the
  temporary Keychain in an `EXIT` trap. Through the packaged release binary
  it runs a synthetic Rune script (explicit `--rune-dir`/`--data-dir`
  developer overrides) against the unique service `sigilnest-ci-<nonce>` for
  available/write/get/update/delete/absence checks, confirms `accounts status`
  reports the bundled ID/source, and confirms offline accounts use no
  Keychain entries and production services `sigilnest`/`glyph-launcher` are
  untouched. Synthetic secrets are never printed or reported. The test runs
  only in trusted push/`workflow_dispatch` contexts (PR jobs record an
  explicit `SKIP` policy line); its M4.4.3 hosted run passed with 42 PASS /
  0 FAIL on arm64 (run `52758822967`, commit `30a39919`) and on the
  code-identical `3f7fa817` for x86_64 (run `52746004085`).
- **Ad-hoc CDHash ACL behavior (expected, not physically verified)**:
  macOS Keychain ACLs remember the accessing app's designated requirement.
  For an ad-hoc signature this is based on the build's CDHash, not a
  certificate or Team ID. Copying/relocating the same signed bundle keeps
  the CDHash; rebuilding, re-signing, or updating produces a new CDHash, so
  macOS may prompt for Keychain access or require re-approval after an
  update. This is expected behavior of ad-hoc signing, not a launcher bug.
  Do not weaken Keychain or Gatekeeper security to avoid prompts. A future
  Developer ID signature (not implemented; see
  [docs/MACOS-SIGNING.md](MACOS-SIGNING.md)) would use a stable
  certificate/Team-based requirement and should reduce prompts. Physical
  ACL/prompt behavior on a Mac is deferred to M4.4.5.
- **Live macOS sign-in** (device-code flow with a real account) is
  **deferred to M4.4.5**; automated fixtures and the no-network release-default
  check do not exercise real Keychain ACL prompts or Microsoft endpoints.

### Save ordering and failure behavior

- Credential writes use keyring write followed by readback verification, then `accounts.json`. A failed keyring write never produces a persisted login or account update.
- If saving `accounts.json` fails after the keyring write, the session entry is deleted (existing failure cleanup).
- `accounts.json` contains only non-secret metadata and remains owner-only (`0600` on Unix).

### Refresh-token rotation and early persistence

- If a refresh-token response returns a new refresh token, SigilNest immediately persists `{ "schema": 1, "refresh_token": "<new>", "minecraft_access_token": "" }` **before** any downstream Xbox/Minecraft call, so a later downstream failure cannot lose the rotated token. This early write occurs only when rotation occurred; the final save writes the full payload.
- A keyring failure during early persistence aborts with an error.
- If the response omits a refresh token, the previous refresh token is kept (rotation is optional).
- Downstream failure keeps the rotated token persisted and returns a sanitized error; it does not mark `needs_reauth` for temporary/downstream failures.

### Per-account synchronization lock

- Refresh and account mutation use an account-specific lock directory under `<data_dir>/accounts/.locks/<uuid>.lock` (normalized 32-hex UUID), built from existing `sigilnest::fs` primitives. Stale locks older than 600 seconds are recovered.
- The lock is acquired before the token exchange and released on every path. After acquiring the lock, the session is re-read; if another process already produced a valid token, that token is returned without a second refresh. Busy contention yields a clear error or a valid cached token, never a concurrent overwrite.

### Re-authentication vs temporary errors

- `accounts::is_reauth_error(error)` is true for refresh-token `invalid_grant`, "expired or revoked", `interaction_required`, `consent_required`, `authorization_declined`, and "authorization was denied". It is false for `invalid_client`, temporary network/5xx failures, and downstream profile/ownership failures.
- On a re-authentication error, SigilNest marks `needs_reauth = true`, sets `minecraft_expires_at = 0`, persists the account, and returns an error. It never silently downgrades to an offline account.
- `accounts::temporary_auth_error(error)` classifies transient failures. Explicit offline-fallback confirmation remains in the launch flow; cached offline play for a previously verified Microsoft profile is available without keyring access or refresh (see [docs/OFFLINE.md](OFFLINE.md)).

### Redaction and process boundaries

- Never print, log, or serialize access tokens, refresh tokens, `Authorization` headers, the OAuth `device_code`, or raw auth response bodies. The short-lived `user_code` appears only in the temporary interactive dialog/CLI prompt.
- `accounts.json` and `config.toml` are non-secret; a public `client_id` GUID is allowed in `accounts.json`.
- Launch dry-run and `plan` redact the access token as `<redacted>`. GUI launch logs are redacted before display and before `<instance>/logs/latest.log`. A real Minecraft launch must pass the Minecraft access token as a Java argument (unavoidable and documented); the refresh token never appears in arguments, files, environment variables, logs, or GUI JSON.
- Child process environments strip sensitive `SIGILNEST_*` and legacy `GLYPH_*` prefixes (including session credentials, client ID, keyring test directory, and auth test URL).
- Keyring errors are sanitized; no secret material appears in error strings.
- No client secrets, passwords, Microsoft Graph scopes, or remote authentication proxy are used.

### Debug vs release separation

Debug builds may evaluate test hooks; release builds never do:

- `SIGILNEST_AUTH_TEST_BASE_URL` (legacy `GLYPH_AUTH_TEST_BASE_URL`) overrides auth endpoints only when `platform::is_debug_build()` is true. Production endpoints are fixed HTTPS URLs; `http://` verification URIs are accepted only for local mock servers when the debug endpoints mark `is_test == true`. `file:`, `javascript:`, and other schemes are always rejected.
- `SIGILNEST_KEYRING_TEST_DIR` (legacy `GLYPH_KEYRING_TEST_DIR`) selects a debug-only file-backed keyring test backend. Release builds always use the OS keyring and ignore the hook.
- Test hooks are stripped from child environments.

### Portable limits

Portable mode stores data under `<exe-dir>/data` and derives the keyring service name from the portable root hash. Tokens are never written into portable files or plaintext configuration; they remain in the OS keyring. Moving or copying the portable folder changes the namespace and can require signing in again; copying to another computer/user profile also requires re-authentication. Local offline accounts in portable `accounts.json` remain usable without a system keyring.

## Sign-in and refresh lifecycle

### Endpoints and chain

- Microsoft identity platform device flow: `https://login.microsoftonline.com/consumers/oauth2/v2.0/devicecode` and `/token` (`consumers` tenant, scopes `XboxLive.signin XboxLive.offline_access`).
- Xbox Live user authentication: `https://user.auth.xboxlive.com/user/authenticate`.
- XSTS authorization: `https://xsts.auth.xboxlive.com/xsts/authorize` with relying party `rp://api.minecraftservices.com/` and `SandboxId=RETAIL`; XUID comes from `DisplayClaims.xui[0].xid`.
- Minecraft login: `https://api.minecraftservices.com/launcher/login` with fallback to `/authentication/login_with_xbox` on 404/405.
- Ownership: `/entitlements/license?requestId=<v4 UUID>` with fallback to `/entitlements/mcstore`.
- Profile: `/minecraft/profile`.

### Device-code polling and validation

- The server `interval` is honored and clamped to 1–300 seconds. `authorization_pending` keeps polling; `slow_down` increases the interval by 5 seconds; declined, expired, and other mapped errors return; polling times out at expiry.
- Cancellation is checked before and after each request and during each second of sleep.
- Device responses validate required fields, positive expiry (at most 86,400 seconds), interval clamp, control-character rejection, and bounded lengths. Production verification URIs must be `https://`; `http://` is allowed only for local mock servers under debug endpoints.
- Temporary transport/service errors return sanitized errors; raw response bodies are never surfaced.

### Login and re-authentication

- `login` runs device flow, exchanges the Microsoft token through Xbox Live/XSTS/Minecraft, verifies ownership and profile, stores the session and account, caches the skin avatar when available, and selects the active account. It requires the full chain to succeed; Ctrl+C/decline/expiry leave no account behind.
- `accounts reauthenticate <account>` runs device-code sign-in targeting an existing Microsoft account. It requires the resulting profile UUID to match the target account, updates that account's session/record, clears `needs_reauth`, preserves `account_id`/`added_at`/`account_type`, and does not change the active selection. A mismatch is an error and leaves the store unchanged.
- `accounts refresh <account>` forces a refresh-token exchange (ignoring cached access-token validity), updates profile/skin/status, and prints a sanitized refreshed summary. Offline accounts are rejected with a clear error.

### Launch session resolution

- Offline accounts and `needs_reauth` Microsoft accounts are errors for online launch.
- A stored Microsoft session is loaded from the keyring. If the Minecraft access token is non-empty and `minecraft_expires_at > now + 300`, it is used from cache.
- Otherwise, refresh runs: resolve the account's originating client ID, exchange the refresh token (keeping the previous refresh token if rotation is omitted, and persisting a rotated token immediately), then run Xbox/XSTS/Minecraft login, ownership, and profile verification.
- The profile id must equal the account UUID; mismatch returns an error without overwriting the account.
- The final session payload is saved before updating the account record (`name`, `xuid`, `owned_minecraft`, `minecraft_expires_at`, `needs_reauth = false`, `client_id` used, skin fallback to the existing value when refreshed skin is empty, preserving `added_at`/`account_id`/`account_type`).
- Missing profile is a hard login failure; empty entitlements are recorded and warned (Xbox Game Pass may still have a profile).

## CLI commands

| Command | Behavior |
| --- | --- |
| `sigilnest login [--client-id ID]` | Zero-config device-code sign-in using the bundled official ID unless overridden. Preserves `Minecraft ownership: verified`, `Signed in as <name> (<uuid>).`, and `Active account selected.` Output contains only public profile data, never tokens. |
| `sigilnest accounts status` | Prints effective Microsoft application ID and source, account count, and the active account summary (`Active account: <name> (<uuid>)` or `Active account: none`), including `Account type`, `Status`, `Minecraft owned`, `Re-authentication required`, and `Offline ready` when active. Works with a fresh empty data directory, no network, and no keyring availability call; never prints tokens. |
| `sigilnest accounts` / `accounts list` | Lists accounts with type/status/offline eligibility and marks the active account. |
| `sigilnest accounts info <account>` | Shows non-secret state for one account. |
| `sigilnest accounts select <account>` | Sets the active account. |
| `sigilnest accounts add-offline <username>` | Creates a local-only offline profile (no keyring). |
| `sigilnest accounts rename <account> <new-username>` | Renames an offline account, updating its derived UUID while preserving stable id/worlds. |
| `sigilnest accounts remove <account>` | Removes local metadata (and Microsoft keyring credentials for Microsoft accounts). |
| `sigilnest accounts refresh <account>` | Forces a Microsoft refresh and prints a sanitized summary (`Refreshed <name> (<uuid>).`, `Status: ...`, and ownership verification/warning); offline accounts error. |
| `sigilnest accounts reauthenticate <account>` | Device-code sign-in targeting an existing Microsoft account; requires profile UUID match; clears `needs_reauth`; prints `Signed in again as <name> (<uuid>).` and does not change active selection; mismatch leaves the store unchanged. |
| `sigilnest logout [account] [--all]` | Removes selected/active Microsoft keyring credentials (or local metadata); `--all` removes all accounts. |
| `sigilnest launch <instance> [--dry-run] [--offline]` | Uses the active account by default; `--offline`/`offline_mode` follow [docs/OFFLINE.md](OFFLINE.md); dry-run redacts the access token. |
| `sigilnest plan <instance> [--offline]` | Redacted launch plan. |

`accounts status` output contract (first two lines are asserted by CI):

```text
Microsoft application ID: <effective-id>
Microsoft application ID source: <flag|env|legacy_env|config|bundled>
Accounts: <n>
Active account: <name> (<uuid>)
Account type: <microsoft|offline>
Status: <status>
Minecraft owned: <bool>
Re-authentication required: <bool>
Offline ready: <bool>
```

When no active account exists, the summary prints `Accounts: <n>` followed by `Active account: none`. A fresh empty data directory with no overrides reports the bundled ID, source `bundled`, `Accounts: 0`, and `Active account: none`. CI asserts the exact first two lines.

`--help` and version output must not expose user configuration or credentials.

## GUI behavior

- **Settings → Accounts** no longer asks for a client ID in the ordinary flow. It provides the account manager: **Add Microsoft Account** (primary), **Add Offline Account**, **Switch account**, **Reauthenticate** for Microsoft accounts (labelled **Sign In Again** when `needs_reauth`), **Refresh** for Microsoft accounts, and **Remove / Sign Out**. Offline rename/remove and avatars are preserved. The account list shows type, status, ownership/offline readiness, and `needs_reauth`.
- **Settings → Advanced** holds **Microsoft client ID override (optional)** with placeholder **Default (SigilNest)**, help text that empty uses SigilNest's bundled public application, and **Reset to Default** (sets the field to `""` and saves). Obsolete copy about approval or no bundled client ID is removed.
- **Login dialog**: heading **Sign in with Microsoft**, clear instructions, large monospace device code, **Copy Code**, **Open Browser**, expiration countdown, waiting/progress status, **Cancel Sign-in**, and **Retry** on failure. Retry keeps the dialog open after failure. Closing/cancelling requests cancellation; no partial account is saved; duplicate operations are prevented by worker-busy state and disabled controls. Success closes the dialog with feedback.
- Progress status strings emitted by Rune: "Requesting Microsoft device code...", "Waiting for Microsoft authorization...", "Connecting to Xbox Live...", "Connecting to Minecraft...", "Verifying Minecraft ownership...", "Loading Minecraft profile...", "Saving account...".
- The device-code expiry countdown uses `ui::device_code(verification_uri, user_code, expires_in)` and `login-expires-in` (seconds remaining, `0` = none), decremented by the GUI timer while the dialog is open. **Copy Code** uses `sigilnest::platform::copy_to_clipboard(text)` and copies only the temporary device code.
- **Bottom-left account selector** shows active avatar, username, account type, status, and switching controls; offline behavior and fallback artwork remain intact.
- GUI JSON actions include existing `state`, `account_select`, `account_logout`, `account_login`, `account_add_offline`, `account_rename`, `avatar_cache`, etc., plus `account_refresh` `{selector}` and `account_reauthenticate` `{selector}`. Account state summaries and the top-level account include `needs_reauth` (bool). `config_state.microsoft_client_id` remains the raw override (`""` = default). Tokens and `Authorization` headers never enter GUI JSON, properties, or logs.
- Theme/responsive/accessibility behavior is preserved: dark/light/system, accents, translucency, layouts at 900x620, 1000x720, 1120x760, and 1280x800, keyboard navigation/focus/Enter/Escape, accessible button names, and no clipped status text.

## Cross-platform test matrix (fixtures vs live)

Automated tests use deterministic synthetic credentials, mock HTTP endpoints, and the debug-only keyring test backend; they never use real Microsoft accounts, tokens, or network services.

| Platform | Automated M2.1 coverage | Live verification |
| --- | --- | --- |
| Linux x86_64 | `tests/authentication.rs` via `cargo test --locked`; Rune self-tests; release-default `accounts status` check in `ci.yml`; optional native Secret Service unit | Owner-confirmed live authentication with bundled ID on Linux x86_64; GUI, automatic rotation, custom-ID override, portable/offline-mode, and authenticated launch checks unverified |
| Linux aarch64 | Same automated platform job in `ci.yml` | Live authentication unverified (no owner live run recorded) |
| Windows x86_64 | `cargo test --locked` in `ci.yml` and `windows.yml`; release-default `accounts status` check in `ci.yml`; synthetic native Credential Manager roundtrip in `windows.yml` | Live authentication unverified; physical desktop deferred to M4.4.5 |
| Windows aarch64 | Same automated platform job in `ci.yml` | Live authentication unverified; physical desktop deferred to M4.4.5 |
| macOS aarch64 | `cargo test --locked`; release-default `accounts status` check in `ci.yml`; M4.4.3 disposable `test-keychain.sh` roundtrip in trusted `macos.yml` contexts — Native CI verified 42 PASS / 0 FAIL (run `52758822967`, commit `30a39919`) | Live authentication unverified; physical Keychain/sign-in deferred to M4.4.5 |
| macOS x86_64 | `cargo test --locked`; release-default `accounts status` check in `ci.yml`; M4.4.3 disposable `test-keychain.sh` roundtrip in trusted `macos.yml` contexts — Native CI verified 42 PASS / 0 FAIL on code-identical `3f7fa817` (run `52746004085`) | Live authentication unverified; physical Keychain/sign-in deferred to M4.4.5 |
| MSRV Rust 1.95 | `cargo check --locked --all-targets` compiles the library and integration test targets, including `tests/authentication.rs` | Not applicable (compile-only job) |

The release-default CI step runs the release binary `accounts status` in a fresh temporary data directory with client-ID/debug-hook environment variables cleared. It asserts the bundled official ID and source `bundled`, and rejects token-like fields. It performs no network access, login, or keyring lookup.

M2.1 is implemented. Observed local test counts: 264 Rune self-test checks, 63 Rust unit tests, 20 authentication integration tests, and 31 CLI integration tests; local fmt, Clippy `-D warnings`, release build, MSRV 1.95 check, Linux native smoke (26 pass / 1 optional GUI skip), actionlint+ShellCheck, PowerShell parse, and `git diff --check` passed. Hosted CI runs `52676954242` (commit `7e06b73`) and `52682843841` (post-merge commit `50b177a`) passed all seven jobs (MSRV 1.95, Linux/Windows/macOS x86_64/ARM64) and all six artifacts were checksum-verified; results and run IDs are recorded in [README.md](../README.md), [AGENTS.md](../AGENTS.md), [ROADMAP.md](../ROADMAP.md), and [docs/CI.md](CI.md). The project owner has confirmed live Microsoft authentication on Linux x86_64 with the bundled public client ID; automatic token rotation, GUI sign-in, custom client-ID override precedence, authenticated Minecraft launch, portable/offline-mode live checks, Linux aarch64, and Windows/macOS live authentication remain unverified, and physical Windows/macOS verification remains deferred to M4.4.5.

## Troubleshooting

| Symptom | Cause / resolution |
| --- | --- |
| Invalid Microsoft client ID error | An explicit override (bad `--client-id`, environment variable, or `config.toml` GUID) is malformed. Fix the value or clear it to fall back to the bundled official ID. Ordinary login never requires a client ID and must not show "No Microsoft client ID is configured". |
| `invalid_client` | A custom Entra application is misconfigured (for example, wrong account type or public client flows disabled). Use the bundled ID (clear overrides) or fix the custom registration. |
| Device code expired or authorization declined | Run `sigilnest login` / **Sign In Again** again. The dialog's countdown shows remaining time; **Retry** restarts after failure. No partial account is saved. |
| Missing Xbox profile / no Xbox account | Sign in with a Microsoft account that has an Xbox profile; create one at Xbox if needed. |
| Xbox restriction / XSTS errors | Known `XErr` conditions include banned account, guardian/family restrictions, no Xbox account, terms-of-service acceptance, region/age/playtime limits, and child/family accounts. Use an eligible adult account and follow the Xbox message. |
| `Minecraft ownership: not verified` / missing entitlement | The signed-in account does not own Minecraft Java Edition (or Game Pass entitlement is not visible). For a custom Entra application, also verify Mojang API approval at <https://aka.ms/mce-reviewappid>. |
| Missing Minecraft profile | Login fails closed rather than saving an incomplete account; confirm the account has a Minecraft profile and retry. |
| Temporary failure (network/5xx) | Retry. Temporary failures do not mark `needs_reauth`; online launch may offer explicit offline fallback confirmation for a previously verified cached profile. |
| Account requires sign-in again (`needs_reauth`) | The refresh authorization expired or was revoked. Run `sigilnest accounts reauthenticate <account>` (GUI **Sign In Again**). A cached Microsoft profile can still play offline without keyring access. |
| `accounts reauthenticate` profile mismatch | The signed-in Microsoft profile UUID does not match the target account. The store is unchanged; use the correct account or sign in as a new account. |
| Keyring unavailable or locked | Linux needs a working Secret Service/D-Bus session (desktop keyring unlocked); macOS needs Keychain access; Windows uses Credential Manager. SigilNest fails cleanly with a sanitized error and never writes plaintext tokens. Unlock/configure the keyring and retry. |
| Legacy `glyph-launcher` credential migration failed | The legacy credential is preserved; unlock the keyring and retry. Logout removes both legacy and new entries. |
| Offline mode blocks sign-in/refresh | `offline_mode=true` refuses `login`, `refresh`, `reauthenticate`, and network auth/avatar caching. Disable offline mode (`sigilnest config set offline_mode false` or Settings → General) to sign in; cached offline play and local offline accounts remain available. |
| Portable installation requires sign-in after move/copy | Portable keyring namespace is derived from the portable root path. Moving/copying the folder or user profile changes the namespace; sign in again. Tokens are never stored in portable files. |
| Debug test hooks appear ignored | Expected in release builds. `SIGILNEST_AUTH_TEST_BASE_URL` and `SIGILNEST_KEYRING_TEST_DIR` (and legacy `GLYPH_*`) are debug-only. |

## Owner-controlled live verification checklist A–F

These checks are for the project owner and are **not executed by agents or CI**. Never commit tokens, keyring exports, or personal account data. Record OS/version and observed results (redacted) only. **Owner-confirmed status (Linux x86_64, bundled ID):** live Microsoft authentication succeeded. All other scenarios below remain unverified unless explicitly marked.

### A. Release-default bundled ID (no env/config)

1. Build a release binary from the verified M2.1 commit.
2. In a shell, clear `SIGILNEST_MICROSOFT_CLIENT_ID`, `GLYPH_MICROSOFT_CLIENT_ID`, `SIGILNEST_AUTH_TEST_BASE_URL`, `GLYPH_AUTH_TEST_BASE_URL`, `SIGILNEST_KEYRING_TEST_DIR`, `GLYPH_KEYRING_TEST_DIR`, `SIGILNEST_DATA_DIR`, and `GLYPH_DATA_DIR`.
3. Run against a fresh temporary data directory:

```sh
sigilnest --data-dir <fresh-temp-dir> accounts status
```

Expected: exit 0; first two lines exactly:

```text
Microsoft application ID: 5754860b-7eec-470b-9c2f-87a49f5e1160
Microsoft application ID source: bundled
Accounts: 0
Active account: none
```

4. Set dummy `SIGILNEST_AUTH_TEST_BASE_URL`/`SIGILNEST_KEYRING_TEST_DIR` values and repeat; the release binary must still report the bundled ID/source and use the real OS keyring path (debug hooks ignored).

### B. Zero-config CLI sign-in (Linux, Windows, macOS)

**Status:** Owner-confirmed live Linux x86_64 authentication with the bundled client ID; GUI sign-in, other platforms, custom client-ID override precedence, and refresh/rotation remain unverified.

1. With no client ID configuration or overrides, run `sigilnest login` (optionally with `--data-dir <temp>`).
2. Complete device-code approval in a browser; verify the printed URL/code and that no client secret or Graph permission was needed.
3. Expected public output includes `Minecraft ownership: verified`, `Signed in as <name> (<uuid>).`, and `Active account selected.` No tokens are printed.
4. Run `sigilnest accounts status`: effective ID/source are bundled/bundled; the active account summary shows `Account type: microsoft`, `Status: ...`, `Minecraft owned: true`, `Re-authentication required: false`, and `Offline ready: ...`.
5. Inspect `<data_dir>/accounts.json`: non-secret metadata only (no tokens), owner-only permissions on Unix; keyring service `sigilnest` (or portable hash service), key `account:<uuid>`, payload schema 1 with refresh/Minecraft access tokens.
6. Run `sigilnest plan <instance> --dry-run` (or `launch --dry-run`) and confirm the access token is `<redacted>`.
7. Run `sigilnest logout <account>` and verify keyring entry and metadata are removed.

### C. Custom client ID precedence and Reset to Default

**Status:** Unverified live (fixture-tested only); custom client-ID precedence and Reset to Default have not been exercised against live Microsoft endpoints.

1. Configure a custom, Minecraft-approved public Entra client ID in `config.toml` as `microsoft_client_id`; run `accounts status` and expect source `config`.
2. Set `SIGILNEST_MICROSOFT_CLIENT_ID` to the same/different valid GUID; expect source `env`.
3. Unset the current variable and set legacy `GLYPH_MICROSOFT_CLIENT_ID`; expect source `legacy_env`. Confirm legacy is ignored when `SIGILNEST_MICROSOFT_CLIENT_ID` is set (including non-blank current value).
4. Pass `--client-id <guid>` to `login`; expect source `flag` in that flow.
5. Supply an invalid GUID via an explicit override; expect an actionable error and **no** fallback to the bundled ID.
6. In GUI **Settings → Advanced**, set the override, save, then use **Reset to Default**; confirm the field becomes empty, `config.toml` stores `""` (or normalized empty), and `accounts status` reports source `bundled`.
7. If an account was created with a custom client ID, run `accounts refresh <account>` and verify the originating custom registration is used (not silently replaced by the bundled ID).

### D. Refresh and re-authentication lifecycle

**Status:** Unverified live (fixture-tested only); automatic refresh-token rotation has not been exercised against live Microsoft endpoints.

1. With a signed-in Microsoft account, run `sigilnest accounts refresh <account>` and GUI **Refresh**; confirm profile/skin/ownership updates and a sanitized summary (no tokens).
2. If the token endpoint rotates refresh tokens, verify the rotated token is persisted immediately (a later downstream failure must not lose it) and the final payload is complete.
3. Revoke/expire the refresh token (or use an expired test account) and attempt refresh/online launch: expect a sanitized error, `needs_reauth = true`, `minecraft_expires_at = 0`, and GUI **Sign In Again** label.
4. Run `sigilnest accounts reauthenticate <account>` / GUI **Reauthenticate**; complete device flow; confirm the account updates, `needs_reauth` clears, and active selection is unchanged. Try a different Microsoft profile: expect a UUID mismatch error and no store change.
5. Simulate a temporary network/5xx failure: confirm `needs_reauth` is not set and online launch offers explicit offline fallback confirmation for a cached verified profile (never a silent downgrade).

### E. Real authenticated Minecraft launch (CLI and GUI)

**Status:** Unverified live (fixture/stub-Java tested only); authenticated Minecraft launch and in-game login have not been performed.

1. With an active Microsoft account, run `sigilnest launch <instance>` online; confirm the game reaches the main menu and can authenticate to an online-mode server/Realms (or otherwise verify in-game login).
2. Inspect CLI output, GUI logs, `logs/latest.log`, GUI JSON state, and `accounts status` for zero access/refresh tokens or `Authorization` headers; dry-run/plan must show `<redacted>`.
3. Confirm the Minecraft access token appears only in the Java child arguments (documented unavoidable), the refresh token appears nowhere in args/files/env/logs/GUI, and child environments strip sensitive `SIGILNEST_*`/`GLYPH_*` variables.
4. In the GUI, verify **Sign in with Microsoft** dialog behavior: Copy Code copies only the temporary code, Open Browser opens the validated HTTPS URL, countdown decreases, Cancel/expiry leaves no partial account, Retry keeps the dialog open after failure, and success closes with feedback. Verify bottom-left selector avatar/name/type/status and account manager actions.

### F. Cross-platform keyring, migration, portable, and offline

**Status:** Unverified live on Windows/macOS; Linux owner sign-in succeeded with the bundled ID, but cross-platform keyring migration, portable, and offline-mode live checks remain unverified.

1. On Linux (Secret Service), macOS (Keychain), and Windows (Credential Manager), verify sign-in storage, refresh, logout cleanup, and keyring-unavailable/locked error handling with no plaintext fallback.
2. Test legacy `glyph-launcher` credential migration: valid legacy entry is copied, readback-verified, then deleted; failed/unavailable migration preserves the legacy entry; logout removes both services.
3. Test portable mode: verify service `sigilnest-portable-<sha256(portable_root)>`, isolation from installed credentials, tokens absent from portable files, and re-authentication after moving/copying the portable folder or user profile.
4. Enable `offline_mode=true`: verify `login`, `refresh`, and `reauthenticate` are refused with the offline-mode error while local offline accounts and cached Microsoft offline play work without keyring access.
5. Confirm synthetic Windows Credential Manager CI test remains green (trusted contexts) and record observed results without secrets.
6. Confirm synthetic macOS Keychain test (`scripts/macos/test-keychain.sh`, disposable Keychain, service `sigilnest-ci-<nonce>`) remains green in trusted contexts and record observed results without secrets; also record the expected ad-hoc CDHash Keychain prompt after rebuilding/re-signing the app on a physical Mac (M4.4.5).

## Limitations

- Minecraft requires the access token as a Java argument; it is visible in the OS process table. SigilNest never logs it and redacts dry-run output, but cannot hide it from the process table.
- Live Microsoft authentication was owner-confirmed on Linux x86_64 with the bundled public client ID; automatic token rotation, GUI sign-in, custom client-ID override precedence, authenticated Minecraft launch, portable/offline-mode live checks, Linux aarch64, and Windows/macOS live authentication remain unverified and are not executed by agents/CI.
- Windows and macOS physical desktop, GUI, Credential Manager/Keychain, installer, and gameplay verification remain deferred to M4.4.5; hosted CI exercises automated fixtures and release-default checks. M4.4.3 adds an ad-hoc-signed macOS bundle and a disposable-Keychain CI test (trusted contexts; Native CI verified 42 PASS / 0 FAIL on arm64 `30a39919` and on code-identical `3f7fa817` for x86_64); ad-hoc CDHash Keychain ACL prompt behavior and live macOS sign-in are not physically verified.
- Keyring tokens rely on OS keyring protection; SigilNest does not add its own encryption layer. Headless Linux requires a working Secret Service/D-Bus session; there is no plaintext fallback.
- Keyring operations are synchronous Rune calls: CLI blocks during them and the GUI runs them on its dedicated worker thread, never the UI thread.
- Token validity is established through API responses; SigilNest does not perform independent server-side token introspection. Access-token expiry/refresh is handled locally with a 300-second safety window.
- Offline mode blocks SigilNest-controlled launcher network operations only; Minecraft, mods, and third-party loaders/processors are separate processes. See [docs/OFFLINE.md](OFFLINE.md).
- Access tokens/refresh tokens never appear in config, `accounts.json`, logs, GUI JSON, or error messages; do not add secrets to custom configuration or diagnostics.
