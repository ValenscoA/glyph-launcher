# Synthetic Linux lifecycle fixtures

`make-fixtures.sh` generates **synthetic** SigilNest user-data trees used by
`scripts/linux/test-lifecycle.sh` and related Linux regression checks. Every
file it writes is fabricated test data. The fixtures contain **no real
credentials, tokens, Microsoft account identifiers, keyrings, Minecraft
installations, or personal user data**, and they must never be pointed at the
owner's real data directories.

Generated trees:

| Path | Purpose |
| --- | --- |
| `sigilnest-data/` | Current user-data fixture: `config.toml`, `accounts.json` (schema 2, one synthetic offline account and one synthetic Microsoft metadata entry with no token fields), `launcher-settings.json`, `instances/` (Vanilla, Fabric, Quilt, Forge, NeoForge) with worlds/saves, mods, resource packs, shader packs, screenshots and logs, loader profiles under `meta/loaders/`, managed Java runtimes (`java/17` with `.sigilnest-java.json`, `java/21` with legacy `.glyph-java.json`), and top-level logs. |
| `legacy-glyph/` | Legacy Glyph data directory fixture (schema 1 accounts, `.glyph-java.json` managed Java marker, legacy shortcuts, config and instance `java_path` values pointing into the legacy directory) for default-path migration tests. |
| `fake-jdk-17/` | Synthetic fake JDK 17 shell stub (`bin/java` + `release`) for `java set`, `java --java` and `process-test`. The stub only prints canned version strings and is never a real JDK. |

Safety rules:

- The generator refuses to write into a non-empty directory that lacks its
  `.synthetic-fixture` marker and rejects obvious protected paths (`/`, `HOME`,
  `/home`, `/usr`, `/etc`, `/var`, `/tmp`, ...).
- Fixture files are inert data. The only executable fixture is the fake JDK
  shell stub, which prints fixed text and exits.
- `test-lifecycle.sh` runs with isolated `HOME`, `XDG_*`, and `--data-dir`
  directories; legacy migration is exercised only in disposable temp trees.

Absolute `java_path` references are embedded in `config.toml` and
`instance.json` so Java selection and migration path rewriting can be
verified. Generate fixtures at the exact path where they will be used
(`--data-out` / `--legacy-out`), or use `--dest` for a self-contained bundle.
