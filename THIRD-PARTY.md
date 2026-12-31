# Third-party components and attribution

SigilNest is licensed **GPL-3.0-only**. This file summarizes direct and
important transitive dependencies used by the application, native host,
GUI, and test/build tooling. It is a practical attribution summary, not legal
advice; the authoritative license texts are shipped by each upstream project
and remain in the corresponding crate sources.

## Application dependencies

| Component | Version (Cargo.lock) | License | Purpose / platform notes |
| --- | --- | --- | --- |
| Rune (`rune`, `rune-modules`) | 0.14.2 (`=`) | MIT OR Apache-2.0 | Embedded Rune language/runtime and official modules. MSRV 1.88. |
| Slint (`slint`, `i-slint-*`, `slint-build`) | 1.19.1 (`=`) | GPL-3.0-only OR Slint Royalty-free 2.0 OR Slint Software 3.0 | Native GUI, `backend-winit` + `renderer-software`. MSRV 1.95. Project uses GPL-3.0-only option. |
| tokio | 1.55.0 | MIT | Async runtime, process, filesystem, networking, timers. MSRV 1.85. |
| reqwest / rustls / ring | 0.12.28 / 0.23.49 / 0.17.14 | MIT OR Apache-2.0 / Apache-2.0 OR ISC OR MIT / Apache-2.0 AND ISC | HTTPS client using rustls + webpki-roots + ring; no OpenSSL native dependency. |
| keyring | 4.2.0 | MIT OR Apache-2.0 | OS credential storage. Enabled `v1` feature selects Apple Keychain (`apple-native-keyring-store` 1.0.3), Windows Credential Manager (`windows-native-keyring-store` 1.1.0), and Linux Secret Service (`zbus-secret-service-keyring-store` 1.0.1, zbus 5.19.0). |
| windows (`windows`, `windows-core`, `windows-*` support crates) | 0.62.2 | MIT OR Apache-2.0 | Scoped Windows-only Win32/COM APIs for shell links, AppUserModelID, Job Objects, and error dialogs (`src/native/win32.rs`). |
| zip | 9.10.1 | MIT | Bounded ZIP extraction/read. Deflate only via pure-Rust `flate2` backend. MSRV 1.89. |
| tar | 0.4.47 | MIT OR Apache-2.0 | Managed JDK tar.gz extraction with strict entry/symlink validation. |
| flate2 | 1.1.11 | MIT OR Apache-2.0 | Gzip/deflate via `rust_backend` (miniz_oxide), no C zlib. |
| sha1 / sha2 / md-5 | 0.11.0 / 0.11.3 / 0.11.0 | MIT OR Apache-2.0 | Protocol-compatible SHA-1 integrity, SHA-256 integrity, generic offline UUID MD5. |
| getrandom | 0.4.4 | MIT OR Apache-2.0 | OS-backed random for account IDs and UUIDv4. |
| chrono | 0.4.46 | MIT OR Apache-2.0 | Local timestamp formatting, clock/std only. |
| image | 0.25.10 | MIT OR Apache-2.0 | PNG-only decode/re-encode/crop of cached profile skin heads. |
| regex | 1.13.2 | MIT OR Apache-2.0 | Validated patterns exposed to Rune. |
| serde_json | 1.0.157 | MIT OR Apache-2.0 | Host JSON bridge/state. |
| anyhow | 1.0.105 | MIT OR Apache-2.0 | Host error context. |
| tracing / tracing-subscriber | 0.1.45 / 0.3.24 | MIT | Host logging. |

## GUI and platform transitive components

- Slint uses `winit` 0.30.13 (Apache-2.0), `softbuffer` 0.4.8
  (MIT OR Apache-2.0), and Slint's software renderer (same Slint license
  options). SVG/icon resources are compiled into the binary by
  `slint-build`; no runtime GUI webview or Qt/Electron/Tauri stack is used.
- Linux windowing may dynamically use X11/Wayland/XKB libraries through
  Slint/winit. They are not bundled in CI artifacts unless provided by the
  target system; install distribution packages as documented in
  `docs/TESTING-LINUX.md`.
- Windows uses Win32 APIs through `winit`, `windows-native-keyring-store`,
  the scoped `windows` crate in `src/native/win32.rs`, and Rust standard
  library. macOS uses Cocoa/Metal/AppKit through `winit`/Slint (including
  Objective-C bindings such as `objc2`/`objc2-app-kit` transitively via
  Slint/winit) and Keychain through `apple-native-keyring-store` 1.0.3.
- **macOS distribution (M4.4.3) adds no new direct dependencies.**
  `Cargo.toml` and `Cargo.lock` are unchanged: the macOS build uses the
  existing Slint 1.19.1 software renderer with `softbuffer` 0.4.8 and
  `winit` 0.30.13, the existing `keyring` 4.2.0 `v1` `apple-native` backend,
  and Rust `std` for the scoped macOS primitives in
  `src/native/macos.rs`/`src/native/platform.rs`. Apple system frameworks
  (Cocoa/AppKit/Metal and Keychain/Security) are dynamically linked from the
  OS and are not bundled in the app. macOS packaging/verification scripts
  (`scripts/macos/`) call system build/test tools (`codesign`, `plutil`,
  `otool`, `lipo`, `ditto`, `hdiutil`, `shasum`, `security`) at
  build/verification time only; none are redistributed in the artifacts.
- `parlance` is a transitive text-layout dependency of Slint's `fontique`
  0.12.0; Cargo.lock pins 0.1.1 (MSRV 1.88) instead of 0.1.2 (MSRV 1.96) so
  the project's declared Rust 1.95 MSRV remains valid. On Linux,
  `yeslogic-fontconfig-sys` 6.0.2 links system fontconfig/freetype; those
  system libraries are not bundled in the artifact and must be provided by
  the distribution. On macOS/Windows Slint/Winit use native text/font APIs.
- `ring` may compile small C/assembly components for TLS; build machines
  need a working C/assembly toolchain (MSVC Build Tools on Windows, Xcode
  command-line tools on macOS, C compiler/binutils on Linux).

## Test/build-only dependencies

- `i-slint-backend-testing` 1.19.1 (dev, same Slint license options) drives
  headless GUI smoke tests.
- `slint-build` 1.19.1 (build, same Slint license options) compiles
  `ui/main.slint`.
- `winresource` 0.1.34 (build, MIT) embeds Windows icon, manifest, and
  VERSIONINFO resources into `sigilnest.exe` and `sigilnest-gui.exe` on
  Windows targets; it invokes the Windows SDK resource compiler (`rc.exe`)
  available on Windows build hosts. `i-slint-backend-testing`'s
  `renderer-software` feature drives headless software visual snapshots.
- Inno Setup 7.1.1 (installer compiler, `ISCC.exe`) is downloaded in the
  Windows distribution workflow from the pinned GitHub release, checked
  against its SHA-256 and Authenticode signer (Pyrsys B.V.), and used only
  at CI/build time. It is not bundled in the application or artifacts.
  Inno Setup is licensed under a GPL-compatible license with commercial-use
  terms; see `docs/WINDOWS-PACKAGING.md`.
- PowerShell 7 (`pwsh`) is used for Windows build/test automation; it is
  provided by GitHub Windows runners and is not bundled in artifacts.
- macOS build/test automation uses only the Bash 3.2 shell and macOS system
  tools listed above (`codesign`, `plutil`, `otool`, `lipo`, `ditto`,
  `hdiutil`, `shasum`, `security`, `file`, `unzip`); no third-party macOS
  packaging or signing tool is downloaded or bundled. No Apple account,
  Developer ID certificate, notary credential, or signing secret is required
  for M4.4.3 ad-hoc development builds.
- `tests/helpers/sigilnest_test_helper.rs` is an original SigilNest test
  fixture compiled by `build.rs` into the Cargo output directory for
  cross-platform fake-Java/process tests. It is not included in release
  artifacts.

## Linux packaging and build/test tooling (M4.4.4)

M4.4.4 adds no new Cargo dependencies; `Cargo.toml` and `Cargo.lock` are
unchanged. Linux packaging and verification use the following external tools,
which are downloaded at build/test time and pinned by version and SHA-256
where noted. None are bundled in the application artifacts except the
AppImage type-2 runtime embedded as the outer AppImage runtime.

| Component | Version / pin | License / attribution | Use / redistribution |
| --- | --- | --- | --- |
| `appimagetool` (AppImage project) | `1.9.1` (`x86_64` SHA-256 `ed4ce84f...`, `aarch64` `f0837e74...`) | MIT (AppImage project; see upstream `AppImage/appimagetool`/AppImageKit) | Build-time only; downloaded from the pinned GitHub release, verified, extracted, and used to build the AppImage. Not bundled in artifacts. |
| AppImage `type2-runtime` | `20251108` (`x86_64` SHA-256 `2fca8b44...`, `aarch64` `00cbdfcf...`) | MIT (AppImage project; see upstream `AppImage/type2-runtime`) | Embedded as the outer runtime of every built AppImage (standard AppImage design); also used as a build tool. |
| Freedesktop runtime/SDK | `org.freedesktop.Platform//26.08` and `org.freedesktop.Sdk//26.08` | Components carry their own upstream licenses (LGPL-2.1-or-later, MIT, and others); see the Freedesktop SDK/runtime metadata | Required to build/test the Flatpak bundle; not redistributed by SigilNest. The `.flatpak` bundle references the runtime rather than embedding it. |
| `rustup` / `rustup-init` | `1.29.4` (`x86_64` SHA-256 `dd881cd2...`, `aarch64` `62688ed6...`); Rust toolchain `1.101.0` | MIT OR Apache-2.0 (Rust project) | Build/test toolchain only (host rustup toolchain for the rootfs baseline; pinned `rustup-init` in Docker build images). Not bundled in artifacts. |
| Distribution container images (`ubuntu2204`/`2404`/`2604`, `debian12`/`13`, `fedora44`/`45`, `archlinux`) | Pinned by index + per-arch manifest digests in `scripts/linux/lib/images.lock` | Each image and package carries its own upstream licenses; Ubuntu, Debian, Fedora, and Arch are trademarks of their respective owners | Build/test environments only (rootfs harness or Docker/Podman containers); images and installed test tools are not redistributed in SigilNest artifacts. |
| Test/build tools installed inside disposable images (lintian, rpmlint, namcap, appstreamcli, `desktop-file-utils`, `bubblewrap`, `flatpak`/`flatpak-builder`, `fakeroot`, `dpkg-dev`, `rpm`, `cpio`, `zstd`, `jq`, `curl`, `tar`, `binutils`, etc.) | Installed from signed distribution repositories at test/build time (not version-pinned) | Each tool's own distribution license | Used only inside disposable rootfs/container environments; not redistributed. |
| Python 3 / PyYAML | Distribution packages | PSF-2.0 / MIT | Manifest validation fallback in Flatpak tooling; not bundled. |
| GitHub Actions (`actions/checkout` v7.0.1, `dtolnay/rust-toolchain` v1, `Swatinem/rust-cache` v2.9.3, `actions/upload-artifact` v7.0.2) | Pinned immutable commit SHAs | MIT / Apache-2.0 (upstream actions) | CI only. |

Packaging metadata files (`packaging/linux/debian/copyright`,
`packaging/linux/rpm/sigilnest.spec`, Arch `license=`, Flatpak
`/app/share/licenses/com.sigilnest.launcher/`) declare SigilNest as
`GPL-3.0-only` and install `LICENSE` and `THIRD-PARTY.md` with every format.

## Attribution notes

Rune and Rust crate licenses are compatible with GPL-3.0-only distribution
of the combined application. Slint is used under its GPL-3.0-only option.
SigilNest's own original SVG/GPL artwork and branding remain GPL-3.0-only.
PrismLauncher source was consulted for behavior only; no PrismLauncher code or
branding assets were copied. Full dependency license texts can be regenerated
from `Cargo.lock` and the crate sources (for example with `cargo metadata` and
`cargo tree`) for packaging milestones; CI development artifacts include this
summary, `LICENSE`, and the source repository link.
