# Linux packaging and developer guide

This document describes how SigilNest Linux distribution artifacts are built,
packaged, verified, and released. End-user installation instructions are in
[docs/LINUX.md](LINUX.md); testing procedures are in
[docs/TESTING-LINUX.md](TESTING-LINUX.md); the milestone verification record is
in [docs/AUDIT-M4.4.4.md](AUDIT-M4.4.4.md).

## 1. Contract and layout

The shared interface for every format is
[`packaging/linux/common/CONTRACT.md`](../packaging/linux/common/CONTRACT.md)
(owned by the lead together with `scripts/linux/common.sh`). All packaging
and test scripts source `scripts/linux/common.sh` and use its helpers.

Repository layout:

| Path | Purpose |
| --- | --- |
| `packaging/linux/common/CONTRACT.md` | Shared identity, version/arch naming, baseline, staged tree, artifact names, checksum, isolation, and verification contract |
| `packaging/linux/desktop/` | Single source of truth for `com.sigilnest.launcher.desktop` and `com.sigilnest.launcher.metainfo.xml` |
| `packaging/linux/portable/README.md` | Portable archive README (also installed in the archive) |
| `packaging/linux/appimage/AppRun` | Relocation-safe AppImage entrypoint (defaults to `gui`, forwards CLI args) |
| `packaging/linux/debian/` | `control.in`, `copyright` (DEP-5), `lintian-overrides`, man pages |
| `packaging/linux/rpm/sigilnest.spec` | RPM spec (prebuilt payload, no compilation) |
| `packaging/linux/arch/sigilnest/` | Source PKGBUILD pinned to `v0.1.0-alpha.3` (AUR-ready), `.SRCINFO`, local desktop/metainfo copies |
| `packaging/linux/arch/sigilnest-bin/` | Binary PKGBUILD installing the staged tree, `.SRCINFO` |
| `packaging/linux/arch/arch-rootfs.sh` | Shared Arch rootfs helpers (pacman config, checksum locking, result parsing) |
| `packaging/linux/flatpak/` | Manifest template/render, `lib.sh`, README with runtime/permission rationale |
| `packaging/linux/docker/` | Pinned distro Dockerfiles (`test`/`build` targets) and `install-rust.sh` |
| `scripts/linux/build-*.sh` | Per-format builders and shared baseline builder |
| `scripts/linux/test-*.sh` | Per-format/runtime/Java/keyring/desktop/lifecycle tests |
| `scripts/linux/audit-packages.sh` | Defensive artifact/content/ELF audit (does not execute artifacts) |
| `scripts/linux/test-linux-local.sh` | Local orchestrator selecting Docker/Podman/rootfs |
| `scripts/linux/lib/` | `images.lock`, `rootfs.sh` (bwrap harness), `appimage-tools.sh` |
| `scripts/linux/docker/` | Docker/Podman image build, clean container run, log collection |
| `scripts/linux/ci/` | Workflow helpers (download, verify, finalize, lifecycle, Flatpak build, baseline check) |
| `scripts/release/` | Dry-run release preparation, fixtures, reproducibility check, self-tests |
| `packaging/release/` | Artifact matrix, manifest schema, release-notes template, README |
| `tests/linux/` | Synthetic lifecycle fixtures and shared lifecycle/user-check libraries |
| `.github/workflows/linux.yml` | Linux Distribution workflow |
| `.github/workflows/release.yml` | Opt-in release dry-run workflow |

## 2. Build baseline, toolchain, and glibc floor

| Field | Value |
| --- | --- |
| Release version | `0.1.0` (`[package] version` in `Cargo.toml`) |
| Build baseline | Ubuntu 22.04 (`ubuntu2204`), glibc **2.35** |
| Rust toolchain | **1.101.0** (MSRV for source builds remains 1.95) |
| Target triples | `x86_64-unknown-linux-gnu`, `aarch64-unknown-linux-gnu` |
| Binary dependencies | `libfontconfig.so.1`, `libgcc_s.so.1`, `libm.so.6`, `libc.so.6`, loader |
| Max GLIBC symbol version | `GLIBC_2.35` |
| Binaries | `usr/bin/sigilnest` (CLI + `gui`), `usr/bin/sigilnest-gui` (GUI-only), both ~44 MB stripped |

`scripts/linux/build-linux.sh` builds inside an isolated Ubuntu 22.04 rootfs
by default (using the host's pinned rustup toolchain bind-mounted read-only),
passing `--remap-path-prefix` for the Cargo home, target directory,
repository, and toolchain paths so no developer/home/repository/container
build paths are embedded in the binaries. `--baseline host` is a
development-only shortcut and produces binaries requiring the host glibc; it
must not be used for distributable packages.

Version source of truth and conversions (`scripts/linux/common.sh`):

1. `SIGILNEST_VERSION` environment override (release/CI builds).
2. Otherwise `[package] version` in `Cargo.toml`.
3. The Rust build receives `SIGILNEST_PACKAGE_VERSION=$version`.

| Format | Helper | Example `0.1.0-alpha.4` |
| --- | --- | --- |
| Upstream / tar / AppImage / Flatpak | `linux_version` | `0.1.0-alpha.4` |
| Debian | `linux_version_deb` | `0.1.0~alpha.4` |
| RPM | `linux_version_rpm` | `0.1.0~alpha.4` |
| Arch `pkgver` | `linux_version_arch` | `0.1.0alpha.4` |

`SIGILNEST_PKGREL` overrides the package release (default `1`).

Architecture naming:

| Canonical | Debian | RPM | Arch | Flatpak | Target |
| --- | --- | --- | --- | --- | --- |
| `x86_64` | `amd64` | `x86_64` | `x86_64` | `x86_64` | `x86_64-unknown-linux-gnu` |
| `aarch64` | `arm64` | `aarch64` | `aarch64` | `aarch64` | `aarch64-unknown-linux-gnu` |

Unsupported architectures fail with a clear error.

## 3. Staged release tree and build flow

`scripts/linux/build-linux.sh` produces one shared staged tree per
architecture and one `build-info` file:

```text
dist/linux/stage/<arch>/
  usr/bin/sigilnest
  usr/bin/sigilnest-gui
  usr/share/applications/com.sigilnest.launcher.desktop
  usr/share/metainfo/com.sigilnest.launcher.metainfo.xml
  usr/share/icons/hicolor/scalable/apps/com.sigilnest.launcher.svg
  usr/share/icons/hicolor/{16,24,32,48,64,128,256,512}x*/apps/com.sigilnest.launcher.png
  usr/share/doc/sigilnest/{LICENSE,THIRD-PARTY.md,README.md,LINUX.md}
dist/linux/build-info/<arch>.txt
```

`dist/linux/build-info/<arch>.txt` is `key=value` and records `version`,
`commit`, `arch`, `target`, `baseline`, `rustc`, `cargo`, `built_utc`,
`source_date_epoch`, `binary_sha256`, `binary_size`, `gui_binary_sha256`, and
`gui_binary_size`.

Format builders never run Cargo. Each calls `linux_stage_tree <arch> <dest>`
from `common.sh`, which copies the staged tree and re-applies the shared
desktop/icon/doc assets. `linux_copy_desktop_assets` installs the shared
desktop entry and metainfo, the original SVG icon
(`ui/assets/sigilnest-app-icon.svg` as `com.sigilnest.launcher.svg`), PNG icons
from `assets/branding/png/sigilnest-<N>.png`, `LICENSE`, `THIRD-PARTY.md`,
`README.md`, and `docs/LINUX.md` when present.

Output directories (all under git-ignored `dist/`):

- `dist/linux/build/` — intermediate per-format work directories
- `dist/linux/out/` — final artifacts (`SIGILNEST_OUT_DIR` overrides)
- `dist/linux/reports/` — logs and local verification summaries
- `dist/linux/stage/<arch>/` — shared staged tree
- `dist/linux/build-info/<arch>.txt` — build metadata
- `dist/linux/cache/` — build/rootfs/AppImage tool caches
- `dist/linux/rootfs/<name>/` — extracted pinned rootfs images

## 4. Artifact names and checksum policy

| Format | Filename |
| --- | --- |
| Portable | `SigilNest-<version>-linux-<arch>.tar.gz` |
| AppImage | `SigilNest-<version>-linux-<arch>.AppImage` |
| Debian | `sigilnest_<debversion>_<debarch>.deb` |
| RPM | `sigilnest-<rpmversion>-<pkgrel>.<rpmarch>.rpm` |
| Arch binary | `sigilnest-bin-<archver>-<pkgrel>-<arch>.pkg.tar.zst` |
| Arch source (legacy pinned) | `sigilnest-<archver>-<pkgrel>-<arch>.pkg.tar.zst` |
| Flatpak | `com.sigilnest.launcher-<version>-<arch>.flatpak` |
| Combined checksums | `SigilNest-<version>-linux-<arch>-SHA256SUMS.txt` |

Checksum policy:

- One combined per-arch checksum file in the output directory, sorted by
  filename, `<64-hex>  <filename>`, mode `0644`.
- All builders update it through `linux_merge_checksum <out-dir> <artifact>`
  (or the equivalent locked helper), which takes an exclusive `flock` on
  `<out-dir>/.sigilnest-sha256sums.lock`, replaces only the entry for the same
  filename, preserves other formats' entries, writes to a same-directory
  temporary file, `chmod 0644`, and atomically renames. This makes concurrent
  format builds safe (`test-linux-local.sh` defaults to `--jobs 2`).
- Internal checksums: portable archive `SHA256SUMS` (every file except the
  checksum file), Debian `DEBIAN/md5sums`, Arch `.MTREE`, Flatpak OSTree
  objects. The combined outer checksum file is the release verification
  artifact.
- `scripts/linux/ci/finalize-artifacts.sh` verifies the combined checksum
  file covers every expected artifact for the arch, is sorted and mode 0644,
  and contains no missing/unsafe entries.

Reproducibility: the portable tarball uses deterministic tar metadata
(`--sort=name`, `--owner=0`, `--group=0`, `--numeric-owner`, fixed `--mtime`
from `SOURCE_DATE_EPOCH` or the recorded build time, GNU format) and `gzip -n`.
Rust binaries, RPM (`.comment` stripped), AppImage, Flatpak, and Arch packages
are not byte-for-byte reproducible; see
[packaging/release/README.md](../packaging/release/README.md) and
[docs/RELEASE-PREPARATION.md](RELEASE-PREPARATION.md).

## 5. Scripts reference

Every script sources `scripts/linux/common.sh` after `set -euo pipefail`, emits
`[PASS]`/`[FAIL]`/`[SKIP]`/`[WARN]` lines ending with
`Summary: N passed, M failed, K skipped`, exits non-zero on any `[FAIL]`, and
supports `--help`. `SIGILNEST_LINUX_REPORT` appends the same lines to a report
file. `linux_redact` removes work directories, `$HOME`, and
`SIGILNEST_MINECRAFT_ACCESS_TOKEN` from output.

### 5.1 Builders

| Script | Options | Notes |
| --- | --- | --- |
| `build-linux.sh` | `--arch <x86_64\|aarch64\|host>`, `--baseline <ubuntu2204\|host>`, `--force` | Builds the staged baseline in the Ubuntu 22.04 rootfs (default) or host; writes `stage/` and `build-info/`. Reuses an up-to-date stage unless `--force` or `SIGILNEST_REBUILD=1`. |
| `build-portable.sh` | `--arch <arch>` | Builds the relocatable `tar.gz` from the staged tree with deterministic tar/gzip metadata, root-level docs, `build-info.txt`, internal `SHA256SUMS`, and sibling checksum entry. |
| `build-appimage.sh` | `--arch <arch>` | Builds the AppDir from the staged tree + `AppRun` + root metadata, uses pinned `appimagetool` 1.9.1 and type2-runtime 20251108, writes the AppImage and merges its checksum. |
| `build-deb.sh` | `--arch`, `--output-dir`, `--version` | Runs `dpkg-deb` in the Ubuntu 22.04 rootfs; computes `Depends` via `dpkg-shlibdeps` (fallback `libc6 (>= 2.35), libfontconfig1, libfreetype6, libgcc-s1`); runs lintian when available; writes `DEBIAN/md5sums`; no maintainer scripts. |
| `build-rpm.sh` | `--arch`, `--output-dir`, `--version` | Runs `rpmbuild` in the Fedora 45 rootfs from `packaging/linux/rpm/sigilnest.spec` (prebuilt payload, ELF auto-requires, no scriptlets). |
| `build-arch.sh` | `--arch <x86_64\|host>`, `--output-dir`, `--version`, `--source` | Runs `makepkg` as uid 1000 in the Arch rootfs. Default builds `sigilnest-bin` from the staged tree; `--source` builds the source PKGBUILD pinned to `v0.1.0-alpha.3`. Verifies `.PKGINFO`, `.BUILDINFO` path sanitization, file set/modes, and binary hashes. |
| `build-flatpak.sh` | `--arch`, `--output-dir`, `--version` | Renders the manifest template, copies the staged tree as local `type: dir` sources, builds with host `flatpak-builder` or inside the Ubuntu 24.04 rootfs, validates manifest/desktop/metainfo, writes the bundle, merges checksum under `flock`. |

### 5.2 Tests and audit

| Script | Options | Scope |
| --- | --- | --- |
| `test-portable.sh` | `--artifact <path>`, `--arch <arch>` | Archive checksums/layout/modes, ELF arch, no developer paths/RPATH, CLI with isolated HOME/XDG, read-only app dir, data preservation, portable mode/marker. |
| `test-appimage.sh` | `--artifact <path>` | Checksum, ELF, runtime requirements, extraction, AppRun CLI/GUI/isolation/relocation/Unicode-space/read-only, FUSE direct run (SKIP if unavailable), `--appimage-extract-and-run` fallback. |
| `test-deb.sh` | `--artifact`, `--distros "<list>"` (default `debian12 ubuntu2204 ubuntu2404 ubuntu2604`) | Clean-rootfs install as fake root, metadata/path/mode checks, unprivileged runtime, removal/purge data preservation, version upgrade ordering. |
| `test-rpm.sh` | `--artifact`, `--arch` | Clean Fedora 45/44 rootfs install, metadata, runtime, removal, upgrade; rpmlint. RHEL/Rocky/Alma/openSUSE not tested. |
| `test-arch.sh` | `--artifact`, `--arch <x86_64\|host>`, `--source`, `--skip-source-build` | Arch rootfs install, `.PKGINFO`/`pacman -Qi/-Ql/-Qk`, dependencies, `ldd`/NEEDED, desktop/metainfo, namcap, CLI/data checks; source PKGBUILD validation and bounded source build (`SIGILNEST_ARCH_SOURCE_TIMEOUT`, default 1800s; `SIGILNEST_ARCH_SOURCE_ARTIFACT` can supply a prebuilt source package). |
| `test-flatpak.sh` | `--artifact <path>` | Manifest/finish-args strict allowlist, desktop/metainfo, checksum, bundle contents, isolated install, CLI/offline account, isolated keyring (`dbus-run-session` + `gnome-keyring-daemon`), optional managed Java (`SIGILNEST_FLATPAK_TEST_NETWORK=1`), headless GUI, reinstall/upgrade/removal, data preservation under `~/.var/app/com.sigilnest.launcher`. |
| `test-desktop.sh` | — | Desktop entry keys/unsupported keys, `desktop-file-validate`, AppStream metainfo + `appstreamcli validate --no-net` in an ubuntu2404/debian13 rootfs, icon identity/sizes against original assets, staged layout/Exec resolution, isolated headless Sway GUI (app_id/title, close, sizes 900x620–1920x1080, scaling 100/125/150/200%, dark/light/system persistence). |
| `test-runtime.sh` | `--arch`, `--distros "<list>"` (default `ubuntu2204 ubuntu2404 ubuntu2604 debian12 debian13 fedora45 fedora44 archlinux`) | ELF audit (PIE, NX, RELRO, RPATH, NEEDED, max GLIBC, ldd, embedded paths) and clean-rootfs execution (`--help`, `version`, `self-test`, `accounts status`) as uid 1000 with `/repo` unmounted. |
| `test-java.sh` | `--arch` | Host JDK discovery (SKIP absent majors), fake JDK fixture (`java set`, `--java`, `java auto`), one bounded live Adoptium Temurin 21 install with marker/SHA-256/permission/probe/arch verification, healthy repair, corruption detection/repair via a local captured archive, removal and override cleanup. Network bounded by 30s HTTP / 240s download / 1 retry. |
| `test-keyring.sh` | `--arch` | No-DBus and dead-bus graceful errors, release binary ignores `SIGILNEST_KEYRING_TEST_DIR`, disposable `dbus-run-session` + `gnome-keyring-daemon` roundtrip in isolated HOME/XDG/control dir. No live Microsoft login. |
| `test-lifecycle.sh` | `--format <portable\|deb\|rpm\|arch\|appimage\|flatpak\|all>`, `--artifact`, `--distro` | Shared install/lifecycle/regression QA using synthetic fixtures (`tests/linux/fixtures`), user-data preservation, legacy migration, upgrades/removal. Missing artifacts/tooling are `[SKIP]` with the exact reason. |
| `test-linux-local.sh` | `--all`, `--quick`, `--deb`, `--rpm`, `--arch`, `--appimage`, `--portable`, `--flatpak`, `--desktop`, `--jobs N` (default 2), `--output`, `--keep-failed`, `--no-build`, `--backend <auto\|docker\|podman\|rootfs>` | Orchestrates format tests, selects backend, reuses/rebuilds the staged baseline once, writes `summary.json`/`summary.txt`, per-format logs, rootfs fetch log. |
| `audit-packages.sh` | `--dir <dir>`, `--artifact <path>`, `--no-rootfs` | Defensive audit without executing artifacts: checksum format/coverage/stale/path traversal, archive safety, credential/dev-path/content scan, package metadata/maintainer scripts, public client ID presence, ELF properties, desktop `Exec`, Flatpak finish-args allowlist. Uses cached rootfs tools for RPM/Flatpak inspection when needed. |

`test-linux-local.sh` format selection: `--all` = portable appimage deb rpm
arch flatpak desktop; `--quick` = portable appimage (with `--deb` limits
Debian to `ubuntu2204`); `--deb` covers `debian12 debian13 ubuntu2204
ubuntu2404 ubuntu2604`; `--rpm` covers `fedora45 fedora44`; `--arch` covers
`archlinux`.

### 5.3 CI helpers (`scripts/linux/ci/`)

| Script | Purpose |
| --- | --- |
| `verify-binary-baseline.sh` | Verifies staged binary arch, `build-info` fields/hashes, max GLIBC <= 2.35, and absence of `/home`, `/root`, `/work/`, `/repo/` build paths. |
| `build-flatpak.sh` | Wraps Flatpak build with retries (`--attempts`, default 3) and `--allow-unavailable-runtime` for aarch64 to record a `[SKIP]` instead of failing. |
| `run-lifecycle.sh` | Runs `test-lifecycle.sh` for portable, appimage, deb, rpm, and x86_64 arch artifacts in the package job. |
| `finalize-artifacts.sh` | Verifies the combined checksum file for expected artifacts, sorted order, mode 0644, and safe entries. |
| `download-artifacts.sh` | Downloads this run's artifacts via the GitHub artifacts API using `GITHUB_TOKEN` (read-only `actions: read`). |
| `verify-artifacts.sh` | Independent verification of downloaded artifacts: magic bytes, checksum files, extraction, CLI self-test/accounts status, `.deb` install, `audit-packages.sh`, report. |

## 6. Desktop and AppStream assets

Single source of truth: `packaging/linux/desktop/`.

- `com.sigilnest.launcher.desktop`: `Type=Application`,
  `Name=SigilNest`, `Exec=sigilnest gui`, `TryExec=sigilnest`,
  `Icon=com.sigilnest.launcher`, `Terminal=false`, `Categories=Game;`,
  `StartupNotify=true`, `StartupWMClass=com.sigilnest.launcher`. No
  `MimeType`, `DBusActivatable`, or `X-*` keys. Validated with
  `desktop-file-validate` (exit 0).
- `com.sigilnest.launcher.metainfo.xml`: AppStream ID
  `com.sigilnest.launcher`, `launchable type="desktop-id"`, `provides/binary
  sigilnest`, license metadata, release `0.1.0`. Validated with
  `appstreamcli validate --no-net` in a rootfs.
- Icons: `ui/assets/sigilnest-app-icon.svg` installed as
  `hicolor/scalable/apps/com.sigilnest.launcher.svg`; PNGs 16, 24, 32, 48,
  64, 128, 256, 512 from `assets/branding/png/sigilnest-<N>.png` installed
  under `hicolor/<N>x<N>/apps/com.sigilnest.launcher.png`. The 1024px source
  is intentionally not staged.
- Window identity: `slint::set_xdg_app_id("com.sigilnest.launcher")` sets the
  Wayland `app_id` / X11 `WM_CLASS`; `StartupWMClass` matches.
- AppImage `AppRun` adapts execution (`Exec` inside the AppDir), preserving
  the same identity/icon/categories; Flatpak uses the shared desktop entry
  unchanged with `command: sigilnest`.

Packaging scripts must not invent alternative desktop entries or replace
artwork. The Arch source PKGBUILD keeps local copies of the desktop/metainfo
files because the pinned `v0.1.0-alpha.3` tag predates
`packaging/linux/desktop/`; `test-arch.sh` verifies they are byte-identical to
the shared source.

## 7. Flatpak permissions and Flathub readiness

App ID `com.sigilnest.launcher`; runtime/SDK `org.freedesktop.Platform//26.08`
and `org.freedesktop.Sdk//26.08` (24.08 reached EOL in 2026-09). The manifest
uses local `type: dir` sources only; the build is offline once the runtime/SDK
is present. `strip: false` and `no-debuginfo: true` preserve the prebuilt
binaries byte-for-byte.

Finish args (strict allowlist enforced by `packaging/linux/flatpak/lib.sh`
and `scripts/linux/test-flatpak.sh`; any addition fails closed):

| Finish arg | Justification | Security impact / narrower alternative |
| --- | --- | --- |
| `--share=network` | Minecraft metadata/libraries/assets, Fabric/Quilt/Forge/NeoForge loaders, managed Adoptium Temurin Java, Microsoft device-code/OAuth token requests. | Shared network namespace only; no host filesystem or bus access. Offline mode still works without network. |
| `--share=ipc` | X11 `MIT-SHM` when the `fallback-x11` socket is used; some GPU/GL paths. | Shared IPC namespace; no filesystem/device access by itself. Wayland-only would avoid it, but X11 fallback needs it. |
| `--socket=wayland` | Native Wayland window, input, clipboard for the Slint GUI and Minecraft. | Wayland socket only. |
| `--socket=fallback-x11` | X11 fallback when no Wayland compositor is available. | X11 socket only in the fallback case. |
| `--device=dri` | DRI render nodes for Mesa/GL/Vulkan paths (GUI and Minecraft). | Only DRI render nodes; no input/USB/KVM/arbitrary devices. |
| `--socket=pulseaudio` | Audio output through host PulseAudio/PipeWire-Pulse. | Audio socket only. |
| `--talk-name=org.freedesktop.secrets` | Narrow Secret Service bus name for Microsoft token storage (pure-Rust zbus). | Only that bus name, not full session bus access; full `--socket=session-bus` was rejected as overbroad. |

Not requested: host/home filesystems, persistent paths, system bus, full
session bus, `--device=all`, `--talk-name=*`, `--own-name=*`, user-specific
`--filesystem=/home/<user>`, or `--talk-name=org.freedesktop.Flatpak`. The
installed bundle metadata is checked to match the approved `[Context]` and
`[Session Bus Policy]` sets exactly.

Runtime commits used by the local build (branch refs are mutable):
`org.freedesktop.Platform//26.08` commit
`55c0997eecae4eeeb6701b6f95c830388eee17280bb4d9e48f5e50368200188b` and
`org.freedesktop.Sdk//26.08` commit
`70c90e913d4355dc4295e354e5ea9e163317782fbbf9795ece52f96079637dce`
(2026-12-02). The manifest pins the supported branch, not a commit; pin
commits locally if reproducible builds are required.

Sandbox limitations: host JDKs hidden (use managed Java under app data),
import/export limited to sandbox paths or the portal file chooser, gamepads
not exposed, links open via the desktop portal.

**Flathub readiness: not eligible as packaged.** Flathub builds from public
source in a network-disabled sandbox and does not accept prebuilt release
binaries. A future submission needs a source manifest building from the
public tag/archive with checksums, the Rust SDK extension and vendored Cargo
crates (`--offline`/`--locked`), build/runtime dependency verification against
the Freedesktop SDK, `x-checker-data`, AppStream screenshots (`<screenshots>`
currently absent), and Flathub review of app ID ownership, licenses under
`/app/share/licenses/com.sigilnest.launcher/`, and finish args. The current
bundle is for local/self-hosted distribution and CI.

## 8. Arch Linux and AUR readiness

- `sigilnest-bin` (`pkgver=0.1.0`) installs the staged tree via
  `SIGILNEST_STAGE`: `sigilnest`, `sigilnest-gui`, desktop/metainfo, SVG + 8
  PNG icons, `LICENSE`/`README.md`/`THIRD-PARTY.md`. Depends:
  `glibc>=2.35`, `fontconfig`, `hicolor-icon-theme`; `provides`/`conflicts`
  with `sigilnest`. It is a local/CI binary recipe: publishing it to the AUR
  requires a released binary tarball URL and `source`/`sha256sums` entries.
- `sigilnest` (source package) is AUR-ready: upload `PKGBUILD`, `.SRCINFO`,
  `com.sigilnest.launcher.desktop`, and `com.sigilnest.launcher.metainfo.xml`
  from `packaging/linux/arch/sigilnest/`. It is pinned to
  `v0.1.0-alpha.3` (`pkgver=0.1.0alpha.3`), downloads the GitHub tag tarball
  (SHA-256 verified by makepkg), builds with
  `cargo build --locked --release --bins`, installs the Rune runtime files
  under `/usr/share/sigilnest/rune/` (needed by that older tag), and declares
  `depends=('glibc' 'fontconfig' 'hicolor-icon-theme')` because it links
  against Arch's own glibc (observed `GLIBC_2.43` floor). It is not part of
  the 0.1.0 release set.
- Both packages are unsigned; local installs rely on
  `LocalFileSigLevel = Optional`. Release signing would use `makepkg --sign`.
- Both are `arch=('x86_64')`; Arch Linux official ARM64 is not supported and
  the `archlinux` rootfs image has no arm64 manifest.
- `test-arch.sh` validates both PKGBUILDs (`bash -n`, `makepkg
  --printsrcinfo` vs committed `.SRCINFO`, `namcap PKGBUILD`, local
  desktop/metainfo byte-identity), installs and checks the package, and runs a
  bounded source build into a private temp directory (never
  `dist/linux/out/`).

## 9. Container and rootfs test harness

`scripts/linux/test-linux-local.sh` selects the first working backend:

1. `docker` — requires a running daemon and socket access.
2. `podman` — rootless.
3. `rootfs` — unprivileged `bwrap` rootfs harness, no daemon.

Distribution images are pinned by digest in `scripts/linux/lib/images.lock`
(`ubuntu2204`, `ubuntu2404`, `ubuntu2604`, `debian12`, `debian13`,
`fedora44`, `fedora45`, `archlinux`; index digest for Dockerfiles plus amd64
and arm64 manifest digests for the rootfs harness; `archlinux` has no arm64
manifest). `rootfs_fetch` verifies every layer SHA-256 before extraction.

Rootfs harness (`scripts/linux/lib/rootfs.sh`): runs each command in a user
namespace with `--unshare-user --unshare-pid --unshare-ipc --unshare-uts
--new-session --die-with-parent`, an isolated HOME, a read-only bind of the
repository at `/repo`, and a writable work directory at `/work`. Host HOME,
keyrings, SSH keys, Docker sockets, and real user data are never mounted.
Network is shared (`--share-net`) because dependency installation inside
disposable images needs it. The test binary is copied to `/work` and executed
with `/repo` unmounted where the script supports it, proving no repository
dependency.

Docker backend (`scripts/linux/docker/`): `build-image.sh` builds the pinned
image from `packaging/linux/docker/Dockerfile.<distro>` (`test` or `build`
target); `run-clean.sh` runs a disposable container with no `--privileged`,
no Docker socket mount, no host HOME/keyring mount, no host network, artifact
bind-mounted read-only, tmpfs `/tmp` with `nosuid,nodev`, `no-new-privileges`,
`--pids-limit=1024`, dropped capabilities plus only package-install
essentials, and a `sigilnest.m444=1` label checked before removing the exact
container; `collect-logs.sh` copies logs/results. The harness never prunes
unrelated resources or uses privileged containers/host networking.

Environment note (current workstation): Docker daemon access is denied
(`permission denied` on `/var/run/docker.sock`, service inactive, no sudo
password) and rootless Podman fails because `newuidmap` lacks capabilities.
All local verification therefore used the `bwrap` rootfs backend. Dockerfiles
and helpers were statically validated (image pins match `images.lock`) but
not runtime-tested. To enable Docker, the owner must run:

```sh
sudo systemctl enable --now docker
sudo usermod -aG docker "$USER"
# then log out and back in (or run as root)
```

Rootless Podman needs working `newuidmap`/`newgidmap` (file capabilities or
setuid) and `/etc/subuid`/`/etc/subgid` entries, for example:

```sh
sudo usermod --add-subuids 100000-165535 --add-subgids 100000-165535 "$USER"
```

Rootfs notes: Fedora images ship read-only system directories; the harness
makes only local rootfs cache dirs writable for `dnf`. Arch pacman 7 uses
`DownloadUser = alpm` (uid 979), unmapped in the user namespace, so
`arch-rootfs.sh` writes a per-run `/work/pacman.conf` without `DownloadUser`
and `NoExtract`; `test-runtime.sh` does the equivalent for its disposable
install. `fakeroot` in the namespace cannot `chown` to unmapped ids, so the
Arch binary PKGBUILD copies with `cp -a --no-preserve=ownership`; makepkg
records root:root. Flatpak inside the rootfs runs as uid 1000 for nested
bubblewrap user namespaces.

## 10. Pinned tools and images

| Tool | Version / pin | Verification |
| --- | --- | --- |
| Rust toolchain | `1.101.0` | Installed via rustup; CI uses `dtolnay/rust-toolchain` pinned SHA |
| `rustup-init` (Docker build target) | `1.29.4` | Downloaded from `static.rust-lang.org`, SHA-256 verified by `packaging/linux/docker/install-rust.sh` (`x86_64` `dd881cd2...`, `aarch64` `62688ed6...`); no `curl \| sh` |
| `appimagetool` | `1.9.1` | SHA-256 pinned in `scripts/linux/lib/appimage-tools.sh` (`x86_64` `ed4ce84f0d9caff66f50bcca6ff6f35aae54ce8135408b3fa33abfc3cb384eb0`, `aarch64` `f0837e7448a0c1e4e650a93bb3e85802546e60654ef287576f46c71c126a9158`) |
| AppImage `type2-runtime` | `20251108` | SHA-256 pinned (`x86_64` `2fca8b443c92510f1483a883f60061ad09b46b978b2631c807cd873a47ec260d`, `aarch64` `00cbdfcf917cc6c0ff6d3347d59e0ca1f7f45a6df1a428a0d6d8a78664d87444`) |
| Freedesktop runtime/SDK | `26.08` | Installed from Flathub; resolved commits recorded in bundle `manifest.json`; not build-time commit-pinned |
| Distro images | see `scripts/linux/lib/images.lock` | Index + amd64/arm64 manifest digests pinned; rootfs layers SHA-256 verified before extraction |
| GitHub Actions | pinned immutable SHAs | `actions/checkout` v7.0.1, `dtolnay/rust-toolchain` v1, `Swatinem/rust-cache` v2.9.3, `actions/upload-artifact` v7.0.2 |

Test-time packages (lintian, rpmlint, namcap, appstreamcli, desktop-file-utils,
dnf/apt/pacman packages, Flathub runtime) are installed from signed
distribution repositories at mutable versions inside disposable
environments; base images are digest-pinned. This is an accepted residual
risk documented in `docs/AUDIT-M4.4.4-SECURITY.md` (L-11).

## 11. CI workflow: Linux Distribution

`.github/workflows/linux.yml` (`name: Linux Distribution`):

Triggers:

- `workflow_dispatch` with boolean inputs `run_flatpak` (default `true`) and
  `run_lifecycle` (default `true`).
- `push` to `main` and `feature/m4.4.4-linux-distribution`.
- `pull_request` targeting `main`.
- Path filters: `packaging/linux/**`, `scripts/linux/**`, `scripts/release/**`,
  `.github/workflows/linux.yml`, `Cargo.toml`, `Cargo.lock`, `build.rs`,
  `src/**`, `rune/**`, `ui/**`, `assets/**`.

Permissions: `contents: read` and `actions: read` (for the artifacts API in
the verify job). No secrets, no write scopes, no `pull_request_target`,
`persist-credentials: false`, pinned action SHAs, concurrency group cancelling
superseded runs.

Jobs:

1. **`linux-package`** — matrix `x86_64` on `ubuntu-22.04` and `aarch64` on
   native `ubuntu-22.04-arm` (`fail-fast: false`, timeout 180 min). Verifies
   native arch and glibc 2.35, installs build/packaging deps and Rust 1.101.0,
   runs `cargo fmt --check`, Clippy `-D warnings`, `cargo test --locked`,
   prepares a repo-local `CARGO_HOME` (remapped), builds the baseline with
   `build-linux.sh --baseline host --force`, verifies ELF/GLIBC <= 2.35,
   runs `scripts/test-native-linux.sh`, builds portable/AppImage/deb/rpm,
   Arch binary (x86_64 only; aarch64 records a `[SKIP]`), Flatpak (skipped if
   `run_flatpak=false`; aarch64 uses `--allow-unavailable-runtime`), tests each
   format, runs desktop tests, lifecycle suite (`ci/run-lifecycle.sh`),
   finalizes checksums, uploads raw `archive: false` 14-day artifacts per
   format plus checksum and diagnostics, and writes a job summary.
2. **`linux-flatpak`** — `ubuntu-22.04`, x86_64 only; builds the baseline
   natively and builds/tests Flatpak inside the pinned Ubuntu 24.04 rootfs
   harness (flatpak/flatpak-builder 1.14.6, Freedesktop 26.08), isolated
   `FLATPAK_USER_DIR`/HOME/XDG, 3 attempts, uploads the bundle/checksum/logs.
   Skipped when `run_flatpak=false`. Ubuntu 24.04 runners restrict
   unprivileged user namespaces, which blocks bwrap/flatpak-builder.
3. **`linux-verify-artifacts`** — `ubuntu-24.04`, `needs: linux-package`.
   Downloads this run's artifacts through the GitHub artifacts API (read-only
   token), verifies magic bytes, checksum files, extraction, CLI self-test and
   `accounts status` (bundled client ID), installs the x86_64 `.deb`, runs
   `audit-packages.sh`, writes/upload a verification report and diagnostics,
   and cleans up.

Artifact names: `sigilnest-linux-<arch>-{portable,appimage,deb,rpm,arch,flatpak,checksums,diagnostics}`,
`sigilnest-linux-x86_64-flatpak` (+ diagnostics), and
`sigilnest-linux-verify-report` (+ diagnostics). All are raw files (not zipped)
with `retention-days` 14 (7 for diagnostics).

**Status:** hosted verified. Feature-branch `Linux Distribution` run `53033419685`
on commit `264dd92ccd14bf3107f5dcdae834925a258154b4` and integration run
`53097554621` on main merge commit `3af4ab9a03377b305daafd1dcb41c1a1fe8b12e1`
both passed all four jobs (`linux-x86_64-package`, native
`linux-aarch64-package`, `linux-x86_64-flatpak`, `linux-verify-x86_64`); the
verify report shows 485 passed, 0 failed, 0 skipped, and all 11 hosted Linux
artifacts from each run were independently downloaded and checksum-verified.
The integration push also passed baseline CI (`53097554684`), Windows
Distribution (`53097554708`) and macOS Distribution (`53097554611`); optional
Intel macOS was skipped and not dispatched. See [docs/CI.md](CI.md).

`.github/workflows/release.yml` is separate, `workflow_dispatch` only, and
dry-run only; see [docs/RELEASE-PREPARATION.md](RELEASE-PREPARATION.md).

## 12. Release preparation

Release automation is dry-run only (no tags, GitHub Releases, signing, or
publishing). See [docs/RELEASE-PREPARATION.md](RELEASE-PREPARATION.md) and
[packaging/release/README.md](../packaging/release/README.md). Summary:

- `scripts/release/prepare-release.sh --version 0.1.0 --commit <sha> --dry-run`
  collects artifacts, verifies checksums, metadata, versions, commits, and
  writes `release-manifest.json`, `SHA256SUMS`, `release-notes.md`, license
  inventory, SBOM, and `release-report.md`; fails closed and withholds outputs
  on any check failure.
- `scripts/release/test-prepare-release.sh` runs fixture and negative tests
  (mixed commits, corrupt checksums, duplicates, unknown/missing artifacts,
  optional Intel macOS pair, real-artifact gap).
- `scripts/release/check-reproducibility.sh` compares two portable rebuilds
  from the existing staged tree with a fixed `SOURCE_DATE_EPOCH`.
- The real-artifact dry-run against `dist/linux/out` fails closed with the
  accurate missing list (Linux aarch64 6, Windows 4, macOS arm64 2, optional
  Intel macOS 2) until those platform artifacts exist.

## 13. How to add a format

1. Add the format to `packaging/linux/common/CONTRACT.md` (identity,
   filename pattern, layout mapping, runtime dependencies) and to
   `packaging/release/artifact-matrix.json` if it is part of the release set.
2. Add `packaging/linux/<format>/` with the recipe/template and any
   format-specific assets. Reuse the shared desktop/metainfo/icons; do not
   fork them.
3. Add `scripts/linux/build-<format>.sh`:
   - source `scripts/linux/common.sh`; accept `--arch`, `--output-dir`,
     `--version`, `--help`;
   - build from `linux_stage_tree <arch> <dest>` (never rebuild Cargo);
   - write the artifact to `linux_out_dir` with the contract filename;
   - update the combined checksum via `linux_merge_checksum` (flock + atomic +
     mode 0644);
   - verify the artifact before returning.
4. Add `scripts/linux/test-<format>.sh` (or extend the lifecycle suite):
   - accept `--artifact <path>` and `--help`;
   - run install/run/removal checks in a disposable rootfs/container or
     isolated host directories, never host HOME/keyrings/package databases;
   - emit `[PASS]`/`[FAIL]`/`[SKIP]` with exact skip reasons and exit
     non-zero on failure;
   - validate metadata with available validators (`desktop-file-validate`,
     `appstreamcli`, lintian/rpmlint/namcap) and `[SKIP]` with the reason if
     unavailable.
5. Add the format to `scripts/linux/test-linux-local.sh` (format list,
   per-format dispatch, distro mapping, output notes) and to
   `scripts/linux/audit-packages.sh` checks (checksum coverage, content,
   metadata, permissions).
6. Add the format to `.github/workflows/linux.yml` (build, test, upload,
   `ci/finalize-artifacts.sh` expected list) and to
   `scripts/release/lib/artifacts.sh` / `artifact-matrix.json` if release
   relevant.
7. Document user install/upgrade/removal in `docs/LINUX.md`, packaging details
   and permissions in this file, tests in `docs/TESTING-LINUX.md`, and
   verification in `docs/AUDIT-M4.4.4.md`/subsequent audit.

## 14. Validation commands

```sh
# Syntax check all Linux packaging/test/release scripts
for f in scripts/linux/*.sh scripts/linux/ci/*.sh scripts/linux/docker/*.sh \
         scripts/linux/lib/*.sh scripts/release/*.sh scripts/release/lib/*.sh; do
  bash -n "$f"
done

# Baseline build and ELF/GLIBC verification
bash scripts/linux/build-linux.sh --arch x86_64 --force
bash scripts/linux/ci/verify-binary-baseline.sh --arch x86_64 --max-glibc 2.35

# Build all formats from the staged tree
bash scripts/linux/build-portable.sh --arch x86_64
bash scripts/linux/build-appimage.sh --arch x86_64
bash scripts/linux/build-deb.sh --arch x86_64
bash scripts/linux/build-rpm.sh --arch x86_64
bash scripts/linux/build-arch.sh --arch x86_64
bash scripts/linux/build-flatpak.sh --arch x86_64

# Quick and full local verification
bash scripts/linux/test-linux-local.sh --quick
bash scripts/linux/test-linux-local.sh --all

# Individual tests / audit / release dry-run
bash scripts/linux/test-desktop.sh
bash scripts/linux/test-runtime.sh
bash scripts/linux/test-java.sh
bash scripts/linux/test-keyring.sh
bash scripts/linux/audit-packages.sh
bash scripts/release/test-prepare-release.sh
bash scripts/release/prepare-release.sh --version 0.1.0 \
  --commit "$(git rev-parse HEAD)" --dry-run --fixture --output /tmp/sigilnest-release-dry-run
```
