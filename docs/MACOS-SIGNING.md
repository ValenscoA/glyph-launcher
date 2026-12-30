# macOS code signing and notarization readiness

## Current status (M4.4.3)

SigilNest macOS distribution artifacts are **ad-hoc signed development
builds only**. There is no Developer ID identity, no notarization, and no
Gatekeeper trust. No Apple Developer Program account, Apple ID, certificate,
private key, notary profile, password, or other secret was created, stored,
or required for this milestone.

| Item | M4.4.3 status |
| --- | --- |
| Code signing | Ad-hoc (`codesign --sign -`) of the `SigilNest.app` bundle, recorded identifier `com.sigilnest.launcher` |
| Nested code | The only expected Mach-O file under `Contents/` is `Contents/MacOS/sigilnest`; unexpected nested Mach-O files fail signing unless explicitly overridden with `--allow-extra-nested` |
| Hardened runtime | Not enabled (no `--options runtime`) |
| Entitlements | None embedded |
| Secure timestamp | Not requested (`--timestamp=none`) |
| Developer ID Application / Installer certificate | Not present, not used |
| Notarization / stapling | Not attempted |
| Gatekeeper assessment (`spctl`) | Expected `rejected`; recorded as `[INFO]`, never a CI failure |
| Secrets in repository or CI | None |

The scripts in this milestone are:

- `scripts/macos/sign-app.sh` — ad-hoc sign nested Mach-O files (if any are
  explicitly allowed and present), then the bundle; verify immediately.
- `scripts/macos/verify-signature.sh` — strict signature, metadata,
  entitlement, and informational Gatekeeper assessment checks with an atomic
  report.

Both scripts are bash 3.2 compatible, source `scripts/macos/lib/common.sh`,
perform no Gatekeeper/SIP/quarantine changes, print no secrets or raw `$HOME`
paths, and exit non-zero on any failure.

## What ad-hoc signing provides

An ad-hoc signature (`codesign --sign -`) embeds a code signature and seals
the bundle's resources without any certificate. It provides **integrity**
(`codesign --verify --strict` detects modified code or sealed resources) but
not **authenticity** or **trust**:

- There is no certificate chain, no Team ID, and no Apple-issued identity.
- It cannot be submitted for notarization: Apple's notary service requires a
  Developer ID certificate, hardened runtime, and a secure timestamp.
- Gatekeeper does not trust it. `spctl --assess --type execute` rejects the
  bundle, which is the expected result for this milestone.
- A signed bundle is still a development artifact. Users must not be told to
  disable Gatekeeper or SIP, or to strip quarantine attributes, to run it.

## Apple code signing fundamentals

The following summarizes Apple's documented code signing model as it applies
to a `.app` bundle distributed outside the Mac App Store.

### Bundle identifier

`Contents/Info.plist` declares `CFBundleIdentifier=com.sigilnest.launcher` and
`CFBundleExecutable=sigilnest`. `codesign` records the signing identifier in
the code signature, shown as `Identifier=...` by `codesign --display
--verbose=4` (the same metadata printed by `codesign -dv --verbose=4`).
`sign-app.sh` validates both `Info.plist` keys before signing and passes
`--identifier com.sigilnest.launcher`, keeping `Info.plist` and the recorded
identifier consistent.

### Nested code and signing order

Apple's guidance is to sign code from the inside out: nested code (helper
executables, libraries, frameworks) is signed before the bundle that contains
it. Signing the bundle also signs the main executable
(`Contents/MacOS/sigilnest`) with the bundle identifier; assigning that
executable a different standalone identifier would conflict with the bundle
signature.

`--deep` should not be used as a substitute for an explicit layout check. It
applies one set of signing options to everything it finds, can sign unexpected
code, and can hide bundle defects. `sign-app.sh` therefore:

1. Inventories regular files under `Contents/` with `file` and treats any
   Mach-O file other than `Contents/MacOS/sigilnest` as unexpected nested
   code.
2. Refuses to sign when unexpected nested Mach-O files exist. The explicit
   `--allow-extra-nested` escape hatch signs those files first in
   deterministic sorted order with derived identifiers
   `com.sigilnest.launcher.nested.<path-relative-to-Contents>` (slashes
   become dots, other unsafe characters become `-`); it is intended for
   audited future helper executables, not as a general framework-signing
   solution.
3. Signs the bundle with `codesign --force --sign <id> --identifier
   com.sigilnest.launcher --timestamp=none` and no `--deep`, hardened runtime,
   or entitlements flag.

### Sealed resources

When a bundle is signed, `codesign` writes
`Contents/_CodeSignature/CodeResources`, which records hashes of sealed
resources (including `Info.plist` and `Contents/Resources/*`) and rules for
nested code. Changing a sealed resource without re-signing invalidates the
signature. `codesign --verify --strict --verbose=2` validates the signature
and its sealed resources; `--strict` makes resource-envelope violations
failures rather than warnings. `verify-signature.sh` runs this check on the
bundle and separately on the main executable (and any extra nested Mach-O
files) so a partial or missing signature is caught.

### CDHash

Every code signature has a Code Directory; its hash is the **CDHash**, shown
by `codesign --display --verbose=4` as `CDHash=...`. It identifies the exact
signed code, including its sealed resource digest for the bundle's main
executable. Rebuilding, updating, or re-signing produces a new CDHash; an
unchanged signed bundle retains its CDHash when copied or relocated.
`verify-signature.sh` requires a well-formed CDHash and reports it in its
summary for Keychain ACL troubleshooting.

### Ad-hoc versus Developer ID

| Aspect | Ad-hoc (`-`) | Developer ID Application |
| --- | --- | --- |
| Certificate / Team ID | None | Apple-issued Developer ID Application certificate and Team ID |
| Gatekeeper trust | Rejected | Accepted after notarization (and stapling for offline checks); un-notarized Developer ID builds are also rejected by modern macOS |
| Notarizable | No | Yes, after hardened runtime and secure timestamp |
| Distribution purpose | Local development and CI development artifacts | Distribution outside the Mac App Store |
| Designated requirement | Hash/CDHash based | Certificate/Team based |

A **Developer ID Installer** certificate signs `.pkg` installer packages.
SigilNest distributes a `.app` inside `.zip` and `.dmg` archives (no `.pkg`),
so a future release-signing flow would use Developer ID Application for the
app. Obtaining either certificate requires an Apple Developer Program
membership; none exists in this project's CI or repository today.

### Hardened runtime and entitlements

The hardened runtime (`codesign --options runtime`) enables runtime
protections such as library validation and restrictions on dynamic linker
environment variables. Apple requires it for notarization. Entitlements are
signed plist entries that selectively relax runtime restrictions (for
example, JIT-related entitlements); they should be minimal and justified.
Current ad-hoc builds pass neither option and embed no entitlements.
`verify-signature.sh` inspects `codesign -d --entitlements :-` and treats any
entitlement entry as an unexpected failure for this milestone. Entitlement
needs for a future hardened-runtime build have not been evaluated and are not
claimed here.

### Notarization and stapling

Notarization is Apple's automated malware scan of software signed with a
Developer ID certificate. The documented high-level workflow is:

1. Sign nested code and the app with a Developer ID Application identity,
   hardened runtime (`--options runtime`), an appropriate secure timestamp
   (`--timestamp`), and any audited entitlements.
2. Submit an archive accepted by the notary service (zip, dmg, or pkg) with
   `xcrun notarytool submit <archive> --keychain-profile <profile> --wait`
   (alternatively API-key or Apple ID credentials). Credentials must be
   provisioned securely outside the repository; none exist here.
3. Staple the notarization ticket to the distributed artifact with
   `xcrun stapler staple <app-or-dmg>` and validate it with `xcrun stapler
   validate`. The stapler does not staple zip archives: for a zip, the
   enclosed `.app` must be stapled before creating the zip, or a DMG can be
   submitted and stapled itself.
4. Recompute checksums after all signing and stapling, because those steps
   modify the signed artifacts.

None of these steps are implemented or attempted in M4.4.3. Submitting to
Apple's service requires an Apple account and credentials, both intentionally
absent.

### Gatekeeper and `spctl`

Gatekeeper assesses apps that carry the `com.apple.quarantine` attribute
(typically set by browsers/downloads) when launched, and `spctl --assess`
exposes the same assessment. An ad-hoc signed, unnotarized app is rejected,
usually with `source=no usable signature`; a Developer ID app that has not
been notarized is also rejected on current macOS versions. Rejection by
`spctl` is **expected** for M4.4.3 and is recorded by `verify-signature.sh` as
an `[INFO]` line only; it never fails CI.

This project does not disable Gatekeeper or SIP, does not clear
`com.apple.quarantine` with `xattr`, and does not instruct users to do so. The
supported remedy for distribution trust is Developer ID signing plus
notarization, not a security bypass. Locally built bundles are development
artifacts; downloaded or transferred copies that acquire quarantine are
expected to be blocked or warned about until release signing exists.

## Scripts and pipeline position

The macOS pipeline order fixed by the milestone contract is:

```text
build-app.sh -> verify-bundle.sh (unsigned) -> sign-app.sh
  -> verify-signature.sh -> verify-bundle.sh (signed)
  -> build-zip.sh / build-dmg.sh -> ... -> build-checksums.sh (last)
```

Signing changes `Contents/MacOS/sigilnest` and adds
`Contents/_CodeSignature/CodeResources`, so it must happen after the unsigned
bundle is built and verified, before packaging, and checksums must be
generated after all packaging.

### `scripts/macos/sign-app.sh`

```bash
scripts/macos/sign-app.sh <SigilNest.app> [--identity -] [options]
```

- Validates `Contents/Info.plist` (`CFBundleIdentifier`,
  `CFBundleExecutable`) and the executable `Contents/MacOS/sigilnest`.
- Inventories Mach-O files under `Contents/` using `file`; fails on unexpected
  nested Mach-O unless `--allow-extra-nested` is given.
- Signs extra nested Mach-O files first (if explicitly allowed), then signs
  the bundle with:

  ```bash
  codesign --force --sign "$id" \
    --identifier com.sigilnest.launcher --timestamp=none SigilNest.app
  ```

- Default identity is `-` (ad-hoc). Any non-ad-hoc `--identity` value is
  rejected unless `--allow-custom-identity` is also passed (a future
  release-signing hook; never used by CI, and never requires credentials to
  be provided by this script). Custom identities are outside the M4.4.3
  verification contract: `verify-signature.sh` still requires
  `Signature=adhoc`.
- Verifies immediately with `codesign --verify --strict --verbose=2` on the
  bundle and on `Contents/MacOS/sigilnest`, parses `Identifier` and
  `Signature`, and prints a summary such as:

  ```text
  signed=<app> identity=adhoc identifier=com.sigilnest.launcher
  ```

- Uses a unique temporary directory (`macos_mktemp_dir`) removed by an `EXIT`
  trap. It does not modify quarantine attributes, Gatekeeper, or SIP.

### `scripts/macos/verify-signature.sh`

```bash
scripts/macos/verify-signature.sh <SigilNest.app> [--report <path>]
```

Read-only with respect to the app bundle, so it works on a read-only mounted
DMG volume. It reports `[PASS]`, `[FAIL]`, `[INFO]`, and `[SKIP]` lines and a
single summary line, and writes the same content atomically (temporary file
in the report directory followed by rename) when `--report` is given.

Checks performed:

| Check | Command / rule | Failure behavior |
| --- | --- | --- |
| Bundle strict verification | `codesign --verify --strict --verbose=2 <app>` | `[FAIL]` if non-zero; covers sealed resources such as `Contents/Resources` and `Info.plist` |
| Main executable verification | `codesign --verify --strict --verbose=2 <app>/Contents/MacOS/sigilnest` | `[FAIL]` if non-zero |
| Extra nested Mach-O verification | Inventory with `file`; strict verify each extra Mach-O file independently | `[FAIL]` if any signature is missing/invalid |
| Bundle identifier | `codesign --display --verbose=4 <app>` must show `Identifier=com.sigilnest.launcher` | `[FAIL]` on mismatch or missing metadata |
| Signature type | Metadata must show `Signature=adhoc` | `[FAIL]` otherwise (this milestone produces ad-hoc builds only) |
| CDHash | Metadata must include a well-formed hex `CDHash=` | `[FAIL]` if missing/malformed; value reported |
| Entitlements | `codesign -d --entitlements :- <app>` must have no `<key>` entries | `[FAIL]` if any entitlement entries exist |
| Gatekeeper assessment | `spctl --assess --type execute --verbose=4 <app>` | `[INFO]` only; rejection expected and never fails CI |

Exit status is non-zero when any `[FAIL]` is recorded. The summary includes
the observed identifier, signature type, CDHash, and `spctl` token:

```text
macos signature summary: PASS=... FAIL=0 INFO=... SKIP=... identifier=com.sigilnest.launcher signature=adhoc cdhash=<hex> spctl=rejected
```

## What CI verifies and what it does not

The hosted macOS runners for this milestone are `macos-26` (arm64) and
`macos-26-intel` (x86_64); real `codesign`, `plutil`, `file`, and `spctl`
execution happens there once the workflow is integrated by the lead. Actual
CI run outcomes are recorded in `docs/CI.md`. On Linux only syntax (`bash -n`)
and static/simulated checks are possible.

| Area | Verified in CI / scripts | Not verified in M4.4.3 |
| --- | --- | --- |
| Ad-hoc signature validity | `codesign --verify --strict --verbose=2` on bundle and main executable | Gatekeeper acceptance (expected rejection) |
| Metadata | `Identifier=com.sigilnest.launcher`, `Signature=adhoc`, CDHash presence | Developer ID certificate chain or Team ID (none exist) |
| Entitlements | No entitlement entries (`codesign -d --entitlements :-`) | Hardened-runtime behavior or entitlement needs (not enabled) |
| Nested code | Inventory rejects unexpected nested Mach-O; extras verified individually if allowed | Framework/nested-bundle signing (no such code exists today) |
| Notarization | Not attempted | Apple notary submission, ticket stapling, `stapler validate` |
| Gatekeeper | `spctl --assess` recorded informational, expected rejected | Real Finder launch of a quarantined download / physical Gatekeeper UI |
| Archive preservation | ZIP/DMG scripts use `ditto`/`hdiutil` to preserve bundle metadata (owned by the ZIP/DMG scripts); rerun the strict verification commands above on extracted or mounted copies | `verify-signature.sh` itself is not invoked on packaged archives; physical Gatekeeper assessment is not verified |
| Keychain ACLs | Not exercised by these scripts | CDHash/ACL prompt behavior after rebuild/update (documented expectation only; keychain tests use a disposable keychain) |

`spctl --assess` rejection is never treated as a script error; a future
release-signing milestone must add real notarization verification before
making Gatekeeper acceptance a gate.

## Keychain ACL implications

SigilNest stores refresh and access tokens in the macOS Keychain through the
`keyring` crate (see `docs/AUTHENTICATION.md`). macOS Keychain ACLs remember
the code identity of applications permitted to access an item. That identity
is the app's **designated requirement**:

- For an **ad-hoc** signature, the designated requirement is based on the
  build's code hash (CDHash), not on a certificate or Team ID.
- The **same signed bundle** copied or relocated to another directory keeps
  its CDHash, so relocation alone does not change its code identity.
- A **rebuild, re-sign, or update** produces a new CDHash. Existing Keychain
  ACL entries no longer match that new identity, so macOS may display a
  Keychain access prompt (or require the user to approve access again) after
  installing the rebuilt app. This is expected behavior of ad-hoc signing, not
  a launcher bug; it is documented here from Apple's code-signing/Keychain
  model and is not physically verified in this milestone.
- A future **Developer ID** signature has a certificate/Team-based designated
  requirement that remains stable across rebuilds signed by the same team,
  reducing these prompts. That is a benefit of the future release-signing
  integration, not a current property.

Do not instruct users to weaken Keychain or Gatekeeper security to avoid
prompts. Keychain tests in this repository (`scripts/macos/test-keychain.sh`)
use a disposable temporary Keychain with synthetic values and restore the
default Keychain; they do not verify live ACL prompt behavior for the
distributed app.

## Verification commands (manual, on macOS)

```bash
# Strict signature and sealed-resource verification:
codesign --verify --strict --verbose=2 SigilNest.app
codesign --verify --strict --verbose=2 SigilNest.app/Contents/MacOS/sigilnest

# Metadata: Identifier, Signature=adhoc, CDHash, TeamIdentifier:
codesign --display --verbose=4 SigilNest.app
# Equivalent display command:
codesign -dv --verbose=4 SigilNest.app

# Entitlements (expected empty for M4.4.3):
codesign -d --entitlements :- SigilNest.app

# Gatekeeper assessment (expected rejected for ad-hoc/unnotarized):
spctl --assess --type execute --verbose=4 SigilNest.app

# Scripted verification with an atomic report:
scripts/macos/verify-signature.sh SigilNest.app \
  --report /tmp/sigilnest-signature-report.txt
```

After extracting a ZIP or packaging a DMG (on macOS CI, using the scripts in
`scripts/macos/`), the same `codesign --verify --strict --verbose=2` command
should be run against the extracted `SigilNest.app` to confirm the signature
survived packaging.

## Future release signing integration (not implemented)

**Nothing in this section is enabled.** Adding certificates, private keys,
notary credentials, signing secrets, or workflow changes requires explicit
project-owner approval. No Apple account, certificate, private key, notary
profile, or secret is present in the repository or CI, and none was created
or used for M4.4.3.

Prerequisites an owner would need to supply and approve:

1. An Apple Developer Program membership and a **Developer ID Application**
   certificate with its private key (and a Developer ID Installer certificate
   only if `.pkg` installers are introduced).
2. Notarization credentials for `xcrun notarytool`: an App Store Connect API
   key, or an Apple ID app-specific password plus Team ID, or a notarytool
   keychain profile stored on the signing host. These are secrets and must be
   supplied through the CI secret store or a dedicated signing host; they must
   never be committed to the repository or echoed in logs.
3. A decision on whether notarization is submitted for the app archive
   (requiring stapling the `.app` before zipping) and/or the DMG (stapling the
   DMG), plus where in the pipeline it runs.

Expected implementation changes once approved (these are integration points,
not current behavior):

- `sign-app.sh`: allow the real identity through the existing `--identity`
  hook (`--allow-custom-identity` currently gates it), replace
  `--timestamp=none` with a secure timestamp (`--timestamp`), evaluate and
  pass `--options runtime` (hardened runtime), and add audited entitlements
  if required. Nested frameworks/helpers must be signed as bundles inside-out;
  the current `--allow-extra-nested` path only signs bare Mach-O files.
- `verify-signature.sh`: the current script intentionally fails unless
  `Signature=adhoc` and no entitlements are present. A release mode would
  need to require the Developer ID Application identity, expected Team ID,
  hardened runtime flag, secure timestamp, expected entitlements, and
  notarization/stapling evidence. Gatekeeper `spctl` acceptance can become a
  required check only after notarization and stapling are verified on a clean
  Mac.
- Pipeline: sign before packaging, notarize the chosen archive, staple the
  `.app` and/or `.dmg`, verify with `xcrun stapler validate` and
  `spctl --assess`, then rebuild final ZIP/DMG artifacts as needed and
  recompute all SHA-256 checksum files last. The workflow change itself
  requires owner approval and must keep secrets out of fork/PR contexts.
- Keychain: re-test ACL behavior with the Developer ID-signed build (expected
  to reduce prompts because the designated requirement becomes
  certificate/Team based) and document observed results.

Illustrative future commands (not run by this repository, no credentials
present):

```bash
codesign --force --sign "Developer ID Application: <TEAM>" \
  --identifier com.sigilnest.launcher --options runtime --timestamp \
  --entitlements <audited-entitlements.plist> SigilNest.app
xcrun notarytool submit SigilNest-<version>-macos-<arch>.dmg \
  --keychain-profile <profile> --wait
xcrun stapler staple SigilNest-<version>-macos-<arch>.dmg
xcrun stapler validate SigilNest-<version>-macos-<arch>.dmg
spctl --assess --type execute --verbose=4 SigilNest.app
```

## Limitations and unverified items

- Ad-hoc development signing only: no authenticity, no Gatekeeper trust, no
  notarization, no hardened runtime, no Developer ID, and no secure timestamp.
- Ad-hoc signatures cannot be notarized; users must not be advised to disable
  Gatekeeper/SIP or remove quarantine attributes.
- The scripts were validated on Linux with `bash -n` and stub-tool logic
  tests; real macOS `codesign`, `plutil`, `file`, and `spctl` behavior is
  exercised only by hosted macOS CI once the workflow is integrated, and
  hosted results must be recorded from actual runs (see `docs/CI.md`).
- Keychain ACL/CDHash prompt behavior after rebuild/relocation is documented
  from Apple's model and public observations; it is not physically verified
  in this milestone.
- Physical Gatekeeper UI wording and behavior vary by macOS version and
  quarantine origin and are not claimed as verified.
- No Apple account, developer certificate, private key, notary credentials,
  or signing secret was created or required.
