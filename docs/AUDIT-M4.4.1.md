# M4.4.1 cross-platform and CI security audit

Scope: M4.4.1 cross-platform compatibility and continuous integration changes
on top of M4.3.1 (Linux x86_64 only). This audit covers resource discovery,
filesystem/archive portability, process handling, Java/launch argument files,
embedded Rune execution, credential boundaries, and CI/artifact security.
Physical Windows/macOS and hosted CI execution remain unverified.

## Findings and status

### Resolved in M4.4.1

1. **Repository-dependent Rune discovery (High, distribution/trust):**
   release builds previously required `--rune-dir`/repository layout or
   debug-only compile-time manifest paths. Resolved by embedding all Rune
   sources via generated static `include_str!` map and compiling with a
   custom `rune::compile::SourceLoader` restricted to embedded entries.
   Default execution no longer searches CWD, the repository, or the build
   directory; explicit `--rune-dir`/environment override is validated
   (`main.rn` must exist) and documented as developer-only. Isolated copied
   binary and extracted CI artifact smoke tests pass.
2. **Windows archive/path collisions (Medium):** ZIP extraction lacked a
   case-insensitive collision check, and `read_zip_text` used native-separator
   `PathBuf` display strings for ZIP entry lookup. Resolved with
   case-insensitive collision tracking in ZIP and tar extraction, normalized
   `/` lookup, additional Windows device names (`CONIN$`/`CONOUT$`/`CLOCK$`),
   and portable reserved/trailing-dot identifier rejection. Existing
   traversal/symlink/duplicate/overwrite/size protections remain intact and
   regression tests pass.
3. **Windows atomic replacement/reliability (Medium):** added bounded
   transient retry (`PermissionDenied`/`WouldBlock`) and read-only destination
   clearing before the existing backup/rollback fallback; non-Windows behavior
   is unchanged. Unix temp-file/fsync/rename guarantees remain intact.
4. **Cross-platform fake-Java tests depended on Bash (Medium, test
   reliability):** replaced shell scripts with an original Rust helper
   compiled into Cargo's output directory by `build.rs`, supporting argument/
   CWD/environment capture, exit codes, stdout/stderr streaming, sleep,
   timeout/cancellation, and processor fixtures. Remaining Unix-only gates are
   limited to symlink/permissions/network-namespace behavior.
5. **Java architecture/launch mismatch risk (Medium):** Java probe now
   normalizes runtime architecture and falls back to JVM properties; managed
   download rejects an archive whose probed architecture differs from the
   host target; launch planning uses selected Java runtime architecture for
   rule/library/native resolution; Windows GUI launch selects sibling
   `javaw.exe` when present while probes/processors keep `java.exe`.
6. **Windows command-line limits and secret persistence (Medium):** added a
   Java 9+ Windows-only argument-file path over a conservative 28,000-char
   estimate. Order is preserved, `--accessToken`/`--session` values and any
   protected token-bearing argument stay on the direct command line, argfile
   quoting escapes backslashes/quotes and rejects control/newline chars, and
   temporary files are deleted after process exit/error. Selftests cover
   threshold, ordering, quoting, and secret separation; Windows native
   execution is unverified.
7. **Windows console flashing (Low/Medium):** captured/streamed child
   processes use `CREATE_NO_WINDOW`; inherited CLI launches keep terminal
   output. Tokio 1.55 API verified from local source; Windows native behavior
   unverified.
8. **CI supply-chain and artifact safety (High, configuration):** workflow uses
   top-level `contents: read`, no `pull_request_target`, no secrets,
   `persist-credentials: false`, pinned immutable action SHAs verified from
   upstream API/action metadata, `--locked` builds, `fail-fast: false`, cache
   writes only on `refs/heads/main`, and fixed matrix values (no untrusted PR
   interpolation in shell commands). Artifacts contain only binary, LICENSE,
   THIRD-PARTY, platform testing guide, smoke script, build-info, SHA256SUMS;
   retention 14 days; no release/signing workflow.

### Residual risks / explicitly unverified

- **Hosted CI execution (High for milestone completion):** workflow has not
  run on GitHub. Local `actionlint`, ShellCheck, PowerShell parser, and Linux
  script/artifact tests passed, but Windows/macOS/Linux hosted jobs and
  secondary ARM64 runners remain unverified. Do not mark M4.4.1 hosted CI
  complete until observed.
- **Local cross-compilation (Medium):** Windows/macOS target checks are blocked
  by unavailable MSVC/Windows SDK and macOS SDK/C headers on the Linux host;
  Windows/macOS-only Rust code was reviewed but not type-checked/compiled
  locally. CI native runners will provide the first real compile/link result.
- **Unsigned artifacts (Medium, expected):** development binaries are
  unsigned/unnotarized. Physical test instructions do not disable Gatekeeper,
  SmartScreen, or antivirus; signing/notarization/installers are later
  milestones.
- **Windows process-tree termination (Low/Medium):** direct child kill and
  timeout/cancellation are preserved; Windows Job Objects/process-tree
  termination beyond direct child kill and Unix process-group cleanup are not
  implemented/verified. Java Minecraft/loader processors typically use one
  process, but this remains a residual for long-lived child trees.
- **Legacy ARM64 Minecraft natives (Medium, compatibility):** 1.7.10/1.12.2
  metadata lacks macOS ARM64/Windows ARM64 native libraries; only modern
  metadata with matching classifiers is supported natively. Emulation/Rosetta
  requires matching x64 launcher/Java; no untrusted third-party natives are
  substituted.
- **Windows/macOS keyring and GUI behavior (Medium):** keyring v1 store
  crates and Slint winit/software renderer are selected correctly in source
  metadata, but native Keychain/Credential Manager, HiDPI/Retina, native
  titlebar conventions, Snap Layouts, and macOS menu behavior require
  physical/hosted verification. Native file dialogs are not implemented.
- **Non-UTF-8 Unix paths (Low):** the Rune bridge uses lossy UTF-8 conversion
  for `PathBuf` display; Unicode/space paths are tested, non-UTF-8 Unix paths
  are a documented boundary.
- **Live Microsoft authentication (existing):** the project owner later
  confirmed live Microsoft authentication on Linux x86_64 with the bundled
  public client ID in M2.1; automatic token rotation, GUI sign-in, authenticated
  Minecraft launch, and Windows/macOS live authentication remain unverified; CI
  never uses real accounts, tokens, client secrets, or production keyring
  entries.
- **Argument-file cleanup failure:** temporary non-secret argfiles are deleted
  after spawn/exit; a crash before cleanup could leave non-secret argument
  files under `data_dir/tmp`, never auth tokens. No data-dir cleanup sweep was
  added in M4.4.1.

## First hosted CI run findings (run 52318337683)

- Linux x86_64/aarch64 Clippy: missing Ubuntu `fontconfig` pkg-config
  development packages. Fixed by adding `pkg-config libfontconfig1-dev
  libfreetype-dev` to both Linux CI apt steps.
- Windows x86_64/aarch64 Clippy: Rust 1.101 flagged Windows-only unreachable/
  never-loop symlink code in `archive.rs` and `permissions_set_readonly_false`
  in Windows-only readonly clearing. Fixed by cfg-gating tar symlink linking
  to Unix with an explicit non-Unix no-op, and a targeted documented allow on
  the cfg(Windows) helper.
- macOS Clippy: Linux-only `run_sigilnest_netns` helper was dead code under
  `-D warnings`. Fixed with `#[cfg(target_os = "linux")]`.
- MSRV 1.95: `parlance 0.1.2` requires Rust 1.96; compatible `0.1.1`
  (MSRV 1.88, same semver range) pinned in `Cargo.lock`; local
  `cargo +1.95.0 check --locked --all-targets` passes. MSRV remains 1.95.
- Local regression verification after fixes: Rust 1.101.0 `fmt --check`,
  `clippy --all-targets -D warnings`, 61 unit + 30 CLI tests, debug/release
  builds, and Rune self-test (228 checks) pass; Rust 1.95
  `cargo +1.95.0 check --locked --all-targets` passes; Linux native smoke and
  packaged archive SHA256SUMS verification pass; actionlint/ShellCheck/
  PowerShell parser pass. Second hosted run `52323605277` passed
  `msrv-1.95`, `linux-x86_64`, and `linux-aarch64`;
  Windows/macOS failed unit tests; second-round fixes await owner push/rerun.

## Second hosted CI run findings (run 52323605277, commit 613e6d93)

- `msrv-1.95`, `linux-x86_64`, and `linux-aarch64` passed completely,
  including release builds, native smoke, packaging, and upload.
- Windows x86_64/ARM64 unit tests failed on forward-slash path literals
  (`fs`, `platform` tests), Linux-only shortcut content expectation in the
  GUI smoke test, and a poisoned UI test mutex cascading from the GUI panic.
  Fixed with `Path::join` component construction, platform-specific shortcut
  assertion, and poison-recovering test locks; GUI config path assertions use
  TOML escaping.
- macOS ARM64/Intel unit tests failed because `HostInfo` passes Minecraft OS
  name `osx` while `instance::create_shortcut`/extension accepted only
  `macos`, causing shortcut creation to fail, plus the same poisoned UI lock.
  Normalized `osx` to `macos` in Rune shortcut APIs, added a Rune self-test,
  updated platform assertions, and made test locks poison-recovering.
- Additional fixture portability fixes: Windows TOML escaping in migration GUI
  assertions, canonical CWD comparison, keyring migration test un-gated on all
  platforms, and macOS `/usr/libexec/java_home` fallback when stub `java`
  fails. Local verification after fixes: Rust 1.101 fmt/Clippy/61 unit + 30
  CLI tests/debug+release/Rune 228 checks pass; Rust 1.95 `cargo check`
  passes; Linux native smoke passes; static checks pass. Hosted rerun pending
  owner approval/push.

## Third hosted CI run findings (run 52329588171, commit 3a0358b5)

- `msrv-1.95`, `linux-x86_64`, and `linux-aarch64` passed completely;
  Linux artifacts uploaded (x86_64 16,883,081 bytes; ARM64 16,194,474 bytes).
- Windows x86_64/ARM64 failed `gui::tests::headless_gui_smoke_test` because
  Rune's TOML serializer emits Windows backslash paths as literal single-quoted
  strings while the test only accepted doubled-backslash basic strings. Added
  `toml_contains_value` handling both forms in GUI and CLI tests.
- macOS ARM64/Intel passed unit tests (61) and failed 17 CLI integration
  tests: `osx:only:1` was intentionally unroutable and only selected on macOS,
  causing 404 downloads and a managed-file count difference; fixture/auth mock
  servers also used single nonblocking accept threads that stopped on transient
  accept errors and serialized handlers. Added a matching `x.jar` route with
  platform-aware assertions/count and hardened mock servers with per-connection
  handler threads plus transient-accept continuation.
- Local verification after fixes: Rust 1.101.0 fmt/Clippy all targets -D
  warnings/61 unit + 30 CLI tests pass; Rune self-test 228 checks; Rust 1.95
  `cargo check --locked --all-targets` passes. Hosted rerun awaits owner
  approval/push; Windows/macOS remain unverified on hosted CI.

## Final hosted CI verification (run 52349147028, commit 5309531)

- All seven jobs passed: `msrv-1.95`, `linux-x86_64`, `linux-aarch64`,
  `windows-x86_64`, `windows-aarch64`, `macos-aarch64`, `macos-x86_64`.
  Workflow: https://github.com/ValenscoA/sigilnest/actions/runs/52349147028
- Linux/Windows/macOS jobs passed 61 unit + 30 CLI tests, 228 Rune checks,
  debug/release builds, native smoke (Linux 26 pass/1 skip, Windows 27/1,
  macOS 28/1), packaging, and upload.
- Iteration 2 fixes: cleared inherited `O_NONBLOCK` on accepted mock HTTP
  sockets (macOS BSD accept semantics), per-connection mock handlers and
  transient-accept continuation, keyring debug backend rejects non-directory
  roots on Windows, Java 99 auto-install fixture avoids host JDK 27, GUI Java
  path canonicalization, Windows processor/classpath separator assertions.
- Iteration 3 fixes: raised platform job timeout to 75 minutes for the slow
  Intel macOS release build (completed 1h6m; other jobs 1–17m).
- All six artifacts were downloaded via the artifacts API; sizes matched API
  metadata, archive SHA-256s computed, archive integrity/unsafe-path checks
  passed, embedded `SHA256SUMS` verified for every file, build-info commit
  matched `5309531`, and Windows native-smoke binary SHA-256 matched the
  artifact's `SHA256SUMS`. Extracted Linux x86_64 artifact ran from an
  unrelated CWD (`version`, 228-check `self-test`, native smoke 26 pass/1 skip).
- Download caveat documented: raw `.tar.gz` artifacts uploaded with
  `archive: false` cannot be fetched with `gh run download` (it tries to unzip
  them); use the artifacts API `/zip` endpoint or browser. Testing guides and
  `docs/CI.md` updated.

## Verification performed locally

- `cargo fmt --check`, `cargo clippy --locked --all-targets -- -D warnings`,
  `cargo test --locked` (61 unit, 30 CLI), debug/release builds, Rune self-test
  (228 checks), `--help`.
- Isolated release artifact extraction outside repository, `SHA256SUMS`
  verification, unrelated-CWD execution (version/help/self-test/config/offline
  account), native smoke script with and without isolated Wayland GUI.
- `actionlint` 1.7.12 on CI workflow; ShellCheck 0.12.0 on Unix scripts;
  PowerShell 7.7.1 parser on both `.ps1` scripts; `bash -n`.
- Failed local cross-target checks recorded in `docs/CROSS_PLATFORM.md` and
  `docs/CI.md`; not reported as success.
