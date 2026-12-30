#!/usr/bin/env bash
# Verify a SigilNest macOS application bundle. GPL-3.0-only.
#
# Usage:
#   scripts/macos/verify-bundle.sh <SigilNest.app> --arch <arm64|x86_64> \
#       [--version <numeric>] [--package-version <raw>] [--report <path>]
#
# Verifies the fixed bundle contract without writing inside the bundle:
#   * exactly Contents/{Info.plist,MacOS/sigilnest,Resources/{SigilNest.icns,
#     LICENSE,THIRD-PARTY.md}} (Contents/_CodeSignature is allowed after
#     signing), no symlinks, no .DS_Store, no unexpected Mach-O files, and no
#     sensitive or mutable user files;
#   * plutil -lint and required Info.plist keys/values, including numeric
#     X.Y.Z CFBundleShortVersionString/CFBundleVersion, SigilNestPackageVersion,
#     LSMinimumSystemVersion >= 11.0, NSHighResolutionCapable, and absence of
#     LSUIElement/LSEnvironment/permission keys;
#   * icon type/size, executable permission, thin Mach-O architecture, and
#     otool -L references free of developer/build/temp/Homebrew paths;
#   * execution of the bundled executable (`version`, `--help`, `self-test`,
#     `accounts status`) in an isolated HOME/TMPDIR/data-dir-with-spaces-and-
#     Unicode/cwd, with all SIGILNEST_*/GLYPH_* overrides unset;
#   * exact bundled Microsoft application ID lines, no token output, and an
#     unchanged bundle tree hash after the runtime commands.
#
# Safe against a read-only mounted app: only reads from the bundle and writes
# state in a unique temporary work directory. Emits [PASS]/[FAIL]/[SKIP] lines
# followed by SUMMARY: PASS=<n> FAIL=<n> SKIP=<n>, atomically writes --report
# when requested, and exits non-zero on any FAIL. Requires macOS; setting
# SIGILNEST_ALLOW_NON_MACOS=1 only relaxes the host check for non-packaging
# validation (macOS-only tool checks are then reported as SKIP). Compatible
# with macOS /bin/bash 3.2.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/macos/lib/common.sh
. "$script_dir/lib/common.sh"

REPO_ROOT="$(macos_repo_root)"
PLATFORM_OS="$(uname -s)"
PLATFORM_IS_MACOS=0
if [ "$PLATFORM_OS" = "Darwin" ]; then
    PLATFORM_IS_MACOS=1
fi
ORIG_HOME="${HOME:-}"
ORIG_TMPDIR="${TMPDIR:-}"

if [ -n "${CARGO_TARGET_DIR:-}" ]; then
    if [ -d "$CARGO_TARGET_DIR" ]; then
        TARGET_DIR="$(cd "$CARGO_TARGET_DIR" && pwd -P)"
    else
        TARGET_DIR="$CARGO_TARGET_DIR"
    fi
else
    TARGET_DIR="$REPO_ROOT/target"
fi

BUNDLE_IDENTIFIER="com.sigilnest.launcher"
BUNDLE_NAME="SigilNest"
BUNDLE_EXECUTABLE="sigilnest"
BUNDLE_ICON="SigilNest.icns"
BUNDLE_PACKAGE_TYPE="APPL"
MINIMUM_MACOS_VERSION="11.0"
BUNDLED_CLIENT_ID="5754860b-7eec-470b-9c2f-87a49f5e1160"

usage() {
    cat <<'EOF'
Usage: verify-bundle.sh <SigilNest.app> --arch <arm64|x86_64> [--version <numeric>] [--package-version <raw>] [--report <path>]

Options:
  --arch <arm64|x86_64>    Expected thin Mach-O architecture (required)
  --version <numeric>      Expected CFBundleShortVersionString/CFBundleVersion
                           (numeric X.Y.Z; a raw version is normalized to its
                           numeric X.Y.Z form)
  --package-version <raw>  Expected SigilNestPackageVersion and bundled
                           executable `version` string
  --report <path>          Atomically write the [PASS]/[FAIL]/[SKIP] report to
                           <path>
  -h, --help               Show this help

Read-only safe for mounted or installed bundles. Requires macOS; exits non-zero
on any FAIL and prints SUMMARY: PASS=<n> FAIL=<n> SKIP=<n>.
EOF
}

app=""
arch_input=""
version_arg=""
version_given=0
package_version_arg=""
package_version_given=0
report=""

while [ "$#" -gt 0 ]; do
    case "$1" in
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
            [ "$#" -ge 2 ] || macos_die "--version requires a numeric version"
            version_arg="$2"
            version_given=1
            shift 2
            ;;
        --version=*)
            version_arg="${1#*=}"
            version_given=1
            shift
            ;;
        --package-version)
            [ "$#" -ge 2 ] || macos_die "--package-version requires a raw version"
            package_version_arg="$2"
            package_version_given=1
            shift 2
            ;;
        --package-version=*)
            package_version_arg="${1#*=}"
            package_version_given=1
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
        --)
            shift
            break
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        -?*)
            macos_die "unknown option '$1' (use --help)"
            ;;
        *)
            if [ -n "$app" ]; then
                macos_die "unexpected extra argument '$1' (use --help)"
            fi
            app="$1"
            shift
            ;;
    esac
done

if [ "$#" -gt 0 ]; then
    if [ -n "$app" ] || [ "$#" -gt 1 ]; then
        macos_die "unexpected extra argument (only one SigilNest.app path is accepted)"
    fi
    app="$1"
fi

[ -n "$app" ] || macos_die "missing <SigilNest.app> path (use --help)"
[ -n "$arch_input" ] || macos_die "--arch <arm64|x86_64> is required"
case "$arch_input" in
    arm64|x86_64) ;;
    *) macos_die "unsupported --arch '$arch_input' (expected arm64 or x86_64)" ;;
esac
expected_arch="$(macos_macho_arch "$arch_input")"

expected_bundle_version=""
if [ "$version_given" -eq 1 ]; then
    [ -n "$version_arg" ] || macos_die "--version requires a numeric version"
    expected_bundle_version="$(macos_numeric_version "$version_arg")"
fi
if [ "$package_version_given" -eq 1 ]; then
    [ -n "$package_version_arg" ] || macos_die "--package-version requires a raw version"
    case "$package_version_arg" in
        *[!0-9A-Za-z._+-]*)
            macos_die "--package-version '$package_version_arg' contains unsupported characters (allowed: letters, digits, . _ + -)"
            ;;
    esac
fi
if [ -n "$report" ] && [ -d "$report" ]; then
    macos_die "--report path is a directory"
fi

macos_require_macos

# Normalize a trailing slash on the bundle path, then resolve an existing
# bundle to an absolute real path so isolated-cwd runtime checks and tree
# hashing never depend on the caller's working directory.
while [ "${app%/}" != "$app" ] && [ "$app" != "/" ]; do
    app="${app%/}"
done
if [ -d "$app" ]; then
    app_abs="$(cd "$app" 2>/dev/null && pwd -P)" || app_abs=""
    if [ -n "$app_abs" ]; then
        app="$app_abs"
    fi
fi

# Globals populated during checks.
work=""
work_real=""
home_dir=""
tmp_dir=""
data_dir=""
cwd_dir=""
results_file=""
plist=""
plist_short_version=""
plist_short_present=0
runtime_ran=0
tree_before_hash=""
tree_before_ok=0
passed=0
failed=0
skipped=0
report_written=0
report_failed=0
LAST_STATUS=0
ENTRY_DETAIL=""
BINARY_FILE_DESC=""

sanitize() {
    local text="${1:-}"
    if [ -n "$data_dir" ]; then
        text="${text//$data_dir/<DATA>}"
    fi
    if [ -n "$home_dir" ]; then
        text="${text//$home_dir/<HOME>}"
    fi
    if [ -n "$work_real" ]; then
        text="${text//$work_real/<WORK>}"
    fi
    if [ -n "$work" ]; then
        text="${text//$work/<WORK>}"
    fi
    if [ -n "$REPO_ROOT" ] && [ "$REPO_ROOT" != "/" ]; then
        text="${text//$REPO_ROOT/<REPO>}"
    fi
    if [ -n "$ORIG_HOME" ] && [ "$ORIG_HOME" != "/" ]; then
        text="${text//$ORIG_HOME/<HOME>}"
    fi
    if [ -n "$ORIG_TMPDIR" ] && [ "$ORIG_TMPDIR" != "/" ] && [ "$ORIG_TMPDIR" != "." ]; then
        text="${text//$ORIG_TMPDIR/<TMPDIR>}"
    fi
    text="$(printf '%s' "$text" | LC_ALL=C tr '\r\n\t' '   ' | LC_ALL=C tr -cd '\040-\176' | LC_ALL=C sed -E \
        -e 's#/Users/[^/[:space:]]+#/Users/<redacted>#g' \
        -e 's#/home/[^/[:space:]]+#/home/<redacted>#g')"
    if [ "${#text}" -gt 400 ]; then
        text="${text:0:400}"
    fi
    printf '%s' "$text"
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

emit_summary_and_report() {
    local summary=""
    local report_dir=""
    local tmp_report=""
    report_written=1
    summary="SUMMARY: PASS=$passed FAIL=$failed SKIP=$skipped"
    printf '%s\n' "$summary" >> "$results_file"
    printf '%s\n' "$summary"
    if [ -z "$report" ]; then
        return 0
    fi
    if [ -d "$report" ]; then
        return 1
    fi
    report_dir="$(dirname "$report")"
    if [ -n "$report_dir" ] && [ "$report_dir" != "." ] && [ ! -d "$report_dir" ]; then
        if ! mkdir -p "$report_dir"; then
            return 1
        fi
    fi
    if ! tmp_report="$(mktemp "${report}.tmp.XXXXXX" 2>/dev/null)"; then
        return 1
    fi
    if ! cp "$results_file" "$tmp_report" 2>/dev/null; then
        rm -f "$tmp_report" 2>/dev/null || true
        return 1
    fi
    chmod 0644 "$tmp_report" 2>/dev/null || true
    if ! mv -f "$tmp_report" "$report" 2>/dev/null; then
        rm -f "$tmp_report" 2>/dev/null || true
        return 1
    fi
    return 0
}

cleanup() {
    local status=$?
    local emit_status=0
    trap - EXIT
    if [ "$report_written" -eq 0 ] && [ -n "$results_file" ] && [ -f "$results_file" ]; then
        if [ "$status" -ne 0 ] && [ "$failed" -eq 0 ]; then
            add_result FAIL "verify-bundle" "unexpected failure (exit status $status)"
        fi
        if [ "$status" -ne 0 ]; then
            if ! emit_summary_and_report; then
                printf 'error: failed to write report\n' >&2
                emit_status=1
            fi
        fi
    fi
    if [ -n "$work" ] && [ -d "$work" ]; then
        rm -rf "$work"
    fi
    if [ "$status" -eq 0 ]; then
        if [ "$failed" -ne 0 ] || [ "$emit_status" -ne 0 ]; then
            status=1
        fi
    fi
    exit "$status"
}
trap cleanup EXIT

work="$(macos_mktemp_dir sigilnest-verify-bundle)"
work_real="$(cd "$work" && pwd -P)"
home_dir="$work/home"
tmp_dir="$work/tmp"
data_dir="$work/data dir ユニコード-Δ"
cwd_dir="$work/cwd"
results_file="$work/results.txt"
mkdir -p "$home_dir" "$tmp_dir" "$data_dir" "$cwd_dir"
: > "$results_file"

is_real_dir() {
    [ -d "$1" ] && [ ! -L "$1" ]
}

is_real_file() {
    [ -f "$1" ] && [ ! -L "$1" ]
}

require_tool() {
    local tool="$1"
    local check="$2"
    if command -v "$tool" >/dev/null 2>&1; then
        return 0
    fi
    if [ "$PLATFORM_IS_MACOS" -eq 1 ]; then
        add_result FAIL "$check.tool" "required tool '$tool' is unavailable"
    else
        add_result SKIP "$check" "required tool '$tool' is unavailable on a non-macOS dry run"
    fi
    return 1
}

list_children() {
    local dir="$1"
    local entry=""
    local name=""
    for entry in "$dir"/* "$dir"/.[!.]* "$dir"/..?*; do
        if [ -e "$entry" ] || [ -L "$entry" ]; then
            name="${entry##*/}"
            printf '%s\n' "$name"
        fi
    done | LC_ALL=C sort
}

# Compares direct children of $1 against required/optional space-separated
# names. Sets ENTRY_DETAIL and returns 0 when the directory matches.
check_entries() {
    local dir="$1"
    local required="$2"
    local optional="$3"
    local entries=""
    local entry=""
    local req=""
    local missing=""
    local unexpected=""
    ENTRY_DETAIL=""
    if [ ! -d "$dir" ]; then
        ENTRY_DETAIL="directory missing"
        return 1
    fi
    entries="$(list_children "$dir")"
    while IFS= read -r entry; do
        [ -n "$entry" ] || continue
        case " $required $optional " in
            *" $entry "*) ;;
            *) unexpected="${unexpected:+$unexpected, }$entry" ;;
        esac
    done <<EOF
$entries
EOF
    for req in $required; do
        if ! printf '%s\n' "$entries" | grep -Fxq -e "$req"; then
            missing="${missing:+$missing, }$req"
        fi
    done
    if [ -n "$missing" ]; then
        ENTRY_DETAIL="missing: $missing"
    fi
    if [ -n "$unexpected" ]; then
        ENTRY_DETAIL="${ENTRY_DETAIL:+$ENTRY_DETAIL; }unexpected: $unexpected"
    fi
    if [ -n "$ENTRY_DETAIL" ]; then
        return 1
    fi
    return 0
}

extract_arch_tokens() {
    printf '%s\n' "${1:-}" | LC_ALL=C tr ' ,():' '\n\n\n\n\n' | awk '
        $0 == "arm64" || $0 == "arm64e" || $0 == "x86_64" ||
        $0 == "i386" || $0 == "ppc" || $0 == "ppc64" { print $0 }
    ' | LC_ALL=C sort -u
}

file_mode() {
    LC_ALL=C ls -ld "$1" 2>/dev/null | awk '{ print $1 }'
}

file_size() {
    wc -c < "$1" 2>/dev/null | tr -d ' '
}

# Prints a deterministic hash over sorted relative paths, entry types,
# permissions, file sizes, and SHA-256 digests of bundle contents. The
# listing is written to $1 for optional diagnostics.
compute_tree_hash() {
    local listing_file="$1"
    local rel=""
    local mode=""
    local size=""
    local digest=""
    (
        cd "$app" || exit 1
        find . -print | LC_ALL=C sort | while IFS= read -r rel; do
            if [ -L "$rel" ]; then
                mode="$(file_mode "$rel")"
                printf 'l %s %s\n' "$mode" "$rel"
            elif [ -d "$rel" ]; then
                mode="$(file_mode "$rel")"
                printf 'd %s %s\n' "$mode" "$rel"
            elif [ -f "$rel" ]; then
                mode="$(file_mode "$rel")"
                size="$(file_size "$rel")"
                if ! digest="$(macos_sha256_file "$rel")"; then
                    exit 1
                fi
                printf 'f %s %s %s %s\n' "$mode" "$size" "$digest" "$rel"
            else
                printf '? %s\n' "$rel"
            fi
        done > "$listing_file"
    ) || return 1
    macos_sha256_file "$listing_file"
}

check_bundle_layout() {
    local detail=""
    local type_detail=""
    local req=""
    local rdetail=""

    if [ ! -e "$app" ] && [ ! -L "$app" ]; then
        add_result FAIL "bundle.directory" "bundle path does not exist"
        return 0
    fi
    if ! is_real_dir "$app"; then
        add_result FAIL "bundle.directory" "bundle path is not a real directory"
        return 0
    fi
    add_result PASS "bundle.directory" "bundle directory present"

    if check_entries "$app" "Contents" "" && is_real_dir "$app/Contents"; then
        add_result PASS "bundle.top-level" "only Contents is present"
    else
        detail="$ENTRY_DETAIL"
        if [ -z "$detail" ]; then
            detail="Contents is not a real directory"
        fi
        add_result FAIL "bundle.top-level" "$detail"
    fi

    if check_entries "$app/Contents" "Info.plist MacOS Resources" "_CodeSignature"; then
        type_detail=""
        if ! is_real_file "$app/Contents/Info.plist"; then
            type_detail="Info.plist is not a regular file"
        fi
        if ! is_real_dir "$app/Contents/MacOS"; then
            type_detail="${type_detail:+$type_detail; }MacOS is not a directory"
        fi
        if ! is_real_dir "$app/Contents/Resources"; then
            type_detail="${type_detail:+$type_detail; }Resources is not a directory"
        fi
        if [ -e "$app/Contents/_CodeSignature" ] || [ -L "$app/Contents/_CodeSignature" ]; then
            if ! is_real_dir "$app/Contents/_CodeSignature"; then
                type_detail="${type_detail:+$type_detail; }_CodeSignature is not a directory"
            fi
        fi
        if [ -z "$type_detail" ]; then
            add_result PASS "bundle.contents" "Info.plist, MacOS, and Resources present with expected types"
        else
            add_result FAIL "bundle.contents" "$type_detail"
        fi
    else
        add_result FAIL "bundle.contents" "$ENTRY_DETAIL"
    fi

    if check_entries "$app/Contents/MacOS" "sigilnest" ""; then
        if is_real_file "$app/Contents/MacOS/sigilnest"; then
            add_result PASS "bundle.macos" "Contents/MacOS contains only the regular sigilnest executable"
        else
            add_result FAIL "bundle.macos" "Contents/MacOS/sigilnest is not a regular file"
        fi
    else
        add_result FAIL "bundle.macos" "$ENTRY_DETAIL"
    fi

    if check_entries "$app/Contents/Resources" "SigilNest.icns LICENSE THIRD-PARTY.md" ""; then
        rdetail=""
        for req in SigilNest.icns LICENSE THIRD-PARTY.md; do
            if ! is_real_file "$app/Contents/Resources/$req"; then
                rdetail="${rdetail:+$rdetail; }$req is not a regular file"
            fi
        done
        if [ -z "$rdetail" ]; then
            add_result PASS "bundle.resources" "SigilNest.icns, LICENSE, and THIRD-PARTY.md present"
        else
            add_result FAIL "bundle.resources" "$rdetail"
        fi
    else
        add_result FAIL "bundle.resources" "$ENTRY_DETAIL"
    fi
}

check_bundle_hygiene() {
    local hits=""
    local bad=""
    local rel=""
    local fpath=""
    local file_desc=""

    if ! is_real_dir "$app"; then
        add_result SKIP "bundle.no-symlinks" "bundle directory unavailable"
        add_result SKIP "bundle.no-ds-store" "bundle directory unavailable"
        add_result SKIP "bundle.macho-files" "bundle directory unavailable"
        add_result SKIP "bundle.sensitive-files" "bundle directory unavailable"
        return 0
    fi

    hits="$(find "$app" -type l -print 2>/dev/null | LC_ALL=C sort || true)"
    if [ -n "$hits" ]; then
        add_result FAIL "bundle.no-symlinks" "symlink(s) present inside bundle: $(printf '%s' "$hits" | tr '\n' ' ')"
    else
        add_result PASS "bundle.no-symlinks" "no symlinks inside bundle"
    fi

    hits="$(find "$app" -name '.DS_Store' -print 2>/dev/null | LC_ALL=C sort || true)"
    if [ -n "$hits" ]; then
        add_result FAIL "bundle.no-ds-store" ".DS_Store metadata present inside bundle"
    else
        add_result PASS "bundle.no-ds-store" "no .DS_Store metadata inside bundle"
    fi

    if require_tool file "bundle.macho-files"; then
        bad=""
        while IFS= read -r fpath; do
            [ -n "$fpath" ] || continue
            rel="${fpath#"$app"/}"
            if [ "$rel" = "Contents/MacOS/sigilnest" ]; then
                continue
            fi
            file_desc="$(file -b "$fpath" 2>/dev/null || true)"
            case "$file_desc" in
                *Mach-O*) bad="${bad:+$bad, }$rel" ;;
            esac
        done <<EOF
$(find "$app" -type f -print 2>/dev/null | LC_ALL=C sort)
EOF
        if [ -n "$bad" ]; then
            add_result FAIL "bundle.macho-files" "unexpected Mach-O file(s) in bundle: $bad"
        else
            add_result PASS "bundle.macho-files" "only Contents/MacOS/sigilnest is Mach-O"
        fi
    fi

    hits="$(find "$app" \( \
        -iname '*.pem' -o -iname '*.key' -o -iname '*.p12' -o -iname '*.pfx' \
        -o -iname '*.p8' -o -iname '*.kdbx' -o -iname '*.keychain*' \
        -o -iname '*.mobileprovision' -o -iname 'id_rsa*' -o -iname 'id_ed25519*' \
        -o -iname 'id_ecdsa*' -o -iname 'config.toml' -o -iname 'accounts.json' \
        -o -iname '.netrc' -o -iname '*token*' -o -iname '*secret*' \
        -o -iname 'portable.marker' \
        \) -print 2>/dev/null | LC_ALL=C sort || true)"
    if [ -n "$hits" ]; then
        add_result FAIL "bundle.sensitive-files" "sensitive/user file(s) present inside bundle: $(printf '%s' "$hits" | tr '\n' ' ')"
    else
        add_result PASS "bundle.sensitive-files" "no private keys, tokens, keychains, or user config inside bundle"
    fi
}

check_executable() {
    local bin="$app/Contents/MacOS/sigilnest"
    if ! is_real_file "$bin"; then
        if [ ! -e "$bin" ] && [ ! -L "$bin" ]; then
            add_result FAIL "executable.permissions" "Contents/MacOS/sigilnest is missing"
        else
            add_result FAIL "executable.permissions" "Contents/MacOS/sigilnest is not a regular file"
        fi
        return 0
    fi
    if [ -x "$bin" ]; then
        add_result PASS "executable.permissions" "Contents/MacOS/sigilnest is executable"
    else
        add_result FAIL "executable.permissions" "Contents/MacOS/sigilnest is not executable"
    fi
}

check_icon() {
    local icon="$app/Contents/Resources/SigilNest.icns"
    local desc=""
    local size=""
    if ! is_real_file "$icon"; then
        add_result FAIL "icon.file" "Contents/Resources/SigilNest.icns is missing or not a regular file"
        add_result FAIL "icon.size" "Contents/Resources/SigilNest.icns is missing"
        return 0
    fi
    if require_tool file "icon.file"; then
        desc="$(file -b "$icon" 2>/dev/null || true)"
        case "$desc" in
            *"Mac OS X icon"*)
                add_result PASS "icon.file" "file reports a Mac OS X icon"
                ;;
            *)
                add_result FAIL "icon.file" "file did not report a Mac OS X icon (got: ${desc:-no output})"
                ;;
        esac
    fi
    size="$(wc -c < "$icon" 2>/dev/null | tr -d ' ' || true)"
    case "$size" in
        ''|*[!0-9]*)
            add_result FAIL "icon.size" "could not determine icon size"
            ;;
        *)
            if [ "$size" -gt 10240 ]; then
                add_result PASS "icon.size" "icon is $size bytes (> 10240)"
            else
                add_result FAIL "icon.size" "icon is $size bytes (expected > 10240)"
            fi
            ;;
    esac
}

plist_extract() {
    plutil -extract "$1" raw -o - "$plist" 2>/dev/null
}

plist_get() {
    local key="$1"
    local value=""
    if value="$(plist_extract "$key")"; then
        printf '%s' "$value"
        return 0
    fi
    return 1
}

is_xyz_version() {
    printf '%s\n' "${1:-}" | awk -F. '{ exit((NF == 3 && $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ && $3 ~ /^[0-9]+$/) ? 0 : 1) }'
}

version_at_least() {
    printf '%s\n' "$1" | awk -v want="$2" '
        {
            ng = split($0, g, ".");
            nw = split(want, w, ".");
            n = (ng > nw) ? ng : nw;
            for (i = 1; i <= n; i++) {
                gv = (i <= ng) ? g[i] + 0 : 0;
                wv = (i <= nw) ? w[i] + 0 : 0;
                if (gv > wv) exit 0;
                if (gv < wv) exit 1;
            }
            exit 0;
        }
    '
}

expect_plist_string() {
    local key="$1"
    local expected="$2"
    local check="$3"
    local value=""
    if value="$(plist_get "$key")"; then
        if [ "$value" = "$expected" ]; then
            add_result PASS "$check" "$key=$value"
        else
            add_result FAIL "$check" "$key mismatch: expected '$expected', found '$value'"
        fi
    else
        add_result FAIL "$check" "$key is missing or not a scalar value"
    fi
}

check_plist() {
    local lint_output=""
    local value=""
    local dump=""
    plist="$app/Contents/Info.plist"

    if ! is_real_file "$plist"; then
        add_result FAIL "info-plist.lint" "Contents/Info.plist is missing or not a regular file"
        return 0
    fi
    if ! require_tool plutil "info-plist.plutil"; then
        return 0
    fi
    if lint_output="$(plutil -lint "$plist" 2>&1)"; then
        add_result PASS "info-plist.lint" "plutil -lint passed"
    else
        add_result FAIL "info-plist.lint" "plutil -lint failed: $lint_output"
        return 0
    fi

    expect_plist_string "CFBundleIdentifier" "$BUNDLE_IDENTIFIER" "plist.CFBundleIdentifier"
    expect_plist_string "CFBundleName" "$BUNDLE_NAME" "plist.CFBundleName"
    expect_plist_string "CFBundleDisplayName" "$BUNDLE_NAME" "plist.CFBundleDisplayName"
    expect_plist_string "CFBundleExecutable" "$BUNDLE_EXECUTABLE" "plist.CFBundleExecutable"
    expect_plist_string "CFBundlePackageType" "$BUNDLE_PACKAGE_TYPE" "plist.CFBundlePackageType"
    expect_plist_string "CFBundleIconFile" "$BUNDLE_ICON" "plist.CFBundleIconFile"
    expect_plist_string "CFBundleInfoDictionaryVersion" "6.0" "plist.CFBundleInfoDictionaryVersion"
    expect_plist_string "CFBundleDevelopmentRegion" "en" "plist.CFBundleDevelopmentRegion"
    expect_plist_string "NSPrincipalClass" "NSApplication" "plist.NSPrincipalClass"
    expect_plist_string "LSApplicationCategoryType" "public.app-category.games" "plist.LSApplicationCategoryType"
    expect_plist_string "NSHighResolutionCapable" "true" "plist.NSHighResolutionCapable"

    if value="$(plist_get CFBundleShortVersionString)"; then
        plist_short_version="$value"
        plist_short_present=1
        if ! is_xyz_version "$value"; then
            add_result FAIL "plist.CFBundleShortVersionString" "not numeric X.Y.Z: '$value'"
        elif [ -n "$expected_bundle_version" ] && [ "$value" != "$expected_bundle_version" ]; then
            add_result FAIL "plist.CFBundleShortVersionString" "expected $expected_bundle_version, found $value"
        else
            add_result PASS "plist.CFBundleShortVersionString" "$value"
        fi
    else
        add_result FAIL "plist.CFBundleShortVersionString" "key missing or not a scalar value"
    fi

    if value="$(plist_get CFBundleVersion)"; then
        if ! is_xyz_version "$value"; then
            add_result FAIL "plist.CFBundleVersion" "not numeric X.Y.Z: '$value'"
        elif [ "$plist_short_present" -eq 1 ] && [ "$value" != "$plist_short_version" ]; then
            add_result FAIL "plist.CFBundleVersion" "CFBundleVersion '$value' differs from CFBundleShortVersionString '$plist_short_version'"
        elif [ -n "$expected_bundle_version" ] && [ "$value" != "$expected_bundle_version" ]; then
            add_result FAIL "plist.CFBundleVersion" "expected $expected_bundle_version, found $value"
        else
            add_result PASS "plist.CFBundleVersion" "$value"
        fi
    else
        add_result FAIL "plist.CFBundleVersion" "key missing or not a scalar value"
    fi

    if value="$(plist_get SigilNestPackageVersion)"; then
        case "$value" in
            ''|*[!0-9A-Za-z._+-]*)
                add_result FAIL "plist.SigilNestPackageVersion" "invalid characters in package version '$value'"
                ;;
            *)
                if [ "$package_version_given" -eq 1 ] && [ "$value" != "$package_version_arg" ]; then
                    add_result FAIL "plist.SigilNestPackageVersion" "expected $package_version_arg, found $value"
                else
                    add_result PASS "plist.SigilNestPackageVersion" "$value"
                fi
                ;;
        esac
    else
        add_result FAIL "plist.SigilNestPackageVersion" "key missing or not a scalar value"
    fi

    if value="$(plist_get LSMinimumSystemVersion)"; then
        if ! printf '%s\n' "$value" | awk -F. '{ if (NF < 1) exit 1; for (i = 1; i <= NF; i++) if ($i !~ /^[0-9]+$/) exit 1; exit 0 }'; then
            add_result FAIL "plist.LSMinimumSystemVersion" "not a numeric dotted version: '$value'"
        elif version_at_least "$value" "$MINIMUM_MACOS_VERSION"; then
            add_result PASS "plist.LSMinimumSystemVersion" "$value (>= $MINIMUM_MACOS_VERSION)"
        else
            add_result FAIL "plist.LSMinimumSystemVersion" "$value is lower than required $MINIMUM_MACOS_VERSION"
        fi
    else
        add_result FAIL "plist.LSMinimumSystemVersion" "key missing or not a scalar value"
    fi

    if value="$(plist_get CFBundleSupportedPlatforms.0)"; then
        if [ "$value" != "MacOSX" ]; then
            add_result FAIL "plist.CFBundleSupportedPlatforms" "expected [MacOSX], found '$value'"
        elif plist_get CFBundleSupportedPlatforms.1 >/dev/null 2>&1; then
            add_result FAIL "plist.CFBundleSupportedPlatforms" "unexpected extra CFBundleSupportedPlatforms entries"
        else
            add_result PASS "plist.CFBundleSupportedPlatforms" "[MacOSX]"
        fi
    else
        add_result FAIL "plist.CFBundleSupportedPlatforms" "CFBundleSupportedPlatforms is missing or not an array of strings"
    fi

    if value="$(plist_get NSHumanReadableCopyright)"; then
        if [ -n "$value" ] && printf '%s' "$value" | grep -Fq -e 'SigilNest Contributors' && printf '%s' "$value" | grep -Fq -e 'GPL-3.0-only'; then
            add_result PASS "plist.NSHumanReadableCopyright" "SigilNest Contributors / GPL-3.0-only"
        else
            add_result FAIL "plist.NSHumanReadableCopyright" "unexpected copyright value: $value"
        fi
    else
        add_result FAIL "plist.NSHumanReadableCopyright" "key missing or not a scalar value"
    fi

    if value="$(plist_get LSUIElement)"; then
        add_result FAIL "plist.LSUIElement-absent" "LSUIElement must be absent (found: $value)"
    else
        add_result PASS "plist.LSUIElement-absent" "LSUIElement absent"
    fi
    if value="$(plist_get LSEnvironment)"; then
        add_result FAIL "plist.LSEnvironment-absent" "LSEnvironment must be absent (no environment injection)"
    else
        add_result PASS "plist.LSEnvironment-absent" "LSEnvironment absent"
    fi

    dump="$(plutil -p "$plist" 2>/dev/null || true)"
    if printf '%s\n' "$dump" | grep -Eq -e 'com\.apple\.security\.|UsageDescription|Entitlement'; then
        add_result FAIL "plist.no-permission-keys" "unexpected entitlements or permission usage keys in Info.plist"
    else
        add_result PASS "plist.no-permission-keys" "no entitlements or permission usage keys in Info.plist"
    fi
}

classify_library() {
    local lib="$1"
    case "$lib" in
        /Users/*)
            printf '%s' "developer home path"
            return 0
            ;;
        /private/var/folders/*|/var/folders/*)
            printf '%s' "temporary build path"
            return 0
            ;;
        /tmp/*|/private/tmp/*)
            printf '%s' "temporary path"
            return 0
            ;;
        /opt/homebrew/*|/usr/local/*)
            printf '%s' "homebrew/non-system path"
            return 0
            ;;
        *"/target/release/"*|*"/target/debug/"*)
            printf '%s' "cargo target path"
            return 0
            ;;
        *"/.cargo/"*|*"/.rustup/"*)
            printf '%s' "cargo/rustup path"
            return 0
            ;;
    esac
    if [ -n "$REPO_ROOT" ] && [ "$REPO_ROOT" != "/" ]; then
        case "$lib" in
            "$REPO_ROOT"/*)
                printf '%s' "repository path"
                return 0
                ;;
        esac
    fi
    if [ -n "$TARGET_DIR" ] && [ "$TARGET_DIR" != "/" ]; then
        case "$lib" in
            "$TARGET_DIR"/*)
                printf '%s' "cargo target path"
                return 0
                ;;
        esac
    fi
    if [ -n "$ORIG_HOME" ] && [ "$ORIG_HOME" != "/" ]; then
        case "$lib" in
            "$ORIG_HOME"/*)
                printf '%s' "home path"
                return 0
                ;;
        esac
    fi
    case "$lib" in
        /System/Library/*|/usr/lib/*|/Library/Apple/*|@rpath/*|@executable_path/*|@loader_path/*)
            return 0
            ;;
        *)
            printf '%s' "non-system library path"
            return 0
            ;;
    esac
}

check_binary() {
    local bin="$app/Contents/MacOS/sigilnest"
    local desc=""
    local arch_tokens=""
    local arch_count=0
    local actual_arch=""
    local arch_source=""
    local lipo_output=""
    local arch_reported=0
    local otool_output=""
    local libs=""
    local lib=""
    local reason=""
    local bad=""
    local lib_count=0

    if ! is_real_file "$bin"; then
        add_result SKIP "binary.file" "bundled executable unavailable"
        add_result SKIP "binary.arch" "bundled executable unavailable"
        add_result SKIP "binary.otool-libraries" "bundled executable unavailable"
        return 0
    fi

    BINARY_FILE_DESC=""
    if require_tool file "binary.file"; then
        desc="$(file -b "$bin" 2>/dev/null || true)"
        BINARY_FILE_DESC="$desc"
        case "$desc" in
            *Mach-O*)
                add_result PASS "binary.file" "file reports a Mach-O executable"
                ;;
            *)
                add_result FAIL "binary.file" "file did not report a Mach-O executable (got: ${desc:-no output})"
                ;;
        esac
    fi

    if command -v lipo >/dev/null 2>&1; then
        if lipo_output="$(lipo -archs "$bin" 2>/dev/null)"; then
            arch_tokens="$(extract_arch_tokens "$lipo_output")"
            arch_source="lipo -archs"
        else
            add_result FAIL "binary.arch" "lipo -archs failed on Contents/MacOS/sigilnest"
            arch_reported=1
        fi
    elif [ "$PLATFORM_IS_MACOS" -eq 1 ]; then
        add_result FAIL "binary.arch.tool" "required tool 'lipo' is unavailable"
        arch_reported=1
    else
        arch_tokens="$(extract_arch_tokens "$BINARY_FILE_DESC")"
        arch_source="file (non-macOS dry run)"
    fi

    if [ "$arch_reported" -eq 0 ] && [ -n "$BINARY_FILE_DESC" ]; then
        case "$BINARY_FILE_DESC" in
            *universal*)
                add_result FAIL "binary.arch" "universal/multi-architecture Mach-O binary is not allowed (expected thin $expected_arch)"
                arch_reported=1
                ;;
        esac
    fi
    if [ "$arch_reported" -eq 0 ]; then
        arch_count="$(printf '%s\n' "$arch_tokens" | awk 'NF { n++ } END { print n + 0 }')"
        if [ "$arch_count" -ne 1 ]; then
            detected="$(printf '%s' "$arch_tokens" | tr '\n' ' ' | LC_ALL=C sed -E -e 's/[[:space:]]*$//')"
            add_result FAIL "binary.arch" "expected a single thin $expected_arch architecture (detected: ${detected:-none})"
        else
            actual_arch="$(printf '%s\n' "$arch_tokens" | awk 'NF { print; exit }')"
            if [ "$actual_arch" != "$expected_arch" ]; then
                add_result FAIL "binary.arch" "architecture mismatch: expected $expected_arch, found $actual_arch"
            else
                add_result PASS "binary.arch" "thin $expected_arch verified via $arch_source"
            fi
        fi
    fi

    if require_tool otool "binary.otool-libraries"; then
        if ! otool_output="$(otool -L "$bin" 2>/dev/null)"; then
            add_result FAIL "binary.otool-libraries" "otool -L failed on Contents/MacOS/sigilnest"
        else
            libs="$(printf '%s\n' "$otool_output" | awk '
                /^[[:space:]]/ {
                    line = $0
                    sub(/^[[:space:]]+/, "", line)
                    sub(/[[:space:]]+$/, "", line)
                    sub(/ \(compatibility version.*$/, "", line)
                    if (line != "") print line
                }
            ')"
            if [ -z "$libs" ]; then
                add_result FAIL "binary.otool-libraries" "otool -L reported no dynamic libraries"
            else
                lib_count=0
                bad=""
                while IFS= read -r lib; do
                    [ -n "$lib" ] || continue
                    lib_count=$((lib_count + 1))
                    reason="$(classify_library "$lib")"
                    if [ -n "$reason" ]; then
                        bad="${bad:+$bad; }$lib ($reason)"
                    fi
                done <<EOF
$libs
EOF
                if [ -n "$bad" ]; then
                    add_result FAIL "binary.otool-libraries" "disallowed dynamic library reference(s): $bad"
                else
                    add_result PASS "binary.otool-libraries" "$lib_count dynamic libraries are system or bundle-relative only"
                fi
            fi
        fi
    fi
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

run_isolated() {
    local out_file="$1"
    local err_file="$2"
    shift 2
    LAST_STATUS=0
    (
        export HOME="$home_dir"
        export TMPDIR="$tmp_dir"
        unset_launcher_env
        cd "$cwd_dir" || exit 125
        "$@"
    ) >"$out_file" 2>"$err_file" || LAST_STATUS=$?
}

check_runtime() {
    local bin="$app/Contents/MacOS/sigilnest"
    local out=""
    local err=""
    local status=0
    local stdout_text=""
    local stderr_text=""
    local expected_raw=""
    local expected_line=""
    local suffix=""
    local combined=""

    if ! is_real_file "$bin" || [ ! -x "$bin" ]; then
        add_result SKIP "runtime.commands" "bundled executable missing or not executable"
        return 0
    fi
    runtime_ran=1

    if [ "$package_version_given" -eq 1 ]; then
        expected_raw="$package_version_arg"
    fi

    # 1. version
    out="$work/runtime-version.out"
    err="$work/runtime-version.err"
    run_isolated "$out" "$err" "$bin" version
    status="$LAST_STATUS"
    stdout_text="$(cat "$out" 2>/dev/null || true)"
    stderr_text="$(cat "$err" 2>/dev/null || true)"
    if [ "$status" -ne 0 ]; then
        add_result FAIL "runtime.version" "exit status $status: $stderr_text"
    elif [ -n "$expected_raw" ]; then
        expected_line="SigilNest $expected_raw"
        if [ "$stdout_text" = "$expected_line" ]; then
            add_result PASS "runtime.version" "version matches package version $expected_raw"
        else
            add_result FAIL "runtime.version" "expected '$expected_line', got '$stdout_text'"
        fi
    else
        case "$stdout_text" in
            SigilNest\ *)
                suffix="${stdout_text#SigilNest }"
                if [ -n "$suffix" ]; then
                    add_result PASS "runtime.version" "reported: $stdout_text"
                else
                    add_result FAIL "runtime.version" "version output is empty"
                fi
                ;;
            *)
                add_result FAIL "runtime.version" "unexpected version output: '$stdout_text' (stderr: $stderr_text)"
                ;;
        esac
    fi

    # 2. --help
    out="$work/runtime-help.out"
    err="$work/runtime-help.err"
    run_isolated "$out" "$err" "$bin" --help
    status="$LAST_STATUS"
    if [ "$status" -ne 0 ]; then
        stderr_text="$(cat "$err" 2>/dev/null || true)"
        add_result FAIL "runtime.help" "exit status $status: $stderr_text"
    elif grep -Fq -e 'Usage: sigilnest' "$out" 2>/dev/null; then
        add_result PASS "runtime.help" "help output contains Usage: sigilnest"
    else
        add_result FAIL "runtime.help" "help output did not contain 'Usage: sigilnest'"
    fi

    # 3. self-test
    out="$work/runtime-selftest.out"
    err="$work/runtime-selftest.err"
    run_isolated "$out" "$err" "$bin" --data-dir "$data_dir" self-test
    status="$LAST_STATUS"
    if [ "$status" -ne 0 ]; then
        stderr_text="$(cat "$err" 2>/dev/null || true)"
        add_result FAIL "runtime.self-test" "exit status $status: $stderr_text"
    elif grep -Fq -e 'checks passed' "$out" 2>/dev/null; then
        add_result PASS "runtime.self-test" "self-test reported checks passed"
    else
        add_result FAIL "runtime.self-test" "self-test output did not contain 'checks passed'"
    fi

    # 4. accounts status in the same isolated environment/data dir.
    out="$work/runtime-accounts-status.out"
    err="$work/runtime-accounts-status.err"
    run_isolated "$out" "$err" "$bin" --data-dir "$data_dir" accounts status
    status="$LAST_STATUS"
    if [ "$status" -eq 0 ]; then
        add_result PASS "runtime.accounts-status-exit" "accounts status exited 0"
    else
        add_result FAIL "runtime.accounts-status-exit" "accounts status exited $status"
    fi
    if grep -Fxq -e "Microsoft application ID: $BUNDLED_CLIENT_ID" "$out" 2>/dev/null; then
        add_result PASS "runtime.accounts-status-id" "exact bundled Microsoft application ID line present"
    else
        add_result FAIL "runtime.accounts-status-id" "missing exact 'Microsoft application ID: $BUNDLED_CLIENT_ID' line"
    fi
    if grep -Fxq -e 'Microsoft application ID source: bundled' "$out" 2>/dev/null; then
        add_result PASS "runtime.accounts-status-source" "exact bundled application ID source line present"
    else
        add_result FAIL "runtime.accounts-status-source" "missing exact 'Microsoft application ID source: bundled' line"
    fi
    combined="$(cat "$out" "$err" 2>/dev/null || true)"
    if printf '%s\n' "$combined" | LC_ALL=C tr '[:upper:]' '[:lower:]' | grep -Eq -e 'refresh_token|access_token|authorization:'; then
        add_result FAIL "runtime.accounts-status-no-secrets" "sensitive token or authorization marker present in accounts status output"
    else
        add_result PASS "runtime.accounts-status-no-secrets" "no sensitive token or authorization markers in accounts status output"
    fi
}

check_bundle_mutable_state() {
    local hits=""
    if ! is_real_dir "$app"; then
        add_result SKIP "bundle.no-mutable-state" "bundle directory unavailable"
        return 0
    fi
    hits="$(find "$app" \( \
        -iname 'config.toml' -o -iname 'accounts.json' -o -iname 'instances' \
        -o -iname 'java' -o -iname 'versions' -o -iname 'libraries' \
        -o -iname 'assets' -o -iname 'portable.marker' \
        \) -print 2>/dev/null | LC_ALL=C sort || true)"
    if [ -n "$hits" ]; then
        add_result FAIL "bundle.no-mutable-state" "mutable launcher state inside bundle: $(printf '%s' "$hits" | tr '\n' ' ')"
    else
        add_result PASS "bundle.no-mutable-state" "no config/accounts/instances/java/versions/libraries/assets state inside bundle"
    fi
}

check_tree_unchanged() {
    local after=""

    if ! is_real_dir "$app"; then
        add_result SKIP "bundle.unchanged" "bundle directory unavailable"
        return 0
    fi
    if [ "$tree_before_ok" -eq 0 ]; then
        add_result FAIL "bundle.tree-hash" "could not compute bundle tree hash before runtime commands"
        return 0
    fi
    if ! after="$(compute_tree_hash "$work/tree-after.listing")"; then
        add_result FAIL "bundle.tree-hash" "could not compute bundle tree hash after runtime commands"
        return 0
    fi
    if [ "$tree_before_hash" != "$after" ]; then
        add_result FAIL "bundle.unchanged" "bundle tree changed during runtime commands (before=$tree_before_hash after=$after)"
    elif [ "$runtime_ran" -ne 1 ]; then
        add_result SKIP "bundle.unchanged" "runtime commands were not executed"
    else
        add_result PASS "bundle.unchanged" "bundle tree hash unchanged after runtime commands ($after)"
    fi
}

check_bundle_layout
check_bundle_hygiene
check_executable
check_icon
check_plist
check_binary

if is_real_dir "$app"; then
    if tree_before_hash="$(compute_tree_hash "$work/tree-before.listing")"; then
        tree_before_ok=1
    fi
fi

check_runtime
check_bundle_mutable_state
check_tree_unchanged

if ! emit_summary_and_report; then
    printf 'error: failed to write report\n' >&2
    report_failed=1
fi
if [ "$failed" -ne 0 ] || [ "$report_failed" -ne 0 ]; then
    exit 1
fi
exit 0
