# Glyph Architecture

Status: M1 CLI proof of concept, M2 accounts implemented (real-account validation pending), M3 GUI implemented, and M3.1 launcher redesign implemented on Linux. This document records the architectural decisions and the Rust/Rune contract; update it before changing a significant boundary.

## 1. Principles

1. **Rune owns launcher behavior.** Version resolution, rule evaluation, dependency/library selection, download scheduling, retries, instance state, configuration, Java selection, launch argument construction, and CLI workflow live in `rune/`.
2. **Rust is a minimal host and native boundary.** Rust initializes the Rune VM, loads/compiles Rune sources, exposes small generic primitives that Rune does not provide, and bridges OS/security operations.
3. **Prefer existing Rune modules.** `rune-modules` `http`, `json`, `toml`, `time`, and Rune's `future` are used directly. Native code is added only for verified gaps (see `docs/RESEARCH.md` §2.3, §6).
4. **Fail closed on auth and integrity.** Real launches require a complete session; downloads are verified before atomic rename; token values are never logged.
5. **Boring, auditable dependencies.** Pin Rune `=0.14.2`; reuse `reqwest 0.12` (already required by `rune-modules::http`), `tokio`, RustCrypto `sha1`, `zip`, `regex`, tracing. Commit `Cargo.lock`.
6. **Independent GPL-3.0-only implementation.** No PrismLauncher code is copied; its architecture and format behavior are references only.

## 2. Decisions

### ADR-001: Rune-first boundary

- **Decision:** The binary's `main` only bootstraps the host. `rune/main.rn` exposes `pub async fn main(args, data_dir, launcher_version, launcher_name, mc_os, mc_arch, os_version)` and returns an exit code. All commands and launcher logic are Rune modules under `rune/`.
- **Consequences:** Packaging must ship `rune/` (resolved via `GLYPH_RUNE_DIR`, `--rune-dir`, cwd, exe-relative paths, or the compile-time manifest path). Rust changes require a documented Rune gap. Rune API churn affects `src/host.rs` and native module registration.

### ADR-002: License `GPL-3.0-only`

- **Decision:** Glyph is GPL-3.0-only.
- **Rationale:** PrismLauncher is GPL-3.0-only, and the Slint GUI is available under GPL-3.0-only. Rune (`MIT OR Apache-2.0`), Iced (`MIT`), and native dependencies are compatible. This avoids license ambiguity if behavior is reimplemented from PrismLauncher and allows Slint without the royalty-free/commercial path.

### ADR-003: GUI framework (M3 / M3.1, implemented)

- **Decision:** Slint `1.19.1` is the native GUI (`ui/`), with `src/gui.rs` as the Rust bridge and Rune `gui::dispatch` as the source of state/actions. The M3.1 shell is frameless (`no-frame: true`, `resize-border-width: 6px`) with a custom titlebar, `WindowMoveArea`, rounded charcoal surfaces, and original GPL-3.0-only SVG assets in `ui/assets/`.
- **Rationale:** GPL-3.0-only option, native compiled UI, small footprint, declarative layouts suited to instance lists/settings/log viewer, and a Rust host bridge with no Electron/Qt. Slint `1.19.1` requires Rust 1.95 and keeps the existing software renderer/winit feature set.
- **Consequences:** The Rust UI layer only renders state, projects redacted logs for presentation, and forwards user intents to Rune; it must not reimplement version resolution, launch args, auth policy, or downloads. Compositor blur/vibrancy is not assumed; surfaces are opaque. If a compositor ignores `no-frame`, its decorations appear above the custom toolbar and the window remains usable. SVG decoding is available transitively through Slint's winit backend; SVG files must be valid XML (no `//` comment syntax) and start with `<svg>`. Windows/macOS GUI behavior remains unverified.

### ADR-004: Host embedding and execution model

- **Decision:** `src/host.rs`:
  1. Sets up tracing (`GLYPH_LOG` or `RUST_LOG`, default `info`, stderr).
  2. Parses host-only `--rune-dir`; all other args are forwarded to Rune.
  3. Locates `rune/main.rn`, compiles it with `rune::prepare` (default `FileSourceLoader` resolving `mod name;` to `rune/name.rn`), emits diagnostics to stderr.
  4. Builds context with `rune_modules::default_context()` plus `native::install_all`.
  5. Creates `Vm` with `Arc<RuntimeContext>` and `Arc<Unit>`, executes `main` via `send_execute(["main"], (7 args)).async_complete().await`, converts `VmResult` with `.into_result()`, and interprets the returned `i64` as the process exit code.
- **Host info:** data dir (from `GLYPH_DATA_DIR` or platform default), launcher version (`CARGO_PKG_VERSION`), launcher name (`Glyph`), Minecraft OS (`macos`→`osx`), normalized Minecraft arch (`x86_64`, `x86`, `arm64`, `arm32`), and detected OS version (for rule evaluation).
- **Why `send_execute` + `async_complete`:** Rune `http`, `time::sleep`, and `future::join` are async; `send_execute` returns a `Send` execution that runs on Tokio's multi-thread runtime. `#[tokio::main]` in `src/main.rs` provides the reactor.

### ADR-005: Minimal native module surface

All native modules install under `glyph::*` using `Module::with_crate_item`. Sync functions use borrowed parameters where possible to avoid Rune's owned-argument take behavior.

| Module / function | Contract | Why native |
| --- | --- | --- |
| `glyph::fs::join_path(base, child) -> String`; `parent_dir`, `file_name` | Cross-platform path composition. | Rune has no path module; concatenation is not portable on Windows. |
| `glyph::fs::{read_to_string, write_string}` | Read UTF-8; atomic write via sibling temp file + rename (creates parent dirs). | `rune_modules::fs` only provides async `read_to_string`. |
| `glyph::fs::{exists, is_file, is_dir, create_dir_all, list_dir, remove_file, remove_dir_all, rename, canonicalize, file_size}` | Generic filesystem primitives. `list_dir` returns sorted full paths. | Required for cache/instance/layout management. |
| `glyph::crypto::{sha1_string, sha1_file}` | SHA-1 hex digest using RustCrypto `sha1 0.11` (streamed for files). | No crypto module in Rune; Mojang metadata mandates SHA-1. |
| `glyph::util::regex_is_match(pattern, text) -> Result<bool>` | Regex match; invalid pattern returns error. | No regex module in Rune; needed for legacy `os.version` rules and strict id validation. |
| `glyph::net::download(url, dest, expected_sha1, expected_size, timeout_secs)` (async) | Shared `LazyLock<reqwest::Client>`, no gzip decompression, `Accept-Encoding: identity`, connect timeout 15s, per-request timeout (clamped 1–3600s), streaming chunks into a sibling temp file while hashing, enforce expected size and SHA-1, atomic rename. Returns bytes written. | Rune `http` has no timeout configuration or streaming-to-disk verification; assets are large. |
| `glyph::archive::extract_zip(archive, destination, exclude_prefixes)` | Safe extraction: rejects absolute paths, drive prefixes, backslashes, `..`, `.` components; enforces 20,000 entries and 1 GiB uncompressed limit; skips configured prefixes; returns extracted count. | No archive module in Rune; downloaded metadata is untrusted. |
| `glyph::platform::java_candidates()` | Enumerates candidate Java executables from `GLYPH_JAVA_HOME`, `JAVA_HOME`, `PATH`, and OS roots (`/usr/lib/jvm`, `/usr/java`, `/opt`, SDKMAN/ASDF/JDK dotdirs, macOS `/Library/Java/...`, Windows common install dirs). Bounded depth (4), 256 candidates, skips symlink recursion. No version logic. | OS installation discovery is platform-specific integration. |
| `glyph::platform::{path_separator, now_unix}` | `;` vs `:` for classpath; Unix timestamp for instance metadata. | OS primitives. |
| `glyph::process::run_captured(program, args, cwd, env)` (async) | Runs with piped stdio, optional cwd, `KEY=VALUE` env entries, removes all `GLYPH_MINECRAFT_*` auth env vars. Returns `(code, success, stdout, stderr)` strings. | Rune `process::Command` lacks `current_dir`/environment methods; Java probe needs captured text. |
| `glyph::process::run_inherited(program, args, cwd, env)` (async) | Runs with inherited stdio for interactive game console/log output; same cwd/env/auth stripping; returns exit code. | Same gap; real launch and `process-test` need inherited console I/O. |
| `glyph::auth::session_from_env()` | Returns `Some((access_token, uuid, username, xuid, user_type, client_id))` only when token, UUID, and username are non-empty; defaults `user_type=msa`, xuid/client_id empty. Values are never logged. | Temporary M1 session source; future auth flow will move to Rune + secure storage. |
| `glyph::log::{debug, info, warn, error, eprintln}` | Bridges Rune logging to host tracing (stderr) and plain stderr output. | Rune std has `println!` but no `eprintln!`; structured host logging required. |

Non-goals for native M1: launcher policy, rule evaluation, metadata parsing, Java selection, download scheduling, config, instance management, launch args, GUI.

**Post-M1 audit amendments (2026-12-27, see `docs/AUDIT-M1.md`):**

- `src/host.rs` no longer searches the current working directory for `rune/main.rn`; it uses `GLYPH_RUNE_DIR`/`--rune-dir`, executable-relative locations (`rune`, `../share/glyph/rune`, `../rune`, `../../rune`), and the manifest path only in debug builds.
- Rune `http` was replaced for metadata transport by `glyph::net::request`, a 5-argument native generic GET/POST primitive with a 16 MiB response cap, 1–3600 s timeout clamp, strict header validation, and no body/header logging; Rune still owns manifest logic, retry policy, caching, and parsing. `glyph::net::form_encode` encodes OAuth form bodies. `rune-modules` features were narrowed to `core/io/fmt/time/json/toml`.
- `glyph::fs::write_string` uses exclusive (`create_new`) temporary files, fsync before rename, and backup/restore on rename failure. `glyph::net::download` uses exclusive temp files and retains its streaming size/SHA-1 verification.
- `glyph::archive::extract_zip` rejects absolute/traversal paths, colons and control bytes anywhere, Windows reserved/trailing names, symlink entries, duplicate/existing output files; it verifies copied bytes against declared size.
- `glyph::process::run_captured` takes a fifth `timeout_secs` argument and enforces a 1–300 s timeout and 64 KiB per-stream output cap. `rune/java.rn` passes 10 s and rejects nonzero `java -version` exits.
- Version metadata cache is verified against the manifest SHA-1/id before use; `${auth_session}` is `token:<access_token>:<uuid>` (redacted in dry-run); legacy native extraction preserves modern `natives/`, swaps atomically via backup/restore, recovers interrupted swaps, and is re-run before real legacy launches.
- `download_all` reports all successful files as verified; regression tests cover these changes (25 Rust unit, 8 CLI integration, 66 Rune checks at the M1 audit boundary).
- M2 native additions: `glyph::keyring::{set_secret,get_secret,delete_secret,available}` (OS keyring via `keyring 4.2.0`; debug-only env-gated test backend), `glyph::platform::{random_uuid_v4,env_var,is_debug_build}`, `glyph::fs::set_private_permissions`, and `glyph::net::form_encode`. Authentication protocol/account logic remains in `rune/auth.rn` and `rune/accounts.rn`.
- M3 native additions: `glyph::ui::{log,progress,status,cancel_requested,active}` event/cancel bridge; `glyph::fs::{copy_tree,read_tail,is_symlink}`; `glyph::process::run_streaming` (redaction values/log path supplied by Rune). `ui/main.slint` + `src/gui.rs` host Slint and call Rune `gui::dispatch`; policy remains in Rune.
- M3.1 native additions: `glyph::platform::{executable_path,open_path}` exposes the launcher executable path and opens a validated path/URL via `xdg-open`, `open`, or `explorer`; `glyph::fs::set_executable` sets `0755` on Unix; `glyph::ui::device_code(uri, code)` emits the device-code event. The Rust login-dialog callback calls a narrow `native::platform::open_http_url` boundary helper when opening the already-validated verification URL while the single Rune worker is busy polling; both Rune `auth::parse_device_response`/`gui::action_open_url` and the native helper reject non-HTTP(S) and control characters. No launcher policy moves into Rust.

### ADR-006: Data directory and on-disk layout

Default data directory:

- Linux: `$XDG_DATA_HOME/glyph` or `$HOME/.local/share/glyph`.
- macOS: `$HOME/Library/Application Support/Glyph`.
- Windows: `%APPDATA%\Glyph` or `%USERPROFILE%\AppData\Roaming\Glyph`.
- Override: `GLYPH_DATA_DIR` (host) or `--data-dir <path>` (Rune global option); tests use the override.

Layout (paths are derived in Rune from `data_dir` and canonicalized when writes are needed):

```text
<data_dir>/
  config.toml
  accounts.json           # non-secret account metadata (0600 on Unix); tokens in OS keyring
  meta/
    version_manifest_v2.json
    versions/<version_id>.json
  libraries/<maven artifact path>
  assets/
    indexes/<asset_index_id>.json
    objects/<hash[0..2]>/<hash>
    log_configs/<logging_file_id>
  versions/<version_id>/client.jar
  instances/<instance_name>/
    instance.json
    minecraft/            # game directory (--gameDir), cwd for launch
    natives/              # legacy native extraction + modern subdirs java/jna/lwjgl/netty
    logs/latest.log       # redacted GUI launch output; latest-log viewer reads a bounded tail
```

- Configuration keys (TOML): `manifest_url`, `resource_base_url`, `download_concurrency` (1–64, default 16), `download_retries` (0–10, default 3), `http_timeout_secs` (1–300, default 30), `download_timeout_secs` (1–3600, default 300), `java_path` (default empty), `microsoft_client_id` (default empty; Entra app ID in GUID form), `jvm_args` (array of strings; if non-empty, replaces `default-user-jvm`), `verify_on_launch` (default true).
- Instance names, version ids, asset index ids, logging ids are validated against `^[A-Za-z0-9._-]+$` and rejected if `.`/`..` or empty.
- Artifact relative paths are validated for no leading `/`, no `\`, no `:`, no control bytes, and no empty/`.`/`..` components before joining under `libraries/`.
- `instance.json` fields: `schema` (1), `name`, `version_id`, `version_type`, `main_class`, `assets_index_id`, `java_required`, `java_path`, `java_major`, `created_unix`, `jvm_args`, `window_width`, `window_height`. `created_unix` and settings are preserved on reinstall. Per-instance non-empty `jvm_args` override global `jvm_args`; CLI `--java` > per-instance `java_path` > global config `java_path` > discovery.

### ADR-007: Rune module map and data flow

```mermaid
flowchart TD
    Main["main.rn<br/>global args, dispatch, errors"] --> Commands["commands.rn<br/>CLI workflows"]
    Commands --> Config["config.rn"]
    Commands --> Java["java.rn"]
    Commands --> Manifest["manifest.rn"]
    Commands --> Metadata["metadata.rn"]
    Commands --> Download["download.rn"]
    Commands --> Instance["instance.rn"]
    Commands --> Launch["launch.rn"]
    Commands --> SelfTest["selftest.rn"]
    Java --> Rules["rules.rn"]
    Metadata --> Rules
    Metadata --> AssetPlan["asset index -> object plan"]
    Download --> Metadata
    Launch --> Metadata
    Launch --> Rules
    Launch --> Instance
    Launch --> Java
    Manifest --> Remote["remote.rn"]
    Remote --> NativeRequest["glyph::net::request (bounded 16 MiB)"]
    Download --> NativeNet["glyph::net::download"]
    Download --> NativeArchive["glyph::archive::extract_zip"]
    Commands --> NativeFs["glyph::fs"]
    Java --> NativePlatform["glyph::platform::java_candidates"]
    Java --> NativeProcess["glyph::process"]
    Launch --> NativeProcess
    Launch --> NativeAuth["glyph::auth::session_from_env"]
    Launch --> NativeFs
```

Module responsibilities:

- `util.rn`: required/optional field accessors, type coercion, id/path validation, URL join, string helpers, byte formatting, separator join.
- `config.rn`: defaults, load/merge/validate/save (`toml` module + `glyph::fs`).
- `remote.rn`: bounded native HTTP fetch with Rune-owned status/validate/retry/backoff; returns response text (Rune `http` was removed in the audit).
- `rules.rn`: Mojang rule evaluation: non-empty rules start disallowed; matching `os` (`name`, `arch`, `version` regex, `versionRange` `[min,max)`) and `features` conditions; argument entry evaluation. Empty/absent rules allow.
- `java.rn`: `release` file parsing (falls back to `java -version` via `run_captured`), version major parsing (`1.8.0_x`→8, `25.0.x`→25), deduped discovery, exact-major preference then smallest compatible major, highest major when no requirement; clear failure with detected majors.
- `manifest.rn`: manifest cache/refresh, latest resolution, id validation, version metadata fetch with SHA-1 check, offline cached version loading.
- `metadata.rn`: validate version metadata; resolve active libraries/classifiers; classpath order (libraries in metadata order, client jar last); download plan entries (`kind`, `url`, `path`, `sha1`, `size`); logging config; asset index object plan with dedup by hash path and resource base URL; base/asset download collection; legacy native jar list; instance metadata version validation.
- `download.rn`: existing file check (size + SHA-1), bounded-concurrency batches using `future::join` over Rune Vec of futures, retries with backoff, progress logs, summary; full verify mode; native extraction to `natives/` (temp dir then replace).
- `instance.rn`: name/metadata validation, path derivation, load/save/list, settings validation/update, copy/import/delete with staged copies and safe tree copying, latest-log path/tail read.
- `installer.rn`: shared version resolve/plan/download/native-extract/Java-select/instance-save workflow used by CLI `install`/`instance create` and GUI; shared verify workflow.
- `launch.rn`: token construction (redacted placeholders for dry-run), placeholder substitution, per-instance/global JVM args, `default-user-jvm`, logging, `arguments.jvm`/`arguments.game` or legacy `minecraftArguments`, quick-play validation/features/legacy server fallback, classpath join, natives subdirs, session validation.
- `launch_flow.rn`: shared CLI/GUI launch preparation (verify, Java/auth resolution, instance resolution/window size, spec build, legacy natives repair) and GUI streaming execution with redaction options.
- `gui.rn`: GUI state aggregation and JSON request/action dispatcher over the same Rune workflows; account state is non-secret metadata only.
- `commands.rn`: CLI parsing/handlers, including `instance`, quick play, Java selection, and internal `gui-dispatch`; `selftest.rn`: pure Rune assertions.

M2 additions: `rune/auth.rn` implements the Microsoft device-code/refresh/XBL/XSTS/Minecraft/ownership/profile protocol; `rune/accounts.rn` implements `accounts.json` metadata, selection/removal, keyring session storage, and launch-time refresh; `rune/commands.rn` adds `login`, `logout`, `accounts`/`account`, and resolves real launches through the active account or the temporary environment-session override. All application decisions remain in Rune; native modules only add keyring, environment/debug/UUID helpers, private file permissions, and form encoding (plus the generic bounded HTTP request).

#### Install flow

```mermaid
sequenceDiagram
    participant U as User
    participant R as Rune commands
    participant H as Rune http/json
    participant FS as glyph::fs
    participant DL as glyph::net/download.rn
    participant AR as glyph::archive
    U->>R: glyph install [version] [--instance name]
    R->>H: load/cache version manifest
    H-->>R: manifest JSON
    R->>H: fetch version JSON, verify SHA-1
    R->>R: resolve libraries, client, logging, asset index plan
    R->>DL: verify/download base plan (bounded concurrency)
    DL->>FS: existing size+SHA-1 checks
    DL->>DL: streaming temp download + verify + rename
    R->>FS: read verified asset index JSON
    R->>R: build asset object plan (dedup hash paths)
    R->>DL: verify/download asset objects
    R->>AR: extract legacy native jars to temp dir (if any)
    R->>FS: replace natives/, create game/logs dirs, write instance.json
    R->>R: select compatible Java (warn if absent)
    R-->>U: summary + next commands
```

#### Launch flow

```mermaid
sequenceDiagram
    participant U as User
    participant R as Rune launch
    participant FS as glyph::fs
    participant J as java.rn / process
    participant A as glyph::auth
    participant P as glyph::process
    U->>R: glyph launch/plan <instance> [--dry-run] [--java]
    R->>FS: load instance.json + cached version metadata
    R->>R: build base + asset download plans
    R->>FS: verify managed files (size + SHA-1) when verify_on_launch
    R->>J: probe/select Java >= required major
    R->>A: session_from_env() (real launch requires complete session)
    R->>R: build tokens; dry-run redacts access token
    R->>R: resolve libraries, evaluate rules, substitute args
    alt dry-run/plan
        R-->>U: redacted Java command summary
    else real launch
        R->>P: run_inherited(java, command_args, gameDir, env=[])
        P-->>R: exit code (auth env stripped from child)
        R-->>U: exit code
    end
```

### ADR-008: Authentication and secrets (M2 implemented; interactive validation pending)

- `rune/auth.rn` owns the Microsoft OAuth 2.0 device authorization flow (`https://login.microsoftonline.com/consumers/oauth2/v2.0/devicecode` and `/token`, scopes `XboxLive.signin XboxLive.offline_access`), polling and error mapping, Microsoft token refresh, Xbox Live `user/authenticate`, XSTS `xsts/authorize` (`rp://api.minecraftservices.com/`, XUID from `DisplayClaims.xui[0].xid`), Minecraft login (`/launcher/login` with fallback `/authentication/login_with_xbox`), ownership (`/entitlements/license?requestId=<v4 UUID>` with `/entitlements/mcstore` fallback), and profile (`/minecraft/profile`) verification.
- The tenant is always `consumers` (personal Microsoft accounts; required by the Minecraft auth chain). No Microsoft client ID is bundled; users must register their own Entra public client with public client flows enabled, supply the app client ID via `microsoft_client_id`/`GLYPH_MICROSOFT_CLIENT_ID`/`--client-id`, and obtain Mojang Java Edition API approval for apps created after May 2023 (`https://aka.ms/mce-reviewappid`). Do not reuse another launcher's client ID.
- `rune/accounts.rn` owns account metadata and selection. `<data_dir>/accounts.json` contains only uuid/name/xuid/user_type/client_id/expiry/ownership/reauth/added_at (mode 0600 on Unix); secrets are in the OS keyring under service `glyph-launcher`, account `account:<uuid>`, payload containing refresh token + Minecraft access token. Tokens are never logged or written to config/accounts metadata.
- `glyph::keyring::set_secret/get_secret/delete_secret/available` is the sole native keyring binding (`keyring 4.2.0`, v1 API: Secret Service on Linux via zbus, Keychain on macOS, Credential Manager on Windows). A file-backed keyring test backend exists only in debug builds and only when `GLYPH_KEYRING_TEST_DIR` is set; release builds always use the OS keyring. Debug builds may also override auth endpoints with `GLYPH_AUTH_TEST_BASE_URL` for local integration tests; release builds ignore it.
- `glyph::platform` additionally exposes `random_uuid_v4` (getrandom), `env_var`, and `is_debug_build`. `glyph::net::form_encode` encodes OAuth form bodies. Rune owns all auth protocol decisions; native code only performs bounded HTTPS transport, form encoding, random UUID, env access, and keyring storage.
- Account commands: `glyph login [--client-id ID]` performs device flow; `glyph accounts` / `glyph account list` list accounts; `accounts select <uuid|player name>` sets active; `glyph logout [account]` / `--all` delete keyring credentials and metadata. Login stores credentials only after the full XBL/XSTS/Minecraft/ownership/profile chain succeeds; Ctrl+C/decline/expiry leave no account behind.
- Launch session resolution: complete `GLYPH_MINECRAFT_*` environment session (temporary automation override) takes precedence; otherwise the active account is used. Dry-run/plan use redacted account metadata without reading/refreshing keyring tokens. Real launch reads the keyring session, refreshes within a 300 s expiry window using the refresh token, updates keyring/metadata, and marks `needs_reauth` on `invalid_grant`/revoked refresh errors. Missing profile is a hard login failure; empty entitlements are recorded and warned (Xbox Game Pass may still have a profile).
- `glyph::process` strips all `GLYPH_MINECRAFT_*` names from child environments. Minecraft itself requires the access token in its `--accessToken` argument, so it is visible in the OS process table; Glyph never logs it and dry-run prints `<redacted>`. Legacy `auth_session` placeholder uses `token:<token>:<uuid>` (redacted in dry-run).
- Known limitations: real interactive device-code sign-in with a registered/approved client and a real authenticated Minecraft launch remain unverified; OS keyring must be available (headless Linux needs Secret Service); keyring tokens are not encrypted by Glyph itself beyond OS keyring protection; keyring operations are synchronous Rune calls (CLI blocks, GUI runs them on the dedicated worker thread, never the UI thread); no server-side token validation beyond API responses; access token expires/refresh handled locally.

### ADR-012: M3/M3.1 native Slint shell and Rune view-model protocol

- **Source of truth:** Every launcher state query and action is implemented in Rune (`rune/gui.rn`, `rune/installer.rn`, `rune/launch_flow.rn`, existing `rune/instance.rn`/`rune/java.rn`/`rune/config.rn`). The Slint `.slint` file and Rust bridge perform presentation, model projection, input collection, and event polling only; they must not duplicate version resolution, instance policy, Java selection, download logic, argument construction, or authentication policy.
- **Runtime reuse and worker isolation:** The GUI host compiles `rune/main.rn` once into a shared `Unit`/`Runtime` in a dedicated worker thread with a current-thread Tokio runtime. Each UI request invokes Rune `gui::dispatch` with `(data_dir, launcher_version, launcher_name, mc_os, mc_arch, os_version, request_json)` and receives a JSON response. The UI thread never executes Rune or blocking network/process work. Only one mutating/network task runs at a time; navigation and property projection remain responsive.
- **Event and cancellation bridge:** Minimal native `glyph::ui` provides a process-wide per-task event sink (`log`, `progress`, `status`) and a cancellation flag. GUI launch uses native streaming process capture; line output is redacted against the session access token before it reaches the event sink or `logs/latest.log`. CLI invocations install no GUI sink, so UI events are no-ops and CLI behavior remains unchanged. Cancellation is cooperative in Rune loops plus immediate in native download/streaming loops; a cancelled task leaves no stored secrets and reports cancellation.
- **Protocol:** Requests are JSON objects with an `action` plus action fields. Responses are JSON envelopes `{ "ok": bool, "error": string?, "message": string?, "state": object?, "result": object? }`. State contains only non-secret metadata (instances, config, cached manifest versions, Java candidates, redacted account metadata). Prepared real-launch command arguments and access tokens never enter JSON responses, logs, or Slint properties; dry-run/plan uses the existing redacted auth path. GUI login uses the M2 device-code flow through `account_login`/`ui::device_code` and a modal dialog; `open_url`/`open_folder`/`account_select`/`account_logout`/`instance_export`/`instance_shortcut`/`instance_open_folder` are Rune actions. If no active account exists, real launch fails closed with instructions.
- **Slint dependency and UI layout:** `slint 1.19.1` (GPL-3.0-only option selected; MSRV 1.95), minimal features `std`, `backend-winit`, `renderer-software`, `compat-1-2`, compiled by `slint-build` from `ui/main.slint`. `ui/theme.slint` and `ui/types.slint` hold palette/type contracts; `ui/components/` holds reusable controls (buttons, fields, scroll area, icons, instance tiles/rows, menus, log viewer); `ui/views/` holds launcher, editor, and settings views; `ui/windows/dialogs.slint` holds modal dialogs. Headless tests use `i-slint-backend-testing = "=1.19.1"` (plain dev-dependency; `features = ["internal"]` is unnecessary and currently fails to package due missing upstream font fixtures) and Slint compiler debug info in debug builds; debug info is disabled in release builds. Keyboard tests dispatch public `slint::platform::WindowEvent` key events directly.

### ADR-013: M3/M3.1 instance management, settings, quick play, and logs

- `rune/instance.rn` owns safe instance CRUD: `create` is the existing install pipeline; `copy` and `import` copy a Glyph instance directory (metadata + game/natives/logs) through native `fs::copy_tree` with symlink/special-file rejection, size/entry limits, temp-directory staging, metadata name rewrite, and atomic rename; `delete` validates/loads the instance before removing it. PrismLauncher/modpack import remains M5.
- Instance metadata adds `jvm_args` (array), `window_width`/`window_height` (0/0 or both 1-10000), preserving existing `java_path`/`java_major`. Per-instance non-empty `jvm_args` override global config args; per-instance `java_path` overrides global config Java, with CLI/GUI `--java` still highest priority. Global settings remain in `config.toml` and are edited through Rune `config::update` validation.
- Java manager in M3 lists/probes discovered or custom runtimes and selects global or per-instance Java. Automatic JDK download remains M4.
- Quick play is implemented in `launch::build_spec` via metadata feature rules (`has_quick_plays_support`, `is_quick_play_multiplayer`, `is_quick_play_singleplayer`) with `--quickPlayPath quickplay.log` relative to the game directory. `--server`/`--world` are mutually exclusive and validated; legacy versions without quick-play rules fall back to `--server`/`--port` for server joins and reject world quick play. CLI `launch`/`plan` and GUI launch/plan share the same `launch_flow::prepare` path.
- GUI launch streams stdout/stderr through native `process::run_streaming`, emitting redacted lines to the Slint log viewer and appending them to `<instance>/logs/latest.log`; `fs::read_tail` bounds log loading. CLI launch retains inherited stdio; both use the same Rune launch preparation and auth resolution.
- M3.1 Rune-owned state/actions (`rune/instance.rn`, `rune/config.rn`, `rune/installer.rn`, `rune/launch_flow.rn`, `rune/commands.rn`, `rune/gui.rn`): `instance export` copies an instance directory to a destination; `instance shortcut` writes a launch shortcut (`.desktop` on Linux, `.command` on macOS, `.bat` on Windows) with executable permission on Unix; instance metadata persists `last_played_unix`, `playtime_secs`, and `last_verified_unix`; `record_playtime` measures real launch duration only (live plan/dry-run never fabricates playtime); `mark_verified` updates verification timestamp. Config gains `ui_instance_view` (`grid`/`list`) and `ui_group_instances` defaults/validation/save. GUI actions add folder/URL opening, account selection/logout/login, export, shortcut, and instance folder. `ui::device_code` carries the verification URI after Rune checks required fields, control characters, and HTTP(S) scheme.
- M3.1 presentation: `ui/main.slint` implements the frameless shell, custom titlebar controls (`close`, `minimized`, `maximized`), `WindowMoveArea`, 70/30 library/selected panel, grouped grid/list library, account selector, menus, dialogs, status toast, and shortcuts. The editor sidebar shows Minecraft Log/Version/Settings plus disabled `planned` future sections; the log viewer renders per-line severity, wrap, search/find-next scrolling, keep-updating, copy, clear, bottom, and launch/stop. `src/gui.rs` formats only the already-redacted log buffer (wrapping, timestamps, severity, search matches) and never receives tokens. Settings views cover General, Appearance, Java, Minecraft, Accounts, Downloads, and Advanced; Accounts contains the device-code login modal. `rune/` remains the source of truth for all policy and actions; Rust asset files are original GPL-3.0-only artwork.

### ADR-009: Logging and error handling

- Host tracing goes to stderr with timestamp and level; filter from `GLYPH_LOG` then `RUST_LOG`, default `info`. Rune logs via `glyph::log::{debug,info,warn,error}`.
- User-facing progress goes to stdout via Rune `println!`; fatal CLI errors go to stderr via `glyph::log::eprintln("error: ...")` and exit code `1`.
- Rune functions return `Result` values with contextual messages; compilation diagnostics are emitted by Rune's `Diagnostics` to stderr.
- Native errors use `std::io::Error` with URL/path context, never token context.
- Success exit codes: `0`; usage/runtime failures: `1`; child launch exit code is propagated when non-negative (`-1` signal termination maps to `1`).

### ADR-010: Download and performance model

- Metadata: Rune `http::get` with `select` + `time::sleep` for timeout and bounded retries; small JSON only.
- Files: Rune schedules items; native `glyph::net::download` uses a shared `LazyLock<reqwest::Client>` split across the dependency graph to avoid a second HTTP stack. Downloads stream to a sibling temp file with a 64 KiB buffer, update SHA-1 incrementally, abort on size overflow, verify size and digest, then rename atomically.
- Concurrency: Rune takes pending items, builds a Vec of at most `download_concurrency` futures, `future::join`s that batch, processes results/retries, and repeats. No native scheduler.
- Caching: existing files with matching size and SHA-1 are skipped without network. Asset objects are deduplicated by hash destination path in Rune. Before parsing a cached asset index for verify/launch, `build_full_plans` checks its size and SHA-1 against the base download plan so a tampered index cannot influence the plan even when launch-time verification is disabled.
- Retries: per-file exponential-ish linear backoff (250 ms × attempt) inside Rune; metadata retries in `remote.rn`.
- Integrity: SHA-1 is Mojang-mandated; size is checked before and after download. Launch verification hashes installed files when `verify_on_launch=true`; `glyph verify <instance>` runs the same check on demand.

### ADR-011: Testing strategy

- Rust unit tests (`cargo test`): native primitive behavior (fs atomic writes, SHA-1 vectors, ZIP extraction + traversal rejection, local HTTP download success/mismatch/HTTP errors, process capture/env validation, platform normalization/Java tree walking, `open_path`/`open_http_url` validation, `set_executable`, UI event bridge, GUI formatting) plus a headless Slint smoke test driving accessible buttons and `WindowEvent` keyboard shortcuts (Ctrl+N/E/,, Escape), log preview/search/copy/color/wrap/bottom/clear, instance copy/import/export/shortcut/delete, view/grouping config persistence, Java probe/apply, account menu selection/logout, login URL validation, and cancellation.
- Rune self-tests (`glyph self-test`, 125 checks): rule matrix (OS/arch/versionRange/version/features), version comparison, Java version parsing, placeholder substitution/redaction, config validation (including UI preferences), library/classifier selection and classpath order, asset plan dedup/URL construction, path/name validation, instance playtime/verification/export/shortcut validation, M2 protocol/account-store/device-response validation.
- CLI integration tests (`tests/cli.rs`, no external network): `--help`/`version`, `self-test`, `java`/`process-test` where Java exists, and a local fixture HTTP server that serves a synthetic manifest/version/client/library/asset index/assets/log config; exercises `install`, `verify`, `plan --dry-run`, tamper detection, instance CRUD/settings/export/shortcut, launch playtime/redaction, quick play, config UI preference updates, and `gui_dispatch` actions including invalid `open_url`.
- Live verification (manual, documented in final report): install current latest release `26.4.1` from Mojang, verify all hashes, run `plan --dry-run`, `process-test`, and fail-closed launch without session. Real authenticated launch cannot be automated without credentials; report it as unverified if no session is provided.
- GUI verification: headless `i-slint-backend-testing` smoke tests and software snapshots; final window verified in an isolated headless Sway Wayland compositor at 1120x760 with `grim` capture and no stderr. Cross-platform CI is future work (M6); development verification is Linux x86_64.

## 3. Known limitations and deferred work

> Post-M1 audit status: C-1 and H-1..H-7 in `docs/AUDIT-M1.md` are fixed with regression tests. Java 8/17/21/25 live metadata/plan/process compatibility was verified; actual authenticated game launch remains unverified. See `docs/AUDIT-M1.md` for medium/low residual findings and licensing evidence.

- Microsoft/Minecraft authentication, OS keyring storage, multiple accounts, selection, refresh, ownership/profile verification, and `login`/`logout`/`accounts` commands are implemented in M2 and fixture-tested; interactive sign-in and real authenticated launch remain unverified. The temporary `GLYPH_MINECRAFT_*` env-session override remains for automation.
- M3/M3.1 Slint GUI, instance management, instance editor/log viewer, settings, accounts modal, export/shortcut and playtime metadata are implemented and exercised on Linux (headless testing backend, isolated headless Sway Wayland window for the final build, and earlier Hyprland/Wayland window); Windows/macOS GUI execution is not yet verified. Slint `1.19.1` raises the workspace MSRV to Rust `1.95`. Planned sidebar sections (Modrinth, mods, resource/shader packs, notes, worlds, servers, screenshots, other logs) are disabled placeholders, not implemented features.
- No mod loader install, version inheritance (`inheritsFrom` is rejected), mod platforms, modpacks, PrismLauncher import, or extension sandbox in M1.
- M2 authentication, keyring storage, and account management are implemented in `rune/auth.rn`, `rune/accounts.rn`, and `src/native/keyring.rs`; see ADR-008 and `docs/AUDIT-M1.md`. Interactive sign-in and real authenticated Minecraft launch still require a registered/approved client and human credentials.
- Legacy `virtual`/`map_to_resources` asset indexes are rejected; legacy argument/classifier parsing and native extraction are verified live with Minecraft `1.12.2` on Temurin 8.
- No embedded Rune script bundle; runtime lookup requires `rune/` on disk.
- Java auto-download is deferred to M4; Java detection only discovers local runtimes.
- Windows/macOS paths and GUI are implemented by inspection, not executed; Linux authentication requires a running Secret Service provider for OS keyring access.
- `GLYPH_MINECRAFT_*` session loading is a temporary M1 interface and not secure long-term storage.

## 4. Verification record (2026-12-27, Linux x86_64)

Checks run after the final M3 code edits (debug build unless noted; `rustc/cargo 1.99.1`, Linux x86_64):

- `cargo fmt --check`, `cargo clippy --all-targets -- -D warnings`, and `cargo check --release`: pass.
- `cargo test`: 40 Rust unit tests (native primitives, audit fixes, OS keyring, GUI formatting, headless GUI smoke test) and 12 offline CLI integration tests pass.
  - Native/unit tests cover M1 audit primitives, keyring/OS roundtrip, `getrandom` UUIDs, private permissions, copy-tree/tail/symlink/set-executable primitives, platform executable/open-path/open_http_url validation, streaming redaction, local streaming cancellation, UI event bridge, log layout formatting, and the headless Slint smoke test (accessible buttons plus Slint window-event shortcuts, preview-launch log events, search/copy/color/wrap/bottom/clear, instance copy/import/export/shortcut/delete, settings view/grouping persistence, Java probe/apply, account menu/logout, login URL validation, cancellation callback).
  - CLI integration tests cover install/verify/plan/tamper/launch, audit regressions, M2 mocked auth/accounts/refresh/device-response validation, M3 instance CRUD/settings/export/shortcut, playtime metadata, quick-play server/world/conflict, Java set/auto, and `gui-dispatch` state/refresh/create/config/preferences/probe/plan/launch/log-redaction/open_url-validation actions.
- `glyph self-test`: 125 checks passed (M1 rules/metadata/launch/config, M2 protocol/account store/device-response validation, M3 quick-play/legacy fallback/instance copy-import-delete-export-shortcut-settings/playtime-verification/UI preferences).
- GUI on Linux: 15 headless `i-slint-backend-testing` software snapshots (main, selected panel, list view, editor log/version/settings, settings categories, create/launch-options/login dialogs, account/context menus) were visually inspected and fixed for full-width layouts, scroll areas, button sizing, and dialog spacing. The final `glyph gui --data-dir /tmp/glyph-m31-demo` opened a real 1120x760 frameless window in an isolated headless Sway Wayland compositor with no stderr and matched the headless render in `grim` capture. That compositor has no keyboard/pointer devices, so synthetic input could not be delivered there; button callbacks and real Slint keyboard events are verified by the headless smoke test. The final build did not take focus from the user's desktop.
- Live Mojang metadata/install/verify/plan matrix (2026-12-27): `1.12.2` on Temurin 8 (`1327/1327`), `1.20.4` on Temurin 17 (`3845/3845`), `1.21.1` on OpenJDK 21 (`3949/3949`), `26.4.1` on OpenJDK 25 (`5474/5474`); `process-test` exited 0 for all four; `glyph manifest --refresh` and replay install used the bounded native transport successfully. Current `26.4.1` plan includes `default-user-jvm` flags, logging, natives paths, classpath, main class, and redacted session placeholders.
- M2 authentication endpoints were verified against current Microsoft Learn device-code documentation, Microsoft/Azure docs, current Minecraft Wiki documentation (2026-12-27), the Minecraft Java Edition API approval article, and PrismLauncher current source; unauthenticated live probes confirmed `/launcher/login` expects `xtoken`, `/authentication/login_with_xbox` expects `identityToken`, and both `/authentication/login_with_xbox`, `/entitlements/license`, `/entitlements/mcstore`, and `/minecraft/profile` respond on `api.minecraftservices.com`.

Not verified and explicitly deferred:

- Interactive device-code sign-in with a real registered/approved Entra application and a real authenticated Minecraft launch/in-game login. No client ID or Minecraft account credentials were provided; the flow is verified against a local fixture server and the real OS keyring path was exercised separately. Do not claim authenticated Minecraft launch works until a human completes this step.
- Windows/macOS execution and GUI (including frameless-window behavior); `inheritsFrom` loaders/Forge/Fabric/NeoForge/Quilt; mod platforms/modpacks; extension sandbox; legacy `virtual`/`map_to_resources` asset indexes; legacy M1 env-session override remains temporary. Compositor blur/vibrancy is not implemented; planned sidebar sections remain disabled placeholders.
