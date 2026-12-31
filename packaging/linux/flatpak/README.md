# SigilNest Flatpak packaging

Flatpak packaging for the SigilNest launcher (`com.sigilnest.launcher`).
The package installs the shared prebuilt staged release tree into `/app`; it
does not rebuild Cargo per format.

## Files

| File | Purpose |
| --- | --- |
| `com.sigilnest.launcher.yml.in` | Authoritative manifest template (`@RUNTIME_VERSION@`, `@STAGE_DIR@`). |
| `com.sigilnest.launcher.yml` | Concrete x86_64 render for inspection/local `flatpak-builder` use; points at `../../../dist/linux/stage/x86_64`. |
| `lib.sh` | Shared helpers for `scripts/linux/build-flatpak.sh` and `scripts/linux/test-flatpak.sh`. |
| `README.md` | This document: runtime choice, permissions, sandbox behavior, Flathub readiness. |

`scripts/linux/build-flatpak.sh` renders the template into
`dist/linux/build/flatpak/<arch>/manifest/`, copying the staged tree to a
relative `stage/` directory next to the rendered manifest. Every source is a
local `type: dir` source; the build is offline once the Freedesktop runtime/SDK
is present (no URL/git/archive downloads). The committed `.yml` is a convenience
render for x86_64; the template is authoritative for all architectures and
versions.

## App identity and runtime

- App ID: `com.sigilnest.launcher`
- Command: `sigilnest` (`Exec=sigilnest gui` in the shared desktop entry)
- Build system: `simple`
- Runtime: `org.freedesktop.Platform//26.08`
- SDK: `org.freedesktop.Sdk//26.08`

### Why 26.08 instead of the 24.08 named in `CONTRACT.md`

`CONTRACT.md` lists `24.08`, but the upstream Freedesktop SDK release timeline
declares `24.08` EOL as of 2026-09 (released 2024-08, two-year support window),
while `26.08` is current and supported until 2028-09 (`25.08` is supported
until 2027-09). On 2027-01-01 the Flathub API/repository lists
`org.freedesktop.Platform/x86_64/26.08` and
`org.freedesktop.Sdk/x86_64/26.08` as available (commit dated 2026-12-02).
The runtime is therefore pinned to the current supported branch. The manifest
template takes the branch from `@RUNTIME_VERSION@`, and the build script reads
`SIGILNEST_FLATPAK_RUNTIME_VERSION` (default `26.08`) so a future release can
move branches by changing one variable/template value.

**Verified on 2027-01-01 against Flathub (x86_64):**

| Ref | Commit | Commit date | Size (download / installed) |
| --- | --- | --- | --- |
| `org.freedesktop.Platform//26.08` | `55c0997eecae4eeeb6701b6f95c830388eee17280bb4d9e48f5e50368200188b` | 2026-12-02 | 282.8 MB / 724.5 MB |
| `org.freedesktop.Sdk//26.08` | `70c90e913d4355dc4295e354e5ea9e163317782fbbf9795ece52f96079637dce` | 2026-12-02 | 660.1 MB / 1.8 GB |

Flathub runtime refs are branch-based and move within a supported branch for
security/bug fixes, so the manifest pins the supported branch (`26.08`) rather
than a commit; commit-pinning the ref in the manifest is not a Flatpak
manifest feature. The commits above are the ones actually downloaded and used
by the local build/test verification. Re-run `flatpak remote-info flathub
org.freedesktop.Platform//26.08` and `...Sdk//26.08` (or mirror the exact
OSTree commits into a local Flatpak repository) when reproducible builds are
required. `aarch64` runtime availability on Flathub was not independently
verified in this x86_64 environment.

The Ubuntu 22.04 baseline binary (glibc 2.35) is compatible with the Freedesktop
26.08 runtime (newer glibc); `strip: false` and `no-debuginfo: true` preserve
the prebuilt binaries byte-for-byte.

## Installed layout (`/app`)

```
/app/bin/sigilnest
/app/bin/sigilnest-gui
/app/share/applications/com.sigilnest.launcher.desktop
/app/share/metainfo/com.sigilnest.launcher.metainfo.xml
/app/share/icons/hicolor/scalable/apps/com.sigilnest.launcher.svg
/app/share/icons/hicolor/{16,24,32,48,64,128,256,512}x{...}/apps/com.sigilnest.launcher.png
/app/share/licenses/com.sigilnest.launcher/LICENSE
/app/share/licenses/com.sigilnest.launcher/THIRD-PARTY.md
/app/share/doc/sigilnest/README.md
/app/share/doc/sigilnest/LINUX.md
```

Executables are installed `0755`; metadata, icons and licenses `0644`. The
desktop entry and AppStream metainfo are the shared assets from
`packaging/linux/desktop/` (no Flatpak-specific fork). `desktop-file-validate`
and `appstreamcli validate --no-net` pass on those assets.

## Finish args and security impact

All permissions are the minimum required for the launcher's documented
features. Nothing broader is requested.

| Finish arg | Justification | Security impact / narrower alternative |
| --- | --- | --- |
| `--share=network` | Downloads Minecraft version metadata/libraries/assets, Fabric/Quilt/Forge/NeoForge loaders, managed Adoptium Temurin Java, and performs Microsoft device-code/OAuth token requests. | Shared network namespace only; no host filesystem or host bus access. Offline mode still works without network, but online install/auth is a core feature. |
| `--share=ipc` | Required for X11 shared-memory (`MIT-SHM`) when the `fallback-x11` socket is used; also used by some GPU/GL paths. | Shared IPC namespace; no filesystem or device access by itself. Wayland-only would avoid it, but X11 fallback needs it. |
| `--socket=wayland` | Native Wayland window, input and clipboard for the Slint GUI and Minecraft window. | Wayland socket only. |
| `--socket=fallback-x11` | X11 fallback when no Wayland compositor is available. Flatpak disables X11 when Wayland is available (`fallback-x11`), so Wayland is preferred. | X11 socket only in the fallback case. |
| `--device=dri` | OpenGL/Vulkan rendering for the Slint GUI and Minecraft through Mesa/DRI. | Only DRI render nodes; no input, USB, KVM or arbitrary `/dev` devices. |
| `--socket=pulseaudio` | Audio output for the launcher/game through the host PulseAudio/PipeWire-Pulse socket. | Audio socket only. |
| `--talk-name=org.freedesktop.secrets` | Narrow Secret Service D-Bus name for storing Microsoft account tokens in the OS keyring (pure-Rust zbus client). | Only the Secret Service bus name; not full session bus access. A full `--socket=session-bus` was rejected as overbroad. If no Secret Service is available, online token storage is unavailable but offline accounts still work. |

Explicitly **not** requested. Validation is a strict allowlist, not a
denylist: `packaging/linux/flatpak/lib.sh` and `scripts/linux/test-flatpak.sh`
fail on any finish arg outside the seven approved entries above (including
`--filesystem=host`, `--filesystem=home`, `--socket=session-bus`,
`--device=all`, `--talk-name=*`, `--own-name=*`, user-specific paths such as
`--filesystem=/home/<user>`, or `--talk-name=org.freedesktop.Flatpak`). Any
future permission must first be justified here and added to the allowlist in
both places. Installed bundle metadata is also checked to match the approved
`[Context]` and `[Session Bus Policy]` sets exactly.

## Sandbox behavior and limitations

- **User data:** Flatpak sets `HOME` to `~/.var/app/com.sigilnest.launcher` and
  `XDG_DATA_HOME` to `~/.var/app/com.sigilnest.launcher/data`. SigilNest's
  default data directory is therefore
  `~/.var/app/com.sigilnest.launcher/data/sigilnest` (accounts, instances,
  config/cache under `~/.var/app/com.sigilnest.launcher/{config,cache}`). No
  `--filesystem` grant is needed for app data. Uninstalling the app preserves
  `~/.var/app/com.sigilnest.launcher` unless `flatpak uninstall --delete-data`
  is used.
- **Java discovery:** Host JDKs under `/usr/lib/jvm`, `$HOME/.sdkman`, etc. are
  hidden by the sandbox. Managed Java installed through SigilNest (Adoptium
  Temurin) lives under the app data directory and works. `--java` paths must
  point inside the sandbox (app data or a JDK placed there); a host JDK path
  cannot be used without a filesystem grant, which is intentionally omitted.
- **Instance import/export:** Paths outside the sandbox are not directly
  readable/writable. The desktop portal file chooser can grant a selected
  file, and CLI import/export paths must be inside app data (or copied into
  `~/.var/app/com.sigilnest.launcher/...` first). There is no host filesystem
  permission.
- **Browser opening:** Links use the xdg-desktop-portal (`OpenURI`) via
  `xdg-open`; portals are available without extra finish args. No host bus or
  filesystem permission is required.
- **Clipboard:** Provided by the Wayland socket (or X11 fallback socket); no
  extra permission.
- **Gamepads:** Not exposed. Supporting gamepads would require `--device=all`
  (or a future narrower input device rule), which is not justified for a
  launcher's default profile. Users needing gamepad access in-game should use
  a non-sandboxed build (e.g. tarball/AppImage) until a narrow permission is
  available and reviewed.
- **Keyring:** Only `org.freedesktop.secrets` is reachable; tests must use an
  isolated session bus/keyring and never the owner's keyring.

## Flathub readiness assessment

**This binary-source manifest is not Flathub-eligible.** Flathub builds from
public source in a network-disabled sandbox and does not accept prebuilt
release binaries as module sources. A future Flathub submission would need:

1. A source manifest (or generated manifest) that builds SigilNest from the
   public git tag/archive with checksums, using the Rust SDK extension
   (e.g. `org.freedesktop.Sdk.Extension.rust-stable`) and vendored Cargo
   crates (`cargo vendor` or equivalent offline crate sources) with
   `--offline`/`--locked`; no `cargo build` on the host or release binaries.
2. Build/runtime dependency verification against the Freedesktop SDK (no host
   libraries), deterministic versioning, and `x-checker-data` for updates.
3. AppStream assets currently missing for Flathub quality checks: screenshots
   (`<screenshots>` in the metainfo), and any additional branding/release
   metadata required by Flathub review. The current metainfo validates with
   `appstreamcli` 1.0.2 but has no screenshots.
4. Flathub review of the finish args (all documented above), app ID ownership
   (`com.sigilnest.launcher`), license installation under
   `/app/share/licenses/com.sigilnest.launcher/`, and a source-build
   verification run. The binary manifest can still be used for local/self-hosted
   Flatpak distribution and CI bundles.

## Build and test

```bash
scripts/linux/build-flatpak.sh --arch x86_64
scripts/linux/test-flatpak.sh --artifact dist/linux/out/com.sigilnest.launcher-0.1.0-x86_64.flatpak
```

`build-flatpak.sh` supports `--arch`, `--output-dir`, `--version`, `--help`.
It uses host `flatpak`/`flatpak-builder` when present and bubblewrap user
namespaces work; otherwise it installs `flatpak`/`flatpak-builder` inside an
isolated `ubuntu2404` rootfs harness, adds the Flathub remote in an isolated
`FLATPAK_USER_DIR`, installs the runtime/SDK there, and builds. It always
validates the manifest (`flatpak-builder --show-manifest` or PyYAML),
`desktop-file-validate`, and `appstreamcli validate --no-net` where the tools
exist. On success it writes
`com.sigilnest.launcher-<version>-<arch>.flatpak` and merges its SHA-256 into
the shared `SigilNest-<version>-linux-<arch>-SHA256SUMS.txt` under an exclusive
`flock`, using an atomic same-directory rename and mode `0644`, replacing only
an older entry for the same filename and preserving other formats' entries.

### Environment note (current workstation)

The host has no `flatpak`/`flatpak-builder`, so the scripts use the
unprivileged `ubuntu2404` rootfs harness. Two harness details matter:

- The harness runs as fake root (`--uid 0`) by default; nested user namespaces
  fail there (`bwrap: setting up uid map: Operation not permitted`). Running
  as `--uid 1000` allows nested bubblewrap/user namespaces.
- flatpak-builder's bubblewrap needs `/sys/block`, and `appstreamcli compose`
  needs an SVG gdk-pixbuf loader (`librsvg2-common`). The rootfs harness does
  not mount `/sys` by default and does not include the SVG loader. The build
  script therefore installs `flatpak`, `flatpak-builder`, `bubblewrap`,
  `desktop-file-utils`, `appstream` and `librsvg2-common` inside the rootfs
  only, and runs flatpak-builder as uid 1000 with a read-only bind of the host
  `/sys` (`rootfs_run --uid 1000 --ro-bind /sys /sys`). With those
  adjustments the bundle builds locally inside the rootfs; no host Flatpak
  state or user data is touched.

The first run downloads the Freedesktop runtime/SDK (~943 MB) into the
isolated Flatpak user directory. Build work (including the rootfs runtime/SDK
installation) lives under `dist/linux/build/flatpak/<arch>/` on the repository
filesystem, not `/tmp`. Test work dirs default to `dist/linux/build/tmp/`
(override with `SIGILNEST_TMP`, or a non-`/tmp` `TMPDIR`) and are removed on
exit even though Flatpak deployments create read-only directories (cleanup
runs `chmod -R u+rwX` first). Tests use private session/system `dbus-daemon`
instances (abstract sockets) and isolated
`HOME`/`XDG_*`/`FLATPAK_USER_DIR`/`FLATPAK_SYSTEM_DIR`; GUI/keyring tests are
reported as `[SKIP]` in the rootfs backend when sway/gnome-keyring are absent
from that rootfs, and run on a normal host/hosted runner where those tools and
host `flatpak` are available.

## Hosted CI expectations

- Runner prerequisites: `flatpak`, `flatpak-builder`, `bubblewrap` with
  unprivileged user namespaces enabled, `desktop-file-validate` (or rootfs),
  `appstreamcli` (or rootfs), `jq`, `python3`, and network access to
  `dl.flathub.org` for the first runtime/SDK download.
- No host Flatpak repositories/apps/keyrings are touched: all operations set
  `HOME`, `XDG_*`, `FLATPAK_USER_DIR`, and `FLATPAK_SYSTEM_DIR` under the work
  directory and use `--user`.
- `test-flatpak.sh` verifies manifest/metadata, bundle checksum, installs the
  bundle into an isolated user installation, checks deployed `/app` contents,
  runs CLI (`--help`, `--version`, `self-test`, `accounts status`), offline
  account add/list/select/remove, keyring behavior with an isolated session
  bus/keyring when available, optional managed Java (network opt-in), headless
  GUI startup under isolated sway when available, reinstall/upgrade, removal,
  and default preservation of `~/.var/app/com.sigilnest.launcher` data.
