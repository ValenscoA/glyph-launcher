# Glyph Launcher

Glyph is a Rune-first Minecraft launcher with a minimal Rust host, inspired by [PrismLauncher](https://github.com/PrismLauncher/PrismLauncher). Launcher workflows are written in the [Rune programming language](https://github.com/rune-rs/rune) (`0.14.2`); Rust exists only for VM hosting and native OS/security primitives.

> Status: M1 CLI proof of concept implemented, audited, and verified on Linux (2026-12-27). Microsoft authentication, GUI, mod loaders, modpacks, and extension permissions are not implemented yet. See [docs/AUDIT-M1.md](docs/AUDIT-M1.md), [ROADMAP.md](ROADMAP.md), and the verification status below.

## Documentation

- [docs/RESEARCH.md](docs/RESEARCH.md): verified Rune `0.14.2` capabilities and limitations, PrismLauncher architecture and licensing, live Minecraft metadata findings, GUI framework evaluation, and the Rune/Rust boundary matrix.
- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md): architectural decisions, module map, native API contract, on-disk layout, security model, and testing strategy.
- [docs/AUDIT-M1.md](docs/AUDIT-M1.md): post-M1 engineering audit with Rune/Rust measurements, severity-ranked findings, remediation status, Java compatibility matrix, licensing verification, and residual debt.
- [AGENTS.md](AGENTS.md): persistent constraints for coding agents.
- [ROADMAP.md](ROADMAP.md): incremental milestones with acceptance criteria.

## Repository layout

```text
rune/          Launcher logic written in Rune (CLI, rules, metadata, downloads, instances, launch)
src/host.rs    Rust host: Rune context, source loading, VM execution, host info, tracing
src/native/    Minimal native modules installed as glyph::* into Rune
tests/         CLI integration tests
docs/          Research and architecture documents
```

## Build and run

Requirements: Rust `1.89+` (verified with `1.99.1`) and a Java runtime for launching/probing (verified with OpenJDK 25.0.5.1, OpenJDK 21.0.13.1, Temurin 17.0.21.1+2, and Temurin 8u514-b01).

```sh
cargo build
./target/debug/glyph --help
./target/debug/glyph self-test
cargo test
```

The binary locates `rune/main.rn` explicitly via `GLYPH_RUNE_DIR` or `--rune-dir`, or from executable-relative installation locations (and the compile-time repository path in debug builds). The current working directory is never searched.

## Verification status (2026-12-27, Linux x86_64)

Run after the last code edit:

- `cargo fmt --check` and `cargo clippy --all-targets -- -D warnings`: pass.
- `cargo test`: 25 native unit tests and 8 offline CLI integration tests pass. Coverage includes SHA-1, atomic/exclusive writes, safe ZIP extraction/symlink/path checks, bounded HTTP requests, verified downloads, process timeouts and output limits, Java candidate walking, rule/version/substitution self-tests, cwd script-hijack rejection, version cache tamper repair and offline rejection, modern natives preservation/rollback, tampered asset recovery, failing Java probes, redacted plan output, fail-closed launch without a session, stub-Java launch execution, auth environment stripping, and child exit-code propagation.
- `glyph self-test`: 66 checks passed.
- Live Mojang install (`GLYPH_DATA_DIR=/tmp/glyph-e2e ./target/debug/glyph install 26.4.1 --instance latest`): 70 base files (121 MiB) and 5,404 asset objects (462 MiB) downloaded; OpenJDK 25 selected; `glyph verify latest` reported `Verified 5474 / 5474 managed file(s)`; replay install downloaded 0 files and verified all cached files.
- `glyph plan latest`: produced the Java 25 command with `default-user-jvm` flags, logging configuration, natives/library paths, classpath, main class, and redacted session placeholders. `glyph launch latest` without a session failed closed with exit code 1. `glyph process-test` ran `java -version` through Rune and exited 0. Dry-run with a dummy session printed `<redacted>` and did not contain the dummy token.
- Representative version matrix (live, installed): `1.12.2` (Temurin 8) verified `1327/1327`, `1.20.4` (Temurin 17) `3845/3845`, `1.21.1` (OpenJDK 21) `3949/3949`, and `26.4.1` (OpenJDK 25) `5474/5474`; `plan` and `process-test` exited 0 for all four with no unresolved placeholders or token leaks. See `docs/AUDIT-M1.md` §8.

Not yet verified:

- Real Mojang-authenticated Minecraft launch/in-game login. Microsoft authentication is M2; there was no valid session to use. The launch process path is covered by the stub-Java integration test.
- Windows/macOS execution (code paths exist; only Linux was executed).
- Mod loaders, modpacks, GUI, and extensions. Java 8 legacy argument/native compatibility is verified live with `1.12.2`; legacy `virtual` asset indexes remain unsupported.

## CLI (M1)

```text
glyph help
glyph version
glyph java [--java <path>]
glyph process-test [--java <path>]
glyph manifest [--refresh]
glyph versions [--all] [--type release|snapshot] [--limit N] [--refresh]
glyph install [version] [--instance <name>] [--java <path>] [--refresh]
glyph instances
glyph verify <instance>
glyph plan <instance> [--java <path>]
glyph launch <instance> [--dry-run] [--java <path>] [--width N --height N]
glyph config [init]
glyph self-test
```

Global host/Rune options: `--rune-dir <path>` (host), `--data-dir <path>` (Rune). Data defaults to the platform user data directory for `Glyph`/`glyph` and can be overridden with `GLYPH_DATA_DIR`.

### Authenticated launch (temporary M1 interface)

Microsoft authentication is not implemented. A real `glyph launch` requires an existing session supplied through environment variables:

| Variable | Required | Notes |
| --- | --- | --- |
| `GLYPH_MINECRAFT_ACCESS_TOKEN` | yes | Never logged; redacted in dry-run output. |
| `GLYPH_MINECRAFT_UUID` | yes | Player UUID. |
| `GLYPH_MINECRAFT_USERNAME` | yes | Player name. |
| `GLYPH_MINECRAFT_XUID` | no | Xbox user id; defaults to empty. |
| `GLYPH_MINECRAFT_USER_TYPE` | no | Defaults to `msa`. |
| `GLYPH_MINECRAFT_CLIENT_ID` | no | Defaults to empty. |

`glyph launch <instance> --dry-run` and `glyph plan <instance>` print the Java command with the access token redacted. Real launches fail closed without a complete session. Glyph strips `GLYPH_MINECRAFT_*` from child environments, but Minecraft itself requires the token as a Java argument, so it is visible in the process table. This is a temporary interface; M2 replaces it with Microsoft device-code auth and OS keyring storage.

`glyph process-test` verifies process launching separately by running the selected Java with `-version` through Rune and the native process bridge.

## Licensing

Glyph is licensed under `GPL-3.0-only` (see [LICENSE](LICENSE)), compatible with PrismLauncher (`GPL-3.0-only`) and the planned Slint GUI (`GPL-3.0-only` option). Rune is `MIT OR Apache-2.0`. Glyph is an independent implementation; no PrismLauncher source code is copied.

Minecraft is a trademark of Mojang Synergies AB. Glyph is not affiliated with Mojang, Microsoft, or the Prism Launcher project.
