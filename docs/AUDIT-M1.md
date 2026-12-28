# Post-M1 Engineering Audit

Audit date: 2026-12-27. Scope: the M1 implementation at commit `2d32477` plus the remediation changes made during this audit, before starting M2 authentication. This audit does not trust the passing M1 test suite as evidence of correctness; every finding below was verified against the code, upstream sources, live metadata, or executed tests.

## 1. Method and measured facts

- Inspected every production Rune file (`rune/*.rn`), every Rust host/native file (`src/*.rs`, `src/native/*.rs`), `tests/cli.rs`, `Cargo.toml`, `Cargo.lock`, and all repository documentation.
- Re-checked upstream Rune at tag/commit `0.14.2` (`971350fde49f3ee8ee05f0e8f4416919f298738c`), PrismLauncher at `40dc36e340238f6966c5f343d2ecd05712079fbc` (2026-12-21), live Mojang metadata (version manifest, `1.12.2`, `1.20.4`, `1.21.1`, `26.4.1`, asset indexes), and current licensing files for Slint `v1.19.1`, Iced `0.14.0`, Rune, and PrismLauncher.
- Ran `cargo test`, `glyph self-test`, live installs/verifies/plans for four Minecraft versions, and process tests with Java 8, 17, 21, and 25.
- Source count method: code lines exclude blank lines, `//`/`/* */` comments, generated files, `target/`, dependencies, `rune/selftest.rn` (Rune tests), `tests/cli.rs` (integration tests), and Rust `#[cfg(test)] mod ...` blocks. Counts include imports, declarations, and string/object literals. Counts are reproducible by parsing the source with the stated exclusions.

| Measurement | M1 baseline (`2d32477`) | After audit remediation (before M2) |
| --- | ---: | ---: |
| Rune production code lines | 2,357 | 2,421 |
| Rust production code lines | 983 | 1,322 |
| Rune-to-Rust production ratio | **2.40 : 1** | **1.83 : 1** |
| Rune share of production code | **70.6%** | **64.7%** |
| Rune self-test code lines | 299 | 309 |
| Rust unit-test lines (in `src/`) | 337 | 500 |
| Rust CLI integration-test lines (`tests/cli.rs`) | 559 | 747 |

The Rust increase is almost entirely security/transport hardening (bounded HTTP transport, symlink/path/archive checks, exclusive temporary files, process timeout/output limits, and their regression tests are excluded from production count except where they implement those primitives). It is not launcher policy moved into Rust. M2 authentication protocol/account logic is written in Rune; only keyring storage is native.

## 2. Rune/Rust ownership and native boundary

Genuinely implemented in Rune (production):

- CLI parsing/dispatch, help, command workflows (`commands.rn`), config defaults/load/validate/save (`config.rn`), instance naming/layout/metadata (`instance.rn`), and self-tests.
- Java version parsing (`release` file and `java -version` output), candidate probing loop, compatibility policy, exact-major preference then smallest compatible major, and readable failure reporting (`java.rn`). Native Rust only enumerates candidate executable paths and runs a captured process with constraints.
- Manifest caching/refresh/validation, version id resolution, version metadata SHA-1 verification and cache repair (`manifest.rn`), and retry/backoff policy (`remote.rn`).
- Rule evaluation: OS name/arch, OS version regex, `os.versionRange` `[min,max)`, feature matching, argument rule entries (`rules.rn`).
- Library/classifier/native selection, classpath order, client/logging/asset-index plan, asset object deduplication and resource URL construction (`metadata.rn`).
- Download orchestration: pre-verification, bounded-concurrency `future::join` batches, retries/backoff, failure aggregation, legacy native extraction policy and atomic replacement (`download.rn`).
- Launch argument generation: modern `arguments.jvm`/`arguments.game`, `default-user-jvm` vs custom JVM args, logging argument, legacy `minecraftArguments`, placeholder substitution/redaction, legacy `auth_session` format (`launch.rn`).

Native Rust is limited to generic primitives:

| Native module | What Rune delegates | Why the boundary is justified |
| --- | --- | --- |
| `glyph::fs` | Path composition/OS path semantics, atomic UTF-8 writes with exclusive temp names, directory listing/removal/canonicalize/file size. | Rune's official `fs` module exposes only `read_to_string`; no write/list/OS path API. |
| `glyph::crypto` | Streaming SHA-1 for strings/files. | No first-party Rune crypto module; Mojang metadata mandates SHA-1. |
| `glyph::archive` | ZIP parsing, decompression, path/symlink/size validation, exclusive file creation. | No Rune archive module; archive input is untrusted; security checks must be native. |
| `glyph::net` | Streaming verified download (`download`), generic bounded HTTP request (`request`), form percent-encoding (`form_encode`). | Rune `http` has no per-request timeout configuration, no bounded response reader, and no form body builder; the generic request returns status/text and Rune still owns all protocol/retry/cache logic. |
| `glyph::platform` | OS Java candidate enumeration, path separator, Unix timestamp, OS version detection. | OS integration; Rune lacks directory walking and equivalent OS APIs. |
| `glyph::process` | Process spawn with cwd/env control, auth env stripping, captured timeout and output cap, inherited stdio. | Rune process module lacks cwd/env and bounded capture; auth env must be stripped at the native boundary. |
| `glyph::auth` | M1 temporary `session_from_env` only (M2 replaces session/account logic with Rune auth + native keyring). | Temporary M1 session input; not launcher policy. |
| `glyph::util` | Regex match helper (`regex_is_match`). | Rune has no regex module; `os.version` and identifier validation need it. |
| `glyph::log` | Tracing bridge and `eprintln`. | Rune has `println!` but no `eprintln!`; structured host logging required. |

Rust that could reasonably move into Rune later (none is required for security):

- `form_encode` is a small pure string transform; it can move to Rune if Rune exposes ergonomic UTF-8 byte/char construction for percent encoding. Keep native for now because Rune strings are UTF-8 and the native implementation is 14 lines.
- `path_separator`, `now_unix`, and OS/arch normalization could move if Rune's stdlib exposes equivalent OS/path/env APIs; current Rune `0.14.2` inspected does not provide the needed convenience, and keeping them with `platform` avoids duplicated platform strings.
- Java candidate directory walking would require a Rune directory-listing primitive; because `rune-modules::fs` only reads files, it belongs in the native OS module unless a safe read-only listing API is added.
- M1 `auth::session_from_env` is intentionally temporary; M2 moves authentication flow, token exchange, refresh policy, account selection, and error mapping into `rune/auth.rn`, leaving only OS keyring access native.

No Minecraft metadata, rule, classpath, download scheduling, or argument policy was added to Rust. Rune remains the only application logic layer.

## 3. Findings by severity

Status legend: **Fixed** = remediated in this audit with regression coverage; **Accepted** = documented medium/low risk left for a later milestone.

### Critical

| ID | Finding | Evidence and remediation | Status |
| --- | --- | --- | --- |
| C-1 | Host searched the current working directory for `rune/main.rn` before trusted install paths. Running `glyph` from an untrusted directory could execute attacker-controlled Rune code with full native filesystem/process/network access. | `src/host.rs::locate_rune_dir` now removes `cwd/rune`, searches executable-relative `rune`, `../share/glyph/rune`, `../rune`, `../../rune`, and only uses `CARGO_MANIFEST_DIR/rune` in debug builds. Explicit `GLYPH_RUNE_DIR`/`--rune-dir` still override. Regression test `cwd_rune_script_is_not_loaded` creates a malicious `cwd/rune/main.rn` that writes a marker; the binary must not execute it. | Fixed |

### High

| ID | Finding | Evidence and remediation | Status |
| --- | --- | --- | --- |
| H-1 | Cached version metadata was trusted on `verify`/`plan`/`launch` if JSON parsed and `id` matched, without checking the manifest SHA-1. A modified `meta/versions/<id>.json` could change `mainClass`, arguments, or library URLs. | `rune/manifest.rn::load_version_for_instance` now loads/validates the cached manifest and locates the entry; `load_version_json` requires a 40-hex manifest `sha1`, verifies cached bytes against it, checks the id, and refetches/repairs on mismatch. Regression test `tampered_version_cache_is_rejected_and_refetched` tampers `mainClass`, confirms repair while online, then stops the server and confirms offline failure without using the tampered metadata. | Fixed |
| H-2 | Legacy `${auth_session}` placeholder used the raw access token instead of the Yggdrasil-compatible `token:<access_token>:<uuid>` format. Legacy versions that use `${auth_session}` would receive a malformed session. | `rune/launch.rn::session_fields` builds `token:<token>:<uuid>`; `redacted_auth` uses `token:<redacted>:<uuid>` so dry-run/plan cannot leak. Rune self-test checks both real and redacted formats and substitutes `${auth_session}` in a legacy `minecraftArguments` fixture. | Fixed |
| H-3 | Windows/path traversal defenses were incomplete: Rune `safe_relative_path` accepted `:`/drive prefixes and control characters; native `archive::safe_relative_path` only checked a leading drive letter and accepted `:` elsewhere/NUL, symlink entries, and existing-file overwrite; `OpenOptions::create_new` was not used. | `rune/util.rn::safe_relative_path` rejects colons, backslashes, leading slashes, control bytes, and `.`/`..` components. Native archive rejects colon/control bytes anywhere, Windows reserved/trailing-dot/space components, symlink entries, existing destination files, and verifies copied byte count. Tests cover `C:evil.dll`, nested `a/C:evil`, NUL, reserved names, symlink entries, existing destination files, and existing traversal tests. | Fixed |
| H-4 | `prepare_natives` always replaced `natives/`, wiping modern LWJGL extracted files on no-native reinstalls; it removed the old directory before renaming the temp directory, leaving a data-loss window on errors/interruption and leaking `natives.tmp` on extraction failure. | `rune/download.rn` preserves existing natives when `native_jars` is empty, extracts into temp, creates native subdirs before swap, renames old natives to `natives.old`, renames temp into place, restores backup on failure, recovers interrupted swaps on next run, and cleans temp on errors. Real legacy launches re-extract native jars before spawning so missing derived natives are repaired. Tests cover no-native preservation, interrupted-swap recovery, and failed malicious extraction rollback. | Fixed |
| H-5 | Metadata fetches through Rune `http` had no response-size cap. A malicious or misconfigured mirror could stream unbounded JSON into memory (timeout alone does not bound bytes). | Added `glyph::net::request` with a 16 MiB hard cap, per-request timeout (1–3600 s clamp), `Accept-Encoding: identity`, strict header validation (`Get`/`Post` only, CR/LF rejected, 32 headers/8 KiB max), no request/response body logging, and UTF-8 validation. `rune/remote.rn` still owns retry/backoff and error policy. Unit tests cover response cap, status propagation, unsafe headers, and form encoding. | Fixed |
| H-6 | `glyph::process::run_captured` had no timeout or output bound, and `java::probe` ignored a nonzero exit code. A broken or malicious Java candidate could hang/OOM Glyph or provide version text from a failed process. | `src/native/process.rs` now enforces a 1–300 s timeout, 64 KiB per-stream cap, kills on timeout, and returns clear `TimedOut`/`InvalidData` errors. `rune/java.rn` calls it with 10 s for `java -version` and rejects `success == false`. Unit tests cover timeout and oversized output; integration test `java_probe_rejects_failing_candidate` verifies a nonzero probe is rejected. | Fixed |
| H-7 | Temporary files for atomic metadata writes/downloads used predictable names opened with `File::create` (follows pre-created symlinks), and the write fallback removed the destination before renaming, risking data loss on failure. Metadata writes did not fsync before rename. | `src/native/fs.rs` and `src/native/net.rs` now create temp files with `create_new(true)` (O_EXCL, retries on collision), use distinct backup paths with restore on failure, and fsync small metadata writes before rename. Tests cover exclusive temp creation, overwrite behavior, and existing destination preservation during extraction. | Fixed |

### Medium

| ID | Finding | Why it is medium and current disposition |
| --- | --- | --- |
| M-1 | `glyph::fs::join_path` still uses `PathBuf::join`, which replaces the base if given an absolute child. Current Rune call sites validate every untrusted component (ids, artifact paths, asset hashes) before joining, but the native primitive has a footgun for future callers. | Recommend a checked join API when adding Forge/Fabric metadata paths; current reachable paths are validated and covered by H-3 fixes. |
| M-2 | `rune-modules` was compiled with `full` features, including unused `http`, `fs`, `process`, `signal`, `rand`, `base64`, and test modules, adding dependencies (`nanorand`, duplicate `base64 0.22`). | Fixed during audit: narrowed to `core/io/fmt/time/json/toml`; `cargo check --all-targets` passes. Remaining duplicates (`base64` 0.22/0.23, `getrandom` 0.2/0.4, `syn` 2/3) come from Rune/reqwest/zip/ring vendoring and cannot be removed without replacing major libraries. |
| M-3 | Manifest cache itself has no signature and can be modified in a user-writable data directory; local tampering can point version URLs/SHA-1 at attacker-chosen metadata. Config is also user-writable. | Local attacker with data-dir write access already controls config and cache; official TLS is the trust anchor. Version cache is now checked against manifest; document the local trust boundary. No upstream signature exists for `version_manifest_v2.json`. |
| M-4 | No Rune VM instruction/memory budget is configured; `rune::runtime::budget` and `rune::alloc::limit` exist upstream but native calls bypass budgets unless cooperatively implemented. | M1 scripts are trusted first-party files loaded from the application install location (C-1 fixed). Third-party extensions (M6) must run in a separate VM with explicit permission-scoped native APIs and budgets; do not expose `glyph::*` directly to untrusted scripts. |
| M-5 | `cmd_install` saved the instance and returned exit 0 when no compatible Java runtime was selected, printing a warning and continuing. | **Fixed in M4.1:** `installer::install_instance` now returns an error (and GUI create returns an error envelope/CLI exits 1) when no compatible Java is selected and automatic installation is disabled/unavailable, without writing `instance.json`; a compatible stored per-instance Java path remains a reinstall fallback. Regression test `managed_java_runtime_install_repair_remove_and_auto_selection` covers the `java_auto_install=false` failure path. |
| M-6 | `verify` checks managed downloaded files (including hash/size), but not files derived by legacy native extraction; a deleted extracted `.so` is not detected by `verify`. | Real launches now re-extract legacy native jars before spawning, so this cannot produce a stale launch; `verify` output says “managed file(s)” and is accurate for downloaded artifacts. A future derived-file manifest can extend verification. |
| M-7 | Download batching waits for the entire batch to finish before starting the next, so one slow/retried file can delay up to `download_concurrency - 1` slots; failed batches do not cancel later batches. | Bounded concurrency and retries are correct; this is throughput/head-of-line debt. Revisit with a work-queue/cancellation scheduler when making downloads UI-cancellable. |
| M-8 | `verify`/`plan` hash every managed file sequentially via synchronous native SHA-1 when `verify_on_launch=true` (about 1.7 s for 1,327 files and more for 26.4.1 in the debug build). | Acceptable for CLI; for GUI/large installs move hashing to blocking workers or limit verification to changed files while retaining explicit full verify. |
| M-9 | Two concurrent Glyph processes operating on the same runtime/instance can race on metadata/natives or managed Java installation (backup recovery reduces crash damage, but no general instance lock exists). | **Managed Java partially fixed in M4.1:** Java install/remove/repair acquire `data_dir/java/.lock` using atomic `glyph::fs::create_dir` with 1-hour stale recovery, and a contention regression test verifies a second install fails cleanly without creating a target. Concurrent instance metadata/native operations remain single-user residual debt. |
| M-10 | HTTP redirects are followed with reqwest defaults; a custom HTTP/HTTPS mirror could redirect to another host (including loopback). Official endpoints use HTTPS and direct URLs. | User explicitly configures mirrors; no server-side SSRF. For M2 auth, do not use configurable mirror URLs, and avoid logging URLs with any query credentials. **M4.1 Java hardening:** `adoptium_api_url` defaults to HTTPS, requires a valid 64-hex SHA-256 and exact size from metadata, rejects HTTPS metadata pointing at an HTTP package URL, and verifies the package SHA-256 before extraction; a custom metadata mirror is trusted only for metadata, while package bytes remain checksum-authenticated. |

### Low

| ID | Finding | Disposition |
| --- | --- | --- |
| L-1 | First-view `download_all` summary reported `verified 0/N, downloaded N` after successful downloads. | Fixed: summary now reports all successful files as verified (`total`), with downloaded count/bytes separately. |
| L-2 | Stale `.tmp-*` / `.bak-*` files can remain after SIGKILL or power loss; next write/download uses a new unique name and does not reuse them. | Accepted; optionally clean stale temp files older than a threshold during maintenance. M4.1 cleans Java `.work-<uuid>` directories on success/error and recovers stale `.lock` directories after one hour; SIGKILL-stale Java work directories remain harmless unique artifacts. |
| L-3 | `remote`/metadata retries retry 4xx responses as well as transient failures; no jitter. | Accepted for small metadata requests; avoid retry storms in M2 device-code polling (handle `slow_down` explicitly). |
| L-4 | `platform::detect_os_version` invokes `sw_vers`/`cmd /C ver` without a timeout on macOS/Windows; Java discovery also walks candidate dirs up to depth 4/256 executables. | Bounded depth/count; add command timeout in M6 cross-platform hardening. |
| L-5 | Temp-file/backup helper code is duplicated between sync `fs.rs` and async `net.rs`. | Intentional small duplication to keep sync metadata writes and async file transfers independent; revisit if a third caller appears. |
| L-6 | CLI option parsing is hand-written per command; invalid combinations are handled by explicit checks. | No parser dependency added; low risk; revisit if command surface grows substantially in M3. |
| L-7 | Legacy argument `minecraftArguments` is split on literal spaces (matching PrismLauncher's `split(' ', SkipEmptyParts)`) before placeholder substitution; mirrored behavior, not a bug. | Documented; quote-aware parsing would be needed only for non-Mojang custom argument strings. |

## 4. Launch argument audit (official metadata vs PrismLauncher)

Inspected live official metadata for `1.12.2`, `1.20.4`, `1.21.1`, and `26.4.1`, and PrismLauncher source (`MinecraftInstance::processMinecraftArgs`, `makeProfileVarMapping`, `AuthSession::serializeUserProperties`, `MojangVersionFormat.cpp`, `LaunchProfile.cpp`, `Library.cpp`, `RuntimeContext.h`, auth steps).

- **Modern arguments:** Official `arguments.jvm` / `arguments.game` are evaluated with per-entry rules; `default-user-jvm` is used only when `config.jvm_args` is empty, then logging arg, then version JVM args, main class, then game args. Custom JVM args replace `default-user-jvm` and precede metadata JVM args, matching the intent that user flags override defaults. Fixture and live plans verified `-XX:ErgoHeapSizeLimit=4G`, `-XX:MaxRAMPercentage=25`, `-XX:+UseCompactObjectHeaders`, `-XX:+AlwaysPreTouch`, `-XX:+UseStringDeduplication`, `-XX:+UseZGC` for 26.4.1 on Linux, plus `--enable-native-access=ALL-UNNAMED`, `--add-exports`, log4j config, natives paths, classpath, and `net.minecraft.client.main.Main`.
- **Natives paths:** 26.4.1 metadata references `${natives_directory}/java`, `/jna`, `/lwjgl`, `/netty`; `ensure_natives_dirs` creates these subdirectories. 1.20.4 uses the root `natives` path; 1.12.2 legacy args use `-Djava.library.path=${natives_directory}` and extracted libs (`liblwjgl64.so`, `libopenal64.so`, `libjinput-linux64.so`, etc.).
- **Legacy arguments:** `1.12.2` has no `arguments` object and uses `minecraftArguments` (`--username`, `--version`, `--gameDir`, `--assetsDir`, `--assetIndex`, `--uuid`, `--accessToken`, `--userType`, `--versionType`); plan succeeds with Java 8 and substitutes `msa`/`release` correctly.
- **`auth_session`:** PrismLauncher sets legacy session string to `token:<access_token>:<profileId>`; M1 used raw token and was fixed (H-2). `${auth_access_token}` remains the modern placeholder.
- **`user_properties`:** PrismLauncher currently emits `"{}"` (properties loop commented out); Glyph emits `"{}"` — match.
- **`clientid` / `auth_xuid`:** Official modern metadata includes `--clientId ${clientid}` and `--xuid ${auth_xuid}`; M1 env sessions default them to empty strings (accepted placeholders; Prism meta historically omits these args). M2 must populate `auth_xuid` from XSTS claims and `clientid` from the registered application client ID; tests must assert both remain absent from logs and present correctly in dry-run (with token redacted).
- **`auth_uuid`:** M1 accepts 32-hex or dashed UUID and passes it through; M2 profile returns Mojang id (32 hex) and should normalize to that form before launch. Minecraft accepts the official id.
- **Unknown placeholders:** Glyph errors on unresolved `${...}` rather than silently dropping them (Prism's `replaceTokensIn` drops unknown keys); this is safer for diagnostics but stricter for future metadata additions. Current official metadata across four versions produced zero unresolved placeholders. Re-evaluate when Mojang adds new placeholders (M2 should add `clientid`/`xuid`; M3 quick-play placeholders).
- **Difference remaining:** Glyph does not implement PrismLauncher's macOS `-Xdock` flags, memory defaults from instance settings, MangoHud, online fixes, or custom Java agents; these are M3/instance-settings features, not M1 metadata-format bugs. Prism meta transforms Mojang metadata into component files (`+jvmArgs`, legacy `minecraftArguments`); Glyph consumes official Mojang JSON directly, which is appropriate for a launcher.

## 5. Security, integrity, filesystem, and credentials

- **Traversal:** Fixed Rune and ZIP path validation (H-3). Instance names, version ids, asset index ids, logging ids are restricted to `[A-Za-z0-9._-]+` and rejected at `.`/`..`; library artifact paths reject backslashes, leading slash, colons, control chars, empty/`.`/`..` components. Native archive additionally rejects Windows reserved names/trailing dots/spaces and symlink entries. Destination files are opened with `create_new` so existing files/symlinks are not overwritten.
- **ZIP extraction:** Entry count capped at 20,000; declared total uncompressed size capped at 1 GiB; symlink entries rejected; duplicate/existing output rejected; copied bytes must equal declared size; extraction uses a fresh temp directory and caller removes it on failure. Caller `prepare_natives` handles backup/restore and stale temp cleanup.
- **Downloads:** Expected SHA-1 format and nonnegative size validated before request; `Accept-Encoding: identity`; declared Content-Length must match expected size; streamed chunks counted with overflow guard; SHA-1 computed incrementally; exact size and digest verified before exclusive-temp rename. Existing files are skipped only after size+digest match; mismatches are refetched. Asset objects deduplicate by hash path. Asset index is verified before parsing for verify/launch.
- **HTTP metadata:** Native bounded transport 16 MiB, timeout clamping, header validation, no response-body logging; Rune still owns retries and cache policy. Errors include URL/status but no credentials.
- **Credentials:** M1 env session values are read natively only when all required fields are nonempty; never logged; dry-run/plan redact `auth_access_token`/`auth_session` token; launch child environment strips all `GLYPH_MINECRAFT_*`; integration test confirms dummy token absent from stdout/stderr while present in Java argv (inherent Minecraft requirement, documented). M2 must keep MSA refresh tokens/Minecraft tokens out of logs/config/error strings; store only in OS keyring; safe account metadata only in `accounts.json`.
- **Symlinks:** Archive symlink entries rejected; temp files use O_EXCL; existing destination symlink is replaced by rename rather than followed (or fails safely). Local attacker with write access to the data directory remains in the trust boundary (M-3).

## 6. Races, interrupted downloads, corrupt caches, incomplete installs

- **Interrupted downloads:** Native writes to an exclusive sibling temp file and renames only after verification; errors remove temp; a hard kill leaves a stale temp that is never promoted to final; next run verifies/downloads to a new temp.
- **Corrupt caches:** Manifest JSON invalid or version id/hash mismatch triggers refetch; version metadata cache is now always checked against manifest hash; asset index checked against base-plan hash before verify/launch. Corrupted installed game files are caught by `verify`/launch verification and repaired by reinstall (integration tested).
- **Incomplete installs:** Files download/verify before instance metadata is written; re-running install resumes. Natives extraction now preserves old natives until a new tree is fully extracted and moved into place, with backup recovery. Still no cross-process instance lock (M-9); SIGKILL between backup rename and new rename is recovered on the next `prepare_natives` call, but `verify` without a subsequent launch sees managed files only (M-6).
- **Concurrent downloads:** Rune batches `future::join` up to configured concurrency (1–64, default 16); temp names are exclusive per process/counter. Two processes targeting the same destination both verify the same hash before atomic rename; last rename wins with identical verified bytes. Instance directory swaps are not locked (M-9).
- **Interrupted metadata writes:** `glyph::fs::write_string` fsyncs before rename and uses backup/restore rather than deleting the destination.

## 7. Runtime, memory, concurrency, and binding overhead

- **VM lifecycle:** `src/host.rs` initializes tracing, locates trusted `rune/main.rn`, builds a `Context` with enabled `rune-modules` plus `glyph::*` native modules, compiles once per CLI invocation, creates a Tokio-backed `RuntimeContext` and `Vm`, executes `main` via `send_execute(...).async_complete()`, converts the `i64` return to the process exit code, and drops the VM at exit. One-shot CLI does not reuse compiled units or VM state; M3 GUI must keep a compiled unit/runtime/VM alive and dispatch commands through one service layer.
- **Measured (debug binary, Linux x86_64):** `glyph version` 0.271 s / 34.8 MiB max RSS; `glyph self-test` 0.289 s / 36.6 MiB; 1.12.2 `plan` (with 1,327-file verification) 1.82 s / 36.6 MiB; 1.12.2 `verify` 1.71 s. Debug binary size was ~196 MiB before the audit (not a release shipping artifact); release builds use thin LTO/strip.
- **Memory/concurrency:** Download concurrency is bounded by config (max 64); each native download uses a 64 KiB buffer and streaming hashing; metadata responses capped at 16 MiB; captured processes capped at 64 KiB per stream and 1–300 s. Rune VM has no instruction/memory budget configured (M-4); native calls bypass Rune budgets. No unbounded task spawning were found; metadata HTTP uses one request at a time; FFI overhead is negligible versus disk/network I/O (5,474 assets ≈ 5,474 download calls + pre-check hashes). Synchronous SHA-1 in native blocks one Tokio worker during verification (M-8).
- **Binding constraint discovered:** Rune `0.14.2` native `Function` trait is implemented up to 5 arguments; six-argument `request` failed to compile. `glyph::net::request` therefore takes 5 arguments with a fixed 16 MiB response cap. This is a concrete interoperability constraint for future bindings; keep native APIs small.

## 8. Compatibility test matrix (live, Linux x86_64, 2026-12-27)

Runtimes used: Temurin 8u514-b01 (`/tmp/glyph-jdks/jdk8u514-b01`), Temurin 17.0.21.1+2 (`/tmp/glyph-jdks/jdk-17.0.21.1+2`), OpenJDK 21.0.13.1 (`/usr/lib/jvm/java-21-openjdk`), OpenJDK 25.0.5.1 (`/usr/lib/jvm/java-25-openjdk`). These are locally installed/downloaded test runtimes; no system-wide changes were made.

| Minecraft | Required Java | Install result | Verify | Plan (dummy session) | Process test |
| --- | ---: | --- | --- | --- | --- |
| `1.12.2` | 8 | 37 base files (49 MiB) + 1,290 assets (123 MiB); 3 legacy native jars → 7 extracted files | `1327 / 1327` | exit 0; Java 8; `minecraftArguments`, log4j, legacy natives path; no unresolved placeholders; dummy token absent | exit 0 (`1.8.0_514`) |
| `1.20.4` | 17 | 55 base files (80 MiB) + 3,790 assets (628 MiB) | `3845 / 3845` | exit 0; Java 17; modern args, logging, vendor `default-user-jvm` absent | exit 0 (`17.0.21.1`) |
| `1.21.1` | 21 | 59 base files (85 MiB) + 3,890 assets (790 MiB) | `3949 / 3949` | exit 0; Java 21; modern args, `--clientId`/`--xuid` placeholders empty | exit 0 (`21.0.13.1`) |
| `26.4.1` | 25 | 70 base files (121 MiB) + 5,404 assets (462 MiB) | `5474 / 5474` | exit 0; Java 25; `default-user-jvm` flags, `--enable-native-access=ALL-UNNAMED`, `--add-exports`, logging, classpath, redacted token | exit 0 (`25.0.5.1`) |

Actual Minecraft game startup/authentication was **not** verified for any row: M1 has no Microsoft auth and no valid account session, and running a graphical game client was not part of this headless audit. `process-test` verifies real JVM process execution with each runtime; the stub-Java integration test verifies the exact launch pipeline, cwd, arguments, env stripping, and exit code propagation. Java 8 legacy metadata/argument handling is verified live; Java 8 `jre` vs `jdk` discovery behavior and old `virtual` asset indexes remain deferred.

Compatibility caveats: automatic Java selection on this machine sees `/usr/lib/jvm` Java 21/25; Java 8/17 live plans used explicit `--java` paths. `resolve_for` prefers exact required major, else smallest newer major, and errors clearly if none meet the minimum. `inheritsFrom` and legacy `virtual`/`map_to_resources` asset indexes are explicitly rejected (documented M1 limits).

## 9. Test coverage and misleading success conditions

Added during audit: Rune self-tests grew from 59 to 66 checks (legacy auth_session/redaction, colon/control path rejection); Rust unit tests grew from 16 to 25 (exclusive temp files, symlink/duplicate/existing ZIP rejection, symlink/path rules, bounded HTTP request/status/header encoding, process timeout/output cap, exclusive download temps); CLI integration tests grew from 3 to 8 (cwd script hijack, tampered version cache repair/offline rejection, modern natives preservation + interrupted-swap recovery, malicious native extraction rollback, failing Java probe, plus existing install/verify/plan/tamper/stub-launch coverage).

Fixed misleading conditions:
- Version cache could be trusted without digest; now verified.
- `download_all` reported `verified 0/N` for fresh successful downloads; now reports all successful files as verified.
- Java probe accepted output from a failed process; now rejects nonzero status and bounds time/output.
- Legacy `${auth_session}` used raw token; now corrected/redacted.
- Modern reinstall wiped descendants; now preserved/repaired.

Remaining coverage gaps / not claims:
- No Windows/macOS execution; cross-platform path and process behavior is unit-tested or code-inspected only. Process tests assume `sh`; gate them for Windows CI.
- No live authenticated Minecraft run (M2), no graphical game startup, no real GDK/display verification.
- No concurrent dual-process install test; backup recovery reduces crash risk but locking is deferred (M-9).
- No injectable transient HTTP failure test for Rune `download_one` retry/backoff or `remote` retry backoff; repeat attempts are covered indirectly by fixture config and native primitives, not full failure scheduling.
- No test for corrupt manifest cache beyond invalid JSON refetch; manifest cache has no upstream signature (M-3).
- No test for legacy `virtual` asset indexes (explicitly rejected), no test for Java `release` file missing plus valid `java -version` output end-to-end (unit Java parser and process capture covered separately), no test for Java 8 on Windows.
- Integration fixture tests use small synthetic files; live Minecraft tests cover real 26.4.1 and historical metadata shapes (`1.12.2`, `1.20.4`, `1.21.1`), not every version or mod loader.

## 10. Licensing audit (actual upstream terms)

| Component | Verified upstream evidence | Conclusion |
| --- | --- | --- |
| PrismLauncher | `COPYING.md` says GNU GPL "version 3"; source files use `SPDX-License-Identifier: GPL-3.0-only`; `LICENSE` contains GPLv3 text; `COPYING.md` also lists incorporated third-party notices. Inspected commit `40dc36e340238f6966c5f343d2ecd05712079fbc`. | GPL-3.0-only. No PrismLauncher source was copied; Glyph's reimplementation is independent. |
| Rune / rune-modules | `crates/rune-modules/Cargo.toml` declares `MIT OR Apache-2.0`; repository contains `LICENSE-MIT` and `LICENSE-APACHE`; verified tag/commit `0.14.2`. | Compatible with GPL-3.0-only; attribution/licenses retained. |
| Slint | `slint 1.19.1` crate metadata license is `GPL-3.0-only OR LicenseRef-Slint-Royalty-free-2.0 OR LicenseRef-Slint-Software-3.0`; `v1.19.1` `LICENSE.md` lists Royalty-free 2.0 (proprietary desktop/mobile/web, excludes embedded), GNU GPLv3 (`GPL-3.0-only.txt`), and Commercial; `Cargo.toml` sets `rust-version = "1.95"`. | Glyph chooses GPL-3.0-only, a valid option. Royalty-free has disclosure/embedded restrictions and is not used. Slint M3 work must raise project MSRV from 1.89 when added. |
| Iced | `0.14.0` repository `LICENSE` is MIT (Copyright 2019 Héctor Ramón, Iced contributors). | Compatible alternative; MIT license retained if adopted. |
| Glyph | Repository `LICENSE` is GNU GPL v3 text; `Cargo.toml` specifies `GPL-3.0-only`. | Consistent with chosen dependencies. Transitive Rust crates are predominantly MIT/Apache-2.0/BSD; a full automated license inventory (`cargo-deny`) is recommended for M6 packaging, not claimed as complete here. |

## 11. Dependencies, duplication, and architectural debt

- **Dependency changes:** narrowed `rune-modules` from `full` to `core/io/fmt/time/json/toml`; removed unused `http`, `fs`, `process`, `signal`, `rand`, `base64`, `test` modules. This removes `nanorand`, optional `rune-modules` `base64 0.22` (duplicate), and reduces feature surface. `reqwest` remains shared by `glyph::net` only (version `0.12.28` locked) with rustls; no second HTTP stack. `sha1 0.11.0`, `zip 9.10.1` (deflate only), `regex 1.13.2`, `tokio 1.55.0`, `tracing 0.1.45`, `tracing-subscriber 0.3.24`, `anyhow 1.0.105` remain.
- **Remaining duplicates:** `base64 0.22/0.23` (reqwest/hyper-util), `getrandom 0.2/0.4` (ring/zip), `syn 2/3` (proc-macro ecosystems), `serde` repeated target builds; these are unavoidable without replacing upstream dependencies. `anyhow` is host-only convenience; replacing with `std::error` would be low-value churn.
- **Duplication:** Rune/native path validation is deliberate defense in depth (different input domains: metadata vs ZIP entries), keep tests aligned. Sync/async temp-file helpers are duplicated between `fs.rs`/`net.rs` for small code size; revisit if a third caller appears. CLI argument parsing repeats simple flag loops; no parser dependency added. `download::prepare_natives`/`ensure_natives_dirs` both manage subdirs via shared helpers after remediation.
- **Architectural debt:** no compiled Rune bundle (requires `rune/` on disk), one-shot VM per CLI invocation (reuse in GUI), synchronous hashing, no cross-process lock, no per-instance settings, no loaders/modpacks/GUI/extensions. These are planned M3–M6 items; no application policy is hidden in Rust.

## 12. Remediation verification and disposition

After the final audit edits, run and record (all checks below passed):

- `cargo fmt --check`: pass.
- `cargo clippy --all-targets -- -D warnings`: pass.
- `cargo test`: 25 native unit tests + 8 CLI integration tests pass; Rune self-test after remediation: 66 checks passed.
- Live matrix: `1.12.2` (Java 8), `1.20.4` (Java 17), `1.21.1` (Java 21), `26.4.1` (Java 25) install/verify/plan passed as described in §8; `process-test` passed for all four. `glyph manifest --refresh` and a replay `install 26.4.1` also passed through the new bounded native request transport.
- C-1 and H-1..H-7 are fixed with regression tests. M-1..M-10 and L-1..L-7 are documented; M-2 and L-1 were also fixed during the audit. No Critical or High finding remains open at the M1 boundary.

M2 authentication must preserve these constraints: no token logging, bounded/timeout network requests, keyring-only secret storage, no bundled third-party client ID, and no claim of authenticated Minecraft launch until a real authenticated launch is executed by a human with valid credentials.

## 13. M4.1 managed Java runtime security and remediation addendum (2026-12-28)

- Managed Java policy is Rune-owned (`rune/java.rn`, `rune/config.rn`, `rune/commands.rn`, `rune/gui.rn`); Rust adds only bounded primitives: SHA-256 hashing, SHA-256 streaming download with exclusive temp/atomic rename, safe gzip/tar extraction, and generic lock-directory/timestamp filesystem operations. No launcher policy moved into Rust or Slint.
- **Integrity:** Adoptium metadata must return a matching OS/architecture JDK asset with a valid 64-hex SHA-256 and size ≤2 GiB; HTTPS metadata may not reference an HTTP package URL. `download_sha256` enforces exact size/SHA-256 with exclusive temp files, cancellation, timeout, and cleanup on failure. Extracted runtime health verifies a schema-1 marker, release/executable SHA-256, marker path constraints, and a runtime probe reporting the requested major. Tests cover SHA-256 vectors/download mismatch, metadata checksum rejection, CLI checksum mismatch cleanup, marker tamper/repair, and wrong-major/target metadata.
- **Safe extraction:** `extract_zip` keeps its strict no-symlink/traversal/duplicate/existing-file/entry-limit/size-limit behavior. `extract_tar_gz` adds 20,000-entry/1 GiB limits, rejects traversal/duplicates/existing files/hardlinks/unsupported entry types/unsafe names, sanitizes file modes (no setuid/setgid), and allows only deferred internal relative symlinks whose targets are non-symlink files canonically within the extraction root on Unix (required for real Temurin legal-doc symlinks). Unit tests cover traversal, duplicates, existing destination files, escaping symlinks, hardlinks, and safe internal symlinks/executable modes.
- **Atomic install/removal/cleanup:** install extracts to `java/.work-<uuid>/extract`, validates/probes staging, writes `.glyph-java.json`, then swaps into `java/<major>/` with backup/restore on failure and removes work directories on success/error. Removal canonicalizes the target, refuses symlinks/unmanaged paths, and clears matching global/instance Java paths. `.lock` serializes Java operations with one-hour stale recovery; lock contention is regression-tested.
- **Verification:** M4.1 final checks pass: `cargo fmt --check`, `cargo clippy --all-targets -- -D warnings`, `cargo check --release`, 49 Rust unit tests, 13 CLI integration tests, and 161 Rune self-test checks. Live Linux x86_64 Adoptium tests installed, executed, repaired, and removed Temurin 21.0.13.1+2 and installed/executed/removed Temurin 25.0.5.1+2. Production ratio: 7,580 Rune lines vs 5,089 Rust lines (1.49 : 1; Rune 59.8%). M2 remains awaiting live authentication verification; Windows/macOS managed Java paths and M4.2 mod loaders remain unverified/pending.
