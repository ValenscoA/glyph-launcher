# Continuous integration and CI development artifacts

## Workflow overview

`.github/workflows/ci.yml` is the seven-job cross-platform baseline workflow
introduced in M4.4.1 and preserved by M4.4.2 and M4.4.3.
`.github/workflows/windows.yml` is the dedicated M4.4.2 Windows Distribution
workflow for x86_64/ARM64 installer/portable packaging and native Windows
validation. `.github/workflows/macos.yml` is the dedicated M4.4.3 macOS
Distribution workflow for arm64/x86_64 application bundle/DMG/ZIP packaging
(ad-hoc signed), lifecycle/Java/Keychain/arch/GUI/visual verification, and
independent artifact verification. `.github/workflows/linux.yml` is the
dedicated M4.4.4 Linux Distribution workflow (native x86_64/aarch64 package
builds, rootfs-isolated Flatpak, and independent artifact verification), and
`.github/workflows/release.yml` is the opt-in `workflow_dispatch` dry-run
release preparation workflow (no publishing). All are
validation/build/development-artifact CI only; none creates releases, tags,
certificates, signing assets, or publishes to a store.

M2.1 adds a release-default authentication verification step to every platform
job: the release binary runs `accounts status` in a fresh temporary data
directory with client-ID/debug-hook environment variables cleared and must
print the bundled official application ID (`5754860b-7eec-470b-9c2f-87a49f5e1160`)
and source `bundled`. It uses no network, secrets, login, or keyring access.
`tests/authentication.rs` runs cross-platform through `cargo test --locked` on
all six platform jobs; the MSRV job compiles it with
`cargo check --locked --all-targets` (compile-only).

## Windows Distribution workflow (M4.4.2)

`.github/workflows/windows.yml` triggers on `push` to `main`, `pull_request`
targeting `main`, and `workflow_dispatch` (optional `extended_java` input).
Permissions are `contents: read`; all actions are pinned to immutable commit
SHAs; concurrency cancels superseded Windows runs for the same ref.

Jobs:

| Job | Runner | Purpose |
| --- | --- | --- |
| `windows-x86_64-distribution` | `windows-2025` | Full x86_64 distribution validation, Inno Setup 7.1.1 installer/portable ZIP/checksums, portable/installer lifecycle, native smoke/GUI probe, artifact upload |
| `windows-arm64-distribution` | `windows-11-arm` | Same native validation/package lifecycle for ARM64 payloads |
| `windows-java-x86_64` | `windows-2025` | Trusted-context live Adoptium Temurin install/execute/repair/remove (`extended_java` adds 8/17/25) |
| `windows-java-arm64` | `windows-11-arm` | Trusted-context live Adoptium Temurin 21 install/execute/repair/remove (extended adds 17/25) |

Distribution jobs run formatting, Clippy `--all-targets -- -D warnings`,
`cargo test --locked`, Rune self-tests, headless/software Slint visual GUI
tests, native Windows Credential Manager roundtrip, pinned Inno Setup
download with SHA-256 and Authenticode signer verification, old/new
CI-version release builds with `SIGILNEST_PACKAGE_VERSION`, PE
machine/subsystem/icon/manifest/VERSIONINFO verification, native Windows
smoke, packaging, portable lifecycle, installer lifecycle, and an
environment-aware native GUI window startup/close probe. Each distribution
job uploads installer, portable ZIP, and checksum artifacts plus diagnostic
reports; all are unsigned 14-day development artifacts.

Triggers:

- `pull_request` targeting `main`.
- `push` to `main`.
- `workflow_dispatch` manual runs.

Concurrency (`ci-<workflow>-<PR number or ref>`, cancel-in-progress) cancels
superseded runs for the same PR/branch. Documentation-only changes are not
filtered out: keeping the workflow triggers predictable avoids skipped
required checks. The full matrix is still expected to be reviewed when editing
docs; Cargo caching and `fail-fast: false` keep platform results visible.

## macOS Distribution workflow (M4.4.3)

> **Post-acceptance restructure (commits `8d908c2`, `d6e823c`; verified).** Routine runs target Apple Silicon only: `macos-arm64-distribution`, trusted-only `macos-java-arm64`, and `macos-verify-arm64` (needs only `macos-package`). Intel (`macos-x86_64-distribution`, `macos-java-x86_64`, `macos-verify-x86_64`) runs only on `workflow_dispatch` with `include_intel=true` (default `false`) and never blocks Apple Silicon jobs. Baseline `ci.yml` routine matrix is six jobs (`msrv-1.95`, Linux x86_64/ARM64, Windows x86_64/ARM64, macOS aarch64) plus an optional Intel `macos-x86_64` job via `include_intel`; `windows.yml` (4 jobs) is unchanged. All Linux/Windows gates and macOS checksum/bundle/signature/DMG checks are preserved. The restructured routine runs on `d6e823ca` completed green: `macOS Distribution` `52768006374` (`macos-arm64-distribution`, `macos-java-arm64`, `macos-verify-arm64` success; all optional Intel jobs skipped), `CI` `52768006290` (all six required jobs success; `macos-x86_64` skipped), and `Windows Distribution` `52768006288` (4/4 success). Historical Intel verification is preserved below as historical. See [M4.4.3 CI results](#m443-ci-results).

`.github/workflows/macos.yml` triggers on `push` to `main`, `pull_request`
targeting `main`, and `workflow_dispatch` with an optional boolean
`extended_java` input (default `false`; extends live Adoptium Java testing to
8/17/21/25 subject to architecture availability — arm64 Java 8 is absent
upstream and recorded as `SKIP` if probed). Permissions are `contents: read`
plus read-only `actions: read` (the downstream verification job lists and
downloads the run's file-backed artifacts through the read-only artifacts
API); all actions are pinned to immutable SHAs (checkout v7.0.1,
rust-toolchain v1, rust-cache v2.9.3, upload-artifact v7.0.2); no secrets,
signing certificates, `pull_request_target`, paid larger runners, or
self-hosted runners are used. Concurrency cancels superseded macOS runs for
the same ref. `MACOSX_DEPLOYMENT_TARGET=11.0` is set at workflow level.

Jobs:

| Job | Runner(s) | Timeout | Purpose |
| --- | --- | --- | --- |
| `macos-package` (`macos-<arch>-distribution`) | `macos-26` (arm64), `macos-26-intel` (x86_64) | 120 min | Full quality gates, release build, bundle build/verify/sign/verify, ZIP/DMG, relocation/DMG/lifecycle/GUI-startup/arch tests, checksums, native smoke, trusted Keychain test, artifact upload |
| `macos-java` (`macos-java-<arch>`) | `macos-26`, `macos-26-intel` | 90 min | Trusted-context (`github.event_name != 'pull_request'`) live Adoptium Java install/execute/corruption/repair/remove through the release binary |
| `macos-verify-artifacts` (`macos-verify-<arch>`) | `macos-26`, `macos-26-intel` | 30 min | Independent download and verification of uploaded raw artifacts (`needs: macos-package`) |

`macos-package` runs runner arch diagnostics (`sw_vers`, `uname -m`,
`hw.optional.arm64`, `sysctl.proc_translated`, assert host arch matches
matrix), Rust 1.101.0 (`rustfmt`, `clippy`), cache key
`macos-distribution-<arch>-<target>`, `cargo fmt --check`, Clippy
`--locked --all-targets -- -D warnings`, `cargo test --locked`, Rune
self-tests, headless visual-tests smoke + `test-visual.sh`, release build,
release-default `accounts status` check (bundled client ID, no token output),
version derivation (`cargo metadata` and binary match), `build-app.sh`,
unsigned `verify-bundle.sh`, `sign-app.sh` (ad-hoc), `verify-signature.sh`,
signed `verify-bundle.sh`, `build-zip.sh`, `build-dmg.sh`,
`test-zip-relocation.sh`, `verify-dmg.sh`, `test-lifecycle.sh`,
`test-gui-startup.sh`, `test-arch-compat.sh`, `build-checksums.sh`, native
smoke (`scripts/test-native-macos.sh`), trusted Keychain test, uploads, and
job summary with report tails plus artifact sizes/SHA-256. All scripts are
Bash 3.2 compatible, isolated (temp HOME/TMPDIR/data/cwd), redact paths, and
never disable Gatekeeper/SIP/quarantine.

Trusted gating: `macos-java` jobs and the native Keychain test run only for
non-PR events (push to `main` or manual dispatch); pull-request jobs write an
explicit `SKIP` Keychain policy report and do not run live Java downloads.
No secrets exist in the workflow; the artifact verification job runs on PRs
too with read-only permissions.

Artifacts (raw uploads with `archive: false`, `overwrite: true`,
`if-no-files-found: error`, retention 14 days):

| Artifact | Contents |
| --- | --- |
| `sigilnest-macos-<arch>-dmg` | `SigilNest-<version>-macos-<arch>.dmg` (raw single-file artifact; API artifact name is the file name) |
| `sigilnest-macos-<arch>-zip` | `SigilNest-<version>-macos-<arch>.zip` (raw single-file artifact) |
| `sigilnest-macos-<arch>-checksums` | `SigilNest-<version>-macos-<arch>-SHA256SUMS.txt` (raw single-file artifact) |
| `sigilnest-macos-<arch>-diagnostics` (always, 7 days) | Visual/bundle/signature/zip/dmg/lifecycle/gui/arch/native/keychain reports + visual screenshots |
| `sigilnest-macos-java-<arch>-diagnostics` (always, 7 days) | Java lifecycle report |
| `sigilnest-macos-<arch>-artifact-verify` | Independent artifact verification report |

`macos-verify-artifacts` lists the run's artifacts and downloads the
`SigilNest-*-macos-<arch>` `.dmg`/`.zip`/`-SHA256SUMS.txt` file-backed
artifacts through the read-only artifacts API (`gh api
repos/<repo>/actions/artifacts/<id>/zip`, which returns the raw file for
file-backed artifacts; three retries per file), verifies `SHA256SUMS` and
presence of `.dmg` + `.zip`, extracts the ZIP with `ditto`, runs
`verify-bundle.sh` and `verify-signature.sh` on the extracted app, runs
`verify-dmg.sh` on the downloaded DMG, writes a combined report, and fails on
any `[FAIL]`. It is read-only, minimal, and uses no cache or secrets.
`actions/download-artifact@v7` was tried first and failed on hosted runners
with `Unable to download and extract artifact: Artifact download failed after
5 retries` for the raw file-backed artifacts, so the job uses the artifacts
API instead. The verification step accepts separate-directory and flat
layouts under `dist/macos`.

**Downloading raw macOS artifacts:** artifacts are uploaded with
`archive: false`; `gh run download` tries to unzip raw files and is unreliable
for them. Use the artifacts API (`GET .../artifacts/<id>/zip` returns raw
uploaded bytes):

```bash
REPO=ValenscoA/sigilnest
RUN=<run-id>
gh api "repos/$REPO/actions/runs/$RUN/artifacts" \
  --jq '.artifacts[] | [.id,.name,.size_in_bytes] | @tsv'
# artifact IDs are run-specific:
gh api "repos/$REPO/actions/artifacts/<artifact-id>/zip" \
  > SigilNest-<version>-macos-<arch>.dmg
gh api "repos/$REPO/actions/artifacts/<artifact-id>/zip" \
  > SigilNest-<version>-macos-<arch>.zip
gh api "repos/$REPO/actions/artifacts/<artifact-id>/zip" \
  > SigilNest-<version>-macos-<arch>-SHA256SUMS.txt
shasum -a 256 -c SigilNest-<version>-macos-<arch>-SHA256SUMS.txt
```

The full maintainer guide (script interfaces, DMG/ZIP safety, failure
diagnosis) is [docs/MACOS-PACKAGING.md](MACOS-PACKAGING.md); user/install
guide is [docs/MACOS.md](MACOS.md).

**Observed M4.4.3 CI results:** recorded in
[M4.4.3 CI results](#m443-ci-results) below. Summary: after the post-acceptance
restructure (commit `d6e823ca`), routine runs target Apple Silicon only and all
mandatory jobs are green — `macOS Distribution` run `52768006374`
(`macos-arm64-distribution`, `macos-java-arm64`, `macos-verify-arm64`
success; all optional Intel jobs skipped), baseline CI run `52768006290`
(6/6 required jobs success, optional `macos-x86_64` skipped), and Windows
Distribution run `52768006288` (4/4 success). The downstream
`macos-verify-arm64` job downloaded the arm64 artifacts through the read-only
artifacts API and passed strict SHA-256, bundle, signature, and DMG
verification. Intel remains optional via `workflow_dispatch`
`include_intel=true`; historical Intel verification (macOS Distribution
`52746004085` at `3f7fa817`) is preserved in the results section. See that
section for exact run IDs, job outcomes, artifact IDs, byte sizes, and
SHA-256 values.

## Linux Distribution workflow (M4.4.4)

`.github/workflows/linux.yml` (`name: Linux Distribution`) builds and verifies
the Linux distribution artifacts. It was added in M4.4.4 and is **hosted
verified** by feature-branch run `53033419685` on commit
`264dd92ccd14bf3107f5dcdae834925a258154b4` and by integration run
`53097554621` on `main` merge commit
`3af4ab9a03377b305daafd1dcb41c1a1fe8b12e1` (all four jobs succeeded in both
runs; see "Observed hosted results" below).

Triggers:

- `workflow_dispatch` with boolean inputs `run_flatpak` (default `true`) and
  `run_lifecycle` (default `true`).
- `push` to `main` and `feature/m4.4.4-linux-distribution`.
- `pull_request` targeting `main`.
- Path filters: `packaging/linux/**`, `scripts/linux/**`,
  `scripts/release/**`, `.github/workflows/linux.yml`,
  `Cargo.toml`, `Cargo.lock`, `build.rs`, `src/**`, `rune/**`, `ui/**`,
  `assets/**`.

Permissions: `contents: read` and `actions: read` (read-only, for the
artifacts API in the verify job). No secrets, no write scopes, no
`pull_request_target`, `persist-credentials: false`, pinned action SHAs
(`actions/checkout` v7.0.1, `dtolnay/rust-toolchain` v1,
`Swatinem/rust-cache` v2.9.3, `actions/upload-artifact` v7.0.2), concurrency
group `linux-<workflow>-<PR or ref>` with `cancel-in-progress: true`.

Jobs:

- **`linux-package`** — matrix `x86_64` on `ubuntu-22.04` and `aarch64` on
  native `ubuntu-22.04-arm` (`fail-fast: false`, timeout 180 min). Fails if
  the runner arch is not native or glibc is not 2.35 (no QEMU). Installs
  build/packaging dependencies and Rust 1.101.0, runs `cargo fmt --check`,
  Clippy `-D warnings`, `cargo test --locked`, prepares a repo-local
  `CARGO_HOME` remapped under the repository, builds the baseline with
  `build-linux.sh --baseline host --force`, runs
  `scripts/linux/ci/verify-binary-baseline.sh --max-glibc 2.35`, runs
  `scripts/test-native-linux.sh`, builds portable/AppImage/deb/rpm, Arch
  binary (x86_64 only; aarch64 records `[SKIP]`), and Flatpak (skipped when
  `run_flatpak=false`; aarch64 passes `--allow-unavailable-runtime`), tests
  each format, runs desktop tests, runs the lifecycle suite
  (`ci/run-lifecycle.sh`), finalizes combined checksums
  (`ci/finalize-artifacts.sh`), uploads raw `archive: false` 14-day artifacts
  (`sigilnest-linux-<arch>-{portable,appimage,deb,rpm,arch,flatpak,checksums,diagnostics}`),
  and writes a job summary.
- **`linux-flatpak`** — `ubuntu-22.04`, x86_64 only; builds the baseline
  natively and builds/tests Flatpak inside the pinned Ubuntu 24.04 rootfs
  harness (flatpak 1.14.6, flatpak-builder 1.4.2, Freedesktop 26.08), isolated
  `FLATPAK_USER_DIR`/HOME/XDG, 3 build attempts, uploads the bundle, checksum
  file, and build/test logs (`sigilnest-linux-x86_64-flatpak` plus
  diagnostics). Skipped when `run_flatpak=false`. Ubuntu 24.04 runners
  restrict unprivileged user namespaces (bwrap: setting up uid map:
  Permission denied), which blocks flatpak-builder; the job therefore uses the
  verified rootfs harness on an Ubuntu 22.04 runner rather than disabling the
  runner's AppArmor userns restriction.
- **`linux-verify-artifacts`** — `ubuntu-24.04`, `needs: linux-package`.
  Downloads this run's artifacts via the GitHub artifacts API using the
  read-only `github.token` (`scripts/linux/ci/download-artifacts.sh`),
  verifies magic bytes, checksum files, extraction, CLI self-test and
  `accounts status` (bundled client ID), installs the x86_64 `.deb`, runs
  `scripts/linux/audit-packages.sh`, writes `sigilnest-linux-verify-report.txt`
  and diagnostics, and cleans up.

The release dry-run workflow `.github/workflows/release.yml` is separate:
`workflow_dispatch` only, inputs `version`/`commit`/`fixture`/
`reproducibility_check`/`artifacts_dirs`, `contents: read`, no secrets, no
publishing hook; see [docs/RELEASE-PREPARATION.md](RELEASE-PREPARATION.md).

Local Linux distribution verification (rootfs/host) is recorded in
[docs/AUDIT-M4.4.4.md](AUDIT-M4.4.4.md) and [docs/TESTING-LINUX.md](TESTING-LINUX.md);
packaging details are in [docs/LINUX-PACKAGING.md](LINUX-PACKAGING.md).

### Observed hosted results (M4.4.4)

**Integration run (main):** `Linux Distribution` run `53097554621` —
https://github.com/ValenscoA/sigilnest/actions/runs/53097554621 — **success**
on merge commit `3af4ab9a03377b305daafd1dcb41c1a1fe8b12e1`, branch `main`,
total 37m24s. Jobs: `linux-x86_64-flatpak` success 13m02s;
`linux-x86_64-package` success 35m05s; `linux-aarch64-package` success 31m29s;
`linux-verify-x86_64` success 2m08s. Verify report **485 passed, 0 failed,
0 skipped**; verify audit subset **53 passed, 0 failed, 6 skipped**. All 11
downloadable Linux artifacts were independently downloaded and SHA-256
verified against the per-arch `SHA256SUMS.txt` files. Related integration
workflows on the same merge commit: `CI` run `53097554684` (success, 24m47s;
`msrv-1.95`, `linux-x86_64`, `linux-aarch64`, `windows-x86_64`,
`windows-aarch64`, `macos-aarch64`; optional Intel `macos-x86_64` skipped),
`Windows Distribution` run `53097554708` (success, 47m24s; both installers and
portable ZIPs independently downloaded and checksum-verified), and `macOS
Distribution` run `53097554611` (success, 22m26s; `macos-java-arm64`,
`macos-arm64-distribution`, `macos-verify-arm64`; optional Intel jobs skipped
and not dispatched; arm64 DMG/ZIP independently downloaded and
checksum-verified).

**Feature-branch verification run:** `Linux Distribution` run `53033419685` —
https://github.com/ValenscoA/sigilnest/actions/runs/53033419685 — **success**
on commit `264dd92ccd14bf3107f5dcdae834925a258154b4`, branch
`feature/m4.4.4-linux-distribution`, total 44m21s.

| Job | Runner | Result | Duration | Notes |
| --- | --- | --- | --- | --- |
| `linux-x86_64-package` | `ubuntu-22.04` (native x86_64) | success | 41m52s | fmt/clippy/tests, glibc 2.35 baseline, portable/AppImage/deb/rpm/Arch/Flatpak builds and format tests, lifecycle suite, checksums, uploads |
| `linux-aarch64-package` | `ubuntu-22.04-arm` (native aarch64) | success | 32m13s | same matrix; Arch explicitly `[SKIP]` (no official arm64 image); Flatpak arm64 bundle built and tested |
| `linux-x86_64-flatpak` | `ubuntu-22.04` + pinned Ubuntu 24.04 rootfs | success | 10m57s | isolated Flatpak build + full `test-flatpak.sh` |
| `linux-verify-x86_64` | `ubuntu-24.04` | success | 2m17s | artifacts-API download of all raw artifacts, magic/checksum/ELF/smoke checks, `.deb` install, `audit-packages.sh` |

Artifact verification report: **485 passed, 0 failed, 0 skipped**; the
verify job's `audit-packages.sh` run: **53 passed, 0 failed, 6 skipped**
(verification-job subset). All 11 downloadable Linux artifacts were
independently downloaded from the artifacts API and their SHA-256 checksums
verified after the run.

**Run history (fixes validated by hosted runs):**

| Run | Commit | Result | Cause / fix |
| --- | --- | --- | --- |
| `53009070103` | `34cc092` | cancelled | Initial run: Flatpak job failed because `ubuntu-24.04` runners restrict bwrap user namespaces; aarch64 Debian build failed because the rootfs chown shim was compiled inside a gcc-less Ubuntu 22.04 rootfs. Fixed by compiling the shim on the host with `-nostdlib` and moving the Flatpak job to the Ubuntu 22.04 + Ubuntu 24.04 rootfs harness. |
| `53011299174` | `e15bff3` | cancelled | Flatpak job embedded `$HOME/.cargo` paths (host baseline lacked CARGO_HOME remap); aarch64 lifecycle assumed uid 1000 (runner uses 1001); diagnostics upload traversed an unreadable Flatpak build tree. Fixed in `build-linux.sh`, `tests/linux/lib/user-checks.sh` and the workflow. |
| `53016594623` | `33cf86b` | failure | `linux-x86_64-flatpak` and `linux-aarch64-package` succeeded; x86_64 Arch test failed because the Arch base image lacks `diff`; verify skipped. Fixed by installing `diffutils` in the Arch test rootfs. |
| `53021093551` | `ee5c9ed` | failure | All three build jobs succeeded; verify job failed on `dpkg-deb -c | grep -q` SIGPIPE under pipefail and AppImage audit using 7z (no squashfs support). Fixed by capturing `dpkg-deb -c` output and using `unsquashfs` on a validated squashfs slice; added `squashfs-tools` to the verify job. |
| `53027462108` | `b5afe93` | **success** | All four jobs passed; verified the Linux build/verify fixes before the release-matrix/docs follow-up. |
| `53033419685` | `264dd92` | **success** | Feature-branch final run (release matrix + final documentation commit); all four jobs passed. |
| `53097554621` | `3af4ab9` | **success** | Integration run on `main` after `--no-ff` merge of `feature/m4.4.4-linux-distribution`; all four jobs passed; verify report 485/0/0; 11 artifacts independently checksum-verified. |

**Hosted artifacts (run `53033419685`, commit `264dd92`):**

| Artifact | Arch | Size (bytes) | SHA-256 | Artifact ID |
| --- | --- | ---: | --- | --- |
| `SigilNest-0.1.0-linux-x86_64.tar.gz` | x86_64 | 34,236,759 | `f994726b4a0ef9d15fdf9d9f9fbc0e8f67fcd092f18ef9d858a58b9f139eb778` | `18359588466` |
| `SigilNest-0.1.0-linux-x86_64.AppImage` | x86_64 | 31,844,856 | `746e7b7565e25eba2b0a58a3d9ec07955c948f0fcc9e8919fb218678cb658e7f` | `18360600854` |
| `sigilnest_0.1.0_amd64.deb` | x86_64 | 26,699,828 | `af2eb969eec112c7ce2b2486ec5e1fbbfd924bdb750b43f577e60ffa7f49ef3f` | `18359998542` |
| `sigilnest-0.1.0-1.x86_64.rpm` | x86_64 | 26,403,348 | `2ef7d3f6df0917134c84f914800fe321b4597e36e5c663af086fae2da9f63e47` | `18359832755` |
| `sigilnest-bin-0.1.0-1-x86_64.pkg.tar.zst` | x86_64 | 32,435,760 | `6bea9fba381843818954c257ebc9b82c764eef1c244733e81fc12f8b25aa2dcf` | `18359638365` |
| `com.sigilnest.launcher-0.1.0-x86_64.flatpak` | x86_64 | 23,638,392 | `cd4b60e1886a0f78d5b690532c1f40e486b44c21cba813e1e5c8f6a082a657cc` | `18360411355` |
| `SigilNest-0.1.0-linux-aarch64.tar.gz` | aarch64 | 32,916,324 | `9dcfbd15e722bad20450e35479bb986a18ac3cad94c3b41ab82a1f2a72ac28f3` | `18358583432` |
| `SigilNest-0.1.0-linux-aarch64.AppImage` | aarch64 | 30,657,032 | `68ef153d73af8c94c4c890c920941b8716e9f18f9d9fddfc618c4ada9a99915c` | `18358483665` |
| `sigilnest_0.1.0_arm64.deb` | aarch64 | 25,717,922 | `f1faab6d901ccacf0741ab5388abdc4629ab00f2592bea08e8f933a6588749a3` | `18358024713` |
| `sigilnest-0.1.0-1.aarch64.rpm` | aarch64 | 25,493,180 | `56f0418b0d3a116cdb3dde54f3ff42f913109b8ce082e75a319deb9d2551cfab` | `18359262383` |
| `com.sigilnest.launcher-0.1.0-aarch64.flatpak` | aarch64 | 21,630,800 | `401a4af9eefd0d560a30ce6d74ddfc1b48340e8655d0f7e77aded08c6bb61d54` | `18359536902` |

Checksum files: `SigilNest-0.1.0-linux-x86_64-SHA256SUMS.txt` (ID `18360166796`)
and `SigilNest-0.1.0-linux-aarch64-SHA256SUMS.txt` (ID `18359192489`).
Diagnostics: x86_64 `18359952419`, aarch64 `18358533557`, Flatpak `18358017556`,
verify report `18360816202`, verify diagnostics `18360821168`.

Download artifacts for this run:

```bash
run=53033419685
for id in 18359588466 18360600854 18359998542 18359832755 18359638365 18360411355 \
          18358583432 18358483665 18358024713 18359262383 18359536902 \
          18360166796 18359192489; do
  name="$(gh api repos/ValenscoA/sigilnest/actions/artifacts/$id --jq .name)"
  gh api "repos/ValenscoA/sigilnest/actions/artifacts/$id/zip" > "$name"
done
sha256sum -c SigilNest-0.1.0-linux-x86_64-SHA256SUMS.txt
sha256sum -c SigilNest-0.1.0-linux-aarch64-SHA256SUMS.txt
```

**Integration-run artifacts (run `53097554621`, merge commit `3af4ab9`):**

| Artifact | Arch | Size (bytes) | SHA-256 | Artifact ID |
| --- | --- | ---: | --- | --- |
| `SigilNest-0.1.0-linux-x86_64.tar.gz` | x86_64 | 34,236,332 | `7e38916789008ee88af1af2567f5796f88b67b754e663f6ab9541e46914e9047` | `18385234108` |
| `SigilNest-0.1.0-linux-x86_64.AppImage` | x86_64 | 31,848,952 | `528c4a025ad8b47c2c3ca515c93a628edc29e34e4c55b2abdfcab02670447e5e` | `18386650514` |
| `sigilnest_0.1.0_amd64.deb` | x86_64 | 26,680,062 | `cc3077302667106d7f7f03c264963fcd948e95cf5ca9027f4c6471500a83943a` | `18385333831` |
| `sigilnest-0.1.0-1.x86_64.rpm` | x86_64 | 26,403,377 | `b851389764514059944855766e91e5c272d257b4065b244ca89c277d7f736733` | `18385079548` |
| `sigilnest-bin-0.1.0-1-x86_64.pkg.tar.zst` | x86_64 | 32,435,761 | `3a7301823a8ff1a5a840d673bae2824ccbbf14398ee234ecbd44dfb46547f937` | `18385259004` |
| `com.sigilnest.launcher-0.1.0-x86_64.flatpak` | x86_64 | 23,638,784 | `a7feced7082a0f010ae12f91615b644792c12e238ac43f1dba7bafbaffa5a88f` | `18385707760` |
| `SigilNest-0.1.0-linux-aarch64.tar.gz` | aarch64 | 32,916,532 | `0f8fe99003a1a588e27a0cfbc2243d03fe19e8cf2e45a69f4febb2a571765040` | `18386261133` |
| `SigilNest-0.1.0-linux-aarch64.AppImage` | aarch64 | 30,657,032 | `5888eaaac3b0e1db64ffadee2a6fcb448184b2d6e746d5d770e7dcd7847cdac4` | `18385004270` |
| `sigilnest_0.1.0_arm64.deb` | aarch64 | 25,717,916 | `24d54a1135a87cfb27183050440171e6e1f59b398c5a4cf572192f2be3a56382` | `18386301019` |
| `sigilnest-0.1.0-1.aarch64.rpm` | aarch64 | 25,493,181 | `0560afb0bac6566bfc358ae231badafe7c19606f16f03a2deb9e0f801bb9f968` | `18386650138` |
| `com.sigilnest.launcher-0.1.0-aarch64.flatpak` | aarch64 | 21,628,152 | `2bdfc7f0aa17876c0528e1ec4e9ddb7c269944f432976ead47dc3771c28692d2` | `18384949458` |

Checksum files: `SigilNest-0.1.0-linux-x86_64-SHA256SUMS.txt` (ID `18386735229`)
and `SigilNest-0.1.0-linux-aarch64-SHA256SUMS.txt` (ID `18386490490`).
Diagnostics: x86_64 `18385732699`, aarch64 `18385173845`, Flatpak `18385252886`,
verify report `18384939919`, verify diagnostics `18386441219`.

Download integration-run artifacts:

```bash
run=53097554621
for id in 18385234108 18386650514 18385333831 18385079548 18385259004 18385707760 \
          18386261133 18385004270 18386301019 18386650138 18384949458 \
          18386735229 18386490490; do
  name="$(gh api repos/ValenscoA/sigilnest/actions/artifacts/$id --jq .name)"
  gh api "repos/ValenscoA/sigilnest/actions/artifacts/$id/zip" > "$name"
done
sha256sum -c SigilNest-0.1.0-linux-x86_64-SHA256SUMS.txt
sha256sum -c SigilNest-0.1.0-linux-aarch64-SHA256SUMS.txt
```

**Known limitations of hosted verification:** aarch64 artifacts are executed
natively only inside `linux-aarch64-package` (the x86_64 verify job checks
magic/metadata/ELF but does not execute aarch64 binaries); Arch ARM64 is not
supported; Windows/macOS artifacts are not produced by this workflow; the
release dry-run workflow (`release.yml`) has not been dispatched on GitHub
(it was validated locally with fixtures and with the real Linux artifacts
above).

## Jobs and runner mapping

All primary targets run natively on explicit GitHub-hosted labels (no paid
larger runners or self-hosted registration):

| Matrix name | Runner label | Rust target | Tier | Artifact archive |
| --- | --- | --- | --- | --- |
| `linux-x86_64` | `ubuntu-24.04` | `x86_64-unknown-linux-gnu` | primary | `sigilnest-linux-x86_64-ci.tar.gz` |
| `windows-x86_64` | `windows-2025` | `x86_64-pc-windows-msvc` | primary | `sigilnest-windows-x86_64-ci.zip` |
| `macos-aarch64` | `macos-26` | `aarch64-apple-darwin` | primary | `sigilnest-macos-aarch64-ci.tar.gz` |
| `macos-x86_64` | `macos-26-intel` | `x86_64-apple-darwin` | primary | `sigilnest-macos-x86_64-ci.tar.gz` |
| `linux-aarch64` | `ubuntu-24.04-arm` | `aarch64-unknown-linux-gnu` | secondary | `sigilnest-linux-aarch64-ci.tar.gz` |
| `windows-aarch64` | `windows-11-arm` | `aarch64-pc-windows-msvc` | secondary | `sigilnest-windows-aarch64-ci.zip` |

Runner labels were checked against the official
`actions/runner-images` README at implementation time. `macos-latest` is an
ARM64 label in that table; Intel macOS uses `macos-26-intel` explicitly. Do
not infer architecture from an OS-only label in future edits. Secondary runner
availability is account/repository dependent; if an owner account cannot use
`ubuntu-24.04-arm` or `windows-11-arm`, remove only that matrix entry and
record the gap rather than granting paid capacity.

A separate `msrv-1.95` job on `ubuntu-24.04` installs Rust 1.95 and runs
`cargo check --locked --all-targets`. This is an MSRV compile check, not a
link/release build.

## Required stages per platform job

1. Checkout with `persist-credentials: false`, `fetch-depth: 1`.
2. Print OS/architecture diagnostics (Bash on Unix, PowerShell on Windows).
3. Install Rust 1.101.0 (the observed stable release used for this CI round,
   pinned for reproducibility) via `dtolnay/rust-toolchain` with `rustfmt` and
   `clippy`. The separate MSRV job uses 1.95 exactly. Local verification may
   also use the workstation default 1.99/1.101 toolchains.
4. Restore Cargo cache via `Swatinem/rust-cache` (key includes matrix name,
   target, lockfile hash; cache writes only on `refs/heads/main`).
5. On Linux only, install verified build packages:
   `pkg-config libfontconfig1-dev libfreetype-dev libxkbcommon-dev
   libwayland-dev libx11-dev libxcursor-dev libxrandr-dev libxi-dev
   libgl1-mesa-dev` using apt. Slint/fontique links fontconfig on Linux, so
   the fontconfig/freetype development packages are required for build and
   the corresponding runtime libraries are required to run the binary.
6. `cargo fmt --check`.
7. `cargo clippy --locked --all-targets -- -D warnings`.
8. `cargo test --locked` (Rust unit and CLI integration tests including
   `tests/authentication.rs`; fixtures only, no external network).
9. `cargo run --locked -- --data-dir .ci-selftest self-test`.
10. `cargo build --locked` (debug).
11. `cargo build --locked --release`.
12. Release-default authentication verification (M2.1): run
    `target/release/sigilnest --data-dir <fresh temp dir> accounts status`
    (Windows: `target\release\sigilnest.exe`) with
    `SIGILNEST_MICROSOFT_CLIENT_ID`, `GLYPH_MICROSOFT_CLIENT_ID`,
    `SIGILNEST_AUTH_TEST_BASE_URL`, `GLYPH_AUTH_TEST_BASE_URL`,
    `SIGILNEST_KEYRING_TEST_DIR`, `GLYPH_KEYRING_TEST_DIR`,
    `SIGILNEST_DATA_DIR`, and `GLYPH_DATA_DIR` unset. Assert exit 0, exact
    first two output lines
    `Microsoft application ID: 5754860b-7eec-470b-9c2f-87a49f5e1160` and
    `Microsoft application ID source: bundled`, and no token-like fields.
    No network, secrets, login, or keyring availability call.
13. Native smoke test:
    - Linux/macOS: `bash scripts/test-native-linux.sh target/release/sigilnest`
      or `scripts/test-native-macos.sh`.
    - Windows: `.\scripts\test-native-windows.ps1 -Binary .\target\release\sigilnest.exe`.
14. Package the CI artifact with
    `scripts/package-ci-artifact.sh` (Unix) or
    `scripts/package-ci-artifact.ps1` (Windows).
15. Upload the prebuilt archive as an artifact with `archive: false`
    (so Unix executable permissions remain inside the `.tar.gz` instead of
    being lost in GitHub's automatic zip), retention 14 days.
16. Append a concise job summary to `GITHUB_STEP_SUMMARY` (also on failure).

`Cargo.lock` is always used with `--locked`; CI never updates the lockfile.
Normal CI uses local fixtures/self-tests and never downloads Minecraft,
Adoptium JDKs, or loader artifacts from the internet. Native smoke tests may
use an already-installed Java probe if present and skip Java-dependent checks
when no JDK exists.

## Action pinning

Actions are pinned to immutable full commit SHAs checked from upstream
GitHub API/action metadata on 2026-12-28; release versions are recorded in
comments:

| Action | Release | Pinned commit |
| --- | --- | --- |
| `actions/checkout` | v7.0.1 | `3d3c42e5aac5ba805825da76410c181273ba90b1` |
| `actions/upload-artifact` | v7.0.2 | `cf430e030ddbb5b0abf93d22962f4752f3646cd9` |
| `dtolnay/rust-toolchain` | v1 (tracking) | `d915a31d3cb64096b97269d1c7dd6373c82e7d31` |
| `Swatinem/rust-cache` | v2.9.3 | `d1527c8f67ef9af357290475d4af4b0fab8f12e0` |

No other third-party actions are used. `dtolnay/rust-toolchain` is a
lightweight wrapper around rustup; its `v1` ref is pinned to a commit. If
the owner later wants a release-tag pin for that action, replace the SHA with
a verified tag commit and update this table; do not invent a SHA.

## Security model

- Top-level `permissions: contents: read` (plus read-only `actions: read` in
  `macos.yml` so the downstream verification job can list and download the
  run's file-backed artifacts via the artifacts API); no write scopes, no
  `pull_request_target`, no repository secrets, no production credentials.
- Pull request code runs only with the read-only `GITHUB_TOKEN`; checkout does
  not persist credentials.
- Rust caches are keyed by platform/target/toolchain/lockfile and saved only
  from `main`; fork PR caches cannot overwrite trusted branch caches.
- Workflow runs do not contain untrusted PR title/body/branch interpolation
  in shell steps. Matrix values and runner metadata are static/trusted.
- CI does not run live Microsoft authentication, downloaders, loaders, or
  real game files. Fixtures use mock tokens/keyring test directories. The
  M2.1 release-default `accounts status` verification uses a fresh temp data
  directory and cleared environment, contacts no network, reads no secrets or
  keyring entries, and prints only the public bundled application ID/source
  and readiness summary.
- Artifacts include only the binary, `LICENSE`, `THIRD-PARTY.md`, the relevant
  testing guide, `build-info.txt` (commit/target/toolchain), and
  `SHA256SUMS`. They do not include user data, Minecraft files/assets, Java
  runtimes, credentials, private keys, signing certificates, or temporary
  test directories.
- Native smoke scripts isolate `HOME`/data/temp directories, avoid admin
  privileges, redact home/data/token paths in reports, and do not disable
  security controls.

## Artifact contents and names

Each artifact is a single downloadable archive (artifact name equals the
archive filename because `archive: false` is required to preserve Unix mode
bits):

```text
sigilnest-<platform>-<arch>-ci.tar.gz   (Linux/macOS)
sigilnest-windows-<arch>-ci.zip         (Windows)
```

Inside:

```text
sigilnest or sigilnest.exe
LICENSE
THIRD-PARTY.md
TESTING-<PLATFORM>.md
scripts/  (platform native smoke entrypoint; Unix shared lib)
build-info.txt
SHA256SUMS
```

Rune sources and Slint UI/assets are embedded in the binary, so there is no
separate Rune/UI resource directory to copy. Artifacts are **development CI
artifacts**, not official releases; they are unsigned and retained for 14
days.

## Local validation status

Validated locally on Linux:

- `actionlint .github/workflows/ci.yml` (v1.7.12 static binary) — pass.
- `shellcheck` (v0.12.0) on the Unix smoke/package scripts — pass.
- `bash -n` syntax checks — pass.
- `python3 -c 'import yaml; ...'` YAML parse — pass.
- Local execution of `scripts/test-native-linux.sh` against the release binary
  and local execution of `scripts/package-ci-artifact.sh` — see final report
  in M4.4.1/`docs/CROSS_PLATFORM.md`.
- PowerShell syntax was validated with PowerShell 7.7.1's
  `System.Management.Automation.Language.Parser` on both `.ps1` scripts — pass.
- `scripts/test-native-linux.sh --gui` passed all 27 checks in isolated
  headless Sway; `scripts/package-ci-artifact.sh` produced a Linux tar.gz
  whose extracted `SHA256SUMS` verified and whose binary/smoke script passed
  outside the repository.
- Local verification after initial fixes: Rust 1.101.0
  `fmt`/`clippy --all-targets -D warnings`/61 unit + 30 CLI tests/release
  build pass; Rust 1.95 `cargo check --locked --all-targets` passes. Hosted
  run `52349147028` later passed all seven jobs; see the final section above.
- macOS and Windows integration-test fixtures were additionally audited for
  path separators/Toml escaping (migration path assertions use TOML escaping,
  process CWD comparison canonicalizes captured paths, and the keyring
  migration fixture is no longer Unix-gated); native smoke macOS harness now
  uses `/usr/libexec/java_home` discovery when Java is not on `PATH`.
- Local cross-target `cargo check` attempts for Windows/macOS were blocked by
  missing target C/SDK headers/toolchains (not claimed as compile-only success).


### M2.1 local validation status (observed)

- M2.1 is implemented. Observed local test counts: 264 Rune self-test checks,
  63 Rust unit tests, 20 authentication integration tests, and 31 CLI
  integration tests.
- Local gates passed: `cargo fmt --check`, `cargo clippy --locked --all-targets
  -- -D warnings`, `cargo test --locked`, `cargo check --locked --release`,
  `cargo build --locked`, `cargo build --locked --release`, `sigilnest
  self-test`, `cargo +1.95.0 check --locked --all-targets`, Linux native smoke
  (26 pass / 1 optional GUI skip), actionlint v1.7.12 + ShellCheck 0.10.0 on
  both workflows and `scripts/*.sh`, PowerShell 7.4.6 parser on the new CI
  pwsh step, and `git diff --check`.
- Hosted M2.1 CI: run `52674369377` (commit `c9364a3`) passed Linux
  x86_64/ARM64 and MSRV, then exposed a Windows Clippy unused-import failure
  and macOS mock-server nonblocking-socket test failures; fixed in commit
  `7e06b73`. Run `52676954242` (commit `7e06b73`) passed all seven jobs
  (MSRV 1.95, Linux x86_64/ARM64, Windows x86_64/ARM64, macOS ARM64/x86_64)
  and uploaded six artifacts. After merging main (M4.4.2 commits), run
  `52682843841` (merge commit `50b177a`) again passed all seven jobs and
  uploaded six artifacts.

## First hosted CI run findings and fixes (run 52318337683)

The first hosted run exposed environment/dependency issues that local Linux
with preinstalled desktop libraries did not:

| Job(s) | Failure | Root cause | Fix |
| --- | --- | --- | --- |
| `linux-x86_64`, `linux-aarch64` | Run Clippy | `yeslogic-fontconfig-sys` could not find `fontconfig` via pkg-config on clean Ubuntu runners | Added `pkg-config libfontconfig1-dev libfreetype-dev` to both Linux apt install steps (platform + MSRV jobs). |
| `windows-x86_64`, `windows-aarch64` | Run Clippy | Rust 1.101 Clippy flagged Windows-only `never_loop`/`unreachable` in tar symlink processing and `permissions_set_readonly_false` in the Windows-only readonly-clearing helper | Cfg-gated pending symlink processing to Unix with an explicit non-Unix no-op; documented targeted allow for the Windows-only read-only clear after confirming it cannot run on Unix. |
| `macos-aarch64`, `macos-x86_64` | Run Clippy | Linux-only `run_sigilnest_netns` test helper was dead code on macOS with `-D warnings` | Marked the helper `#[cfg(target_os = "linux")]` alongside its test. |
| `msrv-1.95` | Check MSRV compilation | Locked `parlance 0.1.2` (transitive via Slint/fontique) requires rustc 1.96; `0.1.1` requires 1.88 and satisfies the same `^0.1` range | `cargo update -p parlance --precise 0.1.1`; `Cargo.lock` updated. Verified locally with `cargo +1.95.0 check --locked --all-targets`. MSRV remains 1.95. |

The workflow's stable toolchain is now pinned to `1.101.0` so the exact
toolchain that produced these lints is reproducible.

## Second hosted CI run (run 52323605277, commit 613e6d93)

Outcome: **msrv-1.95, linux-x86_64, and linux-aarch64 passed completely**
(including tests, debug/release builds, native smoke, packaging, and artifact
upload). Windows x86_64/ARM64 and macOS ARM64/Intel failed in `Run Rust and
CLI tests` before integration tests/builds:

| Job(s) | Failing tests | Root cause | Fix |
| --- | --- | --- | --- |
| `windows-x86_64`, `windows-aarch64` | `native::fs::tests::writes_and_overwrites_atomically`, `native::platform::tests::walks_java_candidates_in_nested_roots`, `gui::tests::headless_gui_smoke_test`, `native::ui::tests::reports_sink_activity` | Tests compared Windows backslash paths with forward-slash literals; GUI shortcut assertion expected Linux `[Desktop Entry]` on Windows; the GUI test holding the UI lock panicked, poisoning the mutex for the UI test. | Build expected paths with `Path::join` components; make GUI shortcut assertion platform-specific; recover poisoned test lock; escape TOML paths in GUI config assertions. |
| `macos-aarch64`, `macos-x86_64` | `gui::tests::headless_gui_smoke_test`, `native::ui::tests::reports_sink_activity` | Host passes Minecraft-normalized `osx` for macOS, but `instance::create_shortcut`/extension accepted only `macos`, so GUI shortcut creation failed on macOS; UI test lock was poisoned by the first panic. | Normalize `osx` to `macos` in Rune shortcut creation/extension and add Rune regression self-test; make GUI shortcut assertion platform-specific; recover poisoned test locks. |

Additional portability fixes for integration fixtures (not reached in the
failed jobs yet): Windows TOML escaping for migration/GUI path assertions,
canonicalized process CWD comparison, un-gated keyring migration fixture on
Windows/macOS, and native smoke Java discovery falls back to
`/usr/libexec/java_home` when a stub `java` is unusable.

Local verification after these fixes: Rust 1.101.0 fmt/Clippy all targets/
61 unit + 30 CLI tests/debug+release builds/Rune self-test 228 checks pass;
Rust 1.95 `cargo check --locked --all-targets` passes; Linux native smoke
passes (26 pass, 1 optional GUI skip without display); actionlint, ShellCheck,
PowerShell parser, YAML and bash syntax pass. Hosted rerun remains pending
owner approval/push; do not mark Windows/macOS CI green until observed.

## Third hosted CI run (run 52329588171, commit 3a0358b5)

Outcome: **msrv-1.95, linux-x86_64, and linux-aarch64 passed completely**;
Windows x86_64/ARM64 and macOS ARM64/Intel failed. Linux artifacts uploaded:
`sigilnest-linux-x86_64-ci.tar.gz` (16,883,081 bytes) and
`sigilnest-linux-aarch64-ci.tar.gz` (16,194,474 bytes).

| Job(s) | Failing tests | Root cause | Fix |
| --- | --- | --- | --- |
| `windows-x86_64`, `windows-aarch64` | `gui::tests::headless_gui_smoke_test` | Windows config TOML uses single-quoted literal strings for backslash paths (`java_path = 'C:\...'`); assertion only checked doubled-backslash basic strings. | Shared `toml_contains_value` helper accepts both escaped basic and literal TOML string forms in GUI and CLI tests; production config remains valid TOML. |
| `macos-aarch64`, `macos-x86_64` | 17 CLI integration tests (all fixture install/auth/launch tests) | Fixture version includes `osx:only:1` rule library intentionally unroutable on Linux; macOS correctly selects it, so installs failed HTTP 404 and managed-file count differs. Mock fixture/auth servers also used single accept threads that terminated on transient accept errors and serialized handlers. | Serve a matching SHA-1/size `x.jar` route and assert platform-specific presence/count; mock servers spawn per-connection handler threads and continue past transient accept errors. |

Local validation after fixes: Rust 1.101.0 fmt, Clippy all targets,
61 unit + 30 CLI tests, Rune self-test 228 checks, and Rust 1.95
`cargo check --locked --all-targets` pass. Hosted rerun awaits owner
approval/push; do not mark Windows/macOS CI green until observed.

## Final hosted CI run (run 52349147028, commit 5309531)

**All seven jobs passed:** `msrv-1.95`, `linux-x86_64`, `linux-aarch64`,
`windows-x86_64`, `windows-aarch64`, `macos-aarch64`, `macos-x86_64`.
Run URL: https://github.com/ValenscoA/sigilnest/actions/runs/52349147028

Each platform job passed 61 Rust unit + 30 CLI tests, 228 Rune self-tests,
debug/release builds, native smoke (Linux 26 pass/1 optional GUI skip,
Windows 27/1, macOS 28/1), packaging, checksum generation, and upload.
Additional fixes across run 4/5/6:
- macOS accepted sockets inherit `O_NONBLOCK` from nonblocking listeners;
  handlers now clear nonblocking mode and mock servers use per-connection
  threads with transient-accept continuation.
- Debug keyring test backend rejects non-directory roots instead of treating
  probes/deletes as missing (Windows path semantics).
- Managed Java tests canonicalize GUI paths and use Java 99 for the
  auto-install fixture (host macOS images may provide JDK 27).
- Windows Forge plan assertion normalizes classpath separators.
- Platform job timeout raised to 75 minutes for the slow Intel macOS release
  build (completed in 1h6m).

All six raw artifacts were downloaded with the GitHub API, matched API byte
sizes, archive SHA-256s computed, archive integrity checked, and embedded
`SHA256SUMS` verified; Windows native-smoke binary SHA-256 matched the archive
`SHA256SUMS`. The `macos-x86_64` Intel job was the slow outlier; all other
jobs completed in 1–17 minutes.

| Artifact | Bytes | Archive SHA-256 |
| --- | ---: | --- |
| `sigilnest-linux-x86_64-ci.tar.gz` | 16,885,214 | `2dd71f963bae4aa134d29532986d9add2c2da4b8245d298ed44fc37ea55a77b6` |
| `sigilnest-linux-aarch64-ci.tar.gz` | 16,194,177 | `9b211c2db4b58303ab17174da13f0cd52607ebc3889f9d345462954b33a70ba2` |
| `sigilnest-macos-aarch64-ci.tar.gz` | 13,591,282 | `87c431f2cdf7ed4a7ac4e48bc7d0fbb826c2a4fe19829042a3cd41f1e66e4b2d` |
| `sigilnest-macos-x86_64-ci.tar.gz` | 14,305,124 | `9fbe91905799e5b20f194d881fa07185dccc4dfe6035d5b99f3513b3719dd15f` |
| `sigilnest-windows-x86_64-ci.zip` | 15,638,918 | `90f0fa23267cb8e917e211311d9f5f7c726e93302309d4445c5d3ad4705a92e2` |
| `sigilnest-windows-aarch64-ci.zip` | 15,071,522 | `86d5a5c0d9b772201aba9e8f26a7c04daa83d07a3ebc5abca85c4623ea7e1ac7` |

**Hosted GitHub Actions execution status: all seven jobs green** for commit
`5309531` in run `52349147028`. Run `52318337683` failed Clippy/MSRV; run
`52323605277` passed Linux/MSRV; run `52329588171` passed Linux/MSRV and
exposed Windows TOML/macOS fixture issues; run `52334995930` and
`52340827745` narrowed remaining Windows keyring/Forge and macOS mock-server
issues; run `52349147028` passed all seven and verified all six artifacts.

## M4.4.2 CI results (commit `4bb2565`)

### Baseline seven-job CI run `52600441260` — all seven passed

Workflow: https://github.com/ValenscoA/sigilnest/actions/runs/52600441260

| Job | Result |
| --- | --- |
| `msrv-1.95` | success |
| `linux-x86_64` | success |
| `linux-aarch64` | success |
| `windows-x86_64` | success |
| `windows-aarch64` | success |
| `macos-aarch64` | success |
| `macos-x86_64` | success |

Uploaded baseline artifacts (unexpired): `sigilnest-linux-x86_64-ci.tar.gz`
(16,941,646 bytes), `sigilnest-linux-aarch64-ci.tar.gz` (16,245,106),
`sigilnest-windows-x86_64-ci.zip` (15,729,288),
`sigilnest-windows-aarch64-ci.zip` (15,160,027),
`sigilnest-macos-aarch64-ci.tar.gz` (13,642,155), and
`sigilnest-macos-x86_64-ci.tar.gz` (14,359,522). This run confirms the
M4.4.1 baseline remains green with the M4.4.2 changes.

### Windows Distribution run `52600441245` — pre-fix manifest failure

Workflow: https://github.com/ValenscoA/sigilnest/actions/runs/52600441245

| Job | Result | Notes |
| --- | --- | --- |
| `windows-java-x86_64` | success | Real Adoptium Temurin 21 install/execute/repair/remove |
| `windows-java-arm64` | success | Real Adoptium Temurin 21 install/execute/repair/remove |
| `windows-x86_64-distribution` | failure | `Contract Windows binary metadata, manifest and resources` |
| `windows-arm64-distribution` | failure | same |

Both distribution jobs passed formatting, Clippy, Rust/CLI tests, Rune
self-tests, headless/software Slint GUI snapshots, native Credential Manager
roundtrip, pinned Inno Setup installation, and the old/new CI-version builds
(including old installer compilation and verification). They failed in
`scripts/verify-windows-binary.ps1` when parsing the embedded application
manifest: the resource read from `sigilnest.exe` began with leading
whitespace before `<?xml ...?>`, and .NET `[xml]` rejects whitespace before
the XML declaration (`Unexpected XML declaration... Line 1, position 4`).

Root-cause inspection of the released baseline `sigilnest.exe` showed the
RT_MANIFEST resource bytes started `20 3c 3f 78 6d 6c` (` <?xml...`) and
contained double spaces between elements. The defect originated in
`winresource::set_manifest()` emitting every trimmed line as a quoted RC
string with surrounding spaces, not in the verification helper. `build.rs`
now embeds `OUT_DIR/sigilnest.manifest` verbatim via `set_manifest_file`
with build-time XML boundary assertions; `scripts/verify-windows-binary.ps1`
uses strict UTF-8 decoding and continues to require the XML declaration at
byte 0 and the asm.v1 `assembly` root. Native smoke, packaging, portable and
installer lifecycle, native GUI probe, and installer/portable artifact
uploads had to pass in a subsequent run before those artifacts were available.

### Final M4.4.2 verification (commit `a311fbd`) — all workflows green

- Baseline seven-job CI: run
  `52686255202` (https://github.com/ValenscoA/sigilnest/actions/runs/52686255202)
  passed all seven jobs (`msrv-1.95`, Linux x86_64/ARM64, Windows
  x86_64/ARM64, macOS ARM64/x86_64).
- Windows Distribution: run
  `52686255145` (https://github.com/ValenscoA/sigilnest/actions/runs/52686255145)
  passed all four jobs: `windows-java-x86_64`, `windows-java-arm64`,
  `windows-x86_64-distribution`, and `windows-arm64-distribution`.
- Fixes accumulated after the first distribution run: verbatim manifest file
  embedding (`set_manifest_file`, strict UTF-8/byte-0 XML verification),
  Inno `/GROUP` support (`DisableProgramGroupPage=no`), Slint Windows 8 MiB
  main-thread stack (`/STACK:8388608`), and PowerShell StrictMode-safe
  installer lifecycle array checks.
- Independent artifact verification: all four packages and both checksum
  files were downloaded via the artifacts API, matched API byte sizes, and
  matched their recorded SHA-256 values. Portable ZIP internal `SHA256SUMS`
  entries and PE architectures were also checked. ARM64 setup bootstrapper is
  x86_64 (documented Inno x64 behavior); ARM64 payload binaries are native
  AArch64.

| Artifact | Bytes | SHA-256 |
| --- | ---: | --- |
| `SigilNest-0.1.0-windows-x86_64-setup.exe` | 23,284,219 | `413327aafba42f52556a9bbdd0c514ae55d8c492584f5f7fd0da747f8f1e44c2` |
| `SigilNest-0.1.0-windows-x86_64-portable.zip` | 31,420,100 | `f704c593f809fc5fabde9a6500abe3b31efb9290f61aed616d26e4c2f69f5cf8` |
| `SigilNest-0.1.0-windows-x86_64-SHA256SUMS.txt` | 219 | `14807c76f55aeb9b0d7e8127eab5b2ec6ea613f2910a7df47b9691e90b2e717e` |
| `SigilNest-0.1.0-windows-arm64-setup.exe` | 22,486,748 | `591334abad3db58410a98f5ebdcf7a919948a79e1cd31cde0e59097e9601484e` |
| `SigilNest-0.1.0-windows-arm64-portable.zip` | 30,281,598 | `4b9ae3505b72201fc53ac2f512721ca592e42f1aa2a6e8fd5c855e4585cf09c7` |
| `SigilNest-0.1.0-windows-arm64-SHA256SUMS.txt` | 217 | `c5418fb45738e25820950cfef317419316776f43a154a11f7b72f444184c6130` |

Artifact IDs for run `52686255145`:
`18217055101` (x86_64 checksums), `18216052968` (x86_64 portable),
`18215927364` (x86_64 setup), `18216400400` (arm64 checksums),
`18214299710` (arm64 portable), `18215651748` (arm64 setup).

## M4.4.3 CI results

**Final functional commits**
- `d6e823ca3a03fb0aeab99ce8c3183850dcb3d4e5` — final functional commit after
  the post-acceptance CI restructure (commits `8d908c2` and `d6e823c`):
  Apple Silicon is the mandatory routine target; Intel jobs are optional
  behind `workflow_dispatch` `include_intel=true` and never block Apple
  Silicon; `macos-verify-arm64` needs only `macos-package`. All Linux/Windows
  gates and strict macOS checksum/bundle/signature/DMG checks are preserved.
  Verified by routine runs `52768006374`, `52768006290`, and `52768006288`.
- `30a399192d5b7220b3b3955e896aa53097de6c64` — pre-restructure commit; changes only
  `.github/workflows/macos.yml` (downstream verification job downloads
  file-backed artifacts through the read-only artifacts API and gains
  `actions: read`) relative to `3f7fa817`. Application code, scripts, tests
  and docs are byte-identical to `3f7fa817`.
- `3f7fa81732b6405e950e2a430d20504e9b72ceea` — code/script-identical
  predecessor with full both-architecture hosted results.
- `fcc92c5514c69c5f8d9bfad63ba744683a0a48df` — first fully green baseline CI
  and Windows Distribution commit (macOS arm64 distribution + both Java jobs
  green; x86_64 macOS job cancelled by the next push).

**macOS Distribution runs**

| Run (commit) | Job | Result |
| --- | --- | --- |
| `52758822967` (`30a39919`) | `macos-arm64-distribution` | success (37 steps) |
| `52758822967` (`30a39919`) | `macos-java-arm64` | success |
| `52758822967` (`30a39919`) | `macos-java-x86_64` | success |
| `52758822967` (`30a39919`) | `macos-x86_64-distribution` | cancelled per owner instruction ("skip the Intel macOS job") after 19m; not a failure |
| `52758822967` (`30a39919`) | `macos-verify-arm64` / `macos-verify-x86_64` | skipped (dependent on the cancelled package matrix leg) |
| `52746004085` (`3f7fa817`) | `macos-arm64-distribution` | success |
| `52746004085` (`3f7fa817`) | `macos-x86_64-distribution` | success (`macos-26-intel`, ~73 min) |
| `52746004085` (`3f7fa817`) | `macos-java-arm64` | success |
| `52746004085` (`3f7fa817`) | `macos-java-x86_64` | success |
| `52746004085` (`3f7fa817`) | `macos-verify-arm64` / `macos-verify-x86_64` | failure at `actions/download-artifact` raw file-backed download (fixed in `30a39919`; skipped on `30a39919` after the Intel packaging leg was cancelled; later observed completing on arm64 in run `52768006374` at `d6e823ca`) |
| `52736876498` (`fcc92c55`) | `macos-arm64-distribution`, `macos-java-arm64`, `macos-java-x86_64` | success |
| `52736876498` (`fcc92c55`) | `macos-x86_64-distribution` | cancelled by subsequent push |

The `Download macOS artifacts` step from `macos.yml` (artifacts API download)
was first exercised locally on Linux against run `52746004085` for both
architectures, and then **observed completing on hosted macOS** in
`macos-verify-arm64` (run `52768006374`, commit `d6e823ca`): it listed the
run's file-backed artifacts, downloaded the `.dmg`, `.zip` and
`-SHA256SUMS.txt` through the artifacts API, verified `SHA-256SUMS`,
extracted the ZIP and ran `verify-bundle.sh`/`verify-signature.sh`, and ran
`verify-dmg.sh` on the downloaded DMG. The optional Intel `macos-verify-x86_64`
job shares identical steps and has not been dispatched since the restructure.

**Post-restructure routine runs (final functional commit `d6e823ca`)**

| Workflow (run) | Result |
| --- | --- |
| `macOS Distribution` `52768006374` | success — `macos-arm64-distribution` (38 steps), `macos-java-arm64` (11 steps), `macos-verify-arm64` (8 steps) success; `macos-x86_64-distribution`, `macos-java-x86_64`, `macos-verify-x86_64` skipped (optional Intel not requested) |
| `ci.yml` `52768006290` | success — 6 jobs success (`msrv-1.95`, Linux x86_64/ARM64, Windows x86_64/ARM64, macOS aarch64); `macos-x86_64` skipped (optional Intel) |
| `windows.yml` `52768006288` | success — all 4 jobs (`windows-x86_64-distribution`, `windows-arm64-distribution`, `windows-java-x86_64`, `windows-java-arm64`) |

`macos-verify-arm64` artifact-verification report (downloaded as artifact
`sigilnest-macos-arm64-artifact-verify`, ID `18249848395`): `SHA-256 checksums
verified for 0.1.0 (arm64)`, ZIP extracted with `ditto`, `verify-bundle.sh`
accepted the extracted app (45 PASS / 0 FAIL), `verify-signature.sh` accepted
it (8 PASS / 0 FAIL / 3 INFO; `Identifier=com.sigilnest.launcher`,
`Signature=adhoc`, `spctl=rejected` informational), and `verify-dmg.sh`
accepted the downloaded DMG (13 PASS / 0 FAIL / 1 SKIP).

**Post-restructure arm64 artifacts (run `52768006374`, commit `d6e823ca`)**

| Artifact | Artifact ID | Bytes | SHA-256 |
| --- | ---: | ---: | --- |
| `SigilNest-0.1.0-macos-arm64.dmg` | `18249828821` | 15,892,752 | `7fad8a05bdaaf8e568e14b1623b10bd0e54a24a3914280d6daad144d8bab52d5` |
| `SigilNest-0.1.0-macos-arm64.zip` | `18249783857` | 13,816,837 | `8f92ad9d67e81619563dfced49bee84dabb5928be183089285007f74bbeb9714` |
| `SigilNest-0.1.0-macos-arm64-SHA256SUMS.txt` | `18250084781` | 196 | `48793ab61197d7305675e6c7cef99b70cea992d566dfbbdb48d919e3979ca8db` |
| `sigilnest-macos-arm64-artifact-verify` | `18249848395` | 2,547 | (verification report zip) |
| `sigilnest-macos-arm64-diagnostics` | `18250627223` | 5,368,302 | (runner diagnostics) |
| `sigilnest-macos-java-arm64-diagnostics` | `18247579596` | 584 | (Java diagnostics) |

All three raw distribution artifacts were downloaded independently via the
artifacts API, matched the API byte sizes, `sha256sum -c
SigilNest-0.1.0-macos-arm64-SHA256SUMS.txt` passed, and the ZIP extracted to a
complete `SigilNest.app` (11 entries: Mach-O arm64 executable `0755`,
Info.plist `com.sigilnest.launcher` / `sigilnest` / `0.1.0` /
`LSMinimumSystemVersion=11.0`, `SigilNest.icns` 150,403 bytes, LICENSE,
THIRD-PARTY.md, `_CodeSignature/CodeResources`). DMG integrity/signature
verification ran natively on the hosted runner (`verify-dmg.sh`,
`verify-signature.sh`).

**Historical Intel verification (preserved; Intel is now optional)**

**Baseline CI and Windows Distribution on historical pre-restructure commits**

| Workflow (run) | Result |
| --- | --- |
| `ci.yml` `52746004086` (`3f7fa817`) | success — all 7 jobs (`msrv-1.95`, Linux x86_64/ARM64, Windows x86_64/ARM64, macOS aarch64/x86_64) |
| `windows.yml` `52746004173` (`3f7fa817`) | success — all 4 jobs |
| `ci.yml` `52736876623` (`fcc92c55`) | success — all 7 jobs |
| `windows.yml` `52736876542` (`fcc92c55`) | success — all 4 jobs |
| `ci.yml` `52758822933` (`30a39919`) | 6/7 success at report time (`msrv-1.95`, Linux x86_64/ARM64, Windows x86_64/ARM64, macOS aarch64); the Intel `macos-x86_64` job was still running and was not waited for per owner instruction ("skip the Intel macOS job"); `ci.yml` and application code are identical to `3f7fa817`, where all 7 passed |
| `windows.yml` `52758822965` (`30a39919`) | success — all 4 jobs |

**macOS runner test/report summary (post-restructure run `52768006374`,
arm64; historical x86_64 runs produced identical counts)**
- `cargo test --locked`: 80 Rust unit tests, 20 authentication integration
  tests, 30 CLI integration tests (one test is Linux-only), 10
  `tests/macos_arch.rs`, 3 `tests/macos_launch.rs` — 143 passed, 0 failed.
- Rune self-test: 296 checks passed.
- `verify-bundle.sh` (unsigned and signed): 45 PASS / 0 FAIL.
- `verify-signature.sh`: 8 PASS / 0 FAIL / 3 INFO; `Identifier=com.sigilnest.launcher`,
  `Signature=adhoc`, `spctl=rejected` recorded as informational only;
  CDHash `dd27b98b02c7ba09cef859d8a6728744a4fd3690` (arm64) /
  `a8884452741efb947ba55ce2fa9e25225c2619f4` (x86_64).
- `test-zip-relocation.sh`: 24 PASS / 0 FAIL / 1 SKIP (optional cache dir not
  created). `verify-dmg.sh`: 13 PASS / 0 FAIL / 1 SKIP (`diskutil` did not
  report read-only status on the mounted image).
- `test-lifecycle.sh`: 60 PASS / 0 FAIL / 0 SKIP.
- `test-gui-startup.sh`: 9 PASS / 0 FAIL / 0 SKIP (bounded native GUI startup
  and exact-PID cleanup on hosted macOS runners).
- `test-arch-compat.sh`: 18 PASS / 0 FAIL / 2 SKIP (Rosetta execution not
  claimed on native hosts; explicit `--java` arch mismatch only reported as a
  token — managed runtimes are the enforced needs-repair path).
- `test-keychain.sh`: 42 PASS / 0 FAIL / 0 SKIP (trusted push context;
  disposable CI Keychain, unique `sigilnest-ci-<nonce>` service).
- Native smoke (`test-native-macos.sh`): 28 PASS / 0 FAIL / 1 SKIP (optional
  `--gui` not requested). Headless visual regression (`test-visual.sh`):
  53 PASS / 0 FAIL.

**Historical independently downloaded artifacts (pre-restructure runs
`52758822967` / `52746004085`, artifact API, raw file-backed)**

| Artifact | Arch | Artifact ID | Bytes | SHA-256 |
| --- | --- | ---: | ---: | --- |
| `SigilNest-0.1.0-macos-arm64.dmg` | arm64 | `18244674527` | 15,892,769 | `8639336e45b8ecd77285ec63b4d969f306610152c5cb51a8eda84b77bb0d22b3` |
| `SigilNest-0.1.0-macos-arm64.zip` | arm64 | `18244789177` | 13,816,837 | `f14baf4a8ddba85f4d5207d4d293e0bd0ddd8625d4f0790750f091ab2fa17707` |
| `SigilNest-0.1.0-macos-arm64-SHA256SUMS.txt` | arm64 | `18245208360` | 196 | (checksum list) |
| `SigilNest-0.1.0-macos-x86_64.dmg` | x86_64 | `18243184888` | 17,329,839 | `af21df9bff84cbe470776299ef41372a970ef1d3aca9fbd53a264d44e94cc4a5` |
| `SigilNest-0.1.0-macos-x86_64.zip` | x86_64 | `18243023439` | 15,007,988 | `0f513f9760097139822032976d2159560e97747ff6ae50156d20845639292f09` |
| `SigilNest-0.1.0-macos-x86_64-SHA256SUMS.txt` | x86_64 | `18244640044` | 198 | (checksum list) |

arm64 artifacts are from run `52758822967` (final commit `30a39919`);
x86_64 artifacts are from run `52746004085` (`3f7fa817`, identical
application code and scripts). All six were downloaded from the artifacts API,
matched their API byte sizes, `shasum -a 256 -c` verified both `.dmg`/`.zip`
pairs, the ZIPs extracted to a complete `SigilNest.app` (Mach-O arm64 /
x86_64 respectively, `0755`, Info.plist `com.sigilnest.launcher` /
`LSMinimumSystemVersion=11.0` / version `0.1.0`, icon, LICENSE,
THIRD-PARTY.md, `_CodeSignature`), and no user data/secrets were present.
DMG mounting and signature verification were executed natively on the macOS
runners (`verify-dmg.sh`, `verify-signature.sh`); Linux-side checks do not
claim macOS runtime execution.

## M2.1 CI results

M2.1 was exercised on `feature/m2.1-authentication` through
`workflow_dispatch`.

- **Run `52674369377` (commit `c9364a3`):** `msrv-1.95`, `linux-x86_64`, and
  `linux-aarch64` passed; `windows-x86_64`/`windows-aarch64` failed Clippy
  (`unused import: std::io::Write` in the Unix-gated keyring test helper);
  `macos-aarch64`/`macos-x86_64` failed authentication integration tests
  because accepted mock-server sockets inherited nonblocking mode from the
  listener on macOS. Fixed in commit `7e06b73` (scope the Unix-only import;
  set accepted mock sockets blocking).
- **Run `52676954242` (commit `7e06b73`):** all seven jobs passed —
  `msrv-1.95` (`msrv-1.95`), `linux-x86_64`, `linux-aarch64`,
  `windows-x86_64`, `windows-aarch64`, `macos-aarch64`, and `macos-x86_64`.
  The release-default authentication step passed on Unix and Windows
  (`accounts status` reported the bundled official ID/source without network
  or secrets), native smoke passed on Unix/Windows, and six artifacts were
  uploaded.
- **Run `52682843841` (post-merge commit `50b177a`, after merging M4.4.2 main
  commits):** all seven jobs passed (`msrv-1.95`, `linux-x86_64`,
  `linux-aarch64`, `windows-x86_64`, `windows-aarch64`, `macos-aarch64`,
  `macos-x86_64`) and six artifacts were uploaded.
- **Artifact verification (run `52676954242`):** all six artifacts were
  downloaded; every `SHA256SUMS` entry verified for Linux x86_64/ARM64,
  Windows x86_64/ARM64, and macOS ARM64/x86_64. The Linux x86_64 artifact
  binary run with a fresh data directory and cleared overrides reported
  `Microsoft application ID: 5754860b-7eec-470b-9c2f-87a49f5e1160` and
  `Microsoft application ID source: bundled`.
- **Artifact verification (run `52682843841`):** all six post-merge artifacts
  were downloaded; every `SHA256SUMS` entry verified (7 files each for Linux
  x86_64/ARM64 and macOS ARM64/x86_64; 6 files each for Windows
  x86_64/ARM64).
- **Live authentication (not run in CI):** the project owner separately
  confirmed live Microsoft authentication on Linux x86_64 with the bundled
  public client ID (see `docs/AUTHENTICATION.md`). Automatic token rotation,
  GUI sign-in, custom client-ID override precedence, authenticated Minecraft
  launch, portable/offline-mode live checks, Linux aarch64, and Windows/macOS
  live authentication remain unverified. CI continues to use deterministic
  fixtures only.

## Owner commands

Push the local commits (after reviewing the diff):

```bash
git push origin main
```

Trigger a manual run (choose the main branch):

```bash
gh workflow run ci.yml --ref main
```

List runs and watch the latest:

```bash
gh run list --workflow ci.yml --limit 10
gh run watch
```

Open a run in the browser or view a failed job log:

```bash
gh run view <run-id> --web
gh run view <run-id> --log-failed
gh run view <run-id> --log
```

**Important download behavior:** artifacts are uploaded with `archive: false`
and raw tar.gz/zip bytes. `gh run download` tries to extract the artifact as a
ZIP; it therefore fails on raw `.tar.gz` artifacts (`not a valid zip file`) and
for `.zip` artifacts it extracts the archive contents directly into `-D`.
Use the artifacts API (`GET .../artifacts/<id>/zip` returns the raw uploaded
bytes) for reliable exact-file downloads:

```bash
REPO=ValenscoA/sigilnest
RUN=52349147028
gh api "repos/$REPO/actions/runs/$RUN/artifacts" \
  --jq '.artifacts[] | [.id,.name,.size_in_bytes] | @tsv'
# Example raw downloads (artifact IDs are run-specific):
gh api "repos/$REPO/actions/artifacts/18072492769/zip" > sigilnest-linux-x86_64-ci.tar.gz
gh api "repos/$REPO/actions/artifacts/18072702585/zip" > sigilnest-linux-aarch64-ci.tar.gz
gh api "repos/$REPO/actions/artifacts/18074145953/zip" > sigilnest-macos-aarch64-ci.tar.gz
gh api "repos/$REPO/actions/artifacts/18078065992/zip" > sigilnest-macos-x86_64-ci.tar.gz
gh api "repos/$REPO/actions/artifacts/18074865218/zip" > sigilnest-windows-x86_64-ci.zip
gh api "repos/$REPO/actions/artifacts/18074905064/zip" > sigilnest-windows-aarch64-ci.zip
```

For Windows ZIPs, `gh run download 52349147028 -n
sigilnest-windows-x86_64-ci.zip -D .\sigilnest-test` also works and places the
extracted files directly in `.\\sigilnest-test`.

Rerun failed jobs only (after fixing or for transient failures):

```bash
gh run rerun <run-id> --failed
```

Rerun the whole workflow manually if needed:

```bash
gh workflow run ci.yml --ref main
```

For a manual dispatch on a topic branch, use `--ref <branch>` and merge only
after reviewing results. For the M2.1 feature branch:

```bash
gh workflow run ci.yml --ref feature/m2.1-authentication
```

The owner should return the `gh run view --log-failed` output (redact any
accidental personal path) and the native smoke report file for failures.
