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
3. Install Rust 1.101.0 (the observed stable release used for this CI round,
   pinned for reproducibility) via `dtolnay/rust-toolchain` with `rustfmt` and
   `clippy`. The separate MSRV job uses 1.95 exactly. Local verification may
   also use the workstation default 1.99/1.101 toolchains.
4. Restore Cargo cache via `Swatinem/rust-cache` (key includes matrix name,
   target, lockfile hash; cache writes only on `refs/heads/main`).
5. On Linux only, install verified build packages:
   `pkg-config libfontconfig1-dev libfreetype-dev libxkbcommon-dev
   libwayland-dev libx11-dev libxcursor-dev libxrandr-dev libxi-dev
   libgl1-mesa-dev` using apt. Slint/fontique links fontconfig on Linux, so
   the fontconfig/freetype development packages are required for build and
   the corresponding runtime libraries are required to run the binary.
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
- No hosted rerun has executed yet (the first hosted run failed before tests as
  documented above). Local verification after fixes: Rust 1.101.0
  `fmt`/`clippy --all-targets -D warnings`/61 unit + 30 CLI tests/release
  build pass; Rust 1.95 `cargo check --locked --all-targets` passes.
- macOS and Windows integration-test fixtures were additionally audited for
  path separators/Toml escaping (migration path assertions use TOML escaping,
  process CWD comparison canonicalizes captured paths, and the keyring
  migration fixture is no longer Unix-gated); native smoke macOS harness now
  uses `/usr/libexec/java_home` discovery when Java is not on `PATH`.
- Local cross-target `cargo check` attempts for Windows/macOS were blocked by
  missing target C/SDK headers/toolchains (not claimed as compile-only success).


## First hosted CI run findings and fixes (run 52318337683)

The first hosted run exposed environment/dependency issues that local Linux
with preinstalled desktop libraries did not:

| Job(s) | Failure | Root cause | Fix |
| --- | --- | --- | --- |
| `linux-x86_64`, `linux-aarch64` | Run Clippy | `yeslogic-fontconfig-sys` could not find `fontconfig` via pkg-config on clean Ubuntu runners | Added `pkg-config libfontconfig1-dev libfreetype-dev` to both Linux apt install steps (platform + MSRV jobs). |
| `windows-x86_64`, `windows-aarch64` | Run Clippy | Rust 1.101 Clippy flagged Windows-only `never_loop`/`unreachable` in tar symlink processing and `permissions_set_readonly_false` in the Windows-only readonly-clearing helper | Cfg-gated pending symlink processing to Unix with an explicit non-Unix no-op; documented targeted allow for the Windows-only read-only clear after confirming it cannot run on Unix. |
| `macos-aarch64`, `macos-x86_64` | Run Clippy | Linux-only `run_sigilnest_netns` test helper was dead code on macOS with `-D warnings` | Marked the helper `#[cfg(target_os = "linux")]` alongside its test. |
| `msrv-1.95` | Check MSRV compilation | Locked `parlance 0.1.2` (transitive via Slint/fontique) requires rustc 1.96; `0.1.1` requires 1.88 and satisfies the same `^0.1` range | `cargo update -p parlance --precise 0.1.1`; `Cargo.lock` updated. Verified locally with `cargo +1.95.0 check --locked --all-targets`. MSRV remains 1.95. |

The workflow's stable toolchain is now pinned to `1.101.0` so the exact
toolchain that produced these lints is reproducible.

## Second hosted CI run (run 52323605277, commit 613e6d93)

Outcome: **msrv-1.95, linux-x86_64, and linux-aarch64 passed completely**
(including tests, debug/release builds, native smoke, packaging, and artifact
upload). Windows x86_64/ARM64 and macOS ARM64/Intel failed in `Run Rust and
CLI tests` before integration tests/builds:

| Job(s) | Failing tests | Root cause | Fix |
| --- | --- | --- | --- |
| `windows-x86_64`, `windows-aarch64` | `native::fs::tests::writes_and_overwrites_atomically`, `native::platform::tests::walks_java_candidates_in_nested_roots`, `gui::tests::headless_gui_smoke_test`, `native::ui::tests::reports_sink_activity` | Tests compared Windows backslash paths with forward-slash literals; GUI shortcut assertion expected Linux `[Desktop Entry]` on Windows; the GUI test holding the UI lock panicked, poisoning the mutex for the UI test. | Build expected paths with `Path::join` components; make GUI shortcut assertion platform-specific; recover poisoned test lock; escape TOML paths in GUI config assertions. |
| `macos-aarch64`, `macos-x86_64` | `gui::tests::headless_gui_smoke_test`, `native::ui::tests::reports_sink_activity` | Host passes Minecraft-normalized `osx` for macOS, but `instance::create_shortcut`/extension accepted only `macos`, so GUI shortcut creation failed on macOS; UI test lock was poisoned by the first panic. | Normalize `osx` to `macos` in Rune shortcut creation/extension and add Rune regression self-test; make GUI shortcut assertion platform-specific; recover poisoned test locks. |

Additional portability fixes for integration fixtures (not reached in the
failed jobs yet): Windows TOML escaping for migration/GUI path assertions,
canonicalized process CWD comparison, un-gated keyring migration fixture on
Windows/macOS, and native smoke Java discovery falls back to
`/usr/libexec/java_home` when a stub `java` is unusable.

Local verification after these fixes: Rust 1.101.0 fmt/Clippy all targets/
61 unit + 30 CLI tests/debug+release builds/Rune self-test 228 checks pass;
Rust 1.95 `cargo check --locked --all-targets` passes; Linux native smoke
passes (26 pass, 1 optional GUI skip without display); actionlint, ShellCheck,
PowerShell parser, YAML and bash syntax pass. Hosted rerun remains pending
owner approval/push; do not mark Windows/macOS CI green until observed.

## Third hosted CI run (run 52329588171, commit 3a0358b5)

Outcome: **msrv-1.95, linux-x86_64, and linux-aarch64 passed completely**;
Windows x86_64/ARM64 and macOS ARM64/Intel failed. Linux artifacts uploaded:
`sigilnest-linux-x86_64-ci.tar.gz` (16,883,081 bytes) and
`sigilnest-linux-aarch64-ci.tar.gz` (16,194,474 bytes).

| Job(s) | Failing tests | Root cause | Fix |
| --- | --- | --- | --- |
| `windows-x86_64`, `windows-aarch64` | `gui::tests::headless_gui_smoke_test` | Windows config TOML uses single-quoted literal strings for backslash paths (`java_path = 'C:\...'`); assertion only checked doubled-backslash basic strings. | Shared `toml_contains_value` helper accepts both escaped basic and literal TOML string forms in GUI and CLI tests; production config remains valid TOML. |
| `macos-aarch64`, `macos-x86_64` | 17 CLI integration tests (all fixture install/auth/launch tests) | Fixture version includes `osx:only:1` rule library intentionally unroutable on Linux; macOS correctly selects it, so installs failed HTTP 404 and managed-file count differs. Mock fixture/auth servers also used single accept threads that terminated on transient accept errors and serialized handlers. | Serve a matching SHA-1/size `x.jar` route and assert platform-specific presence/count; mock servers spawn per-connection handler threads and continue past transient accept errors. |

Local validation after fixes: Rust 1.101.0 fmt, Clippy all targets,
61 unit + 30 CLI tests, Rune self-test 228 checks, and Rust 1.95
`cargo check --locked --all-targets` pass. Hosted rerun awaits owner
approval/push; do not mark Windows/macOS CI green until observed.

**Hosted GitHub Actions execution status: runs observed, not yet green.**
Run `52318337683` failed Clippy/MSRV; run `52323605277` passed Linux x86_64/
ARM64 and MSRV after fixes; run `52329588171` again passed Linux x86_64/ARM64
and MSRV, while Windows failed a GUI TOML-path assertion and macOS failed
integration fixtures/mock servers. Third-round fixes are committed locally and
await owner push/approval; do not mark Windows/macOS CI green until a hosted
rerun passes.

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
