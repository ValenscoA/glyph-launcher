# Arch Linux (Omarchy) packaging for SigilNest

First-class Arch Linux packaging for SigilNest, verified on x86_64 in the
pinned `archlinux` rootfs harness (`scripts/linux/lib/rootfs.sh`). Omarchy is
Arch-based, so these packages target Omarchy directly without any
Omarchy/Hyprland-specific changes.

## Files

| Path | Purpose |
| --- | --- |
| `packaging/linux/arch/sigilnest/PKGBUILD` | Source package `sigilnest`, pinned to the latest release tag `v0.1.0-alpha.3` (`pkgver=0.1.0alpha.3`). AUR-ready. |
| `packaging/linux/arch/sigilnest/.SRCINFO` | Generated with `makepkg --printsrcinfo`; validated by `test-arch.sh`. |
| `packaging/linux/arch/sigilnest/com.sigilnest.launcher.desktop` | Local AUR source; byte-identical copy of `packaging/linux/desktop/com.sigilnest.launcher.desktop` (the release tag predates that directory). |
| `packaging/linux/arch/sigilnest/com.sigilnest.launcher.metainfo.xml` | Local AUR source; byte-identical copy of `packaging/linux/desktop/com.sigilnest.launcher.metainfo.xml`. |
| `packaging/linux/arch/sigilnest-bin/PKGBUILD` | Binary package `sigilnest-bin`; installs the shared staged release tree (`linux_stage_tree`) passed via `SIGILNEST_STAGE`. |
| `packaging/linux/arch/sigilnest-bin/.SRCINFO` | Generated with `makepkg --printsrcinfo`. |
| `packaging/linux/arch/arch-rootfs.sh` | Shared rootfs helpers used by both scripts (pacman config, result parsing, checksum locking). |
| `scripts/linux/build-arch.sh` | Builds the binary or source package with `makepkg` as uid 1000 in the Arch rootfs, verifies the package, and updates the shared checksum file. |
| `scripts/linux/test-arch.sh` | Installs and exercises the package in the Arch rootfs, validates both PKGBUILDs, runs namcap/desktop-file-validate/appstreamcli, and attempts the source build with a bounded timeout. |

## Packages and versions

Arch `pkgver` uses `linux_version_arch` (`0.1.0-alpha.3` -> `0.1.0alpha.3`);
`vercmp` orders `0.1.0alpha.3 < 0.1.0alpha.4 < 0.1.0`. `pkgrel` defaults to
`1` (`SIGILNEST_PKGREL` overrides).

- `sigilnest-bin` (`pkgver=0.1.0`) installs the shared staged tree from
  `dist/linux/stage/x86_64` (`linux_stage_tree`): `sigilnest`,
  `sigilnest-gui`, desktop entry, AppStream metainfo, SVG + 8 PNG hicolor
  icons, and `LICENSE`/`README.md`/`THIRD-PARTY.md` under
  `/usr/share/doc/sigilnest/`.
  `provides=('sigilnest')`, `conflicts=('sigilnest')`.
- `sigilnest` (`pkgver=0.1.0alpha.3`) builds from the GitHub release tarball
  `https://github.com/ValenscoA/sigilnest/archive/v0.1.0-alpha.3.tar.gz`
  (SHA-256 `38adcb7cc59f08ab0d222b1ea7a50e950dd20592810c9fc69d5a3a60b4bc4151`,
  verified by makepkg) with `cargo build --locked --release --bins` and
  `SIGILNEST_PACKAGE_VERSION=$pkgver`. It installs `/usr/bin/sigilnest`
  (plus `/usr/bin/sigilnest-gui` if a future tag builds it), the desktop
  entry, metainfo, SVG + 8 PNG icons, Rune runtime files under
  `/usr/share/sigilnest/rune/`, `LICENSE` under `/usr/share/licenses/sigilnest/`,
  and `README.md` under `/usr/share/doc/sigilnest/`.
  `conflicts=('sigilnest-bin')`.
- The two packages are mutually exclusive in pacman via their
  `provides`/`conflicts` fields.
- Note that the source package builds the `v0.1.0-alpha.3` tag (which differs
  from the current `0.1.0` staged tree by design); the binary package carries
  the M4.4.4 staged tree.

### Dependencies

Runtime dependencies are intentionally different per package:

- `sigilnest-bin` (prebuilt on Ubuntu 22.04, glibc 2.35):
  `depends=('glibc>=2.35' 'fontconfig' 'hicolor-icon-theme')`.
  The staged binaries have `GLIBC_2.35` as their maximum symbol version.
- `sigilnest` (source build on Arch, glibc 2.44):
  `depends=('glibc' 'fontconfig' 'hicolor-icon-theme')`.
  A source build links against Arch's own glibc, so it cannot declare an
  artificial `glibc>=2.35` floor; the observed maximum symbol version of the
  Arch-built binary is `GLIBC_2.43` (Arch glibc 2.44). It is expected to run on
  Arch/Omarchy (glibc 2.44) but not on older-glibc distributions.
- `fontconfig` — `libfontconfig.so.1` is a direct `NEEDED` entry of both
  binaries (fontconfig pulls `freetype2`).
- `hicolor-icon-theme` — required for the installed hicolor icon hierarchy
  (flagged by namcap).

`libgcc_s.so.1` is a direct `NEEDED` entry provided by `libgcc`, which is part
of Arch's `base` and implicitly satisfied (namcap reports it as implicit).
There are no X11/Wayland/OpenGL link-time dependencies; Slint/winit resolves
display backends at runtime.

Source `makedepends`: `cargo` (virtual provide of `rust`), `rust`, `pkgconf`,
`freetype2`, `libxkbcommon`, `wayland`, `libx11`, `libxcursor`, `libxrandr`,
`libxi`, `mesa`. `base-devel` is required by `makepkg` itself (standard Arch
build environment) and is not listed. `fontconfig` is already in `depends` and
is not repeated in `makedepends` (namcap warns about the duplicate).

## Building

```bash
scripts/linux/build-arch.sh --arch x86_64            # sigilnest-bin from staged tree
scripts/linux/build-arch.sh --arch x86_64 --source   # sigilnest from release tag
scripts/linux/build-arch.sh --help
```

Both run `makepkg --noconfirm --cleanbuild` as uid 1000 inside the pinned
`archlinux` rootfs (`dist/linux/rootfs/archlinux`), never against the host
pacman database. The binary recipe needs `fakeroot`; the source recipe
installs `base-devel`, `rust` (Arch 1:1.101.0) and the build libraries into
the rootfs cache. The source build downloads crates from crates.io according
to the tag's `Cargo.lock` and uses the persistent `/home/tester/.cargo` cache
inside the rootfs.

Rootfs notes:

- `arch-rootfs.sh` writes a per-run `/work/pacman.conf` derived from the
  rootfs config with `DownloadUser` and `NoExtract` removed. `DownloadUser`
  cannot `chown` inside the unprivileged user namespace (pacman fails with
  "Invalid argument"), and `NoExtract = usr/share/doc/*` would hide package
  documentation from install tests. The rootfs itself is not modified.
- `fakeroot` in the user namespace cannot `chown` to unmapped ids, so the
  binary PKGBUILD copies the staged tree with `cp -a --no-preserve=ownership`;
  makepkg records package files as `root:root` (verified in `.MTREE` and on
  install).
- makepkg runs from a real `/build` directory staged inside the disposable
  rootfs (copied from the host work dir and removed afterwards), with
  `PKGDEST=/build/out`, `SRCDEST=/build/src`, `BUILDDIR=/build/build`. This
  keeps `.BUILDINFO` free of `/work/...` paths (verified by `build-arch.sh`
  and `test-arch.sh`).
- `build-arch.sh` verifies the resulting `.pkg.tar.zst` on the host: zstd/tar
  extraction, `.PKGINFO` fields (name/version/arch/license/url/depends/
  provides/conflicts, no install scriptlet), `.BUILDINFO` path sanitization,
  exact FHS file set, file modes (755 binaries, 644 data), and byte-for-byte
  binary hashes against the staged tree for `sigilnest-bin`.
- Artifacts are named `sigilnest-bin-<archver>-<pkgrel>-x86_64.pkg.tar.zst`
  or `sigilnest-<archver>-<pkgrel>-x86_64.pkg.tar.zst` and written to
  `dist/linux/out/` (or `--output-dir`). The shared
  `SigilNest-<version>-linux-x86_64-SHA256SUMS.txt` is updated atomically under
  `flock` (`.sigilnest-sha256sums.lock` in the output directory), preserving
  all other entries, with mode `0644`.
- For Arch, only the release `sigilnest-bin` binary package is kept in
  `dist/linux/out/` (alongside the shared `0.1.0` checksum file and other
  formats' release artifacts). Prerelease/upgrade test packages and source
  test builds are written to private temporary/output directories, never to
  `dist/linux/out/`.

## Testing

```bash
scripts/linux/test-arch.sh --arch x86_64
scripts/linux/test-arch.sh --artifact dist/linux/out/sigilnest-bin-0.1.0-1-x86_64.pkg.tar.zst
scripts/linux/test-arch.sh --source          # test sigilnest-0.1.0alpha.3-1-x86_64.pkg.tar.zst
scripts/linux/test-arch.sh --skip-source-build
```

`test-arch.sh` runs in the pinned `archlinux` rootfs and:

1. Validates both PKGBUILDs (`bash -n`, `makepkg --printsrcinfo` diff against
   committed `.SRCINFO`, `namcap PKGBUILD`, and that the local desktop/metainfo
   copies match `packaging/linux/desktop/`).
2. Installs the package with `pacman --config /work/pacman.conf -U --noconfirm`
   as fake root, then checks `.PKGINFO`, `pacman -Qi`, `pacman -Ql`, file
   modes/ownership, `pacman -Qk`/`-Qkk` (0 missing / 0 altered files),
   dependency resolution (`pacman -T`), `ldd`/`readelf` NEEDED coverage,
   `desktop-file-validate`, `appstreamcli validate --no-net`, and `namcap`.
3. Runs the installed `/usr/bin/sigilnest` as uid 1000 from `/work/empty-cwd`
   with isolated `HOME`/`XDG_*` under `/work`: `--help`, `version`/`--version`,
   `self-test`, `accounts status` (bundled ID
   `5754860b-7eec-470b-9c2f-87a49f5e1160`, source `bundled`, no token-like
   output), Unicode/space `--data-dir` and `XDG_DATA_HOME`, and a synthetic
   user data marker under `$XDG_DATA_HOME/sigilnest`.
4. For `sigilnest-bin`, builds `0.1.0-alpha.3`, `0.1.0-alpha.4` and `0.1.0`
   packages from the staged tree and verifies pacman upgrade ordering,
   reinstall, removal, file cleanup, and that synthetic user data survives
   removal.
5. For a binary target, attempts the source PKGBUILD build in the rootfs with
   a bounded timeout (`SIGILNEST_ARCH_SOURCE_TIMEOUT`, default 1800s) into a
   private temporary output directory (never `dist/linux/out/`), then runs the
   source package install/CLI/lifecycle suite. `SIGILNEST_ARCH_SOURCE_ARTIFACT`
   can point at a prebuilt source package for testing without rebuilding; the
   `--source` target also builds into a private temp directory unless
   `--artifact` is given.

Logs for namcap runs are written to `dist/linux/reports/arch-namcap-*.log`.

## Omarchy / Hyprland compatibility

- Omarchy is Arch-based; no Omarchy-specific or Hyprland configuration changes
  are required. The packages install only FHS files under `/usr`, with no
  pacman hooks, install scriptlets, conffiles, systemd units, or writes to
  user home directories.
- Desktop integration uses the single source of truth in
  `packaging/linux/desktop/`: `Exec=sigilnest gui`,
  `StartupWMClass=com.sigilnest.launcher`, `Icon=com.sigilnest.launcher`.
  Slint sets the XDG app ID `com.sigilnest.launcher` at runtime; the hicolor
  icon names match the desktop entry.
- The binaries link only `libfontconfig`, `libgcc_s`, `libm`, `libc` and the
  dynamic loader. Wayland/X11/winit backends are resolved at runtime, so no
  compositor-specific package dependency is needed.
- The headless rootfs cannot start a compositor or GUI; GUI launch itself is
  not verified by `test-arch.sh` (binary presence, `ldd`, desktop entry and
  metainfo are verified).

## AUR notes

- `sigilnest` is AUR-ready as a source package: upload `PKGBUILD`,
  `.SRCINFO`, `com.sigilnest.launcher.desktop` and
  `com.sigilnest.launcher.metainfo.xml` from
  `packaging/linux/arch/sigilnest/`. The desktop/metainfo files are local
  sources because the pinned tag predates `packaging/linux/desktop/`; if the
  single source of truth changes, update the copies and their `sha256sums`
  (both are verified by `test-arch.sh`).
- `sigilnest-bin` is a local/CI binary recipe that installs the shared staged
  tree via `SIGILNEST_STAGE`; it does not download a remote binary tarball.
  Publishing it to the AUR would require a released binary tarball URL and
  corresponding `source`/`sha256sums` entries.
- Packages are unsigned; local test installs rely on
  `LocalFileSigLevel = Optional`. Release signing would use `makepkg --sign`.
- `arch=('x86_64')` for both packages.

## Known gaps and limitations

- **Release tag lag / glibc floor:** the latest existing tag `v0.1.0-alpha.3`
  predates M4.4.4. That tag has only the `sigilnest` binary (no
  `sigilnest-gui`), loads Rune scripts from `/usr/share/sigilnest/rune/` (the
  source PKGBUILD installs them), ignores `SIGILNEST_PACKAGE_VERSION` in its
  `build.rs` (`sigilnest version` reports `0.1.0` from `Cargo.toml`), and has
  neither the bundled OAuth client ID nor `accounts status`. The source
  package tests record `[SKIP]` for the bundled-ID assertions with that exact
  reason; the binary package from the current staged tree passes all
  bundled-ID checks. Because the source package compiles on Arch against
  Arch's glibc 2.44 (observed `GLIBC_2.43` symbol floor), its dependency is
  unversioned `glibc`, not `glibc>=2.35`; `glibc>=2.35` applies only to the
  prebuilt `sigilnest-bin` package.
- **Source package upgrade chain:** the source package is pinned to the tag,
  so prerelease -> final upgrade ordering is tested with `sigilnest-bin`
  packages built from the same staged tree; the source suite tests
  install/reinstall/remove and user-data preservation only.
- **Source build requires network:** crates are fetched from crates.io per
  `Cargo.lock`; no vendored crate tarball is included.
- **namcap findings:** no errors. Warnings observed and recorded:
  `Unused shared library '/usr/lib64/ld-linux-x86-64.so.2'` (namcap false
  positive for the ELF interpreter) and `Dependency libgcc detected and
  implicitly satisfied` (libgcc is in Arch `base`).
- **Architecture:** official Arch Linux ARM is a separate project. The pinned
  `archlinux` rootfs image in `scripts/linux/lib/images.lock` has no arm64
  manifest; native aarch64 Arch packaging is **not verified**. Both PKGBUILDs
  declare `arch=('x86_64')`; `build-arch.sh` and `test-arch.sh` reject
  aarch64 with a clear error.
- **GUI:** not launched in the headless rootfs; see Omarchy compatibility.

## Verification record

Observed on x86_64 in the pinned `archlinux` rootfs (`makepkg 7.1.0`,
`namcap 3.6.0-3`, `glibc 2.44`):

- **Binary artifact (kept in `dist/linux/out/`):**
  `sigilnest-bin-0.1.0-1-x86_64.pkg.tar.zst`, 32,429,817 bytes,
  SHA-256 `6c77cd35feb4ca5ad9ae852addb7c6e8019465f72674278281e496e22f2855b2`.
  Shared checksum entry in `SigilNest-0.1.0-linux-x86_64-SHA256SUMS.txt`
  (mode 0644) matches.
- **Source artifact (test build in private `dist/linux/build/arch-source-verify/`,
  not kept in `dist/linux/out/`):**
  `sigilnest-0.1.0alpha.3-1-x86_64.pkg.tar.zst`, 15,965,342 bytes,
  SHA-256 `4d5c91702bfdbefa113c3f2cb6aa2d581665274217bf9b22191dea19dc43447e`.
  Built with `scripts/linux/build-arch.sh --arch x86_64 --source
  --output-dir dist/linux/build/arch-source-verify`; observed maximum symbol
  version `GLIBC_2.43`; `.BUILDINFO` records `builddir = /build/build` and
  `startdir = /build/pkgbuild` with no `/work` paths.
- **`scripts/linux/test-arch.sh` summary:** `124 passed, 0 failed, 2 skipped`.
  Skips: `archlinux-source:accounts-status` (tag `v0.1.0-alpha.3` predates the
  bundled client ID / `accounts status`) and
  `archlinux-source:upgrade-ordering` (source package is pinned to the tag;
  binary package covers prerelease -> final upgrades).
- **namcap:** package runs have no errors. Binary package: 3 warnings
  (`Unused shared library '/usr/lib64/ld-linux-x86-64.so.2'` for each binary,
  `Dependency libgcc detected and implicitly satisfied`). Source package:
  2 warnings (the same two categories). `namcap PKGBUILD` for both packages:
  no findings.
- **Other validators:** `desktop-file-validate` and
  `appstreamcli validate --no-net` pass for both packages; `pacman -Qkk`
  reports 0 altered files after install and reinstall.
- **Checksums and artifacts:** upgrade/test packages are built in private
  temporary directories; `dist/linux/out/` contains only the `0.1.0` binary
  package for Arch (plus the shared checksum file and other formats' release
  artifacts). No `0.1.0-alpha.3` test package or checksum file remains there.
