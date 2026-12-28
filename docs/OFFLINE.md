# SigilNest Offline Mode, Local Accounts, and Launch Resilience (M4.3)

This document records verified upstream behavior, the implemented Rune-owned
policy, network boundaries, known limitations, and verification coverage for
M4.3. SigilNest is pre-1.0: this describes the implemented M4.3 surface, not
parity with every launcher workflow.

## Licensing and intended use

Minecraft: Java Edition requires a legitimate game license. The official
[Minecraft EULA](https://www.minecraft.net/en-us/eula) states that buying the
games permits downloading, installing, and playing them, while prohibiting
redistribution and unauthorized commercial use. [Minecraft Help — Play
Minecraft: Java Edition on a Local Area Network
(LAN)](https://help.minecraft.net/hc/en-us/articles/4410317081741-Play-Minecraft-Java-Edition-on-a-Local-Area-Network-LAN)
documents LAN play as joining a world hosted on the same network connection.

SigilNest offline play is intended for legitimate local singleplayer and
compatible LAN use. It does not bypass authentication:

- Local offline accounts are local-only profiles. They do not represent a
  Microsoft account, do not claim verified Minecraft ownership, and cannot
  authenticate to online-mode servers or Minecraft Realms.
- A Minecraft server with `online-mode=true` verifies players with the
  Minecraft account database. `online-mode=false` is documented by Minecraft
  as intended only for servers not connected to the Internet and is not a
  secure authentication mechanism; see the Minecraft Wiki
  [server.properties](https://minecraft.wiki/w/Server.properties) online-mode
  description.
- Cached Microsoft-profile offline play is available only after a prior
  successful Microsoft sign-in that verified Minecraft ownership for that
  profile. It uses only cached non-secret profile metadata and never fabricates
  an online authentication or entitlement response.
- Explicit revocation, re-authentication requirements, or failed ownership
  verification disable offline eligibility. SigilNest never silently
  downgrades a revoked or entitlement-failed account into offline play.

## Verified upstream behavior

### PrismLauncher offline accounts and launch sessions

Inspected the PrismLauncher `develop` branch source on 2026-12-28 (reference
for behavior and format compatibility only; no PrismLauncher code was copied;
PrismLauncher is GPL-3.0-only, SigilNest is GPL-3.0-only):

- [`launcher/minecraft/auth/MinecraftAccount.cpp`](https://github.com/PrismLauncher/PrismLauncher/blob/develop/launcher/minecraft/auth/MinecraftAccount.cpp)
  - `MinecraftAccount::createOffline(username)` sets the account type to
    `Offline`, uses access token `"0"`, records the username, and derives the
    Minecraft profile id with `uuidFromUsername(username)`.
  - `uuidFromUsername` hashes UTF-8 `OfflinePlayer:<username>` with MD5 and
    applies Java `UUID.nameUUIDFromBytes` version-3 and IETF variant bits. It
    preserves username case.
  - `fillSession` sets `user_type` from the account type (`"offline"` for local
    offline accounts, `"msa"` for Microsoft accounts) and does not treat an
    offline profile as a refreshed Microsoft session.
- [`launcher/minecraft/auth/AuthSession.cpp`](https://github.com/PrismLauncher/PrismLauncher/blob/develop/launcher/minecraft/auth/AuthSession.cpp)
  `AuthSession::MakeOffline` sets `session = "-"`, `access_token = "0"`, and
  the player name for offline launch.
- [`launcher/LaunchController.cpp`](https://github.com/PrismLauncher/PrismLauncher/blob/develop/launcher/LaunchController.cpp)
  chooses an explicit offline launch mode without silently switching an
  ineligible/errored account into offline play.

SigilNest implements its own Rune identity policy and a narrow native MD5
digest primitive (`sigilnest::crypto::md5_hex`). The native layer does not own
offline username validation, UUID derivation, version/variant formatting, or
launch policy.

### Java-compatible offline UUID vectors

Vectors generated with OpenJDK `UUID.nameUUIDFromBytes(("OfflinePlayer:" +
username).getBytes(StandardCharsets.UTF_8))` and used in Rune self-tests
(SigilNest stores the canonical 32-hex form; dashed form is hex positions
8-4-4-4-12):

| Username | Canonical 32-hex offline UUID | Dashed form |
| --- | --- | --- |
| `Steve` | `5627dd98e6be3c21b8a8e92344183641` | `5627dd98-e6be-3c21-b8a8-e92344183641` |
| `Alex` | `36532b5ec4423dbba24cc7e55d0f979a` | `36532b5e-c442-3dbb-a24c-c7e55d0f979a` |
| `player_123` | `639c2c6455e034a9ba1cf631aef4b628` | `639c2c64-55e0-34a9-ba1c-f631aef4b628` |
| `STEVE` | `af74c7dc26133e4e850ce6b1a849a686` | `af74c7dc-2613-3e4e-850c-e6b1a849a686` |

Usernames are case-sensitive for the derived UUID (`STEVE` and `steve` differ);
duplicate account names are rejected case-insensitively by SigilNest to avoid
ambiguous selection.

## Account model and migration

`accounts.json` uses schema 2 while reading schema 1 and absent-schema legacy
files. Legacy Microsoft/Glyph records gain `account_type: "microsoft"` and a
stable `account_id` equal to their normalized Microsoft profile UUID when
loaded; the file is upgraded on the next save without invalidating existing
keyring entries (`sigilnest`, legacy migration to `glyph-launcher` preserved).
`active` stores the stable `account_id`. Selection accepts stable account id,
player UUID (dashed or 32-hex), or case-insensitive player name.

### Local offline accounts

- `account_type: "offline"`, stable random `account_id` (32-hex UUID v4) that
  does not change on rename, and deterministic player `uuid` derived from the
  current username.
- Username validation: 3-16 ASCII English letters, digits, and underscores
  (`^[A-Za-z0-9_]{3,16}$`), matching the documented PrismLauncher/Profile
  dialog validator. Leading/trailing whitespace, apostrophes, hyphens, and
  other characters are rejected.
- Duplicate usernames are rejected case-insensitively against all accounts, so
  name-based selection remains unambiguous.
- No keyring entry is created, read, or deleted for a local account. Stored
  fields are non-secret metadata (`owned_minecraft: false`, no tokens) with
  owner-only permissions from the existing atomic store writer.
- Rename validates the new name, rejects duplicates, changes only metadata
  (`name` and derived player `uuid`), preserves `account_id`, active selection,
  and every instance/world file. No world rewrite or deletion occurs.
- Remove deletes only account metadata (or keyring credentials only for a
  Microsoft account), reassigns active selection if needed, and never touches
  instance/world files.
- Local accounts use the existing original SVG fallback avatar art derived
  from name/UUID; no skin URL is downloaded or keyring material used. Custom
  local skin uploads are not implemented in M4.3.

## Microsoft cached-profile offline eligibility

Classification is Rune-owned in `rune/accounts.rn::account_status_at`:

| Condition | Offline eligible | Offline state/reason |
| --- | --- | --- |
| Local offline account with valid username/UUID | Yes | `local_only` |
| Microsoft account, `needs_reauth=false`, `owned_minecraft=true`, valid cached UUID/name, token ready | Yes | `ready` |
| Same, token expires within 5 minutes | Yes | `token_expiring` |
| Same, token expired/missing expiry | Yes | `expired_credentials` — cached profile works without refresh or keyring |
| `needs_reauth=true` (expired/revoked authorization persisted) | No | `needs_reauth` |
| `owned_minecraft=false` | No | `no_entitlement` |
| `owned_minecraft` missing | No | `ownership_unverified` |
| Cached UUID/name missing or corrupt | No | `invalid_profile` |

Cached Microsoft offline launch preserves the previously authenticated
username and UUID, sets the offline placeholder access token `"0"`, offline
user type `"offline"`, session `"-"`, empty XUID/client id, and never reads
the keyring or refreshes credentials. A missing keyring entry therefore does
not block explicit offline play for an already verified cached profile. No
tokens or credentials are written into `accounts.json`.

## Launch mode selection and confirmation rules

- Online launch (default, `offline_mode=false`, no `--offline`) uses the
  temporary `SIGILNEST_MINECRAFT_*`/legacy environment session override when
  present, otherwise resolves the active account. A local offline account on
  an explicit online launch returns an error explaining that a Microsoft
  account is required.
- Offline launch (`--offline`/Play Offline or persistent `offline_mode=true`)
  ignores `SIGILNEST_MINECRAFT_*` and `GLYPH_MINECRAFT_*` environment overrides,
  requires an active account, and uses the local account or eligible cached
  Microsoft profile.
- Temporary Microsoft authentication outage: online launch fails with an
  explicit error naming the cached profile and instructing the user to retry
  with `--offline`/offline mode. The GUI returns a confirmation dialog and
  launches offline only after the user confirms. No automatic downgrade occurs.
- Revoked/reauth/entitlement failure never offers silent offline fallback and
  remains an error; explicit offline launch also fails with the reason.
- Dry-run plans redact the placeholder and never expose environment override
  tokens. Child process handling continues to strip both sensitive prefixes.

## Network policy boundary

`offline_mode` is a persistent boolean in `config.toml` (default `false`),
validated by Rune and updated through `sigilnest config set offline_mode
true|false` or the GUI setting (persisted by Save Changes). Configuration
load/update synchronizes `sigilnest::net::set_offline_mode(bool)`.

Defense in depth:

1. Native shared transport boundary (`src/native/net.rs`) rejects
   `request`, `download`, bounded downloads, and `cache_asset` before opening a
   client whenever offline mode is active. Error text: `offline mode is
   enabled; network access is disabled`.
2. Rune workflow guards provide actionable errors before transport:
   manifest/version refreshes, remote fetch wrapper, downloads, managed Java
   install/repair, loader list/install/repair, Microsoft login, authentication
   and avatar caching. Cached metadata and local discovery remain available.
3. CLI entry (`commands::run`) and GUI dispatch synchronize the native policy
   from the current data directory; unreadable/invalid config is treated as
   offline-safe (`true`) so an unknown offline setting cannot reach the
   network.
4. `accounts::cache_account_avatars` skips local accounts and network calls
   when offline; already cached avatars remain available. Login is refused
   while offline mode is active.

Scope limitation: this blocks SigilNest-launched launcher network operations.
Minecraft itself, mods, and third-party Forge/NeoForge processors are separate
processes; SigilNest does not claim OS-level network isolation or sandboxing.
Processors remain explicitly unsandboxed as documented for M4.2.

## Cached metadata, Java, loader, and readiness

- Offline launch uses cached-only version manifest/version metadata loaders
  (`manifest::load_manifest_cached` / `load_version_for_instance_cached`) and
  cached loader profiles validated against the recorded SHA-256
  (`loader::load_effective_version_cached`). Missing/corrupt cache errors
  instruct the user to run `prepare-offline` while online.
- Offline Java resolution (`java::resolve_offline_for`) probes configured,
  per-instance, and discovered healthy local runtimes only; it never triggers
  Adoptium auto-install and reports required major and detected majors when
  absent.
- Offline launch verifies managed files and loader outputs when
  `verify_on_launch` is enabled (the default), never runs loader processors,
  and extracts already-verified native jars locally via existing atomic swap
  logic.
- `sigilnest instance offline-ready <instance> [--quick] [--java P]` and GUI
  `offline_ready` report structured checks: cached metadata, loader outputs and
  profile integrity, managed file hashes (comprehensive default; quick uses
  presence/size only), locally compatible Java, and active account offline
  eligibility. Checks use progress/cancellation and perform no network calls
  or file modifications.
- `sigilnest instance prepare-offline <instance> [--java P]` and GUI
  `prepare_offline` run only while offline mode is disabled. They ensure
  manifest/version metadata and assets are cached, download only missing or
  mismatched managed files, resolve/install Java through existing
  `java::resolve_for`, verify loader health first, repair a managed loader
  only when its profile/outputs are incomplete, download missing loader
  libraries, then re-verify all managed files and loader outputs. Existing
  world/mods/data are preserved; healthy resources are not reinstalled.

## CLI and GUI surfaces

CLI:

- `accounts list`, `accounts info <account>`, `accounts select <account>`,
  `accounts add-offline <username>`, `accounts rename <account>
  <new-username>`, `accounts remove <account>`, `logout [account] [--all]`.
- `plan <instance> --offline`, `launch <instance> [--dry-run] --offline`.
- `instance offline-ready <instance> [--quick] [--java P]` (exit 1 when not
  ready), `instance prepare-offline <instance> [--java P]`.
- `config set offline_mode true|false`; config show/init include the field.
- `accounts list`/`info` show account type, status, offline eligibility/reason,
  and ownership without tokens.

GUI (Slint 1.19.1, preserving the M3.2 visual system and original artwork):

- Bottom-left account control shows account type/status and an offline-mode
  prefix/indicator; account menu lists mixed Microsoft/offline accounts and
  adds offline accounts.
- Settings → General has the persistent Offline mode toggle; Settings →
  Accounts shows account type/ownership/offline status, Add Offline Account,
  Rename and Remove (offline), and Microsoft Add Account/Sign Out.
- Add/Rename Offline Account dialog validates through Rune (error appears in
  status/log; dialog closes on submit); no local credential or keyring write.
- Launch Options and instance context menu expose Play Offline / Launch Offline;
  Launch Options exposes Check Offline and Prepare Offline with progress,
  cancellation, and a readiness report dialog. Temporary auth outage offers a
  modal confirmation before offline launch.

## Verification and limitations

Covered by Rune self-tests, Rust unit tests, CLI integration fixtures, and
headless Slint tests added with M4.3:

- Java UUID/version/variant vectors, case sensitivity, username validation,
  schema-1 migration/normalization, stable account IDs, duplicate rejection,
  rename/remove preservation, Microsoft eligibility classification, temporary
  outage vs revocation classification, offline auth fields, and config
  network-policy synchronization.
- Isolated CLI fixtures for local offline account lifecycle, world-file
  preservation, explicit/global offline launch, environment-override
  non-consumption, zero fixture-server requests under offline mode, blocked
  commands (`manifest --refresh`, `versions --refresh`, `login`, `java
  install`, `loader list`), cached Microsoft offline play without keyring
  secret/network, temporary-outage explicit fallback, revoked-account refusal,
  Fabric loader readiness/prepare-offline repair, and no unconfirmed process
  launch.
- Headless Slint smoke coverage for offline setting persistence, Add/Rename/
  Remove offline account UI, offline readiness dialog, and existing M3.2/M4.2
  GUI workflows.
- Actual isolated headless Sway Wayland verification of `sigilnest gui` with a
  seeded local offline account and `offline_mode=true` at 900x620, 1000x720,
  1120x760, and 1280x800: focused/frameless windows with app_id
  `com.sigilnest.launcher`, empty stderr, visible offline indicator, and `grim`
  captures under `/tmp/sigilnest-m43-shots/wayland-main-*.png` (isolated
  runtime; live Hyprland desktop untouched; headless Sway exposes no input
  devices, so dialog actions are covered by the headless Slint smoke test).

Still unverified/blocked after M4.3 implementation:

- Live Microsoft authentication and real authenticated Minecraft startup
  remain M2-gated manual checks (no live credentials were used); offline tests
  use local fixtures and mock auth servers.
- Windows/macOS managed Java/loader offline paths and real OS keyring migration
  remain unverified (Linux x86_64 fixture/target only).
- Minecraft's own behavior with `--userType offline` for all game versions,
  online-mode server rejection, and Realms behavior were not live-tested;
  upstream PrismLauncher behavior and Java UUID vectors were verified from
  source/tools, and SigilNest launch arguments were fixture-tested.
- Local custom skin/avatar selection and local capes are not implemented;
  local accounts use original fallback avatar art.
- OS-level network isolation is not claimed; launcher-controlled network
  operations are blocked at the shared native boundary and Rune workflow
  guards.
