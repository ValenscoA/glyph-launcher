# SigilNest on Windows

Status: **experimental**. M4.4.2 implements the Windows-native integration,
installer, portable distribution, and automated Windows CI. The seven-job
baseline CI is green. The first Windows Distribution run exposed a
winresource manifest-embedding defect; the repair embeds the generated
manifest verbatim and is awaiting hosted verification of the complete
distribution lifecycle and artifacts. Physical Windows interaction, native
desktop visual review, Windows physical live Microsoft sign-in (owner-confirmed
on Linux x86_64 with the bundled client ID in M2.1), real game launch, and
physical multi-monitor testing are deliberately deferred to M4.4.5. Do not
read "CI verified" as "physically tested".

## Supported architectures

| Target | Application payload | Installer bootstrapper | CI status |
| --- | --- | --- | --- |
| Windows x86_64 | `x86_64-pc-windows-msvc` | Inno Setup 7.1.1 x64 (PE x86-64) | Baseline CI verified; distribution repair pending hosted rerun; physical deferred |
| Windows ARM64 | `aarch64-pc-windows-msvc` | Inno Setup 7.1.1 x64; runs on Windows 11 Arm through x64 emulation / ARM64EC runtime support | Baseline CI verified; distribution repair pending hosted rerun; physical deferred |

The application is native for both targets and embeds the same Rune sources,
Slint UI, icon, manifest, and version metadata. The Inno Setup compiler is
x64; its installer engine is **not** a native ARM64 executable merely because
the installed payload is ARM64. `scripts/verify-windows-binary.ps1` records
the actual bootstrapper PE machine separately from the installed payload.
Native ARM64 application payloads are installed by the ARM64 package, which
refuses non-ARM64 Windows via `ArchitecturesAllowed=arm64`. The x86_64
package uses `ArchitecturesAllowed=x64os` and refuses ARM64 Windows rather
than silently installing an x64 payload on an ARM64 system.

## Executable and CLI behavior

Two thin executables share the same embedded Rune application and native
host:

| Executable | PE subsystem | Purpose |
| --- | --- | --- |
| `sigilnest.exe` | Console | Full CLI (`--help`, `version`, `self-test`, `java`, `accounts`, `install`, `verify`, `plan`, `launch`, `gui`, etc.), stdout/stderr/exit-code preservation, redirection and piping |
| `sigilnest-gui.exe` | Windows GUI | Starts the Slint GUI without allocating a console window; accepts `--data-dir`, `--portable`, `--gui`, `--native-frame`, and `--rune-dir` (development override). Rejects CLI-only commands so it cannot silently swallow automation output. |

Double-clicking the installed Start Menu or desktop shortcut launches
`sigilnest-gui.exe` with no console window. `sigilnest.exe` remains the
backwards-compatible command-line entry point used by existing scripts and
the packaged native smoke test. Shortcuts use the GUI binary. The
console-compatible `gui`/`--gui` command still works from `sigilnest.exe` for
terminal users and opens the same Slint UI.

`sigilnest-gui.exe` reports fatal startup errors through a native message box
on Windows; `sigilnest.exe` continues to print `error: ...` to stderr.

Both executables include the application icon, version resource, and
application manifest. The manifest requests `asInvoker` (no administrator
privileges), PerMonitorV2 / PerMonitor DPI awareness, `longPathAware`, Windows
10/11 supportedOS identity, and common controls v6. The numeric Windows file
version is derived from the package version: `major.minor.patch.<numeric
prerelease identifier>` (0 when there is no numeric prerelease). The full
semantic pre-release string is preserved in the textual product version,
`--version`/GUI version, build-info, installer metadata, and artifact names.
`SIGILNEST_PACKAGE_VERSION` can inject a CI-only package version at build
time without changing `Cargo.toml`; default builds use `0.1.0`.

## Window integration

The existing Rune/Slint visual design is preserved. On Windows the custom
frameless titlebar uses Windows-positioned minimize, maximize/restore, and
close controls on the right with familiar glyphs and hover behavior; the
macOS/Linux traffic-light dots remain on the left only on those platforms.
The titlebar drag region uses Slint `WindowMoveArea`; double-clicking it
toggles maximize/restore; `resize-border-width` provides edge/corner resize;
Slint window properties handle minimize/maximize/restore/close and taskbar
minimize/restore.

The process sets `SetCurrentProcessExplicitAppUserModelID("com.sigilnest.launcher")`
before creating the Slint window so the taskbar groups windows and pinned
shortcuts under the SigilNest identity. Installer shortcuts carry the same
application identity and icon.

Windows 11 Snap Layouts hover on the maximize button requires native
non-client hit testing (`WM_NCHITTEST`/`HTMAXBUTTON`) and is not implemented
through fragile window-procedure hacks in Slint/winit. A native-decoration
fallback is available:

```powershell
sigilnest-gui.exe --native-frame
# or
$env:SIGILNEST_NATIVE_FRAME = "1"
sigilnest-gui.exe
```

`--native-frame`/`SIGILNEST_NATIVE_FRAME` switches the Slint window to native
Windows decorations, hiding the custom window buttons and disabling custom
move-area handling while keeping the application toolbar and content.

DPI awareness is declared by the manifest (`PerMonitorV2, PerMonitor`).
Automated tests render logical layouts at 900x620, 1000x720, 1120x760,
1280x800 and 1000x900 (plus a 1050-high Java manager layout) using Slint's
software testing renderer; actual physical multi-monitor DPI transitions and
125%–200% desktop scaling remain deferred to M4.4.5. Themes (dark, light,
system), accent colors, contrast, focus indicators, opaque fallback, and
optional translucency continue to use the existing Slint theme contract.

## Data directories

Existing M4.2.1 data locations are preserved:

- Normal data/config/instances/cache: `%APPDATA%\SigilNest` (legacy `Glyph`
  migration behavior remains in the host/bootstrap and Rune migration code).
- Installation binaries (installer default): `%LOCALAPPDATA%\Programs\SigilNest`.
- Temporary files: Windows temporary directory (`%TEMP%`) or the launcher
  data directory's `tmp` subdirectory where appropriate.
- Explicit `--data-dir` and `SIGILNEST_DATA_DIR`/`GLYPH_DATA_DIR` overrides are
  preserved and never migrated automatically.

Portable mode keeps launcher-managed data inside `<portable-root>\data`.
Application binaries remain separate from game data. No installer operation
relocates or deletes unrelated Minecraft directories, and uninstallation
never recursively deletes an installation directory containing user files.

### Data-directory precedence

From highest to lowest precedence:

1. Explicit `--data-dir <path>` (CLI) / `--data-dir` GUI option.
2. Explicit environment override: `SIGILNEST_DATA_DIR`, then legacy
   `GLYPH_DATA_DIR`.
3. Portable mode: `--portable` flag or a valid `portable.marker` next to the
   executable, selecting `<executable-directory>\data`.
4. Normal per-user platform directory (`%APPDATA%\SigilNest`).

An explicit `--portable` combined with `--data-dir` or
`SIGILNEST_DATA_DIR`/`GLYPH_DATA_DIR` is rejected with an actionable error.
An invalid `portable.marker` (wrong content, directory, symlink, or oversized
file), a non-directory `data` path, or an unwritable portable data directory
is reported as an error and never falls back to the normal per-user directory.
Portable mode also validates writability at startup (creating the `data`
directory when absent).

## Portable edition

Artifact: `SigilNest-<version>-windows-<arch>-portable.zip`.

Layout:

```
SigilNest/
  sigilnest.exe
  sigilnest-gui.exe
  portable.marker
  LICENSE
  THIRD-PARTY.md
  README.txt
  build-info.txt
  SHA256SUMS
```

Extract and run `sigilnest-gui.exe` (GUI) or `sigilnest.exe --help` (CLI).
`portable.marker` contains `sigilnest-portable-v1`. Moving the whole folder
keeps configuration, worlds, mods, resource/shader packs, screenshots, local
offline accounts, and managed Java runtimes together. Rune's portable path
rebasing updates stale launcher-owned managed Java paths in `config.toml` and
instance metadata to the moved `data\java\<major>\bin\java(.exe)` layout when
the target exists; externally selected absolute paths are preserved.

Portable mode does not create installer registry entries, Start Menu items,
desktop shortcuts, or background services, and does not require administrator
privileges. It never migrates a normal installed profile into a portable
folder and never silently modifies an installed profile. Rebuilding/moving a
portable installation does not modify an installed copy's existing data.

### Portable credentials

Microsoft access/refresh tokens are never stored in portable files or
plaintext configuration. They remain in Windows Credential Manager through
`sigilnest::keyring`. In portable mode the keyring service name is derived as
`sigilnest-portable-<sha256(portable-root)>`; normal installations continue to
use `sigilnest` and legacy `glyph-launcher` migration. This prevents unrelated
portable/installed installations from silently reading or overwriting each
other's credentials. Moving the portable folder changes the namespace, so
Microsoft credentials may require reauthentication; copying between computers
or Windows user profiles naturally requires reauthentication. Local offline
accounts in portable `accounts.json` remain usable without a system keyring.

## Native Windows shortcuts

- Installer creates Start Menu shortcuts and an optional desktop shortcut
  using Inno Setup's native `.lnk` support, targeting `sigilnest-gui.exe`,
  with the application icon and stable working directory.
- Per-instance shortcuts created by Rune (`sigilnest instance shortcut`) use
  `IShellLinkW`/`IPersistFile` through scoped native code (`src/native/win32.rs`)
  instead of shell scripts. Rune validates names/paths and constructs safe
  quoted arguments; native code validates the target exists, creates the
  destination parent, sets icon/description/working directory, and tags the
  AppUserModelID.
- Unicode paths, spaces, renamed instances, and portable relocation are
  handled by Rune's quoting and the native Shell Link API.
- Existing legacy `.bat` shortcuts from earlier SigilNest builds are not
  rewritten automatically; they remain valid command-line launchers. Existing
  Glyph `.desktop` shortcut migration on non-Windows remains unchanged.
  Unknown user-created shortcuts are never modified.

## Managed Java and process integration

Existing managed Java behavior is preserved. On Windows:

- Discovery checks `SIGILNEST_JAVA_HOME`, `GLYPH_JAVA_HOME`, `JAVA_HOME`,
  `PATH`, common Program Files/User installations, registry Java keys, and
  managed runtimes under `data\java\<major>`.
- Probing/capture uses `java.exe`; GUI launches prefer `javaw.exe` when
  present to avoid console windows, with `CREATE_NO_WINDOW` for bounded
  captured/streamed child processes.
- `sigilnest java install/repair/remove` validates Adoptium metadata,
  architecture, exact size and SHA-256, probes the extracted runtime, and
  writes the `.sigilnest-java.json` marker (legacy `.glyph-java.json` remains
  recognized).
- Java 9+ Windows long-command-line launches split non-secret arguments into
  safely quoted argument files under `data\tmp`; authentication arguments
  remain direct and are never written to argument files. Argument files are
  cleaned after success and failure. Java 8 and non-Windows platforms keep
  direct command lines.
- Bounded child processes (`run_captured`, `run_streaming` for Java probes,
  loader processors, and GUI game streams) are attached to a Windows Job
  Object with `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE` where the host permits
  assignment; cancellation/timeout closes the job and kills the launcher-owned
  process tree. Failure to configure a Job Object is logged and falls back to
  direct-child kill. Unrelated Java/Minecraft processes are never terminated
  by the installer or launcher cleanup. CLI inherited game launches use the
  normal detached console process behavior.
- Windows ARM64 Java availability depends on the upstream Adoptium artifact;
  unsupported major/architecture combinations report an unavailable runtime
  rather than silently selecting the wrong architecture.

## Installer and uninstall behavior

Installer: Inno Setup 7.1.1 x64, script `packaging/windows/sigilnest.iss`.
The setup bootstrapper is x64 (not claimed to be a native ARM64 binary);
the ARM64 package installs the native ARM64 application payload and restricts
installation to Arm64 Windows. The x86_64 package restricts installation to
x64 Windows. Both use the stable `AppId=SigilNest.Launcher`; per-user install
default `%LOCALAPPDATA%\Programs\SigilNest`; no administrator privileges required;
Start Menu shortcut always; desktop shortcut optional (unchecked by default,
CI tests select it); license page (GPL-3.0-only); completion page with
optional GUI launch (not launched in silent installs).

The installer does not install Java, Minecraft, browser extensions, background
services, startup entries, file associations, PATH/JAVA_HOME changes, or
unrelated software, and does not automatically sign in or launch Minecraft.

Upgrade/reinstall: same AppId and previous-directory reuse replace binaries
and update the single uninstall registration/shortcuts without duplicating
them, preserving all `%APPDATA%\SigilNest` user data (config, accounts, local
profiles, instances/worlds/mods/resource packs/shader packs/screenshots,
managed Java markers/runtimes, cached assets, playtime/artwork). A running
launcher is handled through Inno Setup Restart Manager (`CloseApplications=yes`,
`RestartApplications=no`); a controlled locked-file upgrade using
`/NOCLOSEAPPLICATIONS` fails without destroying data and can be retried.
Downgrading to a different package version is not a supported migration;
configuration schema validation remains fail-closed and newer data is never
silently replaced.

Uninstall: removes launcher-owned binaries, installed resources, generated
shortcuts, and installer-owned registry entries. It does not delete
`%APPDATA%\SigilNest` user data, worlds, mods, Java runtimes, credentials, or
other user-created files. No recursive deletion of an installation directory
containing unrelated files occurs; junctions/symlinks are not followed.
Reinstalling restores access to preserved data.

## Automated verification status

| Area | Windows x86_64 | Windows ARM64 |
| --- | --- | --- |
| Build/resources/manifest/icon metadata | Baseline CI verified; distribution metadata contract blocked by manifest XML whitespace parser (fix documented in `docs/CI.md`) | Same |
| CLI tests, Rune self-tests, native smoke | Baseline CI verified (native smoke 27 pass/1 skip); distribution native smoke pending after metadata contract | Same |
| Slint headless interaction tests | CI verified | CI verified |
| Software-rendered screenshot artifacts | CI verified | CI verified |
| Portable extraction/relocation/data/error tests | Pending after metadata contract (not yet run in CI) | Pending |
| Silent install, reinstall, upgrade, lock failure, uninstall | Pending after metadata contract (not yet run in CI) | Pending |
| Native Credential Manager synthetic roundtrip | CI verified (`status=PASS`) | CI verified (`status=PASS`) |
| Real Adoptium Java install/execute/repair/remove | CI verified (trusted runs) | CI verified (trusted runs) |
| Native GUI window startup/close | Environment dependent; skip reason recorded if runner has no interactive input desktop | Same |
| Physical interactive GUI, HiDPI transitions, sign-in, gameplay | Deferred to M4.4.5 | Deferred to M4.4.5 |

See `docs/WINDOWS-PACKAGING.md`, `docs/CI.md`, and `docs/AUDIT-M4.4.2.md` for
workflow commands, artifact verification, and residual limitations.

## Unsigned development builds and future signing

M4.4.2 artifacts are **unsigned experimental development packages**. No
certificate purchase, signing account, private key, or deceptive publisher
identity is introduced. Windows SmartScreen/Defender may warn; never disable
those protections or UAC. The installer/application resource metadata uses
truthful `SigilNest Contributors` publisher/copyright information and
`GPL-3.0-only` license.

Future signing integration: sign `sigilnest.exe`, `sigilnest-gui.exe`, the
generated portable ZIP contents/README/checksums as appropriate, and the Inno
Setup generated installer/uninstaller **after** packaging; recompute the
outer archive SHA-256 and distribution `SHA256SUMS` after signing because
Authenticode changes PE bytes. Keep certificate material in CI secrets/HSM
outside artifacts and never in the repository. Current pipeline emits checksums
for the unsigned final artifacts; signing is intentionally not enabled.

## Physical testing checklist for M4.4.5

1. Install x86_64 and ARM64 setup packages on real Windows 10/11 x64 and
   Windows 11 Arm machines; confirm normal-user install, Start Menu/desktop
   shortcuts, icon, file description, version, and installed CLI/GUI.
2. Sign in with a registered Microsoft application; verify Credential Manager
   storage, refresh, logout cleanup, and portable namespace reauthentication.
3. Test real Java 8/17/21/25 discovery/installation/repair/removal and launch
   Vanilla/Fabric/Quilt/Forge/NeoForge instances offline/online; verify no
   console windows for `javaw.exe` and argument-file cleanup.
4. Verify custom titlebar drag/minimize/maximize/restore/close/double-click,
   native-frame fallback, Windows Snap Layouts behavior, taskbar grouping,
   DPI scaling 100–200% and multi-monitor transitions, themes/contrast/focus.
5. Verify upgrades/reinstalls/uninstallation preserve user data and unrelated
   files; test running-launcher closure and locked-file recovery.
6. Test portable folder moves, Unicode/space paths, read-only storage,
   explicit overrides, and removal of unrelated files/interfaces.
