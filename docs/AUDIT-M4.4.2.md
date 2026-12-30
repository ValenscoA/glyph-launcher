# M4.4.2 Windows integration and distribution audit

Status: **implementation complete; seven-job baseline CI green; Windows
Distribution repair applied and awaiting hosted rerun** (see `docs/CI.md`).
The embedded manifest root cause was isolated to winresource 0.1.34 quoting
manifest lines with leading spaces; build.rs now embeds the generated manifest
file verbatim, and the verifier remains strict about byte-0 XML declaration.
Windows is **experimental** until physical-device testing in M4.4.5.

## Scope

M4.4.2 adds Windows-native integration, executable identity/resources,
console/GUI entry-point behavior, portable distribution mode, Windows
installer generation, native Windows shortcuts, process-tree cleanup,
automated Windows packaging/validation CI, and Windows documentation.
Rune remains the launcher-policy owner; Rust adds only native Win32/COM,
resource, entry-point, and packaging plumbing.

## Architecture decisions

- **Entry points:** `sigilnest.exe` remains the console-compatible CLI
  (including `gui`/`--gui`), while `sigilnest-gui.exe` is a thin GUI-subsystem
  entry point for double-click/Start Menu/shortcut startup without a console
  window. Both share `src/host.rs`, embedded Rune sources, and
  `src/gui.rs`; no Windows-only launcher fork exists. GUI-subsystem startup
  failures show a native Windows message box instead of disappearing.
- **Version injection:** `build.rs` accepts `SIGILNEST_PACKAGE_VERSION` for
  deterministic CI-only old/new lifecycle builds and passes the version to
  Rune and Windows VERSIONINFO. Runtime `version` and `--version` report the
  injected launcher version. Release builds without the override use
  `CARGO_PKG_VERSION`.
- **PE resources and manifest:** `winresource 0.1.34` embeds the original
  `assets/branding/sigilnest.ico`, a per-monitor-V2/long-path-aware
  `asInvoker` manifest (`assets/windows/app.manifest.in`), and VERSIONINFO
  metadata into both binaries on Windows targets. `build.rs` writes the
  generated manifest to `OUT_DIR/sigilnest.manifest` and embeds it as a file
  (`set_manifest_file`), preserving its byte-0 XML declaration and line
  structure; `set_manifest()` was avoided because it wraps each line in RC
  quotes with surrounding spaces, which corrupts manifests containing an XML
  declaration. `build.rs` generates the four-part manifest/file version from
  the package version. CI verifies PE machine, subsystem, resources, icon
  sizes, strict UTF-8 manifest XML and version metadata.
- **Windows shortcuts:** `rune/instance.rn` continues to own shortcut
  destination/target policy; `src/native/win32.rs` wraps COM `IShellLinkW`
  and `IPersistFile` and sets an AppUserModelID property on a best-effort
  basis. The process also calls `SetCurrentProcessExplicitAppUserModelID`
  for taskbar grouping. Shortcut targets are validated as existing files
  before COM creation.
- **Process cleanup:** `src/native/win32.rs` attaches Windows child
  processes to a Job Object with `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE` so
  launcher-created process trees are cleaned up when the job closes; failure
  to create/assign a job logs a warning and never blocks launch.
- **Portable mode:** `src/host.rs` resolves `--portable` or a validated
  `portable.marker` (`sigilnest-portable-v1`, regular file, bounded size)
  next to the canonical executable. Explicit `--data-dir`/environment
  overrides remain higher priority and conflict with `--portable` is
  rejected. Portable data lives in `<executable-dir>/data`; Rune
  `rune/portable.rn` rebases managed Java paths after relocation and leaves
  user instance data untouched. Installed/normal builds continue to use OS
  standard data directories (`%APPDATA%\\SigilNest` on Windows).
- **Installer:** Inno Setup 7.1.1 (x64 `ISCC.exe`, downloaded in CI from the
  pinned official GitHub release, SHA-256 and Authenticode-checked) builds
  per-user installers with stable `AppId=SigilNest.Launcher`, lowest
  privileges, no admin requirement, Start Menu integration, optional desktop
  shortcut, uninstall registration, and data-preserving upgrade/uninstall
  behavior. ARM64 uses the same x64 installer bootstrapper under Windows 11
  Arm x64 emulation; the payload is native ARM64 and the bootstrapper
  architecture is reported separately, never misrepresented as native ARM64.
- **Packaging:** `scripts/package-windows-distribution.ps1` produces an
  installer, portable ZIP (binaries, marker, licenses, README, build info,
  `SHA256SUMS`), and distribution `SHA256SUMS.txt`; all are unsigned
  development artifacts.

## Security and compatibility findings

- No access tokens or credentials are written to Windows shortcut arguments,
  portable metadata, build-info files, logs, or artifacts. The existing
  keyring/secret rules remain unchanged; Windows Credential Manager uses the
  existing `keyring 4.2.0` native backend.
- Windows `sigilnest.exe` continues to expose stdout/stderr and propagate
  exit codes for CLI automation. `sigilnest-gui.exe` rejects console-only
  commands and accepts only `--data-dir`, `--portable`, `--gui`, and
  `--native-frame` (host-parsed).
- Portable mode validates marker type/size/content and refuses symlinked or
  malformed markers; it does not delete unrelated directories. Portable
  credential storage still uses the OS credential store (no plaintext
  credentials in portable folders); the portable folder itself is not
  encrypted.
- Installer lifecycle tests refuse to run when a pre-existing SigilNest
  desktop shortcut/uninstall registration exists, isolate launcher data via
  `--data-dir`, preserve synthetic user data/sentinel files across
  reinstall/upgrade/uninstall, and clean up test shortcuts/registration.
- Native smoke and packaging verify binaries run from unrelated working
  directories with embedded Rune resources; no Git checkout is required.
- Unsigned artifacts may trigger SmartScreen/Gatekeeper-style warnings;
  signing/notarization is deliberately deferred. No security settings,
  antivirus, or Gatekeeper are disabled.
- The `windows` crate is scoped to Windows targets only; Linux/macOS builds
  do not link it. `winresource` is build-only on Windows targets. Inno Setup
  and PowerShell automation are build/CI tools and are not shipped inside
  the application.
- ARM64 legacy Minecraft native libraries remain a compatibility risk for
  old versions; no third-party substitution is introduced.

## Production source measurements (M4.4.2)

Measured with the established M4.4.1 methodology (`rune/*.rn` excluding
`rune/selftest.rn`; `src/*.rs` + `src/native/*.rs` excluding
`#[cfg(test)]`-gated items/modules; comment-only lines are leading
`//`/`///`/`/*`/`*`/`*/`; trailing comments count as code):

| Measure | Rune | Rust | Rune share / ratio |
| --- | ---: | ---: | --- |
| Production raw lines | 12,821 | 7,353 | 63.6% / 1.74 : 1 |
| Production nonblank/noncomment | 12,236 | 6,900 | 63.9% / 1.77 : 1 |

Test/packaging lines (raw): Rune self-test 807; Rust unit-test-only 2,624;
CLI integration 6,007; portable helper 128; Unix test/smoke scripts 463;
PowerShell automation 1,992 (9 scripts); CI workflow YAML 619 (259 baseline
+ 360 Windows); Inno Setup script 105; Windows packaging README 73.
Generated assets and third-party source are excluded.

Rust production growth (+549 raw versus the prior local measurement) is
concentrated in scoped Windows Win32/COM primitives (`win32.rs` 220 lines),
GUI-subsystem/portable/version host entry points, embedded resource build
support, platform discovery, and debug-keyring test isolation. Launcher
policy remains in Rune; no artificial Rune inflation was introduced.

## Verification status

- **CI compilation and automated tests (baseline):** run `52600441260`
  (commit `4bb2565`) passed all seven baseline jobs (MSRV 1.95, Linux
  x86_64/ARM64, Windows x86_64/ARM64, macOS ARM64/x86_64) and uploaded six
  baseline artifacts.
- **CI Windows Distribution:** run `52600441245` passed both live Adoptium
  Java jobs and the distribution jobs' formatting, Clippy, Rust/CLI tests,
  Rune self-tests, headless/software Slint GUI snapshots, native Credential
  Manager roundtrip, pinned Inno Setup installation, and old/new CI-version
  builds. Both distribution jobs failed in `Contract Windows binary
  metadata, manifest and resources`: the embedded manifest resource started
  with spaces before `<?xml`, so `[xml]` rejected it. Inspecting the actual
  RT_MANIFEST bytes from the released baseline binary confirmed the resource
  began `20 3c 3f 78 6d 6c` (` <?xml...`) and had double spaces between
  elements, not from extraction but from `winresource::set_manifest()`’s RC
  quoted-line emission. The repair changes `build.rs` to embed the generated
  file verbatim and tightens the verifier’s UTF-8 decoding/root checks.
- **CI installer verification:** run `52600441245` stopped before installer
  packaging; rerun pending after the manifest embedding fix.
- **Automated GUI verification:** headless Slint smoke/software snapshots
  passed on Windows CI; interactive native-window GUI test did not run
  because distribution jobs stopped at metadata verification.
- **Physical Windows desktop verification:** deferred to M4.4.5; not
  claimed by CI.
- **Actual Minecraft gameplay verification on Windows:** deferred to
  M4.4.5; not claimed by CI.
- **Linux regression baseline:** local Linux checks and the existing
  seven-job CI workflow are preserved and green in run `52600441260`.

### Next recommended action

The manifest embedding and strict verifier repair is committed and pushed;
monitor the Windows Distribution workflow and inspect any later packaging or
lifecycle failures. Do not mask real manifest defects by trimming whitespace
in the verifier.

## Residual risks / limitations

- Interactive Windows GUI visual appearance, DPI/titlebar behavior, native
  file dialogs, and multi-monitor behavior require physical verification.
- The project owner later confirmed live Microsoft authentication on Linux
  x86_64 with the bundled public client ID (M2.1); live authenticated Minecraft
  launch, automatic token rotation, GUI sign-in, and Windows/macOS live
  authentication remain unverified; fixture-server tests cover protocol paths.
- Installer signing, release publishing, and GitHub Releases are out of
  scope for M4.4.2.
- Inno Setup ARM64 bootstrapper runs under x64 emulation on Windows 11 Arm;
  native ARM64 installer bootstrapper is not claimed.
- Windows ARM64 runners and real Adoptium Java integration are verified only
  through hosted CI; physical Windows devices remain deferred.
