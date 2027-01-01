# Linux packaging contract (M4.4.4)

This file is the shared interface for every Linux distribution format. All
packaging and test scripts MUST use it instead of inventing local conventions.
The lead owns this file and `scripts/linux/common.sh`.

## Identity

- Product name: `SigilNest`
- Executable: `sigilnest` (CLI); `sigilnest-gui` (thin GUI entrypoint, Linux)
- Application ID / reverse-DNS: `com.sigilnest.launcher`
- Desktop file: `com.sigilnest.launcher.desktop`
- AppStream file: `com.sigilnest.launcher.metainfo.xml` (typo guard: it is
  `com.sigilnest.launcher.metainfo.xml`)
- Homepage: `https://sigilnest.com`
- License: `GPL-3.0-only`
- Default user data: `$XDG_DATA_HOME/sigilnest` (fallback
  `~/.local/share/sigilnest`); never inside the application directory.

## Version source of truth

1. `SIGILNEST_VERSION` environment override (release/CI builds).
2. Otherwise the `[package] version` in `Cargo.toml` (currently `0.1.0`).
3. The Rust build receives `SIGILNEST_PACKAGE_VERSION=$version` so
   `sigilnest version` matches the package version.

Native version conversions (helpers in `scripts/linux/common.sh`):

| Format | Helper | Example `0.1.0-alpha.4` |
| --- | --- | --- |
| Upstream / tar / AppImage / Flatpak | `linux_version` | `0.1.0-alpha.4` |
| Debian | `linux_version_deb` | `0.1.0~alpha.4` |
| RPM | `linux_version_rpm` | `0.1.0~alpha.4` |
| Arch `pkgver` | `linux_version_arch` | `0.1.0alpha.4` |

`~` sorts prereleases before the final release in Debian and RPM; pacman
`vercmp` already sorts `0.1.0alpha.4` before `0.1.0`. Package release
(`pkgrel`/`Release`) defaults to `1`, overridable with `SIGILNEST_PKGREL`.

## Architecture naming

| Canonical | Debian | RPM | Arch | Flatpak | Target triple |
| --- | --- | --- | --- | --- | --- |
| `x86_64` | `amd64` | `x86_64` | `x86_64` | `x86_64` | `x86_64-unknown-linux-gnu` |
| `aarch64` | `arm64` | `aarch64` | `aarch64` | `aarch64` | `aarch64-unknown-linux-gnu` |

Helpers: `linux_arch`, `linux_deb_arch`, `linux_rpm_arch`, `linux_target`.
Unsupported architectures must fail with a clear error, never guess.

## Build baseline

Release binaries are built on **Ubuntu 22.04 (glibc 2.35)** with Rust
**1.101.0** to keep the runtime glibc floor low. `scripts/linux/build-linux.sh`
builds inside an isolated Ubuntu 22.04 rootfs by default (or on a native
Ubuntu 22.04 runner). `--baseline host` is a development-only shortcut and
produces a binary requiring the host glibc (Arch currently 2.43); it must not
be used for distributable packages.

## Staged release tree

`scripts/linux/build-linux.sh` produces one shared staged tree per architecture:

```
dist/linux/stage/<arch>/
  usr/bin/sigilnest
  usr/bin/sigilnest-gui
  usr/share/applications/com.sigilnest.launcher.desktop
  usr/share/icons/hicolor/scalable/apps/com.sigilnest.launcher.svg
  usr/share/icons/hicolor/<N>x<N>/apps/com.sigilnest.launcher.png
  usr/share/metainfo/com.sigilnest.launcher.metainfo.xml
  usr/share/doc/sigilnest/LICENSE
  usr/share/doc/sigilnest/THIRD-PARTY.md
  usr/share/doc/sigilnest/README.md
  usr/share/doc/sigilnest/LINUX.md
dist/linux/build-info/<arch>.txt
```

Every format package installs from this tree (or maps it to its own layout,
e.g. Flatpak `/app/...`). Do not rebuild Cargo per format. Use
`linux_stage_tree <arch> <dest-root>` from `common.sh` to copy the tree.

`dist/linux/build-info/<arch>.txt` is `key=value` and records:
`version`, `commit`, `arch`, `target`, `baseline`, `rustc`, `cargo`,
`built_utc`, `source_date_epoch`, `binary_sha256`, `binary_size`.

## Output directories and artifact names

All generated output lives under `dist/` (git-ignored). Defaults:

- Build output: `dist/linux/build/` (intermediate per-format work dirs)
- Final artifacts: `dist/linux/out/` (`SIGILNEST_OUT_DIR` overrides)
- Logs/reports: `dist/linux/reports/`

Artifact names (arch = canonical `x86_64`/`aarch64` unless noted):

| Format | Filename |
| --- | --- |
| Portable | `SigilNest-<version>-linux-<arch>.tar.gz` |
| AppImage | `SigilNest-<version>-linux-<arch>.AppImage` |
| Debian | `sigilnest_<debversion>_<debarch>.deb` |
| RPM | `sigilnest-<rpmversion>-<pkgrel>.<rpmarch>.rpm` |
| Arch | `sigilnest-<archver>-<pkgrel>-<arch>.pkg.tar.zst` (`sigilnest-bin` variants allowed) |
| Flatpak | `com.sigilnest.launcher-<version>-<arch>.flatpak` |
| Checksums | `SigilNest-<version>-linux-<arch>-SHA256SUMS.txt` |

Every artifact gets a line in the per-arch combined checksum file
`SigilNest-<version>-linux-<arch>-SHA256SUMS.txt` in the output directory,
sorted by filename with mode 0644: `<64-hex>  <filename>`. Update it through
`linux_merge_checksum <out-dir> <artifact>` (flock + atomic replace) so
concurrent format builds never clobber each other's lines.

Format-specific package recipes live under `packaging/linux/<format>/`:
`portable/`, `appimage/`, `debian/`, `rpm/`, `arch/sigilnest/` (source
PKGBUILD) and `arch/sigilnest-bin/` (binary PKGBUILD), `flatpak/`, `desktop/`,
`docker/`.

## Desktop and icon resources

Single source of truth: `packaging/linux/desktop/`. `linux_copy_desktop_assets`
copies these files plus the original icon assets (`ui/assets/sigilnest-app-icon.svg`
installed as `com.sigilnest.launcher.svg`, `assets/branding/png/sigilnest-<N>.png`
installed under `hicolor/<N>x<N>/apps/com.sigilnest.launcher.png`). Packaging
scripts must not invent alternative desktop entries or replace artwork.

Desktop `Exec=sigilnest gui`; AppImage/Flatpak may adapt `Exec` for their
sandbox/AppRun model while preserving the same identity, icon and categories.

## Logging, reports, errors

Source `scripts/linux/common.sh` at the top of every script (after
`set -euo pipefail`). Use `linux_info`, `linux_pass`, `linux_fail`,
`linux_skip`, `linux_warn`, `linux_die`. Test output lines are
`[PASS] <name>: <detail>`, `[FAIL] ...`, `[SKIP] ...` and end with
`Summary: N passed, M failed, K skipped`. If `SIGILNEST_LINUX_REPORT` is set,
append the same lines to that file. Tests exit non-zero when any `[FAIL]`
occurred. Never print secrets, tokens, real account IDs or the owner's raw
HOME path; use `linux_redact`.

## Cleanup and isolation

- Temporary work dirs: `linux_workdir <prefix>` (registered for EXIT cleanup).
- Never write to `/usr`, `/etc`, the user's real data directory, real
  Minecraft directories, real keyrings, or the host package database.
- Install/lifecycle tests run inside disposable containers or the unprivileged
  rootfs harness (`scripts/linux/lib/rootfs.sh`) with a synthetic HOME and
  XDG dirs. Never mount the host HOME or Docker socket.
- Host-side tests use `--data-dir`/`SIGILNEST_DATA_DIR` under a temp dir.

## Container backends

`scripts/linux/test-linux-local.sh` selects the first working backend:

1. `docker` (requires a running daemon and socket access)
2. `podman` (rootless)
3. `rootfs` (`bwrap`-based unprivileged rootfs harness, no daemon needed)

Distribution images are pinned by digest in `scripts/linux/lib/images.lock`.
The harness must never call `docker system prune`, delete unrelated resources,
or use privileged containers/host networking by default.

## Flatpak identity and permissions

- App ID: `com.sigilnest.launcher`
- Runtime/SDK: `org.freedesktop.Platform` / `org.freedesktop.Sdk` 26.08
  (24.08 reached EOL in 2026-09)
- Finish args are least-privilege and every extra permission must be
  documented with justification in `docs/LINUX-PACKAGING.md`.

## Required verification per format

Each format provides `scripts/linux/build-<fmt>.sh` and
`scripts/linux/test-<fmt>.sh` (or the shared lifecycle test) that can run
against an already built artifact with `--artifact <path>` or in a clean
container/rootfs. Validators (`lintian`, `rpmlint`, `namcap`,
`desktop-file-validate`, `appstreamcli`) must run where available; if a tool
cannot run in the current environment, record `[SKIP]` with the exact reason,
never a silent pass.
