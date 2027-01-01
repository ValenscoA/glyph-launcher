# Release preparation (dry-run only, M4.4.4)

This document describes the fail-closed release preparation automation added
in M4.4.4. It collects and verifies artifacts, checksums, metadata, versions,
and source commits, and writes a dry-run manifest, combined checksums, release
notes draft, license inventory, SBOM, and report.

**Dry-run only:** nothing in this milestone creates git tags, GitHub Releases,
signing assets, or publishes artifacts. Publishing is not implemented and is
intentionally absent from `.github/workflows/release.yml`. No newer tag or
release exists: the current tags are `v0.1.0-alpha.1`, `v0.1.0-alpha.2`, and
`v0.1.0-alpha.3`; only `v0.1.0-alpha.3` is a published GitHub Release.
`Cargo.toml` `[package] version` is `0.1.0` and is the version source of
truth.

## 1. Files

| Path | Purpose |
| --- | --- |
| `packaging/release/artifact-matrix.json` | Expected platforms, arches, formats, filename matchers, checksum manifests, and build-info sidecar names |
| `packaging/release/release-notes.template.md` | Release notes draft template rendered by `prepare-release.sh` |
| `packaging/release/manifest.schema.json` | JSON Schema (draft 2020-12) for `release-manifest.json` |
| `packaging/release/README.md` | Packaging-side reference for the matrix and outputs |
| `scripts/release/prepare-release.sh` | Main dry-run preparation and fail-closed verification entrypoint |
| `scripts/release/generate-fixtures.sh` | Generates clearly labeled synthetic fixtures for every expected slot |
| `scripts/release/check-reproducibility.sh` | Compares two Linux portable tar.gz rebuilds with a fixed `SOURCE_DATE_EPOCH` |
| `scripts/release/test-prepare-release.sh` | Self-tests (fixtures, negative cases, real-artifact dry-run, optional reproducibility) |
| `scripts/release/lib/common.sh`, `lib/artifacts.sh`, `lib/outputs.sh` | Shared helpers, discovery/verification, and output rendering |
| `.github/workflows/release.yml` | Opt-in `workflow_dispatch` dry-run workflow |

## 2. Usage

```sh
# Fixture dry-run (generates synthetic fixtures in a temporary directory)
bash scripts/release/prepare-release.sh \
  --version 0.1.0 --commit "$(git rev-parse HEAD)" \
  --dry-run --fixture --output /tmp/sigilnest-release-dry-run

# Real-artifact dry-run against currently built Linux artifacts
bash scripts/release/prepare-release.sh \
  --version 0.1.0 --commit "$(git rev-parse HEAD)" \
  --dry-run --artifacts-dir dist/linux/out \
  --output /tmp/sigilnest-release-real-dry-run

# Reproducibility comparison (existing staged Linux binary, no Cargo rebuild)
bash scripts/release/check-reproducibility.sh \
  --version 0.1.0 --commit "$(git rev-parse HEAD)" --arch host \
  --output-json /tmp/repro.json

# Self-tests
bash scripts/release/test-prepare-release.sh
SIGILNEST_RELEASE_TEST_REPRO=1 bash scripts/release/test-prepare-release.sh
```

### Inputs and defaults

| Option | Meaning |
| --- | --- |
| `--version <version>` (required) | Version to release; must match `Cargo.toml` `[package] version`. Validated against `^[0-9][A-Za-z0-9.+-]{0,63}$`. |
| `--commit <sha>` (required) | Source commit (full 40-hex or a resolvable ref). |
| `--dry-run` (required) | Explicit acknowledgement; omitting it fails closed with a message that publishing is not implemented. |
| `--artifacts-dir <dir>` (repeatable) | Directory containing release artifacts. Defaults to `dist/linux/out`; repeatable when collecting platform outputs from separate directories (for example `dist/linux/out`, `dist/macos`, a Windows output directory). With `--fixture` and no `--artifacts-dir`, synthetic fixtures are generated in a temporary directory. |
| `--build-info-dir <dir>` (repeatable) | Directory containing build-info key=value files. Auto-discovered from `<artifacts-dir>/build-info` or `<artifacts-dir>/../build-info` when present. |
| `--output <dir>` | Output directory for dry-run files; must be empty or non-existent. Default `dist/release/<version>-<shortcommit>-dry-run`. |
| `--fixture` | Use clearly labeled synthetic fixtures. With `--artifacts-dir`, the supplied directory must contain synthetic fixtures. |
| `--reproducibility-check` | Compare two Linux portable tar.gz rebuilds from the existing staged tree with a fixed `SOURCE_DATE_EPOCH`. |
| `--help` | Show help. |

Environment: `SIGILNEST_PKGREL` (default `1`, validated as digits) and
`SOURCE_DATE_EPOCH` (numeric epoch; used for `generated_utc` and fixture
archive timestamps; unset uses current UTC).

Exit status: `0` when all required artifacts are present and every check
passed; `1` when verification fails (mixed commits, version mismatch,
checksum mismatch, unknown/duplicate artifacts, missing required artifacts,
etc.).

## 3. Expected artifact matrix

The machine-readable source is `packaging/release/artifact-matrix.json`.
Version conversions follow `packaging/linux/common/CONTRACT.md`:
`debversion`/`rpmversion` replace the first `-` with `~` (for example
`0.1.0-alpha.4` → `0.1.0~alpha.4`), and `archver` removes `-`
(`0.1.0alpha.4`). `pkgrel` defaults to `1`.

| Platform | Arch | Format | Expected filename |
| --- | --- | --- | --- |
| linux | `x86_64`, `aarch64` | portable | `SigilNest-<version>-linux-<arch>.tar.gz` |
| linux | `x86_64`, `aarch64` | appimage | `SigilNest-<version>-linux-<arch>.AppImage` |
| linux | `x86_64`, `aarch64` | deb | `sigilnest_<debversion>_<debarch>.deb` (`amd64`/`arm64`) |
| linux | `x86_64`, `aarch64` | rpm | `sigilnest-<rpmversion>-<pkgrel>.<rpmarch>.rpm` |
| linux | `x86_64`, `aarch64` | arch | `sigilnest-bin-<archver>-<pkgrel>-<arch>.pkg.tar.zst` |
| linux | `x86_64`, `aarch64` | flatpak | `com.sigilnest.launcher-<version>-<arch>.flatpak` |
| windows | `x86_64`, `arm64` | setup | `SigilNest-<version>-windows-<arch>-setup.exe` |
| windows | `x86_64`, `arm64` | portable-zip | `SigilNest-<version>-windows-<arch>-portable.zip` |
| macos | `arm64` (required) | dmg | `SigilNest-<version>-macos-arm64.dmg` |
| macos | `arm64` (required) | zip | `SigilNest-<version>-macos-arm64.zip` |
| macos | `x86_64` (optional pair) | dmg | `SigilNest-<version>-macos-x86_64.dmg` |
| macos | `x86_64` (optional pair) | zip | `SigilNest-<version>-macos-x86_64.zip` |

Per-platform checksum manifests (verified, never emitted as release assets):

- `SigilNest-<version>-linux-<arch>-SHA256SUMS.txt`
- `SigilNest-<version>-windows-<arch>-SHA256SUMS.txt`
- `SigilNest-<version>-macos-<arch>-SHA256SUMS.txt`

Build-info sidecars (key=value files in a `build-info/` directory):

- Linux: `<arch>.txt` or `linux-<arch>.txt` (matches
  `dist/linux/build-info/<arch>.txt`).
- Windows: `windows-<arch>.txt`.
- macOS: `macos-<arch>.txt`.

Intel macOS (`x86_64`) is optional: if neither DMG nor ZIP is provided, the
two slots are reported as optional missing and do not fail the run. If either
is provided, both the DMG and ZIP (and their checksum manifest) are required.

The Arch **source** package (`sigilnest-<archver>-...pkg.tar.zst`) is not part
of the release matrix. The legacy `sigilnest-0.1.0alpha.3` source package is a
different version (pinned to `v0.1.0-alpha.3`) and outside the M4.4.4 release
set per `docs/AUDIT-M4.4.4-SECURITY.md` H-2/M-5; it is rejected as an
unexpected artifact if supplied. Update the matrix explicitly if the release
set changes.

## 4. Fail-closed checks

`prepare-release.sh` exits non-zero and withholds combined `SHA256SUMS`,
release notes, licenses, and SBOM when any check fails. It always writes
`release-manifest.json` (`verification.status: "failed"`) and
`release-report.md` describing the failure, so an incomplete or mixed set is
never presented as releasable.

Checks:

- **Version:** `--version` must match `Cargo.toml` `[package] version`; every
  metadata source and embedded package metadata must match the expected
  version.
- **Commit:** `--commit` must be a clean source commit; every artifact must
  resolve to that commit through sidecar build-info and/or embedded metadata
  (portable `build-info.txt`, Windows portable ZIP `SigilNest/build-info.txt`,
  macOS ZIP `SigilNest.app/Contents/Info.plist`
  `SigilNestPackageVersion`/optional `SigilNestCommit`, deb control, Arch
  `.PKGINFO`). Dirty `-dirty` commits and commits from different builds are
  rejected.
- **Architecture:** sidecar metadata `arch`/`architecture` and `target` must
  match the expected platform/arch target.
- **Inventory:** unknown/unexpected files, symlinks, unexpected directories,
  duplicate asset basenames, duplicate checksum lines, and checksum manifests
  referencing unknown or missing files are rejected.
- **Checksums:** every present artifact must be covered by its platform/arch
  checksum manifest with a matching SHA-256.
- **Archive-internal checksums:** Linux portable tar.gz and Windows portable
  ZIP must contain a valid `SHA256SUMS`.
- **Linux binary consistency:** extracted `usr/bin/sigilnest` hashes must
  match `build-info` `binary_sha256` (portable, deb, Arch binary package), and
  all extracted Linux artifacts must share the same ELF build ID. RPM
  packaging strips the `.comment` section, so the RPM payload hash may differ
  while the build ID must still match; this transform is recorded in the
  artifact notes.
- **Missing artifacts:** missing required platform/arch/format artifacts are
  reported individually with platform, arch, format, and filename.
- **Fixture labeling:** in `--fixture` mode every artifact and build-info
  source must be clearly labeled synthetic; in real mode synthetic artifacts
  are rejected.

Format inspection limitations on Linux: AppImage (SquashFS), Flatpak (OSTree),
Windows setup executables, and macOS DMGs are not unpacked by this dry-run
script when native tooling is unavailable. Those artifacts rely on their
sidecar build-info plus checksum manifests; the manifest records metadata
sources and notes, and `release-report.md` states the limitation. Real Windows
and macOS artifact collection must therefore provide sidecar build-info files
(and, for Windows portable ZIP/macOS ZIP, the embedded metadata is also read).

## 5. Dry-run outputs (successful run)

- `SHA256SUMS` — combined checksums for every present artifact, sorted by
  filename (`<64-hex>  <filename>`), mode `0644`.
- `release-manifest.json` — schema version, version, commit, generated UTC
  timestamp, `SOURCE_DATE_EPOCH`, artifact inventory (filename, platform,
  arch, platform arch, format, required/optional, present, synthetic, size,
  sha256, source commit, metadata sources, build metadata, verification
  status, checksum/internal checksum status, observed binary hash/build ID,
  notes), missing list, checksum manifests, build metadata by platform,
  reproducibility result, real-artifact gap in fixture mode, checks, errors,
  warnings.
- `release-notes.md` — rendered from `release-notes.template.md`; a draft
  that does not imply any tag or release was created.
- `licenses/LICENSE`, `licenses/THIRD-PARTY.md`,
  `licenses/dependency-inventory.json`, `licenses/license-summary.md` —
  license and dependency inventory from `Cargo.lock` and `Cargo.toml`.
- `SigilNest-<version>-sbom.cdx.json` — CycloneDX 1.5 JSON derived from
  `Cargo.lock` checksums/dependency edges and the artifact inventory; no
  network access is required. Per-crate license expressions are not stored in
  `Cargo.lock`; full `cargo metadata` resolution requires the crates.io cache
  or network, so the SBOM points to `THIRD-PARTY.md`/`license-summary.md` for
  attribution.
- `release-report.md` — human-readable summary, missing/gap lists, artifact
  and build metadata details, checks, errors, warnings, reproducibility, and
  notes.

On failure, only `release-manifest.json` (status `failed`) and
`release-report.md` are written.

## 6. Fixture mode

`scripts/release/generate-fixtures.sh` creates 20 synthetic artifacts covering
Linux `x86_64`/`aarch64`, Windows `x86_64`/`arm64`, macOS `arm64`, and the
optional Intel macOS pair, plus 6 checksum manifests and 6 build-info sidecars.
Every file contains `SYNTHETIC FIXTURE` text and/or `synthetic=true` metadata;
portable tar.gz, Windows portable ZIP, and macOS ZIP fixtures are real archive
containers with embedded metadata so the extraction paths are exercised.

Fixture mode reports the remaining real-artifact gap explicitly: every
required slot is listed in `real_artifacts_gap` in the manifest and in the
report/notes as "synthetic fixture only; real artifact not provided". Fixtures
never count as real release artifacts.

A local fixture dry-run output exists at
`dist/release/0.1.0-6d64106e5dac-dry-run/` (git-ignored, generated during
development): status `passed`, 19/19 synthetic artifacts, 0 required/optional
missing, 0 errors, 0 warnings. It does not represent real release artifacts.
Arch `aarch64` is excluded from the matrix because Arch Linux ARM is a
separate project (the official `archlinux` image has no arm64 manifest).

## 7. Real-artifact gap

The real-artifact dry-run against the **hosted Linux artifacts** from run
`53033419685` (commit `264dd92`) and integration run `53097554621` (main
merge commit `3af4ab9`, downloaded from the artifacts API with build-info
sidecars) verifies all 11 present Linux artifacts (x86_64 and
aarch64: portable, AppImage, deb, rpm, Arch binary for x86_64, Flatpak) and
**fails closed** with an accurate missing list:

- Windows: 4 required artifacts missing (x86_64/arm64 setup and portable ZIP).
- macOS `arm64`: 2 required artifacts missing (DMG, ZIP).
- macOS `x86_64`: 2 optional artifacts missing (DMG, ZIP) — allowed to be
  omitted.

Linux `x86_64` and `aarch64` artifacts are inspected and verified when present
(including the Linux x86_64 Arch binary; Linux aarch64 Arch is unsupported and
not part of the matrix). The dry-run is expected to keep failing closed until
all required platform artifacts are collected into artifact directories (with
build-info sidecars) for a real release. This is intentional: it prevents an
incomplete set from being presented as releasable.

## 8. SOURCE_DATE_EPOCH and reproducibility

- If `SOURCE_DATE_EPOCH` is set, `generated_utc` in the manifest/report/notes
  and fixture archive timestamps use that fixed epoch. Without it, the current
  UTC time is used.
- Fixture generation with a fixed `SOURCE_DATE_EPOCH` is deterministic; the
  self-test verifies two fixture runs produce identical combined `SHA256SUMS`.
- `scripts/release/check-reproducibility.sh` (or
  `prepare-release.sh --reproducibility-check`) runs
  `scripts/linux/build-portable.sh` twice into temporary output directories
  using the existing staged tree and a fixed epoch, then compares the SHA-256
  of the resulting portable tar.gz. It does not rebuild Cargo and does not
  modify `dist/`. If staged binaries or matching build-info are absent, or the
  build-info version/commit does not match the request, it reports `skipped`
  with the reason instead of pretending to verify.
- The Linux portable tar.gz builder uses deterministic tar metadata
  (`--sort=name`, `--owner=0`, `--group=0`, `--numeric-owner`, fixed `--mtime`,
  GNU format) and `gzip -n`, so two rebuilds from the same staged tree and
  build-info are expected to match. Observed: the reproducibility check passed
  for two portable rebuilds with a fixed `SOURCE_DATE_EPOCH`.

What is **not** byte-for-byte reproducible:

- Rust binaries can differ across toolchains, hosts, or rebuilds because of
  path remapping details and linker/build-ID nondeterminism. The rootfs
  baseline uses `--remap-path-prefix`; final binary hashes are recorded by the
  lead after the remap rebuild. Rebuilds from the same toolchain/host may
  still differ; do not assume binary reproducibility.
- RPM packaging strips the ELF `.comment` section, so the packaged binary hash
  differs from the staged binary while its build ID is unchanged.
- AppImage (SquashFS/AppImage runtime), Flatpak (OSTree/SquashFS and mutable
  Flathub runtime commits), Arch packages (`.BUILDINFO`/`.MTREE` build paths,
  zstd), deb/rpm package timestamps, Windows ZIP/Inno Setup installers, and
  macOS DMG images are not expected to be byte-for-byte reproducible.
- Synthetic fixtures are not comparable to real builds.

## 9. GitHub Actions dry-run workflow

`.github/workflows/release.yml` (`Release Dry-Run`) is opt-in only:

- Trigger: `workflow_dispatch` only (no push/pull_request/schedule triggers),
  inputs `version` (required), `commit` (optional, default `github.sha`),
  `fixture` (default `true`), `reproducibility_check` (default `false`), and
  `artifacts_dirs` (newline-separated repo-relative directories, ignored when
  `fixture=true`).
- Permissions: `contents: read` only; no secrets; no write scopes;
  `persist-credentials: false`; pinned action SHAs; `fetch-depth: 0`;
  concurrency `release-dry-run-${github.ref}` without cancel-in-progress.
- Steps: syntax/shellcheck release scripts, validate inputs (version pattern,
  7–40 hex commit, repo-relative artifact dirs without `..`), run
  `test-prepare-release.sh`, run `prepare-release.sh --dry-run` (default
  `fixture=true`), write a job summary, upload `dist/release/**` as the
  `sigilnest-release-dry-run` artifact (14-day retention).
- Creates no tags, no GitHub Releases, uses no secrets, and has no publishing
  step or hook.

## 10. Future publishing policy (not implemented or activated)

Publishing is deliberately absent from this milestone and no hook exists.

If publishing is added later, it must be:

- A **separate** workflow, explicitly approved by the repository owner.
- Triggered only by a deliberate `workflow_dispatch` (or tag) with an
  explicit confirmation input, never automatically from `push`.
- Gated by GitHub environment protection rules (required reviewers) and a
  dedicated environment with least-privilege permissions (`contents: write`
  only where required, no broad tokens).
- Fed by a successful dry-run manifest whose checksums and commit are verified
  again immediately before upload.
- Signed/provenance-attested only with owner-provided keys/secrets stored in
  the dedicated environment or signing host, never committed; signing is
  currently not implemented for any platform (macOS is ad-hoc only, Windows
  and Linux packages are unsigned).
- Explicit about immutable release assets, checksum files, SBOM, and license
  inventory, and must not overwrite existing release assets.
- Reviewed against `docs/AUDIT-M4.4.4-SECURITY.md` residual risks (mutable
  test-time dependencies, Flathub runtime commits, Arch `.BUILDINFO`, RPM
  `.comment` transform).

Until such a workflow is approved and implemented, releasing remains a manual
owner operation using the dry-run outputs as verification evidence; agents
must not create tags, releases, or push artifacts.
