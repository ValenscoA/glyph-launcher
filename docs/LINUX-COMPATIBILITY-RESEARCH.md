# SigilNest M4.4.4 — Linux runtime compatibility research

> **Post-research status note (2027-01-01):** this document records the
> baseline audit performed before the final remap rebuild and before the
> remaining packaging/CI/docs landed. Stale facts corrected here: the
> `--remap-path-prefix` rebuild is implemented in `build-linux.sh` and the
> rebuilt artifacts have zero embedded build paths (the binaries measured in
> this document were pre-remap), the Flatpak bundle now exists and is tested
> (`dist/linux/out/com.sigilnest.launcher-0.1.0-x86_64.flatpak`; see
> `docs/AUDIT-M4.4.4.md`), `docs/LINUX.md` and `docs/LINUX-PACKAGING.md` now
> exist, `CONTRACT.md` now names Freedesktop 26.08, `test-runtime.sh` now
> FAILs on embedded `/work/` build paths, and the rootfs harness now unshares
> PID/IPC/UTS namespaces. Final hosted artifact hashes are recorded in
> `docs/CI.md` and are not the pre-remap hashes shown in the baseline tables
> below.
>
> Audit date: 2027-01-01. Scope: the shared x86_64 staged release tree
(`dist/linux/stage/x86_64/`), the reusable runtime/Java/keyring tests added in
this change, and the current Linux distribution formats. Evidence below was
measured on this checkout unless explicitly marked as design/expected
behavior. No live Microsoft login was performed and no host packages or host
configuration were modified.

Reusable verification scripts:

- `scripts/linux/test-runtime.sh` — ELF audit plus clean-rootfs execution on
  Ubuntu 22.04/24.04/26.04, Debian 12/13, Fedora 44/45 and Arch Linux.
- `scripts/linux/test-java.sh` — Java discovery, override and managed Temurin
  JDK lifecycle (live Adoptium install, healthy repair, corruption repair,
  removal).
- `scripts/linux/test-keyring.sh` — Secret Service error handling, release
  debug-hook isolation, and a disposable DBus session + keyring daemon.

## 1. Build baseline

From `dist/linux/build-info/x86_64.txt` and the staged binaries:

| Field | Value |
| --- | --- |
| Version | `0.1.0` |
| Commit | `6d64106e5dacfad167789674c7377f36dc9dbd67` |
| Arch / target | `x86_64` / `x86_64-unknown-linux-gnu` |
| Build baseline | Ubuntu 22.04 rootfs (`baseline=ubuntu2204`), glibc **2.35** |
| Rust toolchain | `rustc 1.101.0 (4fe83d837 2026-12-22)`, `cargo 1.101.0` |
| Built (UTC) | `2026-12-31T15:50:31Z` |
| `sigilnest` | 44,202,000 bytes, SHA-256 `8d9d9813320c7391775566a6c5d43ef360c7cff80d8acdd12360d403be413a08` |
| `sigilnest-gui` | 44,181,904 bytes, SHA-256 `431aa1ac9666df1f99aef148e6d9d014f0a300ab896888f674f5b0463dc31240` |

The staged hashes match `build-info/x86_64.txt`. Both binaries are built once
in the Ubuntu 22.04 rootfs by `scripts/linux/build-linux.sh` and all formats
package that shared tree; no format rebuilds Cargo.

## 2. ELF audit (both staged binaries)

Commands used: `file`, `readelf -h/-d/-l/-V`, `objdump -T`, `ldd`, `strings -a`.

| Property | `sigilnest` | `sigilnest-gui` |
| --- | --- | --- |
| File | ELF 64-bit LSB pie executable, x86-64, version 1 (SYSV), dynamically linked, stripped | same |
| Interpreter | `/lib64/ld-linux-x86-64.so.2` | same |
| Build ID (sha1) | `35db60af47e94e4f6f670096eba0e5a1fb281c14` | `80927a441ddf0ec55d1d358be787904147ae553d` |
| Architecture | `Advanced Micro Devices X86-64` | same |
| PIE | `DYN` + `FLAGS_1: PIE` | same |
| NX stack | `GNU_STACK` flags `RW` (non-executable) | same |
| RELRO | full (`GNU_RELRO` + `BIND_NOW` / `FLAGS_1: NOW`) | same |
| RPATH / RUNPATH | none | none |
| Direct `NEEDED` | `libfontconfig.so.1`, `libgcc_s.so.1`, `libm.so.6`, `libc.so.6`, `ld-linux-x86-64.so.2` | same |
| Max GLIBC symbol version | `GLIBC_2.35` (`readelf -V` and `objdump -T` agree) | `GLIBC_2.35` |
| Max GCC symbol version | `GCC_4.2.0` (`libgcc_s.so.1`) | `GCC_4.2.0` |
| `ldd` on host | all 12 dependencies resolved (fontconfig pulls freetype, expat, zlib, bz2, png, brotli, uuid) | same |
| Embedded `/home`, `/Users`, `/root`, checkout or `/repo/` paths | none | none |
| Embedded `/work/` build paths | 1,343 cargo-registry path occurrences (1,148 strings lines) + 1 `/work/target/` path | same |
| `/repo` substring matches | only Unicode data `/reports/tr44/`; no `/repo/` path | same |

Notes:

- The maximum required glibc version is **2.35** for both binaries, matching
  the Ubuntu 22.04 build baseline. Distros with glibc older than 2.35 (e.g.
  Ubuntu 20.04 / Debian 11 with 2.31, RHEL 8 with 2.28) cannot run these
  binaries.
- Both binaries are dynamically linked to `libfontconfig.so.1` even for CLI
  commands (`--help`, `version`, `self-test`, `accounts status`), because the
  Slint/fontique stack is linked into the shared binary. `fontconfig` (and its
  transitive freetype/expat/etc. libraries) is a hard load-time runtime
  dependency, not only a GUI dependency.
- `/work/cargo-home/registry/...` and `/work/target/release/...` strings are
  build-container source paths (mostly Rust panic/debug location metadata).
  They are not runtime paths and contain no developer identity, but they are
  an optional reproducibility/hygiene improvement: pass
  `--remap-path-prefix=/work=/build` (and `/repo`) when building release
  binaries. This is not required for functionality.
- The binaries are stripped; no writable/executable stack, no RPATH/RUNPATH,
  and full RELRO are present.

## 3. Clean-rootfs runtime matrix

Method: `scripts/linux/test-runtime.sh` copies the staged binary from the
read-only `/repo` bind into `/work`, then runs it with `/repo` unmounted as
uid 1000 with isolated `HOME`, `XDG_DATA_HOME`, `XDG_CONFIG_HOME`,
`XDG_CACHE_HOME`, `TMPDIR` and `--data-dir` under `/work`. Runtime libraries
are checked/installed inside each disposable rootfs only (apt for Ubuntu/Debian,
dnf for Fedora, pacman for Arch). No display server, GPU or session DBus is
provided to the runs.

| Rootfs | `ldd --version` (first line) | glibc | >= 2.35 | Runtime packages checked/installed | `--help` | `version` | `self-test` | `accounts status` |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `ubuntu2204` | `ldd (Ubuntu GLIBC 2.35-0ubuntu3.19) 2.35` | 2.35 | PASS (floor) | `libfontconfig1 libfreetype6 libgcc-s1` present | PASS | PASS | PASS (296 checks) | PASS |
| `ubuntu2404` | `ldd (Ubuntu GLIBC 2.39-0ubuntu8.13) 2.39` | 2.39 | PASS | `libfontconfig1 libfreetype6 libgcc-s1` present | PASS | PASS | PASS (296 checks) | PASS |
| `ubuntu2604` | `ldd (Ubuntu GLIBC 2.43-2ubuntu2.7) 2.43` | 2.43 | PASS | `libfontconfig1 libfreetype6 libgcc-s1` present | PASS | PASS | PASS (296 checks) | PASS |
| `debian12` | `ldd (Debian GLIBC 2.36-9+deb12u15) 2.36` | 2.36 | PASS | `libfontconfig1 libfreetype6 libgcc-s1` present | PASS | PASS | PASS (296 checks) | PASS |
| `debian13` | `ldd (Debian GLIBC 2.41-12+deb13u6) 2.41` | 2.41 | PASS | `libfontconfig1 libfreetype6 libgcc-s1` present | PASS | PASS | PASS (296 checks) | PASS |
| `fedora44` | `ldd (GNU libc) 2.43` | 2.43 | PASS | `fontconfig freetype libgcc` present | PASS | PASS | PASS (296 checks) | PASS |
| `fedora45` | `ldd (GNU libc) 2.44` | 2.44 | PASS | `fontconfig freetype libgcc` present | PASS | PASS | PASS (296 checks) | PASS |
| `archlinux` | `ldd (GNU libc) 2.44` | 2.44 | PASS | `fontconfig freetype2` present | PASS | PASS | PASS (296 checks) | PASS |

Final script result: **94 passed, 0 failed, 0 skipped** (the two `[WARN]`
lines are the `/work/` build-path strings above). `version` reported
`SigilNest 0.1.0`; `accounts status` reported the bundled client ID
`5754860b-7eec-470b-9c2f-87a49f5e1160` and `Accounts:` on every distro.

Distribution-specific observations:

- **Ubuntu 22.04** is the build baseline; its glibc 2.35 is exactly the
  binary floor. This is the oldest supported glibc in the tested matrix.
- **Debian 13** initially had `libfontconfig.so.1 => not found` in the fresh
  rootfs. Installing `libfontconfig1 libfreetype6 libgcc-s1` via apt resolved
  it; subsequent test runs report the packages present. Debian 12/Ubuntu
  images in this environment already had the libraries from prior package
  installs, so the script checks package presence before invoking apt.
- **Fedora 44/45** use `fontconfig`, `freetype`, `libgcc`. Fedora container
  images ship read-only system directories (`0555`); inside the unprivileged
  bwrap user namespace `dnf` needs writable directories, so the test harness
  makes only the local rootfs cache directories writable before installing.
  This is a harness detail, not a product requirement.
- **Arch Linux** initially lacked `fontconfig`/`freetype2`. Pacman 7 downloads
  as `DownloadUser = alpm` (uid 979), which is not mapped in the bwrap user
  namespace, so `pacman -Sy` fails with `failed to chown temporary download
  directory ... Invalid argument`. `test-runtime.sh` drops that setting in a
  temporary `/tmp/pacman.conf` inside the disposable rootfs only and installs
  `fontconfig freetype2`; host config is untouched.
- **Ubuntu 26.04** (glibc 2.43) and **Fedora 45 / Arch** (glibc 2.44) are
  well above the 2.35 floor; no compatibility shims are needed.
- The rootfs harness runs with the host network shared and `/repo` mounted
  read-only; the runtime check itself is executed after copying the binary to
  `/work` with `/repo` unmounted, confirming no repository dependency.

## 4. Runtime integration requirements

Measured from `readelf -d`, `strings -a` and the headless rootfs runs:

### Fonts / fontconfig
- `libfontconfig.so.1` is a direct `NEEDED` dependency of both binaries;
  `libfreetype.so.6`, `libexpat.so.1`, `libpng16.so.16`, `libbrotli*`,
  `libz.so.1`, `libbz2.so.1.0`, `libuuid.so.1` (or `libxml2` on Fedora) are
  transitive dependencies resolved through fontconfig.
- A headless CLI run works without any font configuration or display, as long
  as the fontconfig shared library is loadable.

### Wayland / X11
- No `libX11`, `libxcb`, `libwayland-client`, `libxkbcommon` or similar
  library is in `NEEDED`. The desktop stack is loaded dynamically at runtime:
  strings contain `libX11.so.6` (2), `libwayland-client.so.0` (1),
  `libxkbcommon.so.0` (1), `/tmp/.X11-unix/X` (1), `WAYLAND_DISPLAY` (1) and
  `xkbcommon-dl` error messages.
- The binary embeds `winit 0.30.13` with `x11rb` / `wayland-client` (pure-Rust
  protocol code) plus `wayland-protocols-plasma`; a GUI session needs either a
  Wayland compositor or an X11/XWayland display. CLI commands run headless
  (all eight rootfs runs had no `DISPLAY`/`WAYLAND_DISPLAY` and passed).
- `test-runtime.sh` does not launch a GUI window (no display/GPU required);
  GUI startup under headless Sway is the domain of the AppImage/desktop test
  scripts.

### OpenGL / Vulkan / GPU
- No `libGL.so`, `libEGL.so` or `libvulkan.so` in `NEEDED` or strings.
  Strings contain `i-slint-renderer-software` (12 occurrences): the Slint
  software renderer is compiled in. No GPU hardware or graphics driver is
  required for the launcher or GUI rendering path.

### Audio
- No `libasound.so`, `libpulse.so` or `libpipewire` in `NEEDED` or strings.
  The launcher has no host audio-library requirement.

### DBus / portals / Secret Service
- No `libdbus-1` in `NEEDED`; DBus access is pure-Rust (`zbus`/`keyring`).
  Strings include `org.freedesktop.DBus.Peer`, `org.freedesktop.Secret.Service`,
  `org.freedesktop.Secret.Collection`, `org.freedesktop.secret(s)` and
  `org.freedesktop.portal.Settings` / `org.freedesktop.portal.Desktop`.
- Microsoft account credentials are stored in the OS Secret Service over the
  session DBus (gnome-keyring, KWallet, KeePassXC Secret Service, etc.).
  `accounts status`, offline accounts and local operations do not require a
  session bus or keyring. Portal Settings is used for appearance/color-scheme
  integration and is optional; no portal is required for core operation.

## 5. Java runtime behavior

Measured by `scripts/linux/test-java.sh` (isolated `--data-dir`, host JDKs
inspected only, never modified):

- **Host discovery**: host `/usr/lib/jvm` contains Java 21 and Java 25
  (`Java 25 (x86_64) /usr/lib/jvm/java-25-openjdk/bin/java` and Java 21).
  `Java 25` discovery PASS; `Java 8` and `Java 17` discovery are **SKIP**
  because no Java 8/17 runtime is installed on this host or reported by
  discovery.
- **Fake JDK fixture**: a local Java 17 fixture (`bin/java` + `release`) was
  discovered via `JAVA_HOME`, accepted by `java set <path>`, probed by
  `java --java <path>`, and cleared by `java auto`. A host JDK 21 path was
  also accepted by `java set` (inspect-only).
- **Managed Temurin install (live Adoptium download)**: `java install 21`
  succeeded in one bounded live download (config timeouts in the test:
  30s HTTP, 240s download, 1 retry; default config is 30s/300s/3 retries).
  Observed marker values in the isolated data dir:

  | Marker field | Observed |
  | --- | --- |
  | File | `<data-dir>/java/21/.sigilnest-java.json` |
  | `schema` / `major` | `1` / `21` |
  | `version` | `21.0.13.1` (`jdk-21.0.13.1+2`) |
  | `arch` | `x86_64` (matches host) |
  | `executable` / `home` | `bin/java` / `""` |
  | `package_name` | `OpenJDK21U-jdk_x64_linux_hotspot_21.0.13.1_2.tar.gz` |
  | `archive_size` | `207,869,899` bytes (198 MiB) |
  | `archive_sha256` | `bb8a93f9ae6e7a693b2b721e85dbeff26ae1a77447985a8d7afcdd9c7cf6222e` |
  | `archive_url` | `https://github.com/adoptium/temurin21-binaries/releases/download/jdk-21.0.13.1%2B2/OpenJDK21U-jdk_x64_linux_hotspot_21.0.13.1_2.tar.gz` |

  Verification results: captured archive size and SHA-256 matched the marker;
  the marker checksum/size matched live Adoptium metadata; extracted
  `release` and `bin/java` SHA-256 values matched the marker; `bin/java` was
  executable (mode `755`); `sigilnest java` probed the runtime as
  `[managed]` healthy. The manual install took about 27 seconds on this host;
  the full test (including Java discovery, fake JDK checks and repair)
  completed in about 82 seconds.
- **Healthy repair**: `java repair 21` reported `Managed Java 21 runtime is
  healthy` without downloading again.
- **Corruption detection/repair**: appending to the managed `release` file in
  the isolated data dir made `sigilnest java` report
  `[managed, needs repair]`. `java repair 21` restored the runtime; the test
  served the captured archive from a local HTTP metadata/archive server so the
  identical 198 MiB archive was not downloaded a second time. After repair,
  the refreshed marker's `release_sha256` / `executable_sha256` matched the
  restored files and the runtime was `[managed]` healthy again.
- **Removal**: selecting the managed runtime with `java set` and running
  `java remove 21` deleted `<data-dir>/java/21`, cleared `java_path` in
  `config.toml`, and removed the managed runtime from discovery.

Java is not bundled. Managed installation requires HTTPS access to
`api.adoptium.net` and the Adoptium GitHub release URL; SHA-256 and size are
verified before extraction, the runtime architecture must match the launcher
process, and `release`/`bin/java` are hashed into the marker. `java repair`
on a healthy runtime is offline; repairing corruption requires the archive
(live download unless a cache/local mirror is used). `java_auto_install`
defaults to `true` in `config.toml`, so launch-time resolution may download a
missing JDK if network is available.

## 6. Secret Service / keyring behavior

Measured by `scripts/linux/test-keyring.sh` (fixture Microsoft account in an
isolated data dir; no real keyring access; no live Microsoft login):

- **No `DBUS_SESSION_BUS_ADDRESS`**:
  - `accounts status` exits 0 and reports the fixture account.
  - `accounts refresh FixtureUser` exits non-zero with
    `error: stored credentials for 'FixtureUser' are missing; run 'sigilnest login'`
    (the keyring crate reports no entry when no bus env is present), with no
    token material in the output.
- **Unusable session bus** (`DBUS_SESSION_BUS_ADDRESS=unix:path=<nonexistent>`):
  - `accounts refresh FixtureUser` exits 1 with
    `error: cannot read credentials from OS keyring: OS keyring operation failed: No default store has been set, so cannot search or create entries`.
  - `login` exits 1 immediately with
    `error: secure OS keyring is not available: OS keyring operation failed: No default store has been set, so cannot search or create entries`.
    It does not request a device code and emits no token material.
- **Debug hook isolation**: the release binary ignores
  `SIGILNEST_KEYRING_TEST_DIR` (the hook is compiled only under
  `cfg!(debug_assertions)` in `src/native/keyring.rs`). With a seeded hook
  directory and a dead bus, `accounts refresh` still reports the OS keyring
  error instead of reading the debug fixture.
- **Disposable keyring**: with `dbus-run-session` and
  `gnome-keyring-daemon` (51.1 on this host) in an isolated `HOME`,
  `XDG_RUNTIME_DIR` and `--control-directory`, a disposable keyring was
  created (`<temp-HOME>/.local/share/keyrings/login.keyring`); `secret-tool`
  store/lookup/clear succeeded; `accounts status` worked; and `accounts
  refresh FixtureUser` reached the Secret Service read path (NoEntry/missing
  credentials) rather than a keyring-unavailable error. The real user's
  keyring and session bus were never mounted or inherited.
- Final script result: **10 passed, 0 failed, 0 skipped**.

Observed risk/gap: with `DBUS_SESSION_BUS_ADDRESS` completely unset,
`sigilnest login` passed its `keyring::available()` preflight and started the
Microsoft device-code flow (`Signing in with Microsoft...` /
`Open https://www.microsoft.com/link ...`) in a manual probe; only later
credential storage would hit the keyring. A dead bus address fails cleanly
before the network request. Recommendation: make the preflight perform a
harmless keyring operation (or explicitly check for a session bus) so `login`
fails with the clear keyring-unavailable error even when the environment
variable is unset.

## 7. AppImage and Flatpak limitations

### AppImage
- Artifact present at audit time:
  `dist/linux/out/SigilNest-0.1.0-linux-x86_64.AppImage` (31,836,664 bytes,
  SHA-256 `b41370684d5b40542bfc70d3cc7ff9162bb58d981a9a5a908f1ca46a7ec2e8fa`).
- The outer AppImage runtime is a static-pie executable; the extracted AppDir
  contains `usr/bin/sigilnest`, `usr/bin/sigilnest-gui`, desktop/icon/metainfo
  assets, `AppRun`, `build-info.txt`, LICENSE and THIRD-PARTY. No shared
  libraries are bundled (`find squashfs-root -name '*.so*'` returned none), so
  the AppImage relies on the host glibc (>= 2.35) and host fontconfig.
  Extracted `usr/bin/sigilnest` still has max `GLIBC_2.35`.
- `AppRun` resolves `APPDIR` from `$0` (no hardcoded build path), prepends
  `$APPDIR/usr/bin` to `PATH` and `$APPDIR/usr/share` to `XDG_DATA_DIRS`, and
  defaults to `gui` when called with no arguments.
- Direct execution requires FUSE (`/dev/fuse` + `fusermount3`/`fusermount`).
  Without FUSE, users need `--appimage-extract-and-run` or manual extraction
  (`--appimage-extract` was verified in this audit, exit 0). The AppImage does
  not bundle fontconfig, display libraries, a keyring daemon or Java; all are
  taken from the host. Secret Service requires the host session bus/keyring.
  Desktop menu integration depends on the desktop environment/AppImage
  integration tooling.

### Flatpak
- At audit time the Flatpak format is being added in this checkout:
  `packaging/linux/flatpak/com.sigilnest.launcher.yml(.in)`,
  `packaging/linux/flatpak/lib.sh` and `scripts/linux/build-flatpak.sh` exist;
  no `.flatpak` artifact was present in `dist/linux/out/` when this audit ran,
  and `flatpak`/`flatpak-builder` are not installed on this host.
- The manifest uses `app-id: com.sigilnest.launcher`, runtime
  `org.freedesktop.Platform` with default version `26.08` in
  `packaging/linux/flatpak/lib.sh` (the library comments note 24.08 reached
  EOL in 2026-09; `CONTRACT.md` still names 24.08 — worth reconciling). The
  runtime supplies glibc and fontconfig; do not bundle or depend on host
  glibc/fontconfig inside the sandbox.
- Current `finish-args`: `--share=network`, `--share=ipc`, `--socket=wayland`,
  `--socket=fallback-x11`, `--device=dri`, `--socket=pulseaudio`,
  `--talk-name=org.freedesktop.secrets`.
  - Network is required for Adoptium, Mojang and Microsoft endpoints.
  - Wayland/fallback-X11 provide the display connection; `--talk-name=org.freedesktop.secrets`
    is required for Secret Service credentials on the host session bus.
  - `--device=dri` and `--socket=pulseaudio` are declared even though the
    audited binary has no OpenGL/Vulkan or audio-library requirements and
    uses the software renderer; these permissions should be justified in
    `docs/LINUX-PACKAGING.md` or dropped if not needed.
- No `--filesystem=host`/`home` is declared: inside the sandbox, host JDK
  discovery paths such as `/usr/lib/jvm` and `~/.jdks` are not visible, so
  Java discovery sees only sandbox-visible paths and managed Java installed
  under the app's data directory (network download still works). If host JDK
  discovery inside Flatpak is desired, it needs an explicit filesystem
  permission; otherwise document managed Java / sandbox paths.
- `flatpak-builder` and `flatpak` are not available on this host, so Flatpak
  installation/runtime checks remain SKIP until run with those tools (see
  `scripts/linux/test-linux-local.sh --flatpak`).

## 8. Findings and recommendations

1. **Build-path hygiene (optional)**: both binaries embed 1,343 occurrences
   (1,148 `strings` lines) of `/work/cargo-home/registry/...` source paths and
   one `/work/target/release` path. No `/home`, `/Users`, `/root`, checkout
   path or `/repo/` path is embedded. Pass `--remap-path-prefix=/work=/build`
   (and `/repo`) in release builds if reproducibility/clean strings are desired.
2. **Fontconfig is a hard dependency for CLI and GUI**: every native package
   must depend on fontconfig (`libfontconfig1` on Debian/Ubuntu, `fontconfig`
   on RPM/Arch); AppImage relies on host fontconfig; Flatpak gets it from the
   runtime.
3. **`login` keyring preflight gap**: with `DBUS_SESSION_BUS_ADDRESS` unset,
   `login` starts the device-code flow before hitting the keyring; with an
   unusable bus address it fails cleanly. Recommend strengthening
   `keyring::available()` or checking the session bus before requesting a
   device code.
4. **Rootfs harness details**: Arch pacman 7 `DownloadUser=alpm` (uid 979) and
   Fedora read-only system directories require the disposable-rootfs
   workarounds implemented in `test-runtime.sh`; these are not product issues.
5. **Debian 13 / Arch initial image state**: fresh images lacked fontconfig;
   the runtime test installs only the needed runtime packages inside the
   rootfs. Package dependency metadata must declare them.
6. **Not verified in this audit**: GUI window launch (no display/GPU session
   used; linkage/strings audited), ARM64 execution (only x86_64 rootfs images
   were fetched/run; `test-runtime.sh --arch aarch64` is supported for a
   native ARM64 environment), Flatpak install/run (no flatpak tooling on
   host; no artifact present), and live Microsoft authentication/login
   (intentionally not performed).

## Appendix — Commands run and observed results

```text
$ bash -n scripts/linux/test-runtime.sh scripts/linux/test-java.sh scripts/linux/test-keyring.sh
(no output, exit 0)

$ bash scripts/linux/test-runtime.sh
[WARN] sigilnest:build-paths: 1343 cargo-registry and 1 target path strings under /work ...
[WARN] sigilnest-gui:build-paths: 1343 cargo-registry and 1 target path strings under /work ...
Summary: 94 passed, 0 failed, 0 skipped

$ bash scripts/linux/test-java.sh
[SKIP] discovery:java-8: no Java 8 runtime installed on host or reported by discovery
[SKIP] discovery:java-17: no Java 17 runtime installed on host or reported by discovery
Summary: 25 passed, 0 failed, 2 skipped

$ bash scripts/linux/test-keyring.sh
Summary: 10 passed, 0 failed, 0 skipped
```

Additional manual probes used for this document (not part of the reusable
scripts): `readelf`/`objdump`/`ldd`/`strings` on both staged binaries,
`--appimage-extract` on the AppImage artifact, and isolated rootfs package
installs for Debian 13 (`apt-get install libfontconfig1 libfreetype6 libgcc-s1`)
and Arch (`pacman -Sy fontconfig freetype2` with a disposable
`DownloadUser`-free config).
