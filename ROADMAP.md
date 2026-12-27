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

## M2 - Accounts and authentication

- Implement Microsoft device-code/OAuth flow and Xbox Live/Minecraft services token exchange in Rune, calling native HTTP/crypto/secure-storage primitives.
- Store refresh tokens in an OS keyring (Secret Service, macOS Keychain, Windows Credential Manager) via a minimal native binding; never write tokens to config/logs.
- Multiple accounts, profile refresh, expiry handling, server-side token validation, and redacted diagnostics.
- Session file input for tests and automation with strict permissions.

Acceptance: unit/integration tests cover token exchange parsing, error paths, refresh rotation, logout, and secure storage abstraction; no token ever appears in logs; a valid account launches Minecraft end-to-end.

## M3 - GUI and instance management

- Add Slint native shell with a Rust view-model bridge; Rune remains the source of truth for commands/state.
- Instance list, create/import/delete/copy, version picker, Java manager, settings editor, progress/log viewer, and task cancellation.
- Wire launch console logs through the host without exposing tokens; add `--server`/`--world` quick play features.
- Evaluate Slint on Linux first (X11/Wayland), then Windows/macOS.

Acceptance: GUI smoke tests on the development platform; all actions call the same Rune command layer as the CLI; no duplicated launcher logic in the Rust UI layer.

## M4 - Mod loaders and Java management

- Fabric, Quilt, NeoForge, and Forge installation via Rune, including version inheritance/merging and loader-specific processors.
- Automatic Java discovery improvements and managed Java downloads (Adoptium/Temurin metadata) with checksum verification and per-instance runtime selection.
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
