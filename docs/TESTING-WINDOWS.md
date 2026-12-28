# Manual native testing: Windows

These steps verify an unsigned CI development artifact on a physical Windows
machine without touching your normal Minecraft worlds, accounts, or data.
Run everything from a normal user PowerShell window; administrator rights are
not needed. Do not disable SmartScreen, antivirus, or system protections.

## 1. Identify Windows and CPU architecture

```powershell
[System.Runtime.InteropServices.RuntimeInformation]::OSDescription
[System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture
[System.Runtime.InteropServices.RuntimeInformation]::ProcessArchitecture
$env:PROCESSOR_ARCHITECTURE
$env:PROCESSOR_ARCHITEW6432
Get-CimInstance Win32_OperatingSystem | Select-Object Caption, Version, OSArchitecture
```

- `X64`/`AMD64` with `x86_64` process -> download
  **`sigilnest-windows-x86_64-ci.zip`**.
- `Arm64` -> download **`sigilnest-windows-aarch64-ci.zip`**.
- If a 32-bit PowerShell reports `X86` but `PROCESSOR_ARCHITEW6432` is
  `AMD64`, use x86_64 artifact. Run PowerShell 64-bit from Start menu if
  possible.

## 2. Download and extract the artifact

From GitHub CLI, download the raw ZIP for run `52349147028` (artifact IDs are
run-specific; list them with
`gh api repos/ValenscoA/sigilnest/actions/runs/52349147028/artifacts`):

```powershell
# x86_64
gh api repos/ValenscoA/sigilnest/actions/artifacts/18074865218/zip > .\sigilnest-windows-x86_64-ci.zip
Expand-Archive .\sigilnest-windows-x86_64-ci.zip -DestinationPath .\sigilnest-test
# ARM64 alternative:
# gh api repos/ValenscoA/sigilnest/actions/artifacts/18074905064/zip > .\sigilnest-windows-aarch64-ci.zip
# Expand-Archive .\sigilnest-windows-aarch64-ci.zip -DestinationPath .\sigilnest-test
Set-Location .\sigilnest-test
Get-ChildItem
```

Alternatively `gh run download 52349147028 -n sigilnest-windows-x86_64-ci.zip -D .\sigilnest-test`
works for ZIP artifacts and places the extracted files directly in
`.\sigilnest-test` (do not run `Expand-Archive` on that directory). Or
download the ZIP from the run's Artifacts section in the browser and expand
it to a disposable folder.

Inside are `sigilnest.exe`, `LICENSE`, `THIRD-PARTY.md`,
`TESTING-WINDOWS.md`, `build-info.txt`, and `SHA256SUMS`.

## 3. Check hashes and build metadata

```powershell
Get-Content .\build-info.txt
Get-Content .\SHA256SUMS
Get-FileHash .\sigilnest.exe -Algorithm SHA256
Get-FileHash .\sigilnest.exe -Algorithm SHA256 | Select-Object -ExpandProperty Hash
```

Compare the lowercase `sigilnest.exe` hash with the matching line in
`SHA256SUMS`. If it differs, stop and report the artifact name and run ID; do
not run the binary.

Windows may warn that this **unsigned development build** is from an unknown
publisher. Do not disable SmartScreen/antivirus. If your policy blocks the
unsigned file, build locally from source (`cargo build --locked --release`) in
an authorized developer folder or wait for the signed installer milestone
(M4.4.2). If you choose to run the verified development artifact using the
normal Windows confirmation UI, only do so after confirming the SHA-256.

## 4. Automated smoke test

```powershell
.\scripts\test-native-windows.ps1 -Binary .\sigilnest.exe
```

The extracted CI archive includes the smoke script at
`.\scripts\test-native-windows.ps1` (run it from the extracted folder). To
request the optional interactive GUI check (use an interactive desktop
session):

```powershell
.\scripts\test-native-windows.ps1 -Binary .\sigilnest.exe -Gui
```

The script creates a disposable directory under `%TEMP%`, isolates
`HOME`/`APPDATA`/`LOCALAPPDATA`/`TEMP`, uses Unicode and space-containing
paths, never touches your Minecraft data, and prints PASS/FAIL/SKIP plus a
report path. If a check fails, keep the printed report.

Manual equivalent (choose a disposable data directory, preferably under
`%TEMP%`):

```powershell
$test = Join-Path $env:TEMP ("sigilnest-manual-" + [guid]::NewGuid().ToString("N"))
$data = Join-Path $test "data dir with spaces\ユニコード-Δ"
New-Item -ItemType Directory -Force -Path $test | Out-Null
$exe = (Resolve-Path .\sigilnest.exe).Path

& $exe version
& $exe --help
& $exe --data-dir $data self-test
& $exe --data-dir $data config init
& $exe --data-dir $data config set offline_mode true
& $exe --data-dir $data config set offline_mode false
& $exe --data-dir $data accounts add-offline NativeTester
& $exe --data-dir $data accounts select NativeTester
& $exe --data-dir $data accounts list
& $exe --data-dir $data accounts rename NativeTester NativeRenamed
& $exe --data-dir $data accounts list
& $exe --data-dir $data accounts remove NativeRenamed
```

Verify `version` reports SigilNest, `--help` prints usage, `self-test` prints
`checks passed`, and the account list shows the renamed local account. The
script also checks folder creation under Unicode/space paths, offline mode
persistence, account lifecycle/world preservation, Java discovery,
`process-test`, and (when a JDK is available) fixture offline launch
planning. Java-dependent checks print SKIP if no JDK is installed.

## 5. GUI checks

```powershell
& $exe --data-dir $data gui
```

Inspect and record:

- Window opens, is focused, custom titlebar drags/resizes, minimize/maximize/
  close buttons work, taskbar shows SigilNest identity, no console window
  flashes for Java probing.
- Resize to minimum size and maximize/restore; check titlebar buttons and
  custom content clipping at 100% and 125%/150% display scaling.
- Switch dark/light/system themes and verify readability.
- Open Add Offline Account dialog, add a test local account, rename it, select
  it, remove it; check Offline mode setting persists across restart.
- Check Java discovery in Settings/Java manager; do not install a managed JDK
  unless you intend to test network downloads; if you do, use the isolated
  `--data-dir` and report the result.
- Close the window; no SigilNest or Java process should remain. If the window
  hangs, close it after ~30 seconds with Task Manager and report the exact
  screen and any log under `<data>\instances\<name>\logs\latest.log` for
  launches.

Optional offline Java test: install a JDK system-wide or use `java.exe` from
an existing JDK; ensure `java` command lists it and `process-test --java
<path-to-java.exe>` exits 0. Do not use real Microsoft credentials for
offline checks.

## 6. Collect diagnostics and report

Copy the smoke report printed by the script (default
`%TEMP%\sigilnest-native-report-windows.txt`) or pass `SIGILNEST_NATIVE_REPORT`
to place it where convenient. The script redacts home/data/token paths; review
manually before sharing. Include:

- Windows/CPU/process architecture output from step 1.
- `build-info.txt` and the `Signal`/exit output of any failed command.
- Smoke report PASS/FAIL/SKIP lines.
- GUI behavior notes (window size, scaling, theme, titlebar issues).
- Any error text from PowerShell, SigilNest GUI, or `latest.log` (remove
  personal paths/names before sharing).

Never send access tokens, refresh tokens, keyring exports, client IDs, or
personal account data. Do not attach your normal Minecraft world or launcher
data directory.
