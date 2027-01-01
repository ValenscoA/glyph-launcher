# SigilNest M4.4.4 — Linux distribution packaging audit and verification record

| Field | Value |
| --- | --- |
| Milestone | M4.4.4 — Linux distribution packaging, desktop integration, local verification, security audit, Linux CI, dry-run release preparation |
| Audit date | 2027-01-01 |
| Repository commit | `3af4ab9a03377b305daafd1dcb41c1a1fe8b12e1` (main merge of `feature/m4.4.4-linux-distribution`; feature head `ca7359d362395482f661fdf4c37ab36c6e5d9847`) |
| Version | `0.1.0` (`Cargo.toml`, `dist/linux/build-info/x86_64.txt`) |
| Build baseline | Ubuntu 22.04 (`ubuntu2204`), glibc **2.35**, Rust **1.101.0** |
| Architectures | `x86_64` locally built/verified; `aarch64` implemented and hosted native verified (`ubuntu-22.04-arm`, runs `53033419685` and integration `53097554621`); no local aarch64 host |
| Release state | Dry-run only; existing tags `v0.1.0-alpha.1`/`.2`/`.3`, only `v0.1.0-alpha.3` published. No tags/releases created. |

## 1. Status summary

**Implementation:** complete for all requested deliverables — portable
`tar.gz`, AppImage, `.deb`, `.rpm`, Arch binary + source PKGBUILDs, Flatpak
bundle, shared desktop/AppStream/icons, local rootfs/container harness,
runtime/Java/keyring tests, lifecycle/regression suite, security audit,
Linux Distribution workflow, and fail-closed dry-run release preparation.

**Verification state (honest):**

- **Local x86_64 rootfs/host verification: observed** on the rebuilt
  artifact set at commit `34cc092` (see §4). All format/runtime/Java/keyring/
  desktop/lifecycle checks passed with only environment-driven SKIPs.
- **Final rebuild with `--remap-path-prefix`: complete.** The baseline binary
  and all six Linux artifacts were rebuilt with zero embedded `/work/` or
  `/home/` build paths, and `audit-packages.sh` passes 264/0/0.
- **Hosted CI: verified.** Feature-branch `Linux Distribution` run
  `53033419685` on commit `264dd92ccd14bf3107f5dcdae834925a258154b4` and
  integration run `53097554621` on main merge commit
  `3af4ab9a03377b305daafd1dcb41c1a1fe8b12e1` both passed all four jobs:
  `linux-x86_64-package`, native `linux-aarch64-package`,
  `linux-x86_64-flatpak`, and `linux-verify-x86_64` (485 passed, 0 failed,
  0 skipped in each run). All 11 hosted Linux artifacts from each run were
  independently downloaded and checksum-verified. The integration push on
  `3af4ab9` also passed baseline CI (`53097554684`), Windows Distribution
  (`53097554708`) and macOS Distribution (`53097554611`); optional Intel
  macOS jobs were skipped and not dispatched. Windows installers/ZIPs and
  macOS arm64 DMG/ZIP were independently downloaded and checksum-verified.
  All 20 lifecycle skips are reconciled in `docs/TESTING-LINUX.md` §3.8.
  See `docs/CI.md`.
- **Docker/Podman container backends: blocked locally.** Docker daemon access
  was denied and rootless Podman failed on `newuidmap`; all local container
  verification used the unprivileged `bwrap` rootfs backend. Dockerfiles and
  helpers exist and were statically validated, not runtime-tested.
- **Physical verification: deferred to M4.4.5** (see §8).

## 2. Compatibility matrix

Status categories: **Implemented**, **Locally verified**, **Container
(rootfs) verified**, **Hosted native verified**, **Emulated**, **Skipped**,
**Unsupported**, **Blocked**, **Physical deferred**.

| Area | Status | Evidence / notes |
| --- | --- | --- |
| Shared staged baseline (Ubuntu 22.04, glibc 2.35, Rust 1.101.0) | Implemented; Locally verified | `build-linux.sh` builds in the Ubuntu 22.04 rootfs with `--remap-path-prefix`; ELF max `GLIBC_2.35`; zero embedded build paths; `verify-binary-baseline.sh` checks arch/GLIBC/paths |
| Portable `tar.gz` (x86_64) | Implemented; Locally verified; Container(rootfs) verified | 32 pass/0 fail; deterministic tar/gzip; internal `SHA256SUMS`; portable marker/`--portable`; read-only/Unicode paths |
| AppImage (x86_64) | Implemented; Locally verified; Container(rootfs) verified | 33 pass/0 fail/1 skip (FUSE direct run denied); extract-and-run + headless Sway GUI passed; pinned appimagetool 1.9.1/type2-runtime 20251108 |
| Debian `.deb` (x86_64) | Implemented; Locally verified; Container(rootfs) verified | 238 pass/0 fail/6 skip across debian12/ubuntu2204/ubuntu2404/ubuntu2604; lintian clean; appstreamcli/desktop-file-validate pass; upgrade alpha.3→alpha.4→0.1.0 |
| RPM `.rpm` (x86_64) | Implemented; Locally verified; Container(rootfs) verified | 108 pass/0 fail/2 skip on fedora45/fedora44; rpmlint 0 errors, 2 warnings (no man pages) |
| Arch `sigilnest-bin` (x86_64) | Implemented; Locally verified; Container(rootfs) verified | 126 pass/0 fail/2 skip; namcap 0 errors; pacman install/upgrade/remove/data preservation; `.BUILDINFO` path sanitized |
| Arch source `sigilnest` (x86_64) | Implemented; Locally verified (legacy tag) | Pinned `v0.1.0-alpha.3`; source PKGBUILD built in Arch rootfs; namcap 0 errors; outside 0.1.0 release set |
| Flatpak bundle (x86_64) | Implemented; Locally verified; Container(rootfs) verified | 30 pass/0 fail/3 skip (runtime 26.08; bundle install/run/data preservation; GUI/keyring/managed-Java skipped in rootfs); hosted CI result in `docs/CI.md` |
| Desktop/AppStream/icons | Implemented; Locally verified; Container(rootfs) verified | 32 pass/0 fail/1 skip (X11 unavailable); headless Sway sizes 900x620–1920x1080, scaling 100/125/150/200%, dark/light/system themes; `desktop-file-validate` + `appstreamcli validate --no-net` pass |
| Runtime across 8 distros | Implemented; Locally verified; Container(rootfs) verified | 96 pass/0 fail (Ubuntu 22.04/24.04/26.04, Debian 12/13, Fedora 44/45, Arch); `--help`/`version`/`self-test`/`accounts status` |
| Java management | Implemented; Locally verified | 25 pass/0 fail/2 skip (live Temurin 21 install/repair/remove, fake JDK 17, host Java 25; Java 8/17 discovery not installed) |
| Keyring / Secret Service | Implemented; Locally verified | 10 pass/0 fail (no-DBus/dead-bus graceful errors; disposable dbus-run-session + gnome-keyring roundtrip) |
| Lifecycle/regression suite | Implemented; Locally verified; Container(rootfs) verified | 673 pass/0 fail/20 skip across portable/AppImage/deb/rpm/Arch/Flatpak; all 20 skips reconciled in `docs/TESTING-LINUX.md` §3.8 (environmental/not-applicable/covered elsewhere) |
| Orchestrator (`test-linux-local.sh`) | Implemented; Locally verified | `--all --backend rootfs` passed all 7 formats (portable 32, AppImage 32/2, deb 298/6, rpm 108/2, Arch 126/2, Flatpak 30/3, desktop 32/1 after short-TMPDIR fix) |
| Security/content audit (`audit-packages.sh`) | Implemented; Locally run (post-remap) | Final rerun: 264 pass/0 fail/0 skip against rebuilt artifacts (commit `34cc092`) |
| Release dry-run (`prepare-release.sh`) | Implemented; Locally verified | Fixture dry-run passes 19/19 synthetic artifacts; real-artifact dry-run with hosted Linux artifacts verifies 11/11 and fails closed on missing Windows 4 + macOS arm64 2 (+2 optional Intel); negative tests reject mixed/corrupt/duplicate/unknown/missing; reproducibility check passes for two portable rebuilds |
| Linux Distribution workflow (`.github/workflows/linux.yml`) | Implemented; **Hosted native verified** | Run `53033419685` (commit `264dd92`): `linux-x86_64-package` success (41m52s), native `linux-aarch64-package` success (32m13s), `linux-x86_64-flatpak` success (10m57s), `linux-verify-x86_64` success (2m17s, 485/0/0); all 11 artifacts downloaded and checksum-verified |
| Release dry-run workflow (`.github/workflows/release.yml`) | Implemented; workflow_dispatch only; not dispatched | `workflow_dispatch` only, dry-run only, `contents: read`, no secrets/publishing; validated locally with fixtures and real Linux artifacts |
| aarch64 packaging (all formats) | Implemented; **Hosted native verified** (not locally executed) | Native `ubuntu-22.04-arm` job built and tested portable/AppImage/deb/rpm/Flatpak and ran lifecycle; Arch ARM64 unsupported (`archlinux` image has no arm64 manifest; recorded `[SKIP]`) |
| Docker/Podman backends | Implemented; **Blocked** locally; static validation only | Docker daemon permission denied/inactive; rootless Podman `newuidmap` caps failure; Dockerfiles match `images.lock` pins; rootfs backend used instead |
| Emulation (QEMU) | Not used | aarch64 not emulated; CI fails if runner arch is not native |
| Debian 11 / Ubuntu 20.04 / RHEL 8 (glibc < 2.35) | **Unsupported** | Binary requires `GLIBC_2.35`; no compatibility shim |
| RHEL/Rocky/Alma/openSUSE RPMs | **Unsupported/untested** | RPM suite covers Fedora 44/45 only |
| Flatpak Flathub submission | **Unsupported as packaged** | Binary-source manifest; Flathub requires public source build; no AppStream screenshots |
| Physical Wayland/Hyprland/X11 desktop, live sign-in, authenticated launch, GPU/audio/gamepad, physical Windows/macOS | **Physical deferred (M4.4.5)** | See §8 |

## 3. Package format and architecture matrix

| Format | x86_64 | aarch64 | Runtime dependency declaration | Verification |
| --- | --- | --- | --- | --- |
| Portable `tar.gz` | Implemented + locally verified | Implemented + hosted native verified | Host glibc >= 2.35, fontconfig | 32/0/0 |
| AppImage | Implemented + locally verified | Implemented + hosted native verified | Host glibc >= 2.35, fontconfig; FUSE for direct run | 33/0/1 |
| Debian `.deb` | Implemented + locally verified | Implemented + hosted native verified | `dpkg-shlibdeps` (`libc6 (>= 2.35)`, `libfontconfig1`, `libgcc-s1`; fallback includes `libfreetype6`) | 238/0/6 |
| RPM `.rpm` | Implemented + locally verified | Implemented + hosted native verified | ELF auto-requires (`glibc >= 2.35`, `fontconfig`) | 108/0/2 |
| Arch `sigilnest-bin` | Implemented + locally verified | Unsupported (Arch ARM64) | `glibc>=2.35`, `fontconfig`, `hicolor-icon-theme` | 126/0/2 |
| Arch source `sigilnest` | Implemented + locally verified (legacy `v0.1.0-alpha.3`) | Unsupported | `glibc`, `fontconfig`, `hicolor-icon-theme` | Built in Arch rootfs; namcap 0 errors |
| Flatpak | Implemented + locally verified | Implemented + hosted native verified (bundle built/tested) | Freedesktop 26.08 runtime | 30/0/3 |

The Arch source package is intentionally excluded from the 0.1.0 release
matrix; the binary `sigilnest-bin` package is the 0.1.0 Arch artifact.

## 4. Verification results

> **Final local evidence (commit `34cc092`).** The counts below were observed
> after the `--remap-path-prefix` rebuild and full artifact rebuild at commit
> `34cc092f44aff737c6f77e7b156118e0d521593a` (baseline Ubuntu 22.04, glibc
> 2.35, Rust 1.101.0, zero embedded `/work/` or `/home/` build paths). Older
> pre-remap snapshots (for example `docs/AUDIT-M4.4.4-SECURITY.md` §3) are
> historical only. Hosted CI results are recorded in `docs/CI.md`.

Local environment: x86_64 workstation, `bwrap` 0.13.1 rootfs backend
(`docker`/`podman` unavailable), artifacts under `dist/linux/out`, reports
under `dist/linux/reports/`.

| Check | Observed result | Notes |
| --- | --- | --- |
| `test-portable.sh` | 32 passed, 0 failed, 0 skipped | host-isolated; read-only/Unicode/portable marker/data preservation |
| `test-appimage.sh` | 33 passed, 0 failed, 1 skipped | FUSE direct run skipped (mount denied); extract-and-run + headless Sway GUI passed |
| `test-deb.sh` (4 distros) | 238 passed, 0 failed, 6 skipped | debian12/ubuntu2204/ubuntu2404/ubuntu2604; lintian clean; upgrades alpha.3→alpha.4→0.1.0 |
| `test-rpm.sh` (2 distros) | 108 passed, 0 failed, 2 skipped | fedora45/fedora44; rpmlint 0 errors, 2 warnings (no man pages) |
| `test-arch.sh` | 126 passed, 0 failed, 2 skipped | binary package; source PKGBUILD `v0.1.0-alpha.3` built; namcap 0 errors |
| `test-flatpak.sh` | 30 passed, 0 failed, 3 skipped | runtime 26.08; install/run/data preservation; GUI/keyring/managed-Java skips in rootfs |
| `test-desktop.sh` | 32 passed, 0 failed, 1 skipped | X11 unavailable; headless Sway sizes/scaling/themes |
| `test-runtime.sh` | 96 passed, 0 failed, 0 skipped | 8 distros; glibc 2.35 floor; ELF audit; zero `/work/` paths |
| `test-java.sh` | 25 passed, 0 failed, 2 skipped | live Temurin 21; fake JDK 17; host Java 25; Java 8/17 discovery absent |
| `test-keyring.sh` | 10 passed, 0 failed, 0 skipped | no-DBus/dead-bus; disposable keyring roundtrip |
| `test-lifecycle.sh` | 673 passed, 0 failed, 20 skipped | synthetic fixtures; install/upgrade/remove/data preservation/legacy migration across all formats; 20 skips reconciled in `docs/TESTING-LINUX.md` §3.8 |
| `test-linux-local.sh --all` | 7/7 formats passed | portable 32/0/0; AppImage 32/0/2; deb 298/0/6; rpm 108/0/2; Arch 126/0/2; Flatpak 30/0/3; desktop 32/0/1 (after short-TMPDIR fix) |
| `audit-packages.sh` | 264 PASS, 0 FAIL, 0 SKIP | rebuilt artifacts; no credentials/build paths/setuid/symlinks/scripts |
| `prepare-release.sh --fixture` | passed (19/19 synthetic artifacts, 0 errors/warnings) | output under `dist/release/final-fixture/` |
| `prepare-release.sh` real-artifact dry-run | failed closed as expected | 11 hosted Linux artifacts verified (x86_64 + aarch64); missing: Windows 4, macOS arm64 2, optional Intel macOS 2; Linux aarch64 Arch unsupported and excluded from matrix |
| `test-prepare-release.sh` | passed | fixtures, determinism, negative cases, real-artifact gap |
| `check-reproducibility.sh` | passed | two portable rebuilds from the staged tree with fixed `SOURCE_DATE_EPOCH` match |
| `build-linux.sh` rootfs baseline | passed | Ubuntu 22.04, Rust 1.101.0; `--remap-path-prefix` active; zero embedded build paths |
| Rust gates (local) | passed | `cargo fmt --check`, Clippy `-D warnings`, `cargo test --locked`, `check`/`build --release --bins`, `cargo +1.95.0 check --locked --all-targets`, Rune self-test 296, native smoke 26/0/1, `git diff --check`, actionlint clean |

Final local artifact SHA-256 values (commit `34cc092`, rebuilt after the remap
and docs snapshot): see `dist/linux/out/SigilNest-0.1.0-linux-x86_64-SHA256SUMS.txt`
and the release dry-run manifest. Hosted artifact verification results are in
`docs/CI.md`.

## 5. Security findings status

Source: [docs/AUDIT-M4.4.4-SECURITY.md](AUDIT-M4.4.4-SECURITY.md) (audit
snapshot dated 2027-01-01, before remediation and the remap rebuild).
Remediation verified against the current scripts where noted; the final
post-rebuild audit rerun (`audit-packages.sh`) passes 264/0/0 locally and the
hosted verify job's subset passes 53/0/6.

| Finding | Severity | Status | Notes |
| --- | --- | --- | --- |
| H-1 rootfs harness shared host PID/IPC/UTS namespaces | High | **Fixed** | `scripts/linux/lib/rootfs.sh` now passes `--unshare-pid --unshare-ipc --unshare-uts --new-session --die-with-parent` (plus `--unshare-user`). Network remains shared (`--share-net`) by design for in-rootfs dependency installation; cgroup namespace is not unshared. |
| H-2 stale/mismatched Arch source package checksum | High | **Fixed** | Checksum regenerated with the locked/atomic helper; legacy `0.1.0alpha.3` source package excluded from the 0.1.0 release matrix; final audit 264/0/0. |
| M-1 build-container `/work/` paths embedded in binaries | Medium | **Fixed** | `--remap-path-prefix` active for rootfs and host baselines; `test-runtime.sh` FAILs on `/work/` hits; `audit-packages.sh` fails on dev/build paths; rebuilt binaries contain zero `/work/` or `/home/` paths. Arch `.BUILDINFO` paths sanitized via real `/build` staging. |
| M-2 Flatpak finish-args validators denylist-based | Medium | **Fixed** | `packaging/linux/flatpak/lib.sh` and `scripts/linux/test-flatpak.sh` now enforce a strict allowlist of the seven approved args; unknown args fail closed; installed bundle metadata checked. |
| M-3 Docker build images pipe unpinned rustup installer | Medium | **Fixed** | `packaging/linux/docker/install-rust.sh` downloads pinned `rustup-init` 1.29.4 with per-arch SHA-256 verification; Dockerfiles call it; no `curl \| sh`. Docker runtime build still untested (daemon blocked). |
| M-4 shared SHA256SUMS updates not uniformly locked/atomic/0644 | Medium | **Fixed** | `linux_merge_checksum` (flock + atomic rename + 0644 + sort) used by portable/AppImage/deb/rpm; Arch and Flatpak helpers updated with flock/atomic/0644. |
| M-5 Arch source package declares glibc>=2.35 but requires GLIBC_2.43 | Medium | **Fixed** | `packaging/linux/arch/sigilnest/PKGBUILD` now declares `depends=('glibc' 'fontconfig' 'hicolor-icon-theme')` with an explanatory comment; binary package keeps `glibc>=2.35`. |
| L-1 RPM strips `.comment`; no build-time hash assertion | Low | **Open (accepted/documented)** | Transform is documented in `packaging/release/README.md` and `docs/RELEASE-PREPARATION.md`; build-ID equality is checked by release preparation; no build-time RPM binary hash assertion yet. |
| L-2 Unvalidated version/pkgrel strings interpolated into packaging files | Low | **Open** | Release script validates version/pkgrel; packaging scripts still rely on trusted local inputs and `sed` for PKGBUILD/control/manifest rendering. |
| L-3 Flathub runtime/SDK branch-pinned, not commit-pinned | Low | **Open (documented)** | 26.08 branch pinned; resolved commits recorded in `packaging/linux/flatpak/README.md` and bundle `manifest.json`; commit pinning not implemented. |
| L-4 AppImage tool extraction cache marker not content-verified | Low | **Open** | Downloaded AppImage tools are SHA-256 verified before extraction; extracted cache reuse still relies on `.verified` marker; `curl -fsSL` without `--proto` hardening. |
| L-5 Rootfs harness name/path handling and layer extraction hardening | Low | **Partially fixed** | `rootfs_lookup` validates names against `images.lock` for image operations; `rootfs_dir` still concatenates a name and layer extraction uses `--no-same-owner` without `--no-same-permissions`; callers pass fixed names. |
| L-6 `test-runtime.sh` only WARNs on `/work/` build paths | Low | **Fixed** | Now emits `[FAIL]` on embedded `/work/` paths (remap regression check). |
| L-7 Log redaction limited to HOME/work paths/one token var | Low | **Open** | `linux_redact` unchanged; tests avoid printing secrets and grep for token-like output, but it is not a general secret scrubber. |
| L-8 Shared checksum files mode 0600 | Low | **Fixed** | All helpers now write mode 0644 (covered by M-4). |
| L-9 Contract/doc mismatch for Flatpak runtime and permissions doc | Low | **Fixed** | `CONTRACT.md` now names Freedesktop 26.08; `docs/LINUX-PACKAGING.md` now exists and records the finish-args justification (mirroring `packaging/linux/flatpak/README.md`). |
| L-10 No Linux packaging/audit workflow or release workflow in CI | Low | **Fixed** | `.github/workflows/linux.yml` and `.github/workflows/release.yml` added with pinned SHAs, read-only permissions, no secrets, no `pull_request_target`; Linux workflow hosted verified in run `53033419685`. |
| L-11 Test-time dependency/tool installation from mutable repos | Low | **Accepted residual risk** | Base images digest-pinned; test/build tooling installed from signed distro/Flathub repos at mutable versions inside disposable environments; reports record tool versions where logged. |
| I-1 Bundled public OAuth client ID present | Informational | **Expected** | `5754860b-7eec-470b-9c2f-87a49f5e1160` is a public identifier, present twice per 0.1.0 binary; audited PASS. |
| I-2 Artifact structural/ELF audit clean | Informational | **Clean (post-remap)** | No setuid/symlink/credentials/scripts; PIE/NX/full RELRO/no RPATH; NEEDED set as expected; max `GLIBC_2.35`. |
| I-3 Non-sensitive dev examples/fixtures | Informational | **Accepted** | Documentation/self-test fixtures only; no real account data. |
| I-4 Existing workflows pass security checklist | Informational | **Verified** | `ci.yml`/`macos.yml`/`windows.yml` keep pinned SHAs, read-only permissions, no secrets/`pull_request_target`; new Linux/release workflows follow the same rules. |
| I-5 Docker test containers least-privilege | Informational | **Statically verified** | No privileged/socket/host-HOME mounts, dropped capabilities, label-checked cleanup; runtime not exercised due to blocked daemon. |
| I-6 Keyring/upgrade/uninstall/runtime-path review | Informational | **Verified** | Isolated keyring tests; no maintainer scripts; user data survives removal; `AppRun` resolves `APPDIR` from `$0`; pinned helpers except noted residual items. |
| I-7 Supply-chain files/checksums | Informational | **Verified** | 8 pinned images; appimagetool 1.9.1 + type2-runtime 20251108 hashes; rustup-init 1.29.4 hashes; Flatpak commits recorded; Rust 1.101.0 pinned. |

## 6. Release automation and CI status

- `scripts/release/prepare-release.sh` is dry-run only, fail-closed, writes
  manifest/report even on failure, and withholds combined checksums, release
  notes, licenses, and SBOM on failure. Fixture mode passes; real-artifact mode
  fails closed with an accurate missing list. No tags, releases, or publishing
  exist or are implied.
- `.github/workflows/linux.yml` implements `linux-package` (x86_64
  `ubuntu-22.04`, aarch64 native `ubuntu-22.04-arm`), `linux-flatpak`
  (`ubuntu-22.04` with the pinned Ubuntu 24.04 rootfs harness), and
  `linux-verify-artifacts` (artifacts-API
  download + checksum/ELF/smoke/deb install/audit). Inputs `run_flatpak` and
  `run_lifecycle`; path-filtered push/PR/workflow_dispatch triggers;
  `contents: read` + `actions: read`; pinned action SHAs; no secrets.
- `.github/workflows/release.yml` is `workflow_dispatch` only, dry-run only,
  `contents: read`, uploads dry-run outputs; no publishing hook.
- **Hosted results are verified and recorded in `docs/CI.md`.** Run
  `53033419685` (commit `264dd92`) passed all four jobs; the verify report
  shows 485 passed/0 failed/0 skipped, and all 11 hosted Linux artifacts were
  independently downloaded and checksum-verified. `release.yml` was not
  dispatched (validated locally).

## 7. Remaining gaps and blockers

1. **Final remap rebuild and verification rerun (completed, lead):** baseline
   and all artifacts rebuilt with `--remap-path-prefix`; `audit-packages.sh`
   264/0/0; `test-linux-local.sh --all` passed all 7 formats; final hashes are
   in `dist/linux/out/SigilNest-0.1.0-linux-x86_64-SHA256SUMS.txt` and the
   release dry-run manifest.
2. **Hosted CI verified:** `.github/workflows/linux.yml` run `53033419685`
   passed all four jobs (x86_64, native aarch64, Flatpak, artifact
   verification); results are recorded in `docs/CI.md`. `.github/workflows/release.yml`
   was not dispatched on GitHub (validated locally with fixtures and real Linux
   artifacts).
3. **aarch64 not executed locally:** no aarch64 host; native `ubuntu-22.04-arm`
   CI run `53033419685` built and tested aarch64 packages and lifecycle.
   Arch ARM64 is unsupported.
4. **Docker/Podman runtime untested:** daemon inaccessible and rootless
   Podman broken on this host. Enable per owner authorization
   (`sudo systemctl enable --now docker; sudo usermod -aG docker "$USER"`),
   then run `scripts/linux/docker/build-image.sh --all` and a container-backed
   `test-linux-local.sh --backend docker --quick` (and ideally `--all`).
5. **Residual security findings:** L-1, L-2, L-3, L-4, L-5 (partial), L-7,
   L-11 remain open/documented; none are Critical/High.
6. **Flatpak:** binary-source bundle not Flathub-eligible; no AppStream
   screenshots; runtime branch not commit-pinned; host JDK/gamepad limits.
7. **Arch source package:** pinned to legacy `v0.1.0-alpha.3`, builds against
   Arch glibc (observed `GLIBC_2.43` floor), outside the 0.1.0 release set.
8. **Signing:** no package/AppImage/Flatpak/Arch signing; SHA-256 verification
   only.
9. **RPM coverage:** Fedora 44/45 only; no RHEL/Rocky/Alma/openSUSE.
10. **RPM man pages:** rpmlint 2 warnings; no man pages shipped.
11. **Physical verification deferred:** §8.

## 8. M4.4.5 physical verification checklist

- [ ] Physical Wayland/Hyprland (and Omarchy) desktop GUI run for every format:
      window focus, frameless/native frame, resize, keyboard shortcuts,
      clipboard, clean exit.
- [ ] Physical X11 desktop (or XWayland) GUI run: opaque fallback, native
      frame behavior, window identity.
- [ ] Desktop menu entry, icon, and AppStream metadata display in the desktop
      launcher/software center per format.
- [ ] AppImage desktop integration and FUSE direct execution on a real desktop.
- [ ] Live Microsoft device-code sign-in with the bundled public client ID on
      a physical desktop session; Secret Service storage in
      gnome-keyring/KWallet; refresh and re-authentication.
- [ ] Authenticated Minecraft launch and in-game login (owner-controlled;
      never automate real credentials in CI).
- [ ] Real GPU/OpenGL/Vulkan rendering, audio (PulseAudio/PipeWire), and
      gamepad behavior (non-sandboxed formats); confirm the Flatpak gamepad
      limitation.
- [ ] Managed Temurin Java install/repair/remove on a physical desktop
      session, including Flatpak managed Java and host-JDK visibility limits.
- [ ] Real font rendering at 100/125/150/200% scaling on a physical display.
- [ ] Upgrade/removal preserves user data on physical systems for every format,
      including Flatpak `--delete-data`.
- [ ] Physical Windows and macOS verification per their platform guides.

## 9. Measurements

No production `src/` or `rune/` files changed in M4.4.4. The production
Rune/Rust measurements are therefore unchanged from M4.4.3 (same methodology:
`rune/*.rn` excluding `rune/selftest.rn`; `src/*.rs` + `src/native/*.rs`
excluding `#[cfg(test)]`-gated items/modules):

- Raw: **13,928 Rune** vs **8,273 Rust** — ratio **1.68 : 1** (Rune 62.7%).
- Nonblank/noncomment: **13,251 Rune** vs **7,675 Rust** — ratio **1.73 : 1**
  (Rune 63.3%).

M4.4.4 adds packaging, test, and release automation outside the production
application code: `scripts/linux/` (build/test/audit/harness/CI helpers),
`scripts/release/`, `packaging/linux/`, `packaging/release/`, `tests/linux/`,
`.github/workflows/linux.yml`, `.github/workflows/release.yml`, and the
documentation files. These are not counted in the Rune/Rust production ratio
and do not move code between Rune and Rust.

## 10. Reproduce the verification

```sh
# 1. Build the baseline and verify ELF/GLIBC/paths
bash scripts/linux/build-linux.sh --arch x86_64 --force
bash scripts/linux/ci/verify-binary-baseline.sh --arch x86_64 --max-glibc 2.35

# 2. Build all formats
bash scripts/linux/build-portable.sh --arch x86_64
bash scripts/linux/build-appimage.sh --arch x86_64
bash scripts/linux/build-deb.sh --arch x86_64
bash scripts/linux/build-rpm.sh --arch x86_64
bash scripts/linux/build-arch.sh --arch x86_64
bash scripts/linux/build-flatpak.sh --arch x86_64

# 3. Verify (rootfs backend on this host)
bash scripts/linux/test-linux-local.sh --quick
bash scripts/linux/test-linux-local.sh --all
bash scripts/linux/test-desktop.sh
bash scripts/linux/test-runtime.sh
bash scripts/linux/test-java.sh
bash scripts/linux/test-keyring.sh

# 4. Audit and dry-run release preparation
bash scripts/linux/audit-packages.sh
bash scripts/release/test-prepare-release.sh
bash scripts/release/prepare-release.sh --version 0.1.0 \
  --commit "$(git rev-parse HEAD)" --dry-run --fixture \
  --output /tmp/sigilnest-release-dry-run
bash scripts/release/prepare-release.sh --version 0.1.0 \
  --commit "$(git rev-parse HEAD)" --dry-run --artifacts-dir dist/linux/out \
  --output /tmp/sigilnest-release-real-dry-run
```

Report evidence with `SIGILNEST_LINUX_REPORT`/`dist/linux/reports/` and
redact personal paths. Never include tokens, keyring files, or real Minecraft
data.
