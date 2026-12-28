# AGENTS.md

Persistent constraints for coding agents working on SigilNest Launcher.

## Mission

SigilNest (formerly Glyph) is a Rune-first Minecraft launcher inspired by PrismLauncher. Rune owns launcher workflows, metadata resolution, instance state, download orchestration, argument construction, configuration, and extension logic. Rust is the native host and exists only where Rune or its official modules are insufficient, or where OS, security, cryptography, or performance requires native code.

The project is pre-1.0 and the initial CLI proof of concept is the current milestone. Do not claim parity or unimplemented features as working.

## Non-negotiable boundaries

- Do not move launcher logic into Rust because it is easier there. Before adding a native binding, check `rune` and `rune-modules` `0.14.2` upstream source and document the limitation in `docs/ARCHITECTURE.md` and `docs/RESEARCH.md`.
- Native modules are transport/OS/security primitives. They must not contain version resolution, rule evaluation, dependency resolution, download scheduling, instance policy, or launch-argument policy.
- Keep `rune/` as the source of truth for launcher behavior. `src/` must remain a thin host plus native primitives.
- Do not introduce Qt, Electron, C++, or a second scripting language. Slint (`ui/main.slint` + `src/gui.rs`) is the only UI toolkit; the Slint shell may render state and forward events/commands, but must not own launcher policy or duplicate Rune command logic.
- Do not replace Rune modules that already work. Current deliberate choices:
  - Use Rune `json`, `toml`, `time`, and `future` modules for parsing, scheduling/backoff, and async concurrency.
  - Use `sigilnest::fs` because `rune_modules::fs` only exposes `read_to_string`.
  - Use `sigilnest::net::download` and `sigilnest::net::request` because Rune's `http` client has no per-request timeout configuration, no bounded response reader, and no streaming-to-file verification path. Rune still owns manifest/auth protocol, retry policy, caching, and parsing.
  - Use `sigilnest::net::cache_asset` only for bounded caching of public profile skin images to an exclusive temp file with atomic rename (size/timeout limits, no hash requirement); Rune validates the URL, cache path, and refresh policy. Never send tokens or auth headers for skin downloads.
  - Use `sigilnest::net::download_sha256` for Adoptium/Temurin JDK package downloads (exact size, 64-hex SHA-256, exclusive temp, atomic rename, timeout/cancellation); Rune owns metadata validation, URL policy, retry, and installation.
  - Use `sigilnest::net::{download_sha1_bounded,download_sha256_bounded}` for loader installer/artifact downloads where metadata omits size or hashes; they share exclusive-temp streaming verification/atomic rename with `DownloadLimits` size bounds. Rune owns sidecar checksum resolution, URL policy, retries, and installation.
  - Use `sigilnest::net::form_encode` for OAuth application/x-www-form-urlencoded bodies (Rune lacks a form encoder).
  - Use `sigilnest::process` because Rune's `process` module lacks `current_dir`, per-command environment control, timeout/output bounds, and auth-env stripping.
  - Use `sigilnest::crypto`, `sigilnest::archive`, and `sigilnest::util::regex_is_match` because Rune has no first-party equivalents. ZIP extraction must reject traversal, all symlinks, unsafe Windows names, duplicates, and overwrites. `sigilnest::archive::extract_tar_gz` is only for managed JDK archives: it enforces 20,000-entry/1 GiB limits, rejects traversal/hardlinks/unsupported types/duplicates/existing files/unsafe names, preserves sanitized executable bits, and permits only deferred internal relative symlinks whose targets are non-symlink files canonically inside the extraction root on Unix.
  - Use `sigilnest::crypto::{sha256_string,sha256_file}` for Adoptium package/marker integrity and M4.2 canonical loader profile/output verification; Mojang metadata remains SHA-1, and loader artifacts use Maven `.sha256`/`.sha1` sidecars as published.
  - Use `sigilnest::archive::read_zip_text(archive, entry, max_bytes)` only for bounded text entries from verified loaders (processor `META-INF/MANIFEST.MF`, bounded legacy metadata); never unbounded extraction into memory.
  - Use `sigilnest::fs::{create_dir,modified_unix}` only as generic atomic lock-directory and stale-lock timestamp primitives for Rune-owned Java runtime and instance operations.
  - Use `sigilnest::platform::java_candidates` only to enumerate OS-specific candidate executable paths; Rune probes and selects Java versions.
  - Use `sigilnest::platform::{executable_path,open_path}` only for OS executable discovery and opening an already-validated path/URL via `xdg-open`/`open`/`explorer`; Rune validates URL schemes, folder scopes, and paths. The login modal's validated device-code verification URL may call the narrow native HTTP(S) opener while the Rune login worker is busy polling.
  - Use `sigilnest::fs::set_executable` only to mark generated Unix shortcuts executable; Rune owns shortcut content and validation.
  - `sigilnest::ui::device_code` only delivers the validated device-code URI/code to the GUI; Rune still owns the Microsoft device-code/auth flow.
- Use `sigilnest::ui` only for GUI event/progress/status/cancel bridging; use `sigilnest::process::run_streaming` only as generic streaming with redaction values, optional log output, and optional `timeout_secs` supplied by Rune. GUI launch logs must be redacted before they reach the event sink or log file; prepared real auth tokens/arguments must never enter Slint properties or JSON responses.
- Use `sigilnest::fs::{copy_tree,read_tail,is_symlink}` only as generic filesystem primitives; instance CRUD/settings/quick-play/auth policy stays in Rune.
- `chrono` (local timestamp formatting) and `image` (PNG-only decoding of cached skin avatars) are host presentation dependencies; both were already transitive. Theme/appearance validation, icon metadata, profile skin metadata, and avatar cache policy remain in Rune; Rust may derive presentation tokens, resolve validated icon names to original SVGs, and crop/blend cached 8x8 skin heads.
- Keep the native API surface small and generic. New launcher-specific native functions need explicit justification and tests.
- Managed Java runtimes live under `data_dir/java/<major>/` with a Rune-owned `.sigilnest-java.json` integrity marker; legacy `.glyph-java.json` markers must remain recognized and healthy (no forced reinstall). Rune validates Adoptium metadata/SHA-256/size, probes the extracted JDK (including macOS `Contents/Home` layout), swaps atomically under `java/.lock`, repairs damaged marker/hash/probe state, and removes only canonical child directories under `java/` while clearing matching global/instance overrides. Runtime install/remove/repair policy stays in `rune/java.rn`, never in Rust or Slint.
- Mod loader behavior lives in `rune/loader.rn` (plus manifest/metadata/instance/installer/launch_flow integration): Fabric/Quilt/Forge/NeoForge metadata discovery and compatibility/stable filtering; Maven sidecar checksums; recursive `inheritsFrom` resolution and deterministic merge; canonical profiles at `data_dir/meta/loaders/<minecraft>/<loader_id>.json` with SHA-256 recorded in instance metadata; shared library downloads; installer extraction; Forge/NeoForge processor planning/execution and output verification; install/update/remove/repair lifecycle; stale work cleanup. Processors execute unsandboxed third-party Java from checksum-verified artifacts: never claim sandboxing, keep logs bounded/redacted, back up/restore shared library targets, and preserve user `mods`/`saves`/other data. Instance mutations acquire `instances/.locks/<name>.lock` (1-hour stale recovery). Config loader repository URLs are validated by Rune; defaults are HTTPS.
- Rebranding and legacy migration rules: product/command identifiers are SigilNest/`sigilnest`; Rune namespace `sigilnest::*`; environment prefix `SIGILNEST_`; keyring service `sigilnest` (legacy `glyph-launcher` migrated only after verified write/readback; logout clears both); Wayland/X11 app ID `com.sigilnest.launcher`; original brand assets in `ui/assets/sigilnest-*.svg` + generated icons in `assets/branding/` under GPL-3.0-only. Legacy default data directories (`glyph`/`Glyph`) may migrate only through `src/migration.rs` host bootstrap + `rune/migration.rn` path rewrite: lock, validate symlinks/traversal, atomic rename or validated cross-filesystem copy, never overwrite an existing new directory, never migrate explicit `--data-dir`/env overrides or unrelated directories, preserve permissions/user data, clean interrupted staging, and update only migrated-resource paths/shortcuts. Legacy `GLYPH_*` env vars are temporary fallbacks with new-prefix precedence and no cross-prefix session mixing; strip both sensitive prefixes from children. Historical references in `docs/AUDIT-M1.md`, migration code/tests, and attribution are intentional.

## Repository layout

- `rune/main.rn`: CLI entrypoint and top-level dispatch.
- `rune/*.rn`: Rune launcher logic (rules, metadata, loader discovery/merge/profiles/processors in `loader.rn`, downloads, Java discovery, instances, launch, configuration, self-tests, GUI state/actions, accounts).
- `ui/main.slint`, `ui/theme.slint`, `ui/types.slint`: Slint shell, theme/type contracts, views/components/windows/dialogs (including `ui/components/loader-chip.slint`), and original GPL-3.0-only SVG assets under `ui/assets/`.
- `src/gui.rs`: Slint host bridge (worker Rune VM, JSON action forwarding, redacted event/log projection, presentation-only log wrapping/search).
- `src/host.rs`: Rune context construction, source loading, VM execution, host configuration, logging initialization.
- `src/native/`: minimal native modules installed under `sigilnest::*`.
- `src/migration.rs`: host default data-directory migration bootstrap (locking, validated atomic rename/cross-filesystem copy, marker for Rune path rewrite); not launcher policy.
- `rune/migration.rn`: one-time stored Java-path/shortcut rewrite after host migration.
- `assets/branding/`: generated SigilNest PNG/ICO/ICNS icons and ownership/generation documentation.
- Instance default artwork: `ui/assets/instance-{release,snapshot,legacy,modded,fabric,quilt,forge,neoforge}.svg`; `src/gui.rs::resolve_icon_variant` maps `auto` to loader-specific variants 9-12 for Fabric/Quilt/Forge/NeoForge while explicit custom icon names always win.
- `docs/REBRANDING.md`: rebranding scope, migration/compatibility guarantees, residual legacy references, external GitHub rename instructions.
- `docs/RESEARCH.md`: verified upstream findings and constraints.
- `docs/ARCHITECTURE.md`: architectural decisions, boundaries, data flow, and known limitations.
- `docs/AUDIT-M1.md`: post-M1 engineering audit, remediation status, Java matrix, and residual debt.
- `ROADMAP.md`: incremental milestones and acceptance criteria.
- `tests/`: Rust integration tests for the CLI and Rune behavior.

## Development workflow

- Inspect the relevant Rune and PrismLauncher upstream source before relying on an API or format. Verify APIs against actual source, not memory.
- Document significant architectural decisions in `docs/ARCHITECTURE.md` before implementing them.
- Build and test after each meaningful step. Fix compilation errors and failing tests before moving on.
- Before editing exported Rust symbols or shared contracts, check callers and update them in the same change.
- Use `cargo fmt --check`, `cargo test`, and the Rune self-test before committing.
- When changing launch/install behavior, run the narrow tests plus `sigilnest self-test`; when changing native code, run its unit tests.
- Keep commits atomic and verified. Use Conventional Commits. Never commit credentials, access tokens, or build artifacts. Never force-push or rewrite shared history. Do not push without explicit approval.

## Rune coding conventions

- Keep Rune code in `rune/` and declare modules from `rune/main.rn` with `mod name;`. The host compiles `rune/main.rn` with Rune's `FileSourceLoader`.
- Entrypoint signature is fixed by the host:
  `pub async fn main(args, data_dir, launcher_version, launcher_name, mc_os, mc_arch, os_version)`
  and must return an integer exit code (`0` success).
- Use `Result` values and `?` for fallible flows. Return clear human-readable error strings; the top-level handler writes `error: ...` to stderr and exits non-zero.
- Use Rune's `println!` for user output. Use `sigilnest::log::eprintln` for plain stderr because Rune `0.14.2` has no `eprintln!` macro. Use `sigilnest::log::{debug,info,warn,error}` for structured host logging.
- Rune has no `mut` keyword; values are mutable by default. Avoid tuple/object destructuring patterns on dynamically typed values; access tuple fields with `.0`, `.1` and object entries with `entry.0`, `entry.1` to avoid compiler warnings.
- `str::split` returns an iterator; call `.collect::<Vec>()` before indexing.
- Native functions taking owned `String` or `Vec` can move/take Rune locals. Prefer borrowed parameters (`&str`) for sync native functions, and pass `.clone()` to native async functions that take owned values when the value is reused.
- Never print, log, or serialize an access token. Dry-run launch output must always redact it.

## Security rules

- Never expose authentication tokens in logs, panics, errors, or diagnostics.
- Real launches use the active Microsoft account managed by `rune/auth.rn` and `rune/accounts.rn`; do not add an offline-mode shortcut and present it as authenticated launching. The complete `SIGILNEST_MINECRAFT_*` environment session remains a temporary automation/test override. `process-test` exercises process launching separately.
- Store refresh tokens and Minecraft access tokens only in the OS keyring through `sigilnest::keyring`; never write tokens to config, `accounts.json`, logs, panics, errors, or diagnostics. `accounts.json` is non-secret metadata and must remain owner-only (0600 on Unix). Never bundle or reuse another launcher's Microsoft client ID; require a user-registered Entra public client ID and document Minecraft API approval requirements.
- Profile skin metadata in `accounts.json` is non-secret (`skin_url` must be HTTP(S), bounded length, no control characters; `skin_variant` is `SLIM`/`CLASSIC` or empty). Avatar PNGs are cached only under `data_dir/cache/avatars/<uuid>.png` from validated UUIDs/URLs, bounded by `sigilnest::net::cache_asset`; corrupt/invalid files fall back to original SVG avatar art. Do not treat avatar cache files or skin URLs as credentials.
- Debug-only test hooks (`SIGILNEST_KEYRING_TEST_DIR`, `SIGILNEST_AUTH_TEST_BASE_URL`) must remain gated by `cfg!(debug_assertions)` or `is_debug_build()` and must be ignored in release builds.
- Strip `SIGILNEST_MINECRAFT_*` variables from child processes (enforced in `src/native/process.rs`). Note that Java requires the Minecraft access token as a command-line argument, so it is visible in the process table for real launches; document this limitation.
- Treat downloaded files and third-party Rune scripts as untrusted:
  - Verify expected size and SHA-1 before atomic rename; write to a sibling temporary file first.
  - Reject absolute paths, `..`, drive prefixes, and backslash traversal in archives; enforce entry and uncompressed-size limits.
  - Validate version, instance, asset, and logging ids against a strict character allowlist before using them in paths.
  - Use TLS (`rustls` via reqwest) with explicit connect, request, and download timeouts and bounded retries.
- SHA-1 is used only because Mojang's metadata specifies it. Do not use it for authentication or new integrity protocols.
- Third-party Rune extensions are not implemented. Future extensions must run in a separate VM with explicit capabilities/permissions, path scoping, instruction/memory budgets, and no implicit access to auth, process, or network modules. Native functions bypass Rune budgets unless they cooperate, so permission checks must live in the host/native boundary.

## Licensing and attribution

- SigilNest is licensed `GPL-3.0-only` for compatibility with PrismLauncher (`GPL-3.0-only`) and the Slint GUI (`GPL-3.0-only` option). Rune is `MIT OR Apache-2.0`; Iced is `MIT`.
- PrismLauncher source was inspected for architecture and format behavior only. SigilNest is an independent implementation and must not copy PrismLauncher source code or branding/theme assets. All `ui/assets/` artwork is original GPL-3.0-only SVG path data. If code is ever adapted, record the exact origin, authors, and license in `docs/RESEARCH.md` and the file header.
- Respect upstream copyright and license notices. Do not remove license files or notices from dependencies.

## Dependency policy

- Pin Rune and Rune modules to the verified `0.14.2` release (`=0.14.2`) and commit `Cargo.lock`.
- Prefer existing dependencies already required by Rune (`reqwest 0.12`, `tokio`, `serde_json`) over adding parallel stacks. Avoid duplicate major versions where practical.
- Use audited, maintained crates for cryptography, archive handling, and secret storage (`sha1`/`sha2 0.11.3` from RustCrypto for integrity only, `zip 9.10.1` with deflate, `tar 0.4.47`, `flate2 1.1.11` with `rust_backend`, `keyring 4.2.0` MIT/Apache-2.0 for OS keyring). OAuth/XBL/XSTS/Minecraft protocol logic stays in Rune; native keyring code only persists/loads/deletes secrets.
- Document compatibility requirements (`rust-version = "1.95"` in `Cargo.toml`; Rune `0.14.2` requires Rust 1.88; Slint `1.19.1` requires Rust 1.95).
- `chrono 0.4.46` (no default features; `clock`, `std`) and `image 0.25.10` (no default features; `png`) are declared for host presentation (local timestamps, avatar PNG decode) and were already present transitively; keep them out of launcher policy.

## Verification expectations

- Rust unit tests cover native primitives: filesystem atomic writes, SHA-1/SHA-256 vectors, safe ZIP and tar.gz extraction, bounded ZIP text reads, SHA-1/SHA-256 bounded downloads with digest/size limits, bounded asset caching, exclusive lock directories/mtime, process capture/stream timeout, platform normalization, and Java candidate walking, plus GUI formatting/icon/color/avatar-head helpers and the headless Slint smoke test.
- Rune self-tests (`sigilnest self-test`) cover rule evaluation, version range comparison, Java version parsing, placeholder substitution, config defaults/validation (including appearance, `adoptium_api_url`/`java_auto_install`, and loader repository URLs), Adoptium asset URL/metadata/checksum validation, managed Java marker/hash/selection/path validation (including legacy `.glyph-java.json` recognition), Maven coordinate/path and version ordering/prerelease checks, deterministic inheritance/library/argument merge, legacy `minecraftArguments` override, instance lock contention/release, metadata/library plan construction, M2 protocol/account parsing, profile skin selection/validation, avatar cache path validation, and M3/M3.1/M3.2/M4.1/M4.2/M4.2.1 instance/loader/icon/playtime/export/shortcut/UI preference checks. Current verified counts: 178 Rune checks, 58 Rust unit tests, and 24 CLI integration tests.
- CLI integration tests run the compiled binary against local fixtures where possible; live Mojang, Adoptium/Temurin, and mod loader verification are documented separately and must not be required for ordinary `cargo test`. M4.1 regression coverage includes SHA-256 mismatch cleanup, automatic installation/selection, healthy/damaged repair, removal with reference cleanup, lock contention, unmanaged/symlink removal refusal, GUI Java action dispatch, and install failure without Java (M-5). M4.2 coverage includes offline Fabric/Quilt/Forge/NeoForge fixtures, legacy Forge installer formats, inheritance merge/cycle rejection, processor execution/side-skipping/output verification/rollback, malicious metadata/traversal/profile rejection, checksum failures, lock contention, update/repair/remove data preservation, CLI `--loader`, and GUI loader actions/create. M4.2.1 coverage includes fresh/legacy/both-present default directory migration, permissions/asset preservation, Cross-filesystem copy helpers with safe relative symlinks and escaping/absolute rejection, stale staging/interrupted and failed migration recovery, explicit `--data-dir` and new/legacy environment precedence, unrelated directory preservation, migrated Java-path/shortcut rewrite, legacy managed Java marker recognition, keyring migration/missing credentials/unavailable keyring, and child stripping of new/legacy sensitive env vars.
- GUI verification includes the headless Slint smoke test (`i-slint-backend-testing` accessible buttons plus `WindowEvent` keyboard shortcuts, including appearance/icon/avatar/Java-manager/loader-chip/editor-loader checks) and, where possible without taking focus from the user's desktop, a real Wayland capture (for example an isolated headless Sway compositor). Do not drive or switch the user's live Hyprland workspaces/windows without explicit permission. Temporary snapshot harnesses/features must not be committed.
- Live managed Java runtime verification (Linux x86_64) installed, executed, repaired, health-checked, and removed Temurin 21.0.13.1+2 and installed/executed/removed Temurin 25.0.5.1+2 from the live Adoptium API; Windows/macOS managed JDK paths remain unverified.
- Live mod loader verification (Linux x86_64) installed and verified Fabric `0.16.10`, Quilt `0.16.0`, Forge `1.21.1-52.1.22`, NeoForge `21.1.269`, Forge `1.12.2-14.23.5.2864`, and Forge `1.7.10-10.13.4.1614-1.7.10` using official metadata/Maven/installers (real processors for modern Forge/NeoForge), with `plan --dry-run` selecting expected main classes/loaders. This verifies installation and planning, not authenticated game startup. Windows/macOS loader paths, legacy Forge 1.8 live installs, and processor sandboxing remain unverified; processors are explicitly unsandboxed. Production ratio (M4.2.1, raw): 10,921 Rune vs 6,201 Rust (1.76 : 1; Rune 63.8%); nonblank/noncomment: 10,417 Rune vs 5,820 Rust (1.79 : 1; Rune 64.2%); test-only raw: 695 Rune self-test, 2,303 Rust unit-test, 4,565 CLI integration; methodology in `docs/ARCHITECTURE.md` §4.
- M4.2.1 visual verification captures the actual SigilNest GUI in isolated headless Sway Wayland and temporary headless software snapshots of all required dialogs/states/themes/sizes; screenshots live only in `/tmp` and are never committed. Windows/macOS rebranded app metadata and real OS keyring migration paths were not executed; M2 live authentication remains pending.
- Report only checks actually run. State unverified behavior explicitly. Interactive Microsoft sign-in and real authenticated Minecraft launch remain pending M2 approval/credentials.
