# Manual and automated testing: Windows

Status: **experimental**. M4.4.2 provides hosted Windows x86_64/ARM64
compilation, automated tests, installer/portable lifecycle tests, native
smoke tests, and unsigned development artifacts. **Current CI blocker:** the
Windows Distribution run is blocked at the application manifest XML
verification parser (leading whitespace before `<?xml`), so installer,
portable ZIP, and distribution checksum artifacts have not yet been uploaded;
see `docs/CI.md` for the exact status and next fix. Physical Windows desktop,
interactive GUI, Credential Manager, Windows physical live sign-in
(owner-confirmed on Linux x86_64 with the bundled client ID in M2.1), and
actual Minecraft gameplay verification remain deferred to **M4.4.5**; do not
treat CI results as physical-device verification.

## 1. Identify Windows and CPU architecture

Run in PowerShell:

```powershell
[System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture
$env:PROCESSOR_ARCHITECTURE
$env:PROCESSOR_ARCHITEW6432
```

- `X64` / `AMD64` → use the `windows-x86_64` artifacts.
- `Arm64` → use the `windows-arm64` artifacts.
- `PROCESSOR_ARCHITEW6432=ARM64` under x64 PowerShell indicates an ARM64
  machine running an emulated x64 process; prefer a native ARM64 PowerShell
  session for ARM64 testing and report both values.

## 2. Download the CI artifacts

The Windows Distribution workflow (`Windows Distribution`,
`.github/workflows/windows.yml`) publishes, for each architecture:

- `SigilNest-<version>-windows-<arch>-setup.exe` — unsigned Inno Setup 7.1.1
  per-user installer (x64 bootstrapper; ARM64 payload is native ARM64 and
  the installer runs through Windows 11 Arm x64 emulation).
- `SigilNest-<version>-windows-<arch>-portable.zip` — portable edition with
  `sigilnest.exe`, `sigilnest-gui.exe`, `portable.marker`, `LICENSE`,
  `THIRD-PARTY.md`, `README.txt`, `build-info.txt`, and `SHA256SUMS`.
- `SigilNest-<version>-windows-<arch>-SHA256SUMS.txt` — checksums for the
  installer and portable ZIP.

Artifacts are uploaded with `archive: false`, so GitHub's artifact name is
the raw filename (verify the run's artifact list before downloading). Use
the artifacts API for raw downloads:

```powershell
$repo = "ValenscoA/sigilnest"
$run = "<run-id>"
gh api "repos/$repo/actions/runs/$run/artifacts" `
  --jq '.artifacts[] | [.id,.name,.size_in_bytes] | @tsv'

# Download the matching raw files (IDs are run-specific):
gh api "repos/$repo/actions/artifacts/<setup-artifact-id>/zip" > .\SigilNest-<version>-windows-x86_64-setup.exe
gh api "repos/$repo/actions/artifacts/<portable-artifact-id>/zip" > .\SigilNest-<version>-windows-x86_64-portable.zip
gh api "repos/$repo/actions/artifacts/<checksums-artifact-id>/zip" > .\SigilNest-<version>-windows-x86_64-SHA256SUMS.txt
```

`gh run download <run-id> -n <artifact-name> -D <dir>` also works for these
ZIP/raw artifacts on current `gh`, but the API form above is unambiguous.
Never trust artifacts from unrelated or untrusted workflow runs; verify
`build-info.txt` commit/target matches the expected run commit.

## 3. Verify checksums and metadata

```powershell
Get-Content .\SigilNest-<version>-windows-x86_64-SHA256SUMS.txt
Get-FileHash .\SigilNest-<version>-windows-x86_64-setup.exe -Algorithm SHA256
Get-FileHash .\SigilNest-<version>-windows-x86_64-portable.zip -Algorithm SHA256
```

Compare hashes with the downloaded `SHA256SUMS.txt` and with the workflow's
artifact summary. These are **unsigned experimental development builds**:
do not disable SmartScreen, Defender, or UAC. Run only after verifying the
hash; signing and notarization are deferred.

## 4. Installer lifecycle test (disposable profile recommended)

```powershell
# Example for x86_64; substitute arm64 artifact on an ARM64 machine.
Start-Process .\SigilNest-<version>-windows-x86_64-setup.exe -ArgumentList `
  "/VERYSILENT","/SUPPRESSMSGBOXES","/NORESTART","/SP-"
```

The installer is per-user (`%LOCALAPPDATA%\Programs\SigilNest` by default),
creates Start Menu entries and an optional desktop shortcut, registers
uninstall information under `HKCU\Software\Microsoft\Windows\CurrentVersion\Uninstall`,
and does not require administrator privileges. Installed executables:

- `%LOCALAPPDATA%\Programs\SigilNest\sigilnest.exe` — console-compatible CLI.
- `%LOCALAPPDATA%\Programs\SigilNest\sigilnest-gui.exe` — GUI-subsystem
  launcher used by Start Menu/desktop shortcuts.

Run the automated installer lifecycle script against the downloaded
installer and an older CI installer if available (requires PowerShell 7 and
a disposable profile/runner; it refuses to overwrite an existing desktop
shortcut or uninstall registration):

```powershell
.\scripts\test-windows-installer.ps1 `
  -Installer .\SigilNest-<version>-windows-x86_64-setup.exe `
  -OldInstaller .\SigilNest-0.0.9-ci.1-windows-x86_64-setup.exe `
  -ExpectedVersion <version> -OldVersion 0.0.9-ci.1 `
  -ExpectedArch x86_64
```

For manual checks:

1. Confirm install succeeds silently and Start Menu/desktop shortcuts appear.
2. Run `sigilnest.exe --help`, `version`, `self-test`, `config init`,
   `accounts add-offline NativeTester`, `accounts list` from PowerShell,
   Command Prompt, Windows Terminal, and an unrelated working directory.
3. Launch `sigilnest-gui.exe` from Start Menu/desktop; confirm no console
   window appears and the Slint window opens. Test `--native-frame` fallback.
4. Reinstall the same version and upgrade from an older CI build; verify
   `%APPDATA%\SigilNest` user data and unrelated files in the install
   directory are preserved.
5. Uninstall; confirm launcher-owned files/shortcuts/registration are
   removed while `%APPDATA%\SigilNest` and unrelated files remain.

## 5. Portable edition test

```powershell
Expand-Archive .\SigilNest-<version>-windows-x86_64-portable.zip -DestinationPath .\sigilnest-portable -Force
Set-Location .\sigilnest-portable\SigilNest
Get-Content .\SHA256SUMS
.\sigilnest.exe version
.\sigilnest.exe --data-dir .\data self-test
.\sigilnest.exe config init
.\sigilnest.exe accounts add-offline PortableTester
.\sigilnest.exe accounts select PortableTester
.\sigilnest.exe instances
```

Portable mode is active through `portable.marker` next to the executable (or
`--portable`); data lives under `<exe-dir>\data`, not `%APPDATA%`. Move the
whole portable folder to another path (including spaces/Unicode), then
confirm accounts/instances remain and stale managed Java paths are rebased.
`--data-dir`/`SIGILNEST_DATA_DIR` override portable data; conflicting
`--portable` combinations fail clearly. Portable credentials still use
Windows Credential Manager with a portable-path-derived service namespace;
moving the folder changes the namespace, so sign-in may be required again.
No plaintext credentials are stored in the portable folder.

Run the automated portable lifecycle script on the ZIP:

```powershell
.\scripts\test-windows-portable.ps1 `
  -PortableZip .\SigilNest-<version>-windows-x86_64-portable.zip `
  -ExpectedVersion <version> -ExpectedArch x86_64
```

It checks archive entries/checksums, binary resources/architecture, startup,
offline accounts, native `.lnk` shortcut creation, relocation, Java-path
rebasing, data preservation, override precedence, invalid markers,
non-directory data paths, and read-only ACL failure (ACL skip reason is
recorded if the runner cannot apply it).

## 6. Native smoke, GUI, credentials, and Java checks

On a Windows machine with the repository/scripts available:

```powershell
.\scripts\test-native-windows.ps1 -Binary .\sigilnest.exe
# Interactive desktop session only:
.\scripts\test-native-windows.ps1 -Binary .\sigilnest.exe -Gui
.\scripts\test-windows-gui.ps1 -Binary .\sigilnest-gui.exe -ExpectedVersion <version>
.\scripts\test-windows-credentials.ps1
.\scripts\test-windows-java.ps1 -Binary .\sigilnest.exe -Majors 21 -Repair
```

- `test-native-windows.ps1` isolates temporary home/data/temp paths, uses
  Unicode/space paths, checks CLI/offline/Java discovery/process/fixture
  launch planning, and never touches real Minecraft data. Expected CI
  baseline: `PASS=27 FAIL=0 SKIP=1` (optional `-Gui` not requested).
- `test-windows-gui.ps1` launches `sigilnest-gui.exe` from an unrelated CWD,
  checks the native window/title, optional UIAutomation, and graceful close.
  If the session has no interactive input desktop (`OpenInputDesktop`
  fails), it records `SKIP native-gui-startup` with the Win32 error instead
  of claiming GUI verification; headless Slint tests and software snapshots
  remain the CI GUI evidence.
- `test-windows-credentials.ps1` runs the synthetic native Windows
  Credential Manager roundtrip/deletion test (unique service namespace); a
  backend-unavailable result is reported as SKIP with the reason.
- `test-windows-java.ps1` installs real Temurin runtimes from Adoptium,
  executes `java -version`, corrupts/repairs/removes a managed runtime, and
  reports each step; it requires network access and is run in trusted CI
  contexts only.

## 7. Collect diagnostics and report

Each CI job uploads diagnostic reports (`sigilnest-native-report.txt`,
`sigilnest-native-gui-report.txt`, `sigilnest-credential-report.txt`,
`sigilnest-installer-report.txt`, visual snapshots, and installer logs) and
writes a job summary with artifact filenames, byte sizes, and SHA-256s.
When reporting a failure include the run URL/commit, architecture, exact
command, full error output, and relevant report/log file; do not include
real credentials or Minecraft access tokens.

## 8. Deferred physical testing checklist (M4.4.5)

1. Install x86_64 and ARM64 packages on real Windows 10/11 x64 and Windows 11
   Arm machines; verify normal-user install, Start Menu/desktop shortcuts,
   icon, file description, version, CLI/GUI startup from Explorer/desktop/
   Start Menu/PowerShell/Command Prompt/Terminal/unrelated CWD.
2. Verify Credential Manager storage, refresh, logout cleanup, portable
   namespace behavior, and live Microsoft sign-in (owner-confirmed on Linux
   x86_64 with the bundled client ID in M2.1; Windows physical verification
   pending).
3. Verify real Java 8/17/21/25 discovery/install/repair/remove and launch
   Vanilla/Fabric/Quilt/Forge/NeoForge instances offline/online; confirm no
   console window for `javaw.exe` and argument-file cleanup.
4. Verify custom titlebar drag/minimize/maximize/restore/close/double-click,
   native-frame fallback, Snap Layouts, taskbar grouping, DPI 100–200%, and
   multi-monitor transitions, themes/contrast/focus.
5. Verify upgrades/reinstalls/uninstallation preserve user data/unrelated
   files; test running-launcher closure and locked-file recovery.
6. Test portable folder moves, Unicode/space paths, read-only storage,
   explicit overrides, and absence of unrelated deletion/interfaces.
