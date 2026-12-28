# Continuous integration and CI development artifacts

## Workflow overview

`.github/workflows/ci.yml` is the only GitHub Actions workflow introduced in
M4.4.1. It is validation/build/development-artifact CI only; it does **not**
create releases, tags, certificates, or publish to a store.

Triggers:

- `pull_request` targeting `main`.
- `push` to `main`.
- `workflow_dispatch` manual runs.

Concurrency (`ci-<workflow>-<PR number or ref>`, cancel-in-progress) cancels
superseded runs for the same PR/branch. Documentation-only changes are not
filtered out: keeping the workflow triggers predictable avoids skipped
required checks. The full matrix is still expected to be reviewed when editing
docs; Cargo caching and `fail-fast: false` keep platform results visible.

## Jobs and runner mapping

All primary targets run natively on explicit GitHub-hosted labels (no paid
larger runners or self-hosted registration):

| Matrix name | Runner label | Rust target | Tier | Artifact archive |
| --- | --- | --- | --- | --- |
| `linux-x86_64` | `ubuntu-24.04` | `x86_64-unknown-linux-gnu` | primary | `sigilnest-linux-x86_64-ci.tar.gz` |
| `windows-x86_64` | `windows-2025` | `x86_64-pc-windows-msvc` | primary | `sigilnest-windows-x86_64-ci.zip` |
| `macos-aarch64` | `macos-26` | `aarch64-apple-darwin` | primary | `sigilnest-macos-aarch64-ci.tar.gz` |
| `macos-x86_64` | `macos-26-intel` | `x86_64-apple-darwin` | primary | `sigilnest-macos-x86_64-ci.tar.gz` |
| `linux-aarch64` | `ubuntu-24.04-arm` | `aarch64-unknown-linux-gnu` | secondary | `sigilnest-linux-aarch64-ci.tar.gz` |
| `windows-aarch64` | `windows-11-arm` | `aarch64-pc-windows-msvc` | secondary | `sigilnest-windows-aarch64-ci.zip` |

Runner labels were checked against the official
`actions/runner-images` README at implementation time. `macos-latest` is an
ARM64 label in that table; Intel macOS uses `macos-26-intel` explicitly. Do
not infer architecture from an OS-only label in future edits. Secondary runner
availability is account/repository dependent; if an owner account cannot use
`ubuntu-24.04-arm` or `windows-11-arm`, remove only that matrix entry and
record the gap rather than granting paid capacity.

A separate `msrv-1.95` job on `ubuntu-24.04` installs Rust 1.95 and runs
`cargo check --locked --all-targets`. This is an MSRV compile check, not a
link/release build.

## Required stages per platform job

1. Checkout with `persist-credentials: false`, `fetch-depth: 1`.
2. Print OS/architecture diagnostics (Bash on Unix, PowerShell on Windows).
3. Install stable Rust via `dtolnay/rust-toolchain` with `rustfmt` and
   `clippy`.
4. Restore Cargo cache via `Swatinem/rust-cache` (key includes matrix name,
   target, lockfile hash; cache writes only on `refs/heads/main`).
5. On Linux only, install verified build packages:
   `libxkbcommon-dev libwayland-dev libx11-dev libxcursor-dev libxrandr-dev
   libxi-dev libgl1-mesa-dev` using apt.
6. `cargo fmt --check`.
7. `cargo clippy --locked --all-targets -- -D warnings`.
8. `cargo test --locked` (Rust unit and CLI integration tests; fixtures only,
   no external network).
9. `cargo run --locked -- --data-dir .ci-selftest self-test`.
10. `cargo build --locked` (debug).
11. `cargo build --locked --release`.
12. Native smoke test:
    - Linux/macOS: `bash scripts/test-native-linux.sh target/release/sigilnest`
      or `scripts/test-native-macos.sh`.
    - Windows: `.\scripts\test-native-windows.ps1 -Binary .\target\release\sigilnest.exe`.
13. Package the CI artifact with
    `scripts/package-ci-artifact.sh` (Unix) or
    `scripts/package-ci-artifact.ps1` (Windows).
14. Upload the prebuilt archive as an artifact with `archive: false`
    (so Unix executable permissions remain inside the `.tar.gz` instead of
    being lost in GitHub's automatic zip), retention 14 days.
15. Append a concise job summary to `GITHUB_STEP_SUMMARY` (also on failure).

`Cargo.lock` is always used with `--locked`; CI never updates the lockfile.
Normal CI uses local fixtures/self-tests and never downloads Minecraft,
Adoptium JDKs, or loader artifacts from the internet. Native smoke tests may
use an already-installed Java probe if present and skip Java-dependent checks
when no JDK exists.

## Action pinning

Actions are pinned to immutable full commit SHAs checked from upstream
GitHub API/action metadata on 2026-12-28; release versions are recorded in
comments:

| Action | Release | Pinned commit |
| --- | --- | --- |
| `actions/checkout` | v7.0.1 | `3d3c42e5aac5ba805825da76410c181273ba90b1` |
| `actions/upload-artifact` | v7.0.2 | `cf430e030ddbb5b0abf93d22962f4752f3646cd9` |
| `dtolnay/rust-toolchain` | v1 (tracking) | `d915a31d3cb64096b97269d1c7dd6373c82e7d31` |
| `Swatinem/rust-cache` | v2.9.3 | `d1527c8f67ef9af357290475d4af4b0fab8f12e0` |

No other third-party actions are used. `dtolnay/rust-toolchain` is a
lightweight wrapper around rustup; its `v1` ref is pinned to a commit. If
the owner later wants a release-tag pin for that action, replace the SHA with
a verified tag commit and update this table; do not invent a SHA.

## Security model

- Top-level `permissions: contents: read`; no write scopes, no
  `pull_request_target`, no repository secrets, no production credentials.
- Pull request code runs only with the read-only `GITHUB_TOKEN`; checkout does
  not persist credentials.
- Rust caches are keyed by platform/target/toolchain/lockfile and saved only
  from `main`; fork PR caches cannot overwrite trusted branch caches.
- Workflow runs do not contain untrusted PR title/body/branch interpolation
  in shell steps. Matrix values and runner metadata are static/trusted.
- CI does not run live Microsoft authentication, downloaders, loaders, or
  real game files. Fixtures use mock tokens/keyring test directories.
- Artifacts include only the binary, `LICENSE`, `THIRD-PARTY.md`, the relevant
  testing guide, `build-info.txt` (commit/target/toolchain), and
  `SHA256SUMS`. They do not include user data, Minecraft files/assets, Java
  runtimes, credentials, private keys, signing certificates, or temporary
  test directories.
- Native smoke scripts isolate `HOME`/data/temp directories, avoid admin
  privileges, redact home/data/token paths in reports, and do not disable
  security controls.

## Artifact contents and names

Each artifact is a single downloadable archive (artifact name equals the
archive filename because `archive: false` is required to preserve Unix mode
bits):

```text
sigilnest-<platform>-<arch>-ci.tar.gz   (Linux/macOS)
sigilnest-windows-<arch>-ci.zip         (Windows)
```

Inside:

```text
sigilnest or sigilnest.exe
LICENSE
THIRD-PARTY.md
TESTING-<PLATFORM>.md
scripts/  (platform native smoke entrypoint; Unix shared lib)
build-info.txt
SHA256SUMS
```

Rune sources and Slint UI/assets are embedded in the binary, so there is no
separate Rune/UI resource directory to copy. Artifacts are **development CI
artifacts**, not official releases; they are unsigned and retained for 14
days.

## Local validation status

Validated locally on Linux:

- `actionlint .github/workflows/ci.yml` (v1.7.12 static binary) — pass.
- `shellcheck` (v0.12.0) on the Unix smoke/package scripts — pass.
- `bash -n` syntax checks — pass.
- `python3 -c 'import yaml; ...'` YAML parse — pass.
- Local execution of `scripts/test-native-linux.sh` against the release binary
  and local execution of `scripts/package-ci-artifact.sh` — see final report
  in M4.4.1/`docs/CROSS_PLATFORM.md`.
- PowerShell syntax was validated with PowerShell 7.7.1's
  `System.Management.Automation.Language.Parser` on both `.ps1` scripts — pass.
- `scripts/test-native-linux.sh --gui` passed all 27 checks in isolated
  headless Sway; `scripts/package-ci-artifact.sh` produced a Linux tar.gz
  whose extracted `SHA256SUMS` verified and whose binary/smoke script passed
  outside the repository.
- No hosted Windows/macOS/Linux GitHub runner has executed yet.
- Local cross-target `cargo check` attempts for Windows/macOS were blocked by
  missing target C/SDK headers/toolchains (not claimed as compile-only success).

**Hosted GitHub Actions execution status: NOT RUN.** Pushing is intentionally
not performed in M4.4.1; do not mark CI passed until the owner pushes and
observes every primary/secondary job result.

## Owner commands

Push the local commits (after reviewing the diff):

```bash
git push origin main
```

Trigger a manual run (choose the main branch):

```bash
gh workflow run ci.yml --ref main
```

List runs and watch the latest:

```bash
gh run list --workflow ci.yml --limit 10
gh run watch
```

Open a run in the browser or view a failed job log:

```bash
gh run view <run-id> --web
gh run view <run-id> --log-failed
gh run view <run-id> --log
```

Download one artifact (artifact name includes archive extension):

```bash
gh run download <run-id> -n sigilnest-windows-x86_64-ci.zip -D ./artifacts
gh run download <run-id> -n sigilnest-macos-aarch64-ci.tar.gz -D ./artifacts
gh run download <run-id> -n sigilnest-macos-x86_64-ci.tar.gz -D ./artifacts
gh run download <run-id> -n sigilnest-linux-x86_64-ci.tar.gz -D ./artifacts
gh run download <run-id> -n sigilnest-linux-aarch64-ci.tar.gz -D ./artifacts
gh run download <run-id> -n sigilnest-windows-aarch64-ci.zip -D ./artifacts
```

Or download all artifacts for a run:

```bash
gh run download <run-id> -D ./artifacts
```

Rerun failed jobs only (after fixing or for transient failures):

```bash
gh run rerun <run-id> --failed
```

Rerun the whole workflow manually if needed:

```bash
gh workflow run ci.yml --ref main
```

For a manual dispatch on a topic branch, use `--ref <branch>` and merge only
after reviewing results. The owner should return the `gh run view --log-failed`
output (redact any accidental personal path) and the native smoke report file
for failures.
