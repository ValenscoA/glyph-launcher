# Glyph Architecture

Status: M1 CLI proof of concept. This document records the architectural decisions and the Rust/Rune contract before and during implementation. Update it before changing a significant boundary.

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
- **Rationale:** PrismLauncher is GPL-3.0-only, and the planned Slint GUI is available under GPL-3.0-only. Rune (`MIT OR Apache-2.0`), Iced (`MIT`), and native dependencies are compatible. This avoids license ambiguity if behavior is reimplemented from PrismLauncher and allows Slint without the royalty-free/commercial path.

### ADR-003: GUI framework (future M3)

- **Decision:** Slint `1.19.1` is the planned native GUI. No GUI code is built in M1.
- **Rationale:** GPL-3.0-only option, native compiled UI, small footprint, declarative layouts suited to instance lists/settings/log viewer, and a Rust host bridge with no Electron/Qt.
- **Consequences:** The Rust UI layer only renders state and forwards user intents to the Rune command/service layer; it must not reimplement version resolution, launch args, or downloads. Verify Slint APIs and MSRV before adding the dependency.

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
    logs/                 # reserved for future log capture
```

- Configuration keys (TOML): `manifest_url`, `resource_base_url`, `download_concurrency` (1–64, default 16), `download_retries` (0–10, default 3), `http_timeout_secs` (1–300, default 30), `download_timeout_secs` (1–3600, default 300), `java_path` (default empty), `jvm_args` (array of strings; if non-empty, replaces `default-user-jvm`), `verify_on_launch` (default true).
- Instance names, version ids, asset index ids, logging ids are validated against `^[A-Za-z0-9._-]+$` and rejected if `.`/`..` or empty.
- Artifact relative paths are validated for no leading `/`, no `\`, no empty/`.`/`..` components before joining under `libraries/`.
- `instance.json` fields: `schema` (1), `name`, `version_id`, `version_type`, `main_class`, `assets_index_id`, `java_required`, `java_path`, `java_major`, `created_unix`. `created_unix` is preserved on reinstall.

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
- `remote.rn`: Rune `http` fetch with `select` timeout and retries; JSON parse returning `(value, raw_text)`.
- `rules.rn`: Mojang rule evaluation: non-empty rules start disallowed; matching `os` (`name`, `arch`, `version` regex, `versionRange` `[min,max)`) and `features` conditions; argument entry evaluation. Empty/absent rules allow.
- `java.rn`: `release` file parsing (falls back to `java -version` via `run_captured`), version major parsing (`1.8.0_x`→8, `25.0.x`→25), deduped discovery, exact-major preference then smallest compatible major, highest major when no requirement; clear failure with detected majors.
- `manifest.rn`: manifest cache/refresh, latest resolution, id validation, version metadata fetch with SHA-1 check, offline cached version loading.
- `metadata.rn`: validate version metadata; resolve active libraries/classifiers; classpath order (libraries in metadata order, client jar last); download plan entries (`kind`, `url`, `path`, `sha1`, `size`); logging config; asset index object plan with dedup by hash path and resource base URL; base/asset download collection; legacy native jar list; instance metadata version validation.
- `download.rn`: existing file check (size + SHA-1), bounded-concurrency batches using `future::join` over Rune Vec of futures, retries with backoff, progress logs, summary; full verify mode; native extraction to `natives/` (temp dir then replace).
- `instance.rn`: name validation, path derivation, load/save/list.
- `launch.rn`: token construction (redacted placeholders for dry-run), placeholder substitution with unresolved-placeholder error, `default-user-jvm`/custom `jvm_args`/logging arg/`arguments.jvm`/`arguments.game` or legacy `minecraftArguments` assembly, classpath join, natives subdir creation, spec object for redacted display and process launch, session validation, verification-before-launch policy.
- `commands.rn`: command parsing and handlers; `selftest.rn`: pure Rune assertions.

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

### ADR-008: Authentication and secrets (M1 temporary)

- Real launch requires `GLYPH_MINECRAFT_ACCESS_TOKEN`, `GLYPH_MINECRAFT_UUID`, and `GLYPH_MINECRAFT_USERNAME`; optional `GLYPH_MINECRAFT_XUID`, `GLYPH_MINECRAFT_USER_TYPE` (default `msa`), `GLYPH_MINECRAFT_CLIENT_ID` (default empty). Missing session fails closed with instructions; there is no offline mode masquerading as authenticated launch.
- `glyph::auth::session_from_env` reads values into Rune; nothing logs them.
- `glyph::process` strips all `GLYPH_MINECRAFT_*` names from child environments.
- Dry-run/plan output uses redacted token placeholders; when a session exists, non-secret fields may be shown, but the access token is always `<redacted>`.
- Limitation: Minecraft Java Edition requires the access token in its `--accessToken` argument, so it is visible in the OS process table. This is inherent to the game protocol; secure storage and token lifetime management arrive in M2. Do not log args at debug level either.
- Future (M2): Microsoft device-code/OAuth + Xbox Live/Minecraft token exchange in Rune; refresh tokens in OS keyring via minimal native binding; no token persistence in config/logs.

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

- Rust unit tests (`cargo test`): native primitive behavior (fs atomic writes, SHA-1 vectors, ZIP extraction + traversal rejection, local HTTP download success/mismatch/HTTP errors, process capture/env validation, platform normalization and Java tree walking).
- Rune self-tests (`glyph self-test`): rule matrix (OS/arch/versionRange/version/features), version comparison, Java version parsing, placeholder substitution/redaction, config validation, library/classifier selection and classpath order, asset plan dedup/URL construction, path/name validation.
- CLI integration tests (`tests/cli.rs`, no external network): `--help`/`version`, `self-test`, `java`/`process-test` where Java exists, and a local fixture HTTP server that serves a synthetic manifest/version/client/library/asset index/assets/log config; exercises `install`, `verify`, `plan --dry-run`, and tamper detection. The fixture uses config `manifest_url` and `resource_base_url` pointed at the local server.
- Live verification (manual, documented in final report): install current latest release `26.4.1` from Mojang, verify all hashes, run `plan --dry-run`, `process-test`, and fail-closed launch without session. Real authenticated launch cannot be automated without credentials; report it as unverified if no session is provided.
- Cross-platform CI is future work (M6); development verification is Linux x86_64.

## 3. Known limitations and deferred work

> Post-M1 audit status: C-1 and H-1..H-7 in `docs/AUDIT-M1.md` are fixed with regression tests. Java 8/17/21/25 live metadata/plan/process compatibility was verified; actual authenticated game launch remains unverified. See `docs/AUDIT-M1.md` for medium/low residual findings and licensing evidence.

- Microsoft/Minecraft authentication is not implemented; only env-provided sessions are accepted for real launch.
- No GUI; Slint integration is M3.
- No mod loader install, version inheritance (`inheritsFrom` is rejected), mod platforms, modpacks, PrismLauncher import, or extension sandbox in M1.
- Legacy `virtual`/`map_to_resources` asset indexes are rejected; legacy argument/classifier parsing exists but is not verified with Java 8 or live old versions.
- No embedded Rune script bundle; runtime lookup requires `rune/` on disk.
- Java auto-download is deferred to M4; Java detection only discovers local runtimes.
- Windows/macOS paths are implemented by inspection, not executed in M1.
- `GLYPH_MINECRAFT_*` session loading is a temporary M1 interface and not secure long-term storage.

## 4. Verification record (2026-12-27, Linux x86_64)

All checks below were run after the final M1 code edits (debug build; `rustc/cargo 1.99.1`):

- `cargo fmt --check`: pass.
- `cargo clippy --all-targets -- -D warnings`: pass.
- `cargo test`: 16 native unit tests pass; 3 offline CLI integration tests pass.
  - Native unit tests: SHA-1 vector and file hashing; atomic overwrite/list ordering; ZIP relative-path validation, extraction/excludes, and traversal rejection; local HTTP download success, digest mismatch cleanup, content-length mismatch, and HTTP error; process capture and malformed env rejection; platform normalization and nested Java candidate walking; regex valid/invalid patterns.
  - CLI integration tests (`tests/cli.rs`, local fixture server, no external network): `--help`, `version`, `self-test`, `config init/show`; fixture `install` with active library, OSX-only rule exclusion, legacy native classifier extraction, logging config, asset index, and duplicate asset hash dedup; `verify` 7/7; redacted `plan --width --height` with a dummy session token asserting the token is absent from stdout/stderr; fail-closed `launch` without a session; asset tamper detection and reinstall recovery; Unix stub-Java `launch` with a session, asserting game cwd, main class/session args delivered, `GLYPH_MINECRAFT_ACCESS_TOKEN` stripped from child env, token absent from Glyph output, and child exit code 7 propagated.
- `glyph self-test`: 59 checks passed (rules, version ranges, Java parsing, substitution, auth redaction/UUID validation, config validation, metadata/library/classifier plan, asset dedup/URLs, launch spec, legacy `minecraftArguments` fallback).
- Live Mojang install (`26.4.1`, `GLYPH_DATA_DIR=/tmp/glyph-e2e`): 70 base files (121 MiB) and 5,404 asset objects (462 MiB) downloaded and verified; OpenJDK `25.0.5.1` selected. `glyph verify latest` -> `Verified 5474 / 5474 managed file(s)`; replay `install` -> 0 downloaded, all verified.
- Live `glyph plan latest`: exit 0; command contains `default-user-jvm` flags (`-XX:ErgoHeapSizeLimit=4G`, `-XX:MaxRAMPercentage=25`, `-XX:+UseCompactObjectHeaders`, `-XX:+AlwaysPreTouch`, `-XX:+UseStringDeduplication`, `-XX:+UseZGC`), log4j configuration path, natives subdirectories, classpath ending in the client jar, `net.minecraft.client.main.Main`, game args, and `<redacted>` token placeholders. Dry-run with a dummy session env printed the dummy UUID/username but never the dummy token.
- Live `glyph launch latest` without a session: exit 1 with the fail-closed session error.
- Live `glyph process-test`: ran `java -version` through Rune/native process and exited 0.

Not verified and explicitly deferred:

- Real Mojang-authenticated launch/in-game login. No valid session was available and Microsoft auth is M2; the stub-Java test verifies the launch process path only.
- Windows/macOS execution; legacy versions requiring Java 8 (legacy argument/classifier code is unit-tested with fixtures only); `inheritsFrom` loaders; GUI; mod platforms; extension sandbox.
