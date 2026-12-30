# SigilNest Research Findings

Date: 2026-12-27. This document records findings verified against upstream source, documentation, and live Mojang metadata before and during the M1 implementation. API claims below are tied to the inspected revisions, not memory.

## 1. Scope and method

- Inspected Rune upstream at tag `0.14.2`, commit `971350fde49f3ee8ee05f0e8f4416919f298738c` (release date 2026-05-22), cloned to `/tmp/sigilnest-research/rune`; cross-checked crates.io (`rune = 0.14.2`, `rune-modules = 0.14.2`) and docs.rs.
- Inspected PrismLauncher upstream at commit `40dc36e340238f6966c5f343d2ecd05712079fbc` (2026-12-21), shallow sparse checkout of `launcher/` to `/tmp/sigilnest-research/PrismLauncher`.
- Fetched live Mojang metadata on 2026-12-27 from `https://piston-meta.mojang.com/mc/game/version_manifest_v2.json`, the latest version JSON, the latest asset index, and historical version JSONs (`1.21.11`, `1.21.1`, `1.20.6`, `1.20.1`, `1.12.2`).
- Checked current crate metadata with `cargo info` / `cargo search` on the development machine: `rustc/cargo 1.99.1`, `slint 1.19.1`, `iced 0.14.0`, `sha1 0.11.0`, `zip 9.10.1`, `regex 1.13.2`, `reqwest 0.12.28` (resolved for Rune's `0.12.8` requirement), `tokio 1.55.0`.
- Development machine for verification: Linux x86_64, kernel `7.3.6-17-omarchy`, OpenJDK `25.0.5.1` at `/usr/lib/jvm/java-25-openjdk/bin/java`, plus OpenJDK 21 installed at `/usr/lib/jvm/java-21-openjdk`.

No PrismLauncher source code was copied. Findings below describe its architecture and observed behavior for independent implementation.

## 2. Rune `0.14.2`

### 2.1 Release, license, and build requirements

- Latest published stable: `rune 0.14.2` and `rune-modules 0.14.2` (crates.io, docs.rs, GitHub release tag `0.14.2`, commit `971350f`). `CHANGELOG.md` main branch lists `0.15.0` as unreleased; do not use unreleased APIs.
- License: `MIT OR Apache-2.0` (`crates/rune-modules/Cargo.toml`).
- Edition 2021; minimum Rust version `1.88` (Rune and `rune-modules` manifests). SigilNest targets Rust `1.95` since M3 because `slint 1.19.1` (`slint-build` and testing backend) requires 1.95; installed toolchain is `1.99.1`.
- Core crates: `rune` (compiler, VM, runtime, std modules, CLI features), `rune-core`, `rune-alloc`, `rune-macros`, `rune-modules` (optional native modules).

### 2.2 Language and standard library capabilities verified

Verified by compiling and running Rune scripts with the embedded host:

- Structs, enums, functions, closures, modules, `pub` visibility, `use crate::...`, `mod name;` file modules, `async fn`, `.await`, `select { ... }`, generators/streams, pattern matching, `Option`/`Result`, and `?` error propagation.
- Dynamic typing with runtime type checks: `value is String`, `is i64`, `is f64`, `is Vec`, `is Object`, `is bool`.
- Values are mutable by default; `mut` is a compile error. Tuple fields are accessed via `.0`, `.1`; object entries iterate as tuples with `.0` key and `.1` value; object indexing and assignment (`obj["key"] = value`) work.
- Strings: `len`, `starts_with`, `ends_with`, `contains`, `split` (returns an iterator; use `.collect::<Vec>()` before indexing), `split_once`, `trim`, `replace`, `to_lowercase`, `parse::<i64>()`, `+`/`+=`, range indexing (e.g. `"abcdef"[0..2]`), `.clone()`.
- Vectors: `len`, `push`, `pop`, `insert`, `remove`, `sort`, `sort_by`, indexing; no `.contains()` in `vec.rs`, so SigilNest uses an explicit Rune helper.
- `std::future::join` accepts a tuple or `Vec` of futures and returns results in input order (`crates/rune/src/modules/future.rs`). It only accepts Vec/tuple (`Repr::Any` `Vec::HASH` or `OwnedTuple::HASH`), not arbitrary iterables.
- `println!` and `format!` macros exist. There is **no** `eprintln!` macro in `0.14.2` (`crates/rune/src/modules/io.rs` defines `print`/`println`/`dbg`); SigilNest adds a small native stderr bridge.
- Rune std has modules for `std::iter`, `core`, `cmp`, `any`, `clone`, `num`, `hash`, `string`, `bytes`, `collections::{HashMap, HashSet, VecDeque}`, `char`, `f64`, `tuple`, `fmt`, `future`, `i64`, `u64`, `io`, `macros`, `mem`, `object`, `ops`, `option`, `result`, `stream`, `test`, `vec`, `slice` (`crates/rune/src/modules/`). It has no general filesystem, network, archive, regex, or cryptographic module.

### 2.3 Official `rune-modules 0.14.2` modules

Feature flags from `crates/rune-modules/Cargo.toml`:

| Feature/module | Capabilities verified in source | Used by SigilNest? |
| --- | --- | --- |
| `http` (`reqwest 0.12.8`, default-features=false, `rustls-tls`, `gzip`, `json`) | `http::get`, `Client::new`, request builders with headers/basic/bearer auth, `.send().await`, `Response::{text,json,bytes,status}` as async/instance methods. Client exposes no timeout builder; `Response::chunk`/`bytes` collect into memory. | Yes, for manifest/version metadata only. Timeout is enforced in Rune with `select` + `time::sleep`. |
| `json` (`serde_json`) | `from_string`, `from_bytes`, `to_string`, `to_bytes`; JSON objects/arrays/numbers map to Rune objects, Vecs, i64/f64. | Yes. |
| `toml` (`toml 0.8`) | `from_string`, `from_bytes`, `to_string`, `to_bytes`; module also has `ser`/`de` error types. | Yes, for configuration. |
| `time` (`tokio/time`) | `time::sleep`, `Duration::{from_secs,from_millis,...}`, `Instant`, intervals. | Yes, timeouts/retries. |
| `future` (Rune std) | `future::join` for tuples/Vecs. | Yes, bounded batch concurrency. |
| `fs` (`tokio/fs`) | Only `fs::read_to_string(path)` (async). No write, list, create-dir, remove, or rename. | No; native `sigilnest::fs` is required. |
| `process` (`tokio/process`) | `Command::{new,arg,args,arg0,stdin,stdout,stderr,kill_on_drop,spawn}`; `Child::{id,start_kill,kill,wait,wait_with_output}`; `ExitStatus`; `Output`; `Stdio`; captured output is Rune `Bytes`. **No `env`, `envs`, or `current_dir` methods.** | No; native `sigilnest::process` is required for working directory, environment control, and UTF-8 string output. |
| `base64` | Base64 encode/decode. | Available (enabled in `full`), unused in M1. |
| `signal`, `rand`, `test`, `core`, `io`, `fmt` | Platform/test helpers; `full` enables these modules. | Installed; `test`/`core`/`full` context is used for stdio and test helpers. |

`rune_modules::default_context()` calls `rune::Context::with_config(true)` and installs enabled modules via the `entry!` macro (`crates/rune-modules/src/lib.rs`).

> **Post-M1 audit correction (2026-12-27):** `rune-modules` `http` has no per-request timeout or bounded response reader. The M1 audit therefore replaced metadata transport with the generic native `sigilnest::net::request` (16 MiB cap, 1–3600 s timeout, GET/POST only, strict header validation) and added `sigilnest::net::form_encode` for OAuth forms; manifest/version/cache/retry/protocol logic remains in Rune. The Rune `0.14.2` `Function` trait supports at most five native arguments, which constrains the native API shape. `rune-modules` features were narrowed to `core/io/fmt/time/json/toml`. See `docs/AUDIT-M1.md` for all findings and the verified Java 8/17/21/25 compatibility matrix.

### 2.4 Embedding, compilation, and async VM execution

Verified in `crates/rune/src/` and compiled in the probe host:

- Context construction: `rune_modules::default_context()` returns `rune::Context` with default std modules and stdio enabled. Custom modules are installed with `context.install(module)?` after validating their crate/item paths (`Module::with_crate_item("sigilnest", ["fs"])`).
- Sources: `Source::from_path(path)` reads a file and records its path; `Sources::insert(source)`. `rune::prepare(&mut sources)` uses `FileSourceLoader` by default (`Build` in `crates/rune/src/build.rs`). `FileSourceLoader::load` resolves `mod foo;` relative to the importing file by trying `foo/mod.rn` then `foo.rn` (`crates/rune/src/compile/source_loader.rs`). `.with_source_loader(&mut FileSourceLoader::new())` can make this explicit.
- Build: `rune::prepare(&mut sources).with_context(&context).with_diagnostics(&mut diagnostics).build()`. Diagnostics are emitted using `rune::termcolor::{ColorChoice, StandardStream}`; compilation returns `BuildError` and diagnostics must be checked for errors.
- Runtime: `context.runtime()?` yields `RuntimeContext`; `Vm::new(Arc::new(runtime), Arc::new(unit))`.
- Execution:
  - Sync: `vm.call(["main"], args)` or `vm.execute(["main"], args)?.complete()`.
  - Async: `vm.send_execute(["main"], args)?.async_complete().await`. `VmSendExecution::async_complete` returns `rune::runtime::VmResult<Value>`, a custom enum (not `std::result::Result`); call `.into_result()` to get `Result<Value, VmError>` before combining with host errors.
- Entry point lookup: `send_execute(["main"], ...)` requires an exported `pub` entry function with the matching name/arity; a private or mismatched `main` fails with `Missing entry main`. The host passes seven arguments: forwarded CLI args plus host data directory, launcher version, launcher name, normalized Minecraft OS, normalized Minecraft arch, and detected OS version. Rune returns an integer exit code.
- Rune's `SourceLoader` trait takes a Rune `alloc::path::Path` root and `Item`; SigilNest currently loads from disk (`SIGILNEST_RUNE_DIR`, `--rune-dir`, executable-relative paths, or compile-time repository path). Embedding the scripts in the binary is deferred; if needed, a custom `SourceLoader` is the upstream-supported mechanism.

### 2.5 Native function interop findings

Verified by compiling and running probes against the host:

- Sync native functions registered with `Module::with_crate_item(...)?; module.function("name", func).build()?;` work with `io::Result<T>` returns; `std::io::Error` is already registered by Rune's `std::io` module. Async native functions registered the same way return Rune futures (`rune-modules/src/fs.rs` does `module.function("read_to_string", async_fn)`).
- **Ownership/take behavior:** native functions taking owned `String`/`Vec` can take (move) a Rune local; reusing the moved local produces `Cannot take, value is M-000000`. This was reproduced with `fs::write_string(tmp, ...)` followed by `fs::read_to_string(tmp)`. Passing `.clone()` or using borrowed parameters avoids it.
  - Sync native functions should take `&str`/`&[T]` where possible.
  - Async native functions used by SigilNest (`sigilnest::net::download`, `sigilnest::process::*`) take owned values; Rune call sites clone locals or pass fresh expressions.
- Pure Rune functions do not exhibit the same move failure in probes; values can be passed repeatedly.
- `#[derive(Any)]` types, `#[rune(get)]` fields, and `#[rune::function]` attributes are used by `rune-modules` for richer types (`process::Output`, `http::Response`). SigilNest M1 avoids custom Rune types and returns tuples/objects/`Vec<String>` to keep the bridge small.
- No `eprintln!` macro exists; native `sigilnest::log::eprintln` writes plain stderr, while tracing bridges write structured logs.

### 2.6 Sandboxing and security model

From `book/src/sandboxing.md` and source:

- **Memory limiting:** `rune::alloc::limit::with(limit, ...)` plus Rune's `alloc` collections; not automatic for arbitrary host allocations.
- **Instruction budgeting:** `rune::budget::with(...)` limits VM instructions. The book explicitly notes that native functions can bypass budgets unless they cooperate; SigilNest's native modules are trusted first-party code and are not exposed to untrusted extensions in M1.
- **Safety:** Rune uses internal `unsafe` and has a documented safety policy (`book/src/safety.md`); host boundaries must validate all data crossing from Rune into OS/network/filesystem operations. SigilNest validates relative paths, ids, hashes, sizes, and archive entries in both Rune and native code.
- **Process/env:** `sigilnest::process` removes `SIGILNEST_MINECRAFT_*` auth environment variables from children. Access tokens must still be passed as Minecraft launch arguments, which exposes them in the process table; this is a Minecraft launcher limitation and is documented in `docs/ARCHITECTURE.md`.
- **Conclusion:** Rune is suitable for the launcher's core logic, but it is pre-1.0; host code must pin versions, keep the native API generic, and re-check APIs on upgrades.

### 2.7 Rune limitations relevant to SigilNest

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
- Implication: PrismLauncher is a large, mature GPL-3.0-only Qt codebase. SigilNest must be independently implemented; our GPL-3.0-only license keeps compatibility if any behavior is reimplemented and if Slint is adopted.

### 3.2 Architecture observed

- `Application` owns application-wide services and launch/UI coordination.
- `InstanceList` / `BaseInstance` / `MinecraftInstance` model instances; `MinecraftInstance` exposes `gameRoot()`, `instanceRoot()`, `getNativePath()` (`natives/`), `createLaunchTask()`, classpath/main-class access, launch environment/variables, and argument processing.
- `LaunchController` orchestrates account selection, login/reauthentication, launch task creation, progress, and failure handling (`LaunchController.cpp`).
- Launch is a step pipeline in `MinecraftInstance::createLaunchTask` (`MinecraftInstance.cpp:1144+`): metadata/load check, AutoInstallJava, CheckJava, VerifyJavaInstall, pre-launch command, PrintInstanceInfo, ExtractNatives, ReconstructAssets, LauncherPartLaunch, post-exit command, QuitAfterGameStop.
- `LaunchProfile::getLibraryFiles` builds the classpath: active libraries first, **main jar last** (`LaunchProfile.cpp`: "order is important here, add main jar last to the lists"), then native-library classifiers into native jars. `MinecraftInstance::getClassPath()` returns that jar list.
- `Library::isActive` evaluates rules starting from `Disallow` when rules exist, then each matching rule's action overrides (`Library.cpp:239-253`). `Library::getCompatibleNative` chooses precise/legacy classifier keys. Legacy Mojang libraries with `natives` + `downloads.classifiers` are extracted by `ExtractNatives` into `instanceRoot()/natives/`, deleting the old directory first. Modern classifier-native libraries (Maven names with `:natives-linux` etc.) are treated as ordinary artifacts and placed on the classpath, matching the Minecraft wiki history that `natives`/`classifiers` were removed in 1.19-pre1.
- `MojangVersionFormat.cpp` parses version JSON (`minecraftArguments`, `assetIndex`, libraries, `natives`, `rules`, downloads); current `Rule.cpp` only models `os.name`, so SigilNest implements the fuller public rule schema (arch, version regex, versionRange, features) in Rune for current metadata.
- Java discovery: `JavaUtils::FindJavaPaths` scans `JAVA_HOME`, `PATH`, registry keys (Windows), `/Library/Java/JavaVirtualMachines` and SDKMAN/ASDF directories (macOS), and known platform locations; `JavaInstallList` runs `JavaChecker` concurrently, parses `java.version`/`os.arch`/vendor, and builds a version list. `JavaChecker` invokes Java and parses properties from output.
- Assets: `AssetUpdateTask` downloads the asset index, then `AssetsIndex::getDownloadJob()` builds object downloads from a resource base URL. `MinecraftInstance` uses `assets/` and `libraries/` central directories plus per-instance `minecraft/`, `patches/`, `natives/`.
- Mod platforms are isolated under `launcher/modplatform/`: Modrinth, CurseForge/Flame, FTB, ATLauncher, Technic, Packwiz, and helpers. Tasks use a common `Task`/`ConcurrentTask`/`SequentialTask` model.

### 3.3 What SigilNest adopts vs. rejects

Adopt as behavior (independently implemented in Rune):

- Library order: active classpath libraries in metadata order, main/client jar last.
- Rules: no rules or empty rules => allowed; non-empty rules start disallowed and matched rules apply action.
- Legacy `natives`/`classifiers` extraction; modern native-classifier artifacts stay on the classpath.
- Asset index + object storage under `assets/indexes/<id>.json` and `assets/objects/<2>/<hash>`.
- Instance folder containing its own game directory and `natives/`.
- Java discovery candidates across `JAVA_HOME`, `PATH`, and platform roots.

Reject for SigilNest:

- Qt/C++, monolithic UI coupling, and GPL-incompatible dependencies.
- Moving launch logic into Rust or embedding a general-purpose scripting layer only as an add-on. SigilNest inverts control: Rune owns the workflow; Rust is a minimal host.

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
  - `default-user-jvm` was added in 26.1 snap2 (Minecraft wiki history). It contains conditional default JVM arguments, including memory flags (`-XX:ErgoHeapSizeLimit=4G`, `-XX:MaxRAMPercentage=25`, `-XX:+UseCompactObjectHeaders`, `-XX:+AlwaysPreTouch`, `-XX:+UseStringDeduplication`) plus OS-conditional GC flags (`-XX:+UseZGC` allowed on osx, linux, and windows with `os.versionRange.min = "10.0.17134"`; older Windows gets `-XX:+UnlockExperimentalVMOptions`, `-XX:+UseG1GC`, etc.). The wiki describes it as "default values for a launcher's custom JVM arguments field"; SigilNest applies these before `arguments.jvm` when the user has no custom `jvm_args`, and substitutes custom `jvm_args` instead when configured.
  - `arguments.jvm` includes OS rules, `-Djava.library.path=${natives_directory}/java`, `-Djna.tmpdir=${natives_directory}/jna`, `-Dorg.lwjgl.system.SharedLibraryExtractPath=${natives_directory}/lwjgl`, `-Dio.netty.native.workdir=${natives_directory}/netty`, launcher brand/version properties, `-cp`, `${classpath}`. SigilNest creates those subdirectories under `natives/`.
  - `arguments.game` includes `--username`, `--version`, `--gameDir`, `--assetsDir`, `--assetIndex`, `--uuid`, `--accessToken`, `--clientId`, `--xuid`, `--versionType`, and feature-gated `--demo`, custom resolution, and quick-play flags. SigilNest evaluates features with quick-play/demo false and custom resolution true only when width/height are provided.
- `os.versionRange` semantics: Minecraft wiki documents the interval as `[min, max)` (min inclusive, max exclusive). SigilNest implements that. `os.version` (legacy regex rule) is also supported through a minimal regex native primitive.
- `1.21.11` (Java 21, no `default-user-jvm`), `1.21.1` (Java 21), `1.20.6` (Java 21), and `1.20.1` (Java 17) also have no `natives`/`classifiers` keys. `1.12.2` has `minecraftArguments` (legacy string) and 5 `natives`/`classifiers` libraries. SigilNest M1 parses both argument styles and legacy classifiers, but only modern versions are verified live; Java 8 is not installed on the development machine.

### 4.3 Asset index `36`

- Keys: `objects` only (no `virtual` / `map_to_resources` flags in this index; SigilNest rejects those legacy flags explicitly).
- 5,404 objects, total uncompressed size 485,393,412 bytes (~463 MiB), largest object 11,284,337 bytes.
- Object path convention: `assets/objects/<hash[0..2]>/<hash>`, URL base `https://resources.download.minecraft.net/<hash[0..2]>/<hash>`. Multiple names can reference the same hash, so SigilNest deduplicates by destination path.

## 5. GUI framework evaluation (M3 selected and implemented)

Requirements: native Linux-first (X11/Wayland), Windows/macOS later, low overhead, no Electron/Qt, GPL-3.0-only compatible, scalable to launcher instance lists/log viewer/settings, and compatible with a Rune-owned command/state layer.

| Framework | Version inspected | License | Model | Assessment |
| --- | --- | --- | --- | --- |
| Slint | `1.19.1` (`cargo info`, release v1.19.1 LICENSE) | `GPL-3.0-only OR LicenseRef-Slint-Royalty-free-2.0 OR LicenseRef-Slint-Software-3.0` | Declarative `.slint` DSL compiled into Rust; finished native backends (winit, software/Femtovg, accessibility); MSRV 1.95. | **Chosen and implemented in M3.** GPL-3.0-only aligns with PrismLauncher and SigilNest; selected minimal features `std`, `backend-winit`, `renderer-software`, `compat-1-2`; Rust bridge hosts worker Rune VM/JSON dispatch while Rune owns commands/state. Tradeoff: Rust host maps state to Slint properties; Slint DSL adds a build step and MSRV bump. |
| Iced | `0.14.0` (`cargo info`) | `MIT` | Pure Rust Elm architecture (Message/update/view), `wgpu`/`tiny-skia` default features, MSRV 1.88. | Viable alternative, especially if MIT licensing of UI layer becomes a requirement. Tradeoff: more compile time and boilerplate for complex layouts; no declarative UI DSL; no Rune binding advantage over Slint. |
| egui / GTK / Qt / Electron | not selected | — | Immediate mode / C bindings / heavy runtimes. | Rejected: Qt/Electron violate project constraints; GTK adds C/GObject stack; egui is less suited to accessible desktop chrome. |

Decision: Slint `1.19.1` is implemented as the M3 native GUI (`ui/main.slint`, `src/gui.rs`, `build.rs`). The CLI remains available; the GUI uses a worker thread with a compiled Rune unit and Rune `gui::dispatch` JSON actions, and headless tests use `i-slint-backend-testing = =1.19.1` with debug info enabled in debug builds. Verified on Linux Hyprland/Wayland; Windows/macOS GUI execution remains unverified.

## 6. Rune vs. Rust boundary

| Launcher capability | Owner | Rationale / verified gap |
| --- | --- | --- |
| CLI command parsing and workflow dispatch | Rune | Core application logic; `rune/main.rn` + `commands.rn`. |
| Config defaults, load, validation, save | Rune (`toml` + `sigilnest::fs`) | Native fs only supplies read/write/atomic rename. |
| Java candidate path enumeration | Rust (`sigilnest::platform`) | OS-specific env/registry/directory scanning is OS integration; returns raw paths only. |
| Java version parsing, probing fallback, selection, overrides | Rune | Uses `release` file via fs and `sigilnest::process::run_captured("java", ["-version"])`; selection policy in Rune. |
| Version manifest fetch/cache/resolution | Rune (`http` + `json` + `select` timeout) | Pure metadata; small JSON. |
| Version metadata fetch, SHA-1 verification, cache | Rune (`http`, `json`, `sigilnest::crypto`) | Hash primitive native; policy/orchestration Rune. |
| Rules evaluation (OS/arch/versionRange/version regex/features) | Rune (`rules.rn`) | Regex matching is a native primitive (`sigilnest::util`). |
| Library/classifier/asset plan construction | Rune (`metadata.rn`) | Includes path validation, dedup, classpath ordering, asset URL building. |
| Download scheduling, retries, bounded concurrency | Rune (`future::join` batches, `download.rn`) | Native `sigilnest::net::download` transfers one verified file. |
| Streaming file download, timeout, hashing, atomic rename | Rust (`sigilnest::net`) | Rune `http` lacks timeout/streaming-to-file; reqwest is already in the dependency graph. Shared `LazyLock<reqwest::Client>` pool. |
| Legacy native-jar extraction | Rune calls `sigilnest::archive::extract_zip` | Archive API and zip-slip/size protections native; selection/policy Rune. |
| Instance metadata and directory layout | Rune (`instance.rn` + fs helpers) | Native fs gives read/write/list/remove/rename/canonicalize. |
| Launch argument construction/substitution/redaction | Rune (`launch.rn`) | Core launcher logic; features/placeholders/rules all Rune. |
| Process launch and Java probe execution | Rust (`sigilnest::process`) | Rune `process` lacks cwd/env; native strips auth env vars. |
| Auth session read (temporary PoC) | Rust (`sigilnest::auth`) | Reads `SIGILNEST_MINECRAFT_*` env into a tuple; never logs; future real auth flow in Rune. |
| Logging and stderr bridge | Rust (`sigilnest::log`) | Host tracing subscriber; Rune lacks `eprintln!`. |
| Regex matching | Rust (`sigilnest::util`) | No Rune regex module; used for legacy `os.version` rules and id validation. |
| GUI (M3) | Rust host + Slint bridge (`src/gui.rs`, `ui/main.slint`); logic in Rune (`rune/gui.rn`, `launch_flow.rn`, `installer.rn`) | Implemented on Linux; Rust only hosts events, projects JSON state to Slint properties, and forwards callbacks; Rune owns all launcher actions/state and redaction requests. |
| Extension sandbox (M6) | Rust host capability wrappers; extension logic in Rune | Future work; explicit permissions and separate VM. |

## 7. Security, limitations, and open risks

1. **Authentication (M2/M2.1 implemented; owner-confirmed live Linux x86_64 authentication with bundled ID; other live scenarios unverified).** `rune/auth.rn` implements Microsoft device-code OAuth, Xbox Live, XSTS, Minecraft login, ownership/profile verification, and token refresh; `rune/accounts.rn` manages multiple accounts and selection; `sigilnest::keyring` stores refresh/Minecraft tokens in the OS keyring (no tokens in logs/config/accounts.json). A temporary complete `SIGILNEST_MINECRAFT_*` environment session remains for automation. Access tokens are still passed as Java arguments (visible in process table) because Minecraft requires it. M2.1 bundles SigilNest's official public client ID (`5754860b-7eec-470b-9c2f-87a49f5e1160`) for zero-configuration sign-in and preserves custom client ID overrides with documented precedence; the project owner has confirmed live Microsoft authentication on Linux x86_64 with the bundled ID, while GUI sign-in, automatic token rotation, custom client-ID override precedence, authenticated Minecraft launch, portable/offline-mode live checks, Linux aarch64, and Windows/macOS live authentication remain unverified (docs/AUTHENTICATION.md checklist A–F). See §7.1 and `docs/AUDIT-M1.md`.
2. **Digest coverage.** Mojang metadata mandates SHA-1; loader artifacts also use SHA-256 Maven sidecars where published and SHA-256 profile/output checks. SHA-1 remains accepted where metadata/sidecars provide only SHA-1 (legacy Forge checksum lists); collisions are theoretically feasible but not practical against the current CDN/Maven threat model. Download transport uses TLS (rustls) with explicit timeouts; never reuse these hashes for authentication.
3. **Untrusted archives and files.** `sigilnest::archive` rejects absolute paths, `..`, drive prefixes, backslashes, and enforces 20,000 entries / 1 GiB uncompressed limits; bounded ZIP text reads cap manifest/metadata extraction. Downloaded files use sibling temporary files, size+digest verification, then rename. Loader installer/processor staging is confined to unique work directories and cleaned, but Forge/NeoForge processors execute unsandboxed third-party Java code from verified installer/processor artifacts (see `docs/ARCHITECTURE.md` ADR-013); verified inputs and output-hash checks do not sandbox host access.
4. **Pre-1.0 Rune.** APIs may break; pin `=0.14.2`, keep Rune probes/self-tests, and re-verify upstream source before upgrades. Native owned-String move behavior must be respected.
5. **No single-binary script embedding yet.** The binary needs `rune/` beside it or `SIGILNEST_RUNE_DIR`/`--rune-dir`. Embedding via custom `SourceLoader` is a packaging improvement.
6. **Legacy Minecraft formats.** `minecraftArguments`, legacy `natives` extraction, and `os.version` regex are implemented and live-verified with `1.12.2` on Java 8-compatible metadata; legacy `virtual`/`map_to_resources` asset indexes are rejected explicitly. Recursive `inheritsFrom` resolution and deterministic merge are implemented for loaders with cycle/depth limits; unresolved parents fail closed.
7. **Java and loader acquisition.** M4.1 adds managed Java runtimes and M4.2 adds loader metadata/installer/processor acquisition with checksum/URL/path validation. Mirrors configured for loader metadata/Maven are trusted for metadata and checksums; downloaded artifacts are verified against available checksums/profile/output hashes. Legacy Forge 1.7/1.8 formats and modern Forge/NeoForge processors are implemented; Windows/macOS loader paths and actual authenticated modded startup remain unverified.
8. **Cross-platform.** Linux is verified on the development machine. Windows/macOS code paths exist (data dirs, Java roots, path separator, `java.exe`, OS version detection) but are not compiled/run on those platforms in M1.
9. **Rune budget bypass via native modules.** First-party native modules are trusted and broad; third-party extension permissions must wrap capabilities and not expose `sigilnest::process`, `sigilnest::auth`, or arbitrary filesystem access directly.
10. **Dynamic typing warnings/move errors.** Keep tuple/object access field-based, use borrowed sync native params, and clone reused locals for owned async native calls.

## 7.1 M2 authentication research (2026-12-27)

- Microsoft identity platform device authorization flow (`https://learn.microsoft.com/en-us/entra/identity-platform/v2-oauth2-device-code`): `POST /{tenant}/oauth2/v2.0/devicecode` and `/token` with `grant_type=urn:ietf:params:oauth:grant-type:device_code`; expected errors `authorization_pending`, `authorization_declined`, `bad_verification_code`, `expired_token`; `slow_down` handled with +5 s interval; refresh tokens via `/token` with `grant_type=refresh_token` (`v2-oauth2-auth-code-flow`). Device code responses provide `device_code`, `user_code`, `verification_uri`, `expires_in`, `interval` (no `verification_uri_complete` currently).
- Current Minecraft auth documentation (`https://minecraft.wiki/w/Microsoft_authentication`, `https://minecraft.wiki/w/Mojang_API`, 2026-12-27) specifies the `consumers` tenant (tenant ID/common fail with `XboxLive.signin`), `XboxLive.signin` plus `XboxLive.offline_access` for refresh tokens, XBL `https://user.auth.xboxlive.com/user/authenticate` with `RpsTicket=d=<MS token>`, XSTS `https://xsts.auth.xboxlive.com/xsts/authorize` with `RelyingParty=rp://api.minecraftservices.com/` and `SandboxId=RETAIL`, Minecraft login `POST https://api.minecraftservices.com/authentication/login_with_xbox` (`identityToken`), ownership via `GET /entitlements/license?requestId=<v4 UUID>` (fallback `/entitlements/mcstore`), and profile `GET /minecraft/profile`. `DisplayClaims.xui[0].xid` is the XUID (`--xuid ${auth_xuid}`); `uhs` is the user hash used in `XBL3.0 x=<uhs>;<xsts>`.
- Current PrismLauncher source (commit `40dc36e340238f6966c5f343d2ecd05712079fbc`) uses `/launcher/login` with `{"xtoken":"XBL3.0 x=<uhs>;<xsts>","platform":"PC_LAUNCHER"}` and `/entitlements/license?requestId=...`; SigilNest implements `/launcher/login` as primary with documented `/authentication/login_with_xbox` fallback on 404/405. Unauthenticated live probes confirmed both endpoints exist and validate different body fields (`xtoken` vs `identityToken`); `/entitlements/license`, `/entitlements/mcstore`, and `/minecraft/profile` all return 401 without a bearer token.
- Mojang approval requirement: Minecraft Help (`https://help.minecraft.net/hc/en-us/articles/16254801392141-Java-Edition-Game-Service-API-Review-or-Application-Process`) states new third-party apps are manually allowlisted; Entra apps created after May 2023 must request access via `https://aka.ms/mce-reviewappid`. SigilNest ships its own official public client ID in M2.1 (public identifier, never a secret) so ordinary sign-in needs no user registration; custom user-registered public clients remain supported (`Allow public client flows = Yes`, no client secret, no redirect URI needed for device code) and apps created after May 2023 still require Mojang allowlisting.
- XSTS error codes mapped from current wiki/Prism source: `2148916227` banned, `2148916229` guardian restriction, `2148916233` no Xbox account, `2148916234` ToS, `2148916235` region, `2148916236`/`2148916237` age/playtime, `2148916238` child/family, `2148916262` invalid request.
- Keyring: `keyring 4.2.0` (stable; MIT OR Apache-2.0; Rust 1.88) `v1` feature uses Secret Service on Linux (zbus), Keychain on macOS, Credential Manager on Windows. A real Secret Service roundtrip passed on the development machine. Production stores only refresh token + Minecraft access token in the keyring; `accounts.json` stores non-secret metadata.

## 7.2 M3 Slint and quick-play research (2026-12-27)

- `slint 1.19.1` (crate metadata verified): MSRV `1.95`, license `GPL-3.0-only OR LicenseRef-Slint-Royalty-free-2.0 OR LicenseRef-Slint-Software-3.0`; selected features `std`, `backend-winit`, `renderer-software`, `compat-1-2` avoid OpenGL/accessibility/system-tray overhead while supporting X11/Wayland via winit/softbuffer. `slint-build 1.19.1` compiles `.slint` in `build.rs`; `CompilerConfiguration::with_debug_info` enables testing metadata in debug builds. `slint::platform::set_platform` and `slint::run_event_loop` are available; the host uses a UI-thread event loop and a worker thread with a Tokio runtime, with UI updates delivered through a polled channel.
- Headless testing: `i-slint-backend-testing = "=1.19.1"` provides `init_no_event_loop()` for unit-style smoke tests and `init_integration_test_with_mock_time()`/`init_integration_test_with_system_time()` for event-loop tests. `ElementHandle` accessibility queries and default actions require Slint compiler debug info (`with_debug_info` or `SLINT_EMIT_DEBUG_INFO=1`); labels/ids on std widgets provide a stable headless click surface.
- Quick play (Minecraft 1.20+ metadata; current `26.4.1` and `1.20.4` verified live): `arguments.game` has rule-gated tokens `--quickPlayPath ${quickPlayPath}`, `--quickPlaySingleplayer ${quickPlaySingleplayer}`, `--quickPlayMultiplayer ${quickPlayMultiplayer}`, `--quickPlayRealms ${quickPlayRealms}` with features `has_quick_plays_support`, `is_quick_play_singleplayer`, `is_quick_play_multiplayer`, `is_quick_play_realms`. `--quickPlayPath` is relative to the run directory (`game_dir`), e.g. `quickplay.log`; `--quickPlaySingleplayer` receives the world folder name; `--quickPlayMultiplayer` receives `host[:port]`. PrismLauncher uses `--quickPlayMultiplayer` for quick-play versions and falls back to `--server`/`--port` when metadata lacks quick-play support (`MinecraftInstance.cpp` processMinecraftArgs). SigilNest sets `has_quick_plays_support` plus the singleplayer/multiplayer feature, supplies `quickPlayPath = quickplay.log`, validates mutually exclusive `--server`/`--world`, and uses `--server`/`--port` fallback only for legacy metadata.

## 7.3 M3.1 launcher shell, Slint testing, and Wayland research (2026-12-27)

- Slint `1.19.1` built-ins verified from local crate/compiler source: `Window` supports `no-frame`, `resize-border-width`, `minimized`, `maximized`, and `close()`; `WindowMoveArea` handles frameless dragging; `FocusScope` + `key-pressed` handles global shortcuts, with `event.modifiers.control` and `event.text` for printable keys/comma. The M3.1 shell uses `no-frame: true` with a 6px resize border, custom close/minimize/maximize buttons, and `WindowMoveArea` in the toolbar. Compositor blur/vibrancy is not assumed; charcoal surfaces are opaque. If a compositor ignores `no-frame`, native decorations appear above the app toolbar and the window remains usable.
- Slint window SVG support: the `slint` crate has no separate `svg` feature; SVG decoding is enabled through the selected winit/software backend dependency graph. SVG files must be well-formed XML starting with `<svg>`; leading `//` comment lines were rejected by the SVG decoder during M3.1 development (use valid SVG/XML comments instead). All `ui/assets/` artwork is original GPL-3.0-only path data.
- Slint testing backend details: `i-slint-backend-testing = "=1.19.1"` with default features provides `init_no_event_loop()`, `ElementHandle` accessibility queries, and default actions when Slint debug info is enabled. Enabling `features = ["internal"]` fails to compile from the crates.io package because `i-slint-backend-testing-1.19.1/lib.rs` `include_bytes!` references `../../../tests/screenshots/fonts/NotoSans-*.ttf` files not packaged in the crate. The permanent smoke test therefore stays on public APIs and dispatches keyboard events with `Window::dispatch_event(WindowEvent::KeyPressed/KeyReleased)`; modifiers are represented by the Slint `Key` unicode values (`Control` U+0011, `Escape` U+001B). A temporary snapshot harness used the `renderer-software` dev feature and `TestingBackendOptions { renderer_name: Some("software") }` to capture 15 headless PPM/PNG comparisons; the harness and extra feature were removed after review.
- Slint layout findings from headless review: root view layouts need explicit `width: 100%; height: 100%` or they shrink to preferred content width when a section has small intrinsic children; `TextButton` needs intrinsic layout width (`max(min_width, layout.preferred-width)`) rather than horizontal stretch; settings scroll content needs `width: max(parent.width, 380px)` and `alignment: start`; keeping the editor Save/Preview footer outside the `ScrollArea` preserves accessibility queries and layout stability. These fixes were verified visually in headless snapshots and the final Wayland capture.
- Wayland verification environment: Sway 1.12 headless wlroots (`WLR_BACKENDS=headless`, `WLR_RENDERER=pixman`, `WLR_LIBINPUT_NO_DEVICES=1`) on an isolated `XDG_RUNTIME_DIR` with output `HEADLESS-1` 1120x760 and `default_border none`. Final `sigilnest gui --data-dir /tmp/sigilnest-m31-demo` opened a focused frameless 1120x760 window with empty stderr; `grim` captured the rendered window. `swaymsg -t get_seats` showed `seat0` capabilities `0` (no input devices); `wtype` 0.4 created a virtual keyboard (`capabilities=2` while alive) and sent a custom keymap + keycode 1, but Sway headless did not deliver those key events to the client (observed as no change and verified via Wayland debug trace). No live user desktop focus was touched. Therefore shortcut callbacks and button actions are verified by Slint's headless event/accessibility tests, while real Wayland verification proves window creation, sizing, rendering, and frameless behavior. Interactive drag/minimize/maximize behavior across compositors and Windows/macOS remains unverified.
- Device-code URL handling: while the single Rune GUI worker awaits `auth::poll_device_code`, `sigilnest::ui::device_code` delivers the verification URI/code to Slint. The Open Browser callback must not enqueue another Rune action (the worker is busy); `auth::parse_device_response` and Rune `open_url` validate HTTP(S) scheme/control characters, and a narrow native `open_http_url` boundary revalidates them before calling the OS opener (`xdg-open`/`open`/`explorer`). This preserves Rune policy ownership for normal actions and avoids a busy rejection in the login modal.

## 7.4 M3.2 visual system, theming, and avatar research (2026-12-28)

- **System color scheme:** Slint's `Palette` global (`std-widgets.slint`) exposes `color-scheme` with `unknown`/`light`/`dark`. On Linux, `i-slint-backend-winit`/Slint core resolves the preferred scheme through desktop settings (`xdg_desktop_settings`) and the winit theme portal; unknown resolves dark in SigilNest. M3.2 maps `ui_theme` (`dark`/`light`/`system`) to `Theme.dark` and derives accent hover/pressed/on-accent and all surface/text/border tokens from the validated `ui_accent` hex value (luminance chooses light or dark on-accent text). The Rune config default remains `dark`; `system` is selectable and validated. A live desktop portal theme change was not exercised; headless tests verify selections and persistence, and `unknown` falls back to dark.
- **Slint color/surface and transparency findings:** Slint color literals accept `#RRGGBBAA` alpha; `Rectangle.background`, `Window.background`, and `Image.colorize`/`opacity` work with alpha as expected. The winit backend creates the window with transparent attributes; an opaque `Window.background` guarantees an opaque fallback on compositors/renderers that ignore surface alpha (for example softbuffer behavior differs across X11/Wayland). With `ui_transparency = true`, `Theme.window-backdrop` becomes `transparent` and surface tokens carry roughly 50–90% alpha; overlapping root/panel layers composite to a readable but visibly translucent body, with rounded corners clipped by the root `clip: true` + `border-radius`. Verified in isolated headless Sway Wayland at 1000x720 with `grim`: opaque dark corners/background were solid (`#1c1c1e`), while light-translucent corners sampled `#000000` (compositor background) and the toolbar sampled `#d8d8db` over black, proving real compositor alpha. Compositor blur/vibrancy and screenshot blur are not implemented.
- **Slint layout/compiler findings from M3.2 review:** only `width`/`height`/`preferred-*` properties accept percent values; `Rectangle.x/y` need length expressions (for example `(parent.width - 324px) / 2`). `Path` has no `stroke-opacity`; encode alpha in `stroke` (`#ffffff38`). `Text` ignores `padding-left`/`padding-right` (warnings from slint-build); apply padding to a wrapping layout instead. A `ScrollArea` clips and hides offscreen children from `ElementHandle` accessibility queries, so headless tests must expose primary navigation at the top or size the window so controls are visible. A fixed-width centered `FlexboxLayout` (324px = 5×60px tiles + 4×6px gaps) gives a stable 5×2 icon picker at all widths; `FlexboxLayout` wrapping with full width otherwise produced awkward 9+1 rows. SVG assets must be valid XML without leading `//` comments; all instance, fallback avatar, watermark, and theme icons are original GPL-3.0-only artwork.
- **Avatar crop and caching:** Minecraft 64x64 skins place the 8x8 face at UV (8,8) and the hat overlay at (40,8); SigilNest's Rust presentation layer decodes cached PNG skins with `image` (`png` feature only), blends the overlay over the base face with straight-alpha compositing, and upscales the 8x8 result into a 64x64 `slint::Image`. Skins smaller than 16x16 are rejected; overlay blending requires at least 48x24. Cached files are `data_dir/cache/avatars/<uuid>.png`, downloaded by Rune through `sigilnest::net::cache_asset` (bounded size/timeout, exclusive temp + atomic rename, no hash since profile skins are not hash-addressed); `accounts.json` stores only non-secret `skin_url`/`skin_variant` and refresh keeps/updates them. Missing/corrupt/invalid files fall back to four deterministic original SVG heads selected from name/UUID. `chrono` with `clock`/`std` (already transitively present) formats unix timestamps in host-local time; no timezone or metadata is fabricated.
- **Headless review harness:** `i-slint-backend-testing` with `TestingBackendOptions { renderer_name: Some("software") }`, `mock_time: false`, `slint::platform::update_timers_and_animations()`, and short sleeps rendered 34 PPM/PNG snapshots at 1000x720, 1120x760, 1280x800, and 900x620 for visual review. `renderer-software` was a temporary dev-dependency feature only; the harness and extra feature were removed before commit, leaving the permanent smoke test on plain `i-slint-backend-testing = "=1.19.1"`. Isolated headless Sway (1000x720, `default_border none`) captured both opaque dark and light-translucent runs with `grim`; Sway had no input devices, so real Wayland verification covers window creation, sizing, rendering, alpha, and frameless behavior, while callbacks/shortcuts remain covered by the headless Slint tests. The live Hyprland desktop was not touched.

## 7.5 M4.2 mod loader research (2026-12-28)

- Fabric/Quilt metadata endpoints verified live: Fabric `GET https://meta.fabricmc.net/v2/versions/loader/<minecraft-version>` lists compatible loader entries; Quilt `GET https://meta.quiltmc.org/v3/versions/loader/<minecraft-version>` provides the equivalent v3 list. Loader profile JSON is fetched from `<base>/versions/loader/<minecraft>/<loader>/profile/json`; Fabric/Quilt profiles contain `id`, `inheritsFrom`, `mainClass`, `libraries`, and `arguments`, with some libraries lacking hashes/sizes. SigilNest resolves missing hashes/sizes from Maven `.sha256` then `.sha1` sidecars, enforces bounded downloads when sizes are unknown, and canonicalizes normalized profiles under `data_dir/meta/loaders/<minecraft>/<loader_id>.json` with SHA-256 verification from instance metadata. Live installs: Fabric `0.16.10` and Quilt `0.16.0` on Minecraft `1.21.1`; verify and dry-run plan selected each loader main class/arguments.
- Forge/NeoForge metadata: Forge `https://maven.minecraftforge.net/net/minecraftforge/forge/maven-metadata.xml` lists artifacts prefixed with `<minecraft>-<forge>`; NeoForge modern `net/neoforged/neoforge/maven-metadata.xml` maps versions to Minecraft (e.g. `21.1.269` -> `1.21.1`), while legacy NeoForge `net/neoforged/forge/maven-metadata.xml` publishes `<minecraft>-<forge>` coordinates (e.g. 1.20.1). SigilNest filters to compatible versions and orders deterministically descending; installer jars are verified with `.sha256`/`.sha1` Maven sidecars and bounded to 256 MiB.
- Installer and processor behavior observed from live Forge/NeoForge 1.21.1 installers: `install_profile.json` spec-1 contains `minecraft`, `version`, `json` (embedded version JSON path), `libraries`, `data` token map, and `processors` with `sides`, `jar`, `classpath`, `args`, and `outputs`; `version.json`/embedded `versionInfo` supplies the loader version profile. Processor jars expose `Main-Class` in `META-INF/MANIFEST.MF`; args use tokens such as `{MINECRAFT_JAR}`, `{LIBRARY_DIR}`, `{INSTALLER}`, `{SIDE}`, `{ROOT}`, Maven `[group:artifact:version]` references, quoted literals, and `/data/` paths. Some output artifacts are declared with empty URLs because processors generate them. SigilNest runs only client/side-less processors, verifies `outputs` hashes and client `--output` tokens, validates generated libraries after execution, backups/restores only shared library targets, streams logs with a 600-second timeout/cancellation, and removes work directories. Processors are unsandboxed third-party Java (explicit trust boundary).
- Legacy Forge formats: Forge 1.12.2 installers use `install_profile.json` with `json` path plus `version.json` and bundled `maven/` artifacts/universal jar; Forge 1.7.10/1.8.9 use `install_profile.json` `versionInfo` plus an `install` map referencing an embedded universal jar. SigilNest extracts safely, uses bundled artifacts when present, verifies sidecars where required (including legacy multi-entry `checksums` lists), and records the resulting profile. Live installs: Forge `1.21.1-52.1.22`, NeoForge `21.1.269` on `1.21.1` (Java 21 processors), Forge `1.12.2-14.23.5.2864`, and Forge `1.7.10-10.13.4.1614-1.7.10`; all passed `verify` and `plan --dry-run` (`BootstrapLauncher`/`ForgeBootstrap`, `launchwrapper.Launch` + FMLTweaker for legacy). Actual authenticated game startup was not tested (M2 pending).
- Merge/inheritance findings: loaders inherit the vanilla version through `inheritsFrom`; SigilNest resolves recursively through manifest metadata with cycle/depth limits, merges parent/child libraries by Maven key selecting the higher version (tie child), concatenates parent then child arguments, lets legacy `minecraftArguments` override inherited modern `arguments`, and preserves the vanilla client jar path through `sigilnestBaseVersion`. This deterministic policy was regression-tested; direct source inspection of PrismLauncher informed architecture/format handling only (PrismLauncher uses Meta/ForgeWrapper/services for similar tasks; no PrismLauncher code or assets were copied).

## 7.6 M4 managed Java runtime research (2026-12-28)

- Adoptium API (live verified 2026-12-28): `GET https://api.adoptium.net/v3/info/available_releases` returned available releases `[8, 11, 16..27]`, `most_recent_feature_release: 27`, `most_recent_lts: 25`. `GET /v3/assets/latest/{major}/hotspot?architecture={arch}&image_type=jdk&os={os}&vendor=eclipse` returns a JSON array with `release_name`, `version.major`/`openjdk_version`, and `binary` (`os`, `architecture`, `image_type`, `package.name`, `package.link`, `package.size`, `package.checksum` = SHA-256, `package.checksum_link`). Example live JDK 21: `jdk-21.0.13.1+2`, `OpenJDK21U-jdk_x64_linux_hotspot_21.0.13.1_2.tar.gz`, 207,869,899 bytes, checksum `bb8a93f9ae6e7a693b2b721e85dbeff26ae1a77447985a8d7afcdd9c7cf6222e`; live JDK 25 was 134 MiB. SigilNest maps Minecraft OS/arch names (`linux`/`osx`/`windows`, `x86_64`/`x86`/`arm64`/`arm32`) to Adoptium (`linux`/`mac`/`windows`, `x64`/`x86`/`aarch64`/`arm`), requires image type `jdk`, valid 64-hex SHA-256, positive size ≤2 GiB, safe package basename, and rejects HTTPS metadata referencing an HTTP package URL. Metadata is fetched through bounded `sigilnest::net::request` with Rune retry/backoff (`remote::fetch_text`).
- Live Linux JDK archive layout: Temurin 21 tar.gz had 542 tar entries (directories, regular files, and 205 symlinks), with all 205 symlinks being relative legal-document links (`legal/<module>/... -> ../java.base/...`) whose targets are regular files inside the archive; one top-level `jdk-21.0.13.1+2/` directory; `bin/java` is executable. The safe extractor therefore supports only validated internal relative symlinks: targets are lexically confined to the extraction root, deferred until regular files/directories are extracted, required to exist, required not to be symlinks themselves, canonicalized within the destination, and created exclusively on Unix. All other entry types (hardlinks, devices, FIFOs, unsupported headers) are rejected. Archive limits are 20,000 entries and 1 GiB uncompressed; duplicates, traversal, absolute/Windows-unsafe/control paths, and existing destinations are rejected; regular-file executable bits are sanitized (`mode & 0o755`, owner rw bits ensured, setuid/setgid stripped). `extract_zip` remains the Windows JDK path and rejects symlinks.
- Integrity and installation findings: Adoptium checksums are SHA-256, while Mojang metadata uses SHA-1; native `sigilnest::crypto::sha256_{string,file}` and `sigilnest::net::download_sha256` were added (same exclusive temp streaming, size enforcement, atomic rename, cancellation, timeout, and cleanup as SHA-1 download). SHA-256 download mismatch/corruption leaves no target and no temp file. After extraction, SigilNest probes the staged `bin/java` (or `bin/java.exe` / `Contents/Home/bin/java`), requires the reported major to match the requested major, computes SHA-256 of `release` and the executable, and writes `.sigilnest-java.json` before atomically renaming the JDK root into `data_dir/java/<major>/` (backup/restore on failure; unique `.work-<uuid>` cleaned on success/error). Health verification re-checks marker fields, hashes, and runtime probe; repair reinstalls damaged/missing-marker runtimes. Runtime removal canonicalizes under `data_dir/java`, refuses symlinks/unmanaged paths, and clears matching global/instance Java paths. A `.lock` directory serializes Java install/remove/repair with 1-hour stale recovery; this addresses M-9 for managed Java operations while other concurrent instance metadata/natives writes remain a documented residual.
- Selection/config findings: discovery merges OS candidates with managed runtimes; managed runtimes are excluded from native duplicate scanning by path containment. Selection skips unhealthy entries, prefers a healthy exact major (managed before system), then the lowest compatible major, and the highest major when unconstrained; explicit CLI/instance/global overrides fail closed. With `java_auto_install=true`, a required major with no compatible healthy runtime installs that exact Temurin major; otherwise install/plan/launch fail with actionable errors. Installer now returns nonzero without writing instance metadata when selection fails (M-5), retaining only a compatible stored per-instance Java path as reinstall fallback. Live Linux tests installed, executed, repaired, and removed Temurin 21/25; Windows/macOS live execution remains unverified. All archive/JDK handling stays behind native transport/extraction/hash primitives; Rune owns policy, metadata validation, marker rules, selection, cleanup, and workflows for CLI and Slint.

## 7.7 M4.2.1 rebranding and migration research (2026-12-28)

- **Brand identity:** official product name SigilNest, former name Glyph, domain `sigilnest.com` acquired (website not verified/published), Cargo/crate/binary `sigilnest`, Rune namespace `sigilnest::*`, env prefix `SIGILNEST_`, keyring service `sigilnest`, reverse-DNS app ID `com.sigilnest.launcher`. The actual Git remote is `https://github.com/ValenscoA/glyph-launcher.git`; the intended renamed URL is `https://github.com/ValenscoA/sigilnest.git` and no remote/history was changed. Cargo.lock contains upstream `ab_glyph`/`ab_glyph_rasterizer` font crates; those are legitimate third-party dependencies and were not renamed.
- **Directory conventions:** inspection found SigilNest/Glyph store `config.toml`, `cache/`, instances, Java runtimes, libraries, and loader profiles all inside one data directory; there were no separate app-specific `XDG_CONFIG_HOME`/`XDG_CACHE_HOME` directories to migrate. Platforms use Linux XDG data (`sigilnest`/legacy `glyph`), Windows `%APPDATA%` (`SigilNest`/legacy `Glyph`), and macOS Application Support (`SigilNest`/legacy `Glyph`); `LocalAppData` is only a Java discovery root, not a legacy app-data location. Migration is restricted to the known legacy default paths and never scans for arbitrary names containing `glyph`.
- **Migration safety:** same-filesystem migration uses atomic rename (no large asset duplication); cross-filesystem migration copies through unique staging with byte-count verification, permission preservation, safe relative symlink support (matching managed JDK legal-doc links), and rejection of absolute/escaping/chained symlinks and special files. `std::fs::File::try_lock` OS advisory locks release automatically on process crash, while stale `.sigilnest-migrating-*` staging is cleaned under the lock; existing new or legacy directories are never overwritten or silently merged. A temporary marker lets Rune rewrite only stored `java_path`/shortcut references whose targets exist after migration. Managed Java `.glyph-java.json` markers remain read-compatible while new writes use `.sigilnest-java.json`.
- **Credential/env compatibility:** the OS keyring binding is generic (`sigilnest::keyring`), so service migration is Rune policy (`rune/accounts.rn`): read new `sigilnest` service first, detect `glyph-launcher`, validate JSON shape, write new, read back/compare, then delete legacy; failures preserve legacy and no plaintext files are used. Debug-only file-backed keyring tests seed legacy entries in isolated temp directories. Environment fallback rules prioritize `SIGILNEST_*`, never mix partial `SIGILNEST_MINECRAFT_*` with `GLYPH_MINECRAFT_*`, keep debug hooks gated, and strip both sensitive prefixes from child environments.
- **Visual identity/platform identity:** the original mark is a geometric hexagonal enclosure with an angular S ribbon, lime accent `#92e358`, transparent colour/mono variants, dark rounded app icon, and white watermark; generated 16-1024 PNG/ICO/ICNS assets live under `assets/branding/` with editable SVG sources in `ui/assets/`. Slint `1.19.1` exposes `slint::set_xdg_app_id`, which `src/gui.rs` sets to `com.sigilnest.launcher` before showing the window so Wayland/X11 app identity matches the desktop entry/`StartupWMClass`; Windows/macOS MSI/bundle metadata remains M4.4 work.

## 7.8 M4.3 offline mode, local accounts, and launch resilience research (2026-12-28)

- **PrismLauncher behavior inspection (reference only; no source copied):** inspected upstream `develop` branch `launcher/minecraft/auth/MinecraftAccount.cpp`, `launcher/minecraft/auth/AuthSession.cpp`, and `launcher/LaunchController.cpp` on 2026-12-28. `createOffline` uses account type Offline, token `"0"`, and a deterministic profile UUID from `uuidFromUsername`; `AuthSession::MakeOffline` sets session `"-"`, token `"0"`, and player name; `fillSession` uses `typeString()` (`"offline"`/`"msa"`); `uuidFromUsername` hashes UTF-8 `OfflinePlayer:<name>` with MD5 and applies Java UUID version-3/IETF variant bits, preserving case. PrismLauncher is GPL-3.0-only; SigilNest keeps its own Rune implementation and uses only generic native MD5 (`md-5 0.11`, MIT/Apache-2.0) and existing original assets.
- **Offline UUID vectors:** generated locally with OpenJDK `UUID.nameUUIDFromBytes` and recorded in `docs/OFFLINE.md` (e.g., `Steve` -> `5627dd98e6be3c21b8a8e92344183641`, `Alex` -> `36532b5ec4423dbba24cc7e55d0f979a`, `player_123` -> `639c2c6455e034a9ba1cf631aef4b628`, `STEVE` differs from `steve`). Vectors are asserted by Rune self-tests.
- **Username constraints:** PrismLauncher’s offline/profile dialog validator uses `[a-zA-Z0-9_]{3,16}` (upstream PR/source inspection); SigilNest enforces the same Rune-owned regex and case-insensitive duplicate rejection across account types.
- **Minecraft terms and server behavior:** official Minecraft EULA (minecraft.net/en-us/eula) grants installation/play for purchased games and restricts redistribution/commercial use; Microsoft/Minecraft Help LAN article documents local-network play; Minecraft Wiki `server.properties` documents `online-mode=true` as requiring verified accounts and recommends `online-mode=false` only for servers not connected to the Internet. SigilNest offline accounts therefore do not authenticate to online-mode servers/Realms and do not bypass ownership.
- **Network boundary design:** offline mode is enforced by a shared native guard (`sigilnest::net::{set_offline_mode,offline_mode}`, checked before client/temp-file creation in request/download/cache paths) plus Rune workflow guards with actionable messages. Cached manifest/version metadata, SHA-256-verified loader profiles, local Java discovery, and cached avatar files remain usable. Scope excludes OS-level isolation of Minecraft, mods, and third-party loader processors.
- **Limitations confirmed:** owner-confirmed live Microsoft authentication on Linux x86_64 with the bundled ID; authenticated startup, automatic token rotation, GUI sign-in, custom client-ID override precedence, portable/offline-mode live checks, Linux aarch64, and Windows/macOS live authentication remain unverified (M2.1 checklist A–F); Windows/macOS offline paths, local custom skins, and OS-level network isolation are unverified/not claimed.

## 7.9 M4.3.1 offline gameplay verification findings (2026-12-28)

- **NeoForge client jar module resolution:** inspected live NeoForge `21.1.269`
  profile JVM argument `-DignoreList=client-extra,${version_name}.jar` and its
  failure `ResolutionException: Modules client and minecraft export package
  com.mojang.blaze3d.systems to module mixinextras.neoforge`. SigilNest stores
  Mojang's client jar as `versions/<id>/client.jar`, while the profile's
  ignoreList names `${version_name}.jar`; the unignored `client.jar` became the
  duplicate `client` module. `rune/launch.rn::ensure_client_jar_ignored`
  appends the actual client jar basename to any `-DignoreList` JVM argument;
  live NeoForge launch was retested to its main menu. No client jar layout
  migration was needed, preserving existing installed data.
- **Actual offline Minecraft startup:** a local account (`Steve`, deterministic
  UUID `5627dd98e6be3c21b8a8e92344183641`) launched Vanilla 1.7.10/1.12.2/
  1.20.4/1.21.1/26.4.1 and Fabric/Quilt/Forge/NeoForge 1.21.1 to the main
  menu with official files. Legacy 1.7.10/1.12.2 and modern 1.20.4/1.21.1
  accepted `--userType offline`; official metadata for these versions does not
  consume `${auth_session}`. Vanilla 26.4.1 completed create/load/save/clean
  exit/reopen/save/clean exit in isolated single-player worlds.
- **Headless display finding:** Minecraft 26.4.1 crashed in Vulkan swapchain
  format negotiation under headless Sway with the pixman renderer
  (`Could not find compatible swapchain format`); the same isolated compositor
  with the Vulkan renderer and Xwayland rendered the game and completed the
  world lifecycle. This is a test-display limitation, not a launch-plan defect.
- **Offline network boundary observation:** actual game/loader processes made
  their own network requests during startup (Minecraft user attributes/Realms
  checks, Forge version check). SigilNest launcher offline plan/readiness/launch
  and fixture-server tests initiate no network; offline mode does not claim
  OS-level isolation of game/mod sockets.
- **Account regressions:** removing a non-active account previously reassigned
  active incorrectly; fixed in `rune/accounts.rn`. Offline account
  normalization strips forged ownership/xuid/client-id fields; local metadata
  remains non-secret, operator-writable data and never authenticates online.

## 7.10 M4.4.1 cross-platform, resource embedding, and CI research (2026-12-28)

- **Rune source loading:** inspected local `rune-0.14.2` `src/compile/source_loader.rs`,
  `src/source.rs`, `src/build.rs`, and `src/compile/mod.rs`. `rune::compile::SourceLoader`
  is publicly exported; `load(root, item, span)` resolves a module `Item` by
  component paths and returns `rune::Source` built via `Source::with_path`.
  This supported embedding all `rune/**/*.rn` sources in a generated static map
  and compiling with a custom loader instead of filesystem discovery.
  `Source::from_path`/`FileSourceLoader` remain used only for explicit
  developer `--rune-dir` overrides.
- **Slint backend/feature audit:** local `slint-1.19.1`, `i-slint-backend-winit-1.19.1`,
  and `i-slint-renderer-software-1.19.1` source/metadata confirmed the project
  uses `backend-winit` + `renderer-software` (winit 0.30.13, softbuffer 0.4.8)
  without femtovg/skia/OpenGL native stacks; Slint 1.19.1 is the MSRV-driving
  dependency (Rust 1.95). `slint::set_xdg_app_id` is a no-op outside
  Unix/Linux per `i-slint-core` context source. `no-frame` is a Window
  `in property` used at component construction; no simple runtime root setter
  was exposed, so a native-frame fallback requires a separate shell/component
  in M4.4.2/M4.4.3 rather than an untested toggle.
- **Credential stores:** keyring 4.2.0 `v1` feature metadata enables
  `apple-native-keyring-store 1.0.3` (Keychain), `windows-native-keyring-store
  1.1.0` (Credential Manager), and `zbus-secret-service-keyring-store 1.0.1`
  (Secret Service). No plaintext fallback exists; native Windows/macOS store
  behavior remains unverified locally.
- **Minecraft platform metadata:** official cached metadata for 1.20.4, 1.21.1,
  and 26.4.1 contains `-XstartOnFirstThread` in JVM entries gated by
  `os.name=osx`, and `natives-macos-arm64`/`natives-windows-arm64` libraries
  (LWJGL 3.3.2/3.3.3/3.4.3); SigilNest's rule evaluator already applies those
  per-entry rules without global flag injection. Legacy 1.7.10/1.12.2 metadata
  lacks ARM64 natives, so those versions are documented as x64/Rosetta or
  emulation cases and never patched with third-party native libraries.
  `metadata::selected_classifier` handles legacy 32/64-bit native maps; modern
  rule-based classifiers resolve with the selected Java runtime arch.
- **Java/process portability:** Java 9+ supports `@argfile` syntax; SigilNest
  uses it only on Windows above a 28,000-character conservative estimate,
  quotes/escapes each non-secret argument, preserves order via direct segments
  for `--accessToken`/`--session`, and deletes temp files after launch. Java 8
  and non-Windows remain unchanged. Tokio 1.55 exposes
  `Command::creation_flags` on Windows, used for `CREATE_NO_WINDOW` only on
  captured/streamed children so CLI inherited launches keep console behavior.
  `fs::rename`/replacement portability adds bounded Windows permission retry
  and read-only clearing in the existing backup/rollback path.
- **CI runner/action research:** official `actions/runner-images` README
  (fetched 2026-12-28) lists `ubuntu-24.04`, `ubuntu-24.04-arm`,
  `windows-2025`, `windows-11-arm`, `macos-26` (arm64), and `macos-26-intel`.
  Action tags/SHAs and `action.yml` inputs were verified via GitHub API/raw
  metadata: `actions/checkout` v7.0.1 (`3d3c42e5aac5ba805825da76410c181273ba90b1`),
  `actions/upload-artifact` v7.0.2 (`cf430e030ddbb5b0abf93d22962f4752f3646cd9`),
  `dtolnay/rust-toolchain` v1 (`d915a31d3cb64096b97269d1c7dd6373c82e7d31`),
  `Swatinem/rust-cache` v2.9.3 (`d1527c8f67ef9af357290475d4af4b0fab8f12e0`).
  upload-artifact v7 supports `archive: false` for single-file uploads; this is
  required to preserve Unix executable bits inside our own tar.gz instead of
  losing them in GitHub's automatic artifact ZIP.
- **Local cross-compilation limits:** `cargo check --target
  x86_64-pc-windows-msvc` failed in `ring` build because the host lacks
  MSVC/Windows SDK headers (`lib.exe`/`assert.h`); no target C/SDK toolchain is
  installed for Windows/macOS. Cross-target attempts are therefore recorded as
  blocked, not compile-only verified. Native CI runners are configured for
  actual compilation/linking/tests once pushed.
- **Local validation tooling:** temporary Linux binaries of `actionlint`
  1.7.12, ShellCheck 0.12.0, and PowerShell 7.7.1 parsed/validated workflow and
  scripts (PowerShell parser only; no Windows execution).


- **First hosted CI observations (run 52318337683):** clean Ubuntu runners
  lacked `fontconfig` pkg-config metadata, blocking Slint/fontique's
  `yeslogic-fontconfig-sys` build; `pkg-config libfontconfig1-dev
  libfreetype-dev` are required build packages and `libfontconfig.so.1` is a
  Linux runtime dependency (`ldd` confirmed). Rust 1.101 Clippy added
  `never_loop`/unreachable analysis for Windows-only tar symlink code and
  `permissions_set_readonly_false` for the Windows-only read-only helper;
  both were fixed with cfg-gated Unix symlink processing and a documented
  Windows-only allow. macOS Clippy found the Linux-only network-namespace
  test helper dead code; it is now cfg-gated. The MSRV job failed because
  locked transitive `parlance 0.1.2` requires Rust 1.96; `0.1.1` (MSRV 1.88,
  same semver range, crates.io checksum `73072a94...`) was selected via
  `cargo update -p parlance --precise 0.1.1`, and `cargo +1.95.0 check --locked
  --all-targets` passed locally. CI stable toolchain is pinned to 1.101.0 for
  reproducibility; hosted run `52323605277` later passed Linux x86_64/ARM64 and
  MSRV 1.95, while Windows/macOS unit-test fixes await rerun.

- **Second hosted CI observations (run 52323605277):** Linux x86_64, Linux
  ARM64, and Rust 1.95 MSRV jobs passed. Windows/macOS failed unit tests:
  Windows path string comparisons needed native `Path::join` components and
  platform-specific GUI shortcut assertions; macOS exposed a real Rune bug
  where host `osx` was rejected by `instance::create_shortcut`/extension that
  only accepted `macos`; both platforms also cascaded a poisoned UI test mutex.
  Fixes were implemented (path construction, `osx` normalization with Rune
  regression, poison-recovering test locks, TOML escaping/canonical CWD/
  keyring fixture portability, macOS java_home fallback) and verified locally;
  hosted rerun pending approval.
- **Second CI follow-up:** see `docs/CI.md` run `52323605277`; local tests now
  run 61 unit, 30 CLI, 228 Rune checks.
- **Third hosted CI observations (run 52329588171):** Linux x86_64/ARM64 and
  MSRV 1.95 passed again. Windows failed GUI TOML-path assertion because
  `toml::to_string` uses single-quoted literal strings for Windows paths;
  macOS passed unit tests but 17 CLI fixtures failed because the `osx:only:1`
  library had no route on macOS and mock HTTP servers could terminate on
  transient accept errors. Fixed with dual-form TOML assertions, a matching
  macOS fixture route/platform assertions, and threaded/error-resilient mock
  servers; local 61 unit + 30 CLI + 228 Rune checks and MSRV check pass.
  Hosted rerun pending approval.
- **Final hosted CI observations (run 52349147028):** all seven jobs passed
  (MSRV 1.95, Linux x86_64/ARM64, Windows x86_64/ARM64, macOS ARM64/x86_64).
  Iteration 2 fixed macOS nonblocking-accepted-socket semantics and Windows
  keyring test backend errors, Java 99 fixture selection, canonical GUI Java
  paths, and Windows path assertions; iteration 3 raised platform timeout to
  75 minutes for the slow Intel macOS release build. All six artifacts were
  API-downloaded, size/SHA-256 verified, archive contents and `SHA256SUMS`
  checked, and Windows smoke binary hash matched; Linux extracted artifact ran
  independently. Download docs corrected for raw `.tar.gz` (`gh api` vs
  `gh run download`).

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
- M3.2 visual/theming/avatar sources: local crate source/docs for `slint 1.19.1` (`std-widgets.slint` `Palette` color-scheme, `i-slint-backend-winit`/Slint desktop-settings and theme handling, `renderer-software` testing backend options, `Image.colorize`, `Path` stroke API, `FlexboxLayout`); `chrono 0.4.46` local-time formatting; `image 0.25.10` PNG-only decoding; Minecraft Wiki `Skin` UV layout (64x64 face/hat regions); isolated headless Sway 1.12 + `grim` captures at 1000x720 for opaque and light-translucent configurations; 34 temporary headless software snapshots across four window sizes. All artwork in `ui/assets/` was authored for SigilNest under GPL-3.0-only; no upstream launcher or game textures were copied.
- M4.2.1 rebranding sources: actual `git remote -v` (`ValenscoA/glyph-launcher.git`) inspected 2026-12-28; local Slint `1.19.1` source (`i-slint-core-1.19.1/api.rs` `set_xdg_app_id`, `context.rs`, `i-slint-backend-winit-1.19.1/winitwindowadapter.rs` Wayland/X11 app-id use); Rust `1.99.1` `std::fs::File::try_lock`/`TryLockError` API; ImageMagick 7 PNG/ICO generation and an ICNS container of PNG chunks (`icp4`/`icp5`/`icp6`/`ic07`-`ic14`); existing GPL-3.0-only Glyph logo/watermark and avatar/instance SVGs inspected for ownership continuity; SigilNest visual identity/logo/watermark/app-icon/favicon SVGs authored for this project under GPL-3.0-only; isolated migration/keyring regression fixtures and a real isolated headless Sway Wayland window verification.
- M4.2 mod loader sources: live probes of Fabric meta (`/v2/versions/loader/1.21.1`, profile JSON), Quilt meta (`/v3/versions/loader/1.21.1`, profile JSON), Forge Maven metadata (`net/minecraftforge/forge/maven-metadata.xml`), NeoForge Maven metadata (`net/neoforged/neoforge` and `net/neoforged/forge`), live Forge/NeoForge installer jars/processors on 2026-12-28, and live installs of Fabric `0.16.10`, Quilt `0.16.0`, Forge `1.21.1-52.1.22`, NeoForge `21.1.269`, Forge `1.12.2-14.23.5.2864`, and Forge `1.7.10-10.13.4.1614-1.7.10`; PrismLauncher source/format inspection for Meta/ForgeWrapper/installer context only (no source or assets copied); local Slint source for loader UI reuse.
- M4.1 managed Java sources: live Adoptium API probes on 2026-12-28 (`/v3/info/available_releases`, `/v3/assets/latest/21/hotspot`, `/v3/assets/latest/25/hotspot`, live Temurin 21/25 Linux tar.gz archives and extracted `bin/java -version`); local crate sources for `tar 0.4.47`, `flate2 1.1.11`, `sha2 0.11.3` (already in `Cargo.lock`); Adoptium/Temurin binary archive layout inspection (542 tar entries, 205 internal relative legal-doc symlinks); `sigilnest java` live install/repair/process-test/remove runs on Linux x86_64. All JDK runtime policy and marker/selection rules are implemented in Rune; no PrismLauncher Java-manager code was copied.
- M4.3 offline sources: PrismLauncher `develop` files `launcher/minecraft/auth/MinecraftAccount.cpp`, `launcher/minecraft/auth/AuthSession.cpp`, and `launcher/LaunchController.cpp` inspected 2026-12-28 (behavior reference only, no code copied); OpenJDK `UUID.nameUUIDFromBytes` local vectors for `OfflinePlayer:<username>`; official Minecraft EULA (`https://www.minecraft.net/en-us/eula`), Minecraft Help LAN article (`https://help.minecraft.net/hc/en-us/articles/4410317081741-Play-Minecraft-Java-Edition-on-a-Local-Area-Network-LAN`), and Minecraft Wiki `server.properties` online-mode documentation; local crate `md-5 0.11.0` (RustCrypto MIT/Apache-2.0); fixture servers/headless Slint tests and isolated Linux Wayland captures.
- M4.4.1 sources: local Cargo registry crate source/metadata for Rune 0.14.2 (`src/compile/source_loader.rs`, `src/source.rs`, `src/build.rs`), Slint 1.19.1 / winit backend / software renderer, keyring 4.2.0 `v1` store features, tokio 1.55 process APIs, and rustls/ring/zip dependency metadata; official cached Mojang metadata supplied by the isolated M4.3.1 live data (`/tmp/m431-live/meta/versions/*.json`); GitHub API/raw action metadata and `actions/runner-images` README fetched 2026-12-28 for action SHAs/inputs and current runner labels (`ubuntu-24.04`, `ubuntu-24.04-arm`, `windows-2025`, `windows-11-arm`, `macos-26`, `macos-26-intel`); Java 9+ `@argfile` launcher documentation; local `actionlint` 1.7.12, ShellCheck 0.12.0, and PowerShell 7.7.1 parser checks.
