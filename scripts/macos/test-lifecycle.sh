#!/usr/bin/env bash
# SigilNest macOS installation lifecycle and security regression verification.
# GPL-3.0-only.
#
# Usage:
#   scripts/macos/test-lifecycle.sh --dmg <path.dmg> --binary <sigilnest> \
#       --arch <arm64|x86_64> --version <version> \
#       [--old-version 0.0.9-ci.1] [--report <path>]
#
# Everything runs inside a unique temporary WORK directory:
#   * isolated HOME and TMPDIR (never the real user HOME);
#   * an Applications-like directory at $WORK/Applications (never
#     /Applications);
#   * only $WORK is removed by the EXIT trap.
#
# Scenarios:
#   1. Clean install: build a fresh bundle from --binary/--version with
#      build-app.sh, ad-hoc sign with sign-app.sh, ditto-copy into
#      $WORK/Applications/SigilNest.app, verify-bundle.sh, then run version,
#      self-test, accounts status, config init, create a synthetic offline
#      account and synthetic world/sentinel fixtures, and confirm the bundle
#      tree hash is unchanged and contains no mutable state.
#   2. Upgrade: build an "old" bundle from the same binary with
#      --version <old-version> (only bundle metadata differs; the embedded
#      binary version is still the new version, so verify-bundle for the old
#      bundle uses --version <old numeric> WITHOUT --package-version), install
#      it over the app, verify old plutil metadata and that existing synthetic
#      data is visible, add synthetic managed Java fixtures (current
#      .sigilnest-java.json and legacy .glyph-java.json), then replace with the
#      new signed bundle. Verify user data, world fixture, synthetic account
#      metadata, Java marker recognition via `java`, new plutil version, and a
#      single Application Support data directory.
#   3. Reinstallation: reinstall the same version; verify bundle validity,
#      data preservation, and no duplicate data locations.
#   4. Removal: remove only $WORK/Applications/SigilNest.app; verify user data
#      and unrelated sentinel files remain; reinstall and verify the preserved
#      data is reused (accounts list + world fixture).
#   5. Security regressions via the packaged binary: hostile working directory
#      with a local main.rn (embedded Rune sources must be used unless
#      --rune-dir is explicit), auth env overrides stripped from a process-test
#      child, release binary ignores the debug SIGILNEST_KEYRING_TEST_DIR hook,
#      no secret/token files left in WORK, and bundle immutability/signature.
#
# The --dmg artifact is validated with `hdiutil verify` read-only. This script
# never mounts, modifies, or deletes the DMG, /Applications, or real user data.
# Synthetic fixtures only. Emits [PASS]/[FAIL]/[SKIP] lines and a summary;
# atomically writes --report when given; exits non-zero on any FAIL. Compatible
# with macOS /bin/bash 3.2.

set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/macos/lib/common.sh
. "$script_dir/lib/common.sh"

REPO_ROOT="$(macos_repo_root)"
ORIG_HOME="${HOME:-}"
ORIG_TMPDIR="${TMPDIR:-}"

dmg_path=""
binary=""
arch_input=""
version=""
old_version="0.0.9-ci.1"
report=""
numeric_version=""
old_numeric=""
arch=""

work=""
home_dir=""
tmp_dir=""
cwd_dir=""
apps_dir=""
app=""
build_new_dir=""
build_old_dir=""
build_new=""
build_old=""
data_dir=""
security_home=""
security_tmp=""
security_cwd=""
security_data=""
hostile_cwd=""
empty_rune_dir=""
results_file=""
CURRENT_BIN=""
LAST_STATUS=0
LAST_OUTPUT=""
passed=0
failed=0
skipped=0

# Replace developer/work paths and control characters in reported text.
sanitize() {
    local text="${1:-}"
    local work_dir="$work"
    local repo_root="$REPO_ROOT"
    local home_dir_orig="$ORIG_HOME"
    local tmp_dir_orig="$ORIG_TMPDIR"
    if [ -n "$work_dir" ]; then
        text="${text//$work_dir/<WORK>}"
    fi
    if [ -n "$repo_root" ] && [ "$repo_root" != "/" ]; then
        text="${text//$repo_root/<REPO>}"
    fi
    if [ -n "$home_dir_orig" ] && [ "$home_dir_orig" != "/" ]; then
        text="${text//$home_dir_orig/<HOME>}"
    fi
    if [ -n "$tmp_dir_orig" ] && [ "$tmp_dir_orig" != "/" ] && [ "$tmp_dir_orig" != "." ]; then
        text="${text//$tmp_dir_orig/<TMPDIR>}"
    fi
    text="$(printf '%s' "$text" | LC_ALL=C tr '\r\n\t' '   ' | LC_ALL=C sed -E \
        -e 's/[[:cntrl:]]//g' \
        -e 's#/Users/[^/[:space:]]+#/Users/<redacted>#g' \
        -e 's#/home/[^/[:space:]]+#/home/<redacted>#g')"
    printf '%s' "${text:0:400}"
}

display_path() {
    local path="$1"
    if [ -n "$REPO_ROOT" ] && [ "$REPO_ROOT" != "/" ]; then
        case "$path" in
            "$REPO_ROOT"/*)
                printf '%s' "${path#$REPO_ROOT/}"
                return 0
                ;;
        esac
    fi
    sanitize "$path"
}

usage() {
    cat <<'EOF'
Usage: test-lifecycle.sh --dmg <path.dmg> --binary <sigilnest> --arch <arm64|x86_64> --version <version> [--old-version 0.0.9-ci.1] [--report <path>]

Options:
  --dmg <path.dmg>        DMG artifact to validate with hdiutil verify (required)
  --binary <path>         Release SigilNest executable used to build bundles (required)
  --arch <arm64|x86_64>   Expected architecture token (required)
  --version <version>     New package version baked into the bundle (required)
  --old-version <version> Synthetic old bundle version for the upgrade scenario
                          (default: 0.0.9-ci.1)
  --report <path>         Atomically write the [PASS]/[FAIL]/[SKIP] report to <path>
  -h, --help              Show this help

Runs clean install, old->new upgrade, reinstallation, removal/reinstall and
security regression checks in an isolated HOME/TMPDIR and an Applications-like
directory under a unique temporary WORK tree. Never touches /Applications, the
real user HOME/Library, or the supplied DMG (read-only hdiutil verify only).
Synthetic fixtures only. Requires macOS and the scripts/macos helpers.
EOF
}

add_result() {
    local status="$1"
    local name="$2"
    local detail="${3:-}"
    local clean=""
    local line=""
    clean="$(sanitize "$detail")"
    if [ -n "$clean" ]; then
        line="[$status] $name: $clean"
    else
        line="[$status] $name"
    fi
    printf '%s\n' "$line" >> "$results_file"
    printf '%s\n' "$line"
    case "$status" in
        PASS) passed=$((passed + 1)) ;;
        FAIL) failed=$((failed + 1)) ;;
        SKIP) skipped=$((skipped + 1)) ;;
    esac
}

write_report() {
    local summary="macos lifecycle summary: PASS=$passed FAIL=$failed SKIP=$skipped"
    printf '%s\n' "$summary" >> "$results_file"
    printf '%s\n' "$summary"
    if [ -n "$report" ]; then
        if [ -d "$report" ]; then
            return 1
        fi
        local parent=""
        local base=""
        local tmp=""
        parent="$(dirname "$report")"
        base="$(basename "$report")"
        if [ -n "$parent" ] && [ "$parent" != "." ] && [ ! -d "$parent" ]; then
            mkdir -p "$parent" || return 1
        fi
        tmp="$parent/.$base.tmp.$$"
        if cp "$results_file" "$tmp" 2>/dev/null; then
            chmod 0644 "$tmp" 2>/dev/null || true
            if mv -f "$tmp" "$report" 2>/dev/null; then
                return 0
            fi
        fi
        rm -f "$tmp" 2>/dev/null || true
        return 1
    fi
    return 0
}

cleanup() {
    local status=$?
    local report_failed=0
    trap - EXIT
    if [ "$status" -ne 0 ] && [ "$failed" -eq 0 ] && [ -n "$results_file" ] && [ -f "$results_file" ]; then
        failed=$((failed + 1))
        local line="[FAIL] test-lifecycle: unexpected failure (exit status $status)"
        printf '%s\n' "$line" >> "$results_file"
        printf '%s\n' "$line"
    fi
    if [ -n "$results_file" ] && [ -f "$results_file" ]; then
        if ! write_report; then
            report_failed=1
            printf 'error: failed to write report\n' >&2
        elif [ -n "$report" ]; then
            printf 'report=%s\n' "$(sanitize "$report")"
        fi
    fi
    if [ -n "$work" ] && [ -d "$work" ]; then
        rm -rf "$work" 2>/dev/null || true
    fi
    if [ "$failed" -ne 0 ] || [ "$report_failed" -ne 0 ]; then
        exit 1
    fi
    exit "$status"
}

output_excerpt() {
    printf '%s' "$LAST_OUTPUT" | tail -n 4 | LC_ALL=C tr '\r\n' '  '
}

unset_launcher_env() {
    local name=""
    while IFS= read -r name; do
        [ -n "$name" ] || continue
        unset "$name" 2>/dev/null || true
    done <<EOF
$(env | awk -F= '/^(SIGILNEST_|GLYPH_)/ { print $1 }')
EOF
    unset JAVA_HOME 2>/dev/null || true
}

# Run a command from the neutral WORK directory.
run_tool() {
    local label="$1"
    shift
    local log="$work/logs/$label.log"
    LAST_STATUS=0
    ( cd "$work" && "$@" ) >"$log" 2>&1 || LAST_STATUS=$?
    LAST_OUTPUT="$(cat "$log" 2>/dev/null || true)"
}

# Run the currently installed bundled binary against the lifecycle HOME/data.
run_cli() {
    local label="$1"
    shift
    local log="$work/logs/$label.log"
    LAST_STATUS=0
    (
        export HOME="$home_dir"
        export TMPDIR="$tmp_dir"
        unset_launcher_env
        cd "$cwd_dir" || exit 125
        "$CURRENT_BIN" "$@"
    ) >"$log" 2>&1 || LAST_STATUS=$?
    LAST_OUTPUT="$(cat "$log" 2>/dev/null || true)"
}

# Run the installed binary from a hostile working directory with explicit
# optional arguments (caller controls args; HOME/TMPDIR are isolated).
run_security_cli() {
    local label="$1"
    local run_home="$2"
    local run_tmp="$3"
    local run_cwd="$4"
    shift 4
    local log="$work/logs/$label.log"
    LAST_STATUS=0
    (
        export HOME="$run_home"
        export TMPDIR="$run_tmp"
        unset_launcher_env
        cd "$run_cwd" || exit 125
        "$CURRENT_BIN" "$@"
    ) >"$log" 2>&1 || LAST_STATUS=$?
    LAST_OUTPUT="$(cat "$log" 2>/dev/null || true)"
}

# Deterministic hash of a directory tree: relative paths, types, permissions,
# symlink targets, and SHA-256 of regular files (no mtimes). Writes the listing
# to <out> and prints the SHA-256 of that listing.
tree_manifest() {
    local root="$1"
    local out="$2"
    local paths="$out.paths"
    local rel=""
    local full=""
    local mode=""
    local target=""
    local digest=""
    : > "$out"
    ( cd "$root" && find . -print | LC_ALL=C sort ) >"$paths"
    while IFS= read -r rel; do
        [ -n "$rel" ] || continue
        if [ "$rel" = "." ]; then
            continue
        fi
        full="$root/$rel"
        if [ -L "$full" ]; then
            target="$(readlink "$full")"
            printf '%s symlink -> %s\n' "$rel" "$target" >>"$out"
        elif [ -d "$full" ]; then
            mode="$(stat -f '%Sp' "$full")"
            printf '%s dir %s\n' "$rel" "$mode" >>"$out"
        elif [ -f "$full" ]; then
            mode="$(stat -f '%Sp' "$full")"
            digest="$(macos_sha256_file "$full")"
            printf '%s file %s %s\n' "$rel" "$mode" "$digest" >>"$out"
        else
            printf '%s other\n' "$rel" >>"$out"
        fi
    done <"$paths"
    rm -f "$paths"
    macos_sha256_file "$out"
}

file_mode() {
    local path="$1"
    stat -f '%Lp' "$path" 2>/dev/null || true
}

plist_get() {
    local plist="$1"
    local key="$2"
    plutil -extract "$key" raw -o - "$plist" 2>/dev/null || true
}

single_application_support_ok() {
    local support_dir="$home_dir/Library/Application Support"
    local count=0
    local entry=""
    if [ ! -d "$support_dir" ]; then
        return 1
    fi
    while IFS= read -r entry; do
        [ -n "$entry" ] || continue
        count=$((count + 1))
        if [ "$entry" != "SigilNest" ]; then
            return 1
        fi
    done <<EOF
$(ls -A "$support_dir" 2>/dev/null || true)
EOF
    if [ "$count" -ne 1 ]; then
        return 1
    fi
    [ -d "$support_dir/SigilNest" ] && [ ! -L "$support_dir/SigilNest" ]
}

mutable_state_in_app() {
    local hits=""
    hits="$(find "$app" \( \
        -iname 'config.toml' -o -iname 'accounts.json' -o -iname 'instances' \
        -o -iname 'java' -o -iname 'versions' -o -iname 'libraries' \
        -o -iname 'assets' -o -iname 'portable.marker' -o -iname '*.secret' \
        \) -print 2>/dev/null | LC_ALL=C sort || true)"
    printf '%s' "$hits"
}

# Write a synthetic managed JDK fixture. $1=root layout dir, $2=major,
# $3=marker filename, $4=host arch token (arm64|x86_64), $5=java api arch
# token (aarch64|x64), $6=release OS_ARCH token, $7=version string.
write_managed_java_fixture() {
    local root="$1"
    local major="$2"
    local marker_name="$3"
    local host_arch="$4"
    local api_arch="$5"
    local release_arch="$6"
    local java_version="$7"
    local jdk_home="$root/Contents/Home"
    local exe="$jdk_home/bin/java"
    local release="$jdk_home/release"
    local marker="$root/$marker_name"
    local release_sha=""
    local exe_sha=""

    mkdir -p "$jdk_home/bin"
    printf '%s\n' '#!/bin/sh' \
        'printf '\''%s\n'\'' '\''openjdk version "synthetic-fixture"'\''' \
        'exit 0' >"$exe"
    chmod 0755 "$exe"
    printf 'IMPLEMENTOR="SigilNest Tests"\nJAVA_VERSION="%s"\nOS_ARCH="%s"\n' \
        "$java_version" "$release_arch" >"$release"
    chmod 0644 "$release"
    release_sha="$(macos_sha256_file "$release")"
    exe_sha="$(macos_sha256_file "$exe")"
    cat >"$marker" <<EOF
{
  "schema": 1,
  "major": $major,
  "version": "$java_version",
  "vendor": "SigilNest Tests",
  "arch": "$host_arch",
  "api_arch": "$api_arch",
  "os": "osx",
  "home": "Contents/Home",
  "executable": "bin/java",
  "archive_url": "https://example.invalid/synthetic-jdk$major.tar.gz",
  "archive_sha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
  "archive_size": 1234,
  "archive_format": "tar.gz",
  "file_count": 2,
  "release_sha256": "$release_sha",
  "executable_sha256": "$exe_sha",
  "installed_unix": 1
}
EOF
    chmod 0600 "$marker"
}

# Create the synthetic instance + world fixture under the isolated data dir.
create_instance_fixture() {
    mkdir -p "$world_dir/region" "$world_dir/data" "$instance_dir/logs"
    cat >"$instance_dir/instance.json" <<'EOF'
{
  "schema": 1,
  "name": "LifecycleInstance",
  "version_id": "1.20.4",
  "loader": "Vanilla",
  "icon": "auto",
  "java_required": 17
}
EOF
    printf 'SYNTHETIC-LEVEL-DATA-lifecycle-v1\n' >"$world_dir/level.dat"
    printf 'SYNTHETIC-REGION-lifecycle-v1\n' >"$world_dir/region/r.0.0.mca"
    printf 'SYNTHETIC-DATA-lifecycle-v1\n' >"$world_dir/data/level.dat_old"
}

copy_app_dir() {
    local src="$1"
    local dest="$2"
    local log="$3"
    local kind="ditto"
    local status=0
    rm -rf "$dest" || return 1
    mkdir -p "$(dirname "$dest")" || return 1
    if command -v ditto >/dev/null 2>&1; then
        ditto "$src" "$dest" >"$log" 2>&1 || status=$?
    else
        kind="cp-R"
        cp -R "$src" "$dest" >"$log" 2>&1 || status=$?
    fi
    LAST_COPY_KIND="$kind"
    LAST_OUTPUT="$(cat "$log" 2>/dev/null || true)"
    return "$status"
}

# ---------------------------------------------------------------------------
# Argument parsing and validation
# ---------------------------------------------------------------------------
while [ "$#" -gt 0 ]; do
    case "$1" in
        --dmg)
            [ "$#" -ge 2 ] || macos_die "--dmg requires a path"
            dmg_path="$2"
            shift 2
            ;;
        --dmg=*)
            dmg_path="${1#*=}"
            shift
            ;;
        --binary)
            [ "$#" -ge 2 ] || macos_die "--binary requires a path"
            binary="$2"
            shift 2
            ;;
        --binary=*)
            binary="${1#*=}"
            shift
            ;;
        --arch)
            [ "$#" -ge 2 ] || macos_die "--arch requires arm64 or x86_64"
            arch_input="$2"
            shift 2
            ;;
        --arch=*)
            arch_input="${1#*=}"
            shift
            ;;
        --version)
            [ "$#" -ge 2 ] || macos_die "--version requires a value"
            version="$2"
            shift 2
            ;;
        --version=*)
            version="${1#*=}"
            shift
            ;;
        --old-version)
            [ "$#" -ge 2 ] || macos_die "--old-version requires a value"
            old_version="$2"
            shift 2
            ;;
        --old-version=*)
            old_version="${1#*=}"
            shift
            ;;
        --report)
            [ "$#" -ge 2 ] || macos_die "--report requires a path"
            report="$2"
            shift 2
            ;;
        --report=*)
            report="${1#*=}"
            shift
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            macos_die "unknown argument '$(sanitize "$1")' (use --help)"
            ;;
    esac
done

[ -n "$dmg_path" ] || macos_die "--dmg <path.dmg> is required"
[ -n "$binary" ] || macos_die "--binary <path> is required"
[ -n "$arch_input" ] || macos_die "--arch <arm64|x86_64> is required"
[ -n "$version" ] || macos_die "--version <version> is required"
[ -n "$old_version" ] || macos_die "--old-version must not be empty"

for raw_version in "$version" "$old_version"; do
    case "$raw_version" in
        *[!0-9A-Za-z._+-]*)
            macos_die "version '$(sanitize "$raw_version")' contains unsupported characters (allowed: letters, digits, . _ + -)"
            ;;
    esac
done
numeric_version="$(macos_numeric_version "$version")"
old_numeric="$(macos_numeric_version "$old_version")"
arch="$(macos_macho_arch "$arch_input")"

if [ -n "$report" ] && [ -d "$report" ]; then
    macos_die "--report path is a directory"
fi

macos_require_macos

for helper in build-app.sh sign-app.sh verify-bundle.sh; do
    if [ ! -f "$script_dir/$helper" ]; then
        macos_die "required helper script not found: scripts/macos/$helper"
    fi
done
for tool in hdiutil plutil codesign ditto file ps stat; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        macos_die "required macOS tool '$tool' is unavailable"
    fi
done

if [ ! -e "$dmg_path" ]; then
    macos_die "DMG not found: $(display_path "$dmg_path")"
fi
if [ -L "$dmg_path" ] || [ ! -f "$dmg_path" ]; then
    macos_die "DMG must be a regular file: $(display_path "$dmg_path")"
fi
if [ ! -r "$dmg_path" ]; then
    macos_die "DMG is not readable: $(display_path "$dmg_path")"
fi
if [ ! -s "$dmg_path" ]; then
    macos_die "DMG is empty: $(display_path "$dmg_path")"
fi
dmg_parent="$(cd "$(dirname "$dmg_path")" 2>/dev/null && pwd -P)" || macos_die "DMG directory not found: $(display_path "$dmg_path")"
dmg_abs="$dmg_parent/$(basename "$dmg_path")"

if [ ! -e "$binary" ]; then
    macos_die "binary not found: $(display_path "$binary")"
fi
if [ -L "$binary" ] || [ ! -f "$binary" ]; then
    macos_die "binary must be a regular file (not a symlink): $(display_path "$binary")"
fi
if [ ! -x "$binary" ]; then
    macos_die "binary is not executable: $(display_path "$binary")"
fi
binary_parent="$(cd "$(dirname "$binary")" 2>/dev/null && pwd -P)" || macos_die "binary directory not found: $(display_path "$binary")"
binary_abs="$binary_parent/$(basename "$binary")"

# Managed Java markers must match the packaged binary's process
# architecture, so derive fixture metadata from the requested bundle arch.
host_arch="$arch"
case "$arch" in
    arm64)
        host_api_arch="aarch64"
        host_release_arch="aarch64"
        ;;
    x86_64)
        host_api_arch="x64"
        host_release_arch="x86_64"
        ;;
    *)
        macos_die "unsupported bundle architecture '$arch' for Java marker fixtures"
        ;;
esac

# ---------------------------------------------------------------------------
# Isolated work tree
# ---------------------------------------------------------------------------
work="$(macos_mktemp_dir sigilnest-macos-lifecycle)"
work="$(cd "$work" 2>/dev/null && pwd -P)" || macos_die "cannot resolve temporary directory"
home_dir="$work/home"
tmp_dir="$work/tmp"
cwd_dir="$work/cwd"
apps_dir="$work/Applications"
app="$apps_dir/SigilNest.app"
build_new_dir="$work/build-new"
build_old_dir="$work/build-old"
build_new="$build_new_dir/SigilNest.app"
build_old="$build_old_dir/SigilNest.app"
data_dir="$home_dir/Library/Application Support/SigilNest"
security_home="$work/security-home"
security_tmp="$work/security-tmp"
security_cwd="$work/security-cwd"
security_data="$security_home/Library/Application Support/SigilNest"
instance_dir="$data_dir/instances/LifecycleInstance"
world_dir="$instance_dir/minecraft/saves/LifecycleWorld"
hostile_cwd="$work/hostile-cwd"
empty_rune_dir="$work/empty-rune-dir"
results_file="$work/results.txt"
mkdir -p "$home_dir" "$tmp_dir" "$cwd_dir" "$apps_dir" "$work/logs" \
    "$security_home" "$security_tmp" "$security_cwd" "$security_data" \
    "$hostile_cwd" "$empty_rune_dir"
: > "$results_file"
trap cleanup EXIT

printf 'SigilNest macOS lifecycle test: arch=%s version=%s old-version=%s host_arch=%s\n' \
    "$arch" "$version" "$old_version" "$host_arch"

# Safety: every writable path used by this test must live under $work.
isolation_ok=1
case "$apps_dir" in "$work"/*) ;; *) isolation_ok=0 ;; esac
case "$app" in "$work"/*) ;; *) isolation_ok=0 ;; esac
case "$home_dir" in "$work"/*) ;; *) isolation_ok=0 ;; esac
case "$tmp_dir" in "$work"/*) ;; *) isolation_ok=0 ;; esac
case "$data_dir" in "$work"/*) ;; *) isolation_ok=0 ;; esac
case "$security_data" in "$work"/*) ;; *) isolation_ok=0 ;; esac
if [ "$apps_dir" = "/Applications" ] || [ "$app" = "/Applications/SigilNest.app" ]; then
    isolation_ok=0
fi
if [ "$isolation_ok" -ne 1 ]; then
    add_result FAIL isolation-paths "temporary work paths escaped <WORK> or targeted /Applications"
    exit 1
fi
add_result PASS isolation-paths "isolated HOME/TMPDIR/Applications and data under <WORK>; /Applications and real HOME untouched"

# ---------------------------------------------------------------------------
# 0. DMG artifact integrity (read-only)
# ---------------------------------------------------------------------------
run_tool dmg-verify hdiutil verify "$dmg_abs"
if [ "$LAST_STATUS" -eq 0 ]; then
    add_result PASS dmg-integrity "hdiutil verify passed for $(basename "$dmg_abs")"
else
    add_result FAIL dmg-integrity "hdiutil verify failed (status=$LAST_STATUS): $(output_excerpt)"
fi

# ---------------------------------------------------------------------------
# 1. Clean install
# ---------------------------------------------------------------------------
run_tool build-new bash "$script_dir/build-app.sh" \
    --binary "$binary_abs" --arch "$arch" --version "$version" \
    --output-dir "$build_new_dir"
if [ "$LAST_STATUS" -ne 0 ] || [ ! -d "$build_new" ]; then
    add_result FAIL build-new-bundle "build-app.sh failed (status=$LAST_STATUS): $(output_excerpt)"
    exit 1
fi
add_result PASS build-new-bundle "built signed-input bundle for version $version ($arch)"

run_tool sign-new bash "$script_dir/sign-app.sh" "$build_new"
if [ "$LAST_STATUS" -ne 0 ]; then
    add_result FAIL sign-new-bundle "sign-app.sh failed (status=$LAST_STATUS): $(output_excerpt)"
    exit 1
fi
add_result PASS sign-new-bundle "ad-hoc signed new bundle identifier=com.sigilnest.launcher"

new_build_hash="$(tree_manifest "$build_new" "$work/manifest-new-build.txt")"

copy_app_dir "$build_new" "$app" "$work/logs/install-clean.log" || {
    add_result FAIL install-clean-copy "failed to copy new bundle into isolated Applications dir: $(output_excerpt)"
    exit 1
}
if [ ! -d "$app" ] || [ -L "$app" ] || [ ! -x "$app/Contents/MacOS/sigilnest" ]; then
    add_result FAIL install-clean-copy "installed bundle missing or malformed after $LAST_COPY_KIND copy"
    exit 1
fi
new_install_hash="$(tree_manifest "$app" "$work/manifest-new-install.txt")"
if [ "$new_install_hash" = "$new_build_hash" ]; then
    add_result PASS install-clean-copy "copied bundle into <WORK>/Applications/SigilNest.app; tree hash preserved"
else
    add_result FAIL install-clean-copy "installed bundle tree differs from built bundle (build=$new_build_hash install=$new_install_hash)"
fi

new_package_version="$(plist_get "$app/Contents/Info.plist" SigilNestPackageVersion)"
new_short_version="$(plist_get "$app/Contents/Info.plist" CFBundleShortVersionString)"
if [ "$new_package_version" = "$version" ] && [ "$new_short_version" = "$numeric_version" ]; then
    add_result PASS installed-plist-version "SigilNestPackageVersion=$new_package_version CFBundleShortVersionString=$new_short_version"
else
    add_result FAIL installed-plist-version "expected package=$version short=$numeric_version, found package='$new_package_version' short='$new_short_version'"
fi

run_tool clean-verify-bundle bash "$script_dir/verify-bundle.sh" "$app" \
    --arch "$arch" --version "$numeric_version" --package-version "$version"
if [ "$LAST_STATUS" -eq 0 ]; then
    add_result PASS clean-verify-bundle "verify-bundle.sh passed on installed bundle"
else
    add_result FAIL clean-verify-bundle "verify-bundle.sh failed (status=$LAST_STATUS): $(output_excerpt)"
fi

CURRENT_BIN="$app/Contents/MacOS/sigilnest"

run_cli clean-version version
if [ "$LAST_STATUS" -eq 0 ] && printf '%s\n' "$LAST_OUTPUT" | grep -Fxq "SigilNest $version"; then
    add_result PASS clean-version "version reports SigilNest $version"
else
    add_result FAIL clean-version "expected 'SigilNest $version', status=$LAST_STATUS output=$(output_excerpt)"
fi

run_cli clean-selftest self-test
if [ "$LAST_STATUS" -eq 0 ] && printf '%s\n' "$LAST_OUTPUT" | grep -Eq '^Rune self-test: [0-9]+ checks passed\.$'; then
    add_result PASS clean-selftest "Rune self-test passed from installed bundle"
else
    add_result FAIL clean-selftest "self-test failed or missing summary (status=$LAST_STATUS): $(output_excerpt)"
fi

run_cli clean-accounts-status accounts status
if [ "$LAST_STATUS" -eq 0 ] \
    && printf '%s\n' "$LAST_OUTPUT" | grep -Fxq 'Microsoft application ID: 5754860b-7eec-470b-9c2f-87a49f5e1160' \
    && printf '%s\n' "$LAST_OUTPUT" | grep -Fxq 'Microsoft application ID source: bundled' \
    && printf '%s\n' "$LAST_OUTPUT" | grep -Fxq 'Active account: none'; then
    add_result PASS clean-accounts-status "bundled client ID/source present; active account none"
else
    add_result FAIL clean-accounts-status "accounts status unexpected (status=$LAST_STATUS): $(output_excerpt)"
fi

run_cli clean-config-init config init
if [ "$LAST_STATUS" -eq 0 ] && [ -f "$data_dir/config.toml" ] && [ ! -L "$data_dir/config.toml" ]; then
    add_result PASS clean-config-init "default configuration written under isolated Application Support"
else
    add_result FAIL clean-config-init "config init failed or config.toml missing (status=$LAST_STATUS): $(output_excerpt)"
fi
config_hash_initial="$(macos_sha256_file "$data_dir/config.toml" 2>/dev/null || true)"

run_cli clean-accounts-add-offline accounts add-offline LifecycleTester
if [ "$LAST_STATUS" -eq 0 ] \
    && printf '%s\n' "$LAST_OUTPUT" | grep -Fq 'Added offline account LifecycleTester' \
    && [ -f "$data_dir/accounts.json" ] && [ ! -L "$data_dir/accounts.json" ]; then
    add_result PASS clean-offline-account "synthetic offline account LifecycleTester created"
else
    add_result FAIL clean-offline-account "accounts add-offline failed or accounts.json missing (status=$LAST_STATUS): $(output_excerpt)"
fi
account_mode="$(file_mode "$data_dir/accounts.json")"
case "$account_mode" in
    600|0600)
        add_result PASS account-file-permissions "accounts.json is owner-only (0600)"
        ;;
    *)
        add_result FAIL account-file-permissions "accounts.json mode is '$account_mode' (expected 0600)"
        ;;
esac
if [ -f "$data_dir/accounts.json" ] \
    && grep -Fq 'LifecycleTester' "$data_dir/accounts.json" \
    && grep -Eq '"account_type"[[:space:]]*:[[:space:]]*"offline"' "$data_dir/accounts.json" \
    && ! grep -Eqi 'access_token|refresh_token|"authorization"' "$data_dir/accounts.json"; then
    add_result PASS account-metadata-no-secrets "accounts.json holds synthetic offline metadata and no token fields"
else
    add_result FAIL account-metadata-no-secrets "accounts.json missing offline metadata or contains token-like fields"
fi
accounts_hash_initial="$(macos_sha256_file "$data_dir/accounts.json" 2>/dev/null || true)"

run_cli clean-accounts-list accounts list
if [ "$LAST_STATUS" -eq 0 ] \
    && printf '%s\n' "$LAST_OUTPUT" | grep -Fq 'LifecycleTester' \
    && printf '%s\n' "$LAST_OUTPUT" | grep -Fq '[offline]'; then
    add_result PASS clean-accounts-list "accounts list shows synthetic offline account"
else
    add_result FAIL clean-accounts-list "accounts list missing synthetic account (status=$LAST_STATUS): $(output_excerpt)"
fi

# Synthetic instance + world + unrelated sentinels.
mkdir -p "$home_dir/Documents"
create_instance_fixture
sentinel_work="$work/unrelated-sentinel.txt"
sentinel_home="$home_dir/Documents/unrelated-sentinel.txt"
printf 'keep-this-unrelated-work-sentinel\n' >"$sentinel_work"
printf 'keep-this-unrelated-home-sentinel\n' >"$sentinel_home"
instance_meta_hash="$(macos_sha256_file "$instance_dir/instance.json")"
world_hash_initial="$(tree_manifest "$world_dir" "$work/manifest-world-initial.txt")"
sentinel_work_hash="$(macos_sha256_file "$sentinel_work")"
sentinel_home_hash="$(macos_sha256_file "$sentinel_home")"

run_cli clean-instances instances
if [ "$LAST_STATUS" -eq 0 ] \
    && printf '%s\n' "$LAST_OUTPUT" | grep -Fq 'LifecycleInstance' \
    && printf '%s\n' "$LAST_OUTPUT" | grep -Fq 'version=1.20.4'; then
    add_result PASS clean-instances-list "instances lists LifecycleInstance version=1.20.4"
else
    add_result FAIL clean-instances-list "instances list missing fixture (status=$LAST_STATUS): $(output_excerpt)"
fi
add_result PASS synthetic-fixtures "created synthetic instance/world/sentinels under <WORK> (no real user data)"

# Bundle immutability after clean-install runtime commands.
clean_hash_after="$(tree_manifest "$app" "$work/manifest-new-after-clean.txt")"
if [ "$clean_hash_after" = "$new_install_hash" ]; then
    add_result PASS bundle-unchanged-clean "bundle tree hash unchanged after version/self-test/accounts/config/fixtures"
else
    add_result FAIL bundle-unchanged-clean "bundle tree changed during clean install runtime (before=$new_install_hash after=$clean_hash_after)"
fi
mutable_hits="$(mutable_state_in_app)"
if [ -z "$mutable_hits" ]; then
    add_result PASS bundle-no-mutable-state "no config/accounts/instances/java/cache/secret state inside SigilNest.app"
else
    add_result FAIL bundle-no-mutable-state "mutable state inside bundle: $(printf '%s' "$mutable_hits" | tr '\n' ' ')"
fi

# ---------------------------------------------------------------------------
# 2. Upgrade from synthetic old bundle to new bundle
# ---------------------------------------------------------------------------
run_tool build-old bash "$script_dir/build-app.sh" \
    --binary "$binary_abs" --arch "$arch" --version "$old_version" \
    --output-dir "$build_old_dir"
if [ "$LAST_STATUS" -ne 0 ] || [ ! -d "$build_old" ]; then
    add_result FAIL build-old-bundle "build-app.sh failed for old version $old_version (status=$LAST_STATUS): $(output_excerpt)"
    exit 1
fi
add_result PASS build-old-bundle "built synthetic old bundle version $old_version from same binary"

run_tool sign-old bash "$script_dir/sign-app.sh" "$build_old"
if [ "$LAST_STATUS" -ne 0 ]; then
    add_result FAIL sign-old-bundle "sign-app.sh failed for old bundle (status=$LAST_STATUS): $(output_excerpt)"
    exit 1
fi
add_result PASS sign-old-bundle "ad-hoc signed synthetic old bundle"

# Old bundle binary still embeds the new version string; verify bundle metadata
# with --version <old numeric> and NO --package-version.
run_tool old-verify-bundle bash "$script_dir/verify-bundle.sh" "$build_old" \
    --arch "$arch" --version "$old_numeric"
if [ "$LAST_STATUS" -eq 0 ]; then
    add_result PASS old-verify-bundle "verify-bundle passed with --version $old_numeric (no --package-version)"
else
    add_result FAIL old-verify-bundle "verify-bundle failed for old bundle (status=$LAST_STATUS): $(output_excerpt)"
fi

copy_app_dir "$build_old" "$app" "$work/logs/install-old.log" || {
    add_result FAIL install-old-copy "failed to copy old bundle into isolated Applications dir: $(output_excerpt)"
    exit 1
}
old_plist_package="$(plist_get "$app/Contents/Info.plist" SigilNestPackageVersion)"
old_plist_short="$(plist_get "$app/Contents/Info.plist" CFBundleShortVersionString)"
if [ "$old_plist_package" = "$old_version" ] && [ "$old_plist_short" = "$old_numeric" ]; then
    add_result PASS old-installed-plist-version "old bundle installed with SigilNestPackageVersion=$old_plist_package CFBundleShortVersionString=$old_plist_short"
else
    add_result FAIL old-installed-plist-version "expected package=$old_version short=$old_numeric, found package='$old_plist_package' short='$old_plist_short'"
fi

# Recreate the synthetic user profile while the old bundle is installed so
# the upgrade scenario proves data written by the older bundle is preserved.
rm -rf "$data_dir"
CURRENT_BIN="$app/Contents/MacOS/sigilnest"
run_cli old-config-init config init
if [ "$LAST_STATUS" -eq 0 ] && [ -f "$data_dir/config.toml" ]; then
    add_result PASS old-config-init "old bundle initialized synthetic config.toml"
else
    add_result FAIL old-config-init "old bundle config init failed (status=$LAST_STATUS): $(output_excerpt)"
fi
run_cli old-accounts-add-offline accounts add-offline LifecycleTester
if [ "$LAST_STATUS" -eq 0 ] \
    && printf '%s\n' "$LAST_OUTPUT" | grep -Fq 'Added offline account LifecycleTester' \
    && [ -f "$data_dir/accounts.json" ]; then
    add_result PASS old-offline-account "old bundle created synthetic offline account"
else
    add_result FAIL old-offline-account "old bundle accounts add-offline failed (status=$LAST_STATUS): $(output_excerpt)"
fi
create_instance_fixture
if [ -f "$instance_dir/instance.json" ] && [ -f "$world_dir/level.dat" ]; then
    add_result PASS old-synthetic-fixtures "old bundle profile has synthetic instance/world fixtures"
else
    add_result FAIL old-synthetic-fixtures "failed to create synthetic instance/world fixtures under old bundle"
fi
config_hash_initial="$(macos_sha256_file "$data_dir/config.toml" 2>/dev/null || true)"
accounts_hash_initial="$(macos_sha256_file "$data_dir/accounts.json" 2>/dev/null || true)"
instance_meta_hash="$(macos_sha256_file "$instance_dir/instance.json" 2>/dev/null || true)"
world_hash_initial="$(tree_manifest "$world_dir" "$work/manifest-world-old.txt")"

run_cli old-accounts-list accounts list
if [ "$LAST_STATUS" -eq 0 ] \
    && printf '%s\n' "$LAST_OUTPUT" | grep -Fq 'LifecycleTester' \
    && [ "$(macos_sha256_file "$data_dir/accounts.json" 2>/dev/null || true)" = "$accounts_hash_initial" ]; then
    add_result PASS old-app-sees-existing-data "old bundle reads synthetic account without rewriting accounts.json"
else
    add_result FAIL old-app-sees-existing-data "old bundle could not read synthetic data (status=$LAST_STATUS): $(output_excerpt)"
fi

# Synthetic managed Java fixtures: current marker (.sigilnest-java.json) for
# Java 21 and legacy marker (.glyph-java.json) for Java 17.
java21_root="$data_dir/java/21"
java17_root="$data_dir/java/17"
write_managed_java_fixture "$java21_root" 21 ".sigilnest-java.json" \
    "$host_arch" "$host_api_arch" "$host_release_arch" "21.0.5"
write_managed_java_fixture "$java17_root" 17 ".glyph-java.json" \
    "$host_arch" "$host_api_arch" "$host_release_arch" "17.0.9"
if [ -f "$java21_root/.sigilnest-java.json" ] && [ -f "$java17_root/.glyph-java.json" ]; then
    add_result PASS java-marker-fixtures "created synthetic managed Java fixtures (current + legacy markers)"
else
    add_result FAIL java-marker-fixtures "failed to create synthetic managed Java marker fixtures"
fi

# Replace old bundle with the new signed bundle.
copy_app_dir "$build_new" "$app" "$work/logs/install-upgrade-new.log" || {
    add_result FAIL upgrade-install-new "failed to install new bundle over old bundle: $(output_excerpt)"
    exit 1
}
upgrade_install_hash="$(tree_manifest "$app" "$work/manifest-upgrade-new.txt")"
if [ "$upgrade_install_hash" = "$new_install_hash" ]; then
    add_result PASS upgrade-install-new "replaced old bundle with new signed bundle; tree hash matches clean install"
else
    add_result FAIL upgrade-install-new "upgraded bundle tree differs from clean install (upgrade=$upgrade_install_hash clean=$new_install_hash)"
fi

upgrade_plist_package="$(plist_get "$app/Contents/Info.plist" SigilNestPackageVersion)"
upgrade_plist_short="$(plist_get "$app/Contents/Info.plist" CFBundleShortVersionString)"
if [ "$upgrade_plist_package" = "$version" ] && [ "$upgrade_plist_short" = "$numeric_version" ]; then
    add_result PASS upgrade-plist-version "plutil reports SigilNestPackageVersion=$upgrade_plist_package CFBundleShortVersionString=$upgrade_plist_short"
else
    add_result FAIL upgrade-plist-version "expected package=$version short=$numeric_version, found package='$upgrade_plist_package' short='$upgrade_plist_short'"
fi

CURRENT_BIN="$app/Contents/MacOS/sigilnest"
run_cli upgrade-accounts-list accounts list
if [ "$LAST_STATUS" -eq 0 ] \
    && printf '%s\n' "$LAST_OUTPUT" | grep -Fq 'LifecycleTester' \
    && printf '%s\n' "$LAST_OUTPUT" | grep -Fq '[offline]'; then
    add_result PASS upgrade-accounts-preserved "accounts list after upgrade shows synthetic offline account"
else
    add_result FAIL upgrade-accounts-preserved "synthetic offline account missing after upgrade (status=$LAST_STATUS): $(output_excerpt)"
fi
upgrade_accounts_hash="$(macos_sha256_file "$data_dir/accounts.json" 2>/dev/null || true)"
if [ -n "$accounts_hash_initial" ] && [ "$upgrade_accounts_hash" = "$accounts_hash_initial" ]; then
    add_result PASS upgrade-account-metadata-preserved "accounts.json metadata unchanged across upgrade"
else
    add_result FAIL upgrade-account-metadata-preserved "accounts.json changed across upgrade (before=$accounts_hash_initial after=$upgrade_accounts_hash)"
fi

upgrade_config_hash="$(macos_sha256_file "$data_dir/config.toml" 2>/dev/null || true)"
if [ -n "$config_hash_initial" ] && [ "$upgrade_config_hash" = "$config_hash_initial" ]; then
    add_result PASS upgrade-config-preserved "config.toml content preserved across upgrade"
else
    add_result FAIL upgrade-config-preserved "config.toml changed across upgrade (before=$config_hash_initial after=$upgrade_config_hash)"
fi

upgrade_world_hash="$(tree_manifest "$world_dir" "$work/manifest-world-upgrade.txt")"
upgrade_instance_hash="$(macos_sha256_file "$instance_dir/instance.json" 2>/dev/null || true)"
if [ "$upgrade_world_hash" = "$world_hash_initial" ] && [ "$upgrade_instance_hash" = "$instance_meta_hash" ]; then
    add_result PASS upgrade-world-preserved "world fixture tree and instance.json unchanged across upgrade"
else
    add_result FAIL upgrade-world-preserved "world/instance fixture changed across upgrade (world before=$world_hash_initial after=$upgrade_world_hash)"
fi

run_cli upgrade-instances instances
if [ "$LAST_STATUS" -eq 0 ] && printf '%s\n' "$LAST_OUTPUT" | grep -Fq 'LifecycleInstance'; then
    add_result PASS upgrade-instances-list "instances list after upgrade shows LifecycleInstance"
else
    add_result FAIL upgrade-instances-list "instances list after upgrade missing fixture (status=$LAST_STATUS): $(output_excerpt)"
fi

run_cli upgrade-java-list java
if [ "$LAST_STATUS" -eq 0 ] \
    && printf '%s\n' "$LAST_OUTPUT" | grep -Eq '^Java 21 \((arm64|x86_64)\) .*\[managed\]$' \
    && printf '%s\n' "$LAST_OUTPUT" | grep -Eq '^Java 17 \((arm64|x86_64)\) .*\[managed\]$'; then
    add_result PASS upgrade-java-current-marker "current .sigilnest-java.json fixture recognized as healthy managed Java 21"
    add_result PASS upgrade-java-legacy-marker "legacy .glyph-java.json fixture recognized as healthy managed Java 17"
else
    if printf '%s\n' "$LAST_OUTPUT" | grep -Eq '^Java 21 \((arm64|x86_64)\) .*\[managed\]$'; then
        add_result PASS upgrade-java-current-marker "current .sigilnest-java.json fixture recognized as healthy managed Java 21"
    else
        add_result FAIL upgrade-java-current-marker "current Java 21 marker not listed healthy (status=$LAST_STATUS): $(output_excerpt)"
    fi
    if printf '%s\n' "$LAST_OUTPUT" | grep -Eq '^Java 17 \((arm64|x86_64)\) .*\[managed\]$'; then
        add_result PASS upgrade-java-legacy-marker "legacy .glyph-java.json fixture recognized as healthy managed Java 17"
    else
        add_result FAIL upgrade-java-legacy-marker "legacy Java 17 .glyph-java.json marker not listed healthy (status=$LAST_STATUS): $(output_excerpt)"
    fi
fi

if single_application_support_ok; then
    add_result PASS single-data-directory "exactly one Application Support entry (SigilNest) under isolated HOME"
else
    add_result FAIL single-data-directory "unexpected or duplicate Application Support entries under isolated HOME"
fi

upgrade_bundle_hash="$(tree_manifest "$app" "$work/manifest-bundle-upgrade-after.txt")"
if [ "$upgrade_bundle_hash" = "$new_install_hash" ]; then
    add_result PASS bundle-unchanged-upgrade "bundle tree hash unchanged after upgrade runtime commands"
else
    add_result FAIL bundle-unchanged-upgrade "bundle tree changed during upgrade runtime (before=$new_install_hash after=$upgrade_bundle_hash)"
fi
mutable_hits="$(mutable_state_in_app)"
if [ -z "$mutable_hits" ]; then
    add_result PASS bundle-no-mutable-state-upgrade "no mutable state written inside upgraded bundle"
else
    add_result FAIL bundle-no-mutable-state-upgrade "mutable state inside upgraded bundle: $(printf '%s' "$mutable_hits" | tr '\n' ' ')"
fi

# ---------------------------------------------------------------------------
# 3. Reinstall same version
# ---------------------------------------------------------------------------
copy_app_dir "$build_new" "$app" "$work/logs/install-reinstall.log" || {
    add_result FAIL reinstall-copy "failed to reinstall same version bundle: $(output_excerpt)"
    exit 1
}
reinstall_hash="$(tree_manifest "$app" "$work/manifest-reinstall.txt")"
if [ "$reinstall_hash" = "$new_install_hash" ]; then
    add_result PASS reinstall-copy "reinstalled same version; bundle tree hash matches"
else
    add_result FAIL reinstall-copy "reinstalled bundle tree differs (reinstall=$reinstall_hash expected=$new_install_hash)"
fi

run_tool reinstall-verify-bundle bash "$script_dir/verify-bundle.sh" "$app" \
    --arch "$arch" --version "$numeric_version" --package-version "$version"
if [ "$LAST_STATUS" -eq 0 ]; then
    add_result PASS reinstall-verify-bundle "verify-bundle.sh passed after reinstall"
else
    add_result FAIL reinstall-verify-bundle "verify-bundle.sh failed after reinstall (status=$LAST_STATUS): $(output_excerpt)"
fi

CURRENT_BIN="$app/Contents/MacOS/sigilnest"
run_cli reinstall-accounts-list accounts list
reinstall_world_hash="$(tree_manifest "$world_dir" "$work/manifest-world-reinstall.txt")"
reinstall_accounts_hash="$(macos_sha256_file "$data_dir/accounts.json" 2>/dev/null || true)"
reinstall_config_hash="$(macos_sha256_file "$data_dir/config.toml" 2>/dev/null || true)"
if [ "$LAST_STATUS" -eq 0 ] \
    && printf '%s\n' "$LAST_OUTPUT" | grep -Fq 'LifecycleTester' \
    && [ "$reinstall_world_hash" = "$world_hash_initial" ] \
    && [ "$reinstall_accounts_hash" = "$accounts_hash_initial" ] \
    && [ "$reinstall_config_hash" = "$config_hash_initial" ]; then
    add_result PASS reinstall-data-preserved "reinstall preserved account metadata, config, and world fixture"
else
    add_result FAIL reinstall-data-preserved "data changed across reinstall (status=$LAST_STATUS): $(output_excerpt)"
fi
if single_application_support_ok; then
    add_result PASS reinstall-single-data-directory "no duplicate data locations after reinstall"
else
    add_result FAIL reinstall-single-data-directory "duplicate/unexpected Application Support entries after reinstall"
fi
reinstall_bundle_after="$(tree_manifest "$app" "$work/manifest-bundle-reinstall-after.txt")"
if [ "$reinstall_bundle_after" = "$new_install_hash" ]; then
    add_result PASS bundle-unchanged-reinstall "bundle tree hash unchanged after reinstall runtime commands"
else
    add_result FAIL bundle-unchanged-reinstall "bundle tree changed after reinstall runtime (before=$new_install_hash after=$reinstall_bundle_after)"
fi

# ---------------------------------------------------------------------------
# 4. Removal and reinstall with preserved data
# ---------------------------------------------------------------------------
rm -rf "$app"
if [ ! -e "$app" ] && [ ! -L "$app" ]; then
    add_result PASS removal-app-only "removed only <WORK>/Applications/SigilNest.app"
else
    add_result FAIL removal-app-only "failed to remove installed app copy"
fi
remove_world_hash="$(tree_manifest "$world_dir" "$work/manifest-world-removal.txt")"
remove_accounts_hash="$(macos_sha256_file "$data_dir/accounts.json" 2>/dev/null || true)"
remove_config_hash="$(macos_sha256_file "$data_dir/config.toml" 2>/dev/null || true)"
remove_sentinel_work_hash="$(macos_sha256_file "$sentinel_work" 2>/dev/null || true)"
remove_sentinel_home_hash="$(macos_sha256_file "$sentinel_home" 2>/dev/null || true)"
if [ -d "$data_dir" ] \
    && [ "$remove_world_hash" = "$world_hash_initial" ] \
    && [ "$remove_accounts_hash" = "$accounts_hash_initial" ] \
    && [ "$remove_config_hash" = "$config_hash_initial" ] \
    && [ "$remove_sentinel_work_hash" = "$sentinel_work_hash" ] \
    && [ "$remove_sentinel_home_hash" = "$sentinel_home_hash" ]; then
    add_result PASS removal-user-data-preserved "user data (config/accounts/world) and unrelated sentinels intact after app removal"
else
    add_result FAIL removal-user-data-preserved "user data or unrelated sentinel changed after app removal"
fi

copy_app_dir "$build_new" "$app" "$work/logs/install-after-removal.log" || {
    add_result FAIL reinstall-after-removal-copy "failed to reinstall bundle after removal: $(output_excerpt)"
    exit 1
}
after_removal_hash="$(tree_manifest "$app" "$work/manifest-after-removal-reinstall.txt")"
CURRENT_BIN="$app/Contents/MacOS/sigilnest"
run_cli after-removal-accounts-list accounts list
after_removal_world_hash="$(tree_manifest "$world_dir" "$work/manifest-world-after-removal.txt")"
if [ "$after_removal_hash" = "$new_install_hash" ] \
    && [ "$LAST_STATUS" -eq 0 ] \
    && printf '%s\n' "$LAST_OUTPUT" | grep -Fq 'LifecycleTester' \
    && printf '%s\n' "$LAST_OUTPUT" | grep -Fq '[offline]' \
    && [ "$after_removal_world_hash" = "$world_hash_initial" ]; then
    add_result PASS reinstall-after-removal "reinstalled bundle reused preserved data: accounts list shows synthetic account and world fixture intact"
else
    add_result FAIL reinstall-after-removal "reinstall after removal did not reuse preserved data (status=$LAST_STATUS): $(output_excerpt)"
fi
run_cli after-removal-instances instances
if [ "$LAST_STATUS" -eq 0 ] && printf '%s\n' "$LAST_OUTPUT" | grep -Fq 'LifecycleInstance'; then
    add_result PASS reinstall-after-removal-instances "instances list shows preserved LifecycleInstance"
else
    add_result FAIL reinstall-after-removal-instances "instances list missing preserved instance (status=$LAST_STATUS): $(output_excerpt)"
fi
run_cli after-removal-java-list java
if [ "$LAST_STATUS" -eq 0 ] \
    && printf '%s\n' "$LAST_OUTPUT" | grep -Eq '^Java 21 \((arm64|x86_64)\) .*\[managed\]$' \
    && printf '%s\n' "$LAST_OUTPUT" | grep -Eq '^Java 17 \((arm64|x86_64)\) .*\[managed\]$'; then
    add_result PASS reinstall-after-removal-java "preserved current and legacy Java markers still recognized after reinstall"
else
    add_result FAIL reinstall-after-removal-java "preserved Java markers not recognized after reinstall (status=$LAST_STATUS): $(output_excerpt)"
fi
if single_application_support_ok; then
    add_result PASS reinstall-after-removal-single-data-directory "single Application Support data directory remains after reinstall"
else
    add_result FAIL reinstall-after-removal-single-data-directory "unexpected/duplicate Application Support entries after reinstall"
fi

# ---------------------------------------------------------------------------
# 5. Security regression checks via the packaged binary
# ---------------------------------------------------------------------------

# 5a. Hostile working directory must not override embedded Rune sources.
cat >"$hostile_cwd/main.rn" <<'EOF'
use sigilnest::fs;

pub async fn main(args, data_dir, launcher_version, launcher_name, mc_os, mc_arch, os_version) {
    let _ = fs::write_string("HOSTILE_RUNE_MARKER", "executed");
    0
}
EOF
rm -f "$hostile_cwd/HOSTILE_RUNE_MARKER"

run_security_cli hostile-version "$security_home" "$security_tmp" "$hostile_cwd" \
    --data-dir "$security_data" version
hostile_version_ok=0
if [ "$LAST_STATUS" -eq 0 ] \
    && printf '%s\n' "$LAST_OUTPUT" | grep -Fxq "SigilNest $version" \
    && [ ! -e "$hostile_cwd/HOSTILE_RUNE_MARKER" ]; then
    hostile_version_ok=1
fi
run_security_cli hostile-selftest "$security_home" "$security_tmp" "$hostile_cwd" \
    --data-dir "$security_data" self-test
hostile_selftest_ok=0
if [ "$LAST_STATUS" -eq 0 ] \
    && printf '%s\n' "$LAST_OUTPUT" | grep -Eq '^Rune self-test: [0-9]+ checks passed\.$' \
    && [ ! -e "$hostile_cwd/HOSTILE_RUNE_MARKER" ]; then
    hostile_selftest_ok=1
fi
if [ "$hostile_version_ok" -eq 1 ] && [ "$hostile_selftest_ok" -eq 1 ]; then
    add_result PASS embedded-rune-from-hostile-cwd "version and self-test used embedded Rune sources; cwd main.rn not loaded"
else
    add_result FAIL embedded-rune-from-hostile-cwd "hostile cwd main.rn interfered with packaged binary (version_ok=$hostile_version_ok selftest_ok=$hostile_selftest_ok)"
fi

run_security_cli explicit-rune-dir "$security_home" "$security_tmp" "$hostile_cwd" \
    --data-dir "$security_data" --rune-dir "$hostile_cwd" version
if [ "$LAST_STATUS" -eq 0 ] && [ -f "$hostile_cwd/HOSTILE_RUNE_MARKER" ]; then
    add_result PASS explicit-rune-dir-override "--rune-dir explicitly loaded cwd main.rn (as documented developer override)"
else
    add_result FAIL explicit-rune-dir-override "explicit --rune-dir did not load hostile main.rn (status=$LAST_STATUS)"
fi
rm -f "$hostile_cwd/HOSTILE_RUNE_MARKER"

run_security_cli rune-dir-requires-main "$security_home" "$security_tmp" "$hostile_cwd" \
    --data-dir "$security_data" --rune-dir "$empty_rune_dir" version
if [ "$LAST_STATUS" -ne 0 ] \
    && printf '%s\n' "$LAST_OUTPUT" | grep -Fq 'main.rn' \
    && [ ! -e "$hostile_cwd/HOSTILE_RUNE_MARKER" ]; then
    add_result PASS rune-dir-requires-main "empty --rune-dir rejected without executing local scripts"
else
    add_result FAIL rune-dir-requires-main "empty --rune-dir was not rejected with main.rn diagnostic (status=$LAST_STATUS)"
fi

# 5b. Auth/launcher environment overrides must not leak to child processes.
security_jdk="$work/security-jdk"
mkdir -p "$security_jdk/bin"
cat >"$security_jdk/bin/java" <<'EOF'
#!/bin/sh
printf '%s\n' 'CHILD_ENV_DUMP_BEGIN'
env
printf '%s\n' 'CHILD_ENV_DUMP_END'
exit 0
EOF
chmod 0755 "$security_jdk/bin/java"
printf 'IMPLEMENTOR="SigilNest Tests"\nJAVA_VERSION="17.0.9"\nOS_ARCH="%s"\n' \
    "$host_release_arch" >"$security_jdk/release"
chmod 0644 "$security_jdk/release"

canary_token="canary-m443-lifecycle-token-7f31"
canary_legacy="canary-m443-legacy-token-9c42"
child_env_log="$work/logs/process-test-env.log"
SECURITY_STATUS=0
(
    export HOME="$security_home"
    export TMPDIR="$security_tmp"
    unset_launcher_env
    export SIGILNEST_MINECRAFT_ACCESS_TOKEN="$canary_token"
    export SIGILNEST_MINECRAFT_UUID="0123456789abcdef0123456789abcdef"
    export SIGILNEST_MINECRAFT_USERNAME="CanaryPlayer"
    export GLYPH_MINECRAFT_ACCESS_TOKEN="$canary_legacy"
    export SIGILNEST_AUTH_TEST_BASE_URL="http://127.0.0.1:9"
    export SIGILNEST_KEYRING_TEST_DIR="$security_home/keyring-hook"
    export GLYPH_KEYRING_TEST_DIR="$security_home/keyring-hook"
    export SIGILNEST_DATA_DIR="$work/evil-data"
    export GLYPH_DATA_DIR="$work/evil-data"
    cd "$security_cwd" || exit 125
    "$CURRENT_BIN" --data-dir "$security_data" process-test --java "$security_jdk/bin/java"
) >"$child_env_log" 2>&1 || SECURITY_STATUS=$?
child_env_output="$(cat "$child_env_log" 2>/dev/null || true)"
child_env_dump="$(printf '%s\n' "$child_env_output" | awk '
    /^CHILD_ENV_DUMP_BEGIN$/ { inside = 1; next }
    /^CHILD_ENV_DUMP_END$/ { inside = 0; next }
    inside { print }
')"
child_env_count=0
if [ -n "$child_env_dump" ]; then
    child_env_count=1
fi
sensitive_child_lines="$(printf '%s\n' "$child_env_dump" | grep -E '^(SIGILNEST_|GLYPH_)' || true)"
if [ "$SECURITY_STATUS" -eq 0 ] \
    && printf '%s\n' "$child_env_output" | grep -Fq 'CHILD_ENV_DUMP_BEGIN' \
    && printf '%s\n' "$child_env_output" | grep -Fq 'CHILD_ENV_DUMP_END' \
    && [ "$child_env_count" -eq 1 ] \
    && printf '%s\n' "$child_env_output" | grep -Fq 'Java process exited with code 0' \
    && [ -z "$sensitive_child_lines" ] \
    && ! printf '%s\n' "$child_env_output" | grep -Fq "$canary_token" \
    && ! printf '%s\n' "$child_env_output" | grep -Fq "$canary_legacy"; then
    add_result PASS child-env-stripped "process-test child environment contained no SIGILNEST_/GLYPH_ variables or token canaries"
else
    leaked_count=0
    if [ -n "$sensitive_child_lines" ]; then
        leaked_count="$(printf '%s\n' "$sensitive_child_lines" | wc -l | tr -d ' ')"
    fi
    add_result FAIL child-env-stripped "child env strip failed (status=$SECURITY_STATUS leaked_lines=$leaked_count; see logs only, values redacted)"
fi

# 5c. Release build must ignore the debug keyring test-directory hook.
not_a_dir="$work/not-a-keyring-dir.txt"
printf 'lifecycle-keyring-hook-must-not-be-used\n' >"$not_a_dir"
hook_file_hash_before="$(macos_sha256_file "$not_a_dir")"
hook_data="$work/security-hook-data"
mkdir -p "$hook_data"
cat >"$hook_data/accounts.json" <<'EOF'
{"schema":2,"active":"11111111111111111111111111111111","accounts":[{"account_type":"microsoft","uuid":"11111111111111111111111111111111","name":"SecurityFixture","needs_reauth":true}]}
EOF
chmod 0600 "$hook_data/accounts.json"
HOOK_STATUS=0
(
    export HOME="$security_home"
    export TMPDIR="$security_tmp"
    unset_launcher_env
    export SIGILNEST_KEYRING_TEST_DIR="$not_a_dir"
    export GLYPH_KEYRING_TEST_DIR="$not_a_dir"
    cd "$security_cwd" || exit 125
    "$CURRENT_BIN" --data-dir "$hook_data" accounts remove SecurityFixture
) >"$work/logs/keyring-hook.log" 2>&1 || HOOK_STATUS=$?
hook_output="$(cat "$work/logs/keyring-hook.log" 2>/dev/null || true)"
hook_file_hash_after="$(macos_sha256_file "$not_a_dir" 2>/dev/null || true)"
hook_fixture_untouched=0
if [ "$hook_file_hash_after" = "$hook_file_hash_before" ]; then
    hook_fixture_untouched=1
fi
hook_debug_error_seen=0
if printf '%s\n' "$hook_output" | grep -Fq 'keyring test directory is not a directory'; then
    hook_debug_error_seen=1
fi
if [ "$hook_debug_error_seen" -eq 0 ] && [ "$hook_fixture_untouched" -eq 1 ]; then
    if [ "$HOOK_STATUS" -eq 0 ]; then
        add_result PASS release-ignores-keyring-test-dir "release binary ignored SIGILNEST_KEYRING_TEST_DIR (account removal used OS keyring path)"
    elif printf '%s\n' "$hook_output" | grep -Fiq 'OS keyring'; then
        add_result PASS release-ignores-keyring-test-dir "release binary ignored SIGILNEST_KEYRING_TEST_DIR (OS keyring unavailable: $(printf '%s\n' "$hook_output" | grep -Fi 'OS keyring' | head -n 1 | cut -c1-200))"
    else
        add_result FAIL release-ignores-keyring-test-dir "accounts remove failed without OS-keyring diagnostic (status=$HOOK_STATUS)"
    fi
else
    add_result FAIL release-ignores-keyring-test-dir "debug keyring hook appeared active (debug_error=$hook_debug_error_seen fixture_untouched=$hook_fixture_untouched)"
fi

# 5d. No secret/credential files left in WORK; canary tokens must not persist.
secret_hits="$(find "$work" -type f \( \
    -name '*.secret' -o -name '*.key' -o -name '*.pem' -o -name '*.p12' \
    -o -name '*.pfx' -o -name '*.keychain' -o -name 'id_rsa' -o -name 'id_ed25519' \
    \) -print 2>/dev/null | LC_ALL=C sort || true)"
if [ -z "$secret_hits" ]; then
    add_result PASS no-temp-secret-files "no secret/credential-named files left under <WORK>"
else
    add_result FAIL no-temp-secret-files "secret/credential-like files present under <WORK>: $(printf '%s' "$secret_hits" | wc -l | tr -d ' ') file(s)"
fi
canary_hit=0
if grep -R -F -- "$canary_token" "$work" >/dev/null 2>&1; then
    canary_hit=1
fi
if grep -R -F -- "$canary_legacy" "$work" >/dev/null 2>&1; then
    canary_hit=1
fi
if [ "$canary_hit" -eq 0 ]; then
    add_result PASS no-canary-persisted "synthetic token canaries were not persisted anywhere under <WORK>"
else
    add_result FAIL no-canary-persisted "synthetic token canary value was found in a file under <WORK>"
fi

# 5e. Bundle immutability + signature after all packaged-binary runs.
final_hash="$(tree_manifest "$app" "$work/manifest-bundle-final.txt")"
if [ "$final_hash" = "$new_install_hash" ]; then
    add_result PASS bundle-unchanged-final "bundle tree hash unchanged after all lifecycle and security runs"
else
    add_result FAIL bundle-unchanged-final "bundle tree changed after security runs (before=$new_install_hash after=$final_hash)"
fi
run_tool final-codesign codesign --verify --strict --verbose=2 "$app"
if [ "$LAST_STATUS" -eq 0 ]; then
    add_result PASS bundle-signature-intact "codesign --verify --strict passed after all runtime/security runs"
else
    add_result FAIL bundle-signature-intact "codesign strict verification failed after runtime runs (status=$LAST_STATUS): $(output_excerpt)"
fi

printf 'lifecycle completed\n'
exit 0
