# Glyph Launcher

Glyph is a Rune-first Minecraft launcher with a minimal Rust host, inspired by [PrismLauncher](https://github.com/PrismLauncher/PrismLauncher). Launcher workflows are written in the [Rune programming language](https://github.com/rune-rs/rune) (`0.14.2`); Rust exists only for VM hosting and native OS/security primitives.

> Status: M1 CLI proof of concept audited; M2 Microsoft authentication, OS keyring storage, and account management implemented and verified with local fixtures plus the real OS keyring on Linux; M3/M3.1 Slint launcher redesign, instance management/settings, quick play, redacted launch log viewer, instance export/shortcuts, and playtime/verification metadata implemented and verified on Linux (2026-12-27); M3.2 visual polish, light/dark/system themes, accent presets, optional translucent backdrop, custom instance icons, and cached skin-avatar previews implemented and verified on Linux (2026-12-28); M4.1 managed Java runtimes and M4.2 mod loader support (Fabric, Quilt, Forge, NeoForge, including legacy Forge formats) implemented and verified installation/launch-planning on Linux (2026-12-28). Interactive sign-in with a registered Microsoft application and a real authenticated Minecraft launch have not been performed yet; modpacks and extension permissions remain future milestones. See [docs/AUDIT-M1.md](docs/AUDIT-M1.md), [ROADMAP.md](ROADMAP.md), and the authentication section below.

## Documentation

- [docs/RESEARCH.md](docs/RESEARCH.md): verified Rune `0.14.2` capabilities and limitations, PrismLauncher architecture and licensing, live Minecraft metadata findings, GUI framework evaluation, and the Rune/Rust boundary matrix.
- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md): architectural decisions, module map, native API contract, on-disk layout, security model, and testing strategy.
- [docs/AUDIT-M1.md](docs/AUDIT-M1.md): post-M1 engineering audit with Rune/Rust measurements, severity-ranked findings, remediation status, Java compatibility matrix, licensing verification, and residual debt.
- [AGENTS.md](AGENTS.md): persistent constraints for coding agents.
- [ROADMAP.md](ROADMAP.md): incremental milestones with acceptance criteria.

## Repository layout

```text
rune/          Launcher logic written in Rune (CLI, GUI protocol, rules, metadata, downloads, instances, installer/launch flows, launch args)
ui/            Slint declarative interface: main window, theme/types, components, views, windows/dialogs, original SVG assets
src/gui.rs     Slint host bridge: worker Rune VM, JSON requests/responses, redacted event/log projection, presentation-only log layout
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

## Verification status (2026-12-28, Linux x86_64)

Run after the last code edit:

- `cargo fmt --check`, `cargo clippy --all-targets -- -D warnings`, and `cargo check --release`: pass.
- `cargo test`: 52 Rust unit tests (native primitives, audit fixes, OS keyring, GUI formatting, M3.2 appearance/icon/avatar helpers, M4.1 SHA-256/archive/Java and M4.2 bounded loader download/archive/stream-timeout helpers, headless GUI smoke test) and 15 offline CLI integration tests pass. Coverage includes audit fixes, OS keyring backend/test backend, device-code authentication against a local fixture (including non-HTTP verification-URI rejection), account selection/logout/refresh, profile skin metadata and bounded avatar caching, instance CRUD/settings/export/shortcut, custom instance icon validation/persistence, playtime metadata, quick-play args, Java set/auto, managed Temurin installation/checksum failure/repair/removal/auto-selection/lock handling, offline Fabric/Quilt and Forge/NeoForge fixtures (including legacy Forge installer formats, processor execution/rollback, inheritance merging, malicious metadata rejection, checksum failures, lock contention, loader removal/repair, GUI loader actions), GUI protocol actions (including appearance/icon persistence, avatar cache refresh, Java install/repair/remove, and invalid `open_url` rejection), redacted plan/launch logs, and a headless Slint smoke test. The smoke test drives real accessible buttons and Slint keyboard events (Ctrl+N/Ctrl+E/Ctrl+,, Escape), instance copy/import/export/shortcut/delete, version filtering, log preview/search/copy/color/wrap/bottom/clear, log redaction path, icon picker, instance/global settings, Dark/Light/System theme selection, accent presets, watermark/transparency toggles and persistence, cached avatar loading and fallback, avatar refresh action, managed Java selection/repair/removal/auto-install toggle, account menu selection/logout, login-dialog URL validation, and cancellation state.
- `glyph self-test`: 177 checks passed, including rules/metadata/launch/config, M2 parsing/account tests, M3 quick-play, legacy server fallback, instance copy/import/export/delete/settings/shortcut, playtime/verification metadata, UI preference validation, appearance defaults/validation/persistence (including `system`), instance icon validation/persistence, active profile skin selection and unsafe-URL rejection, avatar cache path validation, Adoptium metadata/URL validation, managed runtime marker/selection/path validation, loader repository config validation, Maven coordinate/version ordering, deterministic version inheritance/merge, legacy argument override, instance lock behavior, and device-response validation.
- GUI verification on Linux (Wayland): M3.2 headless Slint `i-slint-backend-testing` snapshots of 34 states across 1000x720, 1120x760, 1280x800, and 900x620 were visually inspected, including dark/light/accent main views, list view, editor log/version/settings, settings categories, menus, and dialogs; layout, typography, dialog, and spacing issues were fixed, and the temporary snapshot harness was removed. A light-translucent Wayland run confirmed transparent rounded corners and blended toolbar/surface pixels composited over the compositor background (no blur/vibrancy or screenshot blur). After M4.1 Java manager UI integration, `glyph gui --data-dir /tmp/glyph-m31-demo` again opened a focused frameless 1000x720 window in an isolated headless Sway compositor with empty stderr; `grim` captured the window. Temporary M4.2 software snapshots of the extended Create Instance dialog (loader chips, two-column version/loader picker, stable filter, busy status) and the editor Version section (Mod Loader controls and trust note) were inspected and the harness was removed. Final M4.2 `glyph gui --data-dir /tmp/glyph-m42-real` opened a focused frameless 1000x720 window in an isolated headless Sway Wayland compositor with empty stderr; `grim` captured the main view showing loader identity/version in the selected-instance panel. The headless Sway seat exposes no keyboard/pointer devices; Java manager controls and other callbacks are exercised in the headless Slint smoke test. The live Hyprland desktop was not touched.
- Real managed Java runtime tests (Linux x86_64, live Adoptium API): `glyph java install 21` downloaded and SHA-256-verified the 198 MiB Temurin `jdk-21.0.13.1+2` archive (454 extracted regular/symlink entries including safe internal legal-doc symlinks), installed `data_dir/java/21`, and `java -version` reported Temurin 21.0.13.1. Corrupting the installed `release` file produced `[managed, needs repair]`; `glyph java repair 21` re-downloaded and restored a healthy runtime; `glyph java set` selected the managed path and `glyph process-test` ran managed `java -version` exit 0; `glyph java remove 21` removed the directory and cleared the global override. A second live installation of Temurin `25.0.5.1+2` (134 MiB) also installed, executed, reported healthy, and removed successfully. Live Linux tests did not authenticate Minecraft.
- Real mod loader tests (Linux x86_64, live official Fabric/Quilt metadata, Forge/NeoForge Maven metadata, installer jars, and processor artifacts): Fabric `0.16.10` and Quilt `0.16.0` installed on Minecraft `1.21.1`; Forge `1.21.1-52.1.22` and NeoForge `21.1.269` installed on `1.21.1` with real Forge/NeoForge installer processors run by Java 21; legacy Forge `1.12.2-14.23.5.2864` and `1.7.10-10.13.4.1614-1.7.10` installed on their respective Minecraft versions. Every live installation passed `glyph verify` and `glyph plan --dry-run` selected the expected loader main class and loader-specific arguments. This verifies installation and launch planning, not authenticated Minecraft startup.
- Production code measurement (consistent exclusions: Rune counts `rune/*.rn` excluding `rune/selftest.rn`; Rust counts `src/*.rs` and `src/native/*.rs` excluding `#[cfg(test)]`-gated items/modules): raw lines **10,680 Rune** vs **5,701 Rust** - ratio **1.87 : 1** (Rune 65.2%, Rust 34.8%); nonblank, noncomment source lines **10,191 Rune** vs **5,368 Rust** - ratio **1.90 : 1** (Rune 65.5%, Rust 34.5%). Test-only raw lines: 687 Rune self-test, 2,092 Rust unit-test (CLI integration lines are in `tests/cli.rs` and not included in production Rust). Noncomment counts treat lines starting with `//`, `///`, `/*`, `*`, or `*/` as comment-only; trailing comments on code lines remain code lines.
- Live Mojang install (`GLYPH_DATA_DIR=/tmp/glyph-e2e ./target/debug/glyph install 26.4.1 --instance latest`): 70 base files (121 MiB) and 5,404 asset objects (462 MiB) downloaded; OpenJDK 25 selected; `glyph verify latest` reported `Verified 5474 / 5474 managed file(s)`; replay install downloaded 0 files and verified all cached files.
- `glyph plan latest`: produced the Java 25 command with `default-user-jvm` flags, logging configuration, natives/library paths, classpath, main class, and redacted session placeholders. `glyph launch latest` without a session failed closed with exit code 1. `glyph process-test` ran `java -version` through Rune and exited 0. Dry-run with a dummy session printed `<redacted>` and did not contain the dummy token.
- Representative version matrix (live, installed): `1.12.2` (Temurin 8) verified `1327/1327`, `1.20.4` (Temurin 17) `3845/3845`, `1.21.1` (OpenJDK 21) `3949/3949`, and `26.4.1` (OpenJDK 25) `5474/5474`; `plan` and `process-test` exited 0 for all four with no unresolved placeholders or token leaks. See `docs/AUDIT-M1.md` §8.

Not yet verified:

- Interactive Microsoft device-code sign-in with a real registered/approved application and a real authenticated Minecraft launch/in-game login. The full flow is verified against a local HTTP fixture and the OS keyring path is verified with a roundtrip on this machine, but no real Minecraft account/client ID was used; the launch process path is also verified with a stub-Java test. See the M2 authentication section for registration and approval instructions.
- Windows/macOS execution/GUI and frameless-window behavior on those platforms (code paths exist; only Linux was executed). On Linux, frameless behavior was verified under Hyprland/Wayland earlier and under an isolated headless Sway compositor for the final build; if a compositor ignores `no-frame`, native decorations appear above the custom toolbar and the window remains usable. Linux requires a running Secret Service provider for OS keyring access.
- Follow-system appearance uses Slint `Palette.color-scheme` (fallback dark when the platform reports unknown) and is covered by headless config/UI tests; a live desktop portal theme switch was not exercised. Translucent surfaces are real compositor alpha where supported; blur/vibrancy and screenshot blur are not implemented.
- Real authenticated Minecraft launch from the GUI remains dependent on the pending M2 interactive verification.
- Modpacks and extensions remain pending. Mod loader installation and launch planning are verified on Linux x86_64 only; Windows/macOS loader archive/installer paths were not executed, and actual authenticated startup of modded instances remains pending M2. Forge/NeoForge installer processors execute third-party Java code from checksum-verified inputs; they are not sandboxed and run with an instance lock and processor-output backup/restore.
- M4.1 managed Java downloads/extraction/execution were verified on Linux x86_64 only; Windows/macOS archive extraction, installation paths, and live Windows JDK zip behavior were not executed. Custom `adoptium_api_url` mirrors are trusted for metadata, while downloaded packages are still verified against the metadata SHA-256; standard HTTPS Adoptium URLs are the default.
- Java 8 legacy argument/native compatibility is verified live with `1.12.2`; legacy `virtual` asset indexes remain unsupported. Launcher sections for Modrinth, Mods, Resource Packs, Shader Packs, Notes, Worlds, Servers, Screenshots, and Other Logs are visibly planned/disabled placeholders, not implemented features.

## CLI (M1 + M2 + M3 + M4.1 + M4.2)

```text
glyph help
glyph version
glyph java [--java <path>] | java set <path> | java auto
glyph java install <major> [--refresh] | repair <major> | remove <major>
glyph process-test [--java <path>]
glyph manifest [--refresh]
glyph versions [--all] [--type release|snapshot] [--limit N] [--refresh]
glyph install [version] [--instance <name>] [--loader L] [--loader-version V] [--java <path>] [--refresh]
glyph loader list <fabric|quilt|forge|neoforge> <minecraft-version> [--stable]
glyph loader install <instance> <loader> [--version V] [--java <path>] [--refresh]
glyph loader repair <instance> [--java <path>] [--refresh]
glyph loader remove <instance>
glyph instances
glyph instance list
glyph instance create <name> --version <version> [--loader L] [--loader-version V] [--java <path>] [--refresh]
glyph instance import <name> --from <instance-directory>
glyph instance copy <source> <target>
glyph instance export <name> <destination>
glyph instance shortcut <name> <destination>
glyph instance delete <name> --yes
glyph instance settings <name> [--java <path> | --auto-java] [--jvm-arg V ... | --clear-jvm-args] [--width N --height N | --clear-size] [--icon auto|release|snapshot|modded|legacy|lime|ice|ember|violet|gold]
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

### Graphical interface and instance management (M3 / M3.1 / M3.2)

Run `glyph gui` (optionally with `--data-dir <path>`) on Linux/X11 or Wayland. The M3.2 Slint shell uses a refined charcoal/light design system with lime accent, consistent typography and spacing, rounded surfaces, and original GPL-3.0-only SVG artwork in `ui/assets/`; no upstream theme assets were copied.

- **Window shell:** frameless custom titlebar with close/minimize/maximize controls, `WindowMoveArea` dragging, a 6px resize border, and a responsive 1000x720 default layout (usable down to 900x620) with a 70/30 library/selected panel split. If a compositor ignores `no-frame`, its native decoration appears above the custom toolbar and the window remains usable. Surfaces are opaque by default; the optional translucency setting uses real compositor alpha where supported and keeps a guaranteed opaque fallback. Compositor blur/vibrancy is not assumed.
- **Appearance:** Dark, Light, and System (Slint `Palette.color-scheme`, unknown falls back dark) themes; six accent presets plus client-side accent color/surface derivation; optional library watermark; optional translucent window background; UI view and grouping preferences. All appearance settings persist in `config.toml` and validated by Rune.
- **Instance library:** grouped by version type (Release, Snapshots, Other) or flat list, with grid/list views, selected-instance highlighting, bottom-left account selector, and toolbar actions for help/about, open folders, settings, import/download menu, and create. Each instance has original artwork resolved from version type/loader or a saved custom icon (`auto`, `release`, `snapshot`, `modded`, `legacy`, `lime`, `ice`, `ember`, `violet`, `gold`). The selected panel shows the instance icon, version and loader identity/version, hexagonal launch button, launch options, edit, folder, export, duplicate, create-shortcut, and delete actions; context-menu and keyboard equivalents are available (Ctrl+, settings; Ctrl+N create; Ctrl+I import; Ctrl+E edit; Ctrl+L log; arrows and Enter navigate/launch; Escape closes menus/dialogs).
- **Create/import/copy/export/delete/shortcut dialogs:** cached/refreshable version picker with search and release-only filtering; loader chips (Vanilla, Fabric, Quilt, Forge, NeoForge) with a two-column Minecraft/loader version picker, stable-only filter, live busy status, and task cancellation; optional Java path; Glyph instance-directory import/export, duplicate, delete confirmation, and native user shortcut creation (`.desktop` on Linux, `.command` on macOS, `.bat` on Windows). PrismLauncher/modpack import remains M5. Sort/version-type controls are shown as disabled/planned where not implemented.
- **Instance editor:** scrollable sidebar with `Minecraft Log`, `Version`, and `Settings`, a pinned active-instance card, and visibly marked `planned`/disabled future sections (Modrinth, Mods, Resource Packs, Shader Packs, Notes, Worlds, Servers, Screenshots, Other Logs). Version details show version id/type, loader and loader version, main class, required Java, asset index, verification status, last-played time, and total playtime. The Version section's Mod Loader panel lists compatible loader versions with a stable-only filter and provides install/change, repair, and remove actions while preserving mods, worlds, and settings; the panel documents that Forge/NeoForge processors execute third-party Java code without a sandbox. Instance settings edit the custom icon, Java runtime, JVM args, and window dimensions through Rune; `glyph instance settings --icon <variant>` changes the same icon via CLI.
- **Log viewer:** monospaced redacted console lines with severity colors, keep-updating toggle, wrap toggle, search/find-next, copy, clear, bottom, and launch/stop; redaction runs before display and before `<instance>/logs/latest.log`. Instance settings remain editable beside the log; Save Settings and Preview Launch stay pinned to the editor footer.
- **Settings:** General (manifest/resource URLs, client ID, verify-on-launch), Appearance (Dark/Light/System theme, accent presets, watermark/transparency toggles, `ui_instance_view`, `ui_group_instances`), Java (managed and discovered runtimes, install Temurin by major, Repair Selected, Remove Selected, automatic-download toggle, probe, global override, apply to instance, refresh, open data folder), Minecraft, Accounts (avatar previews from cached profile skins with original fallback heads, account list, activate, Refresh Avatars, Add Account device-code dialog, logout), Downloads (concurrency/retries/timeouts), Advanced (paths/version metadata).
- **Accounts, avatars, and playtime:** the bottom-left selector shows the active account or `Not signed in` with a cached skin-head avatar or original fallback; the Accounts settings section shows all accounts and a Refresh Avatars action. Active profile skin metadata from Minecraft is stored as non-secret `skin_url`/`skin_variant` in `accounts.json`; Rune downloads the bounded PNG through `glyph::net::cache_asset` to `data_dir/cache/avatars/<uuid>.png`, and Rust crops/blends the 8x8 head and hat overlay for display. Add Account runs the existing Rune Microsoft device-code flow in a modal with a copyable code, Open Browser (opens the validated HTTP(S) verification URL through the OS boundary without blocking the login worker), and cancellation. Interactive sign-in with a real approved Entra app and a real authenticated launch remain pending M2 validation. Playtime and `last_played_unix` are persisted only from real launch duration; missing metadata renders `Never played`/`No playtime recorded` rather than fabricated values.

All actions send JSON requests to the shared Rune dispatcher (`rune/gui.rn`); Rust only hosts Slint, forwards events/commands, projects state, and formats redacted log lines for presentation. Theme appearance flags (`ui_theme`, `ui_accent`, `ui_watermark`, `ui_transparency`) and icon metadata are validated/owned by Rune; Rust derives presentation tokens, crops cached skin images, and maps validated icon names to original SVGs. Managed Java runtimes live under `data_dir/java/<major>/` with a `.glyph-java.json` integrity marker; Rune fetches Adoptium metadata, verifies SHA-256/size, safely extracts tar.gz/zip archives, checks the extracted JDK, and atomically swaps runtimes under a lock. Automatic selection prefers a healthy exact major (managed before system), then the lowest compatible major, and auto-installs a missing runtime when `java_auto_install` is enabled; explicit `--java` or per-instance/global overrides fail closed rather than silently substituting. Rune owns loader discovery (Fabric/Quilt meta, Forge/NeoForge Maven), compatibility and stable filtering, recursive version inheritance/deterministic merge, canonical normalized loader profiles under `data_dir/meta/loaders/<minecraft>/<loader_id>.json` (SHA-256 verified through instance metadata), shared library caching under `data_dir/libraries`, loader install/update/remove/repair, processor planning/execution, and instance locking (`.locks/<name>.lock`, one-hour stale recovery). Forge/NeoForge installer jars are checksum-verified, extracted safely, and processed with verified processor classpaths; client processor outputs (including generated client jars) are hash-verified and stored in instance metadata, with backup/restore rollback on failure. Processors are arbitrary third-party Java code and are not sandboxed. Real launch requires a stored active account from `glyph login` or the temporary environment-session override; GUI does not add an authentication bypass. Per-instance non-empty JVM args override global args; CLI `--java` overrides per-instance Java, which overrides global config Java. Quick play `--server` and `--world` are mutually exclusive; versions with metadata quick-play rules use `--quickPlayPath quickplay.log`, while legacy versions fall back to `--server`/`--port` for server joins and reject world quick play.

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
