# SigilNest Architecture

Status: M1 CLI proof of concept, M2/M2.1 Microsoft authentication and accounts implemented with owner-confirmed live authentication on Linux x86_64 using the bundled public client ID (other live scenarios unverified), M3 GUI implemented, M3.1 launcher redesign and M3.2 visual polish implemented on Linux, M4.1 managed Java runtimes plus M4.2 mod loader support (Fabric, Quilt, Forge, NeoForge) implemented and verified for installation/launch planning on Linux, and M4.2.1 Glyph-to-SigilNest rebranding plus safe legacy data/credential migration implemented and verified on Linux, and M4.3 offline mode, local accounts, cached Microsoft-profile offline play, readiness/preparation, and launch resilience implemented and verified with Linux fixtures/headless GUI tests. This document records the architectural decisions and the Rust/Rune contract; update it before changing a significant boundary.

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
- **Consequences:** Packaging must ship `rune/` (resolved via `SIGILNEST_RUNE_DIR`, `--rune-dir`, cwd, exe-relative paths, or the compile-time manifest path). Rust changes require a documented Rune gap. Rune API churn affects `src/host.rs` and native module registration.

### ADR-002: License `GPL-3.0-only`

- **Decision:** SigilNest is GPL-3.0-only.
- **Rationale:** PrismLauncher is GPL-3.0-only, and the Slint GUI is available under GPL-3.0-only. Rune (`MIT OR Apache-2.0`), Iced (`MIT`), and native dependencies are compatible. This avoids license ambiguity if behavior is reimplemented from PrismLauncher and allows Slint without the royalty-free/commercial path.

### ADR-003: GUI framework (M3 / M3.1 / M3.2, implemented)

- **Decision:** Slint `1.19.1` is the native GUI (`ui/`), with `src/gui.rs` as the Rust bridge and Rune `gui::dispatch` as the source of state/actions. The shell is frameless (`no-frame: true`, `resize-border-width: 6px`) with a custom titlebar, `WindowMoveArea`, rounded surfaces, a responsive 1000x720 default layout (usable to 900x620), and original GPL-3.0-only SVG assets in `ui/assets/`. M3.2 adds Dark/Light/System themes (`System` from Slint `Palette.color-scheme`, dark fallback), six accent presets plus derived tokens, optional library watermark, and optional translucent surfaces (`Theme.translucent` drives transparent `Window.background` and alpha surface tokens; opaque fallback guaranteed).
- **Rationale:** GPL-3.0-only option, native compiled UI, small footprint, declarative layouts suited to instance lists/settings/log viewer, and a Rust host bridge with no Electron/Qt. Slint `1.19.1` requires Rust 1.95 and keeps the existing software renderer/winit feature set; `Palette` is imported from `std-widgets.slint`.
- **Consequences:** The Rust UI layer only renders state, projects redacted logs and cached skin images for presentation, and forwards user intents to Rune; it must not reimplement version resolution, launch args, auth policy, downloads, or icon/theme validation. Compositor blur/vibrancy and screenshot blur are not used; default surfaces are opaque and translucency relies on real compositor alpha where supported. If a compositor ignores `no-frame`, its decorations appear above the custom toolbar and the window remains usable. SVG decoding is available transitively through Slint's winit backend; SVG files must be valid XML (no `//` comment syntax) and start with `<svg>`. Windows/macOS GUI behavior remains unverified.

### ADR-004: Host embedding and execution model

- **Decision:** `src/host.rs`:
  1. Sets up tracing (`SIGILNEST_LOG` or `RUST_LOG`, default `info`, stderr).
  2. Parses host-only `--rune-dir`; all other args are forwarded to Rune.
  3. Locates `rune/main.rn`, compiles it with `rune::prepare` (default `FileSourceLoader` resolving `mod name;` to `rune/name.rn`), emits diagnostics to stderr.
  4. Builds context with `rune_modules::default_context()` plus `native::install_all`.
  5. Creates `Vm` with `Arc<RuntimeContext>` and `Arc<Unit>`, executes `main` via `send_execute(["main"], (7 args)).async_complete().await`, converts `VmResult` with `.into_result()`, and interprets the returned `i64` as the process exit code.
- **Host info:** data dir (from `SIGILNEST_DATA_DIR` or platform default), launcher version (`CARGO_PKG_VERSION`), launcher name (`SigilNest`), Minecraft OS (`macos`→`osx`), normalized Minecraft arch (`x86_64`, `x86`, `arm64`, `arm32`), and detected OS version (for rule evaluation).
- **Why `send_execute` + `async_complete`:** Rune `http`, `time::sleep`, and `future::join` are async; `send_execute` returns a `Send` execution that runs on Tokio's multi-thread runtime. `#[tokio::main]` in `src/main.rs` provides the reactor.

### ADR-005: Minimal native module surface

All native modules install under `sigilnest::*` using `Module::with_crate_item`. Sync functions use borrowed parameters where possible to avoid Rune's owned-argument take behavior.

| Module / function | Contract | Why native |
| --- | --- | --- |
| `sigilnest::fs::join_path(base, child) -> String`; `parent_dir`, `file_name` | Cross-platform path composition. | Rune has no path module; concatenation is not portable on Windows. |
| `sigilnest::fs::{read_to_string, write_string}` | Read UTF-8; atomic write via sibling temp file + rename (creates parent dirs). | `rune_modules::fs` only provides async `read_to_string`. |
| `sigilnest::fs::{exists, is_file, is_dir, create_dir_all, list_dir, remove_file, remove_dir_all, rename, canonicalize, file_size}` | Generic filesystem primitives. `list_dir` returns sorted full paths. | Required for cache/instance/layout management. |
| `sigilnest::crypto::{sha1_string, sha1_file}` | SHA-1 hex digest using RustCrypto `sha1 0.11` (streamed for files). | No crypto module in Rune; Mojang metadata mandates SHA-1. |
| `sigilnest::util::regex_is_match(pattern, text) -> Result<bool>` | Regex match; invalid pattern returns error. | No regex module in Rune; needed for legacy `os.version` rules and strict id validation. |
| `sigilnest::crypto::{sha256_string, sha256_file}` | SHA-256 hex digest (streamed for files) using RustCrypto `sha2 0.11.3`. | Adoptium/Temurin publishes SHA-256 package checksums and runtime markers verify JDK file hashes; Rune has no SHA-256 primitive. |
| `sigilnest::net::download_sha256(url, dest, expected_sha256, expected_size, timeout_secs)` (async) | Same exclusive-temp streaming verification/atomic rename contract as `download`, with 64-hex SHA-256 validation instead of SHA-1; enforces exact size and cancellation. | Managed JDK packages require SHA-256 integrity from Adoptium metadata; Rune `http` lacks bounded streaming-to-file verification. |
| `sigilnest::archive::extract_tar_gz(archive, destination, exclude_prefixes)` | Streams gzip/tar with 20,000-entry and 1 GiB uncompressed limits; rejects traversal, absolute/Windows-unsafe/control paths, duplicates, hardlinks and non-file/dir/symlink types; creates files exclusively, verifies sizes, preserves sanitized executable bits, and defers validated internal relative Unix symlinks until regular files exist. | Managed Temurin archives on Linux/macOS are `.tar.gz`; Rune has no archive module and extraction must not trust third-party bytes. |
| `sigilnest::fs::{create_dir, modified_unix}` | Atomic directory creation (fails if exists) and file/directory modification timestamp. | Generic filesystem primitives for Rune-owned runtime operation locks and stale-lock recovery. |
| `sigilnest::net::download(url, dest, expected_sha1, expected_size, timeout_secs)` (async) | Shared `LazyLock<reqwest::Client>`, no gzip decompression, `Accept-Encoding: identity`, connect timeout 15s, per-request timeout (clamped 1–3600s), streaming chunks into a sibling temp file while hashing, enforce expected size and SHA-1, atomic rename. Returns bytes written. | Rune `http` has no timeout configuration or streaming-to-disk verification; assets are large. |
| `sigilnest::net::cache_asset(url, dest, max_bytes, timeout_secs)` (async) | Shared bounded HTTP client; downloads to an exclusive sibling temp file, rejects responses larger than `max_bytes` and non-success HTTP status, clamps timeout (1–3600s), atomic rename, returns cached byte count. No SHA-1 verification (profile skins are not hash-addressed by Minecraft metadata); Rune validates URL, cache path, and refresh policy. | Rune `http` lacks per-request timeout and bounded streaming-to-file caching; needed for avatar skin images. |
| `sigilnest::archive::extract_zip(archive, destination, exclude_prefixes)` | Safe extraction: rejects absolute paths, drive prefixes, backslashes, `..`, `.` components; enforces 20,000 entries and 1 GiB uncompressed limit; skips configured prefixes; returns extracted count. | No archive module in Rune; downloaded metadata is untrusted. |
| `sigilnest::platform::java_candidates()` | Enumerates candidate Java executables from `SIGILNEST_JAVA_HOME`, `JAVA_HOME`, `PATH`, and OS roots (`/usr/lib/jvm`, `/usr/java`, `/opt`, SDKMAN/ASDF/JDK dotdirs, macOS `/Library/Java/...`, Windows common install dirs). Bounded depth (4), 256 candidates, skips symlink recursion. No version logic. | OS installation discovery is platform-specific integration. |
| `sigilnest::platform::{path_separator, now_unix}` | `;` vs `:` for classpath; Unix timestamp for instance metadata. | OS primitives. |
| `sigilnest::process::run_captured(program, args, cwd, env)` (async) | Runs with piped stdio, optional cwd, `KEY=VALUE` env entries, removes all `SIGILNEST_MINECRAFT_*` auth env vars. Returns `(code, success, stdout, stderr)` strings. | Rune `process::Command` lacks `current_dir`/environment methods; Java probe needs captured text. |
| `sigilnest::process::run_inherited(program, args, cwd, env)` (async) | Runs with inherited stdio for interactive game console/log output; same cwd/env/auth stripping; returns exit code. | Same gap; real launch and `process-test` need inherited console I/O. |
| `sigilnest::auth::session_from_env()` | Returns `Some((access_token, uuid, username, xuid, user_type, client_id))` only when token, UUID, and username are non-empty; defaults `user_type=msa`, xuid/client_id empty. Values are never logged. | Temporary M1 session source; future auth flow will move to Rune + secure storage. |
| `sigilnest::log::{debug, info, warn, error, eprintln}` | Bridges Rune logging to host tracing (stderr) and plain stderr output. | Rune std has `println!` but no `eprintln!`; structured host logging required. |

Non-goals for native M1: launcher policy, rule evaluation, metadata parsing, Java selection, download scheduling, config, instance management, launch args, GUI.

**Post-M1 audit amendments (2026-12-27, see `docs/AUDIT-M1.md`):**

- `src/host.rs` no longer searches the current working directory for `rune/main.rn`; it uses `SIGILNEST_RUNE_DIR`/`--rune-dir`, executable-relative locations (`rune`, `../share/sigilnest/rune`, `../rune`, `../../rune`), and the manifest path only in debug builds.
- Rune `http` was replaced for metadata transport by `sigilnest::net::request`, a 5-argument native generic GET/POST primitive with a 16 MiB response cap, 1–3600 s timeout clamp, strict header validation, and no body/header logging; Rune still owns manifest logic, retry policy, caching, and parsing. `sigilnest::net::form_encode` encodes OAuth form bodies. `rune-modules` features were narrowed to `core/io/fmt/time/json/toml`.
- `sigilnest::fs::write_string` uses exclusive (`create_new`) temporary files, fsync before rename, and backup/restore on rename failure. `sigilnest::net::download` uses exclusive temp files and retains its streaming size/SHA-1 verification.
- `sigilnest::archive::extract_zip` rejects absolute/traversal paths, colons and control bytes anywhere, Windows reserved/trailing names, symlink entries, duplicate/existing output files; it verifies copied bytes against declared size.
- `sigilnest::process::run_captured` takes a fifth `timeout_secs` argument and enforces a 1–300 s timeout and 64 KiB per-stream output cap. `rune/java.rn` passes 10 s and rejects nonzero `java -version` exits.
- Version metadata cache is verified against the manifest SHA-1/id before use; `${auth_session}` is `token:<access_token>:<uuid>` (redacted in dry-run); legacy native extraction preserves modern `natives/`, swaps atomically via backup/restore, recovers interrupted swaps, and is re-run before real legacy launches.
- `download_all` reports all successful files as verified; regression tests cover these changes (25 Rust unit, 8 CLI integration, 66 Rune checks at the M1 audit boundary).
- M2 native additions: `sigilnest::keyring::{set_secret,get_secret,delete_secret,available}` (OS keyring via `keyring 4.2.0`; debug-only env-gated test backend), `sigilnest::platform::{random_uuid_v4,env_var,is_debug_build}`, `sigilnest::fs::set_private_permissions`, and `sigilnest::net::form_encode`. Authentication protocol/account logic remains in `rune/auth.rn` and `rune/accounts.rn`.
- M3 native additions: `sigilnest::ui::{log,progress,status,cancel_requested,active}` event/cancel bridge; `sigilnest::fs::{copy_tree,read_tail,is_symlink}`; `sigilnest::process::run_streaming` (redaction values/log path supplied by Rune). `ui/main.slint` + `src/gui.rs` host Slint and call Rune `gui::dispatch`; policy remains in Rune.
- M3.1 native additions: `sigilnest::platform::{executable_path,open_path}` exposes the launcher executable path and opens a validated path/URL via `xdg-open`, `open`, or `explorer`; `sigilnest::fs::set_executable` sets `0755` on Unix; `sigilnest::ui::device_code(uri, code)` emits the device-code event. The Rust login-dialog callback calls a narrow `native::platform::open_http_url` boundary helper when opening the already-validated verification URL while the single Rune worker is busy polling; both Rune `auth::parse_device_response`/`gui::action_open_url` and the native helper reject non-HTTP(S) and control characters. No launcher policy moves into Rust.
- M2.1 native additions: `sigilnest::platform::copy_to_clipboard(text)` (validated bounded printable text copied through wl-copy/xclip/xsel, pbcopy, or clip.exe; no launcher policy), and `sigilnest::ui::device_code(verification_uri, user_code, expires_in)` event payload extension for the login expiry countdown. No token/auth policy moves into Rust.
- M3.2 native addition: `sigilnest::net::cache_asset(url, dest, max_bytes, timeout_secs)` caches bounded public profile skin PNGs to an exclusive temp file with atomic rename; Rune still owns URL/path validation, cache directory layout, and refresh policy (`accounts.rn`/`gui.rn`). No token is sent in skin requests.
- M4.2 native additions: `sigilnest::net::download_sha1_bounded(url, dest, expected_sha1, expected_size, timeout_secs)` and `download_sha256_bounded(...)` share the exclusive-temp streaming verification/atomic-rename path with an optional/unknown length for bounded loader installer/Maven downloads (`DownloadLimits`); `sigilnest::archive::read_zip_text(archive, entry, max_bytes)` reads bounded text entries (processor `META-INF/MANIFEST.MF`, bounded legacy metadata); `sigilnest::process::run_streaming` accepts `timeout_secs` in its options map and terminates bounded processor runs. Rune `rune/loader.rn` owns discovery, compatibility/stable filtering, inheritance/merge, profile canonicalization/hash, processor planning/trust decisions, rollback, locking, and repair/remove policy.
- M4.1 native additions: `sigilnest::crypto::{sha256_string,sha256_file}`, `sigilnest::net::download_sha256`, `sigilnest::archive::extract_tar_gz`, and `sigilnest::fs::{create_dir,modified_unix}`. `tar 0.4.47`, `flate2 1.1.11` (`rust_backend`) and `sha2 0.11.3` were already present in `Cargo.lock` (transitive); they are now direct dependencies for safe JDK archive extraction and SHA-256 verification. Runtime metadata, selection, installation policy, marker validation, locking, and repair/removal semantics remain in `rune/java.rn`; native code is bounded transport/extraction/hashing primitives only.
- M4.3 native additions: `sigilnest::crypto::md5_hex(text)` provides the generic MD5 digest for Java-compatible offline UUID construction (RUSTCrypto `md-5 0.11`, MIT/Apache-2.0); username validation, version-3/variant formatting, identity selection, and launch policy stay in `rune/accounts.rn`/`rune/launch.rn`/`rune/launch_flow.rn`. `sigilnest::net::{set_offline_mode,offline_mode}` maintains a process-wide offline guard that rejects `request`, all download variants, and `cache_asset` before creating clients or temporary files; Rune remains the policy owner for config validation, user-facing errors, cached-only resolution, readiness, and preparation.

### ADR-006: Data directory and on-disk layout

Default data directory:

- Linux: `$XDG_DATA_HOME/sigilnest` or `$HOME/.local/share/sigilnest`.
- macOS: `$HOME/Library/Application Support/SigilNest`.
- Windows: `%APPDATA%\SigilNest` or `%USERPROFILE%\AppData\Roaming\SigilNest`.
- Override: `SIGILNEST_DATA_DIR` (host) or `--data-dir <path>` (Rune global option); tests use the override. Temporary legacy fallback: `GLYPH_DATA_DIR` (new variable wins; explicit overrides never trigger automatic migration).
- Migration: on default-directory startup, a legacy `glyph`/`Glyph` data directory is migrated once to the new default when the new directory does not exist; both present leaves new untouched and legacy untouched. A parent `.sigilnest-migration.lock` OS file lock serializes runs; `.sigilnest-migrating-*` staging is cleaned under the lock; same-filesystem moves use atomic rename, cross-filesystem moves use validated copy staging (symlink/traversal/special-file rejection, permissions preserved) then atomic rename and legacy removal. A temporary `.sigilnest-migration.json` marker is processed once by `rune/migration.rn` to rewrite existing `java_path` references and generated shortcut data-dir/labels, then removed. Legacy `.glyph-java.json` managed Java markers remain recognized; new writes use `.sigilnest-java.json`. Config/cache remain under the data directory (no legacy separate XDG config/cache directories existed).

Layout (paths are derived in Rune from `data_dir` and canonicalized when writes are needed):

```text
<data_dir>/
  config.toml
  accounts.json           # non-secret account metadata (0600 on Unix); tokens in OS keyring
  accounts/.locks/<uuid>.lock  # per-account refresh/re-authentication lock directory (stale threshold 600s)
  meta/
    version_manifest_v2.json
    versions/<version_id>.json
    loaders/<minecraft>/<loader_id>.json   # canonical normalized loader profile; SHA-256 stored in instance metadata
  libraries/<maven artifact path>          # shared vanilla + loader/processor artifacts
  cache/loaders/                           # bounded installer/work staging; stale .work-* cleaned after 1h
  assets/
    indexes/<asset_index_id>.json
    objects/<hash[0..2]>/<hash>
    log_configs/<logging_file_id>
  versions/<version_id>/client.jar
  cache/avatars/<uuid>.png    # bounded public Minecraft profile skin download; non-secret avatar cache
  java/<major>/               # Rune-managed Temurin JDK home (or macOS bundle root)
    .sigilnest-java.json          # integrity marker: archive URL/SHA-256/size, release/executable SHA-256, paths, count, time
    bin/java                  # bin/java.exe on Windows; Contents/Home/bin/java on macOS bundles
    release
  java/.lock/                 # Rune-managed operation lock (stale after 1 hour)
  instances/.locks/<name>.lock               # Rune-managed cross-process instance mutation lock (stale after 1h)
  instances/<instance_name>/
    instance.json         # includes loader, loader_version, loader_id, loader_profile_sha256, loader_outputs, base_main_class
    minecraft/            # game directory (--gameDir), cwd for launch
    natives/              # legacy native extraction + modern subdirs java/jna/lwjgl/netty
    logs/latest.log       # redacted GUI launch output; latest-log viewer reads a bounded tail
```

- Configuration keys (TOML): `manifest_url`, `resource_base_url`, `download_concurrency` (1–64, default 16), `download_retries` (0–10, default 3), `http_timeout_secs` (1–300, default 30), `download_timeout_secs` (1–3600, default 300), `java_path` (default empty), `adoptium_api_url` (HTTP(S) URL, default `https://api.adoptium.net/v3`, validated without spaces/control characters), `java_auto_install` (bool, default true), `microsoft_client_id` (default empty = use the bundled official public client ID; optional custom Entra application ID in GUID form; trimmed/whitespace-only normalized to empty; invalid non-empty rejected), `jvm_args` (array of strings; if non-empty, replaces `default-user-jvm`), `verify_on_launch` (default true), `ui_instance_view` (`grid`/`list`, default `grid`), `ui_group_instances` (bool, default true), `ui_theme` (`dark`/`light`/`system`, default `dark`), `ui_accent` (`#RRGGBB`, default `#92e358`), `ui_watermark` (bool, default true), `ui_transparency` (bool, default false).
- Instance names, version ids, asset index ids, logging ids are validated against `^[A-Za-z0-9._-]+$` and rejected if `.`/`..` or empty.
- Artifact relative paths are validated for no leading `/`, no `\`, no `:`, no control bytes, and no empty/`.`/`..` components before joining under `libraries/`.
- `instance.json` fields: `schema` (1), `name`, `version_id`, `version_type`, `main_class`, `assets_index_id`, `java_required`, `java_path`, `java_major`, `created_unix`, `jvm_args`, `window_width`, `window_height`, optional `icon` (`auto`/`release`/`snapshot`/`modded`/`legacy`/`lime`/`ice`/`ember`/`violet`/`gold`, default `auto` via `settings_effective`), optional `loader` (default `Vanilla`), `last_played_unix`, `playtime_secs`, `last_verified_unix`. `created_unix`, settings, icon, and loader are preserved on reinstall. Per-instance non-empty `jvm_args` override global `jvm_args`; CLI `--java` > per-instance `java_path` > global config `java_path` > discovery.
- `accounts.json` is schema 2 (legacy schema 1 normalized on load/save) and contains only non-secret metadata, including Microsoft `client_id` (originating public OAuth app GUID, may be empty on legacy), `minecraft_expires_at`, ownership/`needs_reauth`, and optional `skin_url` (HTTP(S), ≤2048 bytes, no control characters) / `skin_variant` (`SLIM`/`CLASSIC`) from the active Minecraft profile. Tokens remain only in the OS keyring; session payload schema is JSON schema 1 `{schema:1, refresh_token, minecraft_access_token}`. Avatar cache files live at `cache/avatars/<uuid>.png`; the UUID is validated and cache refresh is explicit or performed after login.
- Managed Java runtime marker `.sigilnest-java.json` fields: `schema` (1), `major`, `version`, `vendor`, `arch`, `home` (`""` or `Contents/Home`), `executable` (`bin/java` or `bin/java.exe`), `archive_url` (HTTP(S), ≤2048), `archive_sha256` (64 hex), `archive_size` (1..2 GiB), `archive_format` (`tar.gz`/`zip`), `package_name`, `release_name`, `file_count`, `release_sha256`, `executable_sha256`, `installed_unix`, `os`, `api_arch`. Health requires marker validation plus matching `release`/executable hashes and a successful `probe` reporting the expected major; removal canonicalizes under `java/` and refuses symlinks/unmanaged paths.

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
    Remote --> NativeRequest["sigilnest::net::request (bounded 16 MiB)"]
    Download --> NativeNet["sigilnest::net::download"]
    Download --> NativeArchive["sigilnest::archive::extract_zip"]
    Commands --> NativeFs["sigilnest::fs"]
    Java --> NativePlatform["sigilnest::platform::java_candidates"]
    Java --> NativeProcess["sigilnest::process"]
    Launch --> NativeProcess
    Launch --> NativeAuth["sigilnest::auth::session_from_env"]
    Launch --> NativeFs
```

Module responsibilities:

- `util.rn`: required/optional field accessors, type coercion, id/path validation, URL join, string helpers, byte formatting, separator join.
- `config.rn`: defaults, load/merge/validate/save (`toml` module + `sigilnest::fs`), including persistent `offline_mode` and native network-policy synchronization.
- `offline.rn`: Rune-owned offline readiness checks (cached metadata, loader/files/Java/account, quick/comprehensive with progress/cancellation) and online preparation (download missing/mismatched files, Java resolution, health-checked loader repair, final verification).
- `remote.rn`: bounded native HTTP fetch with Rune-owned status/validate/retry/backoff; returns response text (Rune `http` was removed in the audit).
- `rules.rn`: Mojang rule evaluation: non-empty rules start disallowed; matching `os` (`name`, `arch`, `version` regex, `versionRange` `[min,max)`) and `features` conditions; argument entry evaluation. Empty/absent rules allow.
- `java.rn`: `release` file parsing (falls back to `java -version` via `run_captured`), version major parsing (`1.8.0_x`→8, `25.0.x`→25), deduped discovery, exact-major preference then smallest compatible major, highest major when no requirement; clear failure with detected majors.
- `manifest.rn`: manifest cache/refresh, latest resolution, id validation, version metadata fetch with SHA-1 check, offline cached version loading, recursive `inheritsFrom` resolution with cycle/depth limits via `load_version_json_resolved`.
- `metadata.rn`: validate version metadata; resolve active libraries/classifiers; Maven coordinate parsing/path safety; version comparison and deterministic inheritance merge; classpath order (libraries in metadata order, client jar last); download plan entries (`kind`, `url`, `path`, `sha1`, `size`, optional SHA-256); logging config; asset index object plan with dedup by hash path and resource base URL; base/asset download collection; legacy native jar list; instance metadata version validation (including loader fields/profile hashes).
- `download.rn`: existing file check (size + SHA-1), bounded-concurrency batches using `future::join` over Rune Vec of futures, retries with backoff, progress logs, summary; full verify mode; native extraction to `natives/` (temp dir then replace).
- `instance.rn`: name/metadata validation, path derivation, load/save/list, settings validation/update, copy/import/delete with staged copies and safe tree copying, latest-log path/tail read, cross-process instance `.lock` acquisition/release for mutating operations.
- `installer.rn`: shared version resolve/plan/download/native-extract/Java-select/instance-save workflow used by CLI `install`/`instance create` and GUI; installs/rolls back optional loader profile under an instance lock; shared verify workflow combining vanilla and loader verification.
- `loader.rn`: Fabric/Quilt/Forge/NeoForge discovery/compatibility/stable filtering; Maven sidecar checksum resolution; artifact download/verification and shared library installation; installer extraction; processor planning/execution with manifest `Main-Class`, token/data resolution, side filtering, log timeout/cancel, output hash verification, generated-artifact validation, and shared-library backup/restore; canonical profile storage/hash validation; install/update/remove/repair lifecycle and stale work cleanup.
- `launch.rn`: token construction (redacted placeholders for dry-run), placeholder substitution, per-instance/global JVM args, `default-user-jvm`, logging, `arguments.jvm`/`arguments.game` or legacy `minecraftArguments`, quick-play validation/features/legacy server fallback, classpath join, natives subdirs, session validation.
- `launch_flow.rn`: shared CLI/GUI launch preparation (verify, Java/auth resolution, instance resolution/window size, effective loader version resolution, spec build, legacy natives repair) and GUI streaming execution with redaction options.
- `gui.rn`: GUI state aggregation and JSON request/action dispatcher over the same Rune workflows; account state is non-secret metadata only.
- `commands.rn`: CLI parsing/handlers, including `instance`, quick play, Java selection, and internal `gui-dispatch`; `selftest.rn`: pure Rune assertions.

M2 additions: `rune/auth.rn` implements the Microsoft device-code/refresh/XBL/XSTS/Minecraft/ownership/profile protocol; `rune/accounts.rn` implements `accounts.json` metadata, selection/removal, keyring session storage, and launch-time refresh; `rune/commands.rn` adds `login`, `logout`, `accounts`/`account`, and resolves real launches through the active account or the temporary environment-session override. All application decisions remain in Rune; native modules only add keyring, environment/debug/UUID helpers, private file permissions, and form encoding (plus the generic bounded HTTP request).

#### Install flow

```mermaid
sequenceDiagram
    participant U as User
    participant R as Rune commands
    participant H as Rune http/json
    participant FS as sigilnest::fs
    participant DL as sigilnest::net/download.rn
    participant AR as sigilnest::archive
    U->>R: sigilnest install [version] [--instance name]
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
    participant FS as sigilnest::fs
    participant J as java.rn / process
    participant A as sigilnest::auth
    participant P as sigilnest::process
    U->>R: sigilnest launch/plan <instance> [--dry-run] [--java]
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

### ADR-008: Authentication and secrets (M2/M2.1 implemented; owner-confirmed live Linux x86_64 authentication with bundled ID; other live scenarios unverified)

- `rune/auth.rn` owns the Microsoft OAuth 2.0 device authorization flow (`https://login.microsoftonline.com/consumers/oauth2/v2.0/devicecode` and `/token`, scopes `XboxLive.signin XboxLive.offline_access`), polling/error mapping (`authorization_pending`, `slow_down` +5s, interval clamp 1..300, expiry timeout, cancellation), response validation (required fields, positive expiry, control-char/length bounds, HTTPS production / HTTP only debug mock endpoints), Microsoft token refresh, Xbox Live `user/authenticate`, XSTS `xsts/authorize` (`rp://api.minecraftservices.com/`, XUID from `DisplayClaims.xui[0].xid`), Minecraft login (`/launcher/login` with fallback `/authentication/login_with_xbox`), ownership (`/entitlements/license?requestId=<v4 UUID>` with `/entitlements/mcstore` fallback), and profile (`/minecraft/profile`) verification.
- The tenant is always `consumers` (personal Microsoft accounts; required by the Minecraft auth chain). SigilNest bundles its official public client ID `5754860b-7eec-470b-9c2f-87a49f5e1160` in `rune/auth.rn::bundled_client_id()` (public identifier, never a secret; no client secret, password, Graph scopes, or remote auth proxy). Resolution precedence: non-blank `--client-id` > non-blank `SIGILNEST_MICROSOFT_CLIENT_ID` > non-blank legacy `GLYPH_MICROSOFT_CLIENT_ID` only when current is absent/blank > non-blank `config.microsoft_client_id` > bundled. Values are trimmed; blank/whitespace means missing; any selected explicit value must match the GUID regex; an invalid explicit override errors and never falls back. `config.microsoft_client_id = ""` is the default; GUI Settings → Advanced exposes the optional override with Reset to Default (`""`). Custom user-registered Entra public clients remain supported and require Mojang API approval for apps created after May 2023 (`https://aka.ms/mce-reviewappid`); never reuse another launcher's client ID. `auth::client_id_source()` reports `flag|env|legacy_env|config|bundled`; `auth::client_registration_help()` describes invalid custom configuration/optional registration, never "No Microsoft client ID is configured" for ordinary login.
- `rune/accounts.rn` owns account metadata, selection, and credential association. `<data_dir>/accounts.json` is schema 2 (legacy schema 1 normalized to 2; no new required fields) containing non-secret fields: Microsoft `account_type:"microsoft"`, `account_id` (32-hex stable), `uuid` (32-hex normalized), `name`, `xuid`, `user_type:"msa"`, `client_id` (originating public app GUID, may be `""` on legacy), `minecraft_expires_at`, `owned_minecraft`, `needs_reauth`, `added_at`, `skin_url`, `skin_variant`; offline records remain `account_type:"offline"`, `client_id:""`, never keyring-backed; mode 0600 on Unix. `save_authenticated` stores the validated `client_id` actually used; refresh resolves the stored non-empty `client_id` (validated; invalid stored ID errors) or `resolve_client_id("", config)` for empty legacy; `save_authenticated`/`save_reauthenticated` reload/merge the latest on-disk store when `accounts.json` exists. `save_reauthenticated` requires an existing Microsoft account and profile UUID match, preserves `account_id`/`added_at`/`account_type`, clears `needs_reauth`, updates session/record, and does not change `active`.
- Secrets live only in the OS keyring under service `sigilnest` (portable `sigilnest-portable-<sha256(portable_root)>`; legacy `glyph-launcher`), account `account:<uuid>`, payload JSON schema 1 `{ "schema": 1, "refresh_token": "...", "minecraft_access_token": "..." }` (never add `client_id`; parser tolerant of extra/absent optional fields but requires both token strings). Save ordering: keyring write + readback verify, then `accounts.json`; keyring failure never persists an account update; `accounts.json` save failure deletes the session. Rotated refresh tokens are persisted immediately as `{schema:1, refresh_token:new, minecraft_access_token:""}` before downstream calls (only when rotation occurred; final save writes full payload). Per-account lock directory `<data_dir>/accounts/.locks/<uuid>.lock` (normalized 32-hex UUID, stale threshold 600s) is acquired before token exchange, re-reads the session after acquisition, and is released on every path. Re-authentication errors (`invalid_grant`, "expired or revoked", `interaction_required`, `consent_required`, `authorization_declined`, "authorization was denied") mark `needs_reauth=true` and `minecraft_expires_at=0` and persist; `invalid_client`, temporary network/5xx, and downstream failures do not; temporary failures keep `temporary_auth_error` and explicit offline fallback in launch_flow. Credential reads check `sigilnest` first, then legacy `glyph-launcher`; legacy secrets are validated, written to `sigilnest`, read back/compared, and only then deleted; failed/unavailable migration preserves legacy credentials; logout clears both services.
- `sigilnest::keyring::set_secret/get_secret/delete_secret/available` is the sole native keyring binding (`keyring 4.2.0`, v1 API: Secret Service on Linux via zbus, Keychain on macOS, Credential Manager on Windows). A file-backed keyring test backend exists only in debug builds when `SIGILNEST_KEYRING_TEST_DIR` (legacy `GLYPH_KEYRING_TEST_DIR`) is set; release builds always use the OS keyring. Debug builds may override auth endpoints with `SIGILNEST_AUTH_TEST_BASE_URL` (legacy `GLYPH_AUTH_TEST_BASE_URL`) for local integration tests; release builds ignore it and never accept `http://` verification URIs outside debug mock endpoints.
- `sigilnest::platform` additionally exposes `random_uuid_v4` (getrandom), `env_var`, `is_debug_build`, and M2.1 `copy_to_clipboard(text)`; `sigilnest::net::form_encode` encodes OAuth form bodies; `sigilnest::ui::device_code(uri, code, expires_in)` carries the countdown payload. Rune owns all auth protocol/account policy; native code only performs bounded HTTPS transport, form encoding, random UUID, env access, clipboard primitive, event bridging, and keyring storage.
- Account commands: `sigilnest login [--client-id ID]` (zero-config bundled ID; preserves `Minecraft ownership: verified`, `Signed in as <name> (<uuid>).`, `Active account selected.`); `accounts status` (effective application ID + source and active/account/auth/offline readiness; works with fresh empty dir, no network, no keyring availability call; never tokens); `accounts list|info <account>|select <account>|add-offline <username>|rename <account> <new-username>|remove <account>|refresh <account>|reauthenticate <account>`; `logout [account] [--all]`. `accounts refresh` forces a Microsoft refresh (offline accounts error); `accounts reauthenticate` requires profile UUID match and clears `needs_reauth` (mismatch leaves store unchanged). `--help`/version never expose config or credentials.
- Launch session resolution: complete `SIGILNEST_MINECRAFT_*` environment session (temporary automation override) takes precedence; otherwise the active account is used. Offline accounts and `needs_reauth` accounts error for online launch. Dry-run/plan use redacted account metadata without reading/refreshing keyring tokens. Real launch reads the keyring session, uses cache when `minecraft_access_token` is non-empty and `minecraft_expires_at > now + 300`, otherwise refreshes under the per-account lock with early rotated-token persistence, runs Xbox/XSTS/Minecraft/ownership/profile verification, verifies profile id equals account UUID, then saves session and updates account metadata (preserving `added_at`/`account_id`/`account_type`, skin fallback). Missing profile is a hard login failure; empty entitlements are recorded and warned (Xbox Game Pass may still have a profile). Revoked/expired refresh marks `needs_reauth`; temporary downstream failures do not; explicit offline fallback stays in launch_flow and never silently downgrades.
- `sigilnest::process` strips all `SIGILNEST_MINECRAFT_*` and legacy `GLYPH_MINECRAFT_*` names plus sensitive project config/test-hook variables from child environments. `session_from_env` selects the new prefix exclusively when any `SIGILNEST_MINECRAFT_*` variable is present and uses legacy `GLYPH_MINECRAFT_*` only when no new-prefix variable exists; partial prefixes never combine. Minecraft itself requires the access token in its `--accessToken` argument, so it is visible in the OS process table; SigilNest never logs it and dry-run prints `<redacted>`. Legacy `auth_session` placeholder uses `token:<token>:<uuid>` (redacted in dry-run). Never print/log/serialize access/refresh tokens, `Authorization` headers, OAuth `device_code`, or raw auth response bodies; `user_code` appears only in the temporary interactive dialog/CLI prompt. `accounts.json` and config are non-secret.
- Known limitations: live Microsoft authentication was owner-confirmed on Linux x86_64 with the bundled public client ID; automatic token rotation, GUI sign-in, custom client-ID override precedence, authenticated Minecraft launch, portable/offline-mode live checks, Linux aarch64, and Windows/macOS live authentication remain unverified owner-controlled manual checks (see `docs/AUTHENTICATION.md` checklist A–F); OS keyring must be available (headless Linux needs Secret Service; no plaintext fallback); keyring tokens are not encrypted by SigilNest itself beyond OS keyring protection; keyring operations are synchronous Rune calls (CLI blocks, GUI runs them on the dedicated worker thread, never the UI thread); no server-side token validation beyond API responses; access token expiry/refresh handled locally; portable folder moves change the keyring namespace and may require reauthentication.

### M2.1: Bundled authentication and account lifecycle

- Zero-configuration Microsoft device-code sign-in uses the bundled official public client ID `5754860b-7eec-470b-9c2f-87a49f5e1160`; optional custom Entra public client IDs remain supported with documented precedence and per-account originating `client_id` retention. `accounts status` exposes effective application ID/source; GUI Settings → Advanced exposes the optional override and Reset to Default.
- Account schema 2, keyring services `sigilnest`/`sigilnest-portable-<sha256(portable_root)>`/legacy `glyph-launcher`, session payload schema 1, keyring-before-accounts save ordering, immediate rotated-token persistence, per-account lock `accounts/.locks/<uuid>.lock` (600s stale threshold), `needs_reauth` vs temporary-error classification, `accounts refresh`/`accounts reauthenticate`, and GUI login dialog Copy Code/Open Browser/countdown/Cancel/Retry/progress are implemented; `docs/AUTHENTICATION.md` documents user behavior, troubleshooting, and owner checklist A–F.
- Verification: M2.1 implemented; observed local counts are 264 Rune self-test checks, 63 Rust unit tests, 20 authentication integration tests, and 31 CLI integration tests; local fmt/Clippy/release/MSRV/native-smoke/actionlint/ShellCheck/PowerShell gates passed; hosted CI runs `52676954242` (commit `7e06b73`) and `52682843841` (post-merge commit `50b177a`) passed all seven jobs and all six artifacts were checksum-verified. The project owner has confirmed live Microsoft authentication on Linux x86_64 with the bundled public client ID; automatic token rotation, GUI sign-in, custom client-ID override precedence, authenticated Minecraft launch, portable/offline-mode live checks, Linux aarch64, and Windows/macOS live authentication remain unverified; Windows/macOS physical desktop verification remains deferred to M4.4.5.

- M2.1 production measurements (same methodology as M4.4.2): production raw 13,382 Rune / 7,657 Rust (1.75 : 1; Rune 63.6%); nonblank/noncomment 12,772 Rune / 7,176 Rust (1.78 : 1; Rune 64.0%). Growth vs M4.4.2: Rune +561 raw (`accounts.rn` +296, `auth.rn` +95, `commands.rn` +95, `gui.rn` +62, `launch.rn` +12, `config.rn` +1); Rust +304 raw (`gui.rs` +193, `platform.rs` +75, `process.rs` +19, `keyring.rs` +15, `ui.rs` +2). Test-only raw: Rune self-test 876; Rust unit-test-only 2,707; CLI integration 6,060; authentication integration 3,054 (new); portable helper 128; Unix scripts 463; PowerShell scripts 2,016; workflows 679. Rust growth is host GUI login/countdown/retry/copy wiring, clipboard OS primitive, prefix/env redaction hardening, and debug keyring file permission hardening; launcher authentication/account policy remains in Rune.

### ADR-012: M3/M3.1/M3.2/M4.1/M4.2 native Slint shell and Rune view-model protocol

- **Source of truth:** Every launcher state query and action is implemented in Rune (`rune/gui.rn`, `rune/installer.rn`, `rune/launch_flow.rn`, existing `rune/instance.rn`/`rune/java.rn`/`rune/config.rn`). The Slint `.slint` file and Rust bridge perform presentation, model projection, input collection, and event polling only; they must not duplicate version resolution, instance policy, Java selection, download logic, argument construction, or authentication policy.
- **Runtime reuse and worker isolation:** The GUI host compiles `rune/main.rn` once into a shared `Unit`/`Runtime` in a dedicated worker thread with a current-thread Tokio runtime. Each UI request invokes Rune `gui::dispatch` with `(data_dir, launcher_version, launcher_name, mc_os, mc_arch, os_version, request_json)` and receives a JSON response. The UI thread never executes Rune or blocking network/process work. Only one mutating/network task runs at a time; navigation and property projection remain responsive.
- **Event and cancellation bridge:** Minimal native `sigilnest::ui` provides a process-wide per-task event sink (`log`, `progress`, `status`) and a cancellation flag. GUI launch uses native streaming process capture; line output is redacted against the session access token before it reaches the event sink or `logs/latest.log`. CLI invocations install no GUI sink, so UI events are no-ops and CLI behavior remains unchanged. Cancellation is cooperative in Rune loops plus immediate in native download/streaming loops; a cancelled task leaves no stored secrets and reports cancellation.
- **Protocol:** Requests are JSON objects with an `action` plus action fields. Responses are JSON envelopes `{ "ok": bool, "error": string?, "message": string?, "state": object?, "result": object? }`. State contains only non-secret metadata (instances, config, cached manifest versions, Java candidates, redacted account metadata). Prepared real-launch command arguments and access tokens never enter JSON responses, logs, or Slint properties; dry-run/plan uses the existing redacted auth path. GUI login uses the M2 device-code flow through `account_login`/`ui::device_code` and a modal dialog; `open_url`/`open_folder`/`account_select`/`account_logout`/`instance_export`/`instance_shortcut`/`instance_open_folder` are Rune actions. If no active account exists, real launch fails closed with instructions.
- **Slint dependency and UI layout:** `slint 1.19.1` (GPL-3.0-only option selected; MSRV 1.95), minimal features `std`, `backend-winit`, `renderer-software`, `compat-1-2`, compiled by `slint-build` from `ui/main.slint`. `ui/theme.slint` and `ui/types.slint` hold palette/type/theme contracts (Dark/Light/System via `Palette.color-scheme`, accent derivation, surface tokens, radii/spacing/typography, optional translucent variants); `ui/components/` holds reusable controls (buttons, fields, scroll area, icons, instance tiles/rows, menus, log viewer, option tiles, accent swatches, icon picker); `ui/views/` holds launcher, editor, and settings views; `ui/windows/dialogs.slint` holds modal dialogs. Headless tests use `i-slint-backend-testing = "=1.19.1"` (plain dev-dependency; `features = ["internal"]` is unnecessary and fails to package due missing upstream font fixtures) and Slint compiler debug info in debug builds; debug info is disabled in release builds. Keyboard tests dispatch public `slint::platform::WindowEvent` key events directly.
- **M3.2 bridge additions (`src/gui.rs`):** `apply_appearance` projects validated `ui_theme`/`ui_accent`/`ui_watermark`/`ui_transparency` to Slint `Theme` (including `text-on-accent` derived from luminance); `resolve_icon_variant` maps validated `icon` names to original SVG variants; `load_avatar_head` decodes a cached 64x64 PNG skin, crops the 8x8 face and blends the 8x8 hat overlay into a 64x64 `slint::Image` (fallback variant selection from name/UUID); `format_timestamp` uses `chrono::Local` and `format_playtime_duration` handles days. `chrono` and `image` (PNG-only feature) are host presentation dependencies already present transitively; Rune remains the source of truth for metadata, validation, and cache refresh. Callbacks `appearance-changed` and `refresh-avatars` send the existing Rune config/update and avatar-cache actions. A temporary headless `renderer-software` snapshot harness used during M3.2 visual review was removed before the final commit; the permanent smoke test stays on the plain testing backend.
- **M4.2 loader UI additions:** `ui/components/loader-chip.slint`, `ui/types.slint` (`LoaderVersionItem`, instance `loader-version`), `ui/windows/dialogs.slint` (Create Instance 720x600, loader chips, side-by-side Minecraft/loader version pickers, stable filter, live busy status, Cancel Task), `ui/views/editor-view.slint` (Version Mod Loader card with install/change/repair/remove, version list, trust note), and `ui/views/launcher-view.slint`/`ui/main.slint` bindings. `src/gui.rs` projects loader state, forwards create/install/repair/remove/version-list callbacks, and keeps all policy in Rune (`loader_versions`, `instance_loader_install`, `instance_loader_remove`, `instance_loader_repair`); it never executes processors or downloads. A temporary M4.2 `renderer-software` snapshot harness used for visual review was removed before the final commit.
- **M4.1 Java manager additions:** `rune/gui.rn` projects `managed`/`healthy`/`status` for each Java runtime and dispatches `java_install`, `java_repair`, and `java_remove` to the same `rune/java.rn` workflows used by CLI commands. `ui/components/settings-view.slint` adds Install Temurin, Repair Selected, Remove Selected, and an auto-install toggle using existing controls/theme tokens; Rust forwards callbacks and projects `JavaItem.managed`/`healthy`, without owning download, extraction, selection, or repair policy. Headless smoke coverage selects a managed runtime, verifies repair, toggles/saves auto-install, rejects invalid install input, and removes the runtime with reference cleanup.

### ADR-013: M3/M3.1/M3.2/M4.1/M4.2 instance management, settings, loaders, Java runtimes, quick play, and logs

- `rune/instance.rn` owns safe instance CRUD: `create` is the existing install pipeline; `copy` and `import` copy a SigilNest instance directory (metadata + game/natives/logs) through native `fs::copy_tree` with symlink/special-file rejection, size/entry limits, temp-directory staging, metadata name rewrite, and atomic rename; `delete` validates/loads the instance before removing it. PrismLauncher/modpack import remains M5.
- Instance metadata adds `jvm_args` (array), `window_width`/`window_height` (0/0 or both 1-10000), preserving existing `java_path`/`java_major`. Per-instance non-empty `jvm_args` override global config args; per-instance `java_path` overrides global config Java, with CLI/GUI `--java` still highest priority. Global settings remain in `config.toml` and are edited through Rune `config::update` validation.
- Java manager in M3 lists/probes discovered or custom runtimes and selects global or per-instance Java. M4.1 extends it with Rune-owned Adoptium/Temurin metadata, verified download, safe extraction, installation, removal, repair, operation locking, and automatic version selection across CLI and Slint.
- Quick play is implemented in `launch::build_spec` via metadata feature rules (`has_quick_plays_support`, `is_quick_play_multiplayer`, `is_quick_play_singleplayer`) with `--quickPlayPath quickplay.log` relative to the game directory. `--server`/`--world` are mutually exclusive and validated; legacy versions without quick-play rules fall back to `--server`/`--port` for server joins and reject world quick play. CLI `launch`/`plan` and GUI launch/plan share the same `launch_flow::prepare` path.
- GUI launch streams stdout/stderr through native `process::run_streaming`, emitting redacted lines to the Slint log viewer and appending them to `<instance>/logs/latest.log`; `fs::read_tail` bounds log loading. CLI launch retains inherited stdio; both use the same Rune launch preparation and auth resolution.
- M3.1 Rune-owned state/actions (`rune/instance.rn`, `rune/config.rn`, `rune/installer.rn`, `rune/launch_flow.rn`, `rune/commands.rn`, `rune/gui.rn`): `instance export` copies an instance directory to a destination; `instance shortcut` writes a launch shortcut (`.desktop` on Linux, `.command` on macOS, `.bat` on Windows) with executable permission on Unix; instance metadata persists `last_played_unix`, `playtime_secs`, and `last_verified_unix`; `record_playtime` measures real launch duration only (live plan/dry-run never fabricates playtime); `mark_verified` updates verification timestamp. Config gains `ui_instance_view` (`grid`/`list`) and `ui_group_instances` defaults/validation/save. GUI actions add folder/URL opening, account selection/logout/login, export, shortcut, and instance folder. `ui::device_code` carries the verification URI after Rune checks required fields, control characters, and HTTP(S) scheme.
- M3.1 presentation: `ui/main.slint` implements the frameless shell, custom titlebar controls (`close`, `minimized`, `maximized`), `WindowMoveArea`, 70/30 library/selected panel, grouped grid/list library, account selector, menus, dialogs, status toast, and shortcuts. The editor sidebar shows Minecraft Log/Version/Settings plus disabled `planned` future sections; the log viewer renders per-line severity, wrap, search/find-next scrolling, keep-updating, copy, clear, bottom, and launch/stop. `src/gui.rs` formats only the already-redacted log buffer (wrapping, timestamps, severity, search matches) and never receives tokens. Settings views cover General, Appearance, Java, Minecraft, Accounts, Downloads, and Advanced; Accounts contains the device-code login modal. `rune/` remains the source of truth for all policy and actions; Rust asset files are original GPL-3.0-only artwork.
- M3.2 Rune-owned state/actions (`rune/config.rn`, `rune/instance.rn`, `rune/auth.rn`, `rune/accounts.rn`, `rune/installer.rn`, `rune/gui.rn`, `rune/commands.rn`): config validates/persists `ui_theme` (`dark`/`light`/`system`), `ui_accent` (`#RRGGBB`), `ui_watermark`, and `ui_transparency`; instance metadata validates/persists `icon` and `settings_effective` reports `icon`+`loader`; reinstall preserves icon/loader/settings; `auth::parse_profile` extracts the active profile `skin_url` (HTTP(S), ≤2048 bytes, no control characters) and `skin_variant` (`SLIM`/`CLASSIC`); `accounts.rn` validates/caches avatars (`avatar_cache_path`, `cached_avatar`, `cache_account_avatars` via `sigilnest::net::cache_asset`) and keeps/updates skin metadata on token refresh; `gui.rn` projects account `avatar`/`has_skin` and instance `icon`, accepts `instance_settings.icon`, exposes `avatar_cache` (with optional `refresh`), and caches avatars after login; `commands.rn` adds `instance settings --icon`. Rust only maps validated values to presentation SVGs, theme tokens, and cropped avatar images.
- M4.2 mod loader architecture (`rune/loader.rn`, `rune/metadata.rn`, `rune/manifest.rn`, `rune/instance.rn`, `rune/installer.rn`, `rune/launch_flow.rn`, `rune/download.rn`, `rune/config.rn`, `rune/commands.rn`, `rune/gui.rn`):
  - **Discovery and compatibility:** Fabric `/v2/versions/loader/<mc>` and Quilt `/v3/versions/loader/<mc>` endpoints; Forge/NeoForge Maven metadata filtered to compatible Minecraft/loader prefixes (including `net.neoforged:forge` legacy 1.20.1); deterministic descending version ordering; stable/experimental filtering; HTTP(S) URL and path validation. Config defaults/validation add `fabric_meta_url`, `quilt_meta_url`, `forge_maven_url`, `neoforge_maven_url`, and `libraries_url`.
  - **Recursive inheritance and deterministic merge:** `manifest::load_version_json_resolved` follows `inheritsFrom` through the manifest with cycle/depth limits (12) and merges versions deterministically. `metadata::merge_versions` overrides scalar fields, removes `inheritsFrom`, records `sigilnestBaseVersion` for the vanilla client jar, merges libraries by `group:artifact:classifier:extension` selecting the higher parsed Maven version (numeric/lexical rules with prerelease ordering; tie favors child), concatenates game/JVM arguments parent then child, lets a legacy child `minecraftArguments` replace inherited modern `arguments`, and preserves/inherits client logging. `metadata::maven_coordinate` validates safe components/paths; `build_base_plan` rejects unresolved `inheritsFrom`.
  - **Profiles and instance state:** normalized loader version JSON is stored as canonical key-sorted JSON at `data_dir/meta/loaders/<minecraft>/<loader_id>.json`; its SHA-256 is persisted as `loader_profile_sha256` in `instance.json`, which also records `loader`, `loader_version`, `loader_id`, `base_main_class`, effective `main_class`, and `loader_outputs`. Launch/verify resolve the effective version dynamically through `loader::load_effective_version` after validating the profile hash/schema. All loader libraries are normalized to standard `downloads.artifact` entries so the shared library cache and bounded SHA-1/SHA-256 downloads apply; Fabric/Quilt missing hashes/sizes resolve through `.sha256` then `.sha1` sidecars, legacy Forge multi-entry `checksums` lists fall back after sidecars, and processor-created empty-URL artifacts are validated after processors instead of downloaded.
  - **Installer and processor execution:** Forge/NeoForge installer jars are downloaded with a 256 MiB cap and Maven checksum sidecar verification, safely extracted into unique `cache/loaders/.work-<uuid>/` directories, and executed only for client/side-less processors. Processor jars are discovered in verified installer contents; `META-INF/MANIFEST.MF` supplies `Main-Class`; JVM classpaths combine the processor jar and declared classpath; `{INSTALLER}`, `{MINECRAFT_JAR}`, `{ROOT}`, `{SIDE}`, `{LIBRARY_DIR}`, `{MINECRAFT_VERSION}`, Maven/bracket/quoted data tokens, and installer `/data/` paths are resolved by Rune. Shared library targets are backed up before processors and restored on failure; client `outputs` maps and client `--output` tokens/SHA checks are verified, as are generated empty-URL libraries; per-processor logs are streamed with `timeout_secs=600` and cancellation. Legacy spec-0 Forge (1.12.2 `version.json` plus bundled `maven/`), 1.7/1.8 `versionInfo`/`install` embedded formats, and NeoForge legacy metadata are supported.
  - **Trust boundary:** Forge/NeoForge processors execute arbitrary third-party Java code from checksum-verified installer/processor artifacts. There is no sandbox; Rune verifies inputs/outputs and rolls back shared library writes, but a malicious or buggy processor can read/write host files and consume resources. Public documentation/UI states this limitation; `SIGILNEST_MINECRAFT_*` auth environment variables are stripped by the host process primitive.
  - **Lifecycle and locking:** `install_loader_locked`/`remove`/`repair` and installer integration preserve `minecraft/mods`, `saves`, and other user data; failed loader install rolls back prior instance metadata or removes a newly created instance. `instances/.locks/<name>.lock` atomic directories (with 1-hour stale recovery) serialize installer/loader/settings/copy/import/delete/export/shortcut mutations across processes; `record_playtime`, `mark_verified`, and raw `instance::save` remain unwrapped as documented residual scope. Stale `cache/loaders/.work-*` directories older than one hour are cleaned on loader lifecycle.
  - **CLI/GUI:** `sigilnest loader list|install|repair|remove`, `--loader`/`--loader-version` on `install`/`instance create`, and GUI actions `loader_versions`, `instance_loader_install`, `instance_loader_repair`, `instance_loader_remove`. Loader changes never bypass M2 authentication requirements.
- M4.1 managed Java workflows (`rune/java.rn`, `rune/config.rn`, `rune/commands.rn`, `rune/gui.rn`, `rune/installer.rn`, `rune/launch_flow.rn`): `discover(data_dir)` merges system candidates with managed runtimes under `data_dir/java/<major>/`, skipping invalid/unhealthy managed directories for selection while listing them as `needs repair`; `pick_runtime` prefers a healthy exact major (managed before system), then the lowest compatible major, and skips unhealthy entries; `resolve_for(required, override, config, env)` honors explicit overrides fail-closed and otherwise auto-installs the required major when `java_auto_install` is true; `install_runtime` fetches `/assets/latest/<major>/hotspot?...`, requires SHA-256/size, verifies and extracts via native primitives, probes the extracted JDK, writes `.sigilnest-java.json`, and swaps atomically under `.lock`; `repair_runtime` checks marker/hashes/probe and reinstalls damaged runtimes; `remove_runtime` canonicalizes/refuses symlinks and unmanaged paths, removes the runtime, clears a matching global override and per-instance Java paths, and reports counts. `installer` now fails closed when no Java is selected (with a compatible stored per-instance Java fallback), fixing audit M-5. `config` adds validated `adoptium_api_url` and `java_auto_install`; CLI adds `java install/repair/remove` and managed listing; GUI dispatches `java_install`/`java_repair`/`java_remove`.

### ADR-014: M4.2.1 SigilNest rebranding and legacy compatibility

- **Identity:** product `SigilNest` (formerly `Glyph`), Cargo package/crate/binary `sigilnest`, Rune namespace `sigilnest::*`, environment prefix `SIGILNEST_`, keyring service `sigilnest`, reverse-DNS application ID `com.sigilnest.launcher`, official domain/website `sigilnest.com`/`https://sigilnest.com` (website not yet verified live), and current Git remote `ValenscoA/glyph-launcher` with intended rename to `ValenscoA/sigilnest`. Rust and Rune architecture boundaries are unchanged; the namespace rename is mechanical, with no launcher policy moved into Rust.
- **Host/data bootstrap exception:** `src/migration.rs` is host startup bootstrap for the default data-directory path (the Rune VM is not yet running and the path is an OS/host concern, like `default_data_dir`/`locate_rune_dir`). It uses `std::fs::File::{try_lock,...}` OS advisory locking, atomic rename, or validated cross-filesystem copy staging. Legacy roots that are symlinks, nested unsafe/absolute/escaping/chained symlinks, and special file types are rejected before rename/copy. The copy path preserves permissions and safe internal relative symlinks, validates byte counts, and cleans staging on failure; interrupted runs recover by cleaning `.sigilnest-migrating-*` under the OS lock. Existing new or legacy paths are never silently overwritten/merged. Rune (`rune/migration.rn`) owns rewriting stored Java paths/shortcut text from the temporary marker, using existing config/instance load/save validation and only updating references whose mapped target exists.
- **Credentials/env compatibility:** Legacy `GLYPH_*` fallbacks are temporary; new variables take precedence, session prefixes are never mixed, debug-only hooks remain debug-gated, and sensitive variables from both prefixes are stripped from children. Keyring migration is Rune-owned via the generic native keyring binding; no plaintext credential files are ever introduced. M2's client-ID/account state and authentication endpoints are unchanged; M4.3 adds explicit offline mode and offline accounts (ADR-015) without bypassing server authentication.
- **Visual identity:** original geometric sigil/nest logo (hexagonal enclosure + angular S ribbon) and lime accent in `ui/assets/sigilnest-{logo,logo-mono,app-icon,watermark,favicon}.svg`; generated PNG/ICO/ICNS under `assets/branding/`; all original GPL-3.0-only. Slint `SigilNestIcon` component, window title/icon, titlebar logo, About/Settings text, watermark, and generated shortcut labels/`StartupWMClass` are rebranded; `slint::set_xdg_app_id("com.sigilnest.launcher")` sets the Wayland/X11 XDG app ID before the window is shown. M4.2.1 visual refinement adds original loader-default instance artwork (`instance-fabric/quilt/forge/neoforge.svg`, selected by auto icon resolution; explicit custom icons win), centers selected-instance artwork, fits action rows at 900x620, separates Minecraft/loader lines when narrow, and adds `accent-text`/improved muted text contrast tokens without changing the M3.2 layout/theme structure.
- **Compatibility/schema:** `accounts.json`, `instance.json`, `config.toml`, loader profile JSON/hash formats, archive exports, shared libraries, and lock paths keep their schemas. The dynamic merged-version key is renamed `sigilnestBaseVersion` (never persisted in profiles/instance metadata). `.glyph-java.json` remains readable; shortcut executable paths are not guaranteed to follow a package binary rename (users may regenerate shortcuts), while data-dir/labels are rewritten when they reference the migrated directory. Historical audit references to Glyph remain intentional and are documented in `docs/REBRANDING.md`. M4.3 upgrades `accounts.json` to schema 2 while reading schema 1/absent-schema records and preserving Microsoft keyring entries; see ADR-015.

### ADR-015: M4.3 offline mode, local accounts, cached Microsoft profiles, and launch resilience

- **Account schema and identity:** `accounts.json` schema 2 is Rune-owned in `rune/accounts.rn`; schema-1/absent-schema records are normalized in memory (Microsoft records gain `account_type: "microsoft"` and `account_id` equal to normalized profile UUID) and upgraded on next save. Offline records carry `account_type: "offline"`, stable `account_id` (32-hex UUID v4), deterministic player `uuid` (Java-compatible MD5 version-3/IETF UUID over canonical UTF-8 `OfflinePlayer:<name>`), and `owned_minecraft: false`. `active` stores stable `account_id`; selectors match stable id, player UUID (dashed/plain), or case-insensitive name. Username validation is `^[A-Za-z0-9_]{3,16}$`; duplicate usernames are rejected case-insensitively across Microsoft/offline accounts. Rename preserves `account_id`, active selection, and worlds; remove never touches worlds or keyring for local accounts. No local tokens/skins/credentials are stored.
- **Microsoft offline eligibility:** `accounts::account_status_at` classifies local accounts (`local_only`), owned Microsoft profiles with ready/expiring/expired tokens (`ready`, `token_expiring`, `expired_credentials`, all offline eligible without keyring/refresh), and ineligible `needs_reauth`, `no_entitlement`, `ownership_unverified`, `invalid_profile`. Cached offline launch preserves cached username/UUID with offline placeholder token `"0"`, user type `"offline"`, session `"-"`, empty XUID/client id. Explicit online launch of a local account errors; offline launch ignores `SIGILNEST_MINECRAFT_*`/`GLYPH_MINECRAFT_*` overrides; temporary auth outages return an explicit offline-fallback error (GUI confirmation dialog), while revoked/entitlement failures never downgrade. Dry-run redaction skips the placeholder `"0"` as a redaction token and never logs secrets.
- **Network policy:** `offline_mode` is validated/persisted by `rune/config.rn` and synchronized into the native guard on config load/save/update and CLI/GUI entry (invalid config treated offline-safe). Native transport fails closed; Rune guards manifest/version refresh, `remote::fetch_text`, downloads, Java install/repair, loader list/install/repair, Microsoft login, `accounts refresh`/`accounts reauthenticate`, auth/refresh, and avatar caching with user-facing errors. Cached manifest/version metadata and SHA-256-verified loader profiles are resolved without network; `java::resolve_offline_for` never auto-installs; offline launch never runs processors. Scope is launcher-controlled network access only, not OS-level sandboxing of Minecraft/mods/third-party processors.
- **Readiness/preparation:** `rune/offline.rn` owns structured checks (metadata, loader profile/outputs, managed downloads hashes or quick presence/size, local Java, active account offline eligibility) and preparation reusing `download::download_all`, `loader::verify_loader`/`repair_loader` only when incomplete, `java::resolve_for`, and existing locks/atomic writes. Worlds/mods/data are preserved. Readiness performs no network calls or mutation.
- **CLI/GUI:** CLI `accounts add-offline|info|rename|remove|list|select|status|refresh|reauthenticate`, `logout`/local-safe remove, `plan`/`launch --offline`, `instance offline-ready|prepare-offline`, `config set offline_mode`. GUI `src/gui.rs` projects account types/offline status/`needs_reauth` and forwards `account_add_offline`, `account_rename`, `account_refresh`, `account_reauthenticate`, `offline_ready`, `prepare_offline`, `launch` offline flag, and fallback confirmation; Slint adds original-theme Add Offline Account, Offline Fallback confirmation, Offline Readiness dialogs, account manager Refresh/Sign In Again, and the login dialog Copy Code/Open Browser/countdown/Cancel/Retry behavior without moving policy into Rust/Slint.
- **Research/limits:** `docs/OFFLINE.md` records PrismLauncher develop source inspection (behavior reference only; no code copied), OpenJDK UUID vectors, Minecraft EULA/LAN/online-mode references, and unverified/manual boundaries (owner-confirmed live Linux x86_64 authentication with the bundled ID; remaining owner-controlled M2.1 checks including GUI sign-in, automatic token rotation, custom client-ID override precedence, authenticated startup, portable/offline-mode live checks, and Windows/macOS offline paths; custom local skins).

### ADR-016: M4.4.1 cross-platform foundation, embedded Rune resources, and CI

- **Embedded Rune resources:** `build.rs` walks `rune/**/*.rn`, emits `OUT_DIR/rune_embedded.rs` with `include_str!`, and `src/host.rs` compiles the embedded entrypoint using a custom `rune::compile::SourceLoader` restricted to the generated static map. Release/default startup never searches CWD, the repository, Cargo manifests, or the developer home. Explicit `--rune-dir`/`SIGILNEST_RUNE_DIR`/`GLYPH_RUNE_DIR` override a directory containing `main.rn` and remain developer-only. Slint UI/SVG resources are embedded by `slint-build`. Isolated copied-binary tests and packaged CI artifact smoke tests prove independence from the source tree.
- **Platform abstraction:** native `sigilnest::platform` centralizes OS/process/hardware architecture (`os_name`, `process_arch`, `native_arch`), executable suffix, Minecraft OS/arch normalization, OS version, standard data/config/cache/temp directory discovery, Java candidate discovery (Linux roots, macOS `java_home -V`, Windows PATH/JAVA_HOME/registry), path/URL opening, and Windows console suppression. Directory conventions are shared with migration; existing data-dir layout is preserved (no silent Windows Roaming/Local relocation). Java runtime architecture is normalized in Rune and selected launch metadata/native libraries use the selected Java runtime architecture.
- **Portability fixes:** archive extraction rejects case-insensitive collisions and additional Windows device names, normalizes ZIP text lookup separators, and retains strict traversal/symlink/size/existing-file protections; native atomic replacement retries transient Windows replacement failures and clears read-only destinations; portable identifiers reject Windows-reserved/trailing-dot names. Process capture/streaming children use Windows `CREATE_NO_WINDOW` while inherited CLI launches retain console output. Windows GUI launch selects `javaw.exe` when available while probing/processors use `java.exe`. Java 9+ Windows argument files are generated only over a 28k conservative command-length threshold, preserve argument order, keep auth flags/values on the direct command line, quote/escape non-secret arguments, and are deleted after the child exits.
- **Testing/CI:** `tests/helpers/sigilnest_test_helper.rs` (compiled by `build.rs`) replaces Bash fake JDKs for cross-platform fixtures, with portable process/launch/processor tests; migration tests run on all OS families; Linux-only gates remain for symlinks/permissions/network namespaces. Native smoke scripts and artifact packaging (tar.gz preserving Unix modes, Windows ZIP) are shared/reusable. `.github/workflows/ci.yml` runs pinned actions with read-only permissions, explicit native primary/secondary runner labels, `--locked`, local fixtures only, native smoke, and temporary 14-day unsigned CI development artifacts; hosted execution is unverified until observed.
- **GUI/credentials:** Slint `1.19.1` remains `backend-winit` + `renderer-software` with embedded assets; no new GUI stack or native dialog dependency. Linux Wayland/X11 and isolated headless Sway verification preserved; Windows/macOS native decorations/HiDPI/theme/dialog polish and a native-frame fallback remain explicitly deferred to M4.4.2/M4.4.3. `keyring` `4.2.0` `v1` platform stores and all migration/no-plaintext policies are unchanged; the project owner has confirmed live Microsoft authentication on Linux x86_64 with the bundled public client ID, while GUI sign-in, automatic token rotation, authenticated launch, portable/offline-mode live checks, Linux aarch64, and Windows/macOS live authentication remain unverified.
- **Residuals:** hosted CI passed all seven jobs and six artifacts were verified; physical Windows/macOS interactive GUI/credential/gameplay verification remains pending; local cross-compilation checks blocked by unavailable Windows/macOS SDK/C headers; legacy Minecraft versions may lack ARM64 native libraries (no third-party substitution); Windows Job Objects/process-tree termination beyond direct kill and Unix process group behavior is unverified; native file pickers/signing/notarization/installers are deferred. See `docs/CROSS_PLATFORM.md`, `docs/CI.md`, and `docs/AUDIT-M4.4.1.md`.

### ADR-009: Logging and error handling

- Host tracing goes to stderr with timestamp and level; filter from `SIGILNEST_LOG` then `RUST_LOG`, default `info`. Rune logs via `sigilnest::log::{debug,info,warn,error}`.
- User-facing progress goes to stdout via Rune `println!`; fatal CLI errors go to stderr via `sigilnest::log::eprintln("error: ...")` and exit code `1`.
- Rune functions return `Result` values with contextual messages; compilation diagnostics are emitted by Rune's `Diagnostics` to stderr.
- Native errors use `std::io::Error` with URL/path context, never token context.
- Success exit codes: `0`; usage/runtime failures: `1`; child launch exit code is propagated when non-negative (`-1` signal termination maps to `1`).

### ADR-010: Download and performance model

- Metadata: Rune `http::get` with `select` + `time::sleep` for timeout and bounded retries; small JSON only.
- Files: Rune schedules items; native `sigilnest::net::download` uses a shared `LazyLock<reqwest::Client>` split across the dependency graph to avoid a second HTTP stack. Downloads stream to a sibling temp file with a 64 KiB buffer, update SHA-1 incrementally, abort on size overflow, verify size and digest, then rename atomically.
- Concurrency: Rune takes pending items, builds a Vec of at most `download_concurrency` futures, `future::join`s that batch, processes results/retries, and repeats. No native scheduler.
- Caching: existing files with matching size and SHA-1 are skipped without network. Asset objects are deduplicated by hash destination path in Rune. Before parsing a cached asset index for verify/launch, `build_full_plans` checks its size and SHA-1 against the base download plan so a tampered index cannot influence the plan even when launch-time verification is disabled. Profile skin avatars are cached separately at `cache/avatars/<uuid>.png` through bounded `sigilnest::net::cache_asset` (size/timeout limits, exclusive temp + atomic rename, no hash requirement); Rune validates the skin URL/path and only requests public profile skin URLs without auth headers. Managed JDK archives are downloaded through `sigilnest::net::download_sha256` (exact size + 64-hex SHA-256, exclusive temp + atomic rename, cancellation/timeout); Adoptium metadata must supply a valid SHA-256, and HTTPS metadata cannot reference a non-HTTPS package URL. Archives are extracted to a unique `.work-<uuid>/extract` directory through `extract_tar_gz`/`extract_zip`; the validated JDK is moved into `java/<major>/` with backup/restore atomic swap and work-directory cleanup. A `.lock` directory serializes Java install/remove/repair across processes (1-hour stale recovery).
- Retries: per-file exponential-ish linear backoff (250 ms × attempt) inside Rune; metadata retries in `remote.rn`.
- Integrity: SHA-1 is Mojang-mandated; size is checked before and after download. Loader artifacts use the same bounded download/verification path with per-file size caps (installers 256 MiB), Maven `.sha256`/`.sha1` sidecar verification, legacy checksum fallback, profile SHA-256, and post-processor `loader_outputs` verification. Launch verification hashes installed files when `verify_on_launch=true`; `sigilnest verify <instance>` checks both vanilla and loader artifacts/profiles/outputs on demand.
- Loader cache/work: loader profiles are small metadata under `meta/loaders/`; installer/processor staging lives in `cache/loaders/.work-<uuid>/` and is bounded/cleaned, while final libraries share `data_dir/libraries`; no second download scheduler is added (Rune remains the scheduler).

### ADR-011: Testing strategy

- Rust unit tests (`cargo test`, 58 tests): native primitive behavior (fs atomic writes, SHA-1/SHA-256 vectors, ZIP and tar.gz extraction + traversal/symlink/duplicate/hardlink rejection, tar safe internal symlinks and executable modes, local HTTP download SHA-1/SHA-256 success/mismatch/HTTP errors, bounded asset cache, exclusive lock directories/mtime, process capture/env validation, platform normalization/Java tree walking, `open_path`/`open_http_url` validation, `set_executable`, UI event bridge, GUI formatting/playtime locations/icon resolution/color parsing/avatar head decode) plus a headless Slint smoke test driving accessible buttons and `WindowEvent` keyboard shortcuts (Ctrl+N/E/,, Escape), log preview/search/copy/color/wrap/bottom/clear, instance copy/import/export/shortcut/delete, view/grouping config persistence, icon picker, Dark/Light/System appearance/accent/watermark/transparency persistence, cached avatar display/refresh, managed Java selection/repair/removal/auto-install persistence, Java probe/apply, account menu selection/logout, login URL validation, and cancellation.
- Rune self-tests (`sigilnest self-test`, 178 checks): rule matrix (OS/arch/versionRange/version/features), version comparison, Java version parsing, placeholder substitution/redaction, config validation (including UI preferences, appearance defaults/validation/persistence, Adoptium URL and auto-install validation), library/classifier selection and classpath order, asset plan dedup/URL construction, path/name validation, instance playtime/verification/export/shortcut validation and icon validation/persistence, profile skin selection/unsafe-URL rejection, avatar cache path validation, Adoptium asset URL/metadata/checksum validation, managed Java runtime marker/hash/selection/path validation, M2 protocol/account-store/device-response validation, and M4.2.1 legacy `.glyph-java.json` marker recognition.
- CLI integration tests (`tests/cli.rs`, 29 tests, no external network): `--help`/`version`, `self-test`, `java`/`process-test` where Java exists, and local fixture HTTP servers serving synthetic manifest/version/client/library/asset index/assets/log config/profile skin PNG and Adoptium metadata/JDK archives; exercises `install`, `verify`, `plan --dry-run`, tamper detection, instance CRUD/settings/export/shortcut/`--icon`, launch playtime/redaction, quick play, config UI preference/appearance updates, profile skin metadata and avatar cache, managed Java install/auto-selection/checksum failure/repair/removal/reference cleanup/lock contention/symlink refusal, install failure without Java (M-5), and `gui_dispatch` actions including appearance/icon/avatar_cache/java_install/java_repair/java_remove updates and invalid `open_url`. M4.2.1 coverage adds default-directory migration (fresh/legacy/both/interrupted/failed/retry), cross-filesystem copy symlink validation, explicit/env override precedence, stored Java path/shortcut rewrite, keyring legacy migration/missing/unavailable states, legacy managed Java marker recognition, and new/legacy env stripping. M4.3.1 adds multi-account persistence/select/rename/remove and unavailable-keyring behavior, non-active removal active preservation, forged offline ownership stripping, ownership-failure refusal, and `unshare -Urn` network-namespace offline account/plan/readiness/launch/prepare operation.
- Live verification (manual, documented in final report): install current latest release `26.4.1` from Mojang, verify all hashes, run `plan --dry-run`, `process-test`, and fail-closed launch without session. Real authenticated launch cannot be automated without credentials; report it as unverified if no session is provided. Live mod-loader verification covers Fabric/Quilt metadata installs and Forge/NeoForge installer/processor installs with `verify` and `plan --dry-run`; actual authenticated modded startup remains an owner-controlled live verification item (M2.1 checklist A–F).
- GUI verification: headless `i-slint-backend-testing` smoke tests (including M4.1 Java manager, M4.2 loader chip/version/remove, and selected-instance editor loader sync) and temporary software snapshots across 900x620/1000x720/1120x760/1280x800; M4.2.1 temporary snapshots in `/tmp/sigilnest-rebrand-shots/` inspected dark/light main views, selected panel, About, settings, accounts, editor, Create Instance, watermark, and app icon (harness removed before final checks). Actual `sigilnest gui` was verified in isolated headless Sway Wayland at all four required sizes with focused frameless windows, app_id `com.sigilnest.launcher`, empty stderr, and `grim` captures. M3.2 also confirmed opaque plus light-translucent configurations (transparent rounded corners and blended surfaces). Cross-platform CI is future work (M6); development verification is Linux x86_64.

### ADR-012: Windows native integration and distribution (M4.4.2)

- **Entry points:** `sigilnest.exe` remains the console-compatible CLI
  (including `gui`/`--gui`); `sigilnest-gui.exe` is a thin GUI-subsystem
  entry point sharing `src/host.rs`, embedded Rune sources, and `src/gui.rs`.
  GUI startup errors use a native message box; console errors remain stderr.
- **Version injection:** `build.rs` accepts `SIGILNEST_PACKAGE_VERSION` for
  CI-only lifecycle builds and injects it into Rune's launcher version,
  Windows VERSIONINFO, and manifest. Normal builds use `CARGO_PKG_VERSION`.
- **Windows native primitives:** `src/native/win32.rs` wraps only
  `IShellLinkW`/`IPersistFile`, AppUserModelID, error message boxes, and Job
  Objects with `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`. Shortcut and process
  policy remain in Rune. `winresource` embeds the original ICO, manifest
  (`PerMonitorV2`, `longPathAware`, `asInvoker`), and VERSIONINFO on Windows
  targets; Linux/macOS builds do not link the Windows crate.
- **Portable mode:** host resolves `--portable` or a validated
  `portable.marker` next to the executable and stores data under
  `<exe-dir>/data`; explicit `--data-dir`/environment overrides retain
  precedence and conflict with `--portable` is rejected. Rune
  `rune/portable.rn` rebases stale managed Java paths after relocation.
- **Installer and packaging:** Inno Setup 7.1.1 (pinned official release,
  SHA-256 + Authenticode checked in CI) builds per-user installers with
  stable `AppId=SigilNest.Launcher`, optional desktop shortcut, Start Menu
  integration, uninstall registration, and data-preserving upgrade/uninstall.
  ARM64 payloads use the x64 installer bootstrapper under Windows 11 Arm x64
  emulation; bootstrapper architecture is reported separately. Portable ZIPs
  include binaries, marker, licenses, README, build info, and `SHA256SUMS`.
- **CI:** `.github/workflows/windows.yml` runs native Windows x86_64/ARM64
  distribution jobs (metadata/resources contract, headless/software GUI
  snapshots, Credential Manager, native smoke, portable/installer lifecycle,
  native GUI probe where a desktop exists) and live Adoptium Java jobs. The
  existing seven-job `.github/workflows/ci.yml` baseline is preserved.
- **Limitations:** artifacts are unsigned; physical desktop/DPI/gameplay
  verification is deferred to M4.4.5; live Microsoft authentication is
  owner-confirmed on Linux x86_64 with the bundled ID, while Windows/macOS
  physical live sign-in remains deferred to M4.4.5 (M2.1); Inno ARM64
  bootstrapper is x64 emulated, not native ARM64.

### ADR-017: M4.4.3 macOS integration and distribution

- **Scope and boundary:** M4.4.3 adds native Apple Silicon (`arm64` /
  `aarch64-apple-darwin`) and Intel (`x86_64` / `x86_64-apple-darwin`)
  macOS integration, an ad-hoc-signed `SigilNest.app` bundle, DMG/ZIP
  distribution, and the `.github/workflows/macos.yml` distribution workflow.
  Rust remains limited to OS/native primitives; launcher policy (classifier
  selection, Java architecture rules, launch arguments, bundle usability
  checks) stays in Rune. No `cfg(target_os = "macos")` policy was scattered
  through `rune/*.rn`; the host supplies `mc_os = "osx"`, `mc_arch`, and
  `os_version`. Windows/Linux behavior is unchanged and no new direct Cargo
  dependencies were added.
- **Native primitives (`src/native/macos.rs`, host-only):** bounded Mach-O /
  universal-binary architecture parsing (thin 32/64-bit either byte order,
  fat headers capped at 64 architectures, bounded prefix read),
  lexical app-bundle root detection for `.../X.app/Contents/MacOS/<name>`,
  and `sysctl` architecture queries (`hw.optional.arm64`,
  `sysctl.proc_translated`). The module compiles on all targets with
  conservative non-macOS fallbacks and is not installed as a Rune module.
- **Platform path/bundle guards (`src/native/platform.rs`):** macOS default
  data/config/cache/temp resolution refuses paths that resolve inside a
  `.app` bundle (lexical component check plus longest-existing-prefix
  symlink canonicalization), falling back to a safe per-user/temp base rather
  than writing into an immutable signed bundle. Java discovery adds
  `/usr/libexec/java_home -V` parsing (paths with spaces/Unicode,
  deduplicated by file identity), `Contents/Home/bin/java` candidates for
  JDK roots and `JAVA_HOME`/`SIGILNEST_JAVA_HOME`, and filtering of the
  `/usr/bin/java` stub. Existing `sigilnest::keyring` boundary is unchanged
  (`keyring 4.2.0` v1 `apple-native` generic password store).
- **GUI lifecycle and native window:** `src/host.rs` classifies an invocation
  of a `.app` bundle executable as an implicit GUI launch when there are no
  arguments and stdin is not a TTY, or when only GUI host flags are present
  (`--data-dir`, `--rune-dir`, `--portable`, `--native-frame`); explicit CLI
  commands always take precedence through
  `SigilNest.app/Contents/MacOS/sigilnest`. macOS defaults to a native
  decorated Slint window (`resolve_native_frame`: `--native-frame` forces;
  `SIGILNEST_NATIVE_FRAME=false` with legacy `GLYPH_NATIVE_FRAME` fallback
  disables; default true only on macOS). Slint `macos-mode` (set from
  `mc_os == "osx"`) handles Command via `modifiers.control`: `Cmd+Q`/`Cmd+W`
  close, `Cmd+M` minimize, `Cmd+,` settings, plus the shared control path for
  `Cmd+N`/`I`/`E`/`L`, clipboard actions in text inputs, and shortcut-dialog
  labels. `Cmd+F` global search is not implemented. Slint/winit's native menu
  may handle `Cmd+Q` before the in-window handler; physical behavior is
  deferred to M4.4.5. Closing the launcher does not terminate a running
  Minecraft Java child, so playtime for that session may not be recorded.
- **Rune-side launch classifier and Java architecture policy:**
  `rune/metadata.rn` normalizes macOS native classifiers
  (`natives-macos`/`natives-macos-patch` -> x86_64, `natives-macos-arm64`/
  `aarch_64` -> arm64, Netty `osx-x86_64`/`osx-aarch_64`), deduplicates and
  selects matching architecture variants, falls back to an available
  x86_64 classifier when no arm64 native exists, and emits an actionable
  arm64 diagnostic (no third-party native substitution). `rune/rules.rn`
  normalizes macOS/OSX and architecture tokens in rules.
  `rune/launch.rn` injects `-XstartOnFirstThread` exactly once on osx when
  the resolved version contains LWJGL 3 (`org.lwjgl`/`org.lwjgl3`
  `lwjgl`/`lwjgl-*` version `3.*`), never for legacy LWJGL 2 or other
  platforms, and derives the classpath separator (`:` vs `;`) from platform
  info. `rune/launch_flow.rn` reports runtime-vs-host architecture
  diagnostics. `rune/java.rn` requires managed runtimes to match the launcher
  **process architecture** (`env["arch"]` / `platform::process_arch()`), not
  merely hardware: arm64 launcher -> arm64 JDK (Adoptium `aarch64`/`mac`);
  x86_64 launcher under Rosetta 2 or Intel -> x86_64 JDK (`x64`/`mac`).
  Mismatched managed markers or probes are `[managed, needs repair]` and
  offline repair is refused; legacy `.glyph-java.json` markers are checked
  identically; explicit/unmanaged `--java` mismatches are reported. Observed
  Adoptium macOS availability: arm64 Java 8 absent (17/21/25 available);
  x86_64 8/17/21/25 available.
- **Packaging and signing design:** `packaging/macos/Info.plist.in` plus
  Bash 3.2-compatible scripts in `scripts/macos/` (shared
  `lib/common.sh`) produce `SigilNest-<version>-macos-<arch>.dmg`, `.zip`,
  and `-SHA256SUMS.txt` with the fixed bundle layout
  (`Contents/{Info.plist,MacOS/sigilnest,Resources/{SigilNest.icns,LICENSE,
  THIRD-PARTY.md}}`) and `LSMinimumSystemVersion=11.0`. Signing is ad-hoc
  only (`codesign --sign -`, identifier `com.sigilnest.launcher`, no
  hardened runtime/entitlements, `spctl` rejection expected and recorded as
  informational). ZIP uses `ditto ... --sequesterRsrc`; DMG uses
  `hdiutil` UDZO/HFS+ with an `Applications -> /Applications` symlink and
  read-only mount/own-mountpoint detach in verification. Checksums are
  generated last. Full details: [docs/MACOS.md](MACOS.md),
  [docs/MACOS-PACKAGING.md](MACOS-PACKAGING.md),
  [docs/MACOS-SIGNING.md](MACOS-SIGNING.md).
- **CI and tests:** `.github/workflows/macos.yml` runs `macos-package`
  (arm64 on `macos-26`, x86_64 on `macos-26-intel`, 120 min), trusted-only
  `macos-java` (90 min, live Adoptium), and `macos-verify-artifacts`
  (independent download/verification) with pinned actions, `contents: read`
  plus read-only `actions: read` for the artifacts-API download, no
  secrets/certificates/releases, and trusted gating for live Java/Keychain
  tests. Automated fixture coverage lives in `tests/macos_launch.rs`
  (legacy/modern/loader classifier and flag rules), `tests/macos_arch.rs`
  (fake-JDK process-architecture matrix, managed repair/offline-refusal,
  legacy markers, Rosetta process-vs-hardware rule), Rune self-tests, and
  Rust unit tests for `macos.rs`, platform bundle/Java discovery, host GUI
  classification/native-frame defaults, and GUI macOS shortcuts.
- **Observed CI:** post-restructure routine runs on `d6e823ca`: `macOS
  Distribution` `52768006374` (`macos-arm64-distribution`, `macos-java-arm64`,
  and `macos-verify-arm64` success; optional Intel jobs skipped), baseline CI
  `52768006290` (6/6 required jobs, optional `macos-x86_64` skipped), and
  `Windows Distribution` `52768006288` (4/4). Historical pre-restructure runs:
  `52758822967` on `30a39919` (`macos-arm64-distribution`, `macos-java-arm64`,
  `macos-java-x86_64` success; Intel cancelled/skipped; downstream
  `macos-verify-*` skipped) and `52746004085` on code-identical `3f7fa817`
  (all four primary macOS jobs success, including `macos-x86_64-distribution`;
  baseline CI `52746004086` 7/7 and Windows Distribution `52746004173` 4/4).
  Full tables and artifact checksums are in `docs/CI.md#m443-ci-results`.
- **Limitations:** artifacts are
  ad-hoc signed without notarization, hardened runtime, or Gatekeeper trust
  (Developer ID/notarization requirements are documented but not
  implemented); no universal binary or macOS portable distribution; physical
  Retina/HiDPI rendering, native menu/window behavior, Gatekeeper UI,
  Finder drag-install, Keychain ACL prompts (ad-hoc CDHash changes on rebuild
  may prompt), live macOS sign-in, real device Java installs, and Minecraft
  gameplay/Rosetta scenarios are deferred to M4.4.5. Tokens remain visible in
  the Java process table during real launches (unchanged).

### ADR-018: M4.4.4 Linux distribution packaging, verification, and dry-run release preparation

- **Scope and boundary:** M4.4.4 adds Linux distribution packaging (portable
  `tar.gz`, AppImage, `.deb`, `.rpm`, Arch binary + source PKGBUILDs, Flatpak),
  shared desktop/AppStream/icon integration, a local container/rootfs test
  harness, runtime/Java/keyring/desktop/lifecycle tests, a defensive artifact
  security audit, a Linux Distribution CI workflow, and fail-closed dry-run
  release preparation. **No production `src/` or `rune/` files changed**:
  the host/Rune boundary, embedded Rune/Slint resources, data-directory
  precedence, portable mode, and legacy Glyph migration are unchanged. No new
  Cargo dependencies were added.
- **Build baseline and staged tree:** one Ubuntu 22.04 (glibc 2.35) rootfs
  build with Rust 1.101.0 produces the shared staged tree
  (`dist/linux/stage/<arch>/`) and `dist/linux/build-info/<arch>.txt`; the
  baseline passes `--remap-path-prefix` so no developer/repository/container
  build paths are embedded. Every format installs from that tree via
  `linux_stage_tree` (never per-format Cargo builds); both `usr/bin/sigilnest`
  (CLI + `gui`) and `usr/bin/sigilnest-gui` are installed. Desktop entry
  `Exec=sigilnest gui`, `StartupWMClass=com.sigilnest.launcher`, and the
  `com.sigilnest.launcher.*` desktop/metainfo/icon assets come from
  `packaging/linux/desktop/` and the original branding assets.
- **Runtime dependency contract:** ELF `NEEDED` is `libfontconfig.so.1`,
  `libgcc_s.so.1`, `libm.so.6`, `libc.so.6`, and the loader; max `GLIBC_2.35`;
  no RPATH/RUNPATH; PIE/NX/full RELRO. `libfontconfig` is a hard load-time
  dependency even for CLI commands because Slint/fontique is linked into the
  shared binary. D-Bus is pure Rust (`zbus`), TLS is pure Rust (`rustls`), and
  Wayland/X11/XKB/GL libraries are dynamically loaded by Slint/winit only for
  the GUI. Distros with glibc < 2.35 (Debian 11, Ubuntu 20.04, RHEL 8) are
  unsupported. Package metadata declares fontconfig and the glibc floor
  (Debian `dpkg-shlibdeps`/`libc6 (>= 2.35)`, RPM ELF auto-requires, Arch
  `glibc>=2.35` for `sigilnest-bin`, `glibc` for the Arch source build,
  Freedesktop 26.08 runtime for Flatpak, host glibc/fontconfig for AppImage).
- **Packaging contract and checksum policy:** `packaging/linux/common/CONTRACT.md`
  and `scripts/linux/common.sh` define identity, version conversions
  (`0.1.0-alpha.4` → `0.1.0~alpha.4` deb/rpm, `0.1.0alpha.4` Arch), arch naming
  (`amd64`/`arm64`, `x86_64`/`aarch64`), artifact names, the staged tree, and
  isolation rules. All formats update the per-arch
  `SigilNest-<version>-linux-<arch>-SHA256SUMS.txt` through locked, atomic,
  mode-`0644` helpers (`linux_merge_checksum` or the equivalent Arch/Flatpak
  helpers) so concurrent builds cannot drop entries. The portable archive adds
  deterministic tar/gzip metadata (`SOURCE_DATE_EPOCH` or recorded build time,
  sorted entries, fixed owner/group, `gzip -n`) and an internal `SHA256SUMS`;
  Rust binaries, RPM (`.comment` stripped), AppImage, Flatpak, Arch, and
  deb/rpm timestamps are not byte-for-byte reproducible.
- **Flatpak sandbox:** `com.sigilnest.launcher` on Freedesktop 26.08 with a
  strict finish-args allowlist (`--share=network`, `--share=ipc`,
  `--socket=wayland`, `--socket=fallback-x11`, `--device=dri`,
  `--socket=pulseaudio`, `--talk-name=org.freedesktop.secrets`). No host/home
  filesystem, session/system bus, or wildcard permissions. Host JDKs are
  hidden; managed Java under the app data directory works; gamepads are not
  exposed. The binary-source manifest is not Flathub-eligible (Flathub builds
  from source); a future submission needs a public source manifest and
  AppStream screenshots.
- **Verification architecture:** per-format tests run in disposable containers
  (Docker/Podman) or the unprivileged `bwrap` rootfs harness with pinned image
  digests, synthetic HOME/XDG, and no host HOME/keyring/socket mounts; the
  rootfs harness unshares user/PID/IPC/UTS namespaces (`--new-session`;
  `--share-net` retained for dependency installation). Host-isolated tests use
  `--data-dir`/temporary HOME/XDG. `test-desktop.sh` runs the actual GUI in an
  isolated headless Sway compositor. `audit-packages.sh` audits artifacts
  defensively without executing them. `test-linux-local.sh` selects the first
  working backend and writes `summary.json`/`summary.txt`. On the current
  workstation Docker was inaccessible and rootless Podman failed on
  `newuidmap`; all local container verification used the rootfs backend and
  Dockerfiles/helpers were statically validated only.
- **CI and release preparation:** `.github/workflows/linux.yml` runs
  `linux-package` (native x86_64 `ubuntu-22.04` and native aarch64
  `ubuntu-22.04-arm`, no QEMU), `linux-flatpak` (`ubuntu-22.04` using the
  pinned Ubuntu 24.04 rootfs harness),
  and `linux-verify-artifacts` (artifacts-API download, checksum/ELF/smoke/deb
  install/audit), with pinned action SHAs, `contents: read` + read-only
  `actions: read`, no secrets, and no publishing. `.github/workflows/release.yml`
  is `workflow_dispatch` dry-run only. `scripts/release/prepare-release.sh` is
  fail-closed: it validates version/commit/metadata/checksums/archive-internal
  checksums/Linux build-ID consistency, withholds outputs on failure, rejects
  synthetic artifacts in real mode, and never creates tags/releases or
  publishes. Publishing is not implemented or activated.
- **Observed verification (rebuilt artifacts at commit `34cc092`; hosted CI
  verified by feature-branch run `53033419685` and integration run
  `53097554621` on main merge commit `3af4ab9`):** local x86_64 rootfs/host results: portable 32/0/0; AppImage
  33/0/1; Debian 238/0/6 (4 distros); RPM 108/0/2 (2 distros); Arch 126/0/2;
  Flatpak 30/0/3; desktop 32/0/1; runtime 96/0 (8 distros); Java 25/0/2;
  keyring 10/0; lifecycle 673/0/20; orchestrator `--all` passed all 7 formats;
  `audit-packages.sh` 264/0/0 on rebuilt artifacts. Security audit: no
  Critical; H-1/H-2/M-1..M-5 fixed; residual L-1..L-11 documented in
  `docs/AUDIT-M4.4.4-SECURITY.md`. Release dry-run: fixture 19/19 passes;
  real-artifact dry-run with hosted Linux artifacts verifies 11/11 and fails
  closed on missing Windows/macOS; negative self-tests pass; portable
  reproducibility check passes. Hosted `Linux Distribution` run
  `53033419685` (commit `264dd92`) and integration run `53097554621` (main
  merge commit `3af4ab9`) passed all four jobs (x86_64, native aarch64,
  Flatpak, artifact verification; verify report 485/0/0). Integration push
  `3af4ab9` also passed baseline CI (`53097554684`), Windows Distribution
  (`53097554708`) and macOS Distribution (`53097554611`); optional Intel
  macOS was skipped and not dispatched. Physical Linux verification is
  deferred to M4.4.5. Full details: [docs/LINUX.md](LINUX.md),
  [docs/LINUX-PACKAGING.md](LINUX-PACKAGING.md),
  [docs/TESTING-LINUX.md](TESTING-LINUX.md),
  [docs/RELEASE-PREPARATION.md](RELEASE-PREPARATION.md),
  [docs/AUDIT-M4.4.4.md](AUDIT-M4.4.4.md).

## 3. Known limitations and deferred work

> Post-M1 audit status: C-1 and H-1..H-7 in `docs/AUDIT-M1.md` are fixed with regression tests. Java 8/17/21/25 live metadata/plan/process compatibility was verified; actual authenticated game launch remains unverified. See `docs/AUDIT-M1.md` for medium/low residual findings and licensing evidence.

- Microsoft/Minecraft authentication, OS keyring storage, multiple accounts, selection, refresh/re-authentication, ownership/profile verification, bundled official public client ID, and `login`/`logout`/`accounts`/`accounts status`/`refresh`/`reauthenticate` commands are implemented in M2/M2.1 and fixture-tested; the project owner has confirmed live Microsoft authentication on Linux x86_64 with the bundled ID, while GUI sign-in, automatic token rotation, custom client-ID override precedence, authenticated launch, portable/offline-mode live checks, Linux aarch64, and Windows/macOS live authentication remain unverified (docs/AUTHENTICATION.md checklist A–F). The temporary `SIGILNEST_MINECRAFT_*` env-session override remains for automation.
- M3/M3.1/M3.2 Slint GUI, instance management, instance editor/log viewer, settings, accounts modal, export/shortcut and playtime metadata, Dark/Light/System themes, accent presets, watermark, optional translucency, custom icons, and cached skin avatars are implemented and exercised on Linux (headless testing backend, isolated headless Sway Wayland window for the final build, and earlier Hyprland/Wayland window); Windows/macOS GUI execution is not yet verified. Slint `1.19.1` raises the workspace MSRV to Rust `1.95`. Planned sidebar sections (Modrinth, mods, resource/shader packs, notes, worlds, servers, screenshots, other logs) are disabled placeholders, not implemented features. Follow-system appearance relies on Slint `Palette.color-scheme` (unknown falls back dark); a live desktop portal theme switch was not exercised. Translucency uses real compositor alpha where supported; no compositor blur/vibrancy or screenshot blur is implemented.
- M4.2 mod loaders (Fabric, Quilt, Forge, NeoForge including legacy Forge formats) support installation/update/remove/repair, recursive inheritance/merge, verified artifacts, processor execution with rollback, and launch planning; modpacks, mod platforms, PrismLauncher import, and extension sandbox remain future work. Forge/NeoForge processors are not sandboxed. Actual authenticated startup of modded instances remains an owner-controlled live verification item (M2.1).
- M4.2.1 rebranding and legacy migration are implemented and verified on Linux; Windows/macOS default-directory migration, Windows/macOS keyring migration, and renamed repository/website publication were not executed. Legacy env fallbacks are temporary; old generated shortcuts keep their executable path (data-dir/labels update when matched), and historical Glyph references remain in migration code/tests/docs/attribution.
- M2/M2.1 authentication, keyring storage, and account management are implemented in `rune/auth.rn`, `rune/accounts.rn`, and `src/native/keyring.rs`; see ADR-008 and `docs/AUTHENTICATION.md`. Automated fixtures cover the bundled official public client ID and full flow; the project owner has confirmed live Microsoft authentication on Linux x86_64 with the bundled ID, while automatic token rotation, GUI sign-in, custom client-ID override precedence, authenticated Minecraft launch, portable/offline-mode live checks, Linux aarch64, and Windows/macOS live authentication remain unverified (checklist A–F).
- Legacy `virtual`/`map_to_resources` asset indexes are rejected; legacy argument/classifier parsing and native extraction are verified live with Minecraft `1.12.2` on Temurin 8.
- No embedded Rune script bundle; runtime lookup requires `rune/` on disk.
- M4.1 managed Java runtime discovery/installation/repair/removal/auto-selection is implemented and verified on Linux x86_64 with live Temurin 21 and 25 archives; Windows/macOS JDK archive layouts/installation paths remain unverified. Custom `adoptium_api_url` mirrors are trusted for metadata (standard default is HTTPS), while downloaded packages are always verified against metadata SHA-256; M4.2 loader metadata/Maven mirrors are similarly trusted for metadata and checksums, while artifacts are verified against available checksums/profile/output hashes. Windows/macOS loader installer/process execution, legacy Forge 1.8 live installs, and actual authenticated modded startup remain unverified; modpacks and extension permissions remain pending.
- Windows/macOS paths and GUI are implemented by inspection, not executed; Linux authentication requires a running Secret Service provider for OS keyring access.
- `SIGILNEST_MINECRAFT_*` session loading is a temporary M1 interface and not secure long-term storage.

- M4.3 offline mode and local accounts are implemented and verified on Linux x86_64 with fixtures/headless Slint; owner-confirmed live Microsoft authentication on Linux x86_64 with the bundled ID; real authenticated Minecraft startup, automatic token rotation, GUI sign-in, Windows/macOS offline paths, and custom local skins remain unverified/deferred. Offline mode blocks launcher-controlled network operations (native transport + Rune guards), not Minecraft/mod/processor network activity; no OS-level isolation is claimed.
- M4.4.3 macOS integration and distribution is complete (native bundle/DMG/ZIP, ad-hoc signing, macOS Distribution CI) and hosted-CI verified: post-restructure routine runs on `d6e823ca` passed `macOS Distribution` run `52768006374` (`macos-arm64-distribution`, `macos-java-arm64`, `macos-verify-arm64` artifacts-API download/checksum/bundle/signature/DMG verification; optional Intel jobs skipped), baseline CI `52768006290` (6/6), and Windows Distribution `52768006288` (4/4); historical x86_64 verification on `3f7fa817` (run `52746004085`) is preserved and Intel is optional behind `workflow_dispatch` `include_intel=true`. Physical Retina/window/Keychain/sign-in/Java/gameplay verification is deferred to M4.4.5. Developer ID signing/notarization and Gatekeeper trust are not implemented; see ADR-017, `docs/MACOS.md`, `docs/MACOS-PACKAGING.md`, and `docs/MACOS-SIGNING.md`.
- M4.4.4 Linux distribution packaging and dry-run release preparation are implemented; local x86_64 rootfs/host verification passed on the rebuilt artifact set (portable, AppImage, Debian, RPM, Arch binary, Flatpak, desktop, runtime, Java, keyring, lifecycle; see ADR-018 and `docs/AUDIT-M4.4.4.md`). Hosted `Linux Distribution` run `53033419685` (commit `264dd92ccd14bf3107f5dcdae834925a258154b4`) and integration run `53097554621` (main merge commit `3af4ab9a03377b305daafd1dcb41c1a1fe8b12e1`) both passed all four jobs including native aarch64 and artifact verification (485/0/0; 11 artifacts independently downloaded and checksum-verified per run); integration push `3af4ab9` also passed baseline CI (`53097554684`), Windows Distribution (`53097554708`) and macOS Distribution (`53097554611`), with optional Intel macOS skipped and not dispatched; `audit-packages.sh` 264/0/0 locally. Pending/deferred: Docker/Podman runtime verification (daemon inaccessible/rootless Podman broken on this host), aarch64 local execution (no host; hosted native verified), Flathub-eligible source build (not implemented; current bundle is binary-source only), package signing, and physical Linux verification (M4.4.5). Residual security findings L-1..L-11 remain documented; no Critical/High findings are open. Production Rune/Rust measurements are unchanged from M4.4.3 (no `src/`/`rune/` changes): raw 13,928 Rune / 8,273 Rust (1.68:1; Rune 62.7%); nonblank/noncomment 13,251 / 7,675 (1.73:1; Rune 63.3%); packaging/test/release additions are reported separately.

## 4. Verification record (2026-12-28, Linux x86_64)

Checks run after the final M4.3 code edits (debug build unless noted; Linux x86_64):

- `cargo fmt --check`, `cargo clippy --all-targets -- -D warnings`, `cargo build`, and `cargo check --release`: pass. `cargo run -- --help`, `cargo run -- version`, and `cargo run -- self-test` produce SigilNest branding; the SigilNest executable is `target/debug/sigilnest` and `target/release/sigilnest`.
- `cargo test`: 61 Rust unit tests (native primitives, audit fixes, OS keyring, GUI formatting, M3.2 helper tests, M4.1 SHA-256/archive/Java/lock helpers, bounded loader/download/stream-timeout helpers, M4.2.1 migration locking/copy/symlink tests, M4.3 MD5/offline helpers, M4.4.1 platform directory/archive case-collision tests, headless GUI smoke test) and 30 offline CLI integration tests pass.
  - M4.2 native/unit additions cover bounded SHA-1/SHA-256 downloads with unknown lengths/size limits, bounded ZIP text reads, and streaming-process `timeout_secs` termination. CLI loader fixture tests cover Fabric/Quilt/Forge/NeoForge metadata/installers (modern processors and legacy 1.12/1.7 formats), inheritance merging, processor output/server-side behavior, checksum/profile rejection, path traversal/inheritance cycles, lock contention, update/repair/removal, data preservation, and GUI loader actions/create; the headless smoke test covers loader chip selection and editor loader removal while preserving data.
  - Native/unit tests cover M1 audit primitives, keyring/OS roundtrip, `getrandom` UUIDs, private permissions, copy-tree/tail/symlink/set-executable primitives, platform executable/open-path/open_http_url validation, streaming redaction, local streaming cancellation, bounded asset cache, SHA-256 vectors, SHA-256 download verification/mismatch, tar.gz/ZIP extraction safety (traversal, duplicates, existing files, hardlinks, escaping/internal symlinks, executable modes), exclusive lock dir/mtime, UI event bridge, log layout formatting, duration/icon/color parsing, avatar head decode/fallback, and the headless Slint smoke test (accessible buttons plus Slint window-event shortcuts, preview-launch log events, search/copy/color/wrap/bottom/clear, instance copy/import/export/shortcut/delete, icon picker and icon persistence, Dark/Light/System appearance, accent/watermark/transparency toggles and persistence, cached avatar display and refresh, managed Java select/repair/remove/auto-install toggle, settings view/grouping persistence, Java probe/apply, account menu/logout, login URL validation, cancellation callback).
  - CLI integration tests cover install/verify/plan/tamper/launch, audit regressions, M2 mocked auth/accounts/refresh/profile skins/avatar cache/device-response validation, M3 instance CRUD/settings/export/shortcut, `--icon` validation/persistence, playtime metadata, quick-play server/world/conflict, Java set/auto, managed Java Adoptium auto-install/checksum mismatch/repair/removal/reference cleanup/lock contention/symlink refusal/GUI install+remove dispatch, M-5 failure behavior, and `gui-dispatch` state/refresh/create/config/appearance/icon/avatar_cache/probe/plan/launch/log-redaction/open_url-validation actions.
  - M4.3 tests cover Java-compatible offline UUID vectors/case sensitivity/username validation, schema-1 to schema-2 normalization, stable account IDs, duplicate rejection, rename/remove world preservation/no keyring, Microsoft eligibility classification (ready/expiring/expired vs needs_reauth/no_entitlement/ownership_unverified/invalid_profile), temporary auth outage vs revocation classification, offline launch auth fields/dry-run redaction, `offline_mode` persistence and native policy sync, local account lifecycle/launch with zero fixture-server requests and ignored env overrides, cached Microsoft offline play without keyring secret or network, explicit outage fallback with no unconfirmed launch, revocation refusal, Fabric loader readiness and `prepare-offline` repair preserving worlds, blocking manifest/version/login/Java/loader/install operations while offline, and GUI dispatch fallback payload; the headless Slint smoke test covers offline settings persistence, Add/Rename/Remove offline account UI, and the offline readiness dialog. M4.3.1 adds multi-account persistence/select/rename/remove and unavailable-keyring behavior, forged offline ownership stripping, ownership-failure refusal, and network-namespace offline operations.
- `sigilnest self-test`: 228 checks passed (M1 rules/metadata/launch/config, M2 protocol/account store/device-response validation, M3 quick-play/legacy fallback/instance copy-import-delete-export-shortcut-settings/playtime-verification/UI preferences, M3.2 appearance/icon/profile-skin/avatar-cache validation, M4.1 Adoptium metadata/URL/checksum, Java marker/hash/selection/path validation, M4.2 loader URL/config validation, Maven coordinate/path/version checks, deterministic inheritance/library/argument merge, legacy `minecraftArguments` override, instance lock contention/release, M4.3 offline UUID/schema/eligibility/network policy, M4.3.1 active-removal/forged-identity/ignoreList normalization, and M4.4.1 platform OS/arch/directories, reserved identifier, Java architecture/javaw, macOS shortcut normalization, and Windows argument-file ordering/secret-separation checks).
- GUI on Linux: 34 headless `i-slint-backend-testing` software snapshots across 1000x720, 1120x760, 1280x800, and 900x620 from M3.2 were visually inspected and fixed for layout, typography, icon picker, dialog, and spacing issues; the temporary snapshot harness and `renderer-software` dev feature were removed. M4.2 temporary software snapshots (Create Instance at 1000x720 with Forge loader/version picker and busy status; editor Version Mod Loader section at 1000x1150) were visually inspected; the temporary harness/feature were removed before final checks. M4.2.1 final verification ran actual `sigilnest gui` in isolated headless Sway Wayland at 900x620, 1000x720, 1120x760, and 1280x800: focused frameless windows with app_id `com.sigilnest.launcher`, empty stderr, and `grim` captures at `/tmp/sigilnest-rebrand-shots/wayland-main-*.png`. Temporary software snapshots (harness removed before final checks) captured/inspected dark+light main views, selected-instance panel, About dialog, global settings, account manager, instance editor (fixed loader-choice sync), Create Instance dialog, new watermark, and 512px app icon under `/tmp/sigilnest-rebrand-shots/`; no clipping or residual Glyph branding was found. That compositor has no keyboard/pointer devices, so button callbacks and real Slint keyboard events are verified by the headless smoke test (including Java manager and loader workflows); the live Hyprland desktop was not touched. M4.3 final verification ran the actual `sigilnest gui` in isolated headless Sway Wayland at 900x620, 1000x720, 1120x760, and 1280x800 with a seeded local offline account and `offline_mode = true`: focused frameless windows with app_id `com.sigilnest.launcher`, empty stderr, working bottom-left "Offline mode · local offline account" status/indicator, and `grim` captures in `/tmp/sigilnest-m43-shots/wayland-main-{900x620,1000x720,1120x760,1280x800}.png`; no clipping or residual old branding. The isolated Sway seat has no input devices, so M4.3 offline settings persistence, Add/Rename/Remove offline account dialogs, and offline readiness dialog behavior are covered by the headless Slint smoke test.
- Real mod loader tests (Linux x86_64, live Fabric/Quilt metadata, Forge/NeoForge Maven metadata/installers/processor artifacts): Fabric `0.16.10` and Quilt `0.16.0` installed on Minecraft `1.21.1`; Forge `1.21.1-52.1.22` and NeoForge `21.1.269` installed on `1.21.1` with real client processors run by Java 21; Forge `1.12.2-14.23.5.2864` and `1.7.10-10.13.4.1614-1.7.10` installed on their respective Minecraft versions (including legacy checksum-array handling). Every live install passed `sigilnest verify` and `sigilnest plan --dry-run` with the expected loader main class/arguments (`KnotClient`, Quilt loader main class, `BootstrapLauncher`/`ForgeBootstrap`, and `launchwrapper.Launch` with FML tweaker). M4.3.1 live isolated offline startup with a local account reached actual Minecraft main menus on Vanilla 1.7.10/1.12.2/1.20.4/1.21.1/26.4.1 and Fabric 0.20.1/Quilt 0.30.2/Forge 1.21.1-52.1.22/NeoForge 21.1.269; 26.4.1 completed create/load/save/clean-quit/reopen. NeoForge initially failed module resolution because its `-DignoreList` did not include SigilNest's `client.jar`; `launch::ensure_client_jar_ignored` fixed it and was retested. Actual authenticated game startup was not performed (M2 pending); world lifecycle beyond main menu was run only on 26.4.1; legacy plan verification used Java 21 and did not claim game runtime compatibility.
- Real managed Java tests (Linux x86_64, live Adoptium API): Temurin JDK 21 (`21.0.13.1+2`, 198 MiB, 454 extracted regular/symlink entries) installed via `sigilnest java install 21`, verified SHA-256, installed marker, `bin/java -version`, detected `needs repair` after release corruption, repaired via real re-download, selected with `java set`, executed via `process-test` exit 0, and removed with global override cleanup. Temurin JDK 25 (`25.0.5.1+2`, 134 MiB) installed, executed `java -version`, reported healthy, and removed. No Minecraft authentication was performed.
- M4.4.1 local verification (Linux x86_64): embedded Rune/Slint release artifact ran from an extracted directory with an unrelated CWD; `scripts/test-native-linux.sh` passed 27 checks including optional isolated Wayland GUI smoke; `scripts/package-ci-artifact.sh` + SHA256SUMS archive extraction passed; `actionlint` v1.7.12, ShellCheck v0.12.0, and PowerShell parser 7.7.1 validated workflow/scripts. Hosted run `52349147028` passed all seven jobs; all six platform artifacts were downloaded via the API, byte sizes and SHA-256s verified, and archive `SHA256SUMS` checked; physical Windows/macOS interactive runs remain unverified; local Windows/macOS/ARM64 cross-compilation was blocked by unavailable SDK/C headers/toolchains.
- M4.4.2 CI verification (final): baseline seven-job run `52686255202` and Windows Distribution run `52686255145` (commit `a311fbd`) passed all jobs. Local Linux formatting, Clippy all targets, 61 unit tests, 31 CLI tests, 228 Rune checks, release build, MSRV 1.95 check, native smoke (26 pass/1 optional GUI skip), actionlint, PowerShell parser, and Windows-target `win32.rs` compile check passed. Hosted baseline smoke: Windows 27 pass/1 skip, macOS 28 pass/1 skip, Linux 26 pass/1 skip. Windows Distribution verified x86_64 and ARM64 PE metadata, strict embedded manifest XML, icons, VERSIONINFO, native smoke (27 pass/1 skip), credential manager, Inno installer and portable lifecycle, native GUI startup/graceful close, and artifact checksums; artifacts were downloaded independently and verified. Physical Windows/macOS desktop/gameplay verification remains deferred to M4.4.5.
- Production code measurement (M4.4.2, consistent exclusions: `rune/*.rn` excluding `rune/selftest.rn`; `src/*.rs` + `src/native/*.rs` excluding `#[cfg(test)]`-gated items/modules): raw **12,821 Rune** vs **7,353 Rust** lines - ratio **1.74 : 1** (Rune 63.6%, Rust 36.4%); nonblank, noncomment source lines **12,236 Rune** vs **6,900 Rust** - ratio **1.77 : 1** (Rune 63.9%, Rust 36.1%). Comment-only detection treats leading `//`/`///`/`/*`/`*`/`*/` lines as comments; trailing comments on code lines count as code. Test-only raw lines: 807 Rune self-test, 2,624 Rust unit-test, 6,007 CLI integration, 128 portable helper, 463 Unix test/smoke scripts, 1,992 PowerShell automation lines (9 scripts), 619 CI workflow YAML lines (ci.yml 259 + windows.yml 360), 105 Inno Setup lines, 73 Windows packaging README lines; packaging/automation scripts are separate from production application logic. Rust production growth (+549 raw vs the prior local count) is concentrated in Windows Win32/COM primitives (`win32.rs`), GUI-subsystem/portable/version host entry points, embedded resource build support, platform discovery, and debug-keyring test isolation, not launcher policy moved from Rune.
- Live Mojang metadata/install/verify/plan matrix (2026-12-27): `1.12.2` on Temurin 8 (`1327/1327`), `1.20.4` on Temurin 17 (`3845/3845`), `1.21.1` on OpenJDK 21 (`3949/3949`), `26.4.1` on OpenJDK 25 (`5474/5474`); `process-test` exited 0 for all four; `sigilnest manifest --refresh` and replay install used the bounded native transport successfully. Current `26.4.1` plan includes `default-user-jvm` flags, logging, natives paths, classpath, main class, and redacted session placeholders.
- M2 authentication endpoints were verified against current Microsoft Learn device-code documentation, Microsoft/Azure docs, current Minecraft Wiki documentation (2026-12-27), the Minecraft Java Edition API approval article, and PrismLauncher current source; unauthenticated live probes confirmed `/launcher/login` expects `xtoken`, `/authentication/login_with_xbox` expects `identityToken`, and both `/authentication/login_with_xbox`, `/entitlements/license`, `/entitlements/mcstore`, and `/minecraft/profile` respond on `api.minecraftservices.com`.

Not verified and explicitly deferred:

- The project owner has confirmed live Microsoft authentication on Linux x86_64 with the bundled official public client ID (reported by the project owner; not re-executed by agents/CI). No real Minecraft account credentials were used in automated tests; the protocol flow is verified against local fixtures/mock servers and the real OS keyring path was exercised separately. GUI sign-in, automatic token rotation, custom client-ID override precedence, authenticated Minecraft launch/in-game login, portable/offline-mode live checks, Linux aarch64, and Windows/macOS live authentication remain unverified; do not claim authenticated Minecraft launch works until a human completes it (docs/AUTHENTICATION.md checklist A–F). Observed local M2.1 counts are 264 Rune self-test checks, 63 Rust unit tests, 20 authentication integration tests, and 31 CLI integration tests; local quality gates passed; hosted CI runs `52676954242` (commit `7e06b73`) and `52682843841` (post-merge commit `50b177a`) passed all seven jobs and all six artifacts were checksum-verified.
- Windows/macOS execution and GUI (including frameless-window behavior); Windows/macOS default-directory migration and real OS keyring credential migration; Windows/macOS loader installer/processor paths and Windows/macOS offline paths; actual authenticated modded Minecraft startup; legacy Forge 1.8 live installs; mod platforms/modpacks; extension sandbox; legacy `virtual`/`map_to_resources` asset indexes; legacy M1 env-session override remains temporary; `https://sigilnest.com` is not verified live and the GitHub remote rename remains project-owner action. Compositor blur/vibrancy and screenshot blur are not implemented; planned sidebar sections remain disabled placeholders. A live desktop portal theme switch (`ui_theme = "system"`) was not exercised; Slint `Palette.color-scheme` falls back to dark when unknown. M4.3 live Minecraft `--userType offline` behavior across versions, online-mode server rejection, Realms behavior, local custom skins, and OS-level network isolation remain unverified/not claimed; offline mode blocks launcher-controlled network operations only.
