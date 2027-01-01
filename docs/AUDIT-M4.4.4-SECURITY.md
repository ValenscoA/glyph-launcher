# SigilNest M4.4.4 — Linux packaging and supply-chain security audit

| Field | Value |
| --- | --- |
| Audit date | 2027-01-01 |
| Repository commit | `6d64106e5dacfad167789674c7377f36dc9dbd67` (working tree has untracked M4.4.4 files) |
| Release version | `0.1.0` (`dist/linux/build-info/x86_64.txt`) |
| Architecture | `x86_64` (Ubuntu 22.04 baseline, glibc 2.35) |
| Scope | `scripts/linux/**`, `packaging/linux/**`, `.github/workflows/*.yml`, `scripts/package-ci-artifact.sh`, `scripts/lib/native-smoke-common.sh`, `scripts/test-native-linux.sh`, and generated artifacts in `dist/linux/out/` |
| Audit tool | `scripts/linux/audit-packages.sh` (new, owned by this audit) |
| Artifact audit snapshot | 289 PASS, 9 FAIL, 1 SKIP, 2 WARN, 31 INFO (`audit-packages.sh` run against `dist/linux/out/`) |

> **Status / release gate (updated 2027-01-01, post-audit remediation):** the original snapshot below found **no Critical findings**, **two High findings** (H-1 rootfs harness PID/IPC/UTS namespace isolation gap; H-2 stale/mismatched SHA-256 checksum for the `sigilnest-0.1.0alpha.3` Arch source package) and **five Medium findings**. **All High and Medium findings (H-1, H-2, M-1..M-5) have since been remediated in source and rebuilt artifacts** (see each finding's updated remediation status and `docs/AUDIT-M4.4.4.md` §5): rootfs now unshares PID/IPC/UTS namespaces, the stale checksum is regenerated and the legacy Arch source package is excluded from the 0.1.0 release set, `--remap-path-prefix` is active in both build baselines and the rebuilt artifacts contain zero `/work/` or `/home/` paths, Flatpak finish-args enforce a strict allowlist, Docker `rustup-init` is pinned and SHA-256 verified, shared checksum updates use `flock` + atomic rename + `0644`, and the Arch source PKGBUILD declares the real `glibc` dependency. The original artifact snapshot and hashes in this document were taken **before** the remap rebuild and are historical only; they are not final release hashes. Final re-audit: `audit-packages.sh` 264 passed/0 failed/0 skipped locally on the rebuilt artifacts, and the hosted verify-job subset 53/0/6. Hosted `Linux Distribution` run `53033419685` (commit `264dd92`) passed all four jobs (verify report 485/0/0). The Linux packaging/audit workflow (`.github/workflows/linux.yml`) and dry-run release workflow (`.github/workflows/release.yml`) exist; the release workflow was validated locally, not dispatched.

---

## 1. Executive summary

- The current 0.1.0 release artifacts (`portable`, `AppImage`, `Flatpak`, `.deb`, `.rpm`, `sigilnest-bin` Arch package) are structurally clean: no maintainer scripts/scriptlets, no setuid/setgid/world-writable entries, no symlinks or hardlinks, all files owned root:root (or 0:0), no `.git`, private keys, account/profile data, caches, test fixtures, Minecraft jars/assets or JDK redistributions, and no literal GitHub/AWS/Slack/JWT/Bearer/token values were found.
- All 0.1.0 ELF binaries are PIE, NX, full RELRO, have no RPATH/RUNPATH, link only the expected `NEEDED` set (`libfontconfig.so.1`, `libgcc_s.so.1`, `libm.so.6`, `libc.so.6`, loader) and require at most `GLIBC_2.35`. The AppImage type-2 runtime is static-pie, PIE, NX, full RELRO, no `NEEDED`, no GLIBC symbol requirements.
- The bundled public OAuth client ID `5754860b-7eec-470b-9c2f-87a49f5e1160` is present twice in every 0.1.0 release binary (`sigilnest` and `sigilnest-gui`) and is intentional (public OAuth client ID, not a secret). The legacy `sigilnest-0.1.0alpha.3` source package predates it and is correctly SKIPped.
- **Snapshot finding M-1 (fixed):** the pre-remap 0.1.0 artifacts embedded 1344 `/work/...` build-container path strings per binary. Both baselines now pass `--remap-path-prefix` (including `CARGO_HOME`); rebuilt artifacts contain zero `/work/` or `/home/` paths, local `audit-packages.sh` is 264/0/0 and the hosted verify audit subset is 53/0/6.
- **Snapshot finding H-2 (fixed):** the legacy `SigilNest-0.1.0-alpha.3-linux-x86_64-SHA256SUMS.txt` recorded a stale checksum; it was regenerated with the locked/atomic helper, and the legacy Arch source package is excluded from the 0.1.0 release matrix.
- **Snapshot finding H-1 (fixed):** the bwrap rootfs harness originally shared the host PID namespace. `scripts/linux/lib/rootfs.sh` now passes `--unshare-pid --unshare-ipc --unshare-uts --new-session --die-with-parent` in addition to `--unshare-user`; host files/HOME/keyrings/environ remain inaccessible.
- **Current status: no unresolved Critical or High findings.** H-1 and H-2 are fixed; M-1..M-5 are fixed; residual Low/Informational items L-1..L-11 are documented below.
- Existing GitHub Actions workflows are in good shape: pinned action SHAs, `permissions: contents: read` (macOS adds `actions: read`), no `pull_request_target`, no `secrets.*`, `persist-credentials: false`, and no untrusted interpolation in `run:` blocks. At the time of the snapshot there was **no Linux packaging/release workflow** (`.github/workflows/linux.yml` and `scripts/release/` were absent), so Linux packaging scripts and this audit were not exercised in CI (L-10). Since then `.github/workflows/linux.yml` and `.github/workflows/release.yml` have been added with the same security properties; `Linux Distribution` run `53033419685` passed all four jobs, and the release workflow was validated locally (not dispatched).

---

## 2. Findings

Severity: Critical / High / Medium / Low / Informational. Each finding lists affected file/line, impact, evidence, recommended correction, remediation status, and regression coverage.

### High

#### H-1. Rootfs harness shares the host PID namespace (and IPC/UTS namespaces)

- **Affected:** `scripts/linux/lib/rootfs.sh:236-243` (`rootfs_run` bwrap argument list; at snapshot time `--unshare-user` only, `--share-net`, no `--unshare-pid`, `--unshare-ipc`, `--unshare-uts`, `--unshare-cgroup-try`, `--new-session`). **Status: fixed** — `--unshare-pid --unshare-ipc --unshare-uts --new-session --die-with-parent` are now passed; `--share-net` remains.
- **Impact:** The rootfs harness is the active test backend when Docker/Podman are unavailable. Package maintainer scripts (run as fake root) and tested binaries can enumerate host processes, read host process command lines (`/proc/<pid>/cmdline`), and send signals (`kill -0` confirmed; actual signals are not blocked by the user namespace for same-uid host processes). This weakens the containment boundary for a compromised artifact and enables DoS against the owner's processes and disclosure of secrets passed on command lines. Host files, HOME, keyrings, SSH keys and `/proc/<pid>/environ`/`maps` remain inaccessible (verified), so this is not a full host escape.
- **Evidence:**
  - Inside `rootfs_run ubuntu2204 --no-repo -- bash -c ...`: `/proc/1/cmdline` is host `/sbin/init splash`; 701 host PIDs visible; host shell PID present; `/proc/<host-pid>/cmdline` readable; `kill -0 <host-pid>` printed `kill -0 ALLOWED`; `/proc/<host-pid>/maps` denied.
  - `scripts/linux/lib/rootfs.sh:242` uses `--share-net` (host network shared); Docker backend (`scripts/linux/docker/run-clean.sh:144-164`) uses Docker's default bridge and isolated PID namespace, so the gap is rootfs-backend-specific.
- **Recommended correction:** Add `--unshare-pid --unshare-ipc --unshare-uts --unshare-cgroup-try --new-session` to the bwrap args (bwrap will mount a fresh `/proc`). Consider `--share-net` only where dependency installation requires it, or document the network exposure. Re-run the rootfs backend tests after the change.
- **Remediation status:** **Fixed** — `scripts/linux/lib/rootfs.sh` now passes `--unshare-pid --unshare-ipc --unshare-uts --new-session --die-with-parent` (plus `--unshare-user`); `--share-net` remains for in-rootfs dependency installation and cgroup namespace is not unshared. Re-run the rootfs tests/isolation probe after the change.
- **Regression coverage:** Add a harness self-check that `/proc/1` is not the host init and `kill -0 <host-pid>` fails; `scripts/linux/audit-packages.sh` does not test the harness isolation. Re-run the rootfs isolation probe after the namespace change.

#### H-2. Stale/mismatched SHA-256 checksum for the Arch source package

- **Affected:** `dist/linux/out/SigilNest-0.1.0-alpha.3-linux-x86_64-SHA256SUMS.txt:1` vs `dist/linux/out/sigilnest-0.1.0alpha.3-1-x86_64.pkg.tar.zst`; producer `scripts/linux/build-arch.sh` + `packaging/linux/arch/arch-rootfs.sh:144-159` (`arch_update_checksum`).
- **Impact:** Consumers verifying the artifact against the published checksum file get a mismatch; release integrity cannot be established for this artifact. The file is also mode `0600` (not world-readable) and the artifact/checksum timestamps differ (checksum `00:14`, artifact `00:19`), indicating the artifact was rewritten without updating the checksum.
- **Evidence:**
  - `sha256sum dist/linux/out/sigilnest-0.1.0alpha.3-1-x86_64.pkg.tar.zst` → `78cef8e1ff62da4a6848540319d3a2008df98a8e8c2ff06569021f6b88ac78e4`.
  - Checksum file line 1 → `5999196863efbac5a620f4490db19fb4b9390b119d35daf18c79100d344fb138  sigilnest-0.1.0alpha.3-1-x86_64.pkg.tar.zst`.
  - `audit-packages.sh` output: `[FAIL] checksum:out:SigilNest-0.1.0-alpha.3-linux-x86_64-SHA256SUMS.txt:mismatch: ... (expected 5999196863ef..., got 78cef8e1ff62...)`.
  - Note: the artifact hash changed during this audit (peer worker was rebuilding it); the mismatch was present before and after the observed rebuild.
- **Recommended correction:** Regenerate the checksum file from the final artifact using the shared locked/atomic checksum helper, `chmod 0644` it, and ensure every code path that writes an artifact (`build-arch.sh --source`, `test-arch.sh` source build, any manual copy) also updates the checksum. Re-run `scripts/linux/audit-packages.sh`.
- **Remediation status:** **Fixed** — checksum regenerated with the locked/atomic helper (`chmod 0644`); the legacy `sigilnest-0.1.0alpha.3` source package is excluded from the 0.1.0 release matrix (see `packaging/release/README.md`). Final audit rerun: 264/0/0 locally on rebuilt artifacts.
- **Regression coverage:** `scripts/linux/audit-packages.sh` checksum-directory audit verifies every entry, stale entries, coverage and checksum file mode; `test-arch.sh` checks sibling checksum only for the artifact it is testing, not all files in `out/`.

### Medium

#### M-1. Build-container absolute paths embedded in all current 0.1.0 binaries (and Arch `.BUILDINFO`)

- **Affected:** `scripts/linux/build-linux.sh:141` (remap added), `scripts/linux/test-runtime.sh:280-285` (at snapshot time only WARN; now FAIL), `dist/linux/stage/x86_64/usr/bin/{sigilnest,sigilnest-gui}`, all 0.1.0 artifacts built from that stage, and `packaging/linux/arch/*` `.BUILDINFO` (`builddir = /work/build`, `startdir = /work/pkgbuild`). **Status: fixed; rebuilt artifacts contain zero `/work/` or `/home/` paths.**
- **Impact:** Release binaries disclose build-container filesystem layout and crate registry paths (`/work/cargo-home/registry/src/index.crates.io-.../...`, `/work/target/release/build/...`). No owner host path (`/home/<user>`) was found. This is information disclosure/reproducibility hygiene, not a credential leak; `.BUILDINFO` additionally leaks the Arch build directory and package list.
- **Evidence:**
  - `strings -a dist/linux/stage/x86_64/usr/bin/sigilnest | grep -c '/work/'` → 1344 (1343 `/work/cargo-home/...` + 1 `/work/target/...`); same count for `sigilnest-gui` and every extracted 0.1.0 artifact.
  - `dist/linux/build-info/x86_64.txt`: `built_utc=2026-12-31T15:50:31Z`, `binary_sha256=8d9d9813320c7391775566a6c5d43ef360c7cff80d8acdd12360d403be413a08`; stage binaries mtime 23:54 (before the remap change).
  - Arch packages: `.BUILDINFO` contains `builddir = /work/build`, `startdir = /work/pkgbuild`; `audit-packages.sh` reports `[FAIL] ...:dev-paths:work-path`.
  - `test-runtime.sh:282` emits only `[WARN]` for `/work/cargo-home` and `/work/target`, so pre-remap binaries pass existing tests.
- **Recommended correction:** Rebuild the staged baseline with the remap (`scripts/linux/build-linux.sh --force`), rebuild all artifacts from the new stage, and re-run `scripts/linux/audit-packages.sh`. For Arch packages, sanitize/rewrite `.BUILDINFO`'s `builddir`/`startdir` (or explicitly waive container-only paths in the audit policy) and rebuild. Consider making `test-runtime.sh` fail on `/work/` after the rebuild.
- **Remediation status:** **Fixed** — both the Ubuntu 22.04 rootfs baseline and host baseline pass `--remap-path-prefix` (including CARGO_HOME); `test-runtime.sh` FAILs on embedded `/work/` paths; `audit-packages.sh` fails on dev/build paths; Arch `.BUILDINFO` paths are sanitized via real `/build` staging. Rebuilt artifacts contain zero `/work/` or `/home/` paths; local audit 264/0/0 and hosted verify audit subset 53/0/6.
- **Regression coverage:** `scripts/linux/audit-packages.sh` (`dev-paths` checks `/home`, `/Users`, `/root`, `/repo`, `/work` in every file including binaries); `test-runtime.sh` embedded-paths check covers `/home`, `/Users`, `/root`, checkout, `/repo/` and now FAILs on `/work/`.

#### M-2. Flatpak finish-args validators are denylist-based, not allowlist-based

- **Affected:** `packaging/linux/flatpak/lib.sh:173-205` (`flatpak_validate_manifest_json`), `scripts/linux/test-flatpak.sh:215-245` and `:252-284` (`check_finish_args_json` / `check_finish_args_yaml`), `scripts/linux/test-flatpak.sh:560-586` (bundle metadata grep).
- **Impact:** The validators reject exact strings such as `--filesystem=host`, `--filesystem=home`, `--socket=session-bus`, `--device=all`, `--talk-name=*`, but accept arbitrary other values of those prefixes. A future manifest could add `--filesystem=/home/<user>` (lib.sh passes; test-flatpak passes because it only rejects `--filesystem=host*`/`home*` prefixes), `--filesystem=/etc`, `--talk-name=org.freedesktop.Flatpak`, `--own-name=...`, or an unexpected `--socket=`. The current shipped manifest/bundle is clean (verified by the audit script).
- **Evidence:**
  - `lib.sh:186-205`: `forbidden` exact list then `for arg in args: if arg.startswith("--filesystem=") ...: pass`.
  - `test-flatpak.sh:244/284`: `bad = [a for a in args if a in forbidden or a.startswith("--filesystem=host") or a.startswith("--filesystem=home")]`.
  - Current bundle metadata: `shared=network;ipc; sockets=x11;wayland;pulseaudio;fallback-x11; devices=dri;` and `org.freedesktop.secrets=talk` only; `audit-packages.sh` reports PASS for `finish-args`, `bus-policy`, `manifest-finish-args`.
- **Recommended correction:** Replace prefix-passthrough with an explicit allowlist (the same allowlist used by `audit-packages.sh`): `--share=network`, `--share=ipc`, `--socket=wayland`, `--socket=fallback-x11` (or `x11`), `--socket=pulseaudio`, `--device=dri`, `--talk-name=org.freedesktop.secrets`; reject every other finish-arg and any filesystem/persistent/bus policy beyond `org.freedesktop.secrets=talk`. Add negative regression fixtures (`--filesystem=/home/...`, `--talk-name=org.freedesktop.Flatpak`, `--socket=session-bus`) to `test-flatpak.sh`.
- **Remediation status:** **Fixed** — `packaging/linux/flatpak/lib.sh` and `scripts/linux/test-flatpak.sh` now enforce a strict allowlist of the seven approved finish args; unknown args fail closed; installed bundle metadata is checked against the approved context/bus policy.
- **Regression coverage:** `scripts/linux/audit-packages.sh` validates bundle metadata and `manifest.json` with an allowlist; `test-flatpak.sh` and `flatpak/lib.sh` enforce the same allowlist (negative fixtures for extra finish-args are recommended).

#### M-3. Docker build images download and pipe the unpinned rustup installer

- **Affected:** `packaging/linux/docker/Dockerfile.{ubuntu2204,ubuntu2404,ubuntu2604,debian12,debian13,fedora44,fedora45}` lines 47-50 and `Dockerfile.archlinux` lines 44-47 (`build` target): `curl ... https://sh.rustup.rs | sh -s -- ... --default-toolchain 1.101.0`.
- **Impact:** Build-dependency supply chain: the installer script is fetched live and executed without a pinned version or SHA-256 verification. The Rust toolchain version is pinned (`1.101.0`) and the base image is pinned by digest, but a compromise of `sh.rustup.rs`/TLS path or a mutable installer could alter the build environment. Only the `build` image target is affected; `test` target does not install Rust, and the default rootfs baseline build uses the host's rustup toolchain (`build-linux.sh:123-138`).
- **Evidence:** `grep -n 'sh.rustup.rs' packaging/linux/docker/Dockerfile.*` → 8 hits, all `curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh ... --default-toolchain 1.101.0`.
- **Recommended correction:** Download a pinned `rustup-init` release binary with a verified SHA-256 (per arch), or preinstall the pinned toolchain from a verified tarball; avoid piping a remote script to `sh`. Alternatively remove the unused `build` target if the shared rootfs build path is authoritative.
- **Remediation status:** **Fixed** — `packaging/linux/docker/install-rust.sh` downloads pinned `rustup-init` 1.29.4 with per-arch SHA-256 verification and Dockerfiles call it (no `curl | sh`). Docker runtime build remains untested because the local daemon is inaccessible.
- **Regression coverage:** None in CI; add an image-build audit/lint check for remote script execution.

#### M-4. Shared SHA-256SUMS updates are not uniformly locked/atomic

- **Affected:** `scripts/linux/build-deb.sh:475-486`, `scripts/linux/build-rpm.sh:175-183`, `scripts/linux/build-appimage.sh:156-162`, `packaging/linux/flatpak/lib.sh:103-115` (`flatpak_merge_sha256`), `packaging/linux/arch/arch-rootfs.sh:144-159` (`arch_update_checksum`). Compare `scripts/linux/build-portable.sh:138-155` (uses `flock` and `chmod 0644`).
- **Impact:** `test-linux-local.sh` defaults to `--jobs 2` and can build multiple formats concurrently. deb/rpm/appimage/flatpak do not take the `.sigilnest-sha256sums.lock` flock used by portable/arch; a lost update can drop a checksum entry. `build-appimage.sh:161` writes the shared file in place (`sort ... > "$sums"`) rather than atomic rename, so an interrupted build can leave a truncated checksum file. `flatpak_merge_sha256` and `arch_update_checksum` move a `mktemp` file (mode 0600) over the shared file, producing mode 0600 checksum files (observed on both `dist/linux/out/*SHA256SUMS.txt`).
- **Evidence:**
  - `stat -c '%a %n' dist/linux/out/*SHA256SUMS.txt` → `600` for both files; `[WARN] checksum:out:...:mode: checksum file is not world-readable (0o600)`.
  - Current main `SigilNest-0.1.0-linux-x86_64-SHA256SUMS.txt` contains all 6 expected entries and all 6 verified (no lost update observed in this snapshot).
- **Recommended correction:** Add one shared helper in `scripts/linux/common.sh` (or each script) that takes the flock on `$out_dir/.sigilnest-sha256sums.lock`, preserves existing valid entries, writes to a temp file in `$out_dir`, `chmod 0644`, and atomically `mv`s into place; use it in deb/rpm/appimage/flatpak/arch/portable.
- **Remediation status:** **Fixed** — `linux_merge_checksum` (flock + atomic rename + `chmod 0644` + sort) is used by portable/AppImage/deb/rpm; Arch and Flatpak checksum helpers now use `flock`, atomic rename, and mode `0644`.
- **Regression coverage:** `audit-packages.sh` checks checksum mode, format, coverage and mismatch; `test-linux-local.sh` exercises concurrent builds (`--jobs 2`); add a dedicated concurrency test for the shared helper.

#### M-5. Arch source package declares `glibc>=2.35` but the built binary requires `GLIBC_2.43`

- **Affected:** `packaging/linux/arch/sigilnest/PKGBUILD:9,15,32` (`pkgver=0.1.0alpha.3`, `depends=('glibc>=2.35' ...)`, `_tag="v0.1.0-alpha.3"`), built artifact `sigilnest-0.1.0alpha.3-1-x86_64.pkg.tar.zst`.
- **Impact:** The source package is built inside the rolling `archlinux` rootfs (`build-arch.sh --source`), so its binary links against Arch's current glibc (2.43), while the package metadata claims only `glibc>=2.35`. Dependency metadata understates the real requirement, and the source package is pinned to an older release (`v0.1.0-alpha.3`) that also predates the bundled public client ID and the current `0.1.0` packaging. On Arch current this installs, but the metadata is inaccurate and the release artifact set mixes versions.
- **Evidence:**
  - `audit-packages.sh` output: `[FAIL] sigilnest-0.1.0alpha.3-1-x86_64.pkg.tar.zst:usr/bin/sigilnest:glibc: max GLIBC_2.43 exceeds baseline 2.35`; `.PKGINFO`: `pkgver = 0.1.0alpha.3-1`, `depend = glibc>=2.35`; `[SKIP] ...:client-id: legacy pinned source tag predates bundled public client ID`.
  - `packaging/linux/arch/sigilnest/PKGBUILD:32` `_tag="v0.1.0-alpha.3"`; source tarball SHA-256 pinned (`38adcb7cc59f...`) and `.MTREE` 37 digests verified.
- **Recommended correction:** Update the source PKGBUILD to the current release tag/version (or explicitly document it as a legacy AUR package outside the M4.4.4 release set), declare the real glibc requirement for Arch-built packages (`glibc` or actual version), and rebuild/re-checksum. Decide whether the `sigilnest-0.1.0alpha.3` artifact belongs in `dist/linux/out`.
- **Remediation status:** **Fixed** — `packaging/linux/arch/sigilnest/PKGBUILD` now declares `depends=('glibc' 'fontconfig' 'hicolor-icon-theme')` (real Arch build requirement) with an explanatory comment; the binary package keeps `glibc>=2.35`. The legacy source package remains outside the 0.1.0 release set.
- **Regression coverage:** `audit-packages.sh` compares max GLIBC against baseline 2.35 for every ELF; `test-arch.sh` source checks do not check GLIBC symbol versions or declared glibc dependency (source package is outside the 0.1.0 release set).

### Low

#### L-1. RPM build strips `.comment` from binaries and does not verify the packaged binary hash

- **Affected:** `packaging/linux/rpm/sigilnest.spec:63-66`, `scripts/linux/build-rpm.sh:165-183`.
- **Impact:** The RPM payload binary differs byte-for-byte from the staged binary (`sha256 2ce4097731114e9afebfca86d929958b0c723d8f3e0b3493b3bc83f4dabbf49d` vs staged `8d9d9813...`); the difference is removal of the 256-byte `.comment` section by rpmbuild's brp-strip (BuildID unchanged `35db60af...`). This is benign but means the RPM does not carry the exact staged artifact and `build-rpm.sh` has no integrity assertion (unlike `build-arch.sh:359-367` which compares binary hashes).
- **Recommended correction:** Either disable the `.comment` stripping for this prebuilt payload or add an explicit post-build verification that the ELF is functionally identical (BuildID/sections check) and document the allowed transform; add a binary-hash check comparable to Arch.
- **Remediation status:** **Open (accepted/documented)** — `.comment` stripping is documented in `packaging/release/README.md` and `docs/RELEASE-PREPARATION.md`; release preparation checks ELF build-ID equality; no build-time RPM binary hash assertion yet.
- **Regression coverage:** `audit-packages.sh` audits RPM ELF properties/client ID; release preparation checks build-ID equality; add a build-time hash/diff assertion.

#### L-2. Unvalidated version/pkgrel/runtime strings are interpolated into generated packaging files

- **Affected:** `scripts/linux/build-arch.sh:153` (`sed -i ... pkgver=${archver} ... pkgrel=${pkgrel}`), `packaging/linux/flatpak/lib.sh:46-48` (`sed @RUNTIME_VERSION@`), `scripts/linux/build-deb.sh:214-218` (`sed @DEBVERSION@`, `@DEPENDS@`), plus version-derived artifact/checksum filenames in `build-{deb,rpm,arch,flatpak,appimage}.sh` and `linux_version`/`--version`/`SIGILNEST_VERSION`/`SIGILNEST_PKGREL`.
- **Impact:** Build inputs are trusted local CLI/env values, but a version containing a newline or sed delimiter (`|`) can corrupt the generated work PKGBUILD (which makepkg executes), manifest, or control file, or introduce path traversal in output filenames. No remote/untrusted input reaches these paths.
- **Recommended correction:** Validate versions against a strict pattern (e.g. `^[0-9A-Za-z.+~_-]+$`), pkgrel as digits, Flatpak runtime as `^[0-9]{2}\.[0-9]{2}$`; avoid sed for data insertion or escape metacharacters; reject `/` and newlines in version values.
- **Remediation status:** **Open (release script validates; packaging scripts do not)** — `prepare-release.sh` validates version/pkgrel; packaging scripts still interpolate trusted local inputs via `sed`.
- **Regression coverage:** Add unit/negative tests for invalid `--version`/`SIGILNEST_PKGREL` values.

#### L-3. Flathub runtime/SDK is version-pinned but not commit-pinned at build time

- **Affected:** `scripts/linux/build-flatpak.sh:230-233,273-275`, `packaging/linux/flatpak/lib.sh:13-17`.
- **Impact:** Builds install `org.freedesktop.Platform//26.08` / `org.freedesktop.Sdk//26.08` from Flathub without pinning the resolved commit digest; the version tag is mutable and future rebuilds can pick up different runtime/SDK commits. Flathub repo metadata is GPG-signed, and the built bundle records the resolved commits in `files/manifest.json` (`runtime-commit=55c0997e...`, `sdk-commit=70c90e91...` for the current artifact).
- **Recommended correction:** Pin the runtime/SDK commit digests in the build script/manifest or verify the resolved commits against expected values and record them in release metadata.
- **Remediation status:** **Open (documented)** — branch 26.08 pinned; resolved commits recorded in `packaging/linux/flatpak/README.md` and bundle `manifest.json`; commit pinning not implemented.
- **Regression coverage:** `audit-packages.sh` reports resolved commits from `manifest.json`; add an expected-commit check when pinning is implemented.

#### L-4. AppImage tool extraction cache marker does not verify extracted contents

- **Affected:** `scripts/linux/lib/appimage-tools.sh:108-135` (`appimage_ensure_appimagetool`), `:73-91` (`_appimage_fetch_verified`).
- **Impact:** The downloaded AppImage is SHA-256 verified before extraction (good), but the extracted `AppDir` is reused based only on a `.verified` marker containing the expected hash; a local attacker with write access to `dist/linux/cache/tools` can modify the extracted `AppRun`/`appimagetool`/`mksquashfs` without invalidating the marker. `_appimage_fetch_verified` uses `curl -fsSL` without `--proto '=https'` (URL is hard-coded HTTPS, minor hardening gap).
- **Recommended correction:** Verify extracted tool hashes against a pinned manifest (or re-extract into a private temp dir each build), set cache directory permissions, and add `--proto '=https' --tlsv1.2` to curl.
- **Remediation status:** **Open** — downloads remain SHA-256 verified; extracted cache reuse still relies on `.verified`.
- **Regression coverage:** None for cache tampering.

#### L-5. Rootfs harness name/path handling and layer extraction hardening

- **Affected:** `scripts/linux/lib/rootfs.sh:32-47` (`rootfs_dir`/`rootfs_lookup`), `:166-177` (`rootfs_fetch` layer extraction). **Status: partially fixed** — image operations validate names against `images.lock`; `rootfs_dir` itself still concatenates the name and layer extraction uses `--no-same-owner` without `--no-same-permissions`.
- **Impact:** `rootfs_dir` concatenates an unvalidated name into `dist/linux/rootfs/$name`; all current callers pass fixed names, but an external caller could traverse outside the rootfs cache. Layer extraction uses `tar -xf ... --no-same-owner` without `--no-same-permissions` or explicit path validation; layers are digest-pinned official images, so risk is low, but setuid bits in extracted layers could be preserved on the host cache.
- **Recommended correction:** Validate rootfs names against `^[a-z0-9]+$` and require them to exist in `images.lock`; extract with `--no-same-permissions` and/or validate members; ensure cache files are not setuid.
- **Remediation status:** **Partially fixed** — image operations validate names against `images.lock` (`rootfs_lookup`); `rootfs_dir` still concatenates a name and layer extraction still uses `--no-same-owner` without `--no-same-permissions`.
- **Regression coverage:** None.

#### L-6. `test-runtime.sh` only WARNs on embedded `/work/` build paths

- **Affected:** `scripts/linux/test-runtime.sh:280-285`.
- **Impact:** The pre-remap binaries pass the existing test suite because `/work/cargo-home` and `/work/target` paths are reported as WARN, not FAIL. Without the new audit script, a regression that drops `--remap-path-prefix` would not fail tests.
- **Recommended correction:** After the remap rebuild, make `/work/` hits a FAIL (or gate WARN on a development baseline flag).
- **Remediation status:** **Fixed** — `test-runtime.sh` now emits `[FAIL]` for embedded `/work/` build paths (remap regression check).
- **Regression coverage:** `scripts/linux/audit-packages.sh` fails on `/work/`; `test-runtime.sh` fails on `/work/`.

#### L-7. Log redaction is limited to HOME, work paths and one token env variable

- **Affected:** `scripts/linux/common.sh:24-40` (`linux_redact`).
- **Impact:** Reports/logs redact `$HOME`, registered work dirs, and `SIGILNEST_MINECRAFT_ACCESS_TOKEN` only. GitHub tokens, Microsoft refresh/access tokens from other env vars, tokens in CLI args, or `/home/<user>` when `HOME` is unset are not redacted. Current test scripts avoid printing token values and several explicitly grep for token-like output, but the shared helper is not a general secret scrubber.
- **Recommended correction:** Extend redaction to common token patterns (`ghp_`, `github_pat_`, `Bearer ...`, JWT) and relevant auth env variables, and avoid passing secrets in CLI args.
- **Remediation status:** **Open** — `linux_redact` unchanged (HOME, work paths, `SIGILNEST_MINECRAFT_ACCESS_TOKEN`).
- **Regression coverage:** Existing tests check accounts-status output for token-like strings; no direct redaction unit test.

#### L-8. Shared checksum files are mode 0600

- **Affected:** `packaging/linux/flatpak/lib.sh:108-114`, `packaging/linux/arch/arch-rootfs.sh:149-158` (mktemp+mv without chmod); `dist/linux/out/*SHA256SUMS.txt`.
- **Impact:** Release checksum files are not readable by other users/automated consumers (mode 0600); inconsistent with `build-portable.sh:155` which sets 0644. No security exposure, but a release usability/integrity-handling defect. (Root cause overlaps M-4.)
- **Recommended correction:** Set `chmod 0644` on checksum files after atomic move in the shared helper.
- **Remediation status:** **Fixed** — all checksum helpers now write mode `0644`.
- **Regression coverage:** `audit-packages.sh` emits WARN for non-world-readable checksum files.

#### L-9. Contract/documentation mismatches for Flatpak permissions and runtime version

- **Affected:** `packaging/linux/common/CONTRACT.md:155` (names `docs/LINUX-PACKAGING.md` for extra-permission justification and runtime 24.08), `packaging/linux/flatpak/lib.sh:12-17` / `com.sigilnest.launcher.yml*` (runtime 26.08), `packaging/linux/flatpak/README.md:32-46,68-86` (rationale and permission justification).
- **Impact:** `docs/LINUX-PACKAGING.md` does not exist; permission justification lives in `packaging/linux/flatpak/README.md`. `CONTRACT.md` still names Freedesktop 24.08 while the manifest uses 26.08 (README documents 24.08 EOL and 26.08 support). Documentation drift can cause future permission/runtime changes to skip review.
- **Recommended correction:** Update `CONTRACT.md` (lead-owned) to 26.08 and either add `docs/LINUX-PACKAGING.md` or point the contract at the README; record finish-args justification in the contract-named file.
- **Remediation status:** **Fixed** — `CONTRACT.md` now names Freedesktop 26.08 and `docs/LINUX-PACKAGING.md` exists with the finish-args justification (also in `packaging/linux/flatpak/README.md`).
- **Regression coverage:** `audit-packages.sh` checks finish-args allowlist; no doc-reference check.

#### L-10. No Linux packaging/audit workflow or release workflow in CI

- **Affected:** `.github/workflows/` (`ci.yml`, `macos.yml`, `windows.yml`; at snapshot time no `linux.yml`), `scripts/release/` absent. **Status: fixed** — `linux.yml` and `release.yml` added; `Linux Distribution` run `53033419685` passed all four jobs (release workflow validated locally only).
- **Impact:** Linux packaging scripts (`build-*.sh`, `test-*.sh`, `audit-packages.sh`) are not run by CI; regressions (e.g. checksum races, finish-args validation, build-path leakage) are caught only by local runs. Existing workflows are secure (see I-4) but do not cover Linux distribution artifacts.
- **Recommended correction:** Add a Linux packaging/audit workflow (with `permissions: contents: read`, pinned action SHAs, `persist-credentials: false`, no secrets, no `pull_request_target`) that runs `bash -n`, `audit-packages.sh`, and the format tests in the pinned rootfs/container environment; add release automation only with least-privilege permissions and environment protection.
- **Remediation status:** **Fixed** — `.github/workflows/linux.yml` (Linux Distribution) and `.github/workflows/release.yml` (dry-run release preparation) added with pinned action SHAs, read-only permissions (`contents: read`, `actions: read`), no secrets, no `pull_request_target`, and no publishing hook. `Linux Distribution` run `53033419685` (commit `264dd92`) passed all four jobs; `release.yml` was validated locally, not dispatched.
- **Regression coverage:** None until workflow lands; `audit-packages.sh` is CI-ready and exits non-zero on FAIL.

#### L-11. Test-time dependency/tool installation from mutable distribution repositories

- **Affected:** `scripts/linux/build-deb.sh:128-160` (apt packages/lintian download), `scripts/linux/test-deb.sh:537-539` (apt update/install), `scripts/linux/test-rpm.sh:180-197,309` (dnf install), `scripts/linux/test-arch.sh:227-247` (pacman/namcap), `scripts/linux/build-flatpak.sh:230-233,273-275` and `scripts/linux/test-flatpak.sh:532-533` (Flathub runtime/SDK), `scripts/linux/build-linux.sh:114-121` (apt build deps).
- **Impact:** Container/rootfs base images are digest-pinned, but test/build tooling and runtime dependencies are installed from signed distro/Flathub repos at mutable versions. A compromised repo or upstream package could affect tests/build environment. This is standard for clean-distro testing and bounded by image isolation; document as accepted residual risk or pin package versions/checksums where practical.
- **Recommended correction:** Keep base image digests pinned; record installed package versions in reports; optionally pin critical test tools (lintian/rpmlint/namcap) or use snapshot repositories.
- **Remediation status:** Accepted residual risk / open hardening.
- **Regression coverage:** Reports record tool versions where scripts log them; no pinning check.

### Informational

#### I-1. Bundled public OAuth client ID is present and intentional

- `5754860b-7eec-470b-9c2f-87a49f5e1160` is present twice in `usr/bin/sigilnest` and twice in `usr/bin/sigilnest-gui` in every 0.1.0 artifact (portable, AppImage, Flatpak, deb, rpm, arch-bin); `audit-packages.sh` reports PASS `client-id`. The design doc (`docs/M4.4.4-LINUX-DESIGN.md:50-54,596-601`) and CI (`ci.yml:163-166`) assert the same public client ID. The legacy `0.1.0alpha.3` source package lacks it (SKIP, expected).
- No private key material, GitHub tokens (`ghp_`/`github_pat_`), AWS keys, Slack tokens, JWTs, Bearer tokens, or literal token/device-code values were found. Auth identifiers (`access_token`, `refresh_token`, `device_code`, etc.) appear as code identifiers/URLs/`<redacted>` placeholder only; reported INFO, not FAIL.

#### I-2. Current artifact structural/ELF audit results are clean

- No setuid/setgid, world-writable, symlink/hardlink, `.git`, private-key, credential/profile, cache, fixture, Minecraft jar/asset or JDK redistribution entries in any current artifact.
- All archive entries owned 0:0/root:root; Debian control archive contains only `control` and `md5sums`; no maintainer scripts in deb/rpm/arch; Arch `.MTREE` verified (18 entries binary, 37 entries source); Debian `md5sums` 21/21 verified; portable internal `SHA256SUMS` 21/21 verified; build-info `binary_sha256` matches packaged binaries.
- ELF: all 0.1.0 binaries PIE, NX, full RELRO, no RPATH/RUNPATH, `NEEDED` = `libfontconfig.so.1 libgcc_s.so.1 libm.so.6 libc.so.6 ld-linux-x86-64.so.2`, max `GLIBC_2.35`. AppImage runtime: static-pie, PIE, NX, full RELRO, no `NEEDED`, no GLIBC requirements.
- Flatpak bundle: `com.sigilnest.launcher`, runtime `org.freedesktop.Platform/x86_64/26.08`, SDK `org.freedesktop.Sdk/x86_64/26.08`, finish args `shared=network;ipc`, `sockets=x11;wayland;pulseaudio;fallback-x11`, `devices=dri`, session bus only `org.freedesktop.secrets=talk`; no filesystems/persistent/system bus; all ostree entries owned 0:0 with no setuid/setgid/world-writable/symlinks; all manifest sources local.

#### I-3. Non-sensitive development examples and fixtures in documentation/self-test

- `README.md` (shipped in docs) contains `/tmp/m431-live`, `/tmp/sigilnest-e2e` and `target/debug/sigilnest` development verification notes; `selftest.rn` contains `/tmp/selftest/...` and fixture UUIDs (`00000000-...`, `00001111-aaaa-...`, `22222222-...`). These are intentional documentation/self-test fixtures, not account data or credentials; `audit-packages.sh` reports them as INFO (`dev-tmp-examples`, `uuid-literals`). No `accounts.json`/profile files or real account UUIDs/profiles were found in artifacts.

#### I-4. Existing GitHub Actions workflows pass the security checklist

- `ci.yml`, `macos.yml`, `windows.yml`: `permissions: contents: read` (`macos.yml` adds `actions: read` for read-only artifact API download); actions pinned to immutable SHAs (`actions/checkout@3d3c42e5...` v7.0.1, `dtolnay/rust-toolchain@d915a31d...`, `Swatinem/rust-cache@d1527c8f...`, `actions/upload-artifact@cf430e03...`); `persist-credentials: false`; no `pull_request_target`, no `secrets.*`, no `write` permissions; `${{ matrix.* }}` values come from static workflow matrix definitions, not untrusted event fields; `SIGILNEST_TESTING_DOC` passed via env; Windows Inno Setup download verifies SHA-256 (`8a5a6711...`) and Authenticode signer `Pyrsys`. No workflow injection was identified.
- `ci.yml` does not run Linux packaging/audit scripts (see L-10).

#### I-5. Docker test containers use least-privilege settings

- `scripts/linux/docker/run-clean.sh:144-164`: no `--privileged`, no Docker socket mount, no host HOME/keyring mount, no host network (`--share-net` not used), artifact bind-mounted read-only at `/artifact/<name>`, `--tmpfs /tmp:rw,nosuid,nodev,size=256m`, `--security-opt=no-new-privileges`, `--pids-limit=1024`, capabilities dropped and only package-install essentials added (`CHOWN`, `DAC_OVERRIDE`, `FOWNER`, `SETGID`, `SETUID`, `MKNOD`, `AUDIT_WRITE`, `KILL`). Container cleanup verifies the `sigilnest.m444=1` label before removing only the exact container ID.
- `packaging/linux/docker/Dockerfile.*` `FROM` lines all match `scripts/linux/lib/images.lock` index digests (verified for all 8 images); no `COPY`/`ADD` from host context. `build-image.sh` builds with no privileged/socket flags.

#### I-6. Keyring, upgrade/uninstall and runtime search-path review

- **Keyring access:** `scripts/linux/test-keyring.sh` runs every CLI invocation under `env -i` with isolated `HOME`, `XDG_*`, `TMPDIR` and an isolated `DBUS_SESSION_BUS_ADDRESS`/`gnome-keyring-daemon` control directory (`test-keyring.sh:80-125,186-260`); it never uses the owner's real session bus or keyring, and verifies the release binary ignores the debug-only `SIGILNEST_KEYRING_TEST_DIR` hook. `scripts/linux/test-flatpak.sh:670-700` similarly uses a disposable `dbus-run-session` + `gnome-keyring-daemon` under an isolated `HOME`/`XDG_RUNTIME_DIR`. `scripts/linux/test-linux-local.sh` and `test-deb.sh`/`test-rpm.sh` run as uid 1000 with synthetic HOME/XDG under `/work`. No script mounts or reads the owner's real keyring.
- **Upgrade/uninstall safety:** packages install only under `/usr` (FHS check PASS), contain no maintainer scripts/scriptlets, and lifecycle tests (`test-deb.sh`, `test-rpm.sh`, `test-arch.sh`, `test-linux-local.sh`) run `apt-get remove/purge`, `dnf remove`, `pacman -R` and verify XDG user data under the isolated HOME survives. `%files`/`dpkg`/`pacman` file lists match the staged tree; no conffiles or pre/post scripts.
- **Runtime search paths / external helpers:** `packaging/linux/appimage/AppRun:1-45` resolves `APPDIR` from `$0` (or runtime `APPDIR`) with a bounded symlink loop, prepends only `$APPDIR/usr/bin` to `PATH`, and `exec`s the bundled binary; desktop `Exec=sigilnest gui`, `TryExec=sigilnest`, `Icon=com.sigilnest.launcher`; Flatpak `command=sigilnest`. External build helpers are pinned/verified where downloaded (AppImage tools SHA-256; Inno Setup hash+Authenticode; rootfs layers SHA-256), except the unpinned rustup installer (M-3) and Flathub runtime commits (L-3).

#### I-7. Supply-chain files and checksums observed

- `scripts/linux/lib/images.lock`: 8 images pinned by index + amd64/arm64 manifest digests (`ubuntu2204`, `ubuntu2404`, `ubuntu2604`, `debian12`, `debian13`, `fedora44`, `fedora45`, `archlinux`); `rootfs_fetch` verifies every layer SHA-256 before extraction (`rootfs.sh:166-177`).
- AppImage tools: `appimagetool 1.9.1` (`x86_64` `ed4ce84f0d9caff66f50bcca6ff6f35aae54ce8135408b3fa33abfc3cb384eb0`, `aarch64` `f0837e7448a0c1e4e650a93bb3e85802546e60654ef287576f46c71c126a9158`); `type2-runtime 20251108` (`x86_64` `2fca8b443c92510f1483a883f60061ad09b46b978b2631c807cd873a47ec260d`, `aarch64` `00cbdfcf917cc6c0ff6d3347d59e0ca1f7f45a6df1a428a0d6d8a78664d87444`).
- Arch source PKGBUILD: `v0.1.0-alpha.3`; source tarball sha256 `38adcb7cc59f08ab0d222b1ea7a50e950dd20592810c9fc69d5a3a60b4bc4151`; desktop `f94509f7...`; metainfo `b46804a5...`; `.SRCINFO` present.
- Flatpak: runtime/SDK `26.08`; current bundle records `runtime-commit=55c0997eecae4eeeb6701b6f95c830388eee17280bb4d9e48f5e50368200188b`, `sdk-commit=70c90e913d4355dc4295e354e5ea9e163317782fbbf9795ece52f96079637dce` (not build-time pinned, L-3).
- Rust toolchain `1.101.0` (MSRV `1.95`) pinned in `build-linux.sh:52`, `ci.yml:105-107,295`, Dockerfiles; host rustup toolchain bind-mounted read-only (`build-linux.sh:123-138`), not checksum-pinned.
- Build/test tooling installed inside rootfs/container from apt/dnf/pacman/Flathub at test time (L-11); `lintian` dependency closure extracted from Ubuntu repo packages in `build-deb.sh:144-160` with `--no-same-owner --keep-directory-symlink` (signed repo packages).
- `LICENSE`/`THIRD-PARTY.md`/`README.md` present in all 0.1.0 artifacts; Debian `copyright` DEP-5 GPL-3.0-only; RPM `License: GPL-3.0-only`; Arch `license = GPL-3.0-only`; Flatpak licenses under `/app/share/licenses/com.sigilnest.launcher/`.

---

## 3. Artifact content audit results (snapshot)

Run command:

```bash
bash scripts/linux/audit-packages.sh
```

Snapshot result: **289 PASS, 9 FAIL, 1 SKIP, 2 WARN, 31 INFO**; exit status 1. `dist/linux/out` contents are being updated by parallel workers; re-run after final rebuild.

| Artifact | SHA-256 (snapshot) | Checksum | Key audit result |
| --- | --- | --- | --- |
| `SigilNest-0.1.0-linux-x86_64.AppImage` | `b41370684d5b40542bfc70d3cc7ff9162bb58d981a9a5a908f1ca46a7ec2e8fa` | PASS | Runtime static-pie PIE/NX/full RELRO/no NEEDED/no GLIBC; binaries ELF PASS, client ID PASS (2x); build-info matches; FAIL: `/work/` x1344 in both binaries |
| `SigilNest-0.1.0-linux-x86_64.tar.gz` | `32501450baf22043cb5ba0c0cf7c41db8d9fb71b1f4544549b0fa04482670f83` | PASS | 21 internal SHA256SUMS verified; root:root; no links/setid; build-info matches; client ID PASS; FAIL: `/work/` x1344 in both binaries |
| `com.sigilnest.launcher-0.1.0-x86_64.flatpak` | `9ee71f0f115d7fb9c1fc8389a74a67ae35002542849ecf1f92649b302ce698ea` | PASS | App ID/runtime/SDK/command PASS; finish-args allowlist PASS; only `org.freedesktop.secrets=talk`; ostree ownership/modes/links PASS; client ID PASS; FAIL: `/work/` x1344 in both binaries |
| `sigilnest-0.1.0-1.x86_64.rpm` | `24315185e671d814248ace2e562fd5a2ae4905ae85fed4f21779d517176ee70a` | PASS | No scriptlets; root:root; modes/links/FHS PASS; client ID PASS; FAIL: `/work/` x1344; binary differs from stage by `.comment` (L-1) |
| `sigilnest_0.1.0_amd64.deb` | `1103632d9f6a56a88199a00da281b6193f9239b9d6719f81f5a29342fed6c32e` | PASS | Control only `control`+`md5sums`; no maintainer scripts; md5sums 21/21; Depends libc6>=2.35; client ID PASS; FAIL: `/work/` x1344 |
| `sigilnest-bin-0.1.0-1-x86_64.pkg.tar.zst` | `1f8be4430630895ee557577711d8ab44b927227b78acc1dc95c638701ede8af9` | PASS | No `.INSTALL`/`.CHANGELOG`; `.MTREE` 18/18; client ID PASS; FAIL: `/work/` x1344 in binaries + `.BUILDINFO` `/work/build`,`/work/pkgbuild` |
| `sigilnest-0.1.0alpha.3-1-x86_64.pkg.tar.zst` | `78cef8e1ff62da4a6848540319d3a2008df98a8e8c2ff06569021f6b88ac78e4` | **FAIL (stale: expects `5999196863ef...`)** | `.MTREE` 37/37; no scriptlets; legacy tag (no client ID, SKIP); FAIL: `.BUILDINFO` `/work/`; FAIL: max `GLIBC_2.43` > baseline 2.35 |

Other snapshot observations:

- `[WARN] checksum:out:...:mode`: both `*SHA256SUMS.txt` files are mode `0600`.
- `[FAIL] checksum:out:SigilNest-0.1.0-alpha.3-linux-x86_64-SHA256SUMS.txt:mismatch` (H-2).
- No `[SKIP]` except legacy source package client-ID check; no `[WARN]` other than checksum modes.
- Audit script did not execute any artifact: AppImage inspected with `7z`, deb with `ar`/`tar`/`zstd`, Arch with `zstd`/`tar`, RPM with `rpm`/`rpm2cpio`/`cpio` inside the cached Fedora 45 rootfs, Flatpak with `flatpak build-import-bundle`/`ostree` inside the cached Ubuntu 24.04 rootfs.

---

## 4. Residual risks

1. **Rebuild completed:** binaries and artifacts were rebuilt with `--remap-path-prefix` (zero `/work/` or `/home/` paths); H-2, M-1, M-5 and checksum modes are fixed; `audit-packages.sh` passes 264/0/0 locally and the hosted verify-job subset passes 53/0/6. Arch `.BUILDINFO` paths are sanitized to `/build`.
2. **Rootfs harness isolation (H-1 fixed):** PID/IPC/UTS namespaces are now unshared (`--unshare-pid --unshare-ipc --unshare-uts --new-session`); the rootfs backend remains intended for disposable test environments only, and Docker/Podman backends remain available when a daemon is accessible.
3. **Mutable build/test dependencies:** Flathub runtime/SDK commits and distro package versions are not pinned (L-3, L-11); base images are digest-pinned.
4. **Flatpak permission policy (M-2 fixed):** validators enforce a strict allowlist of the seven approved finish args and installed bundle metadata; future manifest changes that widen permissions fail tests.
5. **Local build tooling cache:** AppImage extraction cache marker is not content-verified (L-4); host rustup toolchain is trusted (no checksum pin).
6. **Redaction coverage:** `linux_redact` does not scrub arbitrary token patterns (L-7); tests avoid printing credentials, but reports could leak if new tests print raw output.
7. **RPM payload transform:** RPM binaries are stripped of `.comment` by rpmbuild; no build-time hash equivalence assertion (L-1).
8. **Legacy Arch source package (H-2/M-5 fixed):** `sigilnest-0.1.0alpha.3` is pinned to the latest existing release tag, built in the Arch rootfs, declares unversioned `glibc`, and is excluded from the 0.1.0 release matrix; a future source PKGBUILD should track the next release tag.

---

## 5. Verification performed

- `bash -n scripts/linux/audit-packages.sh` — passed.
- `bash scripts/linux/audit-packages.sh --help` — passed.
- `bash scripts/linux/audit-packages.sh` against `dist/linux/out/` — 289 PASS, 9 FAIL, 1 SKIP, 2 WARN (exit 1; expected due to H-2, M-1, M-5).
- `bash scripts/linux/audit-packages.sh --artifact dist/linux/out/sigilnest_0.1.0_amd64.deb` — 51 PASS, 2 FAIL (dev-paths + stale sibling checksum in parent dir), exit 1.
- `bash scripts/linux/audit-packages.sh --no-rootfs --artifact dist/linux/out/sigilnest-0.1.0-1.x86_64.rpm` — RPM inspection SKIP with reason; checksum FAIL; exit 1.
- Rootfs isolation probe (`rootfs_run ubuntu2204 --work ... --no-repo -- bash -c ...`): host PID 1 and 701 host PIDs visible; host PID `cmdline` readable; `kill -0` allowed; `/proc/<pid>/maps` denied.
- Dockerfile pin verification: all 8 `packaging/linux/docker/Dockerfile.*` `FROM` lines match `scripts/linux/lib/images.lock` index digests.
- Checksum verification: `sha256sum -c` on `SigilNest-0.1.0-linux-x86_64-SHA256SUMS.txt` → all 6 OK; `SigilNest-0.1.0-alpha.3-linux-x86_64-SHA256SUMS.txt` → FAILED (stale).
- No artifacts were executed during the audit; only read/extract operations and rootfs-contained `rpm`/`flatpak`/`ostree` inspection commands.

---

## 6. Handoff / re-audit requirement

- Files created/modified by this audit: `scripts/linux/audit-packages.sh` (new), `docs/AUDIT-M4.4.4-SECURITY.md` (new). No other files were edited.
- **Re-run `scripts/linux/audit-packages.sh` after:**
  1. `scripts/linux/build-linux.sh --force` rebuild with `--remap-path-prefix` and rebuild of portable/AppImage/deb/rpm/arch/Flatpak artifacts;
  2. Arch source PKGBUILD/checksum update (H-2, M-5) and `.BUILDINFO` decision;
  3. any final Flatpak/Arch/Docker/CI/release automation landing.
- The artifact snapshot above reflects the working tree at the time of this audit; peer workers were actively updating `dist/linux/out/` during the audit (the `sigilnest-0.1.0alpha.3` artifact hash changed between runs). Re-audit is required for final release sign-off.
