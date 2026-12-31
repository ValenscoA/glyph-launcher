# SigilNest release preparation (M4.4.4, dry-run only)

This directory holds the release artifact matrix, release notes template, and
manifest schema used by `scripts/release/prepare-release.sh`.

**This milestone is dry-run preparation only.** Nothing here creates git tags,
GitHub Releases, signing assets, or publishes artifacts. Publishing is not
implemented and is intentionally absent from `.github/workflows/release.yml`.

## Current repository state (investigated)

- `Cargo.toml` `[package] version` is `0.1.0` and is the version source of truth.
- Git tags present: `v0.1.0-alpha.1`, `v0.1.0-alpha.2`, `v0.1.0-alpha.3`.
- Only `v0.1.0-alpha.3` is currently a published GitHub Release. This
  automation does not create or imply any newer tag or release.

## Files

| Path | Purpose |
| --- | --- |
| `packaging/release/artifact-matrix.json` | Expected platforms, arches, formats, filename matchers, checksum manifests, and build-info sidecar names |
| `packaging/release/release-notes.template.md` | Release notes draft template rendered by `prepare-release.sh` |
| `packaging/release/manifest.schema.json` | JSON Schema (draft 2020-12) for `release-manifest.json` |
| `scripts/release/prepare-release.sh` | Main dry-run preparation and fail-closed verification entrypoint |
| `scripts/release/generate-fixtures.sh` | Generates clearly labeled synthetic fixtures for every expected slot |
| `scripts/release/check-reproducibility.sh` | Compares two Linux portable tar.gz rebuilds with a fixed `SOURCE_DATE_EPOCH` |
| `scripts/release/test-prepare-release.sh` | Self-tests (fixtures, negative cases, real-artifact dry-run) |
| `scripts/release/lib/*.sh` | Shared helpers, discovery/verification, and output rendering |
| `.github/workflows/release.yml` | Opt-in `workflow_dispatch` dry-run workflow |

## Usage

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

Defaults:

- `--artifacts-dir`: `dist/linux/out`. Repeatable when collecting platform
  outputs from separate directories (for example `dist/linux/out`, `dist/macos`,
  and a Windows output directory).
- `--build-info-dir`: auto-discovered from `<artifacts-dir>/build-info` or
  `<artifacts-dir>/../build-info`; repeatable and explicit when needed.
- `--output`: `dist/release/<version>-<shortcommit>-dry-run`; must be empty or
  non-existent.
- `--dry-run` is mandatory. Omitting it fails closed with a message that
  publishing is not implemented.
- `--fixture` with no `--artifacts-dir` generates synthetic fixtures in a
  temporary directory. With `--artifacts-dir`, the supplied directory must
  contain clearly labeled synthetic fixtures.

## Expected artifact matrix

The machine-readable source is `packaging/release/artifact-matrix.json`.
Version conversions follow `packaging/linux/common/CONTRACT.md`:
`debversion`/`rpmversion` replace the first `-` with `~` (for example
`0.1.0-alpha.4` -> `0.1.0~alpha.4`), and `archver` removes `-`
(`0.1.0alpha.4`). `pkgrel` defaults to `1` and may be set with
`SIGILNEST_PKGREL`.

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
of this release matrix (the legacy `sigilnest-0.1.0alpha.3` source package is a
different version and outside the M4.4.4 release set per
`docs/AUDIT-M4.4.4-SECURITY.md` H-2/M-5). It is rejected as an unexpected
artifact if supplied; update the matrix explicitly if the release set changes.
Linux aarch64 Arch packaging is unsupported (Arch Linux ARM is a separate
project; the official `archlinux` image has no arm64 manifest), so the
aarch64 `arch` slot is not part of the matrix.

## Fail-closed checks

`prepare-release.sh` exits non-zero and withholds combined `SHA256SUMS`,
release notes, licenses, and SBOM when any check fails. It always writes
`release-manifest.json` (`verification.status: "failed"`) and
`release-report.md` describing the failure.

Checks:

- `--version` must match `Cargo.toml` `[package] version`; every metadata
  source and embedded package metadata must match the expected version.
- `--commit` must be a clean source commit; every artifact must resolve to that
  commit through sidecar build-info and/or embedded metadata (portable
  `build-info.txt`, Windows portable ZIP `SigilNest/build-info.txt`, macOS ZIP
  `SigilNest.app/Contents/Info.plist` `SigilNestPackageVersion`/optional
  `SigilNestCommit`, deb control, Arch `.PKGINFO`). Dirty `-dirty` commits and
  commits from different builds are rejected.
- Sidecar metadata `arch`/`architecture` and `target` must match the expected
  platform/arch target.
- Unknown/unexpected files, symlinks, unexpected directories, duplicate asset
  basenames, duplicate checksum lines, and checksum manifests referencing
  unknown or missing files are rejected.
- Every present artifact must be covered by its platform/arch checksum manifest
  with a matching SHA-256.
- Archive-internal checksums are verified where present: Linux portable tar.gz
  and Windows portable ZIP must contain a valid `SHA256SUMS`.
- Linux binary consistency: extracted `usr/bin/sigilnest` hashes must match
  `build-info` `binary_sha256` (portable, deb, Arch binary package), and all
  extracted Linux artifacts must share the same ELF build ID. RPM packaging
  strips the `.comment` section, so the RPM payload hash may differ while the
  build ID must still match; this transform is recorded in the artifact notes.
- Missing required platform/arch/format artifacts are reported individually with
  platform, arch, format, and filename.
- In `--fixture` mode every artifact and build-info source must be clearly
  labeled synthetic; in real mode synthetic artifacts are rejected.

Format inspection limitations on Linux: AppImage (SquashFS), Flatpak (OSTree),
Windows setup executables, and macOS DMGs are not unpacked by this dry-run
script when native tooling is unavailable. Those artifacts rely on their
sidecar build-info plus checksum manifests; the manifest records metadata
sources and notes, and `release-report.md` states the limitation. Real Windows
and macOS artifact collection must therefore provide sidecar build-info files
(and, for Windows portable ZIP/macOS ZIP, the embedded metadata is also read).

## Dry-run outputs (successful run)

- `SHA256SUMS` — combined checksums for every present artifact, sorted by
  filename (`<64-hex>  <filename>`), mode 0644.
- `release-manifest.json` — schema version, version, commit, generated UTC
  timestamp, `SOURCE_DATE_EPOCH`, artifact inventory (filename, platform, arch,
  platform arch, format, required/optional, present, synthetic, size, sha256,
  source commit, metadata sources, build metadata, verification status,
  checksum/internal checksum status, observed binary hash/build ID, notes),
  missing list, checksum manifests, build metadata by platform, reproducibility
  result, real-artifact gap in fixture mode, checks, errors, warnings.
- `release-notes.md` — rendered from `release-notes.template.md`; a draft that
  does not imply any tag or release was created.
- `licenses/LICENSE`, `licenses/THIRD-PARTY.md`,
  `licenses/dependency-inventory.json`, `licenses/license-summary.md` — license
  and dependency inventory from `Cargo.lock` and `Cargo.toml`.
- `SigilNest-<version>-sbom.cdx.json` — CycloneDX 1.5 JSON derived from
  `Cargo.lock` checksums/dependency edges and the artifact inventory; no
  network access is required. Per-crate license expressions are not stored in
  `Cargo.lock`; full `cargo metadata` resolution requires the crates.io cache
  or network, so the SBOM points to `THIRD-PARTY.md`/`license-summary.md` for
  attribution.
- `release-report.md` — human-readable summary, missing/gap lists, artifact and
  build metadata details, checks, errors, warnings, reproducibility, and notes.

## Fixtures

`scripts/release/generate-fixtures.sh` creates 20 synthetic artifacts covering
Linux `x86_64`/`aarch64`, Windows `x86_64`/`arm64`, macOS `arm64`, and the
optional Intel macOS pair, plus 6 checksum manifests and 6 build-info sidecars.
Every file contains `SYNTHETIC FIXTURE` text and/or `synthetic=true` metadata;
portable tar.gz, Windows portable ZIP, and macOS ZIP fixtures are real archive
containers with embedded metadata so the extraction paths are exercised.

Fixture mode reports the remaining real-artifact gap explicitly: every required
slot is listed in `real_artifacts_gap` in the manifest and in the report/notes
as "synthetic fixture only; real artifact not provided". Fixtures never count
as real release artifacts.

## SOURCE_DATE_EPOCH and reproducibility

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
  build-info are expected to match.

Documented reproducibility limitations:

- Rust binaries can differ across toolchains, hosts, or rebuilds if path
  remapping is incomplete or because of linker/build-ID nondeterminism. The
  rootfs baseline uses `--remap-path-prefix`, but the currently built 0.1.0
  binaries predate the pending remap rebuild; hashes will change after that
  rebuild.
- RPM packaging strips the ELF `.comment` section, so the packaged binary hash
  differs from the staged binary while its build ID is unchanged.
- AppImage (SquashFS/AppImage runtime), Flatpak (OSTree/SquashFS and mutable
  Flathub runtime commits), Arch packages (`.BUILDINFO`/`.MTREE` build paths,
  zstd), deb/rpm package timestamps, Windows ZIP/Inno Setup installers, and
  macOS DMG images are not expected to be byte-for-byte reproducible.
- Synthetic fixtures are not comparable to real builds.

## GitHub Actions workflow

`.github/workflows/release.yml` is opt-in only:

- Trigger: `workflow_dispatch` only (no push/pull_request/schedule triggers).
- Permissions: `contents: read` only.
- Uses the same pinned action SHAs as the existing workflows
  (`actions/checkout`, `actions/upload-artifact`), `persist-credentials: false`.
- Runs `prepare-release.sh --dry-run` (default `fixture=true`) and uploads the
  dry-run manifest/checksums/report/licenses/SBOM as a workflow artifact.
- Creates no tags, no GitHub Releases, uses no secrets, and has no publishing
  step or publishing hook. Any future publishing workflow must be separate,
  explicitly approved, and protected by GitHub environment protection rules;
  it is not part of this milestone.
