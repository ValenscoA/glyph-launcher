# Glyph Launcher Roadmap

Glyph is a Rune-first Minecraft launcher. Each milestone must be independently testable, keep launcher logic in Rune, and preserve the native boundary described in `docs/ARCHITECTURE.md`. Milestones are ordered by dependency; they may overlap only when tests prove both sides.

## M0 - Research and architecture (complete)

- Inspect PrismLauncher source, architecture, dependencies, licensing, and launch pipeline.
- Verify Rune `0.14.2` language, modules, embedding, async execution, and limitations against upstream source.
- Evaluate native binding requirements and GUI options; select Slint for the future UI.
- Document findings in `docs/RESEARCH.md` and decisions in `docs/ARCHITECTURE.md`.

Acceptance: research documents cite inspected source revisions and live metadata samples; licensing compatibility is stated; architecture has explicit Rune/Rust boundaries.

## M1 - CLI proof of concept (complete on Linux, 2026-12-27)

Status: implemented and verified on Linux; see `docs/ARCHITECTURE.md` §4 and `README.md` for commands and results. Real Mojang-authenticated launch/in-game login was not executed because M2 authentication and a valid session were unavailable; the launch process path is verified with a stub-Java integration test, and launch fails closed without a session. Next milestone: M2.

Deliver a functional CLI that proves Rune owns the launcher workflow.

- Rust host initializes Rune runtime, loads `rune/main.rn`, installs minimal `glyph::*` native modules, and executes the async Rune entrypoint.
- Rune implements:
  - CLI dispatch (`help`, `version`, `java`, `process-test`, `manifest`, `versions`, `install`, `instances`, `plan`, `launch --dry-run`, `launch`, `verify`, `config`, `self-test`).
  - Java candidate probing via `release` file or `java -version`, version parsing, compatibility selection, and configuration override.
  - Official version manifest caching and version resolution with SHA-1 verification of version metadata.
  - Rule evaluation (`os.name`, `os.arch`, `os.version` regex, `os.versionRange` `[min,max)`, features), library/classifier selection, legacy `natives` extraction, logging config, and asset object plan.
  - Bounded-concurrency verified downloads with retries, atomic rename, existing-file verification, and asset deduplication by hash path.
  - Launch argument generation for modern `arguments` metadata plus `default-user-jvm` and `minecraftArguments` fallback, with placeholder substitution and redaction.
  - Instance persistence under the data directory and launch/verify/process commands.
- Rust provides only: Rune VM hosting, filesystem helpers, SHA-1, streaming downloads, safe ZIP extraction, OS/Java candidate enumeration, process execution, auth environment reading, logging/stderr bridges, and regex matching.
- Real launches require a session from `GLYPH_MINECRAFT_*` environment variables; offline mode is not presented as authenticated. `process-test` verifies process launching independently.
- Tests: Rust unit tests, Rune `self-test`, CLI integration tests, and a live Mojang install verification recorded in the final report.

Acceptance:
- `cargo test` passes without network access.
- `glyph self-test` passes.
- `glyph java` detects installed JDKs on the development machine.
- A real latest-release install completes, all hashes verify, and `glyph plan <instance>` produces a redacted Java command.
- `glyph process-test` launches Java through Rune and reports exit status.
- `glyph launch` fails closed without a session; with a session it launches via the same validated path (actual in-game login depends on valid credentials and is not required to be automated in CI).

Out of scope for M1: Microsoft OAuth flow, secure token storage, GUI, mod loaders, mod platforms, version inheritance, Java auto-download, legacy virtual asset reconstruction, extension sandbox.

## M2 - Accounts and authentication (implementation complete; real-account validation pending)

- Microsoft OAuth 2.0 device authorization flow (`consumers` tenant, `XboxLive.signin XboxLive.offline_access`) implemented in Rune with polling (`authorization_pending`/`slow_down`), decline/expiry cancellation, and no bundled third-party client ID.
- Xbox Live user authentication, XSTS authorization with XUID (`xid`) capture and known `XErr` mappings, Minecraft Services login (`/launcher/login`, fallback `/authentication/login_with_xbox`), entitlement verification (`/entitlements/license`, fallback `/entitlements/mcstore`), and Minecraft profile verification implemented in Rune.
- OS keyring integration (Linux Secret Service, macOS Keychain, Windows Credential Manager) via minimal native `glyph::keyring`; only refresh token and Minecraft access token stored in the keyring, non-secret metadata in owner-only `accounts.json`.
- Multiple accounts with active selection, `login`, `logout`, `accounts`/`account list|select`; access-token expiry/refresh with rotation validation, refresh-failure `needs_reauth` state, and redacted dry-run/plan; temporary env-session override retained for automation.
- Local fixture integration tests cover the complete flow, fallback endpoints, refresh, failures, account selection/logout, and no-token-leak assertions; Rune self-tests cover response parsing/error mapping/account store. A real OS keyring roundtrip passed on the development machine.

Acceptance status: all local tests pass; the final acceptance item (interactive sign-in with a real registered/approved Entra application followed by a real authenticated Minecraft launch) requires a human-provided client ID/account and has **not** been performed yet. Do not claim authenticated Minecraft launch works until that validation is done.

## M3 - GUI and instance management (complete on Linux, 2026-12-27)

- Slint `1.19.1` shell (`ui/main.slint`, `src/gui.rs`) with a worker-thread Rune runtime reused across actions; Rune `gui::dispatch` (`rune/gui.rn`) is the single source of state queries and actions. Rust only hosts the window, projects JSON state to Slint properties, forwards callbacks, and polls redacted events.
- Instance list/create/import/copy/delete with confirmation, cached/refreshable version picker with filtering, local Java discovery/probe and global/per-instance selection, per-instance and global settings editors, progress reporting, cancellation, and latest-log viewer.
- Launch console logs stream through native `process::run_streaming` with token redaction before display or `<instance>/logs/latest.log`; quick play `--server`/`--world` is shared by CLI and GUI through `launch_flow.rn` and `launch.rn`, with legacy `--server`/`--port` fallback.
- Headless Slint testing-backend smoke tests exercise actual button/callback-to-Rune actions and Rune self-tests/CLI tests cover the backend. Windows/macOS GUI execution remains unverified.

Acceptance status: GUI smoke tests pass on Linux and every action calls the same Rune dispatcher/command layer; no launcher policy is duplicated in Rust. Real authenticated Minecraft launch from the GUI remains pending the M2 interactive validation.

### M3.1 - Launcher redesign and instance workflows (complete on Linux, 2026-12-27)

- Frameless dark charcoal Slint shell with original GPL-3.0-only SVG assets (`ui/assets/`), custom titlebar controls, `WindowMoveArea`, 6px resize border, 70/30 library/selected panel, grouped grid/list library, account selector, context/help/folder/download menus, launch options, and keyboard shortcuts. All original artwork; no upstream theme assets copied.
- Dedicated instance editor with Minecraft Log and Version sections plus visibly planned/disabled future sections, instance settings, pinned Save/Preview footer; log viewer with severity colors, keep-updating/wrap/color toggles, search/find-next, Copy, Clear, Bottom, and launch/stop. Redaction happens before display and `latest.log`.
- Settings categories General/Appearance/Java/Minecraft/Accounts/Downloads/Advanced; UI view/grouping preferences persisted in `config.toml`; account menu select/logout and Microsoft device-code login modal reused through Rune auth. Device-code verification URL is validated in Rune and opened through a native OS boundary while the login worker polls.
- Instance workflows added in Rune: export directory, per-platform user shortcut artifacts (`.desktop`/`.command`/`.bat`), open instance/data folder, `last_played_unix`/`playtime_secs`/`last_verified_unix` metadata recorded from real launches and verification, and instance editor metadata fields.
- Verification: `cargo fmt --check`, `cargo clippy --all-targets -- -D warnings`, `cargo check --release`, 40 Rust unit tests (including headless Slint smoke test), 12 CLI integration tests, and 125 Rune self-test checks pass. Final `glyph gui` verified in an isolated headless Sway Wayland compositor at 1120x760 with no stderr and real window capture; 15 headless software snapshots inspected. Headless Sway has no input devices, so keyboard/button interactions are exercised by Slint window-event/accessibility tests. Windows/macOS GUI and interactive M2 verification remain pending.

### M3.2 - Visual polish and desktop UX refinement (complete on Linux, 2026-12-28)

- Theme system rewritten in `ui/theme.slint`: Dark/Light/System modes (`System` follows Slint `Palette.color-scheme`, unknown falls back to dark), six accent presets plus validated hex accent, derived hover/pressed/on-accent/surface/border tokens, radius and spacing scales, typography hierarchy, and optional translucent surface tokens. `ui_theme`, `ui_accent`, `ui_watermark`, and `ui_transparency` are validated and persisted in `config.toml` by Rune.
- Optional real translucency on capable compositors (`Theme.window-backdrop` transparent with alpha surface tokens; opaque fallback guaranteed) and a togglable original Glyph library watermark. No blur/vibrancy or screenshot blur is claimed.
- Original GPL-3.0-only SVG artwork expanded: release/snapshot/modded/legacy instance icons, six colored face variants, four fallback avatar heads, Glyph watermark, and Sun/Moon/Monitor theme icons. Instance `icon` metadata (`auto`, `release`, `snapshot`, `modded`, `legacy`, `lime`, `ice`, `ember`, `violet`, `gold`) is validated/persisted by Rune, exposed through an icon picker in instance settings and `glyph instance settings --icon`, and preserved on reinstall.
- Cached skin avatars: `auth::parse_profile` extracts the active Minecraft profile skin URL/variant (HTTP(S), bounded length, no control characters); `accounts::cache_account_avatars` downloads bounded PNGs via native `glyph::net::cache_asset` to `data_dir/cache/avatars/<uuid>.png`; `gui::action_avatar_cache` and the Accounts Refresh Avatars button refresh them; `src/gui.rs` crops/blends the 8x8 head and hat overlay for display with deterministic fallback heads. Tokens never enter skin requests, metadata, or UI properties.
- UX/layout polish across launcher, editor, settings, and dialogs: 1000x720 default responsive shell (usable at 900x620), compact 70/30 library/selected panel, scrollable editor sidebar with pinned active-instance card and primary Settings visible, centered 5x2 icon picker, refined log toolbar/console, settings sections capped at readable width, original logo About dialog, and consistent dialog sizing at minimum window size.
- Verification: `cargo fmt --check`, `cargo clippy --all-targets -- -D warnings`, `cargo check --release`, 42 Rust unit tests (including headless Slint smoke test), 12 CLI integration tests, and 139 Rune self-test checks pass. 34 headless software snapshots across 1000x720, 1120x760, 1280x800, and 900x620 were inspected; the temporary snapshot harness was removed. Final `glyph gui` verified in an isolated headless Sway Wayland compositor at 1000x720: opaque dark and light translucent configurations opened focused frameless windows with empty stderr; `grim` pixel sampling confirmed transparent rounded corners and blended surfaces for translucency. Headless Sway has no input devices; callbacks/shortcuts are exercised by headless Slint tests. Live portal theme switching, Windows/macOS GUI, and interactive M2 verification remain pending.

## M4 - Mod loaders and managed Java runtimes

### M4.1 - Managed Java runtimes (complete on Linux, 2026-12-28)

- Rune-owned Java runtime management (`rune/java.rn`, `rune/config.rn`, `rune/commands.rn`, `rune/gui.rn`): discovery of system and managed runtimes, Adoptium/Temurin metadata client, automatic version selection (healthy exact major preferred, managed before system, then lowest compatible major; explicit overrides fail closed), automatic on-demand installation when `java_auto_install` is enabled, removal with global/instance reference cleanup, and repair.
- Managed runtimes live under `data_dir/java/<major>/` with an integrity marker `.glyph-java.json` (archive URL/SHA-256/size, release and executable SHA-256, executable/home paths, file count, install time). Adoptium metadata requires a valid 64-hex SHA-256 and size; HTTPS metadata cannot reference HTTP packages. Native `glyph::net::download_sha256` verifies size and SHA-256 into an exclusive temp file with atomic rename; `glyph::archive::extract_tar_gz` and `extract_zip` enforce entry/1 GiB limits, reject traversal/duplicates/hardlinks/unsafe names/existing files, preserve executable mode bits, and allow only validated internal relative symlinks on Unix. Installation validates the extracted JDK by probing `bin/java` (including macOS `Contents/Home` layout), writes the marker, and swaps atomically with backup/restore. Operations use a `.lock` directory with 1-hour stale recovery and clean `.work-*` directories on failure. `glyph::crypto::{sha256_string,sha256_file}` and generic `glyph::fs::{create_dir,modified_unix}` complete the minimal native primitives.
- CLI: `glyph java` lists detected and managed runtimes with `[managed]`/`[managed, needs repair]`; `glyph java install <major> [--refresh]`, `glyph java repair <major>`, and `glyph java remove <major>` share the same Rune workflows as GUI actions `java_install`/`java_repair`/`java_remove`. The Slint Java manager adds Install Temurin, Repair Selected, Remove Selected, and an auto-install toggle using existing controls/theme tokens without redesigning the M3.2 visual system.
- Config adds `adoptium_api_url` (default `https://api.adoptium.net/v3`) and `java_auto_install` (default true), both validated/persisted by Rune. Installer now fails nonzero and leaves no instance metadata when Java selection fails (M-5 fixed); a compatible stored per-instance Java path remains a reinstall fallback. M-9 is mitigated for managed Java operations by the `.lock`; other concurrent instance metadata/natives writes remain a documented residual risk.
- Verification: `cargo fmt --check`, `cargo clippy --all-targets -- -D warnings`, `cargo check --release`, 49 Rust unit tests, 13 CLI integration tests, and 161 Rune self-test checks pass. Fixture tests cover SHA-256 mismatch cleanup, safe extraction, automatic installation for Java 27, healthy/damaged repair, removal reference cleanup, lock contention, unmanaged/symlink removal rejection, GUI Java actions, and install failure with auto-install disabled. Live Linux x86_64 tests installed, verified, executed, repaired, and removed Temurin `21.0.13.1+2` (198 MiB, 454 extracted entries) and installed/executed/removed Temurin `25.0.5.1+2` (134 MiB); `process-test` ran the managed Java 21 runtime exit 0. Windows/macOS managed JDK archive/installation paths remain unverified. Production measurement: 7,580 Rune lines vs 5,089 Rust lines (ratio 1.49 : 1; Rune 59.8%).

### M4.2 - Mod loaders (pending)

- Fabric, Quilt, NeoForge, and Forge installation via Rune, including version inheritance/merging and loader-specific processors.
- Loader launch argument integration and classpath/native handling tests.

Acceptance: install and dry-run/real launch for each loader against fixtures and at least one live version per loader; lockfiles reproducible.

## M5 - Mods, modpacks, and PrismLauncher import

- Modrinth and CurseForge API clients in Rune (`rune-modules::http` + JSON; native streaming for files).
- Modpack import/export (`.mrpack`, CurseForge zip, PrismLauncher instance zip), dependency resolution, file overrides, and PrismLauncher instance import.
- Parallel download scheduler improvements, optional hash algorithms, and progress/cancellation hooks exposed to Rune.

Acceptance: fixture-based import/export round trips; dependency resolution tests; live Modrinth pack install dry-run and verified install.

## M6 - Extensions, hardening, and parity

- Sandboxed Rune extension runtime with explicit capability permissions (filesystem scopes, network allowlists, process, UI contributions), instruction/memory budgets, signature/consent flow, and plugin lifecycle.
- Cross-platform CI (Linux, Windows, macOS), packaging, crash reporting without secrets, reproducible builds, accessibility, and performance profiling.
- PrismLauncher feature parity matrix and gap closure.

Acceptance: permission tests prove denied capabilities cannot be bypassed through native modules; CI green on three platforms; documented parity matrix.
