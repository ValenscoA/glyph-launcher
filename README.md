# Glyph Launcher

Glyph is a Rune-first Minecraft launcher with a minimal Rust host, inspired by [PrismLauncher](https://github.com/PrismLauncher/PrismLauncher). Launcher workflows are written in the [Rune programming language](https://github.com/rune-rs/rune) (`0.14.2`); Rust exists only for VM hosting and native OS/security primitives.

> Status: M1 CLI proof of concept audited; M2 Microsoft authentication, OS keyring storage, and account management implemented and verified with local fixtures plus the real OS keyring on Linux; M3 Slint GUI, instance management/settings, quick play, and redacted launch log viewer implemented and verified on Linux (2026-12-27). Interactive sign-in with a registered Microsoft application and a real authenticated Minecraft launch have not been performed yet; mod loaders, modpacks, and extension permissions remain future milestones. See [docs/AUDIT-M1.md](docs/AUDIT-M1.md), [ROADMAP.md](ROADMAP.md), and the authentication section below.

## Documentation

- [docs/RESEARCH.md](docs/RESEARCH.md): verified Rune `0.14.2` capabilities and limitations, PrismLauncher architecture and licensing, live Minecraft metadata findings, GUI framework evaluation, and the Rune/Rust boundary matrix.
- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md): architectural decisions, module map, native API contract, on-disk layout, security model, and testing strategy.
- [docs/AUDIT-M1.md](docs/AUDIT-M1.md): post-M1 engineering audit with Rune/Rust measurements, severity-ranked findings, remediation status, Java compatibility matrix, licensing verification, and residual debt.
- [AGENTS.md](AGENTS.md): persistent constraints for coding agents.
- [ROADMAP.md](ROADMAP.md): incremental milestones with acceptance criteria.

## Repository layout

```text
rune/          Launcher logic written in Rune (CLI, GUI protocol, rules, metadata, downloads, instances, installer/launch flows, launch args)
ui/main.slint  Slint declarative interface (presentation and view-model properties only)
src/gui.rs     Slint host bridge: worker Rune VM, JSON requests/responses, redacted event/log projection
src/host.rs    Rust host: Rune context, source loading, VM execution, host info, tracing, GUI dispatch
src/native/    Minimal native modules installed as glyph::* into Rune
tests/         CLI integration tests and headless GUI smoke coverage
docs/          Research and architecture documents
```

## Build and run

Requirements: Rust `1.95+` (verified with `1.99.1`; Slint `1.19.1` requires 1.95), a Java runtime for launching/probing (verified with OpenJDK 25.0.5.1, OpenJDK 21.0.13.1, Temurin 17.0.21.1+2, and Temurin 8u514-b01), and an OS credential store for authentication (Linux Secret Service over D-Bus, macOS Keychain, or Windows Credential Manager).

```sh
cargo build
./target/debug/glyph --help
./target/debug/glyph self-test
./target/debug/glyph gui
cargo test
```

The binary locates `rune/main.rn` explicitly via `GLYPH_RUNE_DIR` or `--rune-dir`, or from executable-relative installation locations (and the compile-time repository path in debug builds). The current working directory is never searched.

## Verification status (2026-12-27, Linux x86_64)

Run after the last code edit:

- `cargo fmt --check` and `cargo clippy --all-targets -- -D warnings`: pass.
- `cargo test`: 37 Rust unit tests (native primitives, audit fixes, OS keyring, GUI headless smoke test) and 12 offline CLI integration tests pass. Coverage includes audit fixes, OS keyring backend/test backend, device-code authentication against a local fixture, account selection/logout/refresh, instance CRUD/settings, quick-play args, Java set/auto, GUI protocol actions, redacted launch logs, and a headless Slint button-driven smoke test exercising instance copy, version filtering, instance/global settings, log loading, delete, and cancellation state.
- `glyph self-test`: 109 checks passed, including rules/metadata/launch/config, M2 parsing/account tests, and M3 quick-play, legacy server fallback, instance copy/import/delete/settings, and config update checks.
- GUI verification on Linux (Hyprland/Wayland, software renderer): `glyph gui --data-dir <path>` opened a real 1200x800 Slint window with no stderr; captured window screenshots verified the rendered window, theme palette, Instances tab, sidebar/list state, and import form. Headless GUI tests use `i-slint-backend-testing` and exercise the tab/callback paths; `cargo check --release` passes.
- Live Mojang install (`GLYPH_DATA_DIR=/tmp/glyph-e2e ./target/debug/glyph install 26.4.1 --instance latest`): 70 base files (121 MiB) and 5,404 asset objects (462 MiB) downloaded; OpenJDK 25 selected; `glyph verify latest` reported `Verified 5474 / 5474 managed file(s)`; replay install downloaded 0 files and verified all cached files.
- `glyph plan latest`: produced the Java 25 command with `default-user-jvm` flags, logging configuration, natives/library paths, classpath, main class, and redacted session placeholders. `glyph launch latest` without a session failed closed with exit code 1. `glyph process-test` ran `java -version` through Rune and exited 0. Dry-run with a dummy session printed `<redacted>` and did not contain the dummy token.
- Representative version matrix (live, installed): `1.12.2` (Temurin 8) verified `1327/1327`, `1.20.4` (Temurin 17) `3845/3845`, `1.21.1` (OpenJDK 21) `3949/3949`, and `26.4.1` (OpenJDK 25) `5474/5474`; `plan` and `process-test` exited 0 for all four with no unresolved placeholders or token leaks. See `docs/AUDIT-M1.md` §8.

Not yet verified:

- Interactive Microsoft device-code sign-in with a real registered/approved application and a real authenticated Minecraft launch/in-game login. The full flow is verified against a local HTTP fixture and the OS keyring path is verified with a roundtrip on this machine, but no real Minecraft account/client ID was used; the launch process path is also verified with a stub-Java test. See the M2 authentication section for registration and approval instructions.
- Windows/macOS execution (code paths exist; only Linux was executed). Linux requires a running Secret Service provider for OS keyring access.
- Real authenticated Minecraft launch from the GUI remains dependent on the pending M2 interactive verification. Automated Java download is deferred to M4; M3's Java manager lists/probes local runtimes and selects global/per-instance Java.
- Mod loaders, modpacks, and extensions. Java 8 legacy argument/native compatibility is verified live with `1.12.2`; legacy `virtual` asset indexes remain unsupported.

## CLI (M1 + M2 + M3)

```text
glyph help
glyph version
glyph java [--java <path>] | java set <path> | java auto
glyph process-test [--java <path>]
glyph manifest [--refresh]
glyph versions [--all] [--type release|snapshot] [--limit N] [--refresh]
glyph install [version] [--instance <name>] [--java <path>] [--refresh]
glyph instances
glyph instance list
glyph instance create <name> --version <version> [--java <path>] [--refresh]
glyph instance import <name> --from <instance-directory>
glyph instance copy <source> <target>
glyph instance delete <name> --yes
glyph instance settings <name> [--java <path> | --auto-java] [--jvm-arg V ... | --clear-jvm-args] [--width N --height N | --clear-size]
glyph instance logs <name> [--bytes N]
glyph verify <instance>
glyph plan <instance> [--java <path>] [--width N --height N] [--server HOST:PORT | --world NAME]
glyph launch <instance> [--dry-run] [--java <path>] [--width N --height N] [--server HOST:PORT | --world NAME]
glyph gui [--data-dir <path>]
glyph login [--client-id <entra-app-id>]
glyph accounts [list | select <uuid|player name>]
glyph account [list | select <uuid|player name>]
glyph logout [<uuid|player name>] [--all]
glyph config [init]
glyph self-test
```

`glyph gui-dispatch '<json>'` is an internal/headless JSON action entrypoint used by GUI tests and automation; it invokes the same Rune GUI dispatcher as the window.

Global host/Rune options: `--rune-dir <path>` (host), `--data-dir <path>` (Rune). Data defaults to the platform user data directory for `Glyph`/`glyph` and can be overridden with `GLYPH_DATA_DIR`.

### Graphical interface and instance management (M3)

Run `glyph gui` (optionally with `--data-dir <path>`) on Linux/X11 or Wayland. The Slint window provides:

- **Instances:** sidebar list with create, copy, import (Glyph instance directory; PrismLauncher/modpack import is M5), delete with confirmation, selected-instance details, copy/import forms, and quick-play server or world fields.
- **Create:** instance name, optional Java path, cached/refreshable version picker with search and release-only filtering, and download/install progress through the shared Rune installer.
- **Java Manager:** discovered runtimes, custom path probing, set global Java, and set per-instance Java (compatible with the instance's required major); automatic JDK downloads are M4.
- **Settings:** per-instance Java/JVM args/window size and global manifest/resource URLs, client ID, global Java/JVM args, concurrency/retries/timeouts, and verify-on-launch.
- **Logs and tasks:** live task progress, cancellation, redacted preview/plan output, streaming launch output (tokens replaced by `<redacted>` before display or log persistence), and latest-log tail viewing.

All actions send JSON requests to the shared Rune dispatcher (`rune/gui.rn`); Rust only hosts Slint, forwards events/commands, and projects state. Real launch requires a stored active account from `glyph login` or the temporary environment-session override; GUI does not add an authentication bypass. Per-instance non-empty JVM args override global args; CLI `--java` overrides per-instance Java, which overrides global config Java. Quick play `--server` and `--world` are mutually exclusive; versions with metadata quick-play rules use `--quickPlayPath quickplay.log`, while legacy versions fall back to `--server`/`--port` for server joins and reject world quick play.

### Microsoft authentication and accounts (M2)

Glyph uses the OAuth 2.0 device authorization grant with the Microsoft identity platform (`consumers` tenant, scopes `XboxLive.signin XboxLive.offline_access`), then exchanges the Microsoft token through Xbox Live, XSTS (`rp://api.minecraftservices.com/`), and Minecraft Services. It verifies Minecraft entitlements and the player profile before storing an account.

**No Microsoft client ID is bundled.** Register your own application; do not reuse another launcher's client ID:

1. In the Microsoft Entra admin center, register a public-client app for personal Microsoft accounts (or accounts in any organizational directory and personal accounts). No client secret is needed.
2. Under Authentication, enable **Allow public client flows** (device code flow does not use a redirect URI). No Microsoft Graph permissions are required.
3. Applications created after May 2023 must request Minecraft Java Edition API access at <https://aka.ms/mce-reviewappid> and wait for Mojang approval before Minecraft Services accepts the XSTS token. See [Minecraft Help: Java Edition Game Service API Review or Application Process](https://help.minecraft.net/hc/en-us/articles/16254801392141).
4. Configure the Application (client) ID in one of: `microsoft_client_id = "..."` in `config.toml`, the `GLYPH_MICROSOFT_CLIENT_ID` environment variable, or `glyph login --client-id <id>`.

Then run:

```sh
glyph login
glyph accounts
glyph plan latest --dry-run
glyph launch latest
```

`glyph login` prints the Microsoft verification URL and a short user code; enter the code in a browser on any device. Glyph polls until approval, decline, expiry, or Ctrl+C cancellation, then completes Xbox Live, XSTS, Minecraft Services, entitlement, and profile verification. Refresh tokens and Minecraft access tokens are stored only in the OS keyring (service `glyph-launcher`, key `account:<uuid>`); `accounts.json` contains only non-secret profile/account metadata with owner-only permissions on Unix. Access tokens are refreshed before expiration; a revoked/expired refresh token marks the account as requiring re-authentication.

`glyph accounts` lists configured accounts and marks the active one; `glyph accounts select <uuid|player name>` changes the active account; `glyph logout [account]` removes the selected/active account's keyring credentials, and `glyph logout --all` removes all accounts. Real launches use the active account by default.

The device flow uses `https://login.microsoftonline.com/consumers/oauth2/v2.0/devicecode` and `/token`. XBL uses `https://user.auth.xboxlive.com/user/authenticate`; XSTS uses `https://xsts.auth.xboxlive.com/xsts/authorize`; Minecraft login uses `https://api.minecraftservices.com/launcher/login` (falling back to `/authentication/login_with_xbox` on 404/405); ownership uses `/entitlements/license?requestId=<v4 UUID>` (falling back to `/entitlements/mcstore`); profile uses `/minecraft/profile`.

### Temporary environment-session override

The M1 environment-session interface remains for automation/tests and takes precedence over stored accounts when complete. It requires:

| Variable | Required | Notes |
| --- | --- | --- |
| `GLYPH_MINECRAFT_ACCESS_TOKEN` | yes | Never logged; redacted in dry-run output. |
| `GLYPH_MINECRAFT_UUID` | yes | Player UUID. |
| `GLYPH_MINECRAFT_USERNAME` | yes | Player name. |
| `GLYPH_MINECRAFT_XUID` | no | Xbox user id; defaults to empty. |
| `GLYPH_MINECRAFT_USER_TYPE` | no | Defaults to `msa`. |
| `GLYPH_MINECRAFT_CLIENT_ID` | no | Defaults to empty. |

`glyph launch <instance> --dry-run` and `glyph plan <instance>` print the Java command with the access token redacted; dry-run/plan do not read or refresh keyring tokens when using a stored account. Real launches fail closed without either a stored active account or a complete environment session. Glyph strips `GLYPH_MINECRAFT_*` from child environments, but Minecraft itself requires the Minecraft access token as a Java argument, so it is visible in the process table. The token is never logged by Glyph.

`glyph process-test` verifies process launching separately by running the selected Java with `-version` through Rune and the native process bridge.

## Licensing

Glyph is licensed under `GPL-3.0-only` (see [LICENSE](LICENSE)), compatible with PrismLauncher (`GPL-3.0-only`) and Slint (`1.19.1`, used under its `GPL-3.0-only` licensing option). Rune is `MIT OR Apache-2.0`. Glyph is an independent implementation; no PrismLauncher source code is copied.

Minecraft is a trademark of Mojang Synergies AB. Glyph is not affiliated with Mojang, Microsoft, or the Prism Launcher project.
