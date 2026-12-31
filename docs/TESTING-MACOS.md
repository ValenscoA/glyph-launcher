# Manual native testing: macOS

These steps verify macOS artifacts on a physical Mac without touching normal
Minecraft worlds, accounts, or application data. No administrator rights are
needed. Do not disable Gatekeeper, SIP, or system security settings.

Two artifact families exist:

- **Baseline CI smoke artifact** (`sigilnest-macos-<arch>-ci.tar.gz`, built by
  the seven-job `ci.yml` workflow): an unsigned raw executable, covered by
  sections 1–6 below.
- **M4.4.3 distribution artifact** (`SigilNest-<version>-macos-<arch>.dmg` /
  `.zip`, built by `.github/workflows/macos.yml`): an ad-hoc-signed
  `SigilNest.app` bundle, covered by sections 7–10 below.

Automated hosted CI runs the packaging/verification scripts on macOS runners;
observed M4.4.3 results are recorded in [docs/CI.md](CI.md#m443-ci-results)
(mandatory routine run `52768006374` on `d6e823ca`: `macos-arm64-distribution`,
`macos-java-arm64`, and `macos-verify-arm64` passed; Intel is optional behind
`workflow_dispatch` `include_intel=true`, with historical x86_64 verification
on `3f7fa817`, run `52746004085`, preserved). Physical-device checks
(Retina rendering, native menu/window behavior, Gatekeeper UI, Keychain ACL
prompts, live sign-in, real Java installs, Minecraft gameplay) are **deferred
to M4.4.5** and remain unverified until executed on a physical Mac.

## 1. Identify Apple Silicon vs Intel

Open **Terminal** (Applications → Utilities → Terminal) and run:

```bash
uname -s
uname -m
sysctl -n machdep.cpu.brand_string 2>/dev/null || true
sysctl -in hw.optional.arm64 2>/dev/null || true
sysctl -in sysctl.proc_translated 2>/dev/null || true
sw_vers
```

- `uname -m` = `arm64` and `hw.optional.arm64` = `1`: Apple Silicon -> use
  **`sigilnest-macos-aarch64-ci.tar.gz`**.
- `uname -m` = `x86_64`:
  - If `sysctl.proc_translated` = `1`, Terminal is running under Rosetta on
    Apple Silicon. Prefer a native arm64 Terminal/artifact (or report both
    values); do not assume the Mac is Intel.
  - If `hw.optional.arm64` is absent or `0`, this is an Intel Mac -> use
    **`sigilnest-macos-x86_64-ci.tar.gz`**.
- Do not guess based on the model name; record the commands above in your
  report.

## 2. Download and extract

With GitHub CLI, download the raw `.tar.gz` through the artifacts API for run
`52349147028` (artifact IDs are run-specific; `gh run download` tries to unzip
raw `.tar.gz` artifacts and fails, so use `gh api`):

```bash
mkdir -p ./sigilnest-artifacts ./sigilnest-test
gh api repos/ValenscoA/sigilnest/actions/artifacts/18074145953/zip > ./sigilnest-artifacts/sigilnest-macos-aarch64-ci.tar.gz
# Intel alternative:
# gh api repos/ValenscoA/sigilnest/actions/artifacts/18078065992/zip > ./sigilnest-artifacts/sigilnest-macos-x86_64-ci.tar.gz
tar -xzf ./sigilnest-artifacts/sigilnest-macos-aarch64-ci.tar.gz -C ./sigilnest-test
cd ./sigilnest-test
ls -la
```

Or download the matching `.tar.gz` from the run's Artifacts section in a
browser, then extract it the same way.

The archive contains `sigilnest`, `LICENSE`, `THIRD-PARTY.md`,
`TESTING-MACOS.md`, `build-info.txt`, and `SHA256SUMS`. Confirm executable
permission is present; if your extraction tool dropped it:

```bash
chmod +x ./sigilnest
```

## 3. Check architecture, hash, and build metadata

```bash
file ./sigilnest
lipo -archs ./sigilnest 2>/dev/null || true
cat ./build-info.txt
cat ./SHA256SUMS
shasum -a 256 ./sigilnest
```

Compare the lowercase hash with the `sigilnest` line in `SHA256SUMS`. `file`
should say `Mach-O 64-bit executable arm64` for Apple Silicon or `x86_64` for
Intel. Do not run the binary if the hash differs.

**Unsigned development build limitations:** these baseline `.tar.gz` artifacts
are not code-signed or notarized, so macOS may warn or quarantine them. Do not
disable Gatekeeper or remove system security protections. If macOS refuses the
unsigned CI binary, build locally from source with Xcode command-line tools
and Rust (`cargo build --locked --release`), or use the M4.4.3 ad-hoc-signed
`.app`/DMG artifacts in sections 7–10 (still not notarized or Gatekeeper
trusted). Only run an artifact after you have verified its SHA-256 and your
normal macOS security settings allow it.

## 4. Automated smoke test

```bash
SIGILNEST_NATIVE_REPORT="$PWD/sigilnest-native-report-macos.txt" \
  bash ./scripts/test-native-macos.sh ./sigilnest
```

The extracted CI archive includes the script under `./scripts/`; the manual
commands below are equivalent if you prefer to run them yourself. For the
optional GUI check (interactive desktop session):

```bash
bash ./scripts/test-native-macos.sh --gui ./sigilnest
```

The script uses a disposable directory under the system temp dir, isolates
`HOME`/`TMPDIR`, uses a data path with spaces and Unicode, and never touches
your real Minecraft data. It prints PASS/FAIL/SKIP and the report path.

Manual equivalent:

```bash
TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/sigilnest-manual.XXXXXX")"
DATA="$TEST_ROOT/data dir with spaces/ユニコード-Δ"
"$PWD/sigilnest" version
"$PWD/sigilnest" --help
"$PWD/sigilnest" --data-dir "$DATA" self-test
"$PWD/sigilnest" --data-dir "$DATA" config init
"$PWD/sigilnest" --data-dir "$DATA" config set offline_mode true
"$PWD/sigilnest" --data-dir "$DATA" config set offline_mode false
"$PWD/sigilnest" --data-dir "$DATA" accounts add-offline NativeTester
"$PWD/sigilnest" --data-dir "$DATA" accounts select NativeTester
"$PWD/sigilnest" --data-dir "$DATA" accounts list
"$PWD/sigilnest" --data-dir "$DATA" accounts rename NativeTester NativeRenamed
"$PWD/sigilnest" --data-dir "$DATA" accounts list
"$PWD/sigilnest" --data-dir "$DATA" accounts remove NativeRenamed
```

Verify `version`, `--help`, `self-test` (`checks passed`), config persistence,
and local account lifecycle. Remove `$TEST_ROOT` after collecting diagnostics
if you do not need the disposable data.

## 5. GUI checks

```bash
./sigilnest --data-dir "$DATA" gui
```

Inspect and record:

- Window opens and is focused; custom titlebar drags/resizes; close/minimize/
  zoom behavior is usable. Check whether window controls follow macOS
  conventions or need the M4.4.3 native window work.
- Retina/HiDPI rendering: text, icons, and borders are crisp on a Retina
  display at default scaling; test a second scaling setting if available.
- Keyboard shortcuts: `Cmd+E` / `Cmd+,` / `Cmd+N` if implemented in the
  Slint key handler (verify actual behavior; do not assume Ctrl maps to Cmd),
  Escape closes dialogs/menus; clipboard paste/copy in text fields/log viewer.
- Dark/light/system themes and readability.
- Add/Rename/Remove offline account dialogs, offline-mode setting persistence,
  and offline readiness dialog.
- Java discovery (Settings/Java manager) and `process-test --java <path>`;
  only test managed Java installation online if intended, using the isolated
  data directory. Apple Silicon may need arm64 Temurin; legacy Minecraft
  versions may lack arm64 natives and require Rosetta x64 Java (do not use
  third-party natives).
- Close window; no SigilNest/Java process remains. For launches, collect
  `<data>/instances/<name>/logs/latest.log` only after redacting personal
  information.

## 6. Collect diagnostics and report

Review the smoke report (paths/tokens are redacted by the script) before
sharing. Include:

- Output of the architecture commands in step 1.
- `file`/`lipo` output, `build-info.txt`, and hash comparison result.
- Smoke report PASS/FAIL/SKIP lines and exact error output for failures.
- GUI notes: Retina scaling, theme detection, titlebar/window-control
  behavior, shortcuts, dialogs, and any crash/hang.
- Whether the artifact was accepted by macOS security policy (without
  changing Gatekeeper).

Never send refresh tokens, access tokens, keychain exports, client IDs, or
personal account/world data.

## 7. M4.4.3 distribution artifacts (DMG / ZIP)

M4.4.3 packages are ad-hoc signed development builds (no Developer ID, no
hardened runtime, no entitlements, no notarization). Gatekeeper rejection is
expected; never disable Gatekeeper/SIP or strip quarantine attributes
(`xattr -d com.apple.quarantine`). Use Apple's normal per-app flow
(right-click **Open**, or **System Settings → Privacy & Security → Open
Anyway**) or build from source.

### Download

Use the artifacts API for exact raw files (`archive: false` uploads; `gh run
download` tries to unzip and fails on raw packages). Replace `<RUN_ID>` and
`<ARTIFACT_ID>` with values from the observed run:

```bash
REPO=ValenscoA/sigilnest
RUN=<RUN_ID>
gh api "repos/$REPO/actions/runs/$RUN/artifacts" \
  --jq '.artifacts[] | [.id,.name,.size_in_bytes] | @tsv'
gh api "repos/$REPO/actions/artifacts/<ARTIFACT_ID>/zip" \
  > SigilNest-<version>-macos-<arch>.dmg
gh api "repos/$REPO/actions/artifacts/<ARTIFACT_ID>/zip" \
  > SigilNest-<version>-macos-<arch>.zip
gh api "repos/$REPO/actions/artifacts/<ARTIFACT_ID>/zip" \
  > SigilNest-<version>-macos-<arch>-SHA256SUMS.txt
```

Download the artifact matching `uname -m` (`arm64` or `x86_64`). Verify:

```bash
shasum -a 256 -c SigilNest-<version>-macos-<arch>-SHA256SUMS.txt
file SigilNest-<version>-macos-<arch>.dmg
# Extract ZIP for inspection with ditto (preserves bundle metadata):
mkdir -p test-extract && ditto -x -k SigilNest-<version>-macos-<arch>.zip test-extract
file test-extract/SigilNest.app/Contents/MacOS/sigilnest
```

The checksum file lists both `.dmg` and `.zip`; `shasum -c` fails on a missing
file if only one package was downloaded — verify the matching line manually
or download both. Do not run anything if the hash differs.

### Run the scripted bundle / DMG / ZIP checks

From a repository checkout on the Mac (use its `scripts/macos/` helpers):

```bash
ARCH="$(uname -m)"
VERSION="<version>"
scripts/macos/verify-bundle.sh test-extract/SigilNest.app \
  --arch "$ARCH" --version "$VERSION" --package-version "$VERSION" \
  --report /tmp/sigilnest-bundle-report.txt
scripts/macos/verify-signature.sh test-extract/SigilNest.app \
  --report /tmp/sigilnest-signature-report.txt
scripts/macos/test-zip-relocation.sh \
  --zip "SigilNest-$VERSION-macos-$ARCH.zip" --arch "$ARCH" \
  --version "$VERSION" --report /tmp/sigilnest-zip-report.txt
scripts/macos/verify-dmg.sh "SigilNest-$VERSION-macos-$ARCH.dmg" \
  --arch "$ARCH" --version "$VERSION" \
  --report /tmp/sigilnest-dmg-report.txt
```

`verify-bundle.sh` checks layout, `Info.plist`, icon, executable bit, thin
Mach-O arch, `otool -L` build-path absence, embedded resources, bundled
`version`/`--help`/`self-test`/`accounts status`, bundled client ID, absence
of mutable state in the bundle, and unchanged tree hash. `verify-signature.sh`
checks `codesign --verify --strict`, identifier `com.sigilnest.launcher`,
`Signature=adhoc`, `CDHash`, zero entitlements, and records `spctl` rejection
as informational. `test-zip-relocation.sh` rejects unsafe/runtime content in
the ZIP, extracts with `ditto` into a spaces/Unicode path, runs isolated CLI,
relocates the app, and verifies data persistence and bundle immutability.
`verify-dmg.sh` verifies the image, mounts read-only, checks the volume name
and `Applications → /Applications` symlink, verifies mounted and installed
copies, and detaches only its own mountpoint.

### Install / upgrade / lifecycle on the Mac (isolated script or real Finder)

Scripted (isolated temp HOME/TMPDIR and `$WORK/Applications`, never
`/Applications` or real `~/Library`; synthetic fixtures only; DMG is only
`hdiutil verify`ed read-only):

```bash
scripts/macos/test-lifecycle.sh \
  --dmg "SigilNest-$VERSION-macos-$ARCH.dmg" \
  --binary target/release/sigilnest --arch "$ARCH" --version "$VERSION" \
  --report /tmp/sigilnest-lifecycle-report.txt
```

Manual physical install (M4.4.5): open the DMG in Finder, drag
`SigilNest.app` to Applications, eject, launch from Applications. Observe the
Gatekeeper first-launch dialog without changing security settings. Replace the
app with a newer build (Finder upgrade) and confirm
`~/Library/Application Support/SigilNest` data, worlds, accounts, and Java
markers are preserved with no duplicate data directory. Move the app to the
Trash and confirm user data remains.

## 8. Scripted macOS verification (GUI, arch, Java, Keychain, visual)

These scripts are what the macOS Distribution workflow runs; run them locally
on a Mac when validating a build. They isolate HOME/TMPDIR/data/cwd, use
synthetic values, redact paths, and never touch real worlds, `/Applications`,
or production Keychain entries.

```bash
# Bounded GUI startup (background launch, liveness, panic scan, own-PID kill;
# [SKIP] only for an explicit window-server/session-unavailable environment):
mkdir -p /tmp/sigilnest-gui-data
scripts/macos/test-gui-startup.sh --app test-extract/SigilNest.app \
  --data-dir /tmp/sigilnest-gui-data --report /tmp/sigilnest-gui-report.txt

# Architecture compatibility matrix (fake JDKs, Rosetta/host detection, no network):
scripts/macos/test-arch-compat.sh --binary target/release/sigilnest \
  --arch "$ARCH" --report /tmp/sigilnest-arch-report.txt

# Headless visual regression (software snapshots; not physical Retina):
scripts/macos/test-visual.sh --out /tmp/sigilnest-visual \
  --report /tmp/sigilnest-visual-report.txt

# Native smoke on the release binary:
SIGILNEST_NATIVE_REPORT="$PWD/sigilnest-native-report-macos.txt" \
  bash ./scripts/test-native-macos.sh target/release/sigilnest

# Live Adoptium managed Java lifecycle (network; isolated temp HOME/data):
# default 21; --extended adds 17/25 (arm64) or 8/17/25 (x86_64).
scripts/macos/test-java-lifecycle.sh --binary target/release/sigilnest \
  --majors 21 --report /tmp/sigilnest-java-report.txt

# Disposable temporary Keychain roundtrip (synthetic values; restores the
# user's default Keychain/search list and deletes its temp Keychain):
scripts/macos/test-keychain.sh --app test-extract/SigilNest.app \
  --report /tmp/sigilnest-keychain-report.txt
```

Notes:

- `test-arch-compat.sh` verifies `uname -m` vs `--arch`, records
  `hw.optional.arm64` and `sysctl.proc_translated` (Rosetta is never claimed
  without `proc_translated=1`), checks the Mach-O architecture via
  `inspect-architecture.sh`, and exercises matching/mismatched Java runtimes,
  managed `[managed, needs repair]` states, offline repair refusal, and legacy
  `.glyph-java.json` markers.
- `test-java-lifecycle.sh` downloads real Temurin builds from Adoptium and
  verifies install, marker/integrity, Mach-O arch match, execution, selection,
  corruption detection, repair, and removal. Upstream arm64 Java 8 is
  unavailable and is recorded as `SKIP` if probed (arm64 available: 17/21/25;
  x86_64 available: 8/17/21/25). In hosted CI this runs only in trusted
  push/`workflow_dispatch` contexts (`macos-java` job), never on pull requests.
- `test-keychain.sh` creates a disposable Keychain
  (`$WORK/sigilnest-ci.keychain-db`), runs a synthetic Rune script through the
  packaged binary using explicit `--rune-dir "$WORK/rune" --data-dir
  "$WORK/data"` with unique service `sigilnest-ci-<nonce>`, confirms
  `accounts status` reports the bundled client ID, and confirms offline
  accounts never touch the Keychain or production services `sigilnest`/
  `glyph-launcher`. It never verifies live ad-hoc Keychain ACL prompt behavior
  (deferred to M4.4.5). Hosted CI runs it only in trusted contexts; PRs record
  a `SKIP` policy line.
- `verify-bundle.sh`, `verify-dmg.sh`, `verify-signature.sh`, and
  `test-zip-relocation.sh` are read-only on the bundle/app and safe on mounted
  or installed copies; `test-lifecycle.sh` and DMG tests clean up only their
  own temp trees and mountpoints.
- Automated/headless results are **not** physical-device verification. See
  section 9 for the M4.4.5 checklist.

## 9. Physical-device checklist (M4.4.5, unverified)

Execute on physical Macs; mark items only when actually observed. Do not
disable Gatekeeper, SIP, or Keychain security.

### Both ARM64 and Intel

- [ ] Verify DMG SHA-256 and open in Finder; drag to Applications; eject;
      double-click to launch from Applications without admin rights.
- [ ] Record the Gatekeeper first-launch dialog for the quarantined ad-hoc
      build; confirm the normal right-click Open / Privacy & Security flow
      works without disabling protections or stripping quarantine.
- [ ] Extract ZIP with Archive Utility and move the app to another folder;
      confirm user data persists and the app is unchanged.
- [ ] Finder upgrade: replace app with a newer build; user data/worlds/
      accounts/Java markers preserved; no duplicate data directories;
      `~/Library/Caches/SigilNest` behavior sane.
- [ ] File permissions and removal: app readable/executable; data stays after
      app removal; no mutable state inside bundle.
- [ ] Native window: traffic lights, resize/move/zoom, minimize, close,
      full-screen; `--native-frame` and `SIGILNEST_NATIVE_FRAME=false`.
- [ ] Shortcuts/menu: `Cmd+Q`, `Cmd+W`, `Cmd+M`, `Cmd+,`, `Cmd+N`, `Cmd+I`,
      `Cmd+E`, `Cmd+L`; text-field `Cmd+C`/`V`/`A`; Escape closes dialogs;
      record whether the native menu intercepts `Cmd+Q`; confirm `Cmd+F` is
      not advertised (no global search).
- [ ] Retina/HiDPI rendering at default and alternate scaling; light/dark/
      system theme changes; readable text/icons/dialogs at minimum size.
- [ ] Keychain: store/read/delete via real account (or synthetic test account
      where practical); expected prompt after rebuild/re-sign (ad-hoc CDHash);
      locked/denied Keychain error message sanitized; no plaintext fallback.
- [ ] Live Microsoft sign-in, refresh, logout, and legacy `glyph-launcher`
      migration; confirm bundled client ID
      `5754860b-7eec-470b-9c2f-87a49f5e1160` is reported; offline accounts
      need no Keychain. (Live sign-in is deferred to M4.4.5.)
- [ ] Java discovery via `/usr/libexec/java_home`, system JDK locations,
      `Contents/Home`, explicit `--java`, and that `/usr/bin/java` stub is
      ignored.
- [ ] Managed Java install/execute/corruption detection/repair/remove with
      real Adoptium builds in an isolated data dir; legacy `.glyph-java.json`
      recognized.
- [ ] Minecraft: modern vanilla launch/gameplay; legacy vanilla or suitable
      version; Fabric/Quilt/Forge/NeoForge install/launch where supported;
      record selected classifiers, `-XstartOnFirstThread` once on modern,
      classpath separator, and any diagnostics.
- [ ] Closing the launcher with Minecraft running leaves the Java child
      alive; note that playtime may not be recorded for that session.

### Apple Silicon (arm64)

- [ ] Native arm64 launcher + arm64 Java (17/21/25) path; confirm Adoptium
      arm64 downloads and execution.
- [ ] Java 8 managed install unavailable on arm64: verify clear error/SKIP and
      guidance; test a legacy version requiring x86_64 Rosetta instead.
- [ ] Rosetta 2 scenario: x86_64 launcher + x86_64 Java (and mismatch
      warnings for mixed pairs); confirm no third-party native substitution.
- [ ] Legacy x86_64-only Minecraft natives on arm64: verify actionable
      diagnostic and that gameplay needs matching x86_64 runtime.

### Intel (x86_64)

- [ ] Native x86_64 launcher + x86_64 Java; managed lifecycle for 8/17/21/25.
- [ ] Modern metadata with arm64-only classifiers (if encountered) reports an
      actionable diagnostic instead of substituting binaries.
- [ ] Rosetta 2 is not applicable; confirm no Rosetta misdetection/prompts.

## 10. Reporting results

Include with any report:

- Architecture output from step 1 (`uname -m`, `sysctl` values,
  `sysctl.proc_translated`), runner/OS version (`sw_vers`).
- Artifact names, byte sizes, and SHA-256; `inspect-architecture.sh` /
  `file` / `lipo` output.
- Report file summaries and exact error text for failures (do not paste raw
  paths if not redacted; review reports before sharing).
- Gatekeeper/Keychain prompt observations without weakening security; note
  what is automated/headless vs physically observed.
- For M4.4.5 physical results, state device model, chip, macOS version,
  scaling, Java version/arch, Minecraft version/loader, and whether Rosetta
  was active.

Never send refresh tokens, access tokens, Keychain exports/secrets, personal
account/world data, or unredacted home paths.
