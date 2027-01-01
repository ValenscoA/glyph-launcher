# Testing Linux: automated distribution verification and manual native checks

This guide covers both automated Linux distribution verification (rootfs/
container matrices, per-format tests, runtime/Java/keyring tests, lifecycle
regression, security audit, release dry-run, hosted workflow) and manual
native Wayland/X11 verification. All automated checks use isolated temporary
HOME/XDG/data directories; your desktop session, real keyring, real instances,
and Minecraft data are never modified.

For the end-user guide see [docs/LINUX.md](LINUX.md); packaging internals are
in [docs/LINUX-PACKAGING.md](LINUX-PACKAGING.md); the milestone verification
record is in [docs/AUDIT-M4.4.4.md](AUDIT-M4.4.4.md).

## 1. Identify desktop, display, architecture, and dependencies

```bash
uname -s -r -m
echo "XDG_CURRENT_DESKTOP=${XDG_CURRENT_DESKTOP:-}"
echo "WAYLAND_DISPLAY=${WAYLAND_DISPLAY:-}"
echo "DISPLAY=${DISPLAY:-}"
ldd --version | head -n 1
```

On Wayland, verify the session is native or XWayland intentionally; on
Hyprland/Linux, do not switch the owner's live workspaces during automated
tests. For an isolated GUI run use a temporary headless Sway compositor (as
M4.3.1 and the M4.4.4 desktop/AppImage/Flatpak tests do) rather than taking
over the active desktop.

Runtime libraries: release binaries directly link `libc.so.6`, `libm.so.6`,
`libgcc_s.so.1`, `libfontconfig.so.1`, and the loader; `libfreetype.so.6`,
`libexpat.so.1`, `libpng16.so.16`, and the rest are transitive dependencies of
fontconfig. The GUI dynamically loads X11/Wayland/XKB/GL libraries through
Slint/winit at runtime; they are not in `NEEDED`. Build dependencies for Linux
CI are:

```bash
sudo apt-get update
sudo apt-get install -y --no-install-recommends \
  pkg-config libfontconfig1-dev libfreetype-dev \
  libxkbcommon-dev libwayland-dev libx11-dev libxcursor-dev \
  libxrandr-dev libxi-dev libgl1-mesa-dev
```

Check the built binary with `ldd target/release/sigilnest`; on Linux the
Slint/fontique stack links `libfontconfig.so.1` directly (and `libfreetype.so.6`
transitively via fontconfig) in addition to glibc. Missing runtime libraries
should be installed from distribution packages, not downloaded from untrusted
sources. CI artifacts for Linux target x86_64 or ARM64; do not run an ARM64
binary on x86_64 (or vice versa) unless intentionally using a compatible
emulator for investigation.

## 2. Automated local checks

From the repository checkout:

```bash
cargo fmt --check
cargo clippy --locked --all-targets -- -D warnings
cargo test --locked
cargo run --locked -- --data-dir /tmp/sigilnest-m441-selftest self-test
cargo build --locked --release
SIGILNEST_NATIVE_REPORT=/tmp/sigilnest-native-report-linux.txt \
  bash scripts/test-native-linux.sh target/release/sigilnest
```

The native smoke script verifies isolated Unicode/space paths, config init,
offline account lifecycle/world preservation, Java discovery/process spawn,
fixture offline planning, and Rune embedded resource discovery. Add `--gui`
when a display is available (or run inside an isolated headless Sway
compositor) to verify the window stays alive and exits on termination.

Download a CI artifact (if testing the packaged artifact rather than a local
build):

```bash
mkdir -p /tmp/sigilnest-ci /tmp/sigilnest-ci-extracted
gh api repos/ValenscoA/sigilnest/actions/artifacts/18072492769/zip > /tmp/sigilnest-ci/sigilnest-linux-x86_64-ci.tar.gz
# ARM64 alternative: artifact 18072702585 / sigilnest-linux-aarch64-ci.tar.gz
tar -xzf /tmp/sigilnest-ci/sigilnest-linux-x86_64-ci.tar.gz -C /tmp/sigilnest-ci-extracted
cd /tmp/sigilnest-ci-extracted
sha256sum -c SHA256SUMS
bash ./scripts/test-native-linux.sh ./sigilnest
```

`gh run download` does not work directly for raw `.tar.gz` artifacts (it tries
to unzip them); use the artifacts API or the browser download.

The extracted CI archive includes its smoke script and shared library under
`./scripts/`.

Do not use real Microsoft credentials; offline/local-account checks need no
keyring access. Managed Java installation downloads from Adoptium only when
you explicitly run `java install` and are online; ordinary smoke tests use
the existing JDK or skip Java-dependent checks.

## 3. Automated Linux distribution verification (M4.4.4)

All distribution checks live in `scripts/linux/`. They use the shared staged
tree (`dist/linux/stage/<arch>`) and artifacts in `dist/linux/out/`, and write
reports under `dist/linux/reports/` when requested. Every script accepts
`--help`, emits `[PASS]`/`[FAIL]`/`[SKIP]`/`[WARN]` lines ending in
`Summary: N passed, M failed, K skipped`, and exits non-zero on any `[FAIL]`.
`SIGILNEST_LINUX_REPORT=<file>` appends the same lines to a report file.

### 3.1 Backends and current workstation state

`scripts/linux/test-linux-local.sh` selects the first working backend:

1. `docker` — requires a reachable daemon and socket access.
2. `podman` — rootless.
3. `rootfs` — unprivileged `bwrap` rootfs harness (no daemon).

On the current workstation Docker is not usable (daemon socket permission
denied, service inactive, no sudo password) and rootless Podman fails on
`newuidmap` capabilities, so **all local container verification used the
`bwrap` rootfs backend** (`scripts/linux/lib/rootfs.sh`, pinned image digests
in `scripts/linux/lib/images.lock`). The Dockerfiles and `scripts/linux/docker/`
helpers exist and were statically validated (image pins match `images.lock`)
but were not runtime-tested. Owner authorization to enable Docker is
documented in [docs/LINUX-PACKAGING.md](LINUX-PACKAGING.md) §9:

```sh
sudo systemctl enable --now docker
sudo usermod -aG docker "$USER"   # then log out and back in
```

The rootfs harness unshares user/PID/IPC/UTS namespaces, uses an isolated
HOME, mounts the repository read-only at `/repo`, and uses a writable `/work`
directory; host HOME/keyrings/SSH/Docker sockets are never mounted. Network
is shared (`--share-net`) because installing runtime packages inside
disposable images needs it.

### 3.2 Build the baseline and artifacts

```bash
bash scripts/linux/build-linux.sh --arch x86_64 --force
bash scripts/linux/ci/verify-binary-baseline.sh --arch x86_64 --max-glibc 2.35
bash scripts/linux/build-portable.sh --arch x86_64
bash scripts/linux/build-appimage.sh --arch x86_64
bash scripts/linux/build-deb.sh --arch x86_64
bash scripts/linux/build-rpm.sh --arch x86_64
bash scripts/linux/build-arch.sh --arch x86_64
bash scripts/linux/build-flatpak.sh --arch x86_64
```

`build-linux.sh` builds in the Ubuntu 22.04 rootfs by default with
`--remap-path-prefix` and records `dist/linux/build-info/x86_64.txt`.
`verify-binary-baseline.sh` checks ELF architecture, `build-info` fields and
hashes, max GLIBC <= 2.35, and absence of `/home`, `/root`, `/work/`, `/repo/`
build paths. `--baseline host` is development-only and must not be used for
distributable packages.

### 3.3 Orchestrator

```bash
# Fast subset (portable + appimage; with --deb limits Debian to ubuntu2204)
bash scripts/linux/test-linux-local.sh --quick

# Individual formats
bash scripts/linux/test-linux-local.sh --portable
bash scripts/linux/test-linux-local.sh --appimage
bash scripts/linux/test-linux-local.sh --deb
bash scripts/linux/test-linux-local.sh --rpm
bash scripts/linux/test-linux-local.sh --arch
bash scripts/linux/test-linux-local.sh --flatpak
bash scripts/linux/test-linux-local.sh --desktop

# Everything (portable appimage deb rpm arch flatpak desktop)
bash scripts/linux/test-linux-local.sh --all
```

Options: `--jobs N` (default 2), `--output <dir>` (default
`dist/linux/reports/local-<UTC timestamp>`), `--keep-failed`, `--no-build`
(test existing artifacts only), `--backend <auto|docker|podman|rootfs>`.

Outputs under `--output`: `summary.json` (backend/format/distro results),
`summary.txt`, `formats/<fmt>/test.log` (failure logs preserved),
`rootfs-fetch.log`, and `build/` when the staged baseline was rebuilt. The
orchestrator reuses a staged baseline whose `build-info` matches the current
version/commit/baseline and builds it once otherwise (unless `--no-build`).

### 3.4 Per-format commands and expected results

Run directly against built artifacts (all accept `--artifact <path>` where
shown):

| Format | Command | Observed result (rebuilt artifacts, commit `34cc092`) |
| --- | --- | --- |
| Portable | `bash scripts/linux/test-portable.sh --artifact dist/linux/out/SigilNest-0.1.0-linux-x86_64.tar.gz` | 32 passed, 0 failed, 0 skipped |
| AppImage | `bash scripts/linux/test-appimage.sh --artifact dist/linux/out/SigilNest-0.1.0-linux-x86_64.AppImage` | 33 passed, 0 failed, 1 skipped — FUSE direct run skipped (FUSE mount denied in the sandbox); `--appimage-extract-and-run` and headless Sway GUI passed |
| Debian | `bash scripts/linux/test-deb.sh --artifact dist/linux/out/sigilnest_0.1.0_amd64.deb` | 238 passed, 0 failed, 6 skipped across `debian12 ubuntu2204 ubuntu2404 ubuntu2604` — lintian clean, `appstreamcli`/`desktop-file-validate` pass, upgrades alpha.3 → alpha.4 → 0.1.0 |
| RPM | `bash scripts/linux/test-rpm.sh --artifact dist/linux/out/sigilnest-0.1.0-1.x86_64.rpm` | 108 passed, 0 failed, 2 skipped across `fedora45 fedora44` — rpmlint 0 errors, 2 warnings (no man pages) |
| Arch | `bash scripts/linux/test-arch.sh --artifact dist/linux/out/sigilnest-bin-0.1.0-1-x86_64.pkg.tar.zst` | 126 passed, 0 failed, 2 skipped — binary package; source PKGBUILD `v0.1.0-alpha.3` built in the Arch rootfs; namcap 0 errors |
| Flatpak | `bash scripts/linux/test-flatpak.sh --artifact dist/linux/out/com.sigilnest.launcher-0.1.0-x86_64.flatpak` | 30 passed, 0 failed, 3 skipped — runtime 26.08, bundle install/run/data preservation; GUI/keyring/managed-Java skipped in the rootfs backend |
| Desktop | `bash scripts/linux/test-desktop.sh` | 32 passed, 0 failed, 1 skipped — X11 unavailable; headless Sway sizes 900x620–1920x1080, scaling 100/125/150/200%, dark/light/system themes |
| Runtime | `bash scripts/linux/test-runtime.sh` | 96 passed, 0 failed across 8 distros |
| Java | `bash scripts/linux/test-java.sh` | 25 passed, 0 failed, 2 skipped — live Temurin 21 install/repair/remove, fake JDK 17, host Java 25; Java 8/17 discovery skipped (not installed) |
| Keyring | `bash scripts/linux/test-keyring.sh` | 10 passed, 0 failed — no-DBus/dead-bus graceful errors, disposable `dbus-run-session` + `gnome-keyring` roundtrip |

> **Evidence basis:** the counts above were observed on the rebuilt artifacts
> at commit `34cc092` (zero embedded build paths). `test-linux-local.sh --all
> --backend rootfs` passed all 7 formats (portable 32/0/0, AppImage 32/0/2,
> deb 298/0/6, rpm 108/0/2, Arch 126/0/2, Flatpak 30/0/3, desktop 32/0/1
> after the short-TMPDIR fix). Per-format counts can vary by one or two SKIPs
> depending on host tool availability (for example `desktop-file-validate`,
> `appstreamcli`, `sway`, `fuse`, `flatpak`). Hosted results are in
> [docs/CI.md](CI.md).

Skip expectations:

- **AppImage:** FUSE direct run is `[SKIP]` when `/dev/fuse` or
  `fusermount`/`fusermount3` is unavailable; the extract-and-run fallback is
  always tested. GUI startup is `[SKIP]` if `sway`/`swaymsg` are unavailable.
- **Debian:** `desktop-file-validate`/`appstreamcli` checks are `[SKIP]` only
  when the tool is not installed in that rootfs; the build installs or
  provides them where available. Cross-distro upgrade ordering uses synthetic
  alpha.3/alpha.4/0.1.0 packages built in a private temp directory.
- **RPM:** the 2 skips are rpmlint warnings for missing man pages (reported as
  skips, not failures).
- **Arch:** the source PKGBUILD is pinned to `v0.1.0-alpha.3`; the source
  build runs in the Arch rootfs with a bounded timeout
  (`SIGILNEST_ARCH_SOURCE_TIMEOUT`, default 1800s) and is `[SKIP]` on timeout
  or unavailable network/dependencies. `--skip-source-build` skips it
  explicitly.
- **Flatpak:** in the rootfs backend the host-mode GUI, isolated keyring, and
  managed Java checks are `[SKIP]` with exact reasons (no nested bubblewrap/
  session bus/network opt-in). Set `SIGILNEST_FLATPAK_TEST_NETWORK=1` to
  enable the ~200 MB Adoptium managed-Java test.
- **Desktop:** X11 checks are `[SKIP]` when no X server is available; the
  headless Sway Wayland checks run when `sway`/`swaymsg` are installed.
- **Java:** discovery checks for majors not installed on the host are
  `[SKIP]`; the live Temurin 21 test requires network and is bounded (30s
  HTTP, 240s download, 1 retry).
- **Keyring:** the disposable keyring check is `[SKIP]` if
  `dbus-run-session` or `gnome-keyring-daemon` is unavailable.

### 3.5 Distribution runtime matrix

`scripts/linux/test-runtime.sh` audits the staged binaries and runs them in
each clean rootfs as uid 1000 with isolated HOME/XDG/`--data-dir`, with the
repository unmounted:

| Rootfs | glibc | Runtime packages |
| --- | --- | --- |
| `ubuntu2204` | 2.35 (floor) | `libfontconfig1 libfreetype6 libgcc-s1` |
| `ubuntu2404` | 2.39 | `libfontconfig1 libfreetype6 libgcc-s1` |
| `ubuntu2604` | 2.43 | `libfontconfig1 libfreetype6 libgcc-s1` |
| `debian12` | 2.36 | `libfontconfig1 libfreetype6 libgcc-s1` |
| `debian13` | 2.41 | `libfontconfig1 libfreetype6 libgcc-s1` |
| `fedora44` | 2.43 | `fontconfig freetype libgcc` |
| `fedora45` | 2.44 | `fontconfig freetype libgcc` |
| `archlinux` | 2.44 | `fontconfig freetype2` |

For each rootfs the script checks `--help`, `version`, `self-test` (296 Rune
checks), and `accounts status` (bundled client ID). Runtime libraries are
installed only inside the disposable rootfs when missing (Fedora read-only
system directories and Arch pacman `DownloadUser` workarounds are handled by
the scripts; they are harness details, not product issues). The ELF audit
checks PIE, NX, RELRO, no RPATH/RUNPATH, `NEEDED`, max GLIBC version
(`readelf -V` and `objdump -T`), `ldd` resolution, and embedded paths.
`--arch aarch64` is supported for a native ARM64 environment.

### 3.6 Isolated headless Sway GUI checks

`scripts/linux/test-desktop.sh` runs the actual GUI in an isolated headless
Sway Wayland session (temporary `XDG_RUNTIME_DIR`, headless output, no host
session access):

- window `app_id`/title is `com.sigilnest.launcher`/`SigilNest`;
- graceful close on termination;
- supported window sizes 900x620 through 1920x1080;
- output scaling 100%, 125%, 150%, 200%;
- dark/light/system theme persistence;
- optional screenshots written only to a temporary work directory (never
  committed).

`scripts/linux/test-appimage.sh` also runs a no-arg AppRun GUI startup under
headless Sway when available (verifying the default-to-GUI behavior), and
`scripts/linux/test-flatpak.sh` runs a sandboxed GUI startup check in host
mode.

### 3.7 Java, keyring, and runtime tests

- **Java (`test-java.sh`):** host discovery (Java 8/17/25 reported, SKIP if
  absent), fake JDK 17 fixture (`java set`, `java --java`, `java auto`), one
  bounded live Adoptium Temurin 21 install (`java install 21`) verifying
  marker schema/version/arch/package name/archive size and SHA-256, extracted
  `release`/`bin/java` hashes and executable mode, and `[managed]` health;
  healthy `java repair 21` (no download); corruption of the managed `release`
  file detected as `[managed, needs repair]` and repaired from a locally
  served captured archive; `java remove 21` removes the directory, clears
  `java_path`, and drops it from discovery. Java is not bundled.
- **Keyring (`test-keyring.sh`):** no `DBUS_SESSION_BUS_ADDRESS` (status
  works, refresh reports missing credentials), unusable bus address (refresh
  and login fail with clear keyring-unavailable errors, no token material, no
  device-code request), release binary ignores `SIGILNEST_KEYRING_TEST_DIR`,
  and a disposable `dbus-run-session` + `gnome-keyring-daemon` roundtrip in an
  isolated HOME/`XDG_RUNTIME_DIR`/control directory. No live Microsoft login
  is attempted.
- **Runtime (`test-runtime.sh`):** see §3.5.

### 3.8 Lifecycle regression suite

`scripts/linux/test-lifecycle.sh` exercises install/lifecycle/regression
behavior against built artifacts using synthetic fixtures
(`tests/linux/fixtures/`, generated by `make-fixtures.sh` — no real user
data):

```bash
bash scripts/linux/test-lifecycle.sh --format portable
bash scripts/linux/test-lifecycle.sh --format deb --distro ubuntu2204
bash scripts/linux/test-lifecycle.sh --format deb --distro debian12
bash scripts/linux/test-lifecycle.sh --format rpm --distro fedora45
bash scripts/linux/test-lifecycle.sh --format arch --distro archlinux
bash scripts/linux/test-lifecycle.sh --format appimage
bash scripts/linux/test-lifecycle.sh --format flatpak --distro ubuntu2404
bash scripts/linux/test-lifecycle.sh --format all
```

Fixtures include a current user-data tree (`config.toml`, schema-2
`accounts.json` with a synthetic offline account and synthetic Microsoft
metadata with no token fields, `instances/` for Vanilla/Fabric/Quilt/Forge/
NeoForge with worlds/mods/saves, managed Java marker, shortcuts) and a legacy
Glyph tree (schema-1 accounts, `.glyph-java.json`, legacy shortcuts, config
and instance `java_path` values pointing into the legacy directory) for
default-path migration tests.

Observed lifecycle results on the rebuilt artifacts: `test-lifecycle.sh
--format all` reported **673 passed, 0 failed, 20 skipped** (portable,
AppImage, Debian, RPM, Arch and Flatpak). Host-side checks accept any non-root
uid (GitHub runners use uid 1001).
Checks cover install, file list/modes, runtime with isolated data, upgrade,
removal, data preservation, legacy migration, and fixture-based launcher
commands. Missing artifacts or unavailable external tooling are `[SKIP]` with
the exact reason, never a pass.

#### Lifecycle skipped checks (20/20 reconciled)

The 20 `[SKIP]` entries in the `--format all` run are all environmental
(tool not installed in that rootfs/host), not-applicable (format has no
package-manager operation), or covered by another verification path. None is
an unverified failure. Exact log lines and reconciliation:

| # | Lifecycle skip line | Reconciliation |
| --- | --- | --- |
| 1 | `portable:appstreamcli-validate: appstreamcli not installed on host` | Environment. AppStream validated by `test-desktop.sh` (`appstreamcli validate --no-net` + `validate-tree` in ubuntu2404 rootfs, both PASS) and `test-deb.sh` ubuntu2204 (`appstreamcli-validate` PASS). |
| 2 | `portable:prerelease-ordering: portable tar.gz archive has no package-manager version database; prerelease ordering verified for deb/rpm/arch` | Not applicable. Portable archive has no version database; prerelease ordering is verified for deb/rpm/Arch lifecycle upgrades (`0.1.0~alpha.3` -> `~alpha.4` -> `0.1.0`; Arch `alpha.3` -> `0.1.0`). |
| 3 | `portable:purge: portable tar.gz has no package-manager purge operation; user data is XDG-owned and preserved` | Not applicable. No package-manager purge exists; removal/data-preservation checks PASS and user data is XDG-owned. |
| 4 | `portable:appstreamcli-validate: appstreamcli not installed in this environment` | Environment (duplicate isolated-environment probe of #1). Same coverage: `test-desktop.sh` and ubuntu2204 `test-deb.sh` PASS. |
| 5 | `appimage:appstreamcli-validate: appstreamcli not installed on host` | Environment. Same AppStream validation coverage as #1. |
| 6 | `appimage:upgrade-from-earlier: appimagetool unavailable on host; reinstall/corruption verified instead` | Environment/not applicable. AppImage has no package-manager upgrade; reinstall/corruption checks PASS, and `test-appimage.sh` verifies relocation/read-only/extract-and-run. |
| 7 | `appimage:prerelease-ordering: AppImage has no package-manager version database; prerelease ordering verified for deb/rpm/arch` | Not applicable; covered by deb/rpm/Arch upgrade ordering (#2). |
| 8 | `appimage:purge: AppImage has no package-manager purge operation; user data is XDG-owned and preserved` | Not applicable; XDG data preserved. |
| 9 | `appimage:appstreamcli-validate: appstreamcli not installed in this environment` | Environment (duplicate isolated-environment probe of #5); covered by desktop/ubuntu2204 validation. |
| 10 | `appimage:relocated-binary: entrypoint requires its surrounding tree; full-tree relocation checked by format runner` | Covered. `test-appimage.sh` verifies full-tree relocation, Unicode/space paths and read-only operation. |
| 11 | `deb:debian12:desktop-file-validate: desktop-file-validate not installed in rootfs` | Environment. Desktop entry validated on host/staged (`test-desktop.sh`) and in ubuntu2204 (`test-deb.sh` PASS); same shared desktop file is packaged in all debs. |
| 12 | `deb:debian12:appstreamcli-validate: appstreamcli not installed in rootfs` | Environment. AppStream validated in ubuntu2404 (`test-desktop.sh`) and ubuntu2204 (`test-deb.sh` PASS); same shared metainfo file is packaged in all debs. |
| 13 | `deb:debian12:lintian: lintian not installed in rootfs` | Environment. `lintian` PASS on ubuntu2204 lifecycle (`deb:ubuntu2204:lintian: no lintian errors`) and in `test-deb.sh` upgrade builds (`lintian: no errors, 0 warning(s)`). |
| 14 | `deb:debian12:desktop-file-validate: desktop-file-validate not installed in this environment` | Environment (duplicate isolated-environment probe of #11); covered by host/ubuntu2204 validation. |
| 15 | `deb:debian12:appstreamcli-validate: appstreamcli not installed in this environment` | Environment (duplicate isolated-environment probe of #12); covered by ubuntu2404/ubuntu2204 validation. |
| 16 | `rpm:fedora45:appstreamcli-validate: appstreamcli not installed in rootfs` | Environment. AppStream validated via `test-desktop.sh` ubuntu2404 and `test-deb.sh` ubuntu2204; same shared metainfo is packaged in the RPM. |
| 17 | `rpm:fedora45:purge: rpm package manager has no purge operation; removal already verified to preserve XDG user data` | Not applicable. `dnf remove` verified to preserve XDG data. |
| 18 | `rpm:fedora45:appstreamcli-validate: appstreamcli not installed in this environment` | Environment (duplicate isolated-environment probe of #16); covered by desktop/ubuntu2204 validation. |
| 19 | `arch:archlinux:purge: arch package manager has no purge operation; removal already verified to preserve XDG user data` | Not applicable. `pacman -R` removal verified to preserve XDG data. |
| 20 | `flatpak:prerelease-ordering: earlier Flatpak bundle not built in this run; reinstall/uninstall lifecycle verified` | Partial/not applicable. No earlier Flatpak bundle in the 0.1.0 run; reinstall/uninstall/data-preservation verified. |

In CI, `scripts/linux/ci/run-lifecycle.sh --arch <arch> --output-dir
dist/linux/out` runs the shared lifecycle suite for portable, appimage, deb,
rpm, and x86_64 arch artifacts in the package job.

### 3.9 Security/content audit

`scripts/linux/audit-packages.sh` audits artifacts defensively without
executing them:

```bash
bash scripts/linux/audit-packages.sh
bash scripts/linux/audit-packages.sh --artifact dist/linux/out/sigilnest_0.1.0_amd64.deb
bash scripts/linux/audit-packages.sh --no-rootfs --artifact dist/linux/out/sigilnest-0.1.0-1.x86_64.rpm
```

It checks SHA-256 sibling checksum files (format, coverage, stale entries,
path traversal), internal checksums (portable `SHA256SUMS`, Debian
`md5sums`, Arch `.MTREE`), archive safety (traversal, duplicates,
symlinks/hardlinks, ownership, setuid/setgid, world-writable modes), content
(.git metadata, private keys, GitHub/AWS/Slack/JWT/Bearer credentials,
token/device-code literals, account/profile files, caches, test fixtures,
Minecraft jars/assets, JDK redistributions, absolute development/build
paths), package metadata and unexpected maintainer scripts/scriptlets,
bundled public OAuth client ID presence, ELF properties (architecture, PIE,
NX, RELRO, RPATH/RUNPATH, NEEDED, max GLIBC), desktop `Exec`, and Flatpak
finish-args least privilege. RPM/Flatpak inspection uses cached rootfs tools
when host tools are unavailable (`--no-rootfs` skips those checks with an
exact reason).

The audit must report 0 FAIL for release artifacts. The earlier pre-remap
snapshot (289 PASS, 9 FAIL, 1 SKIP, 2 WARN, 31 INFO) failed on `/work/`
build-path strings, the stale Arch source checksum, and the Arch source glibc
mismatch; those findings are fixed (remap rebuild, checksum regeneration,
Arch dependency update) and the final audit rerun is performed by the lead
after the rebuild. See [docs/AUDIT-M4.4.4-SECURITY.md](AUDIT-M4.4.4-SECURITY.md).

### 3.10 Release dry-run and self-tests

```bash
# Fixture dry-run (synthetic 20-artifact set, no real artifacts)
bash scripts/release/prepare-release.sh --version 0.1.0 \
  --commit "$(git rev-parse HEAD)" --dry-run --fixture \
  --output /tmp/sigilnest-release-dry-run

# Real-artifact dry-run against currently built Linux artifacts
bash scripts/release/prepare-release.sh --version 0.1.0 \
  --commit "$(git rev-parse HEAD)" --dry-run \
  --artifacts-dir dist/linux/out \
  --output /tmp/sigilnest-release-real-dry-run

# Self-tests (fixtures, negative cases, real-artifact gap)
bash scripts/release/test-prepare-release.sh
SIGILNEST_RELEASE_TEST_REPRO=1 bash scripts/release/test-prepare-release.sh

# Reproducibility comparison of two portable rebuilds
bash scripts/release/check-reproducibility.sh --version 0.1.0 \
  --commit "$(git rev-parse HEAD)" --arch host --output-json /tmp/repro.json
```

Observed: fixture dry-run passes (20/20 synthetic artifacts, all checks);
real-artifact dry-run against `dist/linux/out` fails closed with the accurate
missing list (Linux aarch64 6, Windows 4, macOS arm64 2, optional Intel macOS
2); mixed commits, corrupt checksums, duplicates, unknown artifacts, and
missing artifacts are rejected; no tags/releases/publishing; the
reproducibility check passes for two portable rebuilds with a fixed
`SOURCE_DATE_EPOCH`. See [docs/RELEASE-PREPARATION.md](RELEASE-PREPARATION.md).

### 3.11 Hosted workflow

`.github/workflows/linux.yml` (`Linux Distribution`) has three jobs:
`linux-package` (x86_64 `ubuntu-22.04`, aarch64 native `ubuntu-22.04-arm`),
`linux-flatpak` (`ubuntu-22.04`, x86_64 using the pinned Ubuntu 24.04 rootfs
harness), and
`linux-verify-artifacts` (`ubuntu-24.04`, artifacts-API download + checksum/
ELF/smoke/deb install/audit). Triggers are `workflow_dispatch` (inputs
`run_flatpak`, `run_lifecycle`), `push` to `main`/
`feature/m4.4.4-linux-distribution`, and `pull_request` to `main`, all path
filtered. Details are in [docs/LINUX-PACKAGING.md](LINUX-PACKAGING.md) §11 and
[docs/CI.md](CI.md).

**Hosted results are verified.** Feature-branch `Linux Distribution` run
`53033419685` on commit `264dd92ccd14bf3107f5dcdae834925a258154b4` passed all
four jobs: `linux-x86_64-package` (41m52s), native `linux-aarch64-package`
(32m13s), `linux-x86_64-flatpak` (10m57s), and `linux-verify-x86_64` (2m17s;
verify report 485 passed, 0 failed, 0 skipped). Integration run `53097554621`
on main merge commit `3af4ab9a03377b305daafd1dcb41c1a1fe8b12e1` also passed all
four jobs (37m24s total; verify report 485/0/0). All 11 hosted Linux artifacts
from each run were independently downloaded and checksum-verified; artifact
IDs and SHA-256 values are recorded in [docs/CI.md](CI.md). All 20 lifecycle
skips are reconciled in §3.8 above.

## 4. Wayland verification

Isolated Wayland (headless Sway, preserving the owner's Hyprland session):

```bash
RUNTIME="$(mktemp -d /tmp/sigilnest-sway-runtime.XXXXXX)"
CONF="$(mktemp /tmp/sigilnest-sway-XXXXXX.conf)"
cat > "$CONF" <<'EOF'
output HEADLESS-1 resolution 1280x800
default_border none
EOF
WLR_BACKENDS=headless WLR_RENDERER=vulkan WLR_LIBINPUT_NO_DEVICES=1 \
  XDG_RUNTIME_DIR="$RUNTIME" sway -c "$CONF" &
SWAY_PID=$!
sleep 2
export XDG_RUNTIME_DIR="$RUNTIME" SWAYSOCK="$(ls "$RUNTIME"/sway-ipc.*.sock | head -n 1)"
swaymsg output HEADLESS-1 resolution 1280x800
DATA="$RUNTIME/data"
./sigilnest --data-dir "$DATA" config init
./sigilnest --data-dir "$DATA" accounts add-offline NativeTester
./sigilnest --data-dir "$DATA" config set offline_mode true
./sigilnest --data-dir "$DATA" gui &
GUI_PID=$!
sleep 3
swaymsg -t get_tree | grep -E 'SigilNest|name|app_id' | head -n 40
grim -o HEADLESS-1 "$RUNTIME/sigilnest-wayland.png"
kill "$GUI_PID" 2>/dev/null || true
wait "$GUI_PID" 2>/dev/null || true
kill "$SWAY_PID" 2>/dev/null || true
```

Check: focused frameless window, `app_id`/window identity `SigilNest`,
non-blank rendering, offline account/mode indicators, and no stderr crash
messages. On an X11 session (`XDG_SESSION_TYPE=x11`, `DISPLAY` set), run the
same `--data-dir ... gui` test; if compositor transparency is unavailable,
opaque theme surfaces must remain readable. Compositor blur/vibrancy is not
implemented and is not required.

## 5. Manual GUI and offline checks

From the repository or a packaged artifact, with a disposable `--data-dir`:

1. Open `gui`, verify dark/light/system themes and custom titlebar controls.
2. Add a local offline account, rename/select/remove it; confirm worlds in
   `<data>/instances/.../minecraft/saves` are untouched.
3. Enable Offline mode in Settings, restart, confirm persistence, disable it.
4. Check Java discovery and `process-test`; managed Java install/repair/remove
   can be tested online in a disposable directory (Temurin 8/17/21/25 target
   availability depends on Adoptium OS/arch metadata).
5. Optional real offline Minecraft launch requires legitimate game files in
   the isolated data dir; use an isolated display/world and never point at
   your normal Minecraft/PrismLauncher data. Report the specific version,
   loader, Java, and whether main menu/world lifecycle was reached.

## 6. Network-boundary verification

Launcher-controlled offline behavior is fixture-tested with request counters.
On Linux with unprivileged user/network namespaces available:

```bash
unshare -Urn true && echo "network namespace available"
```

The integration suite runs offline account/plan/readiness/launch/prepare
fixtures inside `unshare -Urn` when available, and does not require network
access. Actual Minecraft/loader processes may make their own network requests
(user attributes/Realms/loader checks); that traffic is outside the launcher
network boundary. Do not claim OS-level isolation of game/mod sockets.

## 7. Collect diagnostics

Return the smoke report (`SIGILNEST_NATIVE_REPORT` path, default under
`${TMPDIR:-/tmp}`), `uname -s -r -m`, desktop/display variables, `ldd` output,
exact failing command/stderr, and GUI screenshot/log notes with personal
paths redacted. For distribution verification include the orchestrator
`summary.json`/`summary.txt`, the failing `formats/<fmt>/test.log`, and
`rootfs-fetch.log`. Never send credentials, tokens, keyring files, or personal
Minecraft data.

## 8. M4.4.5 physical Linux checklist

Automated rootfs/headless checks do not replace physical-device verification.
The following remain deferred to M4.4.5:

- [ ] Physical Wayland/Hyprland (and Omarchy) desktop GUI run for every
      format (`.deb`, `.rpm`, Arch binary, Flatpak, AppImage, portable
      tarball): focus, frameless/native frame, resize, keyboard shortcuts,
      clipboard, clean exit.
- [ ] Physical X11 desktop (or XWayland) GUI run: opaque fallback, native
      frame behavior, window identity.
- [ ] Desktop menu entry, icon, and AppStream metadata display in the
      desktop launcher/software center per format.
- [ ] AppImage desktop integration and FUSE direct execution on a real
      desktop.
- [ ] Live Microsoft device-code sign-in with the bundled public client ID on
      a physical desktop session; Secret Service storage in
      gnome-keyring/KWallet; refresh and re-authentication.
- [ ] Authenticated Minecraft launch and in-game login (owner-controlled;
      never automate real credentials).
- [ ] Real GPU/OpenGL/Vulkan rendering, audio (PulseAudio/PipeWire), and
      gamepad behavior (non-sandboxed formats); confirm the Flatpak gamepad
      limitation.
- [ ] Managed Temurin Java install/repair/remove on a physical desktop
      session, including Flatpak managed Java and host-JDK visibility limits.
- [ ] Real font rendering at 100/125/150/200% scaling on a physical display.
- [ ] Upgrade/removal preserves user data on physical systems for every
      format, including Flatpak `--delete-data`.
- [ ] Physical Windows and macOS checks per their platform guides
      ([docs/TESTING-WINDOWS.md](TESTING-WINDOWS.md),
      [docs/TESTING-MACOS.md](TESTING-MACOS.md)).
