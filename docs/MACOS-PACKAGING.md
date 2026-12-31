# macOS packaging and distribution (M4.4.3)

Status: **M4.4.3 implementation; hosted CI verified for arm64 (`30a39919`)
and x86_64 (`3f7fa817`, identical code/scripts; Intel packaging job skipped on
the final workflow-only commit per owner instruction); physical Mac
verification deferred to M4.4.5**. This document is the
maintainer guide for building, signing (ad-hoc), packaging, verifying, and
shipping macOS development artifacts for Apple Silicon (`arm64`) and Intel
(`x86_64`). End-user installation and runtime behavior are in
[docs/MACOS.md](MACOS.md); signing fundamentals and future release signing are
in [docs/MACOS-SIGNING.md](MACOS-SIGNING.md).

M4.4.3 produces **ad-hoc signed development artifacts only**. There is no
Developer ID identity, hardened runtime, entitlements, notarization, release
publication, or GitHub Release. No Apple account, certificate, private key,
notary profile, or secret is created, stored, or required.

## Artifact contract

| Field | Value |
| --- | --- |
| Architecture token | `arm64` or `x86_64` |
| Rust target | `arm64` -> `aarch64-apple-darwin`; `x86_64` -> `x86_64-apple-darwin` |
| Mach-O architecture | `arm64` or `x86_64` (thin binary) |
| Output directory | `${SIGILNEST_OUT_DIR:-<repo>/dist/macos}` (`dist/` is gitignored) |
| DMG | `SigilNest-<version>-macos-<arch>.dmg` |
| ZIP | `SigilNest-<version>-macos-<arch>.zip` |
| Checksums | `SigilNest-<version>-macos-<arch>-SHA256SUMS.txt` |

- **Version**: resolved by `scripts/macos/lib/common.sh::macos_package_version`
  in precedence order `SIGILNEST_PACKAGE_VERSION` > `SIGILNEST_VERSION` >
  `Cargo.toml` `[package] version` (currently `0.1.0`). Scripts never hardcode
  `0.1.0`.
- `macos_numeric_version` derives the required numeric `X.Y.Z` form for
  `CFBundleShortVersionString` and `CFBundleVersion`; the raw version (for
  example `0.1.0-ci.1`) is preserved in `SigilNestPackageVersion`.
- **Checksum file**: one line per package, `<sha256>  <basename>` for the
  `.dmg` and `.zip`, sorted by file name. Run `build-checksums.sh` last;
  packages must never be modified after checksums are generated.
- Artifacts contain only the app bundle (or DMG volume with app +
  `Applications` symlink). They never include user data, Minecraft files,
  Java runtimes, credentials, private keys, signing certificates, logs, or
  temporary test directories.

### Bundle layout

```text
SigilNest.app/
  Contents/
    Info.plist
    MacOS/
      sigilnest              # release executable, chmod 0755
    Resources/
      SigilNest.icns         # from assets/branding/sigilnest.icns, 0644
      LICENSE                # repository LICENSE (GPL-3.0-only), 0644
      THIRD-PARTY.md         # repository THIRD-PARTY.md, 0644
```

After ad-hoc signing, `Contents/_CodeSignature/CodeResources` is added by
`codesign`. `verify-bundle.sh` allows that directory after signing and
rejects unexpected entries, symlinks, `.DS_Store`/AppleDouble metadata,
unexpected Mach-O files, and mutable/sensitive user state inside the bundle.

### Info.plist keys

`packaging/macos/Info.plist.in` is rendered by `scripts/macos/build-app.sh`
and validated with `plutil -lint`. Required keys/values:

| Key | Value |
| --- | --- |
| `CFBundleInfoDictionaryVersion` | `6.0` |
| `CFBundleDevelopmentRegion` | `en` |
| `CFBundleName` | `SigilNest` |
| `CFBundleDisplayName` | `SigilNest` |
| `CFBundleIdentifier` | `com.sigilnest.launcher` |
| `CFBundleExecutable` | `sigilnest` |
| `CFBundlePackageType` | `APPL` |
| `CFBundleIconFile` | `SigilNest.icns` |
| `CFBundleShortVersionString` | numeric `X.Y.Z` |
| `CFBundleVersion` | numeric `X.Y.Z` |
| `SigilNestPackageVersion` | raw package version |
| `LSMinimumSystemVersion` | `11.0` |
| `LSApplicationCategoryType` | `public.app-category.games` |
| `NSPrincipalClass` | `NSApplication` |
| `CFBundleSupportedPlatforms` | `[MacOSX]` |
| `NSHighResolutionCapable` | `true` |
| `NSHumanReadableCopyright` | `Copyright © SigilNest Contributors. GPL-3.0-only.` |

`verify-bundle.sh` also fails if `LSUIElement`, `LSEnvironment`, or permission
keys are present. `MACOSX_DEPLOYMENT_TARGET=11.0` is set in the macOS workflow
and must stay consistent with `LSMinimumSystemVersion` (and with minimum macOS
supported by Slint/winit before changing it).

## Script conventions

All scripts under `scripts/macos/`:

- Source `scripts/macos/lib/common.sh` for version/arch/artifact/temp/SHA-256
  helpers; do not duplicate that logic.
- Are Bash with `set -euo pipefail`, compatible with macOS `/bin/bash` 3.2
  (no associative arrays, `mapfile`, `${var,,}`, `local -n`).
- Accept `--help`, emit human-readable `[PASS]`/`[FAIL]`/`[SKIP]` (and
  `[INFO]` where noted) lines plus a summary, support `--report <path>` where
  relevant with atomic report writes, and exit non-zero on failure.
- Never print secrets or raw `$HOME`/work paths; reports redact paths to
  `<HOME>`, `<WORK>`, `<REPO>`, `<TMPDIR>`, or `<redacted>`.
- Use `shasum -a 256` (fallback `sha256sum` via `macos_sha256_file`), unique
  temp dirs via `macos_mktemp_dir`, and `trap ... EXIT` cleanup that removes
  only their own work tree/mount.

`SIGILNEST_ALLOW_NON_MACOS=1` only relaxes the host-OS check for non-packaging
validation (for example snapshot/mocked logic checks on Linux); it does not
make macOS-only tools available and is never used by CI packaging steps.

## Pipeline order

Fixed order used by CI and documented in
[docs/MACOS-SIGNING.md](MACOS-SIGNING.md):

```text
build release binary
  -> build-app.sh
  -> verify-bundle.sh (unsigned)
  -> sign-app.sh
  -> verify-signature.sh
  -> verify-bundle.sh (signed)
  -> build-zip.sh / build-dmg.sh
  -> test-zip-relocation.sh
  -> verify-dmg.sh
  -> test-lifecycle.sh
  -> test-gui-startup.sh
  -> test-arch-compat.sh
  -> build-checksums.sh
  -> native smoke / Keychain test (does not modify packages)
  -> upload artifacts
```

`test-java-lifecycle.sh` runs in the separate `macos-java` job (trusted
contexts only) against the release binary built there. Signing changes
`Contents/MacOS/sigilnest` and adds `_CodeSignature`; it must happen after
unsigned bundle verification and before packaging. Checksums must be generated
after all packaging/signing.

## Script interfaces

### `scripts/macos/lib/common.sh`

Shared helpers: `macos_repo_root`, `macos_package_version`,
`macos_numeric_version`, `macos_arch_for_target`,
`macos_target_for_arch`, `macos_arch_token`, `macos_macho_arch`,
`macos_default_output_dir`, `macos_artifact_path`, `macos_checksums_path`,
`macos_require_macos`, `macos_sha256_file`, `macos_mktemp_dir`,
`macos_icon_path`, error/log helpers.

### `scripts/macos/build-app.sh`

```text
build-app.sh --binary <sigilnest> --arch <arm64|x86_64> \
  --version <package-version> --output-dir <dir>
```

Creates or deterministically replaces `<dir>/SigilNest.app` per the bundle
contract (unsigned). Validates the raw version (safe semantic-version surface
matching `build.rs`), verifies a thin Mach-O executable matching `--arch`,
renders `Info.plist.in`, copies icon/LICENSE/THIRD-PARTY.md, sets permissions,
and runs `plutil -lint`. Refuses to place the output bundle over the input
binary. Prints a summary `app=... version=... short-version=... arch=...`.

### `scripts/macos/verify-bundle.sh`

```text
verify-bundle.sh <SigilNest.app> --arch <arm64|x86_64> \
  [--version <numeric>] [--package-version <raw>] [--report <path>]
```

Read-only with respect to the bundle (safe on mounted/installed app). Checks
exact layout/hygiene, `plutil -lint`, required `Info.plist` keys/values
(numeric versions, `SigilNestPackageVersion`, `LSMinimumSystemVersion >= 11.0`,
`NSHighResolutionCapable`, forbidden keys), icon type/size, executable
permission, thin Mach-O architecture, `otool -L` references free of
developer/build/temp/Homebrew paths, bundled executable `version`, `--help`,
`self-test`, and `accounts status` in an isolated HOME/TMPDIR/data/cwd
(directories with spaces/Unicode; all `SIGILNEST_*`/`GLYPH_*` overrides
unset), exact bundled client ID lines, no token output, no mutable state in
the bundle, and unchanged bundle tree hash after runtime commands.

### `scripts/macos/sign-app.sh`

```text
sign-app.sh <SigilNest.app> [--identity -] [options]
```

Options: `--allow-custom-identity` (future release-signing hook; never used
by CI), `--allow-extra-nested` (explicitly sign unexpected nested Mach-O
files instead of failing). Validates `Info.plist` identifier/executable,
inventories Mach-O files under `Contents/`, signs nested Mach-O files
inside-out only if explicitly allowed, then signs the bundle:

```bash
codesign --force --sign "$id" \
  --identifier com.sigilnest.launcher --timestamp=none SigilNest.app
```

No `--deep`, no hardened runtime, no entitlements. Default identity is `-`
(ad-hoc); non-ad-hoc identities require `--allow-custom-identity` but
`verify-signature.sh` still requires `Signature=adhoc` in M4.4.3. Verifies
immediately with `codesign --verify --strict --verbose=2` on the bundle and
main executable.

### `scripts/macos/verify-signature.sh`

```text
verify-signature.sh <SigilNest.app> [--report <path>]
```

Read-only. Checks bundle strict verify, main executable and any extra Mach-O
strict verify, metadata `Identifier=com.sigilnest.launcher`,
`Signature=adhoc`, well-formed `CDHash`, and absence of entitlements. Records
`spctl --assess --type execute --verbose=4` as `[INFO]` only; rejection of
ad-hoc builds is expected and never fails CI. Performs no Gatekeeper/SIP/
quarantine changes.

### `scripts/macos/build-zip.sh`

```text
build-zip.sh --app <SigilNest.app> --arch <arm64|x86_64> \
  --version <version> --output-dir <dir>
```

Requires macOS and `ditto`; bundle must be named `SigilNest.app`, contain
`Contents/Info.plist` and executable `Contents/MacOS/sigilnest`, and contain
no `.DS_Store`/AppleDouble metadata. Creates
`<dir>/SigilNest-<version>-macos-<arch>.zip` using
`ditto -c -k --keepParent --sequesterRsrc` to preserve permissions, symlinks,
extended attributes, and the code signature. Never modifies the bundle and
refuses output inside the bundle. Prints `zip=... bytes=... sha256=...`.

### `scripts/macos/build-dmg.sh`

```text
build-dmg.sh --app <SigilNest.app> --arch <arm64|x86_64> \
  --version <version> --output-dir <dir>
```

Requires macOS and `hdiutil`. Stages `SigilNest.app` (copied with `ditto`)
plus an `Applications` symlink to `/Applications`, then runs:

```bash
hdiutil create -ov -format UDZO -fs HFS+ \
  -volname "SigilNest <version>" -srcfolder <stage> <output.dmg>
```

Volume name is sanitized and capped at 27 characters for HFS+ compatibility
(version part capped at 17 characters). No Finder AppleScript layout, no
signing/notarization, no administrator privileges. Prints
`dmg=... bytes=... sha256=... volume=...`.

### `scripts/macos/verify-dmg.sh`

```text
verify-dmg.sh <path.dmg> --arch <arm64|x86_64> --version <version> \
  [--report <path>]
```

1. `hdiutil verify` on the image.
2. Attach read-only with `-readonly -nobrowse -noautoopen -mountpoint <unique>`.
3. Check volume name matches the sanitized `SigilNest <version>` and volume is
   read-only.
4. Check root contains `SigilNest.app` and only an `Applications` symlink
   pointing exactly to `/Applications` (macOS dot-metadata directories are
   reported as `SKIP`).
5. Run `verify-bundle.sh` on the mounted app (read-only safe, isolated
   HOME/cwd).
6. `ditto`-copy the app to an isolated Applications-like directory, run
   `verify-bundle.sh` on the installed copy, and confirm it matches the
   mounted app.
7. Detach only this script's own mountpoint, verify it is gone, remove the
   mountpoint directory, and clean up temp data.

The mount is detached in an `EXIT` trap using only the script's own
mountpoint; other volumes are never touched.

### `scripts/macos/test-zip-relocation.sh`

```text
test-zip-relocation.sh --zip <path.zip> --arch <arch> --version <version> \
  [--report <path>]
```

Rejects unsafe archive entries (absolute paths, `..` traversal, entries
outside `SigilNest.app/`, `.DS_Store`/AppleDouble junk, runtime/user/secret
content such as `config.toml`, `accounts.json`, `instances/`, `java/`,
`libraries/`, `versions/`, `assets/`, `.git`, `.keychain`, `*.secret`, private
keys); sequestered `__MACOSX/._*` is accepted only as a mirror of
`SigilNest.app`. Checks `unzip -t`, extracts with `ditto -x -k` into a
temp path with spaces and Unicode, verifies layout/executable bit/Mach-O
arch/absence of runtime data via `verify-bundle.sh`, runs isolated CLI
(`config init`, offline account add/select/list, `offline_mode` set) checking
data lives under `$HOME/Library/Application Support/SigilNest`, then moves the
app into a nested spaces/Unicode path, reruns `version`/`accounts list`/
`config init`, and confirms persistence and unchanged bundle tree hash. Only
its temp work tree is removed.

### `scripts/macos/test-lifecycle.sh`

```text
test-lifecycle.sh --dmg <path.dmg> --binary <sigilnest> --arch <arch> \
  --version <version> [--old-version 0.0.9-ci.1] [--report <path>]
```

All state stays in a unique temp WORK tree (isolated HOME/TMPDIR and
`$WORK/Applications`, never `/Applications` or real `~/Library`). The DMG is
validated with read-only `hdiutil verify` only; the script never mounts or
modifies it.

- **Clean install**: build fresh bundle via `build-app.sh`, sign via
  `sign-app.sh`, copy into `$WORK/Applications`, verify, run `version`,
  `self-test`, `accounts status`, `config init`, create synthetic offline
  account and world/sentinel fixtures, assert no mutable state and unchanged
  tree hash.
- **Upgrade**: build an "old" bundle from the same binary with
  `--old-version` (only bundle metadata differs; embedded binary version is
  still the new one, so the old bundle is verified with `--version <numeric>`
  without `--package-version`), install it, create config/accounts/world and
  `.sigilnest-java.json`/`.glyph-java.json` fixtures, replace with the new
  signed bundle, verify user data, world fixture, synthetic account metadata,
  Java marker recognition, updated plist metadata, and a single Application
  Support data directory.
- **Reinstallation**: reinstall same version, verify bundle validity/data
  preservation and no duplicate data locations.
- **Removal**: remove only `$WORK/Applications/SigilNest.app`, verify user data
  and unrelated sentinel remain, reinstall, verify data reused.
- **Security regressions** through the packaged binary: hostile cwd with a
  local `main.rn` (embedded Rune sources must be used unless `--rune-dir` is
  explicit), auth env overrides stripped from a `process-test` child, release
  binary ignores debug `SIGILNEST_KEYRING_TEST_DIR`, no secret/token files
  left in WORK, bundle immutability/signature.

### `scripts/macos/test-gui-startup.sh`

```text
test-gui-startup.sh --app <SigilNest.app> [--data-dir <dir>] [--report <path>]
```

macOS-only bounded GUI startup probe. Launches
`<app>/Contents/MacOS/sigilnest` without CLI subcommands (forcing the bundle
GUI path) with stdin from `/dev/null` and isolated HOME/TMPDIR/cwd, using the
supplied `--data-dir` (verified outside the app bundle) or an isolated default
inside the temp work tree. Waits up to about 10 seconds, verifies the exact PID
stays alive and is the expected binary (`ps`), scans captured stdout/stderr
for panic/fatal/error output, verifies the app bundle tree hash is unchanged,
and optionally records `lsappinfo` window registration information. It
terminates only its own PID (bounded SIGTERM then SIGKILL fallback) and
verifies exit. If the runner has no window server/session, it records `[SKIP]`
only for that explicit headless environment failure; any other early
exit/panic is `[FAIL]`. It never kills unrelated processes, never uses
AppleScript/Accessibility, and does not change privacy/security settings.
Physical window content remains deferred to M4.4.5.

### `scripts/macos/test-arch-compat.sh` and `inspect-architecture.sh`

```text
inspect-architecture.sh [--expected-arch arm64|x86_64] [--json] <macho-path>
test-arch-compat.sh --binary <sigilnest> --arch <arm64|x86_64> \
  [--app <SigilNest.app>] [--report <path>]
```

`inspect-architecture.sh` reports Mach-O architectures (`file`, `lipo -archs`
fallback) and `otool -L` dynamic library references. It fails if the file is
not Mach-O, `--expected-arch` is absent, a dynamic library points at a
build/developer path (repo checkout/Cargo target/user home/`~/.cargo`/
`~/.rustup` except `/Users/Shared/`), or `otool` is unavailable/fails.
`/opt/homebrew` and `/usr/local` references are reported but allowed. Output
is redacted and optionally JSON.

`test-arch-compat.sh` checks host `uname -m` vs expected arch, records
`hw.optional.arm64` and `sysctl.proc_translated` honestly (never claiming
Rosetta without `proc_translated=1`), inspects the binary/app architecture,
and exercises the production CLI with local fake JDKs that answer
`-XshowSettings:properties -version` with chosen `os.arch` values (matching
explicit Java, mismatch reporting, release-file `OS_ARCH` fallback to
`os.arch`, `java set`, matching managed runtime healthy, marker/probe
mismatch `[managed, needs repair]`, offline repair refusal, legacy
`.glyph-java.json` markers). No network is used.

### `scripts/macos/test-java-lifecycle.sh`

```text
test-java-lifecycle.sh --binary <sigilnest> [--majors <list>] [--extended] \
  [--report <path>]
```

macOS-only live Adoptium verification in an isolated temporary HOME/data dir
(real user data and system Java are never modified): discovery/listing,
install, marker and executable/release integrity, Mach-O architecture match,
process execution, selection, corruption detection, repair, and removal.
`--majors` accepts comma- or space-separated majors (default `21`).
`--extended` selects the CI matrix majors `8,17,25` in addition to the
default; majors without an upstream Temurin build for that architecture are
recorded as `SKIP`. CI runs `--majors "17 21 25" --extended` on arm64 and
`--majors "8 17 21 25" --extended` on x86_64.

Observed upstream availability: arm64 Java 8 is absent (17/21/25 available);
x86_64 has 8/17/21/25 available.

### `scripts/macos/test-keychain.sh`

```text
test-keychain.sh --binary <sigilnest> [--report <path>]
test-keychain.sh --app <SigilNest.app> [--report <path>]
```

macOS-only. Creates a disposable Keychain solely for this test
(`$WORK/sigilnest-ci.keychain-db`) with a random password, temporarily makes
it the user default and sole search-list Keychain, restores the saved user
default Keychain/search list, and deletes the temporary Keychain and work
tree in an `EXIT` trap. It never uses the real user Keychain for credential
operations and never touches production services `sigilnest` or
`glyph-launcher` (verified absent in the disposable Keychain).

- Native roundtrip through the release binary using a synthetic Rune script
  in `$WORK/rune/main.rn` invoked with explicit developer overrides
  `--rune-dir "$WORK/rune" --data-dir "$WORK/data"` (so no test-only CLI
  surface is added to the release launcher). The script calls
  `sigilnest::keyring::available()`, `set_secret`/`get_secret` for two
  synthetic accounts with unique disposable service `sigilnest-ci-<nonce>`,
  updates, verifies presence in the disposable Keychain, deletes, and confirms
  absence. Synthetic secrets are never printed or placed in reports.
- `accounts status` must report the exact bundled public application ID and
  source `bundled` with no secret-like fields.
- Offline local accounts work in the isolated data dir without Keychain use
  (no `sigilnest`/`glyph-launcher` entries created).

Runs only in trusted push/`workflow_dispatch` contexts; on pull requests the
workflow writes an explicit `SKIP` policy line to the report instead.

### `scripts/macos/build-checksums.sh`

```text
build-checksums.sh --version <version> --arch <arm64|x86_64> \
  [--output-dir <dir>]
```

Requires both `.dmg` and `.zip` to exist, computes SHA-256 for each, writes
sorted `<sha256>  <basename>` lines atomically to
`<dir>/SigilNest-<version>-macos-<arch>-SHA256SUMS.txt` (`0644`), and prints
the file. Run after all packaging/signing; never modify packages afterwards.

### `scripts/macos/test-visual.sh`

```text
test-visual.sh --out <dir> [--report <path>]
```

Headless Slint/software visual regression script (Linux/macOS). Runs the
headless `visual-tests` feature tests with `SIGILNEST_VISUAL_OUT=<dir>`,
checks expected PNG captures exist with non-zero size and expected dimensions,
and writes a sanitized report/summary. Screenshots go to temporary/CI
artifact directories only and are never committed. Headless captures do not
prove physical Retina rendering or macOS font rendering (deferred to
M4.4.5). See the script when it has landed.

## Signing and Gatekeeper expectations

- Ad-hoc only: `codesign --force --sign - --identifier
  com.sigilnest.launcher --timestamp=none`.
- `verify-signature.sh` requires `Signature=adhoc`, no entitlements, and
  records `spctl --assess` as informational. An ad-hoc/unnotarized bundle is
  expected to be **rejected** by Gatekeeper; CI never fails on `spctl` and
  never modifies Gatekeeper, SIP, or quarantine attributes.
- No hardened runtime, no entitlements, no secure timestamp, no Developer ID
  certificate, no Notarization/stapling.
- Future release-signing prerequisites and integration points (credentials,
  notarization, hardened runtime, stapling, verification changes) are
  described in [docs/MACOS-SIGNING.md](MACOS-SIGNING.md) and are **not
  implemented**.

## DMG construction, mount, and detach safety

- Never use Finder AppleScript for layout automation; the DMG is a plain
  volume with `SigilNest.app` and an `Applications` symlink to `/Applications`
  — standard drag-to-Applications install with no admin requirement.
- Every mount uses a unique temporary mountpoint and read-only flags
  (`-readonly -nobrowse -noautoopen`); the `EXIT` trap detaches only that
  mountpoint (with forced detach only for that same mountpoint if needed),
  verifies it is gone, removes the mountpoint directory, and cleans temp data.
- Never detach unrelated volumes, never mount writable for verification, and
  never copy user data into the image.

## ZIP construction and relocation safety

- ZIP is built with `ditto -c -k --keepParent --sequesterRsrc` so permissions,
  symlinks, extended attributes, and the code signature survive.
- The relocation test extracts with `ditto -x -k` into paths with spaces and
  Unicode, verifies no runtime/secret content is inside the archive, runs
  isolated CLI commands, moves the app to a nested path with spaces/Unicode,
  and confirms user data persists and the bundle hash is unchanged.

## CI workflow architecture (`.github/workflows/macos.yml`)

Workflow name: **macOS Distribution**.

- **Triggers**: `push` to `main`, `pull_request` targeting `main`, and
  `workflow_dispatch` with optional boolean input `extended_java` (default
  `false`; selects extended Java majors 8/17/21/25 subject to arm64 Java 8
  being recorded as `SKIP` if probed).
- **Permissions**: `contents: read` plus read-only `actions: read` for the
  downstream verification job's artifacts-API download.
- **Concurrency**: group `macos-<workflow>-<PR number or ref>`,
  `cancel-in-progress: true`.
- **Environment**: `CARGO_TERM_COLOR=always`,
  `MACOSX_DEPLOYMENT_TARGET=11.0`.
- **Pinned actions** (immutable SHAs):
  `actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1` (v7.0.1),
  `dtolnay/rust-toolchain@d915a31d3cb64096b97269d1c7dd6373c82e7d31` (v1),
  `Swatinem/rust-cache@d1527c8f67ef9af357290475d4af4b0fab8f12e0` (v2.9.3),
  `actions/upload-artifact@cf430e030ddbb5b0abf93d22962f4752f3646cd9`
  (v7.0.2). `actions/download-artifact@v7.0.0` was evaluated and removed: it
  failed on hosted runners with `Unable to download and extract artifact:
  Artifact download failed after 5 retries` for `archive: false` raw
  file-backed artifacts. No `pull_request_target`, no secrets, no signing
  certificates, no releases, no self-hosted/paid larger runners, no untrusted
  interpolation (matrix values are passed through `env:`).
- **Post-acceptance restructure (commit `d6e823ca`, verified):** routine runs
  execute Apple Silicon only; Intel jobs are optional via the
  `workflow_dispatch` boolean `include_intel` (default `false`) and never
  block Apple Silicon jobs. `.github/workflows/ci.yml` routine matrix is six
  jobs (`msrv-1.95`, Linux x86_64/ARM64, Windows x86_64/ARM64, macOS aarch64)
  plus the optional Intel `macos-x86_64` job via `include_intel`;
  `.github/workflows/windows.yml` (4 jobs) is unchanged. The routine runs on
  `d6e823ca` completed green (`macOS Distribution` `52768006374`, `CI`
  `52768006290`, `Windows Distribution` `52768006288`) with all optional Intel
  jobs skipped, and `macos-verify-arm64` completed hosted artifact
  verification through the artifacts API.

### Jobs

| Job (display name) | Runner | Timeout | When | Purpose |
| --- | --- | --- | --- | --- |
| `macos-package` (`macos-arm64-distribution`) | `macos-26` (arm64) | 120 min | push/PR/dispatch (routine) | Full quality gates, release build, bundle/sign/verify, ZIP/DMG, relocation/DMG/lifecycle/GUI-startup/arch tests, checksums, native smoke, trusted Keychain test, artifact upload |
| `macos-intel-package` (`macos-x86_64-distribution`) | `macos-26-intel` | 120 min | `workflow_dispatch` + `include_intel=true` only (optional Intel; same steps) | Same packaging/verification pipeline for Intel |
| `macos-java` (`macos-java-arm64`) | `macos-26` (arm64) | 90 min | push/dispatch only (`github.event_name != 'pull_request'`) | Live Adoptium managed Java lifecycle through the release binary |
| `macos-intel-java` (`macos-java-x86_64`) | `macos-26-intel` | 90 min | `workflow_dispatch` + `include_intel=true` only (optional Intel) | Live Adoptium managed Java lifecycle (Intel) |
| `macos-verify-artifacts` (`macos-verify-arm64`) | `macos-26` (arm64) | 30 min | needs `macos-package` (never waits on Intel) | Independent download and verification of uploaded raw artifacts |
| `macos-intel-verify-artifacts` (`macos-verify-x86_64`) | `macos-26-intel` | 30 min | `workflow_dispatch` + `include_intel=true`, needs `macos-intel-package` | Independent download and verification (Intel) |

`fail-fast: false` for all matrices. Runner labels are explicit: `macos-latest`
is not used, and Intel uses `macos-26-intel`. The runner diagnostics step
asserts `uname -m` matches the matrix architecture before doing work.

`macos-package` steps: checkout (`persist-credentials: false`, `fetch-depth: 1`)
-> macOS runner diagnostics (`sw_vers`, `uname -m`, `hw.optional.arm64`,
`sysctl.proc_translated`, arch assertion) -> Rust 1.101.0 with `rustfmt`,
`clippy` -> Cargo cache (key `macos-distribution-<arch>-<target>`, save only
on `refs/heads/main`) -> `cargo fmt --check` -> `cargo clippy --locked
--all-targets -- -D warnings` -> `cargo test --locked` -> `cargo run --locked
-- --data-dir .ci-selftest self-test` -> headless Slint visual-tests smoke and
`test-visual.sh` -> `cargo build --locked --release --bins` -> release-default
`accounts status` check (bundled client ID, no token-like output) -> derive
`PACKAGE_VERSION` from `cargo metadata` and assert binary `version` matches ->
`build-app.sh` -> `verify-bundle.sh` (unsigned) -> `sign-app.sh` ->
`verify-signature.sh` -> `verify-bundle.sh` (signed) -> `build-zip.sh` ->
`build-dmg.sh` -> `test-zip-relocation.sh` -> `verify-dmg.sh` ->
`test-lifecycle.sh` -> `test-gui-startup.sh` -> `test-arch-compat.sh` ->
`build-checksums.sh` -> native smoke (`scripts/test-native-macos.sh`) ->
Keychain test (trusted only; PR writes SKIP policy report) -> artifact uploads
-> diagnostic reports/screenshots (`if: always()`) -> job summary.

`macos-java` builds the release binary and runs
`test-java-lifecycle.sh` with trusted-only live Adoptium access; uploads the
report and writes a summary listing majors and extended status.

### Artifact names and contents

Uploaded with `archive: false`, `overwrite: true`, `if-no-files-found:
error`, `retention-days: 14`:

| Artifact name | Contents |
| --- | --- |
| `sigilnest-macos-<arch>-dmg` | `SigilNest-<version>-macos-<arch>.dmg` (raw file) |
| `sigilnest-macos-<arch>-zip` | `SigilNest-<version>-macos-<arch>.zip` (raw file) |
| `sigilnest-macos-<arch>-checksums` | `SigilNest-<version>-macos-<arch>-SHA256SUMS.txt` (raw file) |

Diagnostic artifacts (`if: always()`, retention 7 days):

- `sigilnest-macos-<arch>-diagnostics`: `$RUNNER_TEMP/sigilnest-*.txt`
  reports (visual, bundle unsigned/signed, signature, zip, dmg, lifecycle,
  gui, arch, native smoke, keychain) plus `$RUNNER_TEMP/sigilnest-visual/`
  screenshots.
- `sigilnest-macos-java-<arch>-diagnostics`: Java lifecycle report.
- `sigilnest-macos-<arch>-artifact-verify`: independent verification report.

Job summaries include target/commit/package version, tails of report files,
and artifact names/sizes/SHA-256 computed from `dist/macos`.

### Independent artifact verification job

`macos-verify-artifacts` (`needs: macos-package`) runs `actions/checkout`,
lists the run's artifacts through the read-only artifacts API
(`gh api repos/<repo>/actions/runs/<run>/artifacts` with `GH_TOKEN`), and
downloads the arch's `SigilNest-*-macos-<arch>.dmg`, `.zip` and
`-SHA256SUMS.txt` file-backed artifacts via
`gh api repos/<repo>/actions/artifacts/<id>/zip` (which returns the raw file
for file-backed artifacts; up to three attempts per file) into `dist/macos`.
It:

- Locates `.dmg`, `.zip`, and `-SHA256SUMS.txt` under `dist/macos` (supports
  separate-directory and flat layouts), checks SHA-256 entries with
  `shasum -a 256 -c`-equivalent logic, and asserts exactly one of each for
  the arch exists.
- Extracts the ZIP with `ditto -x -k` into a temporary directory, runs
  `verify-bundle.sh` and `verify-signature.sh` on the extracted app.
- Runs `verify-dmg.sh` on the downloaded DMG into a temporary payload copy.
- Produces a combined report (downloaded file sizes/SHA-256 plus detailed
  reports), uploads it as `sigilnest-macos-<arch>-artifact-verify`, writes a
  summary, and exits non-zero on any `[FAIL]`. It is read-only and uses no
  cache or secrets.

### Trusted gating

- **Live Java tests** (`macos-java`) and **native Keychain tests** in
  `macos-package` run only when `github.event_name != 'pull_request'` (push
  to `main` or manual `workflow_dispatch`). PR jobs write an explicit
  `SKIP` policy report for Keychain and do not run live Java downloads.
- Fork pull requests never receive secrets or signing assets; no secrets are
  configured at all. The artifact verification job has no secrets and runs
  on PRs too.
- `workflow_dispatch` exposes `extended_java` to extend trusted Java testing;
  it does not alter packaging or upload secrets.

## Downloading artifacts manually

Artifacts are uploaded with `archive: false` (raw files). `gh run download`
tries to extract artifacts as ZIPs and either fails on raw `.dmg`/`.zip` files
or extracts them; use the artifacts API for exact raw files:

```bash
REPO=ValenscoA/sigilnest
RUN=<run-id>

gh api "repos/$REPO/actions/runs/$RUN/artifacts" \
  --jq '.artifacts[] | [.id,.name,.size_in_bytes] | @tsv'

# Replace <artifact-id> with the ID for each artifact:
gh api "repos/$REPO/actions/artifacts/<artifact-id>/zip" \
  > SigilNest-<version>-macos-<arch>.dmg
gh api "repos/$REPO/actions/artifacts/<artifact-id>/zip" \
  > SigilNest-<version>-macos-<arch>.zip
gh api "repos/$REPO/actions/artifacts/<artifact-id>/zip" \
  > SigilNest-<version>-macos-<arch>-SHA256SUMS.txt
```

Verify:

```bash
shasum -a 256 -c SigilNest-<version>-macos-<arch>-SHA256SUMS.txt
```

Artifact IDs and checksums are run-specific and filled in after an observed
hosted run; see the placeholders below.

## Running the pipeline locally on a Mac

```bash
ARCH="$(uname -m)" # arm64 or x86_64
VERSION="$(cargo metadata --no-deps --format-version 1 | jq -r '.packages[0].version')"

cargo fmt --check
cargo clippy --locked --all-targets -- -D warnings
cargo test --locked
cargo run --locked -- --data-dir .ci-selftest self-test
MACOSX_DEPLOYMENT_TARGET=11.0 cargo build --locked --release --bins

scripts/macos/build-app.sh --binary target/release/sigilnest \
  --arch "$ARCH" --version "$VERSION" --output-dir dist/macos
scripts/macos/verify-bundle.sh dist/macos/SigilNest.app --arch "$ARCH" \
  --version "$VERSION" --package-version "$VERSION"
scripts/macos/sign-app.sh dist/macos/SigilNest.app
scripts/macos/verify-signature.sh dist/macos/SigilNest.app
scripts/macos/verify-bundle.sh dist/macos/SigilNest.app --arch "$ARCH" \
  --version "$VERSION" --package-version "$VERSION"
scripts/macos/build-zip.sh --app dist/macos/SigilNest.app --arch "$ARCH" \
  --version "$VERSION" --output-dir dist/macos
scripts/macos/build-dmg.sh --app dist/macos/SigilNest.app --arch "$ARCH" \
  --version "$VERSION" --output-dir dist/macos
scripts/macos/test-zip-relocation.sh \
  --zip "dist/macos/SigilNest-$VERSION-macos-$ARCH.zip" \
  --arch "$ARCH" --version "$VERSION"
scripts/macos/verify-dmg.sh "dist/macos/SigilNest-$VERSION-macos-$ARCH.dmg" \
  --arch "$ARCH" --version "$VERSION"
scripts/macos/test-lifecycle.sh \
  --dmg "dist/macos/SigilNest-$VERSION-macos-$ARCH.dmg" \
  --binary target/release/sigilnest --arch "$ARCH" --version "$VERSION"
scripts/macos/test-gui-startup.sh --app dist/macos/SigilNest.app \
  --data-dir "$(mktemp -d)"
scripts/macos/test-arch-compat.sh --binary target/release/sigilnest \
  --arch "$ARCH"
SIGILNEST_NATIVE_REPORT="$PWD/sigilnest-native-report-macos.txt" \
  scripts/test-native-macos.sh target/release/sigilnest
scripts/macos/test-keychain.sh --app dist/macos/SigilNest.app
scripts/macos/build-checksums.sh --version "$VERSION" --arch "$ARCH" \
  --output-dir dist/macos

# Live Adoptium Java lifecycle (network; isolated temp HOME/data):
scripts/macos/test-java-lifecycle.sh --binary target/release/sigilnest \
  --majors 21
```

All scripts isolate `HOME`/`TMPDIR`/data and never touch real user worlds
or `/Applications`; reports and screenshots should be reviewed for redaction
before sharing.

## Observed CI results

**Observed results (see `docs/CI.md#m443-ci-results` for the full table).**
Final functional commit `d6e823ca3a03fb0aeab99ce8c3183850dcb3d4e5`
(post-restructure; Apple Silicon mandatory, Intel optional behind
`workflow_dispatch` `include_intel=true`).

| Workflow / job | macOS arm64 (mandatory routine) | macOS x86_64 (optional) |
| --- | --- | --- |
| `macOS Distribution` / `macos-arm64-distribution` | success on `d6e823ca` (run `52768006374`, 38 steps) | — |
| `macOS Distribution` / `macos-java-arm64` (trusted) | success on `d6e823ca` (run `52768006374`, Java 21) | — |
| `macOS Distribution` / `macos-verify-arm64` | success on `d6e823ca` (run `52768006374`): artifacts API download, SHA-256, ZIP extraction, `verify-bundle.sh` 45/45, `verify-signature.sh` 8 PASS / 3 INFO, `verify-dmg.sh` 13 PASS / 1 SKIP | — |
| `macOS Distribution` / `macos-x86_64-distribution`, `macos-java-x86_64`, `macos-verify-x86_64` | skipped on routine runs | optional only (`include_intel=true`); historical success recorded below, not re-run after the restructure |

Historical Intel verification (pre-restructure, preserved): macOS
Distribution run `52746004085` at `3f7fa817` — `macos-x86_64-distribution`
(~73 min) and `macos-java-x86_64` success; baseline CI `52746004086` 7/7;
Windows Distribution `52746004173` 4/4; plus `52736876623`/`52736876542` at
`fcc92c55` and `52758822965` at `30a39919`. On `30a39919` the Intel
packaging job was cancelled per owner instruction and `macos-verify-*`
skipped, which motivated the restructure that decouples Apple Silicon
verification from optional Intel outcomes.

The former `macos-verify-*` failure on `3f7fa817` (run `52746004085`) was
`actions/download-artifact` failing on raw file-backed artifacts; `30a39919`
replaced it with the artifacts-API download described above. The
file-backed layout is flat: `gh api .../artifacts/<id>/zip` returns the raw
file itself. The artifacts-API download was observed completing hosted in
`macos-verify-arm64` on `d6e823ca`.

**Post-restructure arm64 artifacts (run `52768006374`, commit `d6e823ca`)**

| Artifact | Arch | Artifact ID | Bytes | SHA-256 |
| --- | --- | ---: | ---: | --- |
| `SigilNest-0.1.0-macos-arm64.dmg` | arm64 | `18249828821` | 15,892,752 | `7fad8a05bdaaf8e568e14b1623b10bd0e54a24a3914280d6daad144d8bab52d5` |
| `SigilNest-0.1.0-macos-arm64.zip` | arm64 | `18249783857` | 13,816,837 | `8f92ad9d67e81619563dfced49bee84dabb5928be183089285007f74bbeb9714` |
| `SigilNest-0.1.0-macos-arm64-SHA256SUMS.txt` | arm64 | `18250084781` | 196 | `48793ab61197d7305675e6c7cef99b70cea992d566dfbbdb48d919e3979ca8db` |
| `sigilnest-macos-arm64-artifact-verify` | arm64 | `18249848395` | 2,547 | (verification report zip) |

All three raw artifacts were downloaded independently via the artifacts API,
matched API byte sizes, passed `sha256sum -c`, and the ZIP extracted to a
complete `SigilNest.app` (Mach-O arm64 `0755`, Info.plist, icon, LICENSE,
THIRD-PARTY.md, `_CodeSignature`).

**Historical pre-restructure artifacts (runs `52758822967` / `52746004085`)**

| Artifact | Arch | Artifact ID | Bytes | SHA-256 |
| --- | --- | ---: | ---: | --- |
| `SigilNest-0.1.0-macos-arm64.dmg` | arm64 | `18244674527` | 15,892,769 | `8639336e45b8ecd77285ec63b4d969f306610152c5cb51a8eda84b77bb0d22b3` |
| `SigilNest-0.1.0-macos-arm64.zip` | arm64 | `18244789177` | 13,816,837 | `f14baf4a8ddba85f4d5207d4d293e0bd0ddd8625d4f0790750f091ab2fa17707` |
| `SigilNest-0.1.0-macos-arm64-SHA256SUMS.txt` | arm64 | `18245208360` | 196 | (checksum list) |
| `SigilNest-0.1.0-macos-x86_64.dmg` | x86_64 | `18243184888` | 17,329,839 | `af21df9bff84cbe470776299ef41372a970ef1d3aca9fbd53a264d44e94cc4a5` |
| `SigilNest-0.1.0-macos-x86_64.zip` | x86_64 | `18243023439` | 15,007,988 | `0f513f9760097139822032976d2159560e97747ff6ae50156d20845639292f09` |
| `SigilNest-0.1.0-macos-x86_64-SHA256SUMS.txt` | x86_64 | `18244640044` | 198 | (checksum list) |

arm64 artifacts are from run `52758822967` (commit `30a39919`); x86_64
artifacts are from run `52746004085` (commit `3f7fa817`, identical code and
scripts). All were downloaded via the artifact API, matched API byte sizes,
passed `shasum -a 256 -c`, and their ZIPs extracted to complete
`SigilNest.app` bundles (Mach-O arm64/x86_64, Info.plist, icon, LICENSE,
THIRD-PARTY.md, `_CodeSignature`).

## Security boundaries

- No secrets, signing identities, certificates, notary credentials, or Apple
  accounts exist in the repository, scripts, or CI. No workflow uses
  `pull_request_target` or writes to the repository.
- Gatekeeper, SIP, and quarantine attributes are never disabled, modified, or
  bypassed. `spctl` rejection of ad-hoc builds is expected, recorded as
  informational only, and never used to alter system security.
- Scripts never print secrets or raw `$HOME`/work paths; reports redact paths
  and synthetic test values are never printed. Release builds ignore debug
  keyring test hooks; tests use synthetic data only.
- Artifacts never contain user data, credentials, Java runtimes, Minecraft
  files, logs, or development paths; `verify-bundle.sh` rejects mutable state
  inside the bundle and checks `otool -L` for developer/build paths.
- Keychain tests use a disposable temporary Keychain, restore the user's
  default/search list, delete their temporary Keychain, and assert production
  services (`sigilnest`, `glyph-launcher`) are untouched.
- All tests isolate HOME/TMPDIR/data/cwd and clean up only their own temp
  work trees; DMG verification detaches only its own mountpoint.
- CI uses pinned immutable action SHAs, `--locked`, minimal `contents: read`,
  no paid larger runners or self-hosted runners.

## Failure diagnosis

| Symptom | Likely cause / where to look |
| --- | --- |
| `plutil -lint` failure / missing plist key | Rendered `Info.plist` or `Info.plist.in`; compare with bundle contract and `verify-bundle.sh` report |
| Mach-O architecture mismatch / `bad CPU type` | Wrong `--arch` or binary built for another target; check runner diagnostics (`uname -m`, matrix) and `inspect-architecture.sh` output |
| `otool -L` disallowed library reference | Dynamic library path leaks a developer/home/build location; fix build/linking, not verification |
| `codesign --verify` failure after packaging | Bundle was modified after signing, or extra nested Mach-O appeared; re-sign before packaging and never mutate after checksums |
| `spctl` rejected | Expected for ad-hoc/unnotarized builds; recorded `[INFO]`, not a failure. Do not alter Gatekeeper/SIP/quarantine |
| Keychain test failure | Check disposable Keychain setup/restore logs, `security` availability, isolated HOME; ensure no production service names are used |
| Live Java install fails or `SKIP`s | Network/Adoptium availability or architecture mismatch; arm64 Java 8 is expected to be unavailable/SKIP; check `test-java-lifecycle.sh` report and `java list` output |
| `-XstartOnFirstThread` duplicated/missing | Rune self-test/fixture diagnostics; ensure LWJGL 3 present only on osx and flag injected once; legacy LWJGL 2 must not receive it |
| GUI startup `[SKIP]` | Explicit window-server/session unavailable message on headless runner only; any other early exit/panic is a failure. Physical window content is deferred to M4.4.5 |
| DMG mount/detach error | A stale mount or busy volume; verify the script only detaches its own mountpoint and cleanup ran; never detach unrelated volumes manually |
| Artifact verification download failure | `actions/download-artifact` failed for raw `archive: false` file-backed artifacts (`Artifact download failed after 5 retries`); `30a39919` uses `gh api .../artifacts/<id>/zip` with `actions: read` instead. A file-backed artifact's API zip endpoint returns the raw file itself |
| Script syntax/paths | Run `bash -n scripts/macos/*.sh`, `--help`, and ShellCheck locally; scripts must remain `/bin/bash` 3.2 compatible |

## What is NOT done in M4.4.3

- No Developer ID Application/Installer signing, hardened runtime,
  entitlements, secure timestamp, notarization, or stapling
  ([docs/MACOS-SIGNING.md](MACOS-SIGNING.md)).
- No GitHub Releases, tags, publishing, auto-update, or store distribution.
- No universal binary; only thin `arm64` and `x86_64` builds.
- No physical-device verification (Retina rendering, native menu/shortcuts,
  Gatekeeper UI wording, Finder drag-install, Keychain ACL prompts, live
  Microsoft sign-in, managed Java with real Adoptium on device, Minecraft
  gameplay/Rosetta scenarios); these are deferred to M4.4.5.
- No macOS portable distribution mode; no changes to the baseline
  `ci.yml`/`windows.yml` workflows or Windows/Linux packaging.
