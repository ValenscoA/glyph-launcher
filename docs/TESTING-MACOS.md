# Manual native testing: macOS

These steps verify an unsigned CI development artifact on a physical MacBook
without touching normal Minecraft worlds, accounts, or application data. No
administrator rights are needed. Do not disable Gatekeeper, SIP, or system
security settings.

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

**Unsigned development build limitations:** CI artifacts are not code-signed
or notarized, so macOS may warn or quarantine them. Do not disable Gatekeeper
or remove system security protections. If macOS refuses the unsigned CI
binary, build locally from source with Xcode command-line tools and Rust
(`cargo build --locked --release`) or wait for the signed `.app`/DMG milestone
(M4.4.3). Only run a CI artifact after you have verified its SHA-256 and your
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
