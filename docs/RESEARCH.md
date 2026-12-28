# Glyph Research Findings

Date: 2026-12-27. This document records findings verified against upstream source, documentation, and live Mojang metadata before and during the M1 implementation. API claims below are tied to the inspected revisions, not memory.

## 1. Scope and method

- Inspected Rune upstream at tag `0.14.2`, commit `971350fde49f3ee8ee05f0e8f4416919f298738c` (release date 2026-05-22), cloned to `/tmp/glyph-research/rune`; cross-checked crates.io (`rune = 0.14.2`, `rune-modules = 0.14.2`) and docs.rs.
- Inspected PrismLauncher upstream at commit `40dc36e340238f6966c5f343d2ecd05712079fbc` (2026-12-21), shallow sparse checkout of `launcher/` to `/tmp/glyph-research/PrismLauncher`.
- Fetched live Mojang metadata on 2026-12-27 from `https://piston-meta.mojang.com/mc/game/version_manifest_v2.json`, the latest version JSON, the latest asset index, and historical version JSONs (`1.21.11`, `1.21.1`, `1.20.6`, `1.20.1`, `1.12.2`).
- Checked current crate metadata with `cargo info` / `cargo search` on the development machine: `rustc/cargo 1.99.1`, `slint 1.19.1`, `iced 0.14.0`, `sha1 0.11.0`, `zip 9.10.1`, `regex 1.13.2`, `reqwest 0.12.28` (resolved for Rune's `0.12.8` requirement), `tokio 1.55.0`.
- Development machine for verification: Linux x86_64, kernel `7.3.6-17-omarchy`, OpenJDK `25.0.5.1` at `/usr/lib/jvm/java-25-openjdk/bin/java`, plus OpenJDK 21 installed at `/usr/lib/jvm/java-21-openjdk`.

No PrismLauncher source code was copied. Findings below describe its architecture and observed behavior for independent implementation.

## 2. Rune `0.14.2`

### 2.1 Release, license, and build requirements

- Latest published stable: `rune 0.14.2` and `rune-modules 0.14.2` (crates.io, docs.rs, GitHub release tag `0.14.2`, commit `971350f`). `CHANGELOG.md` main branch lists `0.15.0` as unreleased; do not use unreleased APIs.
- License: `MIT OR Apache-2.0` (`crates/rune-modules/Cargo.toml`).
- Edition 2021; minimum Rust version `1.88` (Rune and `rune-modules` manifests). Glyph targets Rust `1.95` since M3 because `slint 1.19.1` (`slint-build` and testing backend) requires 1.95; installed toolchain is `1.99.1`.
- Core crates: `rune` (compiler, VM, runtime, std modules, CLI features), `rune-core`, `rune-alloc`, `rune-macros`, `rune-modules` (optional native modules).

### 2.2 Language and standard library capabilities verified

Verified by compiling and running Rune scripts with the embedded host:

- Structs, enums, functions, closures, modules, `pub` visibility, `use crate::...`, `mod name;` file modules, `async fn`, `.await`, `select { ... }`, generators/streams, pattern matching, `Option`/`Result`, and `?` error propagation.
- Dynamic typing with runtime type checks: `value is String`, `is i64`, `is f64`, `is Vec`, `is Object`, `is bool`.
- Values are mutable by default; `mut` is a compile error. Tuple fields are accessed via `.0`, `.1`; object entries iterate as tuples with `.0` key and `.1` value; object indexing and assignment (`obj["key"] = value`) work.
- Strings: `len`, `starts_with`, `ends_with`, `contains`, `split` (returns an iterator; use `.collect::<Vec>()` before indexing), `split_once`, `trim`, `replace`, `to_lowercase`, `parse::<i64>()`, `+`/`+=`, range indexing (e.g. `"abcdef"[0..2]`), `.clone()`.
- Vectors: `len`, `push`, `pop`, `insert`, `remove`, `sort`, `sort_by`, indexing; no `.contains()` in `vec.rs`, so Glyph uses an explicit Rune helper.
- `std::future::join` accepts a tuple or `Vec` of futures and returns results in input order (`crates/rune/src/modules/future.rs`). It only accepts Vec/tuple (`Repr::Any` `Vec::HASH` or `OwnedTuple::HASH`), not arbitrary iterables.
- `println!` and `format!` macros exist. There is **no** `eprintln!` macro in `0.14.2` (`crates/rune/src/modules/io.rs` defines `print`/`println`/`dbg`); Glyph adds a small native stderr bridge.
- Rune std has modules for `std::iter`, `core`, `cmp`, `any`, `clone`, `num`, `hash`, `string`, `bytes`, `collections::{HashMap, HashSet, VecDeque}`, `char`, `f64`, `tuple`, `fmt`, `future`, `i64`, `u64`, `io`, `macros`, `mem`, `object`, `ops`, `option`, `result`, `stream`, `test`, `vec`, `slice` (`crates/rune/src/modules/`). It has no general filesystem, network, archive, regex, or cryptographic module.

### 2.3 Official `rune-modules 0.14.2` modules

Feature flags from `crates/rune-modules/Cargo.toml`:

| Feature/module | Capabilities verified in source | Used by Glyph? |
| --- | --- | --- |
| `http` (`reqwest 0.12.8`, default-features=false, `rustls-tls`, `gzip`, `json`) | `http::get`, `Client::new`, request builders with headers/basic/bearer auth, `.send().await`, `Response::{text,json,bytes,status}` as async/instance methods. Client exposes no timeout builder; `Response::chunk`/`bytes` collect into memory. | Yes, for manifest/version metadata only. Timeout is enforced in Rune with `select` + `time::sleep`. |
| `json` (`serde_json`) | `from_string`, `from_bytes`, `to_string`, `to_bytes`; JSON objects/arrays/numbers map to Rune objects, Vecs, i64/f64. | Yes. |
| `toml` (`toml 0.8`) | `from_string`, `from_bytes`, `to_string`, `to_bytes`; module also has `ser`/`de` error types. | Yes, for configuration. |
| `time` (`tokio/time`) | `time::sleep`, `Duration::{from_secs,from_millis,...}`, `Instant`, intervals. | Yes, timeouts/retries. |
| `future` (Rune std) | `future::join` for tuples/Vecs. | Yes, bounded batch concurrency. |
| `fs` (`tokio/fs`) | Only `fs::read_to_string(path)` (async). No write, list, create-dir, remove, or rename. | No; native `glyph::fs` is required. |
| `process` (`tokio/process`) | `Command::{new,arg,args,arg0,stdin,stdout,stderr,kill_on_drop,spawn}`; `Child::{id,start_kill,kill,wait,wait_with_output}`; `ExitStatus`; `Output`; `Stdio`; captured output is Rune `Bytes`. **No `env`, `envs`, or `current_dir` methods.** | No; native `glyph::process` is required for working directory, environment control, and UTF-8 string output. |
| `base64` | Base64 encode/decode. | Available (enabled in `full`), unused in M1. |
| `signal`, `rand`, `test`, `core`, `io`, `fmt` | Platform/test helpers; `full` enables these modules. | Installed; `test`/`core`/`full` context is used for stdio and test helpers. |

`rune_modules::default_context()` calls `rune::Context::with_config(true)` and installs enabled modules via the `entry!` macro (`crates/rune-modules/src/lib.rs`).

> **Post-M1 audit correction (2026-12-27):** `rune-modules` `http` has no per-request timeout or bounded response reader. The M1 audit therefore replaced metadata transport with the generic native `glyph::net::request` (16 MiB cap, 1–3600 s timeout, GET/POST only, strict header validation) and added `glyph::net::form_encode` for OAuth forms; manifest/version/cache/retry/protocol logic remains in Rune. The Rune `0.14.2` `Function` trait supports at most five native arguments, which constrains the native API shape. `rune-modules` features were narrowed to `core/io/fmt/time/json/toml`. See `docs/AUDIT-M1.md` for all findings and the verified Java 8/17/21/25 compatibility matrix.

### 2.4 Embedding, compilation, and async VM execution

Verified in `crates/rune/src/` and compiled in the probe host:

- Context construction: `rune_modules::default_context()` returns `rune::Context` with default std modules and stdio enabled. Custom modules are installed with `context.install(module)?` after validating their crate/item paths (`Module::with_crate_item("glyph", ["fs"])`).
- Sources: `Source::from_path(path)` reads a file and records its path; `Sources::insert(source)`. `rune::prepare(&mut sources)` uses `FileSourceLoader` by default (`Build` in `crates/rune/src/build.rs`). `FileSourceLoader::load` resolves `mod foo;` relative to the importing file by trying `foo/mod.rn` then `foo.rn` (`crates/rune/src/compile/source_loader.rs`). `.with_source_loader(&mut FileSourceLoader::new())` can make this explicit.
- Build: `rune::prepare(&mut sources).with_context(&context).with_diagnostics(&mut diagnostics).build()`. Diagnostics are emitted using `rune::termcolor::{ColorChoice, StandardStream}`; compilation returns `BuildError` and diagnostics must be checked for errors.
- Runtime: `context.runtime()?` yields `RuntimeContext`; `Vm::new(Arc::new(runtime), Arc::new(unit))`.
- Execution:
  - Sync: `vm.call(["main"], args)` or `vm.execute(["main"], args)?.complete()`.
  - Async: `vm.send_execute(["main"], args)?.async_complete().await`. `VmSendExecution::async_complete` returns `rune::runtime::VmResult<Value>`, a custom enum (not `std::result::Result`); call `.into_result()` to get `Result<Value, VmError>` before combining with host errors.
- Entry point lookup: `send_execute(["main"], ...)` requires an exported `pub` entry function with the matching name/arity; a private or mismatched `main` fails with `Missing entry main`. The host passes seven arguments: forwarded CLI args plus host data directory, launcher version, launcher name, normalized Minecraft OS, normalized Minecraft arch, and detected OS version. Rune returns an integer exit code.
- Rune's `SourceLoader` trait takes a Rune `alloc::path::Path` root and `Item`; Glyph currently loads from disk (`GLYPH_RUNE_DIR`, `--rune-dir`, executable-relative paths, or compile-time repository path). Embedding the scripts in the binary is deferred; if needed, a custom `SourceLoader` is the upstream-supported mechanism.

### 2.5 Native function interop findings

Verified by compiling and running probes against the host:

- Sync native functions registered with `Module::with_crate_item(...)?; module.function("name", func).build()?;` work with `io::Result<T>` returns; `std::io::Error` is already registered by Rune's `std::io` module. Async native functions registered the same way return Rune futures (`rune-modules/src/fs.rs` does `module.function("read_to_string", async_fn)`).
- **Ownership/take behavior:** native functions taking owned `String`/`Vec` can take (move) a Rune local; reusing the moved local produces `Cannot take, value is M-000000`. This was reproduced with `fs::write_string(tmp, ...)` followed by `fs::read_to_string(tmp)`. Passing `.clone()` or using borrowed parameters avoids it.
  - Sync native functions should take `&str`/`&[T]` where possible.
  - Async native functions used by Glyph (`glyph::net::download`, `glyph::process::*`) take owned values; Rune call sites clone locals or pass fresh expressions.
- Pure Rune functions do not exhibit the same move failure in probes; values can be passed repeatedly.
- `#[derive(Any)]` types, `#[rune(get)]` fields, and `#[rune::function]` attributes are used by `rune-modules` for richer types (`process::Output`, `http::Response`). Glyph M1 avoids custom Rune types and returns tuples/objects/`Vec<String>` to keep the bridge small.
- No `eprintln!` macro exists; native `glyph::log::eprintln` writes plain stderr, while tracing bridges write structured logs.

### 2.6 Sandboxing and security model

From `book/src/sandboxing.md` and source:

- **Memory limiting:** `rune::alloc::limit::with(limit, ...)` plus Rune's `alloc` collections; not automatic for arbitrary host allocations.
- **Instruction budgeting:** `rune::budget::with(...)` limits VM instructions. The book explicitly notes that native functions can bypass budgets unless they cooperate; Glyph's native modules are trusted first-party code and are not exposed to untrusted extensions in M1.
- **Safety:** Rune uses internal `unsafe` and has a documented safety policy (`book/src/safety.md`); host boundaries must validate all data crossing from Rune into OS/network/filesystem operations. Glyph validates relative paths, ids, hashes, sizes, and archive entries in both Rune and native code.
- **Process/env:** `glyph::process` removes `GLYPH_MINECRAFT_*` auth environment variables from children. Access tokens must still be passed as Minecraft launch arguments, which exposes them in the process table; this is a Minecraft launcher limitation and is documented in `docs/ARCHITECTURE.md`.
- **Conclusion:** Rune is suitable for the launcher's core logic, but it is pre-1.0; host code must pin versions, keep the native API generic, and re-check APIs on upgrades.

### 2.7 Rune limitations relevant to Glyph

1. Pre-1.0 API surface; breaking changes are expected before 1.0. Pin `=0.14.2`.
2. No static type checker in the compiler pipeline; move/type errors can surface at runtime. Tests and defensive helpers are required.
3. Missing filesystem write/list/rename/remove operations in `rune-modules::fs`.
4. `http` lacks timeout configuration and streaming-to-file/download verification. Downloads can be large (asset objects up to ~11 MiB in the live index); streaming with atomic rename and hashing is required.
5. `process` lacks working directory and environment control; MC launch needs `gameDir`.
6. No archive extraction, SHA-1, or regex module in `0.14.2`.
7. No `eprintln!` macro; no `Vec::contains` method in `std::vec`.
8. Dynamic destructuring of unknown values emits "Pattern might panic" warnings. Use tuple field/index access (`.0`, `.1`, `entry.0`, `entry.1`) to keep builds clean.
9. Native calls bypass Rune budgets. Untrusted third-party scripts cannot receive the first-party native modules without permission-scoped wrappers.
10. `FileSourceLoader` resolves file modules at compile time; packaging a single binary requires either shipping `rune/` or a custom `SourceLoader`/embedded source approach (deferred).

## 3. PrismLauncher analysis

### 3.1 Revision, licensing, and stack

- Revision inspected: `40dc36e340238f6966c5f343d2ecd05712079fbc` (2026-12-21).
- License: `GPL-3.0-only` (`COPYING.md`: "version 3"; source headers use `SPDX-License-Identifier: GPL-3.0-only`; `LICENSE` is GPLv3 text). Some incorporated third-party notices are Apache-2.0, LGPLv3, GPL-2.0-or-later, etc., in `COPYING.md`.
- Language/stack: C++23 (`CMakeLists.txt` sets `CMAKE_CXX_STANDARD 23`), Qt 6.8+, CMake/ECM, `cmark`, `tomlplusplus 3.2.0`, `zlib`, optional `LibArchive`, `Qt6::DBus` on Linux. It is a Qt desktop application, not a CLI.
- Scale observed: 779 C++/header files under `launcher/` in the sparse checkout.
- Implication: PrismLauncher is a large, mature GPL-3.0-only Qt codebase. Glyph must be independently implemented; our GPL-3.0-only license keeps compatibility if any behavior is reimplemented and if Slint is adopted.

### 3.2 Architecture observed

- `Application` owns application-wide services and launch/UI coordination.
- `InstanceList` / `BaseInstance` / `MinecraftInstance` model instances; `MinecraftInstance` exposes `gameRoot()`, `instanceRoot()`, `getNativePath()` (`natives/`), `createLaunchTask()`, classpath/main-class access, launch environment/variables, and argument processing.
- `LaunchController` orchestrates account selection, login/reauthentication, launch task creation, progress, and failure handling (`LaunchController.cpp`).
- Launch is a step pipeline in `MinecraftInstance::createLaunchTask` (`MinecraftInstance.cpp:1144+`): metadata/load check, AutoInstallJava, CheckJava, VerifyJavaInstall, pre-launch command, PrintInstanceInfo, ExtractNatives, ReconstructAssets, LauncherPartLaunch, post-exit command, QuitAfterGameStop.
- `LaunchProfile::getLibraryFiles` builds the classpath: active libraries first, **main jar last** (`LaunchProfile.cpp`: "order is important here, add main jar last to the lists"), then native-library classifiers into native jars. `MinecraftInstance::getClassPath()` returns that jar list.
- `Library::isActive` evaluates rules starting from `Disallow` when rules exist, then each matching rule's action overrides (`Library.cpp:239-253`). `Library::getCompatibleNative` chooses precise/legacy classifier keys. Legacy Mojang libraries with `natives` + `downloads.classifiers` are extracted by `ExtractNatives` into `instanceRoot()/natives/`, deleting the old directory first. Modern classifier-native libraries (Maven names with `:natives-linux` etc.) are treated as ordinary artifacts and placed on the classpath, matching the Minecraft wiki history that `natives`/`classifiers` were removed in 1.19-pre1.
- `MojangVersionFormat.cpp` parses version JSON (`minecraftArguments`, `assetIndex`, libraries, `natives`, `rules`, downloads); current `Rule.cpp` only models `os.name`, so Glyph implements the fuller public rule schema (arch, version regex, versionRange, features) in Rune for current metadata.
- Java discovery: `JavaUtils::FindJavaPaths` scans `JAVA_HOME`, `PATH`, registry keys (Windows), `/Library/Java/JavaVirtualMachines` and SDKMAN/ASDF directories (macOS), and known platform locations; `JavaInstallList` runs `JavaChecker` concurrently, parses `java.version`/`os.arch`/vendor, and builds a version list. `JavaChecker` invokes Java and parses properties from output.
- Assets: `AssetUpdateTask` downloads the asset index, then `AssetsIndex::getDownloadJob()` builds object downloads from a resource base URL. `MinecraftInstance` uses `assets/` and `libraries/` central directories plus per-instance `minecraft/`, `patches/`, `natives/`.
- Mod platforms are isolated under `launcher/modplatform/`: Modrinth, CurseForge/Flame, FTB, ATLauncher, Technic, Packwiz, and helpers. Tasks use a common `Task`/`ConcurrentTask`/`SequentialTask` model.

### 3.3 What Glyph adopts vs. rejects

Adopt as behavior (independently implemented in Rune):

- Library order: active classpath libraries in metadata order, main/client jar last.
- Rules: no rules or empty rules => allowed; non-empty rules start disallowed and matched rules apply action.
- Legacy `natives`/`classifiers` extraction; modern native-classifier artifacts stay on the classpath.
- Asset index + object storage under `assets/indexes/<id>.json` and `assets/objects/<2>/<hash>`.
- Instance folder containing its own game directory and `natives/`.
- Java discovery candidates across `JAVA_HOME`, `PATH`, and platform roots.

Reject for Glyph:

- Qt/C++, monolithic UI coupling, and GPL-incompatible dependencies.
- Moving launch logic into Rust or embedding a general-purpose scripting layer only as an add-on. Glyph inverts control: Rune owns the workflow; Rust is a minimal host.

## 4. Minecraft metadata findings (live, 2026-12-27)

### 4.1 Version manifest

`version_manifest_v2.json` reported:

- `latest.release = "26.4.1"`, `latest.snapshot = "26.4.1"` (the snapshot field currently equals the release).
- 936 version entries.
- Manifest entry fields: `id`, `type`, `url`, `time`, `releaseTime`, `sha1`, `complianceLevel`.

### 4.2 Version JSON `26.4.1`

- `id = "26.4.1"`, `type = "release"`, `mainClass = "net.minecraft.client.main.Main"`.
- `javaVersion = { component: "java-runtime-epsilon", majorVersion: 25 }`.
- `assets = "36"`; `assetIndex = { id: "36", sha1: "0ce67b61...", size: 626816, totalSize: 485393412, url: ... }`.
- `downloads.client = { sha1, size: 42629497, url }`.
- `logging.client = { type: "log4j2-xml", argument: "-Dlog4j.configurationFile=${path}", file: { id: "client-1.21.2.xml", sha1, size: 1073, url } }`.
- 115 libraries. On this Linux host, 54 libraries have no rules; 61 have rules (platform selection); there are **zero** `natives` keys, zero `downloads.classifiers`, and zero `extract` keys in this version. Native libraries are separate Maven coordinates such as `org.lwjgl:lwjgl:3.4.3-mojang:natives-linux` with `downloads.artifact` and a Linux allow rule.
- `arguments` has keys `default-user-jvm`, `game`, `jvm`.
  - `default-user-jvm` was added in 26.1 snap2 (Minecraft wiki history). It contains conditional default JVM arguments, including memory flags (`-XX:ErgoHeapSizeLimit=4G`, `-XX:MaxRAMPercentage=25`, `-XX:+UseCompactObjectHeaders`, `-XX:+AlwaysPreTouch`, `-XX:+UseStringDeduplication`) plus OS-conditional GC flags (`-XX:+UseZGC` allowed on osx, linux, and windows with `os.versionRange.min = "10.0.17134"`; older Windows gets `-XX:+UnlockExperimentalVMOptions`, `-XX:+UseG1GC`, etc.). The wiki describes it as "default values for a launcher's custom JVM arguments field"; Glyph applies these before `arguments.jvm` when the user has no custom `jvm_args`, and substitutes custom `jvm_args` instead when configured.
  - `arguments.jvm` includes OS rules, `-Djava.library.path=${natives_directory}/java`, `-Djna.tmpdir=${natives_directory}/jna`, `-Dorg.lwjgl.system.SharedLibraryExtractPath=${natives_directory}/lwjgl`, `-Dio.netty.native.workdir=${natives_directory}/netty`, launcher brand/version properties, `-cp`, `${classpath}`. Glyph creates those subdirectories under `natives/`.
  - `arguments.game` includes `--username`, `--version`, `--gameDir`, `--assetsDir`, `--assetIndex`, `--uuid`, `--accessToken`, `--clientId`, `--xuid`, `--versionType`, and feature-gated `--demo`, custom resolution, and quick-play flags. Glyph evaluates features with quick-play/demo false and custom resolution true only when width/height are provided.
- `os.versionRange` semantics: Minecraft wiki documents the interval as `[min, max)` (min inclusive, max exclusive). Glyph implements that. `os.version` (legacy regex rule) is also supported through a minimal regex native primitive.
- `1.21.11` (Java 21, no `default-user-jvm`), `1.21.1` (Java 21), `1.20.6` (Java 21), and `1.20.1` (Java 17) also have no `natives`/`classifiers` keys. `1.12.2` has `minecraftArguments` (legacy string) and 5 `natives`/`classifiers` libraries. Glyph M1 parses both argument styles and legacy classifiers, but only modern versions are verified live; Java 8 is not installed on the development machine.

### 4.3 Asset index `36`

- Keys: `objects` only (no `virtual` / `map_to_resources` flags in this index; Glyph rejects those legacy flags explicitly).
- 5,404 objects, total uncompressed size 485,393,412 bytes (~463 MiB), largest object 11,284,337 bytes.
- Object path convention: `assets/objects/<hash[0..2]>/<hash>`, URL base `https://resources.download.minecraft.net/<hash[0..2]>/<hash>`. Multiple names can reference the same hash, so Glyph deduplicates by destination path.

## 5. GUI framework evaluation (M3 selected and implemented)

Requirements: native Linux-first (X11/Wayland), Windows/macOS later, low overhead, no Electron/Qt, GPL-3.0-only compatible, scalable to launcher instance lists/log viewer/settings, and compatible with a Rune-owned command/state layer.

| Framework | Version inspected | License | Model | Assessment |
| --- | --- | --- | --- | --- |
| Slint | `1.19.1` (`cargo info`, release v1.19.1 LICENSE) | `GPL-3.0-only OR LicenseRef-Slint-Royalty-free-2.0 OR LicenseRef-Slint-Software-3.0` | Declarative `.slint` DSL compiled into Rust; finished native backends (winit, software/Femtovg, accessibility); MSRV 1.95. | **Chosen and implemented in M3.** GPL-3.0-only aligns with PrismLauncher and Glyph; selected minimal features `std`, `backend-winit`, `renderer-software`, `compat-1-2`; Rust bridge hosts worker Rune VM/JSON dispatch while Rune owns commands/state. Tradeoff: Rust host maps state to Slint properties; Slint DSL adds a build step and MSRV bump. |
| Iced | `0.14.0` (`cargo info`) | `MIT` | Pure Rust Elm architecture (Message/update/view), `wgpu`/`tiny-skia` default features, MSRV 1.88. | Viable alternative, especially if MIT licensing of UI layer becomes a requirement. Tradeoff: more compile time and boilerplate for complex layouts; no declarative UI DSL; no Rune binding advantage over Slint. |
| egui / GTK / Qt / Electron | not selected | — | Immediate mode / C bindings / heavy runtimes. | Rejected: Qt/Electron violate project constraints; GTK adds C/GObject stack; egui is less suited to accessible desktop chrome. |

Decision: Slint `1.19.1` is implemented as the M3 native GUI (`ui/main.slint`, `src/gui.rs`, `build.rs`). The CLI remains available; the GUI uses a worker thread with a compiled Rune unit and Rune `gui::dispatch` JSON actions, and headless tests use `i-slint-backend-testing = =1.19.1` with debug info enabled in debug builds. Verified on Linux Hyprland/Wayland; Windows/macOS GUI execution remains unverified.

## 6. Rune vs. Rust boundary

| Launcher capability | Owner | Rationale / verified gap |
| --- | --- | --- |
| CLI command parsing and workflow dispatch | Rune | Core application logic; `rune/main.rn` + `commands.rn`. |
| Config defaults, load, validation, save | Rune (`toml` + `glyph::fs`) | Native fs only supplies read/write/atomic rename. |
| Java candidate path enumeration | Rust (`glyph::platform`) | OS-specific env/registry/directory scanning is OS integration; returns raw paths only. |
| Java version parsing, probing fallback, selection, overrides | Rune | Uses `release` file via fs and `glyph::process::run_captured("java", ["-version"])`; selection policy in Rune. |
| Version manifest fetch/cache/resolution | Rune (`http` + `json` + `select` timeout) | Pure metadata; small JSON. |
| Version metadata fetch, SHA-1 verification, cache | Rune (`http`, `json`, `glyph::crypto`) | Hash primitive native; policy/orchestration Rune. |
| Rules evaluation (OS/arch/versionRange/version regex/features) | Rune (`rules.rn`) | Regex matching is a native primitive (`glyph::util`). |
| Library/classifier/asset plan construction | Rune (`metadata.rn`) | Includes path validation, dedup, classpath ordering, asset URL building. |
| Download scheduling, retries, bounded concurrency | Rune (`future::join` batches, `download.rn`) | Native `glyph::net::download` transfers one verified file. |
| Streaming file download, timeout, hashing, atomic rename | Rust (`glyph::net`) | Rune `http` lacks timeout/streaming-to-file; reqwest is already in the dependency graph. Shared `LazyLock<reqwest::Client>` pool. |
| Legacy native-jar extraction | Rune calls `glyph::archive::extract_zip` | Archive API and zip-slip/size protections native; selection/policy Rune. |
| Instance metadata and directory layout | Rune (`instance.rn` + fs helpers) | Native fs gives read/write/list/remove/rename/canonicalize. |
| Launch argument construction/substitution/redaction | Rune (`launch.rn`) | Core launcher logic; features/placeholders/rules all Rune. |
| Process launch and Java probe execution | Rust (`glyph::process`) | Rune `process` lacks cwd/env; native strips auth env vars. |
| Auth session read (temporary PoC) | Rust (`glyph::auth`) | Reads `GLYPH_MINECRAFT_*` env into a tuple; never logs; future real auth flow in Rune. |
| Logging and stderr bridge | Rust (`glyph::log`) | Host tracing subscriber; Rune lacks `eprintln!`. |
| Regex matching | Rust (`glyph::util`) | No Rune regex module; used for legacy `os.version` rules and id validation. |
| GUI (M3) | Rust host + Slint bridge (`src/gui.rs`, `ui/main.slint`); logic in Rune (`rune/gui.rn`, `launch_flow.rn`, `installer.rn`) | Implemented on Linux; Rust only hosts events, projects JSON state to Slint properties, and forwards callbacks; Rune owns all launcher actions/state and redaction requests. |
| Extension sandbox (M6) | Rust host capability wrappers; extension logic in Rune | Future work; explicit permissions and separate VM. |

## 7. Security, limitations, and open risks

1. **Authentication (M2 implemented; interactive validation pending).** `rune/auth.rn` implements Microsoft device-code OAuth, Xbox Live, XSTS, Minecraft login, ownership/profile verification, and token refresh; `rune/accounts.rn` manages multiple accounts and selection; `glyph::keyring` stores refresh/Minecraft tokens in the OS keyring (no tokens in logs/config/accounts.json). A temporary complete `GLYPH_MINECRAFT_*` environment session remains for automation. Access tokens are still passed as Java arguments (visible in process table) because Minecraft requires it. Interactive sign-in with a real registered/approved Entra app and a real authenticated launch remain unverified; see §7.1 and `docs/AUDIT-M1.md`.
2. **SHA-1 integrity only.** Mojang metadata uses SHA-1; collisions are theoretically feasible but not practical against Mojang's CDN threat model here. Download transport uses TLS (rustls) with explicit timeouts. SHA-256/other hashes can be added when metadata supports them; do not reuse SHA-1 for auth.
3. **Untrusted archives and files.** `glyph::archive` rejects absolute paths, `..`, drive prefixes, backslashes, and enforces 20,000 entries / 1 GiB uncompressed limits. Downloaded files use sibling temporary files, size+SHA-1 verification, then rename.
4. **Pre-1.0 Rune.** APIs may break; pin `=0.14.2`, keep Rune probes/self-tests, and re-verify upstream source before upgrades. Native owned-String move behavior must be respected.
5. **No single-binary script embedding yet.** The binary needs `rune/` beside it or `GLYPH_RUNE_DIR`/`--rune-dir`. Embedding via custom `SourceLoader` is a packaging improvement.
6. **Legacy Minecraft formats.** `minecraftArguments`, legacy `natives` extraction, and `os.version` regex are implemented structurally but not verified live because Java 8 is unavailable and modern versions are the M1 target. `inheritsFrom` (needed for Forge/Fabric etc.) is explicitly rejected in M1. Legacy `virtual`/`map_to_resources` asset indexes are rejected explicitly.
7. **No Java auto-download.** M1 discovers local Java; M4 will add managed runtimes.
8. **Cross-platform.** Linux is verified on the development machine. Windows/macOS code paths exist (data dirs, Java roots, path separator, `java.exe`, OS version detection) but are not compiled/run on those platforms in M1.
9. **Rune budget bypass via native modules.** First-party native modules are trusted and broad; third-party extension permissions must wrap capabilities and not expose `glyph::process`, `glyph::auth`, or arbitrary filesystem access directly.
10. **Dynamic typing warnings/move errors.** Keep tuple/object access field-based, use borrowed sync native params, and clone reused locals for owned async native calls.

## 7.1 M2 authentication research (2026-12-27)

- Microsoft identity platform device authorization flow (`https://learn.microsoft.com/en-us/entra/identity-platform/v2-oauth2-device-code`): `POST /{tenant}/oauth2/v2.0/devicecode` and `/token` with `grant_type=urn:ietf:params:oauth:grant-type:device_code`; expected errors `authorization_pending`, `authorization_declined`, `bad_verification_code`, `expired_token`; `slow_down` handled with +5 s interval; refresh tokens via `/token` with `grant_type=refresh_token` (`v2-oauth2-auth-code-flow`). Device code responses provide `device_code`, `user_code`, `verification_uri`, `expires_in`, `interval` (no `verification_uri_complete` currently).
- Current Minecraft auth documentation (`https://minecraft.wiki/w/Microsoft_authentication`, `https://minecraft.wiki/w/Mojang_API`, 2026-12-27) specifies the `consumers` tenant (tenant ID/common fail with `XboxLive.signin`), `XboxLive.signin` plus `XboxLive.offline_access` for refresh tokens, XBL `https://user.auth.xboxlive.com/user/authenticate` with `RpsTicket=d=<MS token>`, XSTS `https://xsts.auth.xboxlive.com/xsts/authorize` with `RelyingParty=rp://api.minecraftservices.com/` and `SandboxId=RETAIL`, Minecraft login `POST https://api.minecraftservices.com/authentication/login_with_xbox` (`identityToken`), ownership via `GET /entitlements/license?requestId=<v4 UUID>` (fallback `/entitlements/mcstore`), and profile `GET /minecraft/profile`. `DisplayClaims.xui[0].xid` is the XUID (`--xuid ${auth_xuid}`); `uhs` is the user hash used in `XBL3.0 x=<uhs>;<xsts>`.
- Current PrismLauncher source (commit `40dc36e340238f6966c5f343d2ecd05712079fbc`) uses `/launcher/login` with `{"xtoken":"XBL3.0 x=<uhs>;<xsts>","platform":"PC_LAUNCHER"}` and `/entitlements/license?requestId=...`; Glyph implements `/launcher/login` as primary with documented `/authentication/login_with_xbox` fallback on 404/405. Unauthenticated live probes confirmed both endpoints exist and validate different body fields (`xtoken` vs `identityToken`); `/entitlements/license`, `/entitlements/mcstore`, and `/minecraft/profile` all return 401 without a bearer token.
- Mojang approval requirement: Minecraft Help (`https://help.minecraft.net/hc/en-us/articles/16254801392141-Java-Edition-Game-Service-API-Review-or-Application-Process`) states new third-party apps are manually allowlisted; Entra apps created after May 2023 must request access via `https://aka.ms/mce-reviewappid`. Glyph bundles no client ID and requires a user-registered public client (`Allow public client flows = Yes`, no client secret, no redirect URI needed for device code).
- XSTS error codes mapped from current wiki/Prism source: `2148916227` banned, `2148916229` guardian restriction, `2148916233` no Xbox account, `2148916234` ToS, `2148916235` region, `2148916236`/`2148916237` age/playtime, `2148916238` child/family, `2148916262` invalid request.
- Keyring: `keyring 4.2.0` (stable; MIT OR Apache-2.0; Rust 1.88) `v1` feature uses Secret Service on Linux (zbus), Keychain on macOS, Credential Manager on Windows. A real Secret Service roundtrip passed on the development machine. Production stores only refresh token + Minecraft access token in the keyring; `accounts.json` stores non-secret metadata.

## 7.2 M3 Slint and quick-play research (2026-12-27)

- `slint 1.19.1` (crate metadata verified): MSRV `1.95`, license `GPL-3.0-only OR LicenseRef-Slint-Royalty-free-2.0 OR LicenseRef-Slint-Software-3.0`; selected features `std`, `backend-winit`, `renderer-software`, `compat-1-2` avoid OpenGL/accessibility/system-tray overhead while supporting X11/Wayland via winit/softbuffer. `slint-build 1.19.1` compiles `.slint` in `build.rs`; `CompilerConfiguration::with_debug_info` enables testing metadata in debug builds. `slint::platform::set_platform` and `slint::run_event_loop` are available; the host uses a UI-thread event loop and a worker thread with a Tokio runtime, with UI updates delivered through a polled channel.
- Headless testing: `i-slint-backend-testing = "=1.19.1"` provides `init_no_event_loop()` for unit-style smoke tests and `init_integration_test_with_mock_time()`/`init_integration_test_with_system_time()` for event-loop tests. `ElementHandle` accessibility queries and default actions require Slint compiler debug info (`with_debug_info` or `SLINT_EMIT_DEBUG_INFO=1`); labels/ids on std widgets provide a stable headless click surface.
- Quick play (Minecraft 1.20+ metadata; current `26.4.1` and `1.20.4` verified live): `arguments.game` has rule-gated tokens `--quickPlayPath ${quickPlayPath}`, `--quickPlaySingleplayer ${quickPlaySingleplayer}`, `--quickPlayMultiplayer ${quickPlayMultiplayer}`, `--quickPlayRealms ${quickPlayRealms}` with features `has_quick_plays_support`, `is_quick_play_singleplayer`, `is_quick_play_multiplayer`, `is_quick_play_realms`. `--quickPlayPath` is relative to the run directory (`game_dir`), e.g. `quickplay.log`; `--quickPlaySingleplayer` receives the world folder name; `--quickPlayMultiplayer` receives `host[:port]`. PrismLauncher uses `--quickPlayMultiplayer` for quick-play versions and falls back to `--server`/`--port` when metadata lacks quick-play support (`MinecraftInstance.cpp` processMinecraftArgs). Glyph sets `has_quick_plays_support` plus the singleplayer/multiplayer feature, supplies `quickPlayPath = quickplay.log`, validates mutually exclusive `--server`/`--world`, and uses `--server`/`--port` fallback only for legacy metadata.

## 7.3 M3.1 launcher shell, Slint testing, and Wayland research (2026-12-27)

- Slint `1.19.1` built-ins verified from local crate/compiler source: `Window` supports `no-frame`, `resize-border-width`, `minimized`, `maximized`, and `close()`; `WindowMoveArea` handles frameless dragging; `FocusScope` + `key-pressed` handles global shortcuts, with `event.modifiers.control` and `event.text` for printable keys/comma. The M3.1 shell uses `no-frame: true` with a 6px resize border, custom close/minimize/maximize buttons, and `WindowMoveArea` in the toolbar. Compositor blur/vibrancy is not assumed; charcoal surfaces are opaque. If a compositor ignores `no-frame`, native decorations appear above the app toolbar and the window remains usable.
- Slint window SVG support: the `slint` crate has no separate `svg` feature; SVG decoding is enabled through the selected winit/software backend dependency graph. SVG files must be well-formed XML starting with `<svg>`; leading `//` comment lines were rejected by the SVG decoder during M3.1 development (use valid SVG/XML comments instead). All `ui/assets/` artwork is original GPL-3.0-only path data.
- Slint testing backend details: `i-slint-backend-testing = "=1.19.1"` with default features provides `init_no_event_loop()`, `ElementHandle` accessibility queries, and default actions when Slint debug info is enabled. Enabling `features = ["internal"]` fails to compile from the crates.io package because `i-slint-backend-testing-1.19.1/lib.rs` `include_bytes!` references `../../../tests/screenshots/fonts/NotoSans-*.ttf` files not packaged in the crate. The permanent smoke test therefore stays on public APIs and dispatches keyboard events with `Window::dispatch_event(WindowEvent::KeyPressed/KeyReleased)`; modifiers are represented by the Slint `Key` unicode values (`Control` U+0011, `Escape` U+001B). A temporary snapshot harness used the `renderer-software` dev feature and `TestingBackendOptions { renderer_name: Some("software") }` to capture 15 headless PPM/PNG comparisons; the harness and extra feature were removed after review.
- Slint layout findings from headless review: root view layouts need explicit `width: 100%; height: 100%` or they shrink to preferred content width when a section has small intrinsic children; `TextButton` needs intrinsic layout width (`max(min_width, layout.preferred-width)`) rather than horizontal stretch; settings scroll content needs `width: max(parent.width, 380px)` and `alignment: start`; keeping the editor Save/Preview footer outside the `ScrollArea` preserves accessibility queries and layout stability. These fixes were verified visually in headless snapshots and the final Wayland capture.
- Wayland verification environment: Sway 1.12 headless wlroots (`WLR_BACKENDS=headless`, `WLR_RENDERER=pixman`, `WLR_LIBINPUT_NO_DEVICES=1`) on an isolated `XDG_RUNTIME_DIR` with output `HEADLESS-1` 1120x760 and `default_border none`. Final `glyph gui --data-dir /tmp/glyph-m31-demo` opened a focused frameless 1120x760 window with empty stderr; `grim` captured the rendered window. `swaymsg -t get_seats` showed `seat0` capabilities `0` (no input devices); `wtype` 0.4 created a virtual keyboard (`capabilities=2` while alive) and sent a custom keymap + keycode 1, but Sway headless did not deliver those key events to the client (observed as no change and verified via Wayland debug trace). No live user desktop focus was touched. Therefore shortcut callbacks and button actions are verified by Slint's headless event/accessibility tests, while real Wayland verification proves window creation, sizing, rendering, and frameless behavior. Interactive drag/minimize/maximize behavior across compositors and Windows/macOS remains unverified.
- Device-code URL handling: while the single Rune GUI worker awaits `auth::poll_device_code`, `glyph::ui::device_code` delivers the verification URI/code to Slint. The Open Browser callback must not enqueue another Rune action (the worker is busy); `auth::parse_device_response` and Rune `open_url` validate HTTP(S) scheme/control characters, and a narrow native `open_http_url` boundary revalidates them before calling the OS opener (`xdg-open`/`open`/`explorer`). This preserves Rune policy ownership for normal actions and avoids a busy rejection in the login modal.

## 7.4 M3.2 visual system, theming, and avatar research (2026-12-28)

- **System color scheme:** Slint's `Palette` global (`std-widgets.slint`) exposes `color-scheme` with `unknown`/`light`/`dark`. On Linux, `i-slint-backend-winit`/Slint core resolves the preferred scheme through desktop settings (`xdg_desktop_settings`) and the winit theme portal; unknown resolves dark in Glyph. M3.2 maps `ui_theme` (`dark`/`light`/`system`) to `Theme.dark` and derives accent hover/pressed/on-accent and all surface/text/border tokens from the validated `ui_accent` hex value (luminance chooses light or dark on-accent text). The Rune config default remains `dark`; `system` is selectable and validated. A live desktop portal theme change was not exercised; headless tests verify selections and persistence, and `unknown` falls back to dark.
- **Slint color/surface and transparency findings:** Slint color literals accept `#RRGGBBAA` alpha; `Rectangle.background`, `Window.background`, and `Image.colorize`/`opacity` work with alpha as expected. The winit backend creates the window with transparent attributes; an opaque `Window.background` guarantees an opaque fallback on compositors/renderers that ignore surface alpha (for example softbuffer behavior differs across X11/Wayland). With `ui_transparency = true`, `Theme.window-backdrop` becomes `transparent` and surface tokens carry roughly 50–90% alpha; overlapping root/panel layers composite to a readable but visibly translucent body, with rounded corners clipped by the root `clip: true` + `border-radius`. Verified in isolated headless Sway Wayland at 1000x720 with `grim`: opaque dark corners/background were solid (`#1c1c1e`), while light-translucent corners sampled `#000000` (compositor background) and the toolbar sampled `#d8d8db` over black, proving real compositor alpha. Compositor blur/vibrancy and screenshot blur are not implemented.
- **Slint layout/compiler findings from M3.2 review:** only `width`/`height`/`preferred-*` properties accept percent values; `Rectangle.x/y` need length expressions (for example `(parent.width - 324px) / 2`). `Path` has no `stroke-opacity`; encode alpha in `stroke` (`#ffffff38`). `Text` ignores `padding-left`/`padding-right` (warnings from slint-build); apply padding to a wrapping layout instead. A `ScrollArea` clips and hides offscreen children from `ElementHandle` accessibility queries, so headless tests must expose primary navigation at the top or size the window so controls are visible. A fixed-width centered `FlexboxLayout` (324px = 5×60px tiles + 4×6px gaps) gives a stable 5×2 icon picker at all widths; `FlexboxLayout` wrapping with full width otherwise produced awkward 9+1 rows. SVG assets must be valid XML without leading `//` comments; all instance, fallback avatar, watermark, and theme icons are original GPL-3.0-only artwork.
- **Avatar crop and caching:** Minecraft 64x64 skins place the 8x8 face at UV (8,8) and the hat overlay at (40,8); Glyph's Rust presentation layer decodes cached PNG skins with `image` (`png` feature only), blends the overlay over the base face with straight-alpha compositing, and upscales the 8x8 result into a 64x64 `slint::Image`. Skins smaller than 16x16 are rejected; overlay blending requires at least 48x24. Cached files are `data_dir/cache/avatars/<uuid>.png`, downloaded by Rune through `glyph::net::cache_asset` (bounded size/timeout, exclusive temp + atomic rename, no hash since profile skins are not hash-addressed); `accounts.json` stores only non-secret `skin_url`/`skin_variant` and refresh keeps/updates them. Missing/corrupt/invalid files fall back to four deterministic original SVG heads selected from name/UUID. `chrono` with `clock`/`std` (already transitively present) formats unix timestamps in host-local time; no timezone or metadata is fabricated.
- **Headless review harness:** `i-slint-backend-testing` with `TestingBackendOptions { renderer_name: Some("software") }`, `mock_time: false`, `slint::platform::update_timers_and_animations()`, and short sleeps rendered 34 PPM/PNG snapshots at 1000x720, 1120x760, 1280x800, and 900x620 for visual review. `renderer-software` was a temporary dev-dependency feature only; the harness and extra feature were removed before commit, leaving the permanent smoke test on plain `i-slint-backend-testing = "=1.19.1"`. Isolated headless Sway (1000x720, `default_border none`) captured both opaque dark and light-translucent runs with `grim`; Sway had no input devices, so real Wayland verification covers window creation, sizing, rendering, alpha, and frameless behavior, while callbacks/shortcuts remain covered by the headless Slint tests. The live Hyprland desktop was not touched.

## 7.5 M4 managed Java runtime research (2026-12-28)

- Adoptium API (live verified 2026-12-28): `GET https://api.adoptium.net/v3/info/available_releases` returned available releases `[8, 11, 16..27]`, `most_recent_feature_release: 27`, `most_recent_lts: 25`. `GET /v3/assets/latest/{major}/hotspot?architecture={arch}&image_type=jdk&os={os}&vendor=eclipse` returns a JSON array with `release_name`, `version.major`/`openjdk_version`, and `binary` (`os`, `architecture`, `image_type`, `package.name`, `package.link`, `package.size`, `package.checksum` = SHA-256, `package.checksum_link`). Example live JDK 21: `jdk-21.0.13.1+2`, `OpenJDK21U-jdk_x64_linux_hotspot_21.0.13.1_2.tar.gz`, 207,869,899 bytes, checksum `bb8a93f9ae6e7a693b2b721e85dbeff26ae1a77447985a8d7afcdd9c7cf6222e`; live JDK 25 was 134 MiB. Glyph maps Minecraft OS/arch names (`linux`/`osx`/`windows`, `x86_64`/`x86`/`arm64`/`arm32`) to Adoptium (`linux`/`mac`/`windows`, `x64`/`x86`/`aarch64`/`arm`), requires image type `jdk`, valid 64-hex SHA-256, positive size ≤2 GiB, safe package basename, and rejects HTTPS metadata referencing an HTTP package URL. Metadata is fetched through bounded `glyph::net::request` with Rune retry/backoff (`remote::fetch_text`).
- Live Linux JDK archive layout: Temurin 21 tar.gz had 542 tar entries (directories, regular files, and 205 symlinks), with all 205 symlinks being relative legal-document links (`legal/<module>/... -> ../java.base/...`) whose targets are regular files inside the archive; one top-level `jdk-21.0.13.1+2/` directory; `bin/java` is executable. The safe extractor therefore supports only validated internal relative symlinks: targets are lexically confined to the extraction root, deferred until regular files/directories are extracted, required to exist, required not to be symlinks themselves, canonicalized within the destination, and created exclusively on Unix. All other entry types (hardlinks, devices, FIFOs, unsupported headers) are rejected. Archive limits are 20,000 entries and 1 GiB uncompressed; duplicates, traversal, absolute/Windows-unsafe/control paths, and existing destinations are rejected; regular-file executable bits are sanitized (`mode & 0o755`, owner rw bits ensured, setuid/setgid stripped). `extract_zip` remains the Windows JDK path and rejects symlinks.
- Integrity and installation findings: Adoptium checksums are SHA-256, while Mojang metadata uses SHA-1; native `glyph::crypto::sha256_{string,file}` and `glyph::net::download_sha256` were added (same exclusive temp streaming, size enforcement, atomic rename, cancellation, timeout, and cleanup as SHA-1 download). SHA-256 download mismatch/corruption leaves no target and no temp file. After extraction, Glyph probes the staged `bin/java` (or `bin/java.exe` / `Contents/Home/bin/java`), requires the reported major to match the requested major, computes SHA-256 of `release` and the executable, and writes `.glyph-java.json` before atomically renaming the JDK root into `data_dir/java/<major>/` (backup/restore on failure; unique `.work-<uuid>` cleaned on success/error). Health verification re-checks marker fields, hashes, and runtime probe; repair reinstalls damaged/missing-marker runtimes. Runtime removal canonicalizes under `data_dir/java`, refuses symlinks/unmanaged paths, and clears matching global/instance Java paths. A `.lock` directory serializes Java install/remove/repair with 1-hour stale recovery; this addresses M-9 for managed Java operations while other concurrent instance metadata/natives writes remain a documented residual.
- Selection/config findings: discovery merges OS candidates with managed runtimes; managed runtimes are excluded from native duplicate scanning by path containment. Selection skips unhealthy entries, prefers a healthy exact major (managed before system), then the lowest compatible major, and the highest major when unconstrained; explicit CLI/instance/global overrides fail closed. With `java_auto_install=true`, a required major with no compatible healthy runtime installs that exact Temurin major; otherwise install/plan/launch fail with actionable errors. Installer now returns nonzero without writing instance metadata when selection fails (M-5), retaining only a compatible stored per-instance Java path as reinstall fallback. Live Linux tests installed, executed, repaired, and removed Temurin 21/25; Windows/macOS live execution remains unverified. All archive/JDK handling stays behind native transport/extraction/hash primitives; Rune owns policy, metadata validation, marker rules, selection, cleanup, and workflows for CLI and Slint.

## 8. Primary sources

- Rune repository at tag `0.14.2` (commit `971350fde49f3ee8ee05f0e8f4416919f298738c`):
  - `crates/rune-modules/Cargo.toml`, `src/lib.rs`, `src/http.rs`, `src/fs.rs`, `src/process.rs`, `src/json.rs`, `src/toml.rs`, `src/time.rs`, `src/base64.rs`
  - `crates/rune/src/compile/context.rs`, `crates/rune/src/compile/source_loader.rs`, `crates/rune/src/source.rs`, `crates/rune/src/sources.rs`, `crates/rune/src/build.rs`
  - `crates/rune/src/runtime/vm.rs`, `crates/rune/src/runtime/vm_execution.rs`, `crates/rune/src/runtime/vm_error.rs`
  - `crates/rune/src/modules/future.rs`, `crates/rune/src/modules/string.rs`, `crates/rune/src/modules/vec.rs`, `crates/rune/src/modules/object.rs`, `crates/rune/src/modules/io.rs`
  - `book/src/async.md`, `book/src/sandboxing.md`, `book/src/safety.md`, `book/src/items_imports.md`, `examples/examples/minimal.rs`, `examples/examples/native_function.rs`, `examples/examples/tokio_spawn.rs`
- Rune release/crate metadata: https://github.com/rune-rs/rune/releases (0.14.2), https://docs.rs/rune/0.14.2/rune/, https://docs.rs/rune-modules/0.14.2/rune_modules/
- PrismLauncher at commit `40dc36e340238f6966c5f343d2ecd05712079fbc`: `COPYING.md`, `LICENSE`, `CMakeLists.txt`, `launcher/LaunchController.cpp`, `launcher/minecraft/MinecraftInstance.cpp`, `launcher/minecraft/LaunchProfile.cpp`, `launcher/minecraft/Library.cpp`, `launcher/minecraft/Library.h`, `launcher/minecraft/Rule.cpp`, `launcher/minecraft/MojangVersionFormat.cpp`, `launcher/minecraft/launch/ExtractNatives.cpp`, `launcher/minecraft/update/AssetUpdateTask.cpp`, `launcher/java/JavaUtils.cpp`, `launcher/java/JavaInstallList.cpp`, `launcher/java/JavaChecker.cpp`, `launcher/modplatform/`.
- Minecraft metadata fetched live 2026-12-27: `version_manifest_v2.json`, `26.4.1.json`, asset index `36.json`, historical `1.21.11`, `1.21.1`, `1.20.6`, `1.20.1`, `1.12.2`.
- Minecraft Wiki `Client.json` (raw wikitext, 2026-12-27): `default-user-jvm` description/history, `versionRange` `[min,max)` semantics, 1.19-pre1 native format change, quick-play feature flags.
- GUI metadata: crates.io/docs.rs and upstream tags for `slint 1.19.1` and `iced 0.14.0`; Slint `v1.19.1` `Cargo.toml` license expression `GPL-3.0-only OR LicenseRef-Slint-Royalty-free-2.0 OR LicenseRef-Slint-Software-3.0` and `LICENSE.md` (GPLv3/GPL-3.0-only, royalty-free 2.0 with embedded exclusion, commercial; Rust MSRV 1.95); Iced `0.14.0` `LICENSE` is MIT. Slint `1.19.1` features/API verified from local crate source; testing backend README covers `init_no_event_loop` and `ElementHandle` debug-info requirement.
- M2 authentication sources: Microsoft Learn `v2-oauth2-device-code.md` and `v2-oauth2-auth-code-flow.md` (MicrosoftDocs/entra-docs, fetched 2026-12-27); Minecraft Wiki `Microsoft_authentication` and `Mojang_API` wikitext (fetched 2026-12-27); Minecraft Help article `16254801392141`; PrismLauncher auth steps at commit `40dc36e340238f6966c5f343d2ecd05712079fbc`; `keyring 4.2.0` / `keyring-core 1.1.1` source; unauthenticated endpoint probes to `api.minecraftservices.com`.
- M3 GUI/quick-play sources: crates.io/docs and source for `slint 1.19.1`, `slint-build 1.19.1`, `i-slint-backend-testing 1.19.1`; Slint source `internal/compiler/widgets/common/textedit-base.slint` (read-only TextEdit support); Minecraft Wiki Java Edition client command line arguments/Quick Play and snapshot 23w14a notes; live `26.4.1`/`1.20.4` metadata quick-play rule inspection; PrismLauncher `MinecraftInstance.cpp` quick-play/legacy fallback behavior; Slint testing backend README/ElementHandle API.
- M3.1 shell/testing/Wayland sources: local crate source for `slint 1.19.1`, `i-slint-compiler-1.19.1` (`builtin_elements.rs` for frameless/window items), `i-slint-core-1.19.1` (`input.rs`, `api.rs`, `platform.rs` for `WindowEvent`/key codes), `i-slint-backend-winit-1.19.1` (`winitwindowadapter.rs` key conversion), `winit 0.30.13` (`common/xkb/mod.rs`, Wayland keyboard), `i-slint-backend-testing-1.19.1` (`testing_backend.rs`, `internal_tests.rs`, `lib.rs` font fixture paths), and `slint-1.19.1/lib.rs` feature re-exports; Sway 1.12 `swaymsg`/`sway-input(5)` seat cursor commands; `wtype` 0.4 man page and `WAYLAND_DEBUG=1` virtual-keyboard protocol trace; isolated headless Sway Wayland captures and `grim` output.
- M3.2 visual/theming/avatar sources: local crate source/docs for `slint 1.19.1` (`std-widgets.slint` `Palette` color-scheme, `i-slint-backend-winit`/Slint desktop-settings and theme handling, `renderer-software` testing backend options, `Image.colorize`, `Path` stroke API, `FlexboxLayout`); `chrono 0.4.46` local-time formatting; `image 0.25.10` PNG-only decoding; Minecraft Wiki `Skin` UV layout (64x64 face/hat regions); isolated headless Sway 1.12 + `grim` captures at 1000x720 for opaque and light-translucent configurations; 34 temporary headless software snapshots across four window sizes. All artwork in `ui/assets/` was authored for Glyph under GPL-3.0-only; no upstream launcher or game textures were copied.
- M4.1 managed Java sources: live Adoptium API probes on 2026-12-28 (`/v3/info/available_releases`, `/v3/assets/latest/21/hotspot`, `/v3/assets/latest/25/hotspot`, live Temurin 21/25 Linux tar.gz archives and extracted `bin/java -version`); local crate sources for `tar 0.4.47`, `flate2 1.1.11`, `sha2 0.11.3` (already in `Cargo.lock`); Adoptium/Temurin binary archive layout inspection (542 tar entries, 205 internal relative legal-doc symlinks); `glyph java` live install/repair/process-test/remove runs on Linux x86_64. All JDK runtime policy and marker/selection rules are implemented in Rune; no PrismLauncher Java-manager code was copied.
