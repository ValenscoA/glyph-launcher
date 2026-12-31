# M4.4.3 macOS integration and distribution audit

Status: **independent QA/security/lifecycle review of the working tree,
updated after hosted macOS CI (implementation complete; hosted CI verified on
macOS arm64 `30a39919` and on code-identical `3f7fa817` for x86_64; physical
Mac verification deferred to M4.4.5)**. No Critical or High findings were
identified in the reviewed scope. Two Low findings (documentation/recovery
hardening and one build-script defense-in-depth gap) and several informational
items are recorded below. The lead's post-CI disposition of follow-ups and
observed hosted results are recorded at the end of this report.

macOS remains **experimental** until physical-device testing in M4.4.5. This
report records only what was reviewed or observed locally; Linux cannot
execute Mach-O binaries, `ditto`, `hdiutil`, `codesign`, `plutil`, the Slint
macOS backend, or the macOS Keychain. Mock harnesses validated script logic,
PID handling, isolation, report writing, and cleanup only.

## Scope

Reviewed read-only, at working-tree state based on commit `5ca3958` plus peer
changes landing during the review:

- `scripts/macos/*.sh` and `scripts/macos/lib/common.sh` (all 16 scripts:
  `build-app.sh`, `build-checksums.sh`, `build-dmg.sh`, `build-zip.sh`,
  `inspect-architecture.sh`, `sign-app.sh`, `test-arch-compat.sh`,
  `test-gui-startup.sh`, `test-java-lifecycle.sh`, `test-keychain.sh`,
  `test-lifecycle.sh`, `test-visual.sh`, `test-zip-relocation.sh`,
  `verify-bundle.sh`, `verify-dmg.sh`, `verify-signature.sh`).
- `packaging/macos/Info.plist.in`.
- `.github/workflows/macos.yml` (landed during the review; also compared
  against `.github/workflows/ci.yml` conventions and `docs/CI.md`).
- `src/host.rs`, `src/gui.rs` lifecycle changes, `src/native/macos.rs`,
  `src/native/platform.rs`, `src/native/keyring.rs`, `src/native/process.rs`,
  `src/native/mod.rs`, and macOS-relevant Rune changes in `rune/java.rn`,
  `rune/launch.rn`, `rune/launch_flow.rn`, `rune/metadata.rn`, `rune/rules.rn`,
  `rune/selftest.rn`, plus `ui/main.slint` and macOS dialog changes.
- `tests/macos_arch.rs`, `tests/macos_launch.rs` (coverage inventory only; not
  executed locally).
- `docs/MACOS.md`, `docs/MACOS-PACKAGING.md`, `docs/MACOS-SIGNING.md`,
  `docs/TESTING-MACOS.md`, `docs/CI.md`, `THIRD-PARTY.md` (claims checked
  against scripts/code where reviewed).

Owned deliverables created by this audit:

- `scripts/macos/test-lifecycle.sh`
- `scripts/macos/test-gui-startup.sh`
- `docs/AUDIT-M4.4.3.md`

No other owner's file was edited. Several peer files landed while this review
was in progress (`scripts/macos/test-visual.sh`, `docs/MACOS*.md`,
`.github/workflows/macos.yml`, `tests/macos_arch.rs`); they were reviewed after
landing. The lead should re-check the tree once all workers stop.

## Method and local validation

1. **Static review** of every script for macOS `/bin/bash` 3.2 compatibility
   (no associative arrays, `mapfile`, `readarray`, `${var,,}`), unique temp
   directories, EXIT-trap cleanup, isolation of `HOME`/`TMPDIR`/data/cwd,
   symlink/permission checks, redaction/report atomicity, and argument
   validation.
2. **Static review of native/host boundaries**: embedded Rune loader by default
   and explicit `--rune-dir`/env override validation; release gating of debug
   keyring/auth hooks; child-process environment stripping; macOS bundle path
   guards for data/config/cache/temp; controlled `java_home`/candidate probe;
   otool dynamic-library classification; ad-hoc signing inputs and outputs.
3. **Workflow review** for permissions, action pinning, untrusted
   interpolation, trusted-only keychain/Java jobs, script references, artifact
   upload/download layout, checksum ordering, and download verification.
4. **Tooling checks** (Linux host, no cargo/test suite run to avoid interfering
   with peers; no source tests or Rust tests were claimed):

| Command | Result |
| --- | --- |
| `bash -n scripts/macos/test-lifecycle.sh scripts/macos/test-gui-startup.sh` | pass |
| `scripts/macos/test-lifecycle.sh --help` / `scripts/macos/test-gui-startup.sh --help` | exit 0, usage printed |
| Non-macOS invocation without `SIGILNEST_ALLOW_NON_MACOS=1` | exit 1, "requires macOS" message |
| `/tmp/sigilnest-m443/tools/bin/shellcheck -S warning scripts/macos/*.sh scripts/macos/lib/common.sh` | clean except 4 warnings listed in F-05; both new scripts clean |
| `/tmp/sigilnest-m443/tools/bin/actionlint .github/workflows/macos.yml` | exit 1 only for unknown runner labels `macos-26`/`macos-26-intel` at `.github/workflows/macos.yml:37,40,378,381,468,470` (expected per brief; hosted-run confirmation pending) |
| Lifecycle mock harness (fake `build-app.sh`/`sign-app.sh`/`verify-bundle.sh`/CLI and macOS tool shims under `/tmp`, cleaned up) | `PASS=60 FAIL=0 SKIP=0`, report atomic, no work-dir/process leftovers |
| GUI startup mock harness (fake app bundle, four executable profiles, cleaned up) | alive: `PASS=6 FAIL=0 SKIP=2` (exact PID terminated, status 0); headless: `PASS=2 FAIL=0 SKIP=3`; panic: `PASS=2 FAIL=1 SKIP=1`; silent early exit: `PASS=2 FAIL=1 SKIP=1`; `--data-dir` headless: `PASS=4 FAIL=0 SKIP=2`; missing app: `PASS=0 FAIL=1 SKIP=0`; no leftovers |
| Fixture generator unit check (`write_managed_java_fixture`) | emitted valid fake `bin/java`, `release`, and matching-SHA-256 marker JSON |

Mock-harness results validate orchestration and failure classification only;
they do not validate real `codesign`, `hdiutil`, `ditto`, `plutil`, Mach-O
execution, `security`, or Slint GUI behavior.

## Findings

No Critical or High findings were identified in the reviewed scope. Severity
scale: Critical (compromise/secret loss) > High (bypass/CI security break) >
Medium (user-visible safety/integrity defect) > Low (hardening/correctness
gap) > Info (accepted behavior/observation).

| ID | Severity | Area | Evidence (file:line) | Finding | Remediation / status |
| --- | --- | --- | --- | --- | --- |
| F-01 | Low | Documentation | `docs/MACOS-PACKAGING.md:458` | The `test-visual.sh` section still says "See the script when it has landed", but `scripts/macos/test-visual.sh` has landed and was reviewed. | Pending doc cleanup by its owner; does not affect CI. |
| F-02 | Low | Packaging hardening | `scripts/macos/build-zip.sh:166,230`; contrast `scripts/macos/build-dmg.sh:199-205` | `build-dmg.sh` invokes `inspect-architecture.sh --expected-arch` to reject wrong-architecture binaries and developer/build-path dynamic libraries; `build-zip.sh` only substitutes `--arch` into the artifact name and does not run that check itself. CI calls `verify-bundle.sh` before ZIP creation and `test-zip-relocation.sh` afterwards, which catch the issue, but a direct/manual `build-zip.sh` invocation could label a mismatched bundle. | Recommended hardening: call `inspect-architecture.sh --expected-arch "$arch"` in `build-zip.sh` as `build-dmg.sh` does. Open recommendation; not a CI security bypass. |
| F-03 | Low | Keychain test side effects | `scripts/macos/test-keychain.sh:300-358,389,650,658` | `test-keychain.sh` temporarily changes the invoking user's global default Keychain and search list to the disposable Keychain and restores them in an EXIT trap. Bash runs the EXIT trap on normal exit and SIGTERM/SIGINT (locally observed for SIGTERM), and CI restricts this script to trusted non-PR contexts (`.github/workflows/macos.yml:277-286`), but SIGKILL/host crash would leave the user's default Keychain pointing at the temporary `sigilnest-ci.keychain-db` in the work directory. Recovery requires `security default-keychain -d user -s <original>` (and search list), which is not documented. | Accepted residual risk for ephemeral CI; recommend documenting manual recovery in `docs/MACOS-PACKAGING.md`/`docs/MACOS.md` and requiring explicit local opt-in if needed. No data is read from or written to the real login Keychain. |
| F-04 | Info | Keychain test password handling | `scripts/macos/test-keychain.sh:620,630` | The random password for the disposable Keychain is passed on the `security` command line (`-p`), briefly visible in the process table. It protects only the synthetic disposable Keychain created in the temp work directory; it is never a user credential, never logged, and is validated absent from logs (`check_no_secret_in_log`). | Accepted CLI limitation; synthetic value only. |
| F-05 | Low | Static lint/hardening | `scripts/macos/test-arch-compat.sh:609`; `scripts/macos/test-keychain.sh:44,420`; `scripts/macos/verify-dmg.sh:304` | ShellCheck 0.10.0 `-S warning` reports: unused `list_output` (`test-arch-compat.sh:609`), unused `REPO_ROOT` and `LAST_OUTPUT` assignments (`test-keychain.sh:44,420`), and SC2115 for `rm -rf "$work/Applications" ...` (`verify-dmg.sh:304`). In `verify-dmg.sh`, the cleanup trap is installed only after `work` is created and the branch also checks `mount_still`, so the unquoted-empty risk is currently not reachable, but `${work:?}` would make it explicit. | Minor cleanup recommendation; no functional failure observed. |
| F-06 | Info | Release keyring-hook regression check | `scripts/macos/test-lifecycle.sh` (keyring hook phase); `src/native/keyring.rs:94-102` | To prove a release binary ignores `SIGILNEST_KEYRING_TEST_DIR`, the lifecycle script points that variable at a regular file and runs `accounts remove` for a synthetic Microsoft account. A debug build would fail with "keyring test directory is not a directory"; release ignores the hook and attempts an OS-keyring delete for service `sigilnest`/account `account:11111111111111111111111111111111`. It creates/reads no secret; absent-item deletion is not expected to prompt, and if the host keyring is unavailable the script accepts the OS-keyring diagnostic as proof the hook was ignored. | Accepted test design; synthetic UUID only. If a runner ever blocks on an unexpected keychain prompt, move this check behind a disposable-keychain context like `test-keychain.sh`. |
| F-07 | Info | Release developer overrides | `src/host.rs:416-451`; `src/native/keyring.rs:94-102`; `src/native/platform.rs:179-235` | The packaged release binary still honors explicit `--rune-dir` and `SIGILNEST_RUNE_DIR`/`GLYPH_RUNE_DIR` (and `--data-dir`/env), by design; it validates that `main.rn` exists and never searches CWD or a compile-time repo path. `test-lifecycle.sh` verifies hostile-cwd `main.rn` is ignored, explicit `--rune-dir` loads it, and an empty directory fails without executing anything. This is not a privilege boundary: anyone able to pass arguments/environment can already execute code as the user. Debug-only `SIGILNEST_KEYRING_TEST_DIR`/`GLYPH_KEYRING_TEST_DIR` remain gated by `cfg!(debug_assertions)` (`src/native/keyring.rs:94-102`). | Accepted by documented contract; keep developer overrides documented and never add automatic CWD/repo search. |
| F-08 | Info | Child environment filter | `src/native/process.rs:78-84` | `is_sensitive_env` strips all `SIGILNEST_*`/`GLYPH_*` variables except the explicit `SIGILNEST_TEST_*` prefix needed by the portable test helper; that exemption is unconditional in release builds. No production secret uses that prefix, and the lifecycle test confirms `SIGILNEST_MINECRAFT_*`, `GLYPH_*` auth/data/keyring overrides do not reach a `process-test` child. | Accepted/test-only convention; consider narrowing the exemption to the exact helper variables if release hardening is desired later. |
| F-09 | Info | Bundle launch classification | `src/host.rs:117-133`; `src/host.rs:159-195` | A macOS `.app` executable with no arguments and non-TTY stdin now launches the GUI (Finder/LaunchServices or scripted bundle launch), while explicit CLI subcommands and `--help` remain CLI. Automation invoking the bundle executable with no arguments and redirected stdin will get the GUI rather than a usage message; this is intentional for packaged GUI launch and is exercised by `test-gui-startup.sh`. | Accepted; ensure documentation states bundle no-arg launch is GUI. |
| F-10 | Info | Ad-hoc distribution trust | `scripts/macos/sign-app.sh`; `scripts/macos/verify-signature.sh`; `docs/MACOS-SIGNING.md` | Artifacts are ad-hoc signed development builds only: no Developer ID, no hardened runtime, no notarization, no entitlements, no secure timestamp; `spctl --assess` rejects them by design and is informational only. Scripts do not disable Gatekeeper/SIP, clear quarantine, or alter security settings. | Accepted M4.4.3 scope; user guidance must not tell users to bypass Gatekeeper. |
| F-11 | Resolved (Info) | Hosted runner labels / artifact layout | `.github/workflows/macos.yml`; `docs/CI.md#m443-ci-results` | Hosted runs confirmed both runner labels (`macos-26`/`macos-26-intel` ran natively; `actionlint` 1.7.7's label list is stale). `actions/download-artifact@v7.0.0` failed on `3f7fa817` for raw `archive: false` file-backed artifacts (`Unable to download and extract artifact: Artifact download failed after 5 retries`); commit `30a39919` switched the verification job to the read-only artifacts API (`actions: read`; `/artifacts/<id>/zip` returns the raw file for file-backed artifacts). After the CI restructure (`8d908c2`, `d6e823c`), `macos-verify-arm64` was observed completing on hosted macOS in run `52768006374` (commit `d6e823ca`): artifacts-API download, SHA-256 verification, ZIP extraction, `verify-bundle.sh` 45/45, `verify-signature.sh` 8 PASS / 3 INFO, `verify-dmg.sh` 13 PASS / 1 SKIP. | Fixed and verified hosted (`macos-verify-arm64`); optional Intel verify job not dispatched after the restructure. |

No finding was raised for the following reviewed controls, which were
examined and found consistent with the contract (details in the checklist):

- Bundle layout/resource discovery: fixed layout enforced by `build-app.sh`
  and `verify-bundle.sh`; only `Contents/{Info.plist,MacOS/sigilnest,
  Resources/{SigilNest.icns,LICENSE,THIRD-PARTY.md}}` (plus optional
  `_CodeSignature` after signing); no symlinks, no unexpected Mach-O, no
  mutable or secret-like filenames.
- External data paths: `src/native/platform.rs:179-235,230-318` rejects
  bundled HOME/cwd/temp fallbacks lexically and via canonicalized existing
  prefixes, and `default_data_dirs` falls back outside `.app` components.
- DMG handling: `verify-dmg.sh` mounts read-only with
  `-nobrowse -noautoopen -mountpoint` at its own temp mountpoint, validates
  volume name/root layout/Applications symlink, detaches only its own
  mountpoint in the EXIT trap, and never recursively deletes a still-mounted
  volume (`verify-dmg.sh:270-320,493-502`).
- Archive handling: `test-zip-relocation.sh` rejects absolute/traversal/extra
  entries, `.DS_Store`/AppleDouble junk inside the bundle, and runtime/secret
  content; extracts with `ditto` into spaces/Unicode paths; verifies bundle
  hash invariant across relocation.
- Checksums: `build-checksums.sh` sorts entries, verifies both artifacts exist
  and are non-symlinks, writes atomically, and is ordered last in the workflow
  before upload; the artifact-verification job re-checks the downloaded
  checksum file against the downloaded DMG/ZIP.
- Credential/secret boundaries: no real accounts or secrets in scripts or CI;
  `accounts.json` owner-only (`0600`) and checked free of token fields in the
  lifecycle script; `test-keychain.sh` dumps/verifies no production service
  entries and checks synthetic secrets never appear in logs/reports; reports
  sanitize work/repo/home paths.

## Checklist

Status legend: **Reviewed** = static inspection/line-level review; **Mock** =
validated with a local Linux mock harness; **Pending CI** = requires hosted
macOS run; **Pending physical** = requires a physical Mac (M4.4.5).

| Area | Status | Notes |
| --- | --- | --- |
| Bundle resource discovery | Reviewed + Mock + Native CI verified | `src/host.rs` embedded `EmbeddedRuneLoader` default, `--rune-dir` validation, no CWD/repo search; hostile-cwd checks in `test-lifecycle.sh` mock passed; `verify-bundle.sh` fixed layout/plist/icon/executable/resource checks reviewed. Hosted macOS CI: 45 PASS / 0 FAIL unsigned and signed on both architectures (`30a39919` arm64; `3f7fa817` x86_64). |
| App directory isolation | Reviewed | `src/native/platform.rs` macOS bundle-path guards for HOME/cwd/temp/Application Support/Caches; fallback to temp/`/tmp` outside `.app`; lifecycle and GUI scripts isolate HOME/TMPDIR/Applications under `$WORK`; no `/Applications` writes. |
| Relocation | Reviewed + Native CI verified | `test-zip-relocation.sh` moves bundle into nested spaces/Unicode path and checks data/bundle hash (hosted: 24 PASS / 0 FAIL / 1 SKIP on both arch); `verify-dmg.sh` copies to isolated Applications-like dir and diffs installed copy (13 PASS / 1 SKIP); `test-lifecycle.sh` reinstalls/upgrades/removes only `$WORK/Applications` (60 PASS / 0 FAIL). |
| Permissions | Reviewed + Mock | Bundle executable `0755`, resources `0644`, dirs `0755` in `build-app.sh`; `verify-bundle.sh` checks executable bit; `accounts.json` mode `0600` enforced by `save_store` and asserted in lifecycle script (mock passed); app copies via `ditto`; keychain file mode handled by `security`. |
| Symlinks | Reviewed | `verify-bundle.sh` rejects any symlink inside bundle; `build-app.sh`/`build-zip.sh` reject symlink inputs; `test-zip-relocation.sh` rejects symlinked entries; `verify-dmg.sh` requires root `Applications` symlink target exactly `/Applications` and root app to be a non-symlink directory; managed Java discovery rejects symlinked runtime roots (`rune/java.rn`). |
| Archive integrity | Reviewed + Native CI verified | `build-zip.sh` (`ditto -c -k --keepParent --sequesterRsrc`, rejects `.DS_Store`/AppleDouble, atomic failure cleanup); `test-zip-relocation.sh` (`unzip -Z1`/`-t`, entry checks); `verify-dmg.sh` (`hdiutil verify`, read-only mount); `test-lifecycle.sh` `hdiutil verify` of `--dmg`; checksums verified by `shasum -a 256 -c` (also independently by the lead on downloaded artifacts). Real macOS tools executed green on both architectures in hosted CI; the workflow's downstream `macos-verify-*` job was not observed completing (see F-11). |
| DMG mounting / temp cleanup | Reviewed | Own mountpoint under `$work`, read-only/nobrowse/noautoopen, detach in EXIT trap (`verify-dmg.sh:270-320`), mountpoint removal verified; uncleaned mount left only when still attached and reported as FAIL; scripts remove only their `$WORK` dirs (F-05 SC2115 hardening note). |
| Credential isolation / secret handling | Reviewed + Mock | Release gates on debug keyring/auth hooks (`src/native/keyring.rs:94-102`, `rune/auth.rn` `is_debug_build`); child env strips `SIGILNEST_*`/`GLYPH_*` (`src/native/process.rs:63-85`; lifecycle mock process-test passed with zero sensitive lines and no canary persistence); `accounts.json` 0600/no token fields; no temp `*.secret`/key files left in mock `$WORK`; reports sanitize paths and cap output; no raw `$HOME` in reviewed output paths. |
| Native library trust | Reviewed + Native CI verified | `verify-bundle.sh` and `inspect-architecture.sh` reject `/Users/*`, temp/build/repo/target/homebrew/non-system dylibs and require thin requested arch; `build-dmg.sh` invokes inspection; `build-zip.sh` gap recorded as F-02; ad-hoc signature/no hardened runtime documented. Real `otool`/`lipo` executed green in hosted CI (arm64 and x86_64). |
| Signing | Reviewed + Native CI verified | `sign-app.sh` validates plist identity/executable, rejects unexpected nested Mach-O unless explicitly allowed, signs inside-out, no `--deep`/hardened runtime/entitlements/timestamp; `verify-signature.sh` strict verify bundle/executable/nested, Identifier/Signature=adhoc/CDHash, no entitlements, informational `spctl`; workflow order unsigned verify -> sign -> signature verify -> signed verify matches contract. Hosted: 8 PASS / 0 FAIL / 3 INFO (`Signature=adhoc`, `spctl=rejected` informational) on both arch. |
| Upgrade behavior | Reviewed + Mock + Native CI verified | `test-lifecycle.sh` builds old bundle with `--version old` from same binary, installs it, creates config/accounts/world/Java marker fixtures under old bundle, replaces with new signed bundle, verifies preserved data, legacy `.glyph-java.json` and current `.sigilnest-java.json` recognition via `java`, new plutil version, single Application Support dir; old bundle verified with `--version <numeric old>` without `--package-version`. Mock passed 60/0/0; hosted macOS CI also 60 PASS / 0 FAIL / 0 SKIP on both architectures. |
| CI workflow safety | Reviewed + Native CI verified | `contents: read` plus read-only `actions: read` (macOS artifacts-API download), no secrets, pinned action SHAs (`checkout`, `rust-toolchain`, `rust-cache`, `upload-artifact`; `download-artifact` removed after failing on raw file-backed artifacts), no `pull_request_target`, no untrusted interpolation (only matrix/runner/github/inputs values), `fail-fast: false`, cache `save-if` main only, live Adoptium Java and disposable-Keychain steps restricted to non-PR events, checksums generated last, verification re-downloads artifacts. Runner labels confirmed natively hosted; download layout confirmed flat via artifact API; fixed `macos-verify-*` job not observed completing (F-11). |
| Artifact contents | Reviewed + Mock | Fixed bundle layout only; no runtime/secret content; `SIGILNEST_PACKAGE_VERSION`/Info.plist version consistency verified in workflow and scripts; ZIP contains `SigilNest.app` + sequestered AppleDouble; DMG root contains app + `Applications -> /Applications`; `SHA256SUMS.txt` sorted lines for `.dmg`/`.zip`. |
| User-data preservation | Reviewed + Mock | Upgrade/reinstall/removal scenarios compare config/accounts/world/instance hashes and unrelated sentinels under `$WORK` and `$HOME/Documents`; removal deletes only `$WORK/Applications/SigilNest.app`; reinstall reuses data; isolated `HOME`/`TMPDIR`/`cwd`; no real user data touched. Mock passed. |
| GUI startup probe | Reviewed + Mock | `test-gui-startup.sh` launches only `$APP/Contents/MacOS/sigilnest` via bundle GUI path with stdin `/dev/null`, isolated HOME/TMPDIR/cwd, bounded 10s liveness check, exact PID command match, panic/error scan, explicit headless environment `[SKIP]` only, best-effort `lsappinfo`, SIGTERM then SIGKILL on exact PID, `wait` exit verification, bundle hash invariant, no AppleScript/privacy changes. Mock scenarios passed as recorded above. |
| Visual QA script | Reviewed | `scripts/macos/test-visual.sh` landed during review; bash 3.2 syntax and shellcheck clean; requires output outside repo, runs headless `visual-tests` harness, validates PNG magic/IHDR/dimensions and manifest drift, writes sanitized report; not executed locally (would invoke cargo; hosted CI pending). |
| Test script self-safety | Reviewed + Mock | All scripts reviewed for argument validation, `--report` atomic writes, cleanup traps, non-zero exit on failure, redaction, and no `/Applications`/real-HOME mutation. `test-lifecycle.sh` and `test-gui-startup.sh` shellcheck clean; mock harness confirmed report/cleanup behavior. |

## Lifecycle test design and results

### `scripts/macos/test-lifecycle.sh`

Runs entirely inside a unique `mktemp -d` `$WORK` with isolated `HOME`,
`TMPDIR`, neutral `cwd`, an Applications-like directory at
`$WORK/Applications/SigilNest.app` (never `/Applications`), and an EXIT trap
that removes only `$WORK`. It validates the supplied DMG read-only with
`hdiutil verify` and never mounts or modifies it.

1. **Clean install**: `build-app.sh --binary --arch --version` ->
   `sign-app.sh` -> `ditto` copy into `$WORK/Applications` -> verifies tree
   hash match -> `verify-bundle.sh --arch --version --package-version` ->
   `version`, `self-test`, `accounts status` (exact bundled client ID/source),
   `config init`, `accounts add-offline LifecycleTester` (checks `0600` and no
   token fields), `instances` fixture, synthetic world/sentinels, no mutable
   state inside bundle, bundle tree hash unchanged.
2. **Upgrade**: builds an old bundle from the same binary with
   `--version "$old_version"` (default `0.0.9-ci.1`), signs it, verifies it
   with `verify-bundle.sh --version <old numeric>` and **without**
   `--package-version` (the embedded binary version remains the new version),
   installs it, checks old plist metadata, removes/recreates synthetic
   config/accounts/instance/world under the old bundle, adds synthetic managed
   Java fixtures (`java/21/.sigilnest-java.json` current,
   `java/17/.glyph-java.json` legacy, hashes derived from generated fixture
   files), replaces it with the new signed bundle, and verifies plist version,
   accounts/config/world/instance preservation, healthy `[managed]` lines for
   both Java markers via `java`, single Application Support directory, and
   unchanged bundle hash.
3. **Reinstall same version**: reinstalls new signed bundle, reruns
   `verify-bundle.sh`, rechecks account/config/world preservation and single
   data directory, and bundle hash.
4. **Removal**: removes only `$WORK/Applications/SigilNest.app`; verifies data
   and unrelated sentinels remain intact; reinstalls and verifies `accounts
   list`, `instances`, Java markers, single data location, and preserved world.
5. **Security regressions** via the installed packaged binary:
   hostile cwd with `main.rn` must not be loaded for `version`/`self-test`;
   explicit `--rune-dir` loads it; empty `--rune-dir` is rejected without
   execution; `process-test` with injected `SIGILNEST_MINECRAFT_*`/`GLYPH_*`
   canaries demonstrates child environment stripping with no canary
   persistence; `SIGILNEST_KEYRING_TEST_DIR`/`GLYPH_KEYRING_TEST_DIR` pointed
   at a non-directory file must not trigger the debug backend error; WORK is
   scanned for secret-like filenames and canary values; final bundle tree hash
   and `codesign --verify --strict` remain valid.

**Observed (Linux mock):** `PASS=60 FAIL=0 SKIP=0`, report atomically written,
no work leftovers. **Unverified on real macOS:** all real tool interactions
(`build-app`, `codesign`, `ditto`, `hdiutil`, `plutil`, embedded Rune binary
execution, managed Java marker probing, OS-keyring diagnostic). Hosted CI will
produce the first real result.

### `scripts/macos/test-gui-startup.sh`

Validates bundle structure/`plutil` identity, hashes the bundle tree, chooses
the supplied `--data-dir` (created if absent, rejected if inside the app
bundle) or an isolated default under `$WORK/home`, then launches
`$APP/Contents/MacOS/sigilnest` with stdin `/dev/null`, isolated
`HOME`/`TMPDIR`, stripped launcher env vars, and no CLI subcommand (host
`is_bundle_gui_launch` path). It waits up to 10 seconds checking the exact PID's
liveness with `ps -p <pid> -o stat=`, requires the PID's command line to match
the bundled executable, scans the captured log for panic/fatal/`error:` output,
optionally checks `lsappinfo` (never required; `lsappinfo` missing/unmatched is
`[SKIP]` with the exact limitation), and terminates only that PID with
bounded SIGTERM then SIGKILL and `wait` status verification. Explicit
headless window-server/display/NSApplication failure text maps an early exit
to `[SKIP]` with the captured message; any other early exit, panic, or error
is `[FAIL]`. The bundle hash is rechecked afterwards.

**Observed (Linux mock):** alive GUI process -> exact PID alive, command match,
clean log, `lsappinfo` unavailable SKIP, SIGTERM clean exit status 0, bundle
unchanged (`PASS=6 FAIL=0 SKIP=2`); headless explicit message -> `[SKIP]`
(`PASS=2 FAIL=0 SKIP=3`; with `--data-dir`: `PASS=4 FAIL=0 SKIP=2`); panic
message -> `[FAIL]`; silent early exit -> `[FAIL]`; missing app -> `[FAIL]`;
no leftover processes or work dirs. **Unverified on real macOS:** actual
Slint/winit startup, real `lsappinfo` registration output, and real
headless-runner behavior (if the runner lacks WindowServer, expect the
documented SKIP only when explicit environment text is emitted).

## Unverified locally (resolved by hosted CI where noted) / physical device

Update after the hosted runs: items marked **resolved** below were confirmed
by hosted macOS CI — arm64 on `d6e823ca` (run `52768006374`, post-restructure
routine run) and historically on `30a39919` (run `52758822967`); x86_64
historically on code-identical `3f7fa817` (run `52746004085`). Intel jobs are
now optional behind `workflow_dispatch` `include_intel=true`. See "Observed
hosted results relevant to audit items" below. Remaining items are
physical-device checks deferred to M4.4.5 or explicitly not executed
(`--extended` Java majors, optional Intel verify dispatch).

- **Resolved** — Hosted macOS arm64 and x86_64 builds/tests: `cargo fmt`,
  Clippy, Rust/CLI tests (including `tests/macos_arch.rs`,
  `tests/macos_launch.rs`), Rune self-tests, headless visual
  harness/`test-visual.sh`, and native smoke (143 tests, 296 Rune checks,
  53 visual PASS on both arch).
- **Resolved** — Real execution of all bundle/packaging scripts:
  `build-app.sh`, `verify-bundle.sh`, `sign-app.sh`, `verify-signature.sh`,
  `build-zip.sh`, `build-dmg.sh`, `test-zip-relocation.sh`, `verify-dmg.sh`,
  `test-lifecycle.sh`, `test-gui-startup.sh`, `test-arch-compat.sh`,
  `build-checksums.sh`, `inspect-architecture.sh` with real Mach-O/plist/
  codesign/ditto/hdiutil/otool/lipo (all green on both arch; see pass counts
  in "Observed hosted results").
- **Resolved (default major only)** — Trusted-context `macos-java` live
  Adoptium lifecycle (Java 21 default on both arch, plus both Java jobs on
  `30a39919`) and `test-keychain.sh` disposable Keychain roundtrip/restore
  (42 PASS / 0 FAIL on both arch). Not executed: `--extended` majors
  8/17/21/25 on x86_64 and 17/21/25 on arm64.
- **Resolved** — `macos-verify-artifacts` download/verify job: after the
  failure on `3f7fa817` at `actions/download-artifact` for raw file-backed
  artifacts, `30a39919` switched to the artifacts-API download. The
  restructured `macos-verify-arm64` job completed hosted on `d6e823ca` (run
  `52768006374`) with artifacts-API download, SHA-256 verification, ZIP
  extraction, `verify-bundle.sh` (45/45), `verify-signature.sh` (8 PASS /
  3 INFO), and `verify-dmg.sh` (13 PASS / 1 SKIP). The optional Intel
  `macos-verify-x86_64` job was not dispatched after the restructure (it
  shares the same verified steps).
- **Resolved** — Availability of hosted runner labels `macos-26` and
  `macos-26-intel`, and actual runner architecture/sysctl/Rosetta reporting
  (both runners ran natively; Rosetta execution remained `[SKIP]` on native
  hosts).
- **Deferred to M4.4.5** — Real Microsoft authentication, custom client-ID
  precedence, Keychain ACL prompts, real offline launch, and actual Minecraft
  gameplay.
- **Deferred to M4.4.5** — Physical-device UI/rendering: Finder/LaunchServices
  startup, window server,
  Retina/HiDPI, native fonts, native menus/shortcut behavior, accessibility
  (VoiceOver/focus), Gatekeeper user experience, Disk Utility/Finder install,
  and physical Keystore ACL behavior.
- Real GUI worker/process shutdown behavior on Cmd+Q/Cmd+W/window close while a
  launch or background worker is active.

## Residual risks and limitations

- **Ad-hoc development artifacts only.** No Developer ID chain, hardened
  runtime, notarization/stapling, entitlements, or Gatekeeper trust. Users must
  not be instructed to disable Gatekeeper/SIP or strip quarantine attributes.
- **Experimental macOS claim.** Physical Mac behavior is unverified until
  M4.4.5; hosted CI will verify automation only on ephemeral runners.
- **Keychain global preference risk.** `test-keychain.sh` temporarily changes
  the user's default Keychain/search list; EXIT-trap restoration covers normal
  exit and catchable termination, but SIGKILL/host crash can leave it pointing
  at the temporary Keychain. Recovery command should be documented (F-03).
- **Keyring hook regression check touches OS keyring delete.** A synthetic,
  nonexistent service/account entry is targeted; no secret is created/read.
  If a host keyring blocks on a prompt, this check may need to run inside a
  disposable-keychain context like `test-keychain.sh` (F-06).
- **Developer overrides remain in release.** Explicit `--rune-dir`/env
  override loads local Rune scripts by documented design; it is a
  code-execution capability for the invoking user, not a privilege escalation,
  but should remain clearly documented as development-only and never become
  automatic.
- **Child env prefix exemption.** `SIGILNEST_TEST_*` variables pass to child
  processes by design for the portable test helper (F-08); no production
  secret uses this prefix.
- **Build-script asymmetry.** `build-zip.sh` lacks the direct
  `inspect-architecture.sh` gate that `build-dmg.sh` has (F-02); CI ordering
  mitigates it.
- **Rosetta/Intel coverage.** Rosetta and Intel semantics are covered by
  fixtures and `test-arch-compat.sh` logic, not by physical Intel hardware or
  Rosetta runtime; ARM64 legacy Minecraft native libraries remain a
  compatibility risk noted in prior milestones.
- **GUI lifecycle edge cases.** GUI startup probe observes process liveness and
  logs only; it does not assert that a visible NSWindow exists (best-effort
  `lsappinfo`, physical UI deferred). Cmd+Q/Cmd+W both close the Slint window;
  worker/child shutdown while busy is not physically verified.
- **Headless visual QA.** Headless software captures cannot prove Retina
  rendering, native macOS fonts, or native window chrome; `test-visual.sh`
  ran green in hosted CI (53 PASS) on both architectures, but the rendered
  images remain headless software-rendered.
- **Network-dependent tests.** `test-java-lifecycle.sh` depends on live
  Adoptium metadata/downloads in trusted contexts; failures/SKIPs on arm64
  Java 8 are expected as documented.

## Physical M4.4.5 checklist (do not mark verified from CI alone)

Run on at least one Apple Silicon Mac (arm64) and one Intel Mac (x86_64), with
a clean user account and no Gatekeeper/SIP/security-setting changes:

- [ ] Build/verify/sign/report scripts run end-to-end on the physical Mac;
  `verify-bundle.sh` unsigned and signed pass; `verify-signature.sh` reports
  `Identifier=com.sigilnest.launcher`, `Signature=adhoc`, no entitlements, and
  `spctl` rejection as informational only.
- [ ] DMG opens via Finder, shows `SigilNest` and `Applications`; drag-install
  works into `/Applications`; ZIP extraction preserves executable/signature;
  relocation to a path with spaces/Unicode works; no Gatekeeper/SIP bypass is
  suggested or required.
- [ ] Launch from Finder/LaunchServices (no Terminal): window appears,
  title/icon/bundle name correct, Dock/App Switcher identity
  `com.sigilnest.launcher`; no console window; no crash on startup.
- [ ] Window lifecycle and shortcuts on physical Mac: Cmd+Q, Cmd+W, Cmd+M,
  Cmd+, and red close button behave as documented; no orphaned launcher/worker
  processes; closing during an active worker/launch does not hang or corrupt
  user data.
- [ ] Ring/Retina/HiDPI rendering, native macOS fonts, light/dark themes,
  dialogs, accessibility (keyboard focus order, VoiceOver labels, reduced
  motion), and visual captures compared against expected layouts.
- [ ] Install/upgrade over an older version: synthetic or real user data
  (`config.toml`, `accounts.json`, instances/worlds, managed Java runtimes
  including legacy `.glyph-java.json`) is preserved; no duplicate
  `~/Library/Application Support/SigilNest`/`Glyph` directories; plist/version
  and bundle identity update; app remains signed/valid.
- [ ] Removal/drag-to-trash behavior: removing only the app preserves user
  data; reinstall reuses accounts/instances/worlds; no unintended deletion of
  unrelated user files.
- [ ] Managed Java on macOS: Adoptium JDK downloads/verifies (arm64 native and
  x86_64; Rosetta x86_64 launcher + x86_64 JDK on Apple Silicon), executes,
  is detected healthy under `Contents/Home/bin/java`, legacy marker accepted,
  corruption detection/repair works, architecture mismatch reported as
  needs-repair (especially x86_64-under-Rosetta vs arm64 JDK).
- [ ] Keychain/auth: real Microsoft sign-in/logout (owner-controlled), token
  storage in the actual login Keychain, ACL prompts after rebuild/update
  understood, no tokens in `accounts.json`/logs/config; disposable Keychain
  test restores the user's default Keychain and deletes its temp keychain.
- [ ] Actual Minecraft gameplay on device (offline/online as applicable):
  instances launch, worlds load/save, performance acceptable on Apple Silicon
  and Intel; ARM64 legacy Minecraft native-library limitations are surfaced
  honestly; no third-party native substitution claimed.
- [ ] No leftover temp keychains, mounted DMGs, temp directories, or helper
  processes; reports contain no raw `$HOME` or secrets.

## Lead follow-ups after hosted CI (resolved after the hosted run)

1. **Done:** the `M4.4.3-CI-RESULTS` placeholders were replaced with observed
   run IDs, per-job outcomes, artifact IDs, byte sizes and SHA-256 values in
   `docs/CI.md`, `docs/MACOS.md`, `docs/MACOS-PACKAGING.md`,
   `docs/CROSS_PLATFORM.md`, `README.md`, `ROADMAP.md` and `AGENTS.md`.
2. **Done (with finding):** `macos-26` / `macos-26-intel` runners were
   available and ran natively. `actions/download-artifact@v7.0.0` failed on
   hosted runners for `archive: false` raw file-backed artifacts
   (`Unable to download and extract artifact: Artifact download failed after
   5 retries`); commit `30a39919` downloads them through the read-only
   artifacts API (`actions: read`; `/artifacts/<id>/zip` returns the raw file
   for file-backed artifacts). After the CI restructure (`8d908c2`,
   `d6e823c`), `macos-verify-arm64` completed hosted on `d6e823ca` (run
   `52768006374`) with the artifacts-API download and strict checksum,
   bundle, signature, and DMG verification; the optional Intel verify job was
   not dispatched. The historical Intel packaging leg was cancelled on
   `30a39919` per owner instruction ("skip the Intel macOS job"), and both
   pre-restructure artifact sets were downloaded and checksum/bundle-verified
   independently.
3. **Done:** stale "when it has landed" wording was removed in the final
   documentation update; the Keychain `test-keychain.sh` native Keyring
   phases now keep the real `HOME` (a synthetic `HOME` produced
   `errSecNoDefaultKeychain`); docs/AUTHENTICATION.md records the disposable
   Keychain behavior.
4. **Done:** ShellCheck warnings in `scripts/macos/*.sh` were cleaned (zero
   warnings at `-S warning`). `build-zip.sh` defense-in-depth architecture
   check (`F-02`) was reviewed as already mitigated by the pipeline order and
   left as documented, non-blocking.
5. **Partially done:** hosted CI results were reconciled into this report;
   a second independent audit pass on physical macOS behavior remains
   deferred to M4.4.5 (no physical device was available in this milestone).

### Observed hosted results relevant to audit items

- macOS arm64 post-restructure routine run `52768006374` (commit `d6e823ca`):
  `macos-arm64-distribution` (38 steps), `macos-java-arm64` (Java 21), and
  `macos-verify-arm64` (artifacts-API download, SHA-256, ZIP extraction,
  `verify-bundle.sh` 45/45, `verify-signature.sh` 8 PASS / 3 INFO,
  `verify-dmg.sh` 13 PASS / 1 SKIP) all success; all optional Intel jobs
  skipped. Baseline CI run `52768006290` (6/6 required jobs, optional Intel
  `macos-x86_64` skipped) and Windows Distribution run `52768006288` (4/4)
  success.
- macOS arm64 (run `52758822967`, commit `30a39919`) and macOS x86_64 (run
  `52746004085`, commit `3f7fa817`, identical code/scripts): 143 tests
  (80 unit, 20 authentication, 30 CLI, 10 `macos_arch`, 3 `macos_launch`),
  296 Rune self-test checks, bundle verify 45/45 unsigned and signed,
  signature verify 8 PASS / 3 INFO (`Signature=adhoc`, informational
  `spctl=rejected`, no entitlements), ZIP relocation 24 PASS / 1 SKIP, DMG
  13 PASS / 1 SKIP, lifecycle 60 PASS / 0 FAIL, bounded GUI startup 9 PASS /
  0 FAIL, arch-compat 18 PASS / 2 SKIP, disposable Keychain 42 PASS / 0 FAIL,
  native smoke 28 PASS / 1 SKIP, visual regression 53 PASS / 0 FAIL.
- Independently downloaded artifacts matched API sizes and SHA-256SUMS; ZIPs
  extracted to complete `SigilNest.app` bundles (Mach-O arm64 / x86_64,
  `0755`, Info.plist `com.sigilnest.launcher`/`0.1.0`/`LSMinimumSystemVersion
  11.0`, icon, LICENSE, THIRD-PARTY.md, `_CodeSignature`) with no user data
  or secrets. Exact artifact IDs/sizes/hashes are in
  `docs/CI.md#m443-ci-results`.
- Intel `macos-x86_64-distribution` was cancelled/skipped on `30a39919` per
  owner instruction; that motivated the CI restructure making Intel optional
  while Apple Silicon verification is independent. Historical Intel
  verification on `52746004085`/`3f7fa817` remains recorded. Physical
  Retina/window/menu/Gatekeeper/Keychain ACL/live sign-in/real
  Adoptium/Minecraft-gameplay/Rosetta checks remain deferred to M4.4.5.
