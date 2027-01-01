# Cross-platform compatibility (M4.4.4)

M4.4.1 established the portable foundation for Linux, Windows, and macOS;
M4.4.2 added Windows-native integration, installer/portable distribution, and
the Windows Distribution workflow; M4.4.3 added macOS-native integration,
application bundle/DMG/ZIP distribution (ad-hoc signed), and the macOS
Distribution workflow; M4.4.4 adds Linux distribution packaging (portable
`tar.gz`, AppImage, `.deb`, `.rpm`, Arch binary + source PKGBUILDs, Flatpak),
desktop integration, local rootfs/container verification, security audit, the
Linux Distribution workflow, and dry-run release preparation. The development
machine used for implementation is Linux x86_64; hosted CI results and
physical verification are tracked separately and must not be claimed until
observed. M4.4.3 hosted CI results are recorded in
[docs/CI.md](CI.md#m443-ci-results). After the post-acceptance restructure
(`d6e823ca`), **mandatory routine CI covers Apple Silicon only**: `macOS
Distribution` run `52768006374` passed `macos-arm64-distribution`,
`macos-java-arm64`, and `macos-verify-arm64` (artifacts-API download, SHA-256,
bundle, signature, and DMG verification), baseline `CI` run `52768006290`
passed all six required jobs, and `Windows Distribution` run `52768006288`
passed 4/4; all optional Intel jobs were skipped. Intel
distribution/Java/verification jobs are optional behind `workflow_dispatch`
with `include_intel=true` and never block Apple Silicon jobs. Historical Intel
verification (run `52746004085` at `3f7fa817`) is preserved.

M4.4.4 Linux distribution status: implemented for x86_64 and aarch64; local
rootfs/host verification passed on the rebuilt x86_64 artifact set at commit
`34cc092` (zero embedded build paths); hosted Linux Distribution runs are
recorded in [docs/CI.md](CI.md); Docker/Podman container backends were blocked
on the development host (daemon inaccessible, rootless Podman `newuidmap`
failure) and all local container verification used the unprivileged `bwrap`
rootfs harness. See
§"Linux distribution status (M4.4.4)" below, [docs/LINUX.md](LINUX.md),
[docs/LINUX-PACKAGING.md](LINUX-PACKAGING.md), and
[docs/AUDIT-M4.4.4.md](AUDIT-M4.4.4.md).

## Supported and intended targets

| Target | Rust target | Status at M4.4.3 |
| --- | --- | --- |
| Linux x86_64 | `x86_64-unknown-linux-gnu` | Primary; locally native verified and CI verified; M4.4.4 distribution artifacts locally rootfs-verified and hosted verified (feature-branch run `53033419685`, integration run `53097554621`) |
| Windows x86_64 | `x86_64-pc-windows-msvc` | Primary; baseline and Windows Distribution CI verified |
| macOS Apple Silicon | `aarch64-apple-darwin` | Primary; baseline CI verified; mandatory M4.4.3 arm64 distribution + Java + artifact-verification CI verified (`d6e823ca`, run `52768006374`); physical execution pending (M4.4.5) |
| macOS Intel | `x86_64-apple-darwin` | Secondary/optional CI; baseline CI verified; M4.4.3 x86_64 distribution + Java + Keychain CI verified historically on `3f7fa817` (run `52746004085`); optional behind `workflow_dispatch` `include_intel=true`; physical execution pending (M4.4.5) |
| Linux ARM64 | `aarch64-unknown-linux-gnu` | Secondary; baseline CI verified; M4.4.4 packaging implemented and hosted native verified (`ubuntu-22.04-arm`, runs `53033419685` and integration `53097554621`; no local aarch64 host; Arch ARM64 unsupported) |
| Windows ARM64 | `aarch64-pc-windows-msvc` | Secondary; baseline and Windows Distribution CI verified |

The owner's MacBook architecture is identified with `uname -m` and
`sysctl -in hw.optional.arm64` on macOS (see `docs/TESTING-MACOS.md`). Never
assume it is Intel or Apple Silicon until checked.

## Compatibility matrix

Statuses are explicit: **Native verified** means executed on that platform
here; **CI verified** requires observed GitHub-hosted workflow results (run
`52349147028`, commit `5309531`, passed all seven jobs and verified all six
platform artifacts); **Compile-only verified** requires a successful target
compile check without linking; **Fixture verified** means deterministic local
fixtures exercise the code path; **Implemented, unverified** means code and
configuration exist but that target has not run it; **Blocked** means a
required local toolchain/SDK is unavailable; **Unsupported** and
**Not implemented** are deliberate gaps.

| Area | Linux x86_64 | Linux ARM64 | Windows x86_64 | Windows ARM64 | macOS ARM64 | macOS x86_64 |
| --- | --- | --- | --- | --- | --- | --- |
| Dependency compatibility | Native verified | CI verified | CI verified | CI verified | CI verified | CI verified |
| Compilation | Native verified | CI verified | CI verified | CI verified | CI verified | CI verified |
| Linking | Native verified (`cargo build --release`) | CI verified | CI verified | CI verified | CI verified | CI verified |
| Rust unit tests | Native verified (61) | CI verified (61) | CI verified (61) | CI verified (61) | CI verified (61) | CI verified (61) |
| CLI integration tests | Native verified (30) | CI verified (30) | CI verified (30) | CI verified (30) | CI verified (30) | CI verified (30) |
| Rune self-tests | Native verified (228) | CI verified (228) | CI verified (228) | CI verified (228) | CI verified (228) | CI verified (228) |
| Release build | Native verified | CI verified | CI verified | CI verified | CI verified | CI verified |
| Resource discovery (embedded Rune) | Native verified | CI verified | CI verified | CI verified | CI verified | CI verified |
| GUI startup | Native verified (isolated Wayland) | Implemented, unverified | Implemented, unverified | Implemented, unverified | Implemented, unverified | Implemented, unverified |
| GUI interaction | Fixture verified (Slint testing) + Linux native window; Windows/macOS unverified | CI verified (Slint testing; no native window) | CI verified (Slint testing; no native window) | CI verified (Slint testing; no native window) | CI verified (Slint testing; no native window) | CI verified (Slint testing; no native window) |
| Window decorations | Native verified (custom frameless under Wayland/X11) | Implemented, unverified | Implemented, unverified; custom frameless, native fallback not implemented | Implemented, unverified | Implemented, unverified; custom frameless, native fallback not implemented | Implemented, unverified |
| HiDPI scaling / Retina | Implemented, unverified (Linux scale-factor not exhaustively tested) | Implemented, unverified | Implemented, unverified | Implemented, unverified | Implemented, unverified | Implemented, unverified |
| Theme detection (dark/light/system) | Fixture verified + isolated GUI; live portal changes unverified | Fixture verified | Implemented, unverified | Implemented, unverified | Implemented, unverified | Implemented, unverified |
| Java discovery | Native verified + fixture verified | CI verified (smoke 26 pass / 1 optional GUI skip) | CI verified (smoke 27 pass / 1 optional GUI skip) | CI verified (smoke 27 pass / 1 optional GUI skip) | CI verified (smoke 28 pass / 1 optional GUI skip) | CI verified (smoke 28 pass / 1 optional GUI skip) |
| Managed Java installation | Native verified (live Temurin 21/25 in M4.3.1) | CI verified (fixture) | CI verified (fixture; live unverified) | CI verified (fixture; live unverified) | CI verified (fixture; live unverified) | CI verified (fixture; live unverified) |
| Minecraft native libraries | Native verified (1.7.10/1.12.2/1.20.4/1.21.1/26.4.1 + loaders) | Implemented, unverified; metadata-dependent | Implemented, unverified; metadata-dependent | Implemented, unverified; modern metadata only | Implemented, unverified; modern metadata only | Implemented, unverified |
| Offline accounts | Native verified | CI verified | CI verified | CI verified | CI verified | CI verified |
| Offline launch planning | Native verified | CI verified | CI verified | CI verified | CI verified | CI verified |
| Microsoft authentication | Fixture verified + owner-confirmed live authentication on Linux x86_64 with the bundled ID; GUI, automatic rotation, custom-ID override, portable/offline-mode, and authenticated launch live checks unverified | CI verified (fixtures + release-default bundled-ID check; live authentication unverified) | CI verified (fixtures + release-default bundled-ID check; live authentication unverified) | CI verified (fixtures + release-default bundled-ID check; live authentication unverified) | CI verified (fixtures + release-default bundled-ID check; live authentication unverified) | CI verified (fixtures + release-default bundled-ID check; live authentication unverified) |
| OS credential storage | Fixture verified + optional native Secret Service unit (portable/legacy migration; owner-confirmed live Linux x86_64 sign-in with bundled ID; migration/portable live checks unverified) | CI verified (test backend + release-default status check) | CI verified (test backend; Credential Manager live sign-in unverified; physical deferred to M4.4.5) | CI verified (test backend; Credential Manager live sign-in unverified; physical deferred to M4.4.5) | CI verified (test backend; Keychain live sign-in unverified; physical deferred to M4.4.5) | CI verified (test backend; Keychain live sign-in unverified; physical deferred to M4.4.5) |
| Vanilla Minecraft | Native verified (offline startup 1.7.10–26.4.1; full lifecycle 26.4.1) | Implemented, unverified | Implemented, unverified | Implemented, unverified (modern metadata only) | Implemented, unverified (modern metadata; legacy needs Rosetta x64) | Implemented, unverified |
| Fabric | Native verified (0.20.1 / 1.21.1 startup) | Implemented, unverified | Implemented, unverified | Implemented, unverified | Implemented, unverified | Implemented, unverified |
| Quilt | Native verified (0.30.2 / 1.21.1 startup) | Implemented, unverified | Implemented, unverified | Implemented, unverified | Implemented, unverified | Implemented, unverified |
| Forge | Native verified (52.1.22 / 1.21.1 startup) | Implemented, unverified | Implemented, unverified | Implemented, unverified | Implemented, unverified | Implemented, unverified |
| NeoForge | Native verified (21.1.269 / 1.21.1 startup incl. ignoreList fix) | Implemented, unverified | Implemented, unverified | Implemented, unverified | Implemented, unverified | Implemented, unverified |
| Single-player gameplay | Native verified (26.4.1 create/load/save/quit/reopen, M4.3.1) | Implemented, unverified | Implemented, unverified | Implemented, unverified | Implemented, unverified | Implemented, unverified |
| Packaging | Native verified (local packaging script, archive extraction, SHA256SUMS, isolated smoke) | CI verified (`sigilnest-linux-aarch64-ci.tar.gz`, SHA256SUMS checked) | CI verified (`sigilnest-windows-x86_64-ci.zip`, SHA256SUMS checked) | CI verified (`sigilnest-windows-aarch64-ci.zip`, SHA256SUMS checked) | CI verified (`sigilnest-macos-aarch64-ci.tar.gz`, SHA256SUMS checked) | CI verified (`sigilnest-macos-x86_64-ci.tar.gz`, SHA256SUMS checked) |
| Code signing | Not implemented | Not implemented | Not implemented | Not implemented | Not implemented | Not implemented |
| Installer behavior | Not implemented | Not implemented | CI verified (silent install/upgrade/reinstall/uninstall lifecycle) | CI verified (silent install/upgrade/reinstall/uninstall lifecycle) | Not implemented | Not implemented |

M4.4.2 baseline hosted CI run `52600441260` (commit `4bb2565`) passed **all
seven jobs** — `msrv-1.95`, `linux-x86_64`, `linux-aarch64`,
`windows-x86_64`, `windows-aarch64`, `macos-aarch64`, `macos-x86_64` — and
uploaded all six baseline artifacts (sizes in `docs/CI.md`). Windows
Distribution run `52600441245` passed both live Java jobs and the
distribution jobs through Clippy/tests/Rune/visual GUI/Credential
Manager/Inno Setup/versioned builds, then failed in the application manifest
XML verification because the embedded resource string has leading whitespace
before `<?xml`; packaging/lifecycle tests and installer/portable artifact
uploads did not run. The five-push repair budget is exhausted; the next fix
is trimming the manifest string before XML parsing. Prior M4.4.1 run
`52349147028` passed all seven jobs and six artifacts; see `docs/CI.md`.

## Dependency audit

All direct versions are locked in `Cargo.lock`; CI uses `--locked`. The
repository MSRV is **Rust 1.95**, set by Slint 1.19.1; Rune 0.14.2 requires
1.88, keyring 4.2.0 1.88, zip 9.10.1 1.89, and the remaining direct crates
1.85 or older. Local toolchain: rustc/cargo 1.99.1.

| Dependency | Locked | MSRV | License | Platform notes |
| --- | --- | --- | --- | --- |
| Rune / rune-modules | 0.14.2 | 1.88 | MIT OR Apache-2.0 | Pure Rust runtime; embedded sources via custom `SourceLoader`; `time`/`json`/`toml` modules. |
| Slint | 1.19.1 | 1.95 | GPL-3-only OR royalty-free/commercial | `std`, `backend-winit`, `renderer-software`, `compat-1-2`; winit 0.30.13/softbuffer 0.4.8; no femtovg/skia/OpenGL requirement. Linux needs X11/Wayland dev packages at build time; Windows/macOS use native windowing. |
| parlance | 0.1.1 (pinned lock) | 1.88 | MIT OR Apache-2.0 | Transitive via Slint fontique; 0.1.1 pinned instead of 0.1.2 (which requires Rust 1.96) so declared MSRV 1.95 remains valid. |
| tokio | 1.55.0 | 1.85 | MIT | `macros`, `rt-multi-thread`, `fs`, `time`, `process`, `net`, `io-util`; Windows process creation uses `CREATE_NO_WINDOW` for captured/streamed children. |
| reqwest / rustls / ring | 0.12.28 / 0.23.49 / 0.17.14 | reqwest 1.64, rustls 1.71, ring 1.66 | MIT/Apache-2.0; Apache-2.0/ISC/MIT; Apache-2.0 AND ISC | `rustls-tls` uses webpki-roots and ring; no OpenSSL/system TLS dependency. ring builds C/asm on build host. |
| keyring | 4.2.0 (`v1`) | 1.88 | MIT OR Apache-2.0 | v1 enables Apple Keychain, Windows Credential Manager, Linux Secret Service; no plaintext fallback. Windows Credential Manager synthetic roundtrip is CI-tested on Windows runners; owner-confirmed live Linux x86_64 sign-in with bundled ID, while Windows/macOS live sign-in and other M2.1 live scenarios remain unverified (physical verification deferred to M4.4.5). |
| windows | 0.62.2 | 1.82 | MIT OR Apache-2.0 | Windows-only scoped Win32/COM APIs for shell links, AppUserModelID, Job Objects, and startup error dialogs (`src/native/win32.rs`); not linked on Linux/macOS. |
| winresource | 0.1.34 (build) | not declared; builds on MSRV 1.95 | MIT | Windows build-only embedding of icon, manifest, and VERSIONINFO resources; requires Windows SDK `rc.exe` on Windows build hosts. |
| zip | 9.10.1 | 1.89 | MIT | `deflate` only; pure-Rust flate2 backend; bounded, rejects traversal/symlinks/reserved names/case collisions. |
| tar / flate2 | 0.4.47 / 1.1.11 | 1.65 / 1.67 | MIT OR Apache-2.0 | Pure Rust decompression; safe managed-JDK extraction; Unix symlink support validated, Windows rejects symlinks. |
| fontconfig (Linux system) | system `libfontconfig1` / `libfreetype6` | — | system licenses | `yeslogic-fontconfig-sys` 6.0.2 is built on Linux via pkg-config; CI installs `pkg-config libfontconfig1-dev libfreetype-dev`; runtime binary links `libfontconfig.so.1` and `libfreetype.so.6`. Not used on macOS/Windows. |
| sha1 / sha2 / md-5 | 0.11.0 / 0.11.3 / 0.11.0 | 1.85 / 1.88 / 1.85 | MIT OR Apache-2.0 | RustCrypto; no native crypto backend. |
| getrandom | 0.4.4 | 1.85 | MIT OR Apache-2.0 | OS RNG on all targets. |
| chrono | 0.4.46 | 1.62 | MIT OR Apache-2.0 | `clock`, `std`; no locale native deps. |
| image | 0.25.10 | 1.88 | MIT OR Apache-2.0 | `png` only; pure Rust codecs; avatar PNG decode/crop. |
| tracing / tracing-subscriber | 0.1.45 / 0.3.24 | 1.71 | MIT | Host logging. |
| anyhow / serde_json / regex | 1.0.105 / 1.0.157 / 1.13.2 | 1.68 / — / 1.65 | MIT OR Apache-2.0 | Pure Rust. |
| slint-build / i-slint-backend-testing | 1.19.1 | 1.95 | Slint license options | Build/dev only; not shipped in release binary. |

No dependency upgrades were made in M4.4.1; `Cargo.lock` remains reproducible
and pinned. `utf8`/Unicode path handling relies on Rust `PathBuf`/`OsString`
and Rune UTF-8 strings; non-UTF-8 Unix paths are represented lossily at the
Rune bridge (a documented pre-existing UI/config boundary).

## Platform abstraction audit

`src/native/platform.rs` centralizes host detection and filesystem/system
locations exposed to Rune as `sigilnest::platform::*`:

- `os_name()` (`env::consts::OS`), `process_arch()` (launcher process
  architecture normalized to `x86_64`/`arm64`/`x86`/`arm32`),
  `native_arch()` (hardware-aware: macOS `sysctl hw.optional.arm64`, Windows
  `PROCESSOR_ARCHITEW6432`/`PROCESSOR_ARCHITECTURE`, fallback process arch).
- `exe_suffix()`, `path_separator()` (`;` Windows, `:` otherwise), and
  `normalize_mc_os`/`normalize_mc_arch` (Minecraft `osx`, `arm64` mapping).
- `detect_os_version()` (Linux `/proc/sys/kernel/osrelease`, macOS `sw_vers`,
  Windows `ver` with `CREATE_NO_WINDOW`).
- `standard_dir(kind)` for `data`, `legacy_data`, `config`, `cache`, `temp`.
  Current runtime layout remains data-dir-based for migration compatibility:
  Linux uses XDG data/config/cache conventions; Windows data is
  `%APPDATA%\SigilNest` (`%LOCALAPPDATA%`/`%USERPROFILE%` fallbacks); macOS
  data is `~/Library/Application Support/SigilNest`. `config`/`cache` report
  platform-appropriate roots for future migration, while existing config,
  avatars, instances, and downloads remain under the data dir. Large Windows
  caches/downloads are not silently relocated from Roaming to Local AppData;
  migration to a split layout is deferred to packaging (M4.4.2) with safe
  compatibility handling.
- `java_candidates()`: `SIGILNEST_JAVA_HOME`/`GLYPH_JAVA_HOME`/`JAVA_HOME`,
  `PATH`, Linux JVM roots and user SDK dirs, macOS `/Library/Java/...`,
  `/opt/homebrew`, `~/Library/Java/...`, `/usr/libexec/java_home -V`, and
  Windows Program Files/Local AppData roots plus `reg query` JavaHome keys;
  bounded depth/candidates and `java.exe` on Windows.
- `open_http_url()`/`open_path()`: Linux `xdg-open`, macOS `open`, Windows
  `rundll32 url.dll,FileProtocolHandler` for validated HTTP(S) URLs and
  `explorer` for paths; inputs reject control characters and non-HTTP(S) URLs.
- Java runtime architecture is normalized in `rune/java.rn` (`normalize_runtime_arch`);
  `probe` falls back to `-XshowSettings:properties -version` for `os.arch`;
  managed downloads reject a probed runtime arch that differs from the host
  target. Launch planning derives library/rule context from the selected Java
  runtime architecture, so Rosetta/emulated Java selects matching natives.

Host `HostInfo` passes normalized Minecraft OS/arch/version into the fixed
Rune entrypoint signature; Rune exposes native functions for the remaining
capabilities without scattering OS conditionals through launcher policy.

## Filesystem portability

- Native path operations use `Path`/`PathBuf`; Rune uses
  `sigilnest::fs::join_path`/`parent_dir`/`file_name`; no manual `/`
  concatenation for native paths.
- Atomic writes use sibling temp files + rename with a rollback backup
  fallback; Windows replacement retries transient
  `PermissionDenied`/`WouldBlock` up to four times with bounded backoff and
  clears a read-only destination before fallback. Existing interrupted-swap
  recovery and exclusive locks are preserved.
- Archive extraction (`src/native/archive.rs`) rejects absolute paths,
  drive/colon paths, `..`, controls, Windows reserved device names
  (`CON`, `PRN`, `AUX`, `NUL`, `CONIN$`, `CONOUT$`, `CLOCK$`, `COM1-9`,
  `LPT1-9`), trailing dots/spaces, duplicate/case-insensitive collisions,
  symlinks in ZIP, hardlinks/unsafe symlinks in tar, existing destinations,
  and over-size/too-many entries. `read_zip_text` normalizes separators before
  lookup on Windows.
- `util::validate_id` rejects Windows-reserved/trailing-dot identifiers
  portably; instance/account duplicate checks remain case-insensitive where
  required. Unicode/space paths are exercised by integration and native smoke
  tests. macOS Unicode normalization (HFS+/APFS normalization collisions) and
  non-UTF-8 Unix paths are documented residuals rather than silently
  transformed.
- Linux symlink safety, private permissions, XDG paths, Wayland/X11 support,
  and existing lock/rollback behavior are preserved.

## Java runtime portability

- Managed runtime marker/install/repair/remove, Adoptium metadata URL/checksum
  validation, exact archive size, SHA-256 verification, safe extraction,
  `Contents/Home` macOS layout detection, legacy `.glyph-java.json`
  recognition, and offline selection are preserved.
- Windows: `java.exe` discovery via PATH/JAVA_HOME/standard roots/registry;
  probing uses `java.exe`; GUI launches prefer sibling `javaw.exe` when
  present (tests/selftest only locally; Windows native unverified); captured
  child processes use `CREATE_NO_WINDOW` so GUI probing/processors do not flash
  console windows while CLI inherited launches keep terminal output.
- macOS: standard `/Library/Java/JavaVirtualMachines`, `Contents/Home/bin/java`
  walk, `/usr/libexec/java_home -V` discovery, executable permission
  preservation through tar extraction.
- Architecture: distinct hardware (`native_arch`), launcher process
  (`process_arch`), selected Java (`probe.arch`), and Minecraft native arch
  (launch library context) are tracked; incompatible downloaded JDK arch is
  rejected. `javaw.exe` is used only for GUI launches; probes/processors use
  `java.exe`.
- Locked runtime removal reports an actionable close-process/retry error
  instead of an opaque failure. Windows/macOS native runtime behavior remains
  unverified until hosted/physical testing.

## Minecraft launch portability

- Structured `Command` argument arrays throughout (no shell interpolation);
  spaces, Unicode, quotes, parentheses, and special path characters preserved.
- Classpath separator from `platform::path_separator()`; Java executable from
  Java selection (`javaw.exe` preference only for Windows GUI); working
  directory is the instance `minecraft` dir; native extraction uses safe ZIP.
- Library/classifier selection uses Rune rules with OS/arch/version and
  feature context; legacy `natives` maps choose 32/64-bit classifiers; modern
  libraries use rule-based classifiers including `macos-arm64`/`windows-arm64`.
- Official metadata for 1.20.4/1.21.1/26.4.1 contains the macOS
  `-XstartOnFirstThread` JVM argument behind `os.name=osx` rules; SigilNest
  evaluates those rules per entry and does not inject the flag globally.
- Windows command-line limits: `launch::should_use_argument_file` activates a
  Java argument-file plan only on Windows with Java 9+ when estimated command
  length exceeds 28,000 characters. `argument_file_segments` preserves exact
  argument order using direct segments for `--accessToken`/`--session` and any
  protected token-bearing argument; non-secret segments are written to
  temporary files under `data_dir/tmp`, quoted/escaped per Java argfile syntax,
  and deleted after the child exits (including error/cancel paths after
  spawn). Legacy Java 8 and non-Windows launches are unchanged. Token values
  never enter argument files. Windows native execution of this path is
  unverified; selftests cover threshold, quoting, ordering, and secret
  separation.
- macOS first-thread behavior and metadata flags were verified from official
  metadata, not live macOS execution.

## Minecraft native library compatibility

| Target | Representative metadata findings | Support status |
| --- | --- | --- |
| Linux x86_64 | Verified list includes `natives-linux`/`linux/x64` | Native verified M4.3.1 |
| Linux ARM64 | ARM64 availability depends on Mojang metadata/libraries; recent LWJGL 3.3.x may not publish linux-arm64 natives | Implemented, unverified; metadata limits apply; no third-party substitution |
| Windows x86_64 | `natives-windows`/`windows/x64` present; modern metadata also includes `windows-arm64` libraries | Implemented, unverified natively |
| Windows ARM64 | 1.21.1/26.4.1 metadata includes `windows-arm64` LWJGL artifacts; legacy 1.7.10/1.12.2 do not | Modern Implemented, unverified; legacy unsupported natively (x64 emulation only) |
| macOS ARM64 | 1.20.4/1.21.1/26.4.1 metadata includes `natives-macos-arm64`; legacy 1.7.10/1.12.2 lack ARM64 natives | Modern Implemented, unverified; legacy requires x86_64 launcher/Java via Rosetta; not silently substituted |
| macOS x86_64 | `natives-macos` x86_64 artifacts available | Implemented, unverified natively |

SigilNest never downloads or substitutes unverified third-party native
libraries. When metadata lacks a matching architecture, planning/compatibility
must report or document the limitation rather than claiming support.

## Mod loader portability

Existing Rune loader logic (`rune/loader.rn`) is unchanged in policy: Maven
coordinate/path generation, shared library cache, sidecar checksums, installer
extraction, processors, backups/rollback, offline profiles, and the NeoForge
`-DignoreList` client-jar normalization fix are preserved. Cross-platform
paths rely on `platform::path_separator()`, Java executable resolution,
portable process execution, and data-dir-relative work directories. Installer
processors remain unsandboxed third-party Java code with documented trust
boundaries; offline mode never runs processors/downloads. Portable fixture
tests now use the Rust test helper rather than Bash scripts. Linux live
verification from M4.3.1 covers Fabric 0.20.1, Quilt 0.30.2, Forge 52.1.22,
NeoForge 21.1.269 on 1.21.1 (plus earlier legacy Forge installs); Windows/
macOS/ARM64 loader execution remains unverified until CI/physical testing.

## Slint GUI compatibility

Pinned Slint 1.19.1 uses `backend-winit` and `renderer-software` only
(no femtovg/skia/OpenGL stack), with embedded compiled artwork and
`no-frame: true` custom titlebar. Linux Wayland/X11 (including isolated
headless Sway) is verified; `set_xdg_app_id` is a no-op on non-Linux per
Slint context source, and Windows/macOS taskbar/bundle identity is deferred to
M4.4.2/M4.4.3 packaging.

- HiDPI/Retina scaling, system light/dark theme detection, clipboard,
  keyboard shortcuts, resize/move/drag, and opacity/transparency use Slint
  APIs; Linux behavior and headless Slint fixture tests pass, Windows/macOS
  Retina/theme/window behavior is **Implemented, unverified**.
- Custom frameless window uses Slint `no-frame` and titlebar buttons. Windows
  Snap Layouts/native titlebar conventions and macOS traffic-light/app-menu
  conventions are **Implemented, unverified** and detailed polish is deferred
  to M4.4.2/M4.4.3. Graceful native-decoration fallback: because `no-frame`
  is a Slint Window property bound at component construction, the fallback
  path is to expose a native-frame launcher shell in M4.4.2/M4.4.3 (native
  window controls + hidden custom titlebar) or compile a native-frame variant;
  no silent OS-specific half-frame workaround was added in M4.4.1.
- Native file/folder picker dialogs are **Not implemented**; the current UI
  uses validated path text fields and `platform::open_path`. No new GUI
  toolkit/dialog dependency was introduced.

## Rune resource distribution strategy

**Chosen strategy: embed all trusted Rune sources into the executable.** `build.rs`
walks `rune/**/*.rn` and generates `OUT_DIR/rune_embedded.rs` using
`include_str!`; `src/host.rs` compiles the embedded `main.rn` with a custom
`rune::compile::SourceLoader` (`EmbeddedRuneLoader`) that resolves module
items only from the generated static map. The release binary contains Rune
sources, Slint compiled UI, and SVG/icon assets; it does not need the Git
repository, Cargo build directory, working directory, or `SIGILNEST_RUNE_DIR`.

- No automatic search of CWD or executable-relative/compile-time repository
  paths remains (the debug-only manifest fallback was removed).
- Explicit `--rune-dir <dir>` / `SIGILNEST_RUNE_DIR` / `GLYPH_RUNE_DIR`
  developer overrides remain available and must point to a directory with
  `main.rn`; they are documented as development-only and are not loaded
  automatically.
- Isolated tests copy the binary outside the source tree and run from an
  unrelated working directory with all Rune override variables unset:
  `version`, `--help`, `self-test`, `config init`, offline account add/list,
  and native smoke fixture planning all pass. Slint assets are embedded by
  `slint-build`, so no external runtime asset directory is required.

## Credential storage status

`keyring` 4.2.0 `v1` enables platform-native stores: Secret Service on Linux
(D-Bus; desktop keyring must be available), Windows Credential Manager on
Windows, and Keychain on macOS. Service names are `sigilnest`, portable
`sigilnest-portable-<sha256(portable_root)>`, and legacy `glyph-launcher`
migration only after write/readback verification; logout clears both legacy
and current entries. Session payload schema is JSON schema 1
`{schema:1, refresh_token, minecraft_access_token}`. Missing/unavailable/locked
keyrings fail cleanly with no plaintext fallback; local offline accounts and
cached offline Microsoft play never access the keyring. Debug-only test hooks
remain `cfg(debug_assertions)` gated and stripped from children. Live
Microsoft authentication with the bundled official public client ID remains an
owner-controlled M2.1 checklist item (`docs/AUTHENTICATION.md` A–F); CI uses
deterministic fixtures/mocks and the no-network/no-secret release-default
`accounts status` check, never real credentials. `tests/authentication.rs`
runs on all six platform jobs via `cargo test --locked`; MSRV
`cargo check --locked --all-targets` compiles it. Windows/macOS keyring native
behavior is unverified locally; test-backend fixtures are verified.

## Portable integration testing

`tests/helpers/sigilnest_test_helper.rs` is an original Rust helper compiled
by `build.rs` into the Cargo output directory and used by unit/CLI tests as a
cross-platform fake Java/process executable. It supports fake Java version
output, release metadata discovery fixtures, argument/environment/CWD capture,
controlled exit codes, stdout/stderr streaming, delayed execution,
cancellation/timeout tests, and processor output/argument fixtures. Shell
script fake JDKs were removed from the integration tests; remaining Unix-only
gates are limited to genuine platform behavior (symlinks/permissions and the
Linux `unshare -Urn` network-namespace test). Portable process tests cover
capture, streaming redaction/logging, timeout, cancellation, malformed
environment rejection, and output limits without Bash.

## Local M4.4.1 validation (Linux x86_64)

Run after the last code edit for M4.4.1:

- `cargo fmt --check` — pass.
- `cargo clippy --locked --all-targets -- -D warnings` — pass with the
  workstation toolchain and with Rust 1.101.0 (the CI stable toolchain).
- `cargo +1.95.0 check --locked --all-targets` (separate target directory,
  MSRV) — pass after pinning `parlance` 0.1.1 in `Cargo.lock`. `parlance
  0.1.2` requires Rust 1.96 and was the only MSRV-blocking crate; 0.1.1
  requires Rust 1.88 and remains semver-compatible with fontique's requirement.
- `cargo test --locked` — **61 unit tests, 30 CLI integration tests** pass.
- `cargo build --locked`, `cargo check --locked --release`,
  `cargo build --locked --release` — pass.
- `cargo run --locked -- --data-dir /tmp/sigilnest-m441-selftest self-test`
  — **228 checks passed**.
- `cargo run --locked -- --help` — pass.
- `scripts/test-native-linux.sh target/release/sigilnest` — 26 pass, 0 fail,
  1 optional GUI skip without display; with isolated headless Sway and
  `--gui` — **27 pass, 0 fail, 0 skip**.
- `scripts/package-ci-artifact.sh` built `dist/sigilnest-linux-x86_64-ci.tar.gz`;
  archive extracted outside the repository, `sha256sum -c SHA256SUMS` passed
  for every file, and the extracted binary ran from an unrelated CWD with no
  `SIGILNEST_RUNE_DIR` (version, help, 228-check self-test, config init,
  offline account add/list, and archive-bundled native smoke script).
- Isolated Wayland GUI: window `app_id=com.sigilnest.launcher`, focused,
  1280x800, rect `x=0 y=0`, empty stderr with `default_border none`;
  offline local account indicator visible in `/tmp/sigilnest-m441-gui.png`
  and frameless capture `/tmp/sigilnest-m441-gui-frameless.png`.
- `actionlint` 1.7.12 on `.github/workflows/ci.yml` — pass; ShellCheck
  0.12.0 on Unix scripts — pass; PowerShell 7.7.1 parser on both `.ps1`
  scripts — pass; `bash -n` — pass.
- Cross-compilation attempts: `cargo check --locked --target
  x86_64-pc-windows-msvc` failed in `ring` build (no `lib.exe`; then
  `clang-cl` failed missing Windows SDK `assert.h`); macOS/ARM64 targets lack
  corresponding SDK/C headers locally. These are **Blocked**, not compile-only
  success; hosted run `52349147028` compiled, linked, smoke-tested, packaged,
  and uploaded all six platform artifacts.
- First hosted run `52318337683` findings and fixes are recorded in
  `docs/CI.md` (missing Ubuntu fontconfig/freetype dev packages, Clippy
  1.101 Windows/macOS-only lint fixes, and `parlance` 0.1.1 MSRV pin).
  Second hosted run `52323605277` passed `msrv-1.95`, `linux-x86_64`, and
  `linux-aarch64` completely; Windows/macOS failed unit tests on path
  separators, platform-specific shortcut assertions, and macOS `osx`
  shortcut normalization. Those fixes were subsequently resolved and hosted
  run `52349147028` passed all seven jobs.

## M4.4.3 macOS integration and distribution

M4.4.3 adds macOS native integration, application bundle/DMG/ZIP
distribution, ad-hoc code signing, and a dedicated macOS Distribution
workflow. Launcher policy stays in Rune; Rust adds only small macOS
architecture/Mach-O/bundle-root primitives (`src/native/macos.rs`), bundle
path guards and Java discovery additions in `src/native/platform.rs`, bundle
GUI/native-frame host classification in `src/host.rs`, and macOS-mode window
shortcuts in the Slint UI. End-user guide: [docs/MACOS.md](MACOS.md);
packaging/maintainer guide: [docs/MACOS-PACKAGING.md](MACOS-PACKAGING.md);
signing details: [docs/MACOS-SIGNING.md](MACOS-SIGNING.md).

### Native dependency and platform findings

- **Deployment target**: macOS 11.0 (Big Sur) — `LSMinimumSystemVersion=11.0`
  in the bundle `Info.plist` and `MACOSX_DEPLOYMENT_TARGET=11.0` in the macOS
  workflow. Keep both consistent and verify against Slint/winit minimum
  requirements before changing.
- **GUI stack**: Slint 1.19.1 software renderer via `softbuffer` 0.4.8,
  `winit` 0.30.13; no OpenGL/Metal/femtovg/Skia stack required beyond
  winit's native windowing. macOS uses Cocoa/AppKit through Slint/winit and
  `objc2` crates pulled in transitively by Slint; no new direct Cargo
  dependencies were added for M4.4.3 (`Cargo.toml`/`Cargo.lock` unchanged).
- **Keychain**: `keyring` 4.2.0 `v1` API with `apple-native` generic password
  store; no new keychain dependency or secret. Service names `sigilnest` and
  legacy `glyph-launcher` migration remain Rune-owned.
- **Native surface**: macOS arch detection via `sysctl`
  (`hw.optional.arm64`, `sysctl.proc_translated`), bounded Mach-O/fat-binary
  parsing (max 64 architectures, bounded prefix read), lexical app-bundle
  root detection, and filesystem-free/symlink-aware bundle path guards. The
  Windows crate is not linked on macOS.
- **Java upstream availability (observed Adoptium Temurin macOS)**: `arm64`
  (`aarch64`/`mac`) Java 8 is absent; Java 17/21/25 are available. `x86_64`
  (`x64`/`mac`) Java 8/17/21/25 are available. CI records unavailable majors
  as `SKIP` rather than failing.
- **No portable mode for the macOS app distribution**: mutable user data is
  `~/Library/Application Support/SigilNest` (legacy `Glyph` migration
  preserved), cache `~/Library/Caches/SigilNest`; default path resolution
  rejects paths resolving inside an `.app` bundle, and bundle verification
  asserts the app is immutable. No macOS portable ZIP/installer exists.

### macOS status matrix (M4.4.3)

Statuses use the vocabulary defined in [docs/MACOS.md](MACOS.md).
Observed hosted results are recorded in
[docs/CI.md](CI.md#m443-ci-results). Final functional commit `d6e823ca`
(post-restructure): mandatory routine runs (`macOS Distribution` `52768006374`,
`CI` `52768006290`, `Windows Distribution` `52768006288`) are green for Apple
Silicon, Linux, and Windows, including the hosted `macos-verify-arm64`
artifacts-API download and strict checksum/bundle/signature/DMG verification;
all optional Intel jobs were skipped. Intel remains supported in source and
scripts and is optional via `workflow_dispatch` `include_intel=true`;
historical x86_64 distribution/Java verification on `3f7fa817` (run
`52746004085`) is preserved and was independently checksum/bundle-verified.
Physical items remain deferred to M4.4.5.

| Area | macOS ARM64 (`aarch64-apple-darwin`) | macOS x86_64 (`x86_64-apple-darwin`) |
| --- | --- | --- |
| Baseline seven-job CI | Native CI verified (baseline CI run `52746004086`, `3f7fa817`, and `52736876623`, `fcc92c55`) | Native CI verified (same runs, `macos-x86_64`) |
| Compilation/linking + Rust/CLI tests + Rune self-tests | Native CI verified (`30a39919`: 143 tests, 296 Rune checks) | Native CI verified (`3f7fa817`, identical code: 143 tests, 296 Rune checks) |
| Bundle build (`build-app.sh`) and unsigned/signed `verify-bundle.sh` | Native CI verified (45 PASS / 0 FAIL each) | Native CI verified (45 PASS / 0 FAIL each) |
| Ad-hoc signing + `verify-signature.sh` (expected `spctl` rejection) | Native CI verified (8 PASS / 3 INFO; `Signature=adhoc`, `spctl=rejected` informational) | Native CI verified (same) |
| ZIP build + `test-zip-relocation.sh` | Native CI verified (24 PASS / 1 SKIP) | Native CI verified (24 PASS / 1 SKIP) |
| DMG build + `verify-dmg.sh` (read-only mount, own-mountpoint detach) | Native CI verified (13 PASS / 1 SKIP: `diskutil` read-only status not reported) | Native CI verified (13 PASS / 1 SKIP) |
| `test-lifecycle.sh` (install/upgrade/reinstall/removal/security regressions) | Native CI verified (60 PASS / 0 FAIL) | Native CI verified (60 PASS / 0 FAIL) |
| `test-gui-startup.sh` bounded GUI launch | Native CI verified (9 PASS / 0 FAIL; exact-PID cleanup) | Native CI verified (9 PASS / 0 FAIL) |
| Headless Slint visual regression (`test-visual.sh`) | Native CI verified (53 PASS / 0 FAIL) | Native CI verified (53 PASS / 0 FAIL) |
| `test-arch-compat.sh` + `tests/macos_arch.rs` fake-JDK matrix | Native CI verified (18 PASS / 2 SKIP: no Rosetta host; explicit `--java` mismatch only reported as a token) | Native CI verified (18 PASS / 2 SKIP) |
| Live Adoptium Java lifecycle (`macos-java`, trusted push/dispatch) | Native CI verified for Java 21 (`30a39919`); `--extended` majors not executed in CI | Native CI verified for Java 21 (`30a39919`); `--extended` majors not executed in CI |
| Disposable Keychain test (`test-keychain.sh`, trusted push/dispatch) | Native CI verified (42 PASS / 0 FAIL, `30a39919`) | Native CI verified (42 PASS / 0 FAIL, `3f7fa817`, identical script) |
| Independent artifact verification (`macos-verify-artifacts`) | Native CI verified (`macos-verify-arm64`, run `52768006374`, commit `d6e823ca`; artifacts-API download, SHA-256, ZIP/bundle/signature, DMG) | Optional only (`include_intel=true`); x86_64 artifacts from `52746004085` independently verified; job identical to verified arm64 job |
| Java discovery (`/usr/libexec/java_home`, system roots, `Contents/Home`, stub filtering) | Native CI verified (`test-arch-compat.sh` / `test-java-lifecycle.sh`) | Native CI verified |
| Managed Java process-arch compatibility / Rosetta rules | Native CI verified (`tests/macos_arch.rs` 10 passing on macOS; managed mismatch needs-repair) | Native CI verified (same) |
| Minecraft classifier selection / `-XstartOnFirstThread` / legacy diagnostic | Native CI verified (fixture tests + Rune self-tests pass on macOS; physical gameplay deferred) | Native CI verified (same; physical gameplay deferred) |
| Native window default + macOS-mode shortcuts | Native CI verified headless (`macos-mode` shortcut/headless tests pass; native GUI process startup verified via `test-gui-startup.sh`); physical window/menu deferred to M4.4.5 | Native CI verified (same); physical window/menu deferred to M4.4.5 |
| Live Microsoft authentication / Keychain ACL prompts | Deferred to M4.4.5 | Deferred to M4.4.5 |
| Minecraft gameplay (vanilla + Fabric/Quilt/Forge/NeoForge) | Deferred to M4.4.5 | Deferred to M4.4.5 |
| Retina rendering, native menu, Finder drag-install, Gatekeeper UI | Deferred to M4.4.5 | Deferred to M4.4.5 |
| Developer ID signing / notarization / Gatekeeper acceptance | Not implemented | Not implemented |

### macOS runtime and compatibility rules

- **GUI launch**: double-click/LaunchServices or implicit non-TTY bundle
  launch starts the GUI; CLI subcommands through
  `SigilNest.app/Contents/MacOS/sigilnest` always work. Native decorated
  window is the default on macOS (`--native-frame` forces;
  `SIGILNEST_NATIVE_FRAME=false` disables; legacy `GLYPH_NATIVE_FRAME`
  fallback). `Cmd` maps to `modifiers.control` in Slint; `Cmd+Q`/`W`/`M`/`,`
  are handled in the macOS-mode key handler and `Cmd+N`/`I`/`E`/`L` through
  the shared control path; `Cmd+F` global search is not implemented.
- **Java architecture rule**: managed runtimes must match the launcher
  **process architecture** (`platform::process_arch()`/`env["arch"]`):
  native arm64 launcher -> arm64 Java; x86_64 launcher under Rosetta 2 on
  Apple Silicon -> x86_64 Java; Intel -> x86_64 Java. A managed marker or
  probed runtime mismatch is `[managed, needs repair]` and offline repair is
  refused. Explicit/unmanaged `--java` mismatches are reported with a
  diagnostic/warning in launch/plan.
- **Rosetta/mixed-arch**: hardware arch (`sysctl hw.optional.arm64`,
  `platform::native_arch`) is distinct from process arch
  (`platform::process_arch`); Rosetta is reported only when
  `sysctl.proc_translated` is `1` and `hw.optional.arm64` is `1`.
  GLFW/LWJGL 3 `-XstartOnFirstThread` is injected once on osx only when LWJGL
  3 is present (never for legacy LWJGL 2). Classpath separator follows
  platform info (`:` on macOS). Loader processor paths remain Rune-owned.
- **macOS native classifiers**: `natives-macos`/`natives-macos-patch` map to
  x86_64, `natives-macos-arm64`/`aarch_64` to arm64, Netty
  `osx-x86_64`/`osx-aarch_64` to the matching arch. Selection deduplicates
  candidates and prefers matching architecture; versions with only x86_64
  natives on arm64 fall back to the x86_64 classifier and emit an actionable
  diagnostic (arm64 Java cannot load x86_64 `.dylib`s; use x86_64 Java via
  Rosetta 2 or a version with arm64 natives). No third-party native
  substitution.
- **Authentication**: bundled public client ID
  `5754860b-7eec-470b-9c2f-87a49f5e1160` preserved; Keychain service
  `sigilnest`, legacy `glyph-launcher` migrated in Rune only after verified
  write/readback; `available()` only constructs an entry, lock/denied errors
  surface on first operation with sanitized errors. Ad-hoc CDHash Keychain
  ACL behavior is documented but not physically verified; live macOS sign-in
  is deferred to M4.4.5.

### Limitations (M4.4.3)

- Hosted M4.4.3 CI results are observed and recorded in
  [docs/CI.md](CI.md#m443-ci-results): mandatory routine runs on `d6e823ca`
  are green (`macOS Distribution` `52768006374`, `CI` `52768006290`, `Windows
  Distribution` `52768006288`), including hosted `macos-verify-arm64`
  artifact verification; Intel is optional behind `workflow_dispatch`
  `include_intel=true`, with historical x86_64 verification on `3f7fa817`
  (run `52746004085`) preserved.
- Ad-hoc signed development artifacts only: no Developer ID,
  hardened runtime, entitlements, secure timestamp, notarization, or
  stapling; `spctl` rejection is expected and never bypassed. Physical
  Gatekeeper/Finder drag-install/Keychain prompt behavior is deferred to
  M4.4.5.
- Physical Retina/HiDPI rendering, macOS font rendering, native menu and
  window behavior, live Microsoft sign-in, real managed Java installs, and
  Minecraft gameplay/loader/Rosetta scenarios require physical Mac testing in
  M4.4.5.
- No universal binary, no macOS portable distribution, no
  `Cmd+F` global search, no native file picker, no app-localization/app menu
  beyond the platform default.
- Closing the launcher while Minecraft is running does not terminate the
  Java child; playtime may not be recorded for that session.
- Minecraft access tokens remain visible in the process table during real
  launches (Java command-line requirement; unchanged on macOS).

## Linux distribution status (M4.4.4)

Build baseline: Ubuntu 22.04 (`ubuntu2204`), glibc **2.35**, Rust **1.101.0**;
release binaries link only `libfontconfig.so.1`, `libgcc_s.so.1`, `libm.so.6`,
`libc.so.6`, and the loader, require at most `GLIBC_2.35`, and contain no
RPATH/RUNPATH (PIE, NX, full RELRO). `libfontconfig` is a hard load-time
dependency even for CLI commands; D-Bus (`zbus`), TLS (`rustls`), and
archive/image codecs are pure Rust, and Wayland/X11/XKB/GL libraries are
loaded dynamically only for the GUI. No GPU is required (Slint software
renderer).

| Distribution | glibc | M4.4.4 status |
| --- | --- | --- |
| Ubuntu 22.04 | 2.35 | Build baseline; runtime-tested (rootfs) |
| Ubuntu 24.04 | 2.39 | Runtime-tested (rootfs); deb lifecycle |
| Ubuntu 26.04 | 2.43 | Runtime-tested (rootfs); deb lifecycle |
| Debian 12 | 2.36 | Deb lifecycle/upgrade + runtime-tested (rootfs) |
| Debian 13 | 2.41 | Runtime-tested (rootfs) |
| Fedora 44 | 2.43 | RPM lifecycle + runtime-tested (rootfs) |
| Fedora 45 | 2.44 | RPM lifecycle + runtime-tested (rootfs) |
| Arch Linux / Omarchy | 2.44 | Binary package lifecycle + runtime-tested (rootfs); source PKGBUILD built |
| Debian 11 / Ubuntu 20.04 / RHEL 8 | 2.31 / 2.31 / 2.28 | Unsupported (glibc < 2.35; no shim) |
| RHEL/Rocky/Alma/openSUSE RPMs | — | Not tested (RPM suite covers Fedora 44/45 only) |

Format matrix: portable `tar.gz`, AppImage (pinned appimagetool 1.9.1 /
type2-runtime 20251108), Debian `.deb` (lintian-clean, `dpkg-shlibdeps`
deps), RPM `.rpm` (rpmlint 0 errors, 2 man-page warnings), Arch
`sigilnest-bin` + AUR-ready source PKGBUILD (pinned legacy
`v0.1.0-alpha.3`, outside the 0.1.0 release set), and Flatpak
(`org.freedesktop.Platform//26.08`, strict finish-args allowlist). Every
format installs the shared staged tree; user data lives outside the
application directory (`$XDG_DATA_HOME/sigilnest`, Flatpak
`~/.var/app/com.sigilnest.launcher/data/sigilnest`, or portable
`<exe-dir>/data`); legacy Glyph migration applies only on the default path.

Limitations: x86_64 locally verified on rebuilt artifacts (commit `34cc092`);
aarch64 built and tested natively by hosted `ubuntu-22.04-arm` runs
`53033419685` and integration `53097554621` (not executed locally); Arch source package is legacy and
builds against Arch glibc (observed `GLIBC_2.43` floor); Flatpak bundle is
binary-source only (not Flathub-eligible; no AppStream screenshots; host JDKs
hidden; gamepads not exposed); Docker/Podman backends runtime-untested on this
host; packages/AppImage/Flatpak/Arch artifacts are unsigned (SHA-256
verification only); physical Wayland/Hyprland/X11, live sign-in, authenticated
Minecraft launch, real GPU/audio/gamepad, and physical Windows/macOS
verification are deferred to M4.4.5. Local verification evidence and security
findings status are in [docs/AUDIT-M4.4.4.md](AUDIT-M4.4.4.md); packaging
details and pinned tools are in
[docs/LINUX-PACKAGING.md](LINUX-PACKAGING.md).

## Known blockers, limitations, and next milestones

- Hosted GitHub Actions run `52349147028` (commit `5309531`) passed all seven
  jobs; six platform artifacts were downloaded and verified (`docs/CI.md`).
  Physical Windows/macOS interactive GUI, live OS keyring, signed
  distribution, and native Minecraft gameplay beyond Linux remain unverified.
  Windows/macOS native compilation/linking, release execution from unrelated
  CWD (native smoke), packaging, and artifact downloads are CI verified;
  interactive native GUI and HiDPI/titlebar behavior remain unverified.
- Local cross-compilation checks for Windows/macOS targets were blocked by
  unavailable target C/SDK headers/toolchains (MSVC/Windows SDK and macOS SDK);
  this is not claimed as compile-only success.
- M4.4.2 implemented the Windows installer/portable distribution; M4.4.3
  implements ad-hoc-signed macOS `.app`/DMG/ZIP distribution (hosted CI
  verified, physical deferred to M4.4.5). M4.4.4 implements Linux distribution
  packaging (portable `tar.gz`, AppImage, `.deb`, `.rpm`, Arch binary + source
  PKGBUILDs, Flatpak), desktop integration, local rootfs verification,
  security audit, Linux Distribution CI, and dry-run release preparation;
  hosted Linux CI, final remap artifact hashes, Docker/Podman runtime
  verification, aarch64 local verification, and physical Linux verification
  remain pending/deferred. Developer ID signing/notarization and release
  publishing remain **Not implemented**.
- Legacy Minecraft versions on Apple Silicon/Windows ARM64 may lack native
  ARM64 libraries; only modern metadata with matching classifiers is
  compatible without emulation. No third-party native substitution is done.
- Windows Job Objects/process-tree termination beyond direct child kill and
  Unix process-group cleanup remain unverified/unimplemented; direct child
  kill-on-timeout/cancel and handle cleanup are preserved. This is a residual
  to verify on physical Windows if processor trees become long-lived.
- Native file dialogs, signed/notarized bundles (Developer ID/notarization),
  localized macOS app menu, Windows Snap Layouts integration, and full
  physical-device gameplay matrix remain future work/deferred to M4.4.5.
- The project owner has confirmed live Microsoft authentication on Linux
  x86_64 with the bundled public client ID; automatic token rotation, GUI
  sign-in, custom client-ID override precedence, authenticated Minecraft
  launch, portable/offline-mode live checks, Linux aarch64, and Windows/macOS
  live authentication remain unverified M2.1 checklist items; CI never uses
  real accounts or secrets.
