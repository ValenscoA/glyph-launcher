# SigilNest on macOS

Status: **M4.4.3 complete (automated hosted CI verified; physical Mac
verification deferred to M4.4.5)**. Apple Silicon is the mandatory routine CI
target; Intel is optional behind `workflow_dispatch` with
`include_intel=true` and never blocks Apple Silicon jobs. The post-restructure
routine runs on `d6e823ca` completed green: `macOS Distribution` run
`52768006374` — `macos-arm64-distribution`, `macos-java-arm64`, and
`macos-verify-arm64` success, all Intel jobs skipped; baseline `CI` run
`52768006290` — 6/6 required jobs success with optional `macos-x86_64`
skipped; `Windows Distribution` run `52768006288` — 4/4 success. The
downstream `macos-verify-arm64` job downloaded the arm64 artifacts through
the read-only artifacts API and passed strict SHA-256, bundle, signature, and
DMG verification (see [docs/CI.md](CI.md#m443-ci-results)). Historical Intel
verification remains recorded (macOS Distribution run `52746004085` at
`3f7fa817`, plus baseline CI `52746004086` and Windows Distribution
`52746004173`); Intel jobs now run only on explicit dispatch. Physical Mac
verification is deferred to M4.4.5. Do not read "automated fixture",
"headless", or "Native CI verified" as physically tested on a Mac.

Status vocabulary used in this document and in
[docs/CROSS_PLATFORM.md](CROSS_PLATFORM.md):

- **Native CI verified**: observed successful GitHub-hosted macOS runner run.
- **Automated fixture verified**: deterministic local/CI fixtures exercise the
  code path (fake JDKs, mock servers, synthetic data).
- **Headless verified**: headless Slint/software rendering test, no native
  window server.
- **Physically verified**: executed on a physical Mac (deferred to M4.4.5).
- **Implemented, unverified**: code and scripts exist but that path has not
  been observed on the relevant runner/device yet.
- **Environment blocked**: runner or host cannot provide the required
  capability (for example no GUI session); recorded explicitly.
- **Deferred to M4.4.5**: physical-device verification item.
- **Unsupported**: deliberate non-support.
- **Not implemented**: feature is absent (for example notarization).

Packaging, signing, bundle layout, and CI internals are documented for
maintainers in [docs/MACOS-PACKAGING.md](MACOS-PACKAGING.md). Code-signing
and future notarization requirements are in
[docs/MACOS-SIGNING.md](MACOS-SIGNING.md).

## Supported architectures

| Target | Rust target | Mach-O arch | CI runner | Distribution artifact |
| --- | --- | --- | --- | --- |
| Apple Silicon | `aarch64-apple-darwin` | `arm64` | `macos-26` | `SigilNest-<version>-macos-arm64.dmg` / `.zip` |
| Intel | `x86_64-apple-darwin` | `x86_64` | `macos-26-intel` | `SigilNest-<version>-macos-x86_64.dmg` / `.zip` |

- **Minimum macOS: 11.0 (Big Sur).** The bundle records
  `LSMinimumSystemVersion=11.0` (`Info.plist`) and CI builds with
  `MACOSX_DEPLOYMENT_TARGET=11.0`. Verify the deployment target against
  Slint/winit requirements before changing it in either place.
- The package version comes from `Cargo.toml` (currently `0.1.0`) unless
  `SIGILNEST_PACKAGE_VERSION` or `SIGILNEST_VERSION` is set at packaging time.
  The raw version is stored in `SigilNestPackageVersion`; numeric
  `CFBundleShortVersionString`/`CFBundleVersion` use the `X.Y.Z` prefix.
- The executable is a thin Mach-O binary for exactly one architecture (no
  universal binary). Download the artifact matching `uname -m`; see
  [docs/TESTING-MACOS.md](TESTING-MACOS.md) for architecture checks.

## Installing SigilNest

### DMG (recommended)

1. Download `SigilNest-<version>-macos-arm64.dmg` or
   `SigilNest-<version>-macos-x86_64.dmg` and its
   `-SHA256SUMS.txt` file.
2. Verify the download:

   ```bash
   shasum -a 256 -c SigilNest-<version>-macos-<arch>-SHA256SUMS.txt
   ```

   The checksum file lists both the `.dmg` and `.zip`; `shasum -c` fails for
   the missing file if you downloaded only one package. Verify the matching
   line manually or download both files first.
3. Open the DMG, drag **SigilNest.app** to the **Applications** folder shown
   in the window, then eject the image. No administrator password is needed.
4. Launch SigilNest from Applications. Double-clicking opens the GUI.

### ZIP

Extract `SigilNest-<version>-macos-<arch>.zip` with Archive Utility or
`ditto -x -k`, move the resulting `SigilNest.app` to `/Applications` (or any
writable folder), and double-click it. The app is relocatable; user data is
never stored relative to the bundle.

### Gatekeeper and ad-hoc signing

M4.4.3 packages are **ad-hoc signed development builds only**:

- Signature: `codesign --sign -`, recorded identifier
  `com.sigilnest.launcher`, `Signature=adhoc`.
- No hardened runtime, no entitlements, no secure timestamp, no Developer ID
  certificate, no notarization. No Apple Developer Program account, Apple ID,
  certificate, private key, notary profile, or other secret is present in the
  repository or CI.
- Gatekeeper (`spctl --assess`) is expected to **reject** these builds. This
  is recorded as informational and is not a packaging error.

When a downloaded bundle is quarantined, macOS may refuse the first launch by
double-click. This is expected for an unsigned/notarized-absent development
build. Do **not** disable Gatekeeper or SIP and do **not** strip quarantine
attributes (`xattr -d com.apple.quarantine`). Legitimate options are:

- Use Apple's normal per-app confirmation flow: right-click the app and choose
  **Open**, or open **System Settings → Privacy & Security** and use **Open
  Anyway** for SigilNest after the first blocked attempt.
- Or build and run SigilNest from source (see below), which avoids the
  downloaded-quarantine case.

If macOS still refuses to run the app, do not weaken system security; build
from source or wait for a future Developer ID-signed and notarized release
(requirements in [docs/MACOS-SIGNING.md](MACOS-SIGNING.md)).

## First launch, CLI, and windows

- **Double-click / LaunchServices**: launching `SigilNest.app` without CLI
  arguments from Finder starts the GUI. An invocation of the bundle executable
  with no arguments and no interactive terminal (non-TTY) is treated as a
  bundle GUI launch. Interactive GUI-only host flags (`--data-dir`,
  `--rune-dir`, `--portable`, `--native-frame` without a command) also select
  the GUI when invoked from the bundle.
- **CLI**: every CLI command remains available through the bundled binary:

  ```bash
  APP="/Applications/SigilNest.app/Contents/MacOS/sigilnest"
  "$APP" version
  "$APP" --help
  "$APP" --data-dir "$HOME/Library/Application Support/SigilNest" self-test
  "$APP" accounts status
  ```

  CLI subcommands always win over bundle GUI auto-detection, even when run
  from Terminal. `gui` or `--gui` explicitly opens the GUI.
- **Window decoration**: macOS defaults to a native decorated window with
  traffic-light controls. `--native-frame` forces a native frame;
  `SIGILNEST_NATIVE_FRAME=false` (legacy `GLYPH_NATIVE_FRAME` fallback)
  disables it. Linux and Windows keep the custom frameless window by default.
- **Keyboard shortcuts** (Slint maps Command to `modifiers.control` on macOS):
  - `Cmd+Q` (quit/close window), `Cmd+W` (close), `Cmd+M` (minimize),
    `Cmd+,` (global settings) — handled in the in-window macOS-mode key handler.
  - `Cmd+N` (create instance), `Cmd+I` (import), `Cmd+E` (edit), `Cmd+L`
    (instance log console) — handled through the shared Slint control modifier
    path and shown as `⌘` shortcuts in the shortcuts dialog.
  - `Cmd+C`/`Cmd+V`/`Cmd+A` work in Slint text inputs.
  - `Cmd+F` is **not implemented** as a global shortcut; there is no search
    field in the main launcher view. Use the log viewer's own search controls.
  - Slint/winit's macOS native menu may handle `Cmd+Q` before the in-window
    handler; the window handler is a fallback. Physical menu/quit behavior is
    deferred to M4.4.5.
- **Closing while Minecraft is running**: closing the launcher window does
  not kill an already-running Minecraft Java child process. Because playtime
  is recorded when the launcher-managed launch session ends, closing the
  launcher during a game session may leave that session unaccounted. Quit the
  game first for normal playtime tracking.

## User data, cache, and bundle immutability

| Path | Purpose |
| --- | --- |
| `~/Library/Application Support/SigilNest` | Default mutable user data: config, accounts metadata, instances, worlds, Java runtimes, libraries, assets, metadata |
| `~/Library/Caches/SigilNest` | Default cache directory |
| `~/Library/Application Support/Glyph` | Legacy `Glyph` default directory migrates once to `SigilNest` at host startup when the new directory does not exist (accounts, config, worlds, mods, loader profiles preserved) |
| `/Applications/SigilNest.app` | Immutable code-signed application bundle; contains no mutable user state |

- **Never store data inside `SigilNest.app`.** macOS app bundles are
  code-signed, sealed, and replaced on upgrade. The platform layer refuses
  default data/config/cache/temp paths that resolve inside a `.app` bundle
  (lexically or through symlinks) and falls back to a safe per-user location.
  `verify-bundle.sh` asserts there is no `config.toml`, `accounts.json`,
  `instances/`, `java/`, `versions/`, `libraries/`, `assets/`, or
  `portable.marker` inside the bundle.
- **No Windows-style portable distribution on macOS.** There is no macOS
  portable ZIP/installer and no supported portable mode for the `.app`
  distribution; `--portable`/`portable.marker` are cross-platform launcher
  features for unpacked layouts and must not place state inside the app.
  Explicit `--data-dir`/`SIGILNEST_DATA_DIR` overrides and
  `--portable`/`portable.marker` roots that resolve inside a macOS `.app`
  bundle are rejected by the host with a clear error.
- Legacy `Glyph` data migration preserves existing accounts, config, worlds,
  mods, and Java markers. Explicit `--data-dir`/environment overrides never
  trigger automatic migration. See [docs/REBRANDING.md](REBRANDING.md).
- **Uninstall**: move `SigilNest.app` to the Trash. User data under
  `~/Library/Application Support/SigilNest` and caches under
  `~/Library/Caches/SigilNest` remain until removed deliberately. Upgrading
  by replacing the app preserves user data (covered by `test-lifecycle.sh`
  in hosted CI on both architectures; physical Finder upgrade deferred to
  M4.4.5).

## Java runtime handling

SigilNest discovers and manages Java runtimes; launcher policy stays in Rune
(`rune/java.rn`).

### System Java discovery

Candidate executable paths are enumerated by `src/native/platform.rs`:

1. `SIGILNEST_JAVA_HOME`, legacy `GLYPH_JAVA_HOME`, then `JAVA_HOME`
   (both `<home>/Contents/Home/bin/java` and `<home>/bin/java` are checked on
   macOS).
2. `PATH` entries (the `/usr/bin/java` stub is filtered out; it delegates to
   `/usr/libexec/java_home` and cannot run a JVM by itself).
3. Standard roots: `/Library/Java/JavaVirtualMachines`,
   `/System/Library/Java/JavaVirtualMachines`, `/opt/homebrew/opt`,
   `/usr/local/opt`, `~/Library/Java/JavaVirtualMachines`,
   `~/.sdkman/candidates/java`, `~/.asdf/installs/java`, `~/.jdks`.
4. Paths reported by `/usr/libexec/java_home -V` (parsed from stdout/stderr,
   including paths with spaces and Unicode, deduplicated by file identity).

Candidate JDKs inside `*.jdk`/root layouts are walked for
`Contents/Home/bin/java`. SigilNest probes version/architecture rather than
trusting directory names.

### Managed Java runtimes

- Managed runtimes live under `<data_dir>/java/<major>/` (default
  `~/Library/Application Support/SigilNest/java/<major>/`) with a Rune-owned
  `.sigilnest-java.json` integrity marker. Legacy `.glyph-java.json` markers
  remain recognized and healthy (no forced reinstall).
- Downloads use Eclipse Adoptium Temurin metadata filtered by `os=mac` and
  API architecture `aarch64`/`x64` derived from the **launcher process**
  architecture. Archive size, SHA-256, extraction safety, `Contents/Home`
  layout, marker, and execution are validated before installation.
- Commands: `sigilnest java list`, `install <major>`, `repair <major>`,
  `remove <major>`, `set <path>`, plus the Settings → Java manager GUI.

### Architecture rule (including Rosetta 2)

Managed runtime architecture must match the **process architecture** of the
running launcher (`env["arch"]` / `platform::process_arch()`), not merely the
hardware:

- Native `arm64` launcher on Apple Silicon -> `arm64` Java (Adoptium
  `aarch64`/`mac`).
- `x86_64` launcher under Rosetta 2 on Apple Silicon -> `x86_64` Java
  (Adoptium `x64`/`mac`).
- Intel Mac (`x86_64` process) -> `x86_64` Java.

A managed runtime whose marker or probed runtime architecture differs from
the launcher process architecture is reported as `[managed, needs repair]`
and `java repair` requires network access (offline repair refuses). Explicit,
unmanaged `--java <path>` runtimes are not rejected by the probe; their
architecture is reported, and a launch plan emits a diagnostic/warning when
the selected runtime architecture differs from the host architecture.

Observed upstream Adoptium Temurin availability for macOS:

| Architecture | Java 8 | Java 17 | Java 21 | Java 25 |
| --- | --- | --- | --- | --- |
| `arm64` (`aarch64`/`mac`) | absent | available | available | available |
| `x86_64` (`x64`/`mac`) | available | available | available | available |

On Apple Silicon, legacy versions that ship only x86_64 macOS natives need an
`x86_64` Java and an `x86_64` launcher/process under Rosetta 2; SigilNest
reports this explicitly and never substitutes unverified third-party natives.
Minecraft gameplay verification on device is deferred to M4.4.5.

## Microsoft authentication and macOS Keychain

- **Bundled client ID preserved**: SigilNest bundles its official public
  OAuth client ID `5754860b-7eec-470b-9c2f-87a49f5e1160` (public identifier,
  not a secret); `accounts status` reports the exact bundled ID and source.
  Zero-configuration device-code sign-in remains available, with custom
  client-ID precedence unchanged (see [docs/AUTHENTICATION.md](AUTHENTICATION.md)).
- **Keychain backend**: `keyring 4.2.0` with the v1 `apple-native` store
  (generic passwords in the user's default Keychain). No plaintext fallback.
- **Service names**: `sigilnest` for normal installs; legacy
  `glyph-launcher` entries are migrated on read (validate, write new, verify
  readback, only then delete legacy). Account key is `account:<uuid>`.
  Offline local accounts never touch the Keychain.
- **`available()` check**: only constructs an `Entry`; Keychain lock/denied
  errors surface on the first set/get/delete operation and are reported as
  sanitized `OS keyring operation failed: ...` errors.
- **Ad-hoc signing and Keychain ACLs**: Keychain ACLs remember the code
  identity of the accessing app. For an ad-hoc signature the designated
  requirement is based on the bundle's CDHash:
  - Copying or relocating the same signed bundle preserves its CDHash, so
    relocation alone does not change its identity.
  - Rebuilding, re-signing, or updating the app produces a new CDHash, so
    macOS may show a Keychain access prompt or require re-approval after an
    update. This is expected behavior of ad-hoc signing, not a launcher bug.
  - Do not weaken Keychain or Gatekeeper security to avoid prompts. A future
    Developer ID signature should reduce prompts via a stable Team-based
    requirement; that is not implemented in M4.4.3.
  - Physical Keychain prompt behavior has not been verified on a Mac and is
    deferred to M4.4.5. CI uses a disposable temporary Keychain with synthetic
    values (trusted push/manual runs only; see below).
- **Live macOS sign-in** (device-code flow, real account) is **deferred to
  M4.4.5**. Automated fixtures and the no-network release-default
  `accounts status` check cover protocol/configuration only.

## Minecraft and mod loader support

- **Native classifier selection**: Rune (`rune/metadata.rn`) normalizes macOS
  classifier tokens (`natives-macos`, `natives-macos-arm64`,
  `natives-macos-patch`, `macos-x86_64`, Netty `osx-x86_64`/`osx-aarch_64`)
  and selects the classifier matching the selected runtime architecture.
  Unsuffixed `natives-macos`/`natives-macos-patch` are treated as x86_64;
  duplicate/mismatched candidates are filtered and deduplicated.
- **Legacy x86_64-only macOS natives**: versions that publish only x86_64
  macOS natives (for example many 1.13–1.18-era metadata sets) fall back to
  the available x86_64 classifier on arm64 and emit an actionable diagnostic:
  arm64 Java cannot load x86_64 `.dylib` binaries; use an x86_64 Java runtime
  via Rosetta 2 or a version with arm64 natives. SigilNest never downloads
  or substitutes unverified third-party natives.
- **`-XstartOnFirstThread`**: injected once at the front of JVM arguments on
  macOS only when the resolved version has an LWJGL 3 library
  (`org.lwjgl`/`org.lwjgl3`, artifact `lwjgl`/`lwjgl-*`, version `3.*`). It
  is never added for legacy LWJGL 2 versions or non-macOS platforms; metadata
  rules that already add it are not duplicated.
- **Classpath separator**: `:` on macOS/Linux (from platform info), `;` only
  on Windows. Loader processor paths and launch argument arrays are
  path-safe; launcher policy remains in Rune.
- **Mod loaders (Fabric, Quilt, Forge, NeoForge)**: installed/planned with the
  same Rune loader pipeline as other platforms. Automated macOS fixture tests
  cover metadata/classifier selection, first-thread injection, loader plans,
  and processor path handling; actual loader install/gameplay on a Mac is
  deferred to M4.4.5.
- **Offline profiles and local accounts**: offline local accounts and cached
  Microsoft offline play use the existing Rune policy (no Keychain access for
  offline accounts, no launcher-controlled network calls in offline mode; see
  [docs/OFFLINE.md](OFFLINE.md)). Their behavior on macOS is the same
  cross-platform path; physical verification is deferred to M4.4.5.
- **Status**: gameplay (vanilla or modded) on macOS is **Deferred to
  M4.4.5**; automated fixture tests exist (`tests/macos_launch.rs`) and run
  on hosted macOS CI (3 passing in `cargo test`); physical gameplay is
  deferred.

## Building from source

Requirements:

- macOS 11.0+ with Xcode Command Line Tools (`xcode-select --install`;
  needed for C/assembly in `ring`, linking, and `codesign`/`ditto`/`hdiutil`).
- Rust **1.101.0** (CI stable pin) or the workspace MSRV **Rust 1.95**.
- No Apple developer account, certificate, or secret is required.

```bash
cargo build --locked --release --bins
cargo test --locked
MACOSX_DEPLOYMENT_TARGET=11.0 \
  scripts/macos/build-app.sh \
    --binary target/release/sigilnest \
    --arch "$(uname -m)" \
    --version "$(cargo metadata --no-deps --format-version 1 | jq -r '.packages[0].version')" \
    --output-dir dist/macos
scripts/macos/sign-app.sh dist/macos/SigilNest.app
scripts/macos/verify-bundle.sh dist/macos/SigilNest.app --arch "$(uname -m)"
scripts/macos/verify-signature.sh dist/macos/SigilNest.app
```

See [docs/MACOS-PACKAGING.md](MACOS-PACKAGING.md) for the complete script
pipeline, checksums, DMG/ZIP construction, and local test commands.

## Verification status

Observed hosted results are recorded in
[docs/CI.md](CI.md#m443-ci-results) and
[docs/MACOS-PACKAGING.md](MACOS-PACKAGING.md#observed-ci-results). Final
functional commit `d6e823ca` (post-restructure) runs
`macos-arm64-distribution`, `macos-java-arm64` and `macos-verify-arm64` green
(run `52768006374`); the downstream verification job downloaded the arm64
artifacts through the read-only artifacts API and passed strict SHA-256,
bundle, signature and DMG checks. Optional Intel jobs were skipped (Intel is
optional behind `workflow_dispatch` `include_intel=true`). Historically, the
Intel `macos-x86_64-distribution` job passed on code-identical `3f7fa817`
(run `52746004085`, ~73 min) and was cancelled/skipped on `30a39919` per
owner instruction ("skip the Intel macOS job"); both pre-restructure artifact
sets were also downloaded and checksum/contents-verified independently.
Physical Retina, native menu, Gatekeeper UI, Keychain ACL prompts, live
Microsoft sign-in, real Adoptium installs on user hardware, and
Minecraft/loader gameplay remain deferred to M4.4.5.

### Automated verification (hosted CI)

| Area | macOS arm64 | macOS x86_64 |
| --- | --- | --- |
| Compilation, unit/CLI tests, Rune self-tests on macOS runner | Native CI verified (`30a39919`): 80 unit + 20 auth + 30 CLI + 10 `macos_arch` + 3 `macos_launch` = 143 passed, 296 Rune checks | Native CI verified (`3f7fa817`, identical code): same 143 tests, 296 Rune checks |
| Bundle build and unsigned/signed verification | Native CI verified: 45 PASS / 0 FAIL each | Native CI verified: 45 PASS / 0 FAIL each |
| Ad-hoc signature verification (`codesign`, expected `spctl` rejection) | Native CI verified: 8 PASS / 0 FAIL / 3 INFO, `Signature=adhoc`, `spctl=rejected` informational | Native CI verified: same counts, `Signature=adhoc` |
| DMG build/mount/verify and ZIP relocation test | Native CI verified: ZIP 24 PASS / 1 SKIP, DMG 13 PASS / 1 SKIP (`diskutil` read-only status not reported) | Native CI verified: same counts |
| Install/upgrade/reinstall/removal lifecycle and security regressions | Native CI verified: 60 PASS / 0 FAIL | Native CI verified: 60 PASS / 0 FAIL |
| Bounded GUI startup probe | Native CI verified: 9 PASS / 0 FAIL (exact-PID cleanup) | Native CI verified: 9 PASS / 0 FAIL |
| Headless Slint visual regression | Native CI verified: 53 PASS / 0 FAIL | Native CI verified: 53 PASS / 0 FAIL |
| Architecture compatibility matrix (fake JDKs, Rosetta detection) | Native CI verified: 18 PASS / 0 FAIL / 2 SKIP (no Rosetta host; explicit `--java` mismatch only reported as a token) | Native CI verified: same counts |
| Live Adoptium Java lifecycle (21 default; extended 17/21/25 on arm64 with Java 8 absent/SKIP, 8/17/21/25 on x86_64) | Native CI verified for default Java 21 (`30a39919`); `--extended` majors not executed in CI | Native CI verified for default Java 21 (`30a39919`); `--extended` majors not executed in CI |
| Disposable Keychain roundtrip (`sigilnest-ci-<nonce>`) | Native CI verified: 42 PASS / 0 FAIL (`30a39919`, trusted push) | Native CI verified: 42 PASS / 0 FAIL (`3f7fa817`, identical script) |
| Independent artifact download/verification job | Native CI verified (`macos-verify-arm64`, run `52768006374`, commit `d6e823ca`): artifacts-API download, SHA-256, ZIP extraction, `verify-bundle.sh` 45/45, `verify-signature.sh` 8 PASS / 3 INFO, `verify-dmg.sh` 13 PASS / 1 SKIP | Optional only (`include_intel=true`); shared steps identical to verified arm64 job; pre-restructure x86_64 artifacts from `52746004085` independently checksum/bundle-verified |

### Automated fixture coverage (local/CI, not physical-device proof)

- `tests/macos_launch.rs`: mocked metadata/loader fixtures covering legacy
  and modern macOS classifier selection, x86_64 fallback, `-XstartOnFirstThread`
  rules, classpath separators, and redaction.
- `tests/macos_arch.rs`: fake-JDK architecture compatibility matrix (matching,
  explicit mismatch reporting, managed marker/probe mismatch `needs repair`,
  offline repair refusal, legacy `.glyph-java.json`, process-vs-hardware
  Rosetta rule, launch-plan warning).
- Rune self-tests: macOS classifier normalization/dedup, arm64 diagnostic,
  LWJGL 3/2 first-thread rules, colon classpath separator.
- Rust unit tests: `src/native/macos.rs` Mach-O parsing/bundle-root helpers;
  `src/native/platform.rs` bundle path guards, `/usr/libexec/java_home -V`
  parsing with spaces/Unicode, stub filtering, `Contents/Home` candidate
  walking; `src/host.rs` bundle GUI classification and native-frame defaults;
  `src/gui.rs` macOS-mode window shortcut fixture.

### Physical-device checklist (deferred to M4.4.5)

Do not mark any item below as verified until executed on a physical Mac. Test
both architectures separately.

#### Common to arm64 and Intel

- [ ] Verify DMG checksum, open in Finder, drag to Applications, eject, and
      launch from Applications (no admin rights).
- [ ] Observe Gatekeeper first-launch behavior for a quarantined download
      (expected block/warning for ad-hoc build). Confirm the documented
      right-click Open / Privacy & Security flow works without disabling
      Gatekeeper/SIP or removing quarantine attributes.
- [ ] Verify ZIP extraction with Archive Utility and relocation to another
      folder; confirm user data persists and app stays unchanged.
- [ ] Finder upgrade: replace the app with a newer build; confirm
      `~/Library/Application Support/SigilNest` data, worlds, accounts, and
      Java markers are preserved and no duplicate data directories appear.
- [ ] File permissions: app bundle readable/executable, user data owner-only
      where applicable; removal of app leaves user data intact.
- [ ] Native window: traffic lights, resize/move/zoom, minimize, close,
      full-screen behavior, and `--native-frame` / `SIGILNEST_NATIVE_FRAME=false`.
- [ ] Native menu and keyboard: `Cmd+Q`/`Cmd+W`/`Cmd+M`/`Cmd+,`/`Cmd+N`/
      `Cmd+I`/`Cmd+E`/`Cmd+L`, text-field `Cmd+C`/`V`/`A`, Escape dialogs;
      record whether the native menu or in-window handler handles `Cmd+Q`.
- [ ] Retina/HiDPI rendering at default and alternate scaling; text, icons,
      borders, dialogs; light/dark/system theme changes.
- [ ] Keychain: first sign-in storage, read after relaunch, expected prompt
      behavior after rebuilding/re-signing the app (ad-hoc CDHash), lock/denied
      error surfaces cleanly; never instruct weakening Keychain security.
- [ ] Live Microsoft sign-in, refresh, logout, legacy `glyph-launcher` entry
      migration (synthetic/test account where practical; no real secrets in
      logs).
- [ ] Offline local accounts and offline launch; Microsoft cached offline
      play; no Keychain access for offline accounts.
- [ ] Java discovery via `/usr/libexec/java_home`, `/Library/Java/...`,
      `~/Library/Java/...`, `Contents/Home`, and explicit `--java` path;
      `/usr/bin/java` stub ignored.
- [ ] Managed Java install, execute, corruption detection, repair, and remove
      with real Adoptium downloads in an isolated data directory; legacy
      `.glyph-java.json` recognition.
- [ ] Vanilla Minecraft launch/gameplay for a modern version and a legacy
      version; Fabric/Quilt/Forge/NeoForge install/launch on a suited version;
      record native classifier choices, `-XstartOnFirstThread`, and any
      architecture diagnostics.
- [ ] Closing the launcher with Minecraft running leaves the game process
      alive; playtime caveat recorded.

#### Apple Silicon (`arm64`) specifically

- [ ] Native `arm64` launcher and `arm64` Java (17/21/25) path.
- [ ] Java 8 managed install is unavailable upstream for `arm64`; verify the
      clear error/SKIP and guidance to use a version with arm64 natives or
      Rosetta x86_64 Java.
- [ ] Rosetta 2 scenario: `x86_64` launcher + `x86_64` Java pairing and the
      architecture mismatch warnings for mixed pairs; confirm no kernel-level
      or unsupported third-party native substitution.
- [ ] Legacy x86_64-only Minecraft natives on arm64: verify the diagnostic and
      that gameplay requires the matching x86_64 runtime.

#### Intel (`x86_64`) specifically

- [ ] Native `x86_64` launcher and Java 8/17/21/25 managed lifecycle.
- [ ] Modern metadata with arm64-only classifiers (if encountered) reports
      the actionable diagnostic rather than silently substituting x86_64
      binaries.
- [ ] Rosetta 2 is not applicable on Intel; confirm no Rosetta-specific
      prompts or misdetection.

### Known limitations and non-goals (M4.4.3)

- Ad-hoc signing only: no authenticity, no Gatekeeper trust, no hardened
  runtime, no entitlements, no secure timestamp, no Developer ID, no
  notarization or stapling (see [docs/MACOS-SIGNING.md](MACOS-SIGNING.md)).
- Physical Retina rendering, actual macOS font rendering, native menu/window
  behavior, Gatekeeper UI wording, Keychain ACL prompts, live sign-in, real
  Java installs, and Minecraft gameplay are not physically verified.
- macOS artifacts are 14-day CI development artifacts; no GitHub Releases,
  tags, or publishing are created.
- `Cmd+F` global search, native file-picker dialogs, and universal binaries
  are not implemented.
- Minecraft Java requires the access token as a command-line argument, so it
  is visible in the process table during real launches (documented in
  [docs/AUTHENTICATION.md](AUTHENTICATION.md)); macOS does not change this.

## Troubleshooting

- **"SigilNest is damaged" / "cannot be opened because the developer cannot
  be verified"**: expected for an ad-hoc-signed, unnotarized development
  build. Use the normal right-click Open / Privacy & Security flow or build
  from source. Do not disable Gatekeeper/SIP or remove quarantine attributes.
- **"Bad CPU type in executable"**: wrong architecture artifact or missing
  Rosetta 2 for an x86_64 build on Apple Silicon. Check `uname -m` and
  download the matching artifact.
- **No Java found**: install a JDK (Temurin recommended) or pass
  `--java <path>`; `/usr/bin/java` alone is only a stub and is intentionally
  ignored. Verify with `"$APP" java list`.
- **Managed Java `[managed, needs repair]`**: runtime architecture does not
  match the launcher process architecture, or the runtime/marker is damaged.
  Run `"$APP" java repair <major>` (requires network) or remove/reinstall.
- **No arm64 macOS native libraries**: the chosen Minecraft version ships
  only x86_64 natives. Use a version with arm64 natives or an x86_64
  launcher/Java under Rosetta 2; never add third-party native libraries.
- **Keychain prompt after updating SigilNest**: expected with ad-hoc
  signatures because the CDHash changes; approve access for the new build or
  sign out/in. Do not weaken Keychain security.
- **Where is my data?**: default data is in
  `~/Library/Application Support/SigilNest`, caches in
  `~/Library/Caches/SigilNest`. Back up the data directory before upgrades
  or repairs.

## Related documents

- [docs/MACOS-PACKAGING.md](MACOS-PACKAGING.md): packaging, signing scripts,
  CI jobs, artifact downloads, and maintainer diagnostics.
- [docs/MACOS-SIGNING.md](MACOS-SIGNING.md): ad-hoc signing details and
  future Developer ID/notarization requirements.
- [docs/TESTING-MACOS.md](TESTING-MACOS.md): manual and scripted verification
  on a physical Mac.
- [docs/CROSS_PLATFORM.md](CROSS_PLATFORM.md): cross-platform status matrix
  and dependency/Java/Minecraft compatibility.
- [docs/AUTHENTICATION.md](AUTHENTICATION.md): authentication, Keychain
  storage, and live verification checklist.
- [docs/CI.md](CI.md): CI workflows, artifacts, and download commands.
