# Glyph to SigilNest rebranding (M4.2.1)

SigilNest was previously known as Glyph. This document records the M4.2.1
rebranding scope, compatibility guarantees, migration behavior, intentional
legacy references, and the external repository rename that the project owner
must perform separately.

## Brand identity and identifiers

| Item | Value |
| --- | --- |
| Product name | SigilNest |
| Former name | Glyph |
| Short description | An open-source, cross-platform Minecraft launcher built with Rune and Rust. |
| Official domain / website | `sigilnest.com` / <https://sigilnest.com> (domain acquired; website deployment not yet verified) |
| Cargo package / crate / binary | `sigilnest` (`sigilnest.exe` on Windows) |
| Rune native namespace | `sigilnest::*` |
| Environment variable prefix | `SIGILNEST_` |
| Data/config/cache directory name | `sigilnest` on Linux; platform-conventional `SigilNest` on Windows/macOS |
| Keyring service | `sigilnest` (legacy `glyph-launcher` migrated; account key `account:<uuid>`) |
| Reverse-DNS application ID | `com.sigilnest.launcher` (Linux `.desktop` name and Wayland/X11 app ID; Windows/macOS MSI/bundle metadata prepared for M4.4) |
| Source repository | Current remote `ValenscoA/glyph-launcher`; intended name `ValenscoA/sigilnest` |

## Rebranding scope

Changed application identifiers and branding:

- Cargo package/crate/binary names, `src/main.rs` crate reference, Cargo metadata
  (`description`, `homepage`, intended `repository`), and `Cargo.lock` root
  package entry. The third-party `ab_glyph` / `ab_glyph_rasterizer` font crates
  are unrelated dependencies and remain unchanged.
- Rust host and native bindings: `sigilnest::host::run_cli`, Rune modules
  registered as `sigilnest::{archive,auth,crypto,fs,keyring,log,net,platform,process,ui,util}`,
  all Rune `use sigilnest::...` imports, and tracing target `sigilnest::rune`.
- HTTP user agent `SigilNest/<version>`.
- CLI help/version/error strings, usage `sigilnest <command>`, and `--help`
  environment examples.
- Slint window title, titlebar name, About dialog, settings/editor/dialog
  text, empty states, tooltips, accessibility strings, component identifiers
  (`SigilNestIcon`), watermark, logo references, generated desktop shortcut
  names/comments and `StartupWMClass=com.sigilnest.launcher`, and the
  Wayland/X11 XDG app ID `com.sigilnest.launcher`.
- Original visual identity assets in `ui/assets/sigilnest-*.svg` and generated
  platform icons under `assets/branding/` (see `assets/branding/README.md`).
- Documentation, tests, fixture labels, and temporary test filenames.

No serialized `accounts.json`, `instance.json`, `config.toml`, loader-profile,
or archive schema changes were introduced. The merged-version internal helper
field is now `sigilnestBaseVersion`; it is produced dynamically during
inheritance resolution and is not part of persisted loader profiles or
instance metadata, so existing profile hashes remain valid.

## Legacy compatibility and migration

### Environment variables

Current `SIGILNEST_*` variables take precedence. Temporary fallbacks accept
`GLYPH_LOG`, `GLYPH_RUNE_DIR`, `GLYPH_DATA_DIR`, `GLYPH_JAVA_HOME`,
`GLYPH_MICROSOFT_CLIENT_ID`, `GLYPH_MINECRAFT_*`,
`GLYPH_KEYRING_TEST_DIR`, and `GLYPH_AUTH_TEST_BASE_URL`. Debug-only test hooks
remain gated by debug builds. If any `SIGILNEST_MINECRAFT_*` variable is
present, only the new prefix is used; partial new-prefix credentials never
combine with legacy values. New and legacy sensitive variables (session
credentials, client ID, keyring test directory, auth test URL) are stripped
from child environments.

### Default data directory migration

Existing Glyph installations keep config/cache inside their data directory;
there were no separate app-specific `XDG_CONFIG_HOME`/`XDG_CACHE_HOME`
directories to migrate.

- Linux: `$XDG_DATA_HOME/sigilnest` or `$HOME/.local/share/sigilnest`;
  legacy `$XDG_DATA_HOME/glyph` or `$HOME/.local/share/glyph`.
- Windows: `%APPDATA%\SigilNest` (fallback `%USERPROFILE%\AppData\Roaming\SigilNest`);
  legacy `%APPDATA%\Glyph`.
- macOS: `$HOME/Library/Application Support/SigilNest`; legacy
  `$HOME/Library/Application Support/Glyph`.
- Fallback current-directory data directories use `sigilnest-data` vs legacy
  `glyph-data`.

Migration runs only for the known default paths and only when the new directory
does not exist:

- A legacy symlinked directory is rejected; nested entries are validated before
  moving. Unsafe absolute/escaping symlinks, chained symlinks, and special file
  types are rejected. Safe internal relative symlinks (e.g. managed JDK legal
  links) are preserved by the cross-filesystem copy path.
- Same-filesystem moves use atomic `rename` (no asset duplication); permissions
  are preserved. Cross-filesystem moves copy through a validated staging
  directory preserving permissions, atomically rename staging into place, and
  only then remove the legacy tree. A failed copy leaves legacy data untouched
  and cleans staging.
- An OS-level file lock (`.sigilnest-migration.lock` in the parent directory)
  serializes concurrent migrations and is released automatically if the process
  dies. Stale `.sigilnest-migrating-*` staging directories are cleaned under
  the lock on the next attempt. The lock file itself is left in place and is
  harmless/reused.
- If both legacy and new directories exist, the new directory is used and the
  legacy directory is left untouched (no overwrite, no merge, no deletion).
- Explicit `--data-dir`, `SIGILNEST_DATA_DIR`, and legacy `GLYPH_DATA_DIR`
  overrides never trigger automatic migration.
- Unrelated directories that merely contain the word `glyph` are never touched.
- After a successful migration, a temporary `.sigilnest-migration.json` marker is
  processed once by Rune (`rune/migration.rn`) and removed. It rewrites only
  references that point into the migrated data directory and whose target
  exists: global/instance `java_path` values and generated shortcut contents
  (`--data-dir` paths and Glyph labels). No Minecraft/Java/loader reinstalls are
  required; worlds, saves, mods, resource packs, shaders, screenshots, logs,
  playtime, accounts, assets, libraries, and loader profiles move with the
  directory.

Managed Java markers: new writes use `.sigilnest-java.json`; existing
`.glyph-java.json` markers remain recognized and healthy runtimes remain
managed for selection, repair, and removal.

### Keyring credential migration

The new service is `sigilnest` with account key `account:<uuid>`. Credential
reads check `sigilnest` first. If absent, `glyph-launcher` is checked, the
secret is validated, copied to the new service, read back and compared, and
only then is the legacy entry deleted. If the keyring is unavailable/locked or
write/readback verification fails, the legacy credential is preserved and no
plaintext file is written. Login writes/verifies the new service and removes a
stale legacy entry only after success; logout deletes both service entries.
Account UUIDs, profile metadata, and active-account selection are untouched.
Real user credentials were not accessed during development; migration tests use
the debug-only file-backed keyring test store under isolated temporary
directories.

## Intentional residual Glyph references

Remaining occurrences are limited to:

- Migration/compatibility code and tests: legacy directory names (`glyph`,
  `Glyph`, `glyph-data`), legacy environment variable fallbacks, legacy keyring
  service `glyph-launcher`, legacy Java marker `.glyph-java.json`, generated
  shortcut rewrite matching, and their regression fixtures/assertions.
- User-facing historical/migration text: the README history note, the About
  dialog statement that SigilNest was previously known as Glyph, and migration
  documentation.
- Historical audit/research records: `docs/AUDIT-M1.md` retains its original
  M1 findings and commit references under the former name, with a rebranding
  note/addendum; historical commit messages and the pre-rename Git remote also
  retain the old name.
- Third-party attribution/dependencies: `ab_glyph` and `ab_glyph_rasterizer`
  in `Cargo.lock` are upstream font crates and are not rebranded.

## M4.2.1 verification record (2026-12-28, Linux x86_64)

- `cargo fmt --check`, `cargo clippy --all-targets -- -D warnings`, `cargo test`, `cargo build`, `cargo check --release`, and `cargo run -- self-test`: pass.
- Automated counts: **58 Rust unit tests** (including six migration locking/copy/symlink/cleanup tests), **24 CLI integration tests** (fresh/legacy/both-present default-directory migration, permissions/worlds/mods/logs/assets/Java-marker preservation, interrupted/stale recovery, failed migration/retry, explicit `--data-dir` + new/legacy env precedence, unrelated directories, migrated `java_path`/shortcut rewrite, environment prefix isolation/legacy fallback, keyring legacy migration/missing credentials/unavailable keyring, legacy Java marker recognition, plus all existing M1-M4.2 coverage), and **178 Rune self-test checks** (legacy `.glyph-java.json` marker included).
- Actual `sigilnest gui` was run in an isolated headless Sway Wayland compositor at 900x620, 1000x720, 1120x760, and 1280x800: each window was focused/frameless, app_id `com.sigilnest.launcher`, empty stderr, and captured with `grim`. Temporary software snapshots (harness removed before final checks) covered dark/light main views, selected-instance panel, About dialog, global settings, account manager, instance editor, Create Instance dialog, new watermark, and 512px application icon. All review screenshots are in `/tmp/sigilnest-rebrand-shots/` (temporary, not committed); the live Hyprland desktop was not touched. Post-rebrand refinement adds original differentiated Fabric/Quilt/Forge/NeoForge default artwork (Vanilla keeps release/snapshot/legacy artwork; explicit custom icons win), centers selected-instance artwork, keeps action tiles inside the panel at 900x620, separates Minecraft/loader lines, and adds contrast-safe light accent-text/secondary tokens; refined dark actual-Wayland and light software captures were verified at 900x620, 1000x720, 1120x760, and 1280x800.
- Production source measurement (same method as M4.2, now including `rune/migration.rn` and `src/migration.rs`): raw **10,921 Rune** vs **6,201 Rust** lines, ratio **1.76 : 1** (Rune 63.8%, Rust 36.2%); nonblank, noncomment **10,417 Rune** vs **5,820 Rust**, ratio **1.79 : 1** (Rune 64.2%, Rust 35.8%). Test-only raw lines: 695 Rune self-test, 2,303 Rust unit-test, 4,565 CLI integration.

## External repository rename (project owner action)

The local repository directory, Git remotes, tags, history, and remote GitHub
repository were not renamed or pushed by this milestone. To rename GitHub after
accepting these commits:

1. Rename the GitHub repository `ValenscoA/glyph-launcher` to
   `ValenscoA/sigilnest` in GitHub repository Settings, or with GitHub CLI:
   `gh repo rename sigilnest --repo ValenscoA/glyph-launcher`.
   GitHub normally redirects the old URL; existing clones may keep the old
   remote until updated.
2. Update the local remote, for example:
   `git remote set-url origin https://github.com/ValenscoA/sigilnest.git`
   (or the SSH URL `git@github.com:ValenscoA/sigilnest.git`).
3. Verify with `git remote -v`, then push normally:
   `git push origin main`. Do not force-push or rewrite history.
4. Publish `https://sigilnest.com` and configure DNS/hosting separately; this
   milestone only records the acquired domain and does not claim the site is
   live.
