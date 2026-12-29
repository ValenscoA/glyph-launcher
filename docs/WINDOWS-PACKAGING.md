# Windows packaging and distribution

## Installer technology decision

Inno Setup 7.1.1 (x64 edition) was selected for M4.4.2.

| Candidate | Per-user/no-admin | Silent install/uninstall | x64 + ARM64 payload | CI availability | Verdict |
| --- | --- | --- | --- | --- | --- |
| Inno Setup 7.1.1 | `PrivilegesRequired=lowest`, `{localappdata}` default | `/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP-`, uninstaller `/VERYSILENT` | Both payloads; x64 setup bootstrapper runs on Windows 11 Arm via x64 emulation/ARM64EC support; ARM64 payload selected with `ArchitecturesAllowed=arm64` | Official signed x64 installer pinned by SHA-256 | **Selected** |
| NSIS 3.x | Yes | Yes | Building/running native ARM64 installers is not yet mature in the pinned stable line | Available but ARM64 story weaker | Not selected |
| WiX Toolset / MSIX | MSIX can install per-user but requires trusted signing certificate for sideloading; WiX produces MSI with more ceremony | MSI/MSIX silent flags differ | Architecture-specific packages possible | Requires certificate/trust setup | Not selected for unsigned development packages |
| Custom self-extracting EXE | Yes | Complex to make safe/idempotent | Yes | Writing uninstaller/registration/upgrade logic is risk | Rejected |

Inno Setup license (`license.txt` in the official source repository) permits
free use, including commercial use, with attribution and no misrepresentation
of origin. SigilNest acknowledges Inno Setup in `THIRD-PARTY.md`; the setup
scripts are original SigilNest configuration.

Important architecture distinction: Inno Setup 7's x64 edition produces a
64-bit x64 setup bootstrapper by default (`SetupArchitecture=x64`). On Arm64
Windows 11 the bootstrapper is not a native ARM64 executable; it runs through
Windows' x64 emulation/ARM64EC support. The **installed application payload**
is native ARM64 for the `aarch64` package. CI verifies the payload PE machine
and records the setup bootstrapper PE machine separately; the ARM64 setup is
never described as a native ARM64 bootstrapper unless the inspected machine
is actually `arm64`.

Tool pin:
- URL: `https://github.com/jrsoftware/issrc/releases/download/is-7_1_1/innosetup-7.1.1-x64.exe`
- SHA-256: `8a5a6711c3766a6e5fb74f280ba0e3551e719ce94538d901fdbd1f8f9920b3f0`
- CI also checks `Get-AuthenticodeSignature` is valid and signed by the
  official `Pyrsys` publisher certificate before starting silent installation.

The workflow installs Inno Setup into a temporary directory with
`/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP- /DIR=...` and locates
`ISCC.exe` explicitly; no unpinned `choco`/`winget` package is used.

## Workflow

`.github/workflows/windows.yml` is a dedicated Windows distribution workflow,
separate from the seven-job cross-platform baseline in `.github/workflows/ci.yml`.

Triggers:
- Trusted push to `main`.
- Pull request to `main` (safe deterministic validation; real Adoptium Java
  integration job is restricted to non-PR contexts).
- `workflow_dispatch` with boolean `extended_java` input (x86_64 tests Java
  8/17/21/25; ARM64 tests 17/21/25 where upstream artifacts exist).

Jobs:
1. `windows-x86_64-distribution` (`windows-2025`) and
   `windows-arm64-distribution` (`windows-11-arm`):
   - format, Clippy all targets with `-D warnings`, Rust/CLI tests, Rune
     self-tests, headless Slint interaction tests with software screenshot
     output, native Windows smoke, Credential Manager synthetic test, binary
     metadata/icon/manifest verification, two-version build (injected
     `0.0.9-ci.1` old + `0.1.0` new) for upgrade testing, installer/portable
     generation, portable lifecycle tests, installer lifecycle tests, native
     GUI startup probe, artifact upload, diagnostics, and job summary.
2. `windows-java-x86_64` / `windows-java-arm64` (non-PR only):
   - isolated Adoptium Temurin download through SigilNest, SHA-256/size
     verification, execution, corruption detection, repair and removal;
     synthetic fixtures remain the ordinary test path. No live runtime is
     installed on pull requests and no mutable download source is used.

Timeout: 90 minutes per packaging job (two release builds plus installer
lifecycle tests), 75 minutes for Java integration. All actions are pinned to
the same immutable SHAs as the baseline workflow; permissions are
`contents: read`, no secrets, no `pull_request_target`, no paid runners, no
self-hosted runners.

## Build and package locally (Windows)

Requires Rust 1.101.0 (MSRV 1.95 check separately) and Inno Setup 7.1.1 x64.

```powershell
cargo build --locked --release --bins
# Optional CI-only version injection:
# $env:SIGILNEST_PACKAGE_VERSION = "0.1.0-ci.1"
.\scripts\package-windows-distribution.ps1 `
  -BinaryDir .\target\release `
  -Version 0.1.0 `
  -Arch x86_64 `
  -Target x86_64-pc-windows-msvc `
  -IsccPath "C:\Program Files\Inno Setup 7\ISCC.exe" `
  -OutputDir .\dist
```

The script verifies PE architecture/subsystem, manifest, icon sizes 16/32/48/256,
version metadata, builds `SigilNest-<version>-windows-<arch>-portable.zip` and
`SigilNest-<version>-windows-<arch>-setup.exe`, verifies the installer
metadata, and writes `SigilNest-<version>-windows-<arch>-SHA256SUMS.txt`
covering both final distribution files. Portable ZIP itself contains
`SigilNest/SHA256SUMS` covering its payload.

## Current CI status (blocker)

The Windows Distribution workflow (`52600441245`, commit `4bb2565`) passed
its Java jobs and the distribution jobs' formatting/Clippy/tests/Rune/visual
GUI/Credential Manager/Inno Setup/versioned builds, then failed in
`scripts/verify-windows-binary.ps1` while parsing the embedded application
manifest because the resource string has leading whitespace before `<?xml`
and .NET XML rejects whitespace before the declaration. Packaging, portable
and installer lifecycle tests, native smoke in the distribution job, and
artifact uploads therefore did not run. **No installer, portable ZIP, or
distribution checksum artifacts have been uploaded yet.** The next
recommended fix is to trim the manifest string before XML parsing in
`scripts/verify-windows-binary.ps1` (owner approval required for a sixth
repair push after the five-push budget).

## Artifacts

Intended end-user development packages (unsigned):
- `SigilNest-<version>-windows-x86_64-setup.exe`
- `SigilNest-<version>-windows-x86_64-portable.zip`
- `SigilNest-<version>-windows-aarch64-setup.exe`
- `SigilNest-<version>-windows-aarch64-portable.zip`
- `SigilNest-<version>-windows-<arch>-SHA256SUMS.txt`

GitHub Actions artifacts (raw files uploaded with `archive: false`):
- `sigilnest-windows-x86_64-setup`
- `sigilnest-windows-x86_64-portable`
- `sigilnest-windows-x86_64-checksums`
- `sigilnest-windows-aarch64-setup`
- `sigilnest-windows-aarch64-portable`
- `sigilnest-windows-aarch64-checksums`
- diagnostic artifacts `sigilnest-windows-<arch>-diagnostics` (reports,
  installer logs, sanitized headless screenshots; retained 7 days) and
  `sigilnest-windows-java-<arch>-diagnostics` (Java reports).

Because raw artifacts are uploaded without inner GitHub ZIP wrapping,
`gh run download` may fail trying to unzip a raw `.tar.gz`/`.exe`/`.zip` file.
Use the artifacts API for exact-byte downloads:

```bash
REPO=ValenscoA/sigilnest
RUN=<run-id>
gh api "repos/$REPO/actions/runs/$RUN/artifacts" \
  --jq '.artifacts[] | [.id,.name,.size_in_bytes] | @tsv'
gh api "repos/$REPO/actions/artifacts/<artifact-id>/zip" > SigilNest-<version>-windows-x86_64-setup.exe
```

Verify outer checksums against `SHA256SUMS.txt` and verify the portable
folder's internal `SHA256SUMS` after extraction. Windows PowerShell:

```powershell
Get-FileHash .\SigilNest-0.1.0-windows-x86_64-setup.exe -Algorithm SHA256
Expand-Archive .\SigilNest-0.1.0-windows-x86_64-portable.zip -DestinationPath .\portable
.\portable\SigilNest\sigilnest.exe --help
.\portable\SigilNest\sigilnest.exe self-test
```

## Silent install / uninstall commands

```powershell
# Installer (per-user by default; explicit isolated directory for tests):
Start-Process .\SigilNest-0.1.0-windows-x86_64-setup.exe -Wait -ArgumentList @(
  "/VERYSILENT","/SUPPRESSMSGBOXES","/NORESTART","/SP-",
  "/DIR=$env:LOCALAPPDATA\Programs\SigilNest")
# Uninstaller:
Start-Process "$env:LOCALAPPDATA\Programs\SigilNest\unins000.exe" -Wait -ArgumentList @(
  "/VERYSILENT","/SUPPRESSMSGBOXES","/NORESTART")
```

Installer logs are available with `/LOG=<path>`. CI passes isolated install
directories and isolated `%APPDATA%`/`%LOCALAPPDATA%` for launched app
commands, plus a unique Start Menu group and disposable desktop shortcut,
without modifying a developer installation.

## Signing and future integration

Unsigned packages are intentional. CI does not purchase certificates, add
signing secrets, fake publishers, or weaken SmartScreen/Defender/UAC.
`SigilNest Contributors` is a truthful attribution, not a registered company.

To enable signing later (without changing packaging structure):
1. Add a gated signing job/step with an external certificate/HSM; never commit
   certificates, private keys, or passwords.
2. Sign `sigilnest.exe`, `sigilnest-gui.exe`, then rebuild/sign the Inno Setup
   installer/uninstaller (Inno can sign uninstaller and setup); sign the
   portable archive is normally unnecessary, but signing binaries changes
   their hashes before archive creation, so run signing before creating
   portable ZIP and final SHA256SUMS.
3. Recompute `SigilNest/SHA256SUMS`, the portable ZIP checksum, installer
   checksum, and distribution `SHA256SUMS.txt` **after** all signing.
4. Verify signatures with `Get-AuthenticodeSignature` and perform a physical
   SmartScreen/installer check on a clean Windows device.

## Troubleshooting

- **Inno Setup checksum/signature failure:** recheck the pinned URL/version;
  never bypass verification or use a mutable "latest" installer.
- **Windows ARM64 package on x64:** expected refusal via `ArchitecturesAllowed=arm64`;
  use the x86_64 package on x64 Windows.
- **Installer reports files in use:** close SigilNest (or use the default
  Restart Manager-assisted upgrade); do not force-delete user data. A failed
  locked upgrade leaves user data intact and can be retried after closing.
- **Portable marker error:** ensure `portable.marker` is a regular file in the
  executable folder containing exactly `sigilnest-portable-v1`; remove
  `--portable` when explicitly using `--data-dir`/`SIGILNEST_DATA_DIR`.
- **Portable unwritable storage:** move the portable folder to writable
  storage or select an explicit `--data-dir`; the launcher does not fall back
  to `%APPDATA%` silently.
- **Credential Manager test skipped:** the script records the exact backend
  reason (for example no interactive credential subsystem on the runner);
  mock keyring fixtures remain separate and are not proof of native storage.
- **Native GUI window test skipped:** the runner has no interactive input
  desktop (`OpenInputDesktop` failed); the exact Win32 error is recorded in
  `sigilnest-native-gui-report.txt`. Headless Slint tests and software
  screenshots still provide automated GUI evidence.
