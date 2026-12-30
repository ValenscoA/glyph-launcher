#!/usr/bin/env bash
# SigilNest macOS Keychain / authentication verification. GPL-3.0-only.
#
# Usage:
#   scripts/macos/test-keychain.sh --binary <sigilnest> [--report <path>]
#   scripts/macos/test-keychain.sh --app <SigilNest.app> [--report <path>]
#
# Creates a disposable Keychain exclusively for this test
# ($WORK/sigilnest-ci.keychain-db) with a random password, temporarily makes it
# the user default and sole search-list keychain, and restores the saved user
# default Keychain and search list (then deletes the disposable Keychain and
# removes $WORK) from an EXIT trap. All runtime state is isolated under a
# temporary HOME/TMPDIR/data/cwd; the real user HOME/Library/Keychain and all
# production keyring services are never used for credential operations.
#
# Checks performed:
#   * Native credential roundtrip through the packaged release binary using a
#     synthetic Rune script in $WORK/rune/main.rn invoked with the explicit
#     developer override `--rune-dir "$WORK/rune" --data-dir "$WORK/data"`.
#     The override is used so the test can call `sigilnest::keyring` directly
#     with a unique disposable service name `sigilnest-ci-<nonce>` without
#     adding test-only CLI surface to the release launcher. The script calls
#     `available()`, `set_secret`/`get_secret` for two synthetic accounts
#     (including an update), leaves them for the shell to confirm presence and
#     value in the disposable Keychain, then deletes them and verifies absence.
#     Synthetic secrets are never printed or placed in the report.
#   * `accounts status` reports the exact bundled public application ID and
#     source `bundled`, with no secret-like fields.
#   * Offline accounts work with the isolated data directory without keyring
#     use: add-offline, list, select, rename, remove; no `sigilnest` or legacy
#     `glyph-launcher` service entries are created in the disposable Keychain.
#
# Emits [PASS]/[FAIL]/[SKIP] lines followed by
# `SUMMARY: PASS=<n> FAIL=<n> SKIP=<n>`, atomically writes --report when
# requested (paths redacted, no secrets), and exits non-zero on any FAIL.
# Requires macOS; exits non-zero if `security` is unavailable or any Keychain
# setup/restore/delete step fails. Compatible with macOS /bin/bash 3.2.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/macos/lib/common.sh
. "$script_dir/lib/common.sh"

ORIG_HOME="${HOME:-}"
ORIG_TMPDIR="${TMPDIR:-}"
BUNDLED_CLIENT_ID="5754860b-7eec-470b-9c2f-87a49f5e1160"

usage() {
    cat <<'EOF'
Usage: test-keychain.sh --binary <sigilnest> [--report <path>]
       test-keychain.sh --app <SigilNest.app> [--report <path>]

Options:
  --binary <path>         SigilNest executable to test (release build)
  --app <SigilNest.app>   Packaged app bundle; uses Contents/MacOS/sigilnest
                          (takes precedence over --binary when provided)
  --report <path>         Atomically write the sanitized [PASS]/[FAIL]/[SKIP]
                          report to <path>
  -h, --help              Show this help

Requires macOS and the `security` tool. Creates a disposable temporary
Keychain with synthetic values only, saves/restores the user default Keychain
and search list, deletes the temporary Keychain, and removes all temporary
files. Never touches production keyring services or real credentials.
Exits non-zero on any FAIL (including unavailable `security`).
EOF
}

binary=""
app=""
report=""

while [ "$#" -gt 0 ]; do
    case "$1" in
        --binary)
            [ "$#" -ge 2 ] || macos_die "--binary requires a path"
            binary="$2"
            shift 2
            ;;
        --binary=*)
            binary="${1#*=}"
            shift
            ;;
        --app)
            [ "$#" -ge 2 ] || macos_die "--app requires a path"
            app="$2"
            shift 2
            ;;
        --app=*)
            app="${1#*=}"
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
            macos_die "unknown argument '$1' (use --help)"
            ;;
    esac
done

if [ -z "$app" ] && [ -z "$binary" ]; then
    macos_die "--binary <sigilnest> or --app <SigilNest.app> is required"
fi
if [ -n "$report" ] && [ -d "$report" ]; then
    macos_die "--report path is a directory"
fi

macos_require_macos

# --app takes precedence when both are supplied.
if [ -n "$app" ]; then
    while [ "${app%/}" != "$app" ] && [ "$app" != "/" ]; do
        app="${app%/}"
    done
    [ -d "$app" ] || macos_die "SigilNest.app directory not found: $(basename "$app")"
    binary="$app/Contents/MacOS/sigilnest"
fi
[ -n "$binary" ] || macos_die "--binary <sigilnest> or --app <SigilNest.app> is required"
binary_dir="$(cd "$(dirname "$binary")" 2>/dev/null && pwd)" || macos_die "SigilNest binary directory not found: $(basename "$binary")"
binary_abs="$binary_dir/$(basename "$binary")"
if [ ! -f "$binary_abs" ] || [ ! -x "$binary_abs" ]; then
    macos_die "SigilNest binary not found or not executable: $(basename "$binary")"
fi

umask 077

work=""
work_real=""
home_dir=""
tmp_dir=""
data_dir=""
cwd_dir=""
rune_dir=""
logs_dir=""
keychain=""
results_file=""
LAST_STATUS=0
RUNE_PASS_COUNT=0
RUNE_FAIL_COUNT=0
passed=0
failed=0
skipped=0
report_written=0
report_failed=0

# Keychain state saved for EXIT-trap restoration.
saved_default=""
saved_search_paths=()
saved_search_count=0
keychain_created=0
keychain_cleaned=0
default_modified=0
search_modified=0
keychain_password=""
service=""
account_a="synthetic-account-a"
account_b="synthetic-account-b"
secret_a=""
secret_b=""
secret_a_updated=""

# Synthetic secrets are generated at runtime and never written to the report.
random_hex() {
    local bytes="$1" value=""
    value="$(LC_ALL=C od -An -N "$bytes" -tx1 /dev/urandom 2>/dev/null | tr -d ' \n')" || value=""
    printf '%s' "$value"
}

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
    if [ -n "$ORIG_HOME" ] && [ "$ORIG_HOME" != "/" ]; then
        text="${text//$ORIG_HOME/<HOME>}"
    fi
    if [ -n "$ORIG_TMPDIR" ] && [ "$ORIG_TMPDIR" != "/" ] && [ "$ORIG_TMPDIR" != "." ]; then
        text="${text//$ORIG_TMPDIR/<TMPDIR>}"
    fi
    text="$(printf '%s' "$text" | LC_ALL=C tr '\r\n\t' '   ' | LC_ALL=C tr -cd '\040-\176' | LC_ALL=C sed -E \
        -e 's#/Users/[^/[:space:]]+#/Users/<redacted>#g' \
        -e 's#/home/[^/[:space:]]+#/home/<redacted>#g')"
    printf '%s' "${text:0:400}"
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
    local parent=""
    local base=""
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
    parent="$(dirname "$report")"
    base="$(basename "$report")"
    if [ -n "$parent" ] && [ "$parent" != "." ] && [ ! -d "$parent" ]; then
        if ! mkdir -p "$parent"; then
            return 1
        fi
    fi
    if ! tmp_report="$(mktemp "$parent/.$base.tmp.XXXXXX" 2>/dev/null)"; then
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

# Run `security` with the original user HOME so isolated HOME test state never
# affects Keychain preference lookup. Never log the keychain password.
security_cmd() {
    if [ -n "$ORIG_HOME" ]; then
        HOME="$ORIG_HOME" security "$@"
    else
        security "$@"
    fi
}

strip_security_line() {
    printf '%s' "$1" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e 's/^"//' -e 's/"$//'
}

canonical_path() {
    local path="$1" dir="" base=""
    dir="$(dirname "$path")"
    base="$(basename "$path")"
    if [ -d "$dir" ]; then
        printf '%s/%s' "$(cd "$dir" && pwd -P)" "$base"
    else
        printf '%s' "$path"
    fi
}

record_keychain_result() {
    if [ -n "$results_file" ] && [ -f "$results_file" ]; then
        add_result "$@"
    fi
}

# Restore the saved default Keychain and search list, then delete the
# disposable Keychain. Idempotent; safe to call from the EXIT trap or normal
# completion. Returns non-zero if any restore/delete step failed.
cleanup_keychain() {
    local rc=0
    local step_status=0
    if [ "$keychain_cleaned" -eq 1 ]; then
        return 0
    fi
    keychain_cleaned=1
    if [ "$default_modified" -eq 1 ]; then
        if [ -z "$saved_default" ]; then
            record_keychain_result FAIL "keychain.restore-default" "saved default Keychain path is unavailable"
            rc=1
        else
            step_status=0
            security_cmd default-keychain -d user -s "$saved_default" \
                >"$logs_dir/restore-default.out" 2>"$logs_dir/restore-default.err" || step_status=$?
            if [ "$step_status" -eq 0 ]; then
                record_keychain_result PASS "keychain.restore-default" "restored the saved user default Keychain"
            else
                record_keychain_result FAIL "keychain.restore-default" "security default-keychain restore failed (exit $step_status)"
                rc=1
            fi
        fi
        default_modified=0
    fi
    if [ "$search_modified" -eq 1 ]; then
        if [ "$saved_search_count" -le 0 ] || [ "${#saved_search_paths[@]}" -le 0 ]; then
            record_keychain_result FAIL "keychain.restore-search-list" "saved Keychain search list is empty"
            rc=1
        else
            step_status=0
            security_cmd list-keychains -d user -s "${saved_search_paths[@]}" \
                >"$logs_dir/restore-search.out" 2>"$logs_dir/restore-search.err" || step_status=$?
            if [ "$step_status" -eq 0 ]; then
                record_keychain_result PASS "keychain.restore-search-list" "restored the saved user Keychain search list"
            else
                record_keychain_result FAIL "keychain.restore-search-list" "security list-keychains restore failed (exit $step_status)"
                rc=1
            fi
        fi
        search_modified=0
    fi
    if [ "$keychain_created" -eq 1 ]; then
        step_status=0
        security_cmd delete-keychain "$keychain" \
            >"$logs_dir/delete-keychain.out" 2>"$logs_dir/delete-keychain.err" || step_status=$?
        if [ "$step_status" -eq 0 ] && [ ! -e "$keychain" ]; then
            record_keychain_result PASS "keychain.delete" "deleted the disposable Keychain"
        elif [ "$step_status" -eq 0 ]; then
            record_keychain_result FAIL "keychain.delete" "security delete-keychain succeeded but the disposable Keychain file remains"
            rc=1
        else
            record_keychain_result FAIL "keychain.delete" "security delete-keychain failed (exit $step_status)"
            rc=1
        fi
        keychain_created=0
    fi
    keychain_password=""
    return "$rc"
}

cleanup() {
    local status=$?
    local cleanup_status=0
    local local_report_failed=0
    trap - EXIT
    if [ "$keychain_cleaned" -eq 0 ]; then
        if ! cleanup_keychain; then
            cleanup_status=1
        fi
    fi
    if [ "$report_written" -eq 0 ] && [ -n "$results_file" ] && [ -f "$results_file" ]; then
        if [ "$status" -ne 0 ] && [ "$failed" -eq 0 ]; then
            add_result FAIL "test-keychain" "unexpected failure (exit status $status)"
        fi
        if ! emit_summary_and_report; then
            printf 'error: failed to write report\n' >&2
            local_report_failed=1
        fi
    fi
    if [ -n "$work" ] && [ -d "$work" ]; then
        rm -rf "$work" 2>/dev/null || true
    fi
    if [ "$status" -eq 0 ]; then
        if [ "$failed" -ne 0 ] || [ "$report_failed" -ne 0 ] || [ "$local_report_failed" -ne 0 ] || [ "$cleanup_status" -ne 0 ]; then
            status=1
        fi
    fi
    exit "$status"
}
trap cleanup EXIT

work="$(macos_mktemp_dir sigilnest-keychain)"
work_real="$(cd "$work" && pwd -P)"
home_dir="$work/home"
tmp_dir="$work/tmp"
data_dir="$work/data"
cwd_dir="$work/cwd"
rune_dir="$work/rune"
logs_dir="$work/logs"
keychain="$work/sigilnest-ci.keychain-db"
results_file="$work/results.txt"
mkdir -p "$home_dir" "$tmp_dir" "$data_dir" "$cwd_dir" "$rune_dir" "$logs_dir"
: > "$results_file"

# Run the packaged binary completely isolated: clean SIGILNEST_*/GLYPH_*
# overrides, isolated HOME/TMPDIR/cwd, and the release binary's native OS
# keyring (test backend directories are unset).
run_binary() {
    local log_file="$1"
    shift
    local status=0
    local var_name=""
    (
        for var_name in $(env | LC_ALL=C sed -n 's/^\(SIGILNEST_[A-Za-z0-9_]*\|GLYPH_[A-Za-z0-9_]*\)=.*/\1/p'); do
            unset "$var_name" 2>/dev/null || true
        done
        cd "$cwd_dir" || exit 125
        env HOME="$home_dir" TMPDIR="$tmp_dir" "$binary_abs" "$@"
    ) >"$log_file" 2>&1 || status=$?
    LAST_STATUS=$status
    return 0
}

# Native keyring phases need the user's real HOME: macOS resolves the active
# default keychain from the user's preferences/search list, and a synthetic
# HOME has no default keychain (errSecNoDefaultKeychain). Launcher state stays
# isolated via --data-dir/--rune-dir, and the script has already made the
# disposable CI Keychain the sole default/search-list entry, so only that
# disposable Keychain is touched.
run_binary_keychain_home() {
    local log_file="$1"
    shift
    local status=0
    local var_name=""
    local keychain_home="$ORIG_HOME"
    if [ -z "$keychain_home" ]; then
        keychain_home="$home_dir"
    fi
    (
        for var_name in $(env | LC_ALL=C sed -n 's/^\(SIGILNEST_[A-Za-z0-9_]*\|GLYPH_[A-Za-z0-9_]*\)=.*/\1/p'); do
            unset "$var_name" 2>/dev/null || true
        done
        cd "$cwd_dir" || exit 125
        env HOME="$keychain_home" TMPDIR="$tmp_dir" "$binary_abs" "$@"
    ) >"$log_file" 2>&1 || status=$?
    LAST_STATUS=$status
    return 0
}

output_excerpt() {
    local log_file="$1"
    tail -n 4 "$log_file" 2>/dev/null | tr '\r\n' '  ' | cut -c1-300 || true
}

import_rune_results() {
    local log_file="$1"
    local line=""
    local rest=""
    local name=""
    local detail=""
    local pass_count=0
    local fail_count=0
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
            \[PASS\]\ *)
                rest="$(printf '%s' "$line" | cut -c8-)"
                case "$rest" in
                    *": "*) name="${rest%%: *}"; detail="${rest#*: }" ;;
                    *) name="$rest"; detail="" ;;
                esac
                add_result PASS "$name" "$detail"
                pass_count=$((pass_count + 1))
                ;;
            \[FAIL\]\ *)
                rest="$(printf '%s' "$line" | cut -c8-)"
                case "$rest" in
                    *": "*) name="${rest%%: *}"; detail="${rest#*: }" ;;
                    *) name="$rest"; detail="" ;;
                esac
                add_result FAIL "$name" "$detail"
                fail_count=$((fail_count + 1))
                ;;
        esac
    done < "$log_file"
    RUNE_PASS_COUNT=$pass_count
    RUNE_FAIL_COUNT=$fail_count
}

# Verify synthetic secret values were never echoed/logged by the process.
check_no_secret_in_log() {
    local check_name="$1"
    local log_file="$2"
    local leaked=0
    local candidate=""
    for candidate in "$secret_a" "$secret_b" "$secret_a_updated" "$keychain_password"; do
        case "$candidate" in
            '') continue ;;
        esac
        if grep -Fq -e "$candidate" "$log_file" 2>/dev/null; then
            leaked=1
        fi
    done
    if [ "$leaked" -ne 0 ]; then
        add_result FAIL "$check_name" "synthetic secret material appeared in process output"
    else
        add_result PASS "$check_name" "no synthetic secret or keychain password appeared in process output"
    fi
}

# Presence-only check in the disposable Keychain. Do not use `-w`: the value is
# already asserted in Rune, and requesting the secret from the `security` CLI
# (a different application than the creating binary) could trigger a Keychain
# ACL prompt in non-interactive CI.
check_keychain_item() {
    local label="$1"
    local account="$2"
    local found_status=0

    found_status=0
    security_cmd find-generic-password -s "$service" -a "$account" "$keychain" \
        >/dev/null 2>"$logs_dir/find-$label.err" || found_status=$?
    if [ "$found_status" -ne 0 ]; then
        add_result FAIL "keychain.presence-$label" "no generic password item for the synthetic CI service/account in the disposable Keychain"
    else
        add_result PASS "keychain.presence-$label" "generic password item present in the disposable Keychain"
    fi
    return 0
}

check_keychain_item_absent() {
    local label="$1"
    local account="$2"
    local status=0
    security_cmd find-generic-password -s "$service" -a "$account" "$keychain" \
        >/dev/null 2>"$logs_dir/find-absent-$label.err" || status=$?
    if [ "$status" -eq 0 ]; then
        add_result FAIL "keychain.absent-$label" "generic password item remained after delete_secret"
    else
        add_result PASS "keychain.absent-$label" "generic password item absent from the disposable Keychain after delete_secret"
    fi
    return 0
}

# Assert that production/legacy keyring service names have no items in the
# disposable Keychain (only our disposable keychain is inspected).
check_no_production_services() {
    local label="$1"
    local dump_file="$work/dump-keychain.txt"
    local dump_status=0
    local count_sigilnest=0
    local count_glyph=0
    local found=0

    dump_status=0
    security_cmd dump-keychain "$keychain" >"$dump_file" 2>"$logs_dir/dump-$label.err" || dump_status=$?
    if [ "$dump_status" -ne 0 ]; then
        rm -f "$dump_file" 2>/dev/null || true
        add_result FAIL "keychain.production-services-$label" "security dump-keychain failed on the disposable Keychain"
        return 0
    fi
    count_sigilnest="$(grep -c '"svce"="sigilnest"' "$dump_file" 2>/dev/null || true)"
    count_glyph="$(grep -c '"svce"="glyph-launcher"' "$dump_file" 2>/dev/null || true)"
    rm -f "$dump_file" 2>/dev/null || true
    count_sigilnest="${count_sigilnest:-0}"
    count_glyph="${count_glyph:-0}"

    if security_cmd find-generic-password -s "sigilnest" "$keychain" >/dev/null 2>&1; then
        found=1
    fi
    if security_cmd find-generic-password -s "glyph-launcher" "$keychain" >/dev/null 2>&1; then
        found=1
    fi

    if [ "$found" -ne 0 ] || [ "$count_sigilnest" -ne 0 ] || [ "$count_glyph" -ne 0 ]; then
        add_result FAIL "keychain.production-services-$label" "unexpected production/legacy service item present (svce=sigilnest: $count_sigilnest, svce=glyph-launcher: $count_glyph)"
    else
        add_result PASS "keychain.production-services-$label" "no sigilnest or glyph-launcher service items in the disposable Keychain (dump matches: 0/0)"
    fi
    return 0
}

file_mode() {
    local file="$1"
    local mode=""
    if mode="$(stat -f '%Lp' "$file" 2>/dev/null)"; then
        printf '%s' "$mode"
        return 0
    fi
    stat -c '%a' "$file" 2>/dev/null
}

# 1. Ensure the runner provides `security`; never silently skip.
if ! command -v security >/dev/null 2>&1; then
    add_result FAIL "security.tool" "'security' command is unavailable; cannot create or verify an isolated Keychain"
    exit 1
fi
add_result PASS "security.tool" "security command is available"

# 2. Save the current user default Keychain and search list before any change.
saved_default_status=0
saved_default_raw="$(security_cmd default-keychain -d user 2>"$logs_dir/security-default.err")" || saved_default_status=$?
if [ "$saved_default_status" -ne 0 ]; then
    add_result FAIL "security.default-keychain.save" "could not read the current user default Keychain (exit $saved_default_status)"
    exit 1
fi
saved_default="$(printf '%s\n' "$saved_default_raw" | sed -n '1p' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e 's/^"//' -e 's/"$//')"
if [ -z "$saved_default" ]; then
    add_result FAIL "security.default-keychain.save" "current user default Keychain is empty; refusing to modify Keychain settings"
    exit 1
fi
add_result PASS "security.default-keychain.save" "saved the current user default Keychain path"

saved_search_status=0
saved_search_raw="$(security_cmd list-keychains -d user 2>"$logs_dir/security-list.err")" || saved_search_status=$?
if [ "$saved_search_status" -ne 0 ]; then
    add_result FAIL "security.search-list.save" "could not read the current user Keychain search list (exit $saved_search_status)"
    exit 1
fi
printf '%s\n' "$saved_search_raw" > "$work/saved-search-list.raw"
saved_search_count=0
saved_line=""
while IFS= read -r saved_line || [ -n "$saved_line" ]; do
    saved_line="$(strip_security_line "$saved_line")"
    if [ -n "$saved_line" ]; then
        saved_search_paths+=("$saved_line")
        saved_search_count=$((saved_search_count + 1))
    fi
done < "$work/saved-search-list.raw"
if [ "$saved_search_count" -le 0 ]; then
    add_result FAIL "security.search-list.save" "current user Keychain search list is empty; refusing to modify Keychain settings"
    exit 1
fi
add_result PASS "security.search-list.save" "saved the current user Keychain search list ($saved_search_count entries)"

# 3. Create, unlock, and configure the disposable Keychain.
keychain_password="$(random_hex 24)"
if [ "${#keychain_password}" -lt 32 ]; then
    add_result FAIL "keychain.password" "could not generate random keychain password material"
    exit 1
fi
case "$keychain_password" in
    *[!0-9a-f]*) add_result FAIL "keychain.password" "random keychain password format is invalid"; exit 1 ;;
esac

create_status=0
security_cmd create-keychain -p "$keychain_password" "$keychain" \
    >"$logs_dir/create-keychain.out" 2>"$logs_dir/create-keychain.err" || create_status=$?
if [ "$create_status" -ne 0 ]; then
    add_result FAIL "keychain.create" "security create-keychain failed (exit $create_status)"
    exit 1
fi
keychain_created=1
add_result PASS "keychain.create" "created disposable Keychain sigilnest-ci.keychain-db in the work directory"

unlock_status=0
security_cmd unlock-keychain -p "$keychain_password" "$keychain" \
    >"$logs_dir/unlock-keychain.out" 2>"$logs_dir/unlock-keychain.err" || unlock_status=$?
if [ "$unlock_status" -ne 0 ]; then
    add_result FAIL "keychain.unlock" "security unlock-keychain failed (exit $unlock_status)"
    exit 1
fi
add_result PASS "keychain.unlock" "unlocked the disposable Keychain"

settings_status=0
security_cmd set-keychain-settings -lut 3600 "$keychain" \
    >"$logs_dir/settings-keychain.out" 2>"$logs_dir/settings-keychain.err" || settings_status=$?
if [ "$settings_status" -ne 0 ]; then
    add_result FAIL "keychain.settings" "security set-keychain-settings -lut 3600 failed (exit $settings_status)"
    exit 1
fi
add_result PASS "keychain.settings" "configured disposable Keychain timeout/sleep settings (-lut 3600)"

# 4. Make the disposable Keychain the user default and sole search-list entry.
default_modified=1
set_default_status=0
security_cmd default-keychain -d user -s "$keychain" \
    >"$logs_dir/set-default.out" 2>"$logs_dir/set-default.err" || set_default_status=$?
if [ "$set_default_status" -ne 0 ]; then
    add_result FAIL "keychain.set-default" "security default-keychain -s failed (exit $set_default_status)"
    exit 1
fi
search_modified=1
set_search_status=0
security_cmd list-keychains -d user -s "$keychain" \
    >"$logs_dir/set-search.out" 2>"$logs_dir/set-search.err" || set_search_status=$?
if [ "$set_search_status" -ne 0 ]; then
    add_result FAIL "keychain.set-search-list" "security list-keychains -s failed (exit $set_search_status)"
    exit 1
fi

# Confirm the disposable Keychain is actually the active default and the only
# search-list entry before running any binary operation.
keychain_canonical="$(canonical_path "$keychain")"
active_default_status=0
active_default_raw="$(security_cmd default-keychain -d user 2>"$logs_dir/check-default.err")" || active_default_status=$?
active_default="$(printf '%s\n' "$active_default_raw" | sed -n '1p' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e 's/^"//' -e 's/"$//')"
active_search_status=0
active_search_raw="$(security_cmd list-keychains -d user 2>"$logs_dir/check-search.err")" || active_search_status=$?
active_search_count=0
active_search_ok=1
active_line=""
if [ "$active_search_status" -eq 0 ]; then
    while IFS= read -r active_line || [ -n "$active_line" ]; do
        active_line="$(strip_security_line "$active_line")"
        if [ -n "$active_line" ]; then
            active_search_count=$((active_search_count + 1))
            if [ "$(canonical_path "$active_line")" != "$keychain_canonical" ]; then
                active_search_ok=0
            fi
        fi
    done <<EOF
$active_search_raw
EOF
fi
if [ "$active_default_status" -ne 0 ] || [ "$(canonical_path "$active_default")" != "$keychain_canonical" ] || [ "$active_search_status" -ne 0 ] || [ "$active_search_count" -ne 1 ] || [ "$active_search_ok" -ne 1 ]; then
    add_result FAIL "keychain.isolation" "disposable Keychain is not the sole active default/search-list Keychain; refusing to run binary keyring operations"
    exit 1
fi
add_result PASS "keychain.isolation" "disposable Keychain is the active user default and sole search-list entry"

# 5. Build the synthetic Rune script. It uses only unique CI service/account
# names and synthetic values; it never prints secrets.
nonce="$(random_hex 8)"
if [ "${#nonce}" -lt 16 ]; then
    add_result FAIL "keyring.rune-script" "could not generate a unique CI service nonce"
    exit 1
fi
service="sigilnest-ci-$nonce"
secret_a="synthetic-keyring-a-$(random_hex 16)"
secret_b="synthetic-keyring-b-$(random_hex 16)"
secret_a_updated="synthetic-keyring-a2-$(random_hex 16)"

cat > "$rune_dir/main.rn" <<EOF
use sigilnest::keyring;

pub async fn main(args, data_dir, launcher_version, launcher_name, mc_os, mc_arch, os_version) {
    let phase = "write";
    let index = 0;
    while index < args.len() {
        let arg = args[index];
        if arg == "write" {
            phase = "write";
        } else if arg == "delete" {
            phase = "delete";
        }
        index += 1;
    }

    match keyring::available() {
        Ok(_) => {
            println!("[PASS] keyring-test.available: native OS keyring backend is available");
        }
        Err(error) => {
            println!("[FAIL] keyring-test.available: {}", error);
            return 1;
        }
    }

    let service = "$service";
    let account_a = "$account_a";
    let account_b = "$account_b";
    let secret_a = "$secret_a";
    let secret_b = "$secret_b";
    let secret_a_updated = "$secret_a_updated";
    let failures = 0;

    if phase == "delete" {
        let delete_failures = 0;
        match keyring::delete_secret(service.clone(), account_a.clone()) {
            Ok(deleted) => {
                if deleted == false {
                    println!("[FAIL] keyring-test.delete-secrets: synthetic account A was already absent");
                    delete_failures += 1;
                }
            }
            Err(error) => {
                println!("[FAIL] keyring-test.delete-secrets: account A delete failed: {}", error);
                delete_failures += 1;
            }
        }
        match keyring::delete_secret(service.clone(), account_b.clone()) {
            Ok(deleted) => {
                if deleted == false {
                    println!("[FAIL] keyring-test.delete-secrets: synthetic account B was already absent");
                    delete_failures += 1;
                }
            }
            Err(error) => {
                println!("[FAIL] keyring-test.delete-secrets: account B delete failed: {}", error);
                delete_failures += 1;
            }
        }
        if delete_failures == 0 {
            println!("[PASS] keyring-test.delete-secrets: deleted both synthetic account items");
        } else {
            failures += delete_failures;
        }

        let after_failures = 0;
        match keyring::get_secret(service.clone(), account_a.clone()) {
            Ok(None) => {}
            Ok(Some(_)) => {
                println!("[FAIL] keyring-test.get-after-delete: account A is still present after delete");
                after_failures += 1;
            }
            Err(error) => {
                println!("[FAIL] keyring-test.get-after-delete: account A read failed after delete: {}", error);
                after_failures += 1;
            }
        }
        match keyring::get_secret(service.clone(), account_b.clone()) {
            Ok(None) => {}
            Ok(Some(_)) => {
                println!("[FAIL] keyring-test.get-after-delete: account B is still present after delete");
                after_failures += 1;
            }
            Err(error) => {
                println!("[FAIL] keyring-test.get-after-delete: account B read failed after delete: {}", error);
                after_failures += 1;
            }
        }
        if after_failures == 0 {
            println!("[PASS] keyring-test.get-after-delete: get_secret returns None for both accounts after delete");
        } else {
            failures += after_failures;
        }

        let idempotent_failures = 0;
        match keyring::delete_secret(service.clone(), account_a.clone()) {
            Ok(deleted) => {
                if deleted == true {
                    println!("[FAIL] keyring-test.delete-idempotent: account A reported a second deletion");
                    idempotent_failures += 1;
                }
            }
            Err(error) => {
                println!("[FAIL] keyring-test.delete-idempotent: account A second delete failed: {}", error);
                idempotent_failures += 1;
            }
        }
        match keyring::delete_secret(service.clone(), account_b.clone()) {
            Ok(deleted) => {
                if deleted == true {
                    println!("[FAIL] keyring-test.delete-idempotent: account B reported a second deletion");
                    idempotent_failures += 1;
                }
            }
            Err(error) => {
                println!("[FAIL] keyring-test.delete-idempotent: account B second delete failed: {}", error);
                idempotent_failures += 1;
            }
        }
        if idempotent_failures == 0 {
            println!("[PASS] keyring-test.delete-idempotent: repeated delete_secret returns false for both accounts");
        } else {
            failures += idempotent_failures;
        }
    } else {
        let pre_failures = 0;
        match keyring::get_secret(service.clone(), account_a.clone()) {
            Ok(None) => {}
            Ok(Some(_)) => {
                println!("[FAIL] keyring-test.pre-state: synthetic account A already existed before set");
                pre_failures += 1;
            }
            Err(error) => {
                println!("[FAIL] keyring-test.pre-state: account A read failed before set: {}", error);
                pre_failures += 1;
            }
        }
        match keyring::get_secret(service.clone(), account_b.clone()) {
            Ok(None) => {}
            Ok(Some(_)) => {
                println!("[FAIL] keyring-test.pre-state: synthetic account B already existed before set");
                pre_failures += 1;
            }
            Err(error) => {
                println!("[FAIL] keyring-test.pre-state: account B read failed before set: {}", error);
                pre_failures += 1;
            }
        }
        if pre_failures == 0 {
            println!("[PASS] keyring-test.pre-state: both synthetic accounts absent before set");
        } else {
            failures += pre_failures;
        }

        let set_failures = 0;
        match keyring::set_secret(service.clone(), account_a.clone(), secret_a.clone()) {
            Ok(_) => {}
            Err(error) => {
                println!("[FAIL] keyring-test.set-secrets: account A write failed: {}", error);
                set_failures += 1;
            }
        }
        match keyring::set_secret(service.clone(), account_b.clone(), secret_b.clone()) {
            Ok(_) => {}
            Err(error) => {
                println!("[FAIL] keyring-test.set-secrets: account B write failed: {}", error);
                set_failures += 1;
            }
        }
        if set_failures == 0 {
            println!("[PASS] keyring-test.set-secrets: wrote two synthetic accounts to the OS keyring");
        } else {
            failures += set_failures;
        }

        let roundtrip_failures = 0;
        match keyring::get_secret(service.clone(), account_a.clone()) {
            Ok(Some(value)) => {
                if value != secret_a {
                    println!("[FAIL] keyring-test.get-roundtrip: account A value did not match");
                    roundtrip_failures += 1;
                }
            }
            Ok(None) => {
                println!("[FAIL] keyring-test.get-roundtrip: account A missing after set");
                roundtrip_failures += 1;
            }
            Err(error) => {
                println!("[FAIL] keyring-test.get-roundtrip: account A read failed: {}", error);
                roundtrip_failures += 1;
            }
        }
        match keyring::get_secret(service.clone(), account_b.clone()) {
            Ok(Some(value)) => {
                if value != secret_b {
                    println!("[FAIL] keyring-test.get-roundtrip: account B value did not match");
                    roundtrip_failures += 1;
                }
            }
            Ok(None) => {
                println!("[FAIL] keyring-test.get-roundtrip: account B missing after set");
                roundtrip_failures += 1;
            }
            Err(error) => {
                println!("[FAIL] keyring-test.get-roundtrip: account B read failed: {}", error);
                roundtrip_failures += 1;
            }
        }
        if roundtrip_failures == 0 {
            println!("[PASS] keyring-test.get-roundtrip: both synthetic accounts roundtripped with distinct values");
        } else {
            failures += roundtrip_failures;
        }

        let update_failures = 0;
        match keyring::set_secret(service.clone(), account_a.clone(), secret_a_updated.clone()) {
            Ok(_) => {}
            Err(error) => {
                println!("[FAIL] keyring-test.update-multi-account: account A update failed: {}", error);
                update_failures += 1;
            }
        }
        if update_failures == 0 {
            match keyring::get_secret(service.clone(), account_a.clone()) {
                Ok(Some(value)) => {
                    if value != secret_a_updated {
                        println!("[FAIL] keyring-test.update-multi-account: account A updated value did not match");
                        update_failures += 1;
                    }
                }
                Ok(None) => {
                    println!("[FAIL] keyring-test.update-multi-account: account A missing after update");
                    update_failures += 1;
                }
                Err(error) => {
                    println!("[FAIL] keyring-test.update-multi-account: account A read failed after update: {}", error);
                    update_failures += 1;
                }
            }
        }
        match keyring::get_secret(service.clone(), account_b.clone()) {
            Ok(Some(value)) => {
                if value != secret_b {
                    println!("[FAIL] keyring-test.update-multi-account: account B value changed during account A update");
                    update_failures += 1;
                }
            }
            Ok(None) => {
                println!("[FAIL] keyring-test.update-multi-account: account B missing after account A update");
                update_failures += 1;
            }
            Err(error) => {
                println!("[FAIL] keyring-test.update-multi-account: account B read failed: {}", error);
                update_failures += 1;
            }
        }
        if update_failures == 0 {
            println!("[PASS] keyring-test.update-multi-account: account A update preserved account B");
        } else {
            failures += update_failures;
        }
    }

    if failures > 0 {
        return 1;
    }
    0
}
EOF
chmod 0600 "$rune_dir/main.rn"
add_result PASS "keyring.rune-script" "created synthetic Rune script using disposable service sigilnest-ci-<nonce>"

# 6. Native keyring write phase through the packaged release binary.
run_binary_keychain_home "$logs_dir/keyring-write.log" \
    --rune-dir "$rune_dir" --data-dir "$data_dir" keyring-test write
write_status="$LAST_STATUS"
import_rune_results "$logs_dir/keyring-write.log"
write_pass_count="$RUNE_PASS_COUNT"
write_fail_count="$RUNE_FAIL_COUNT"
if [ "$write_status" -ne 0 ] && [ "$write_fail_count" -eq 0 ]; then
    add_result FAIL "keyring.write" "binary exited with status $write_status without reporting a Rune failure"
elif [ "$write_pass_count" -eq 0 ] && [ "$write_fail_count" -eq 0 ]; then
    add_result FAIL "keyring.write" "binary produced no keyring status lines (exit $write_status)"
elif [ "$write_fail_count" -eq 0 ] && [ "$write_pass_count" -ne 5 ]; then
    add_result FAIL "keyring.write.incomplete" "expected 5 Rune keyring write checks, observed $write_pass_count"
fi
check_no_secret_in_log "keyring.write.no-secret-output" "$logs_dir/keyring-write.log"

# 7. Cross-check the disposable Keychain directly with `security`.
check_keychain_item "account-a" "$account_a"
check_keychain_item "account-b" "$account_b"
check_no_production_services "after-write"

# 8. Native keyring delete phase; verify both items disappear.
run_binary_keychain_home "$logs_dir/keyring-delete.log" \
    --rune-dir "$rune_dir" --data-dir "$data_dir" keyring-test delete
delete_status="$LAST_STATUS"
import_rune_results "$logs_dir/keyring-delete.log"
delete_pass_count="$RUNE_PASS_COUNT"
delete_fail_count="$RUNE_FAIL_COUNT"
if [ "$delete_status" -ne 0 ] && [ "$delete_fail_count" -eq 0 ]; then
    add_result FAIL "keyring.delete" "binary exited with status $delete_status without reporting a Rune failure"
elif [ "$delete_pass_count" -eq 0 ] && [ "$delete_fail_count" -eq 0 ]; then
    add_result FAIL "keyring.delete" "binary produced no keyring status lines (exit $delete_status)"
elif [ "$delete_fail_count" -eq 0 ] && [ "$delete_pass_count" -ne 4 ]; then
    add_result FAIL "keyring.delete.incomplete" "expected 4 Rune keyring delete checks, observed $delete_pass_count"
fi
check_no_secret_in_log "keyring.delete.no-secret-output" "$logs_dir/keyring-delete.log"
check_keychain_item_absent "account-a" "$account_a"
check_keychain_item_absent "account-b" "$account_b"
service_absent_status=0
security_cmd find-generic-password -s "$service" "$keychain" \
    >/dev/null 2>"$logs_dir/find-absent-service.err" || service_absent_status=$?
if [ "$service_absent_status" -eq 0 ]; then
    add_result FAIL "keychain.service-removed" "disposable CI service still has a Keychain item after delete"
else
    add_result PASS "keychain.service-removed" "no generic password items remain for the disposable CI service"
fi
check_no_production_services "after-keyring"

# 9. Packaged binary account status: exact bundled client ID/source, no
# secret-like fields, isolated data directory.
run_binary "$logs_dir/accounts-status.log" --data-dir "$data_dir" accounts status
status_exit="$LAST_STATUS"
expected_id_line="Microsoft application ID: $BUNDLED_CLIENT_ID"
expected_source_line="Microsoft application ID source: bundled"
status_line1="$(sed -n '1p' "$logs_dir/accounts-status.log")"
status_line2="$(sed -n '2p' "$logs_dir/accounts-status.log")"
if [ "$status_exit" -eq 0 ] && [ "$status_line1" = "$expected_id_line" ]; then
    add_result PASS "accounts.status.client-id" "reported the bundled public Microsoft application ID"
else
    add_result FAIL "accounts.status.client-id" "exit=$status_exit first line did not equal the bundled application ID line (output: $(output_excerpt "$logs_dir/accounts-status.log"))"
fi
if [ "$status_exit" -eq 0 ] && [ "$status_line2" = "$expected_source_line" ] && [ "$(grep -c '^Microsoft application ID source:' "$logs_dir/accounts-status.log" || true)" = "1" ]; then
    add_result PASS "accounts.status.source" "reported application ID source 'bundled'"
else
    add_result FAIL "accounts.status.source" "exit=$status_exit source line was not exactly 'Microsoft application ID source: bundled'"
fi
if grep -Eiq '(secret|token|password|passwd|authorization|bearer|refresh_token|access_token)' "$logs_dir/accounts-status.log" 2>/dev/null; then
    add_result FAIL "accounts.status.no-secret-fields" "status output contained secret-like field names"
else
    add_result PASS "accounts.status.no-secret-fields" "status output contains no secret-like field names"
fi
if [ "$status_exit" -eq 0 ] && grep -Fq 'Accounts: 0' "$logs_dir/accounts-status.log" && grep -Fq 'Active account: none' "$logs_dir/accounts-status.log"; then
    add_result PASS "accounts.status.empty-store" "fresh isolated data directory reports zero accounts and no active account"
else
    add_result FAIL "accounts.status.empty-store" "fresh isolated data directory did not report the expected empty account state (exit=$status_exit)"
fi

# 10. Offline accounts must work without keyring access.
accounts_file="$data_dir/accounts.json"
run_binary "$logs_dir/offline-add.log" --data-dir "$data_dir" accounts add-offline KeychainFree
if [ "$LAST_STATUS" -eq 0 ] && grep -Fq 'Added offline account KeychainFree' "$logs_dir/offline-add.log"; then
    add_result PASS "accounts.offline-add" "added synthetic local offline account KeychainFree"
else
    add_result FAIL "accounts.offline-add" "exit=$LAST_STATUS $(output_excerpt "$logs_dir/offline-add.log")"
fi

run_binary "$logs_dir/offline-list.log" --data-dir "$data_dir" accounts list
if [ "$LAST_STATUS" -eq 0 ] && grep -Fq 'KeychainFree' "$logs_dir/offline-list.log" && grep -Fq '[offline]' "$logs_dir/offline-list.log"; then
    add_result PASS "accounts.offline-list" "accounts list includes the local offline account"
else
    add_result FAIL "accounts.offline-list" "exit=$LAST_STATUS $(output_excerpt "$logs_dir/offline-list.log")"
fi

run_binary "$logs_dir/offline-select.log" --data-dir "$data_dir" accounts select KeychainFree
if [ "$LAST_STATUS" -eq 0 ] && grep -Fq 'Active account: KeychainFree' "$logs_dir/offline-select.log"; then
    add_result PASS "accounts.offline-select" "selected the local offline account"
else
    add_result FAIL "accounts.offline-select" "exit=$LAST_STATUS $(output_excerpt "$logs_dir/offline-select.log")"
fi

run_binary "$logs_dir/offline-rename.log" --data-dir "$data_dir" accounts rename KeychainFree KeychainRenamed
if [ "$LAST_STATUS" -eq 0 ] && grep -Fq 'Renamed offline account to KeychainRenamed' "$logs_dir/offline-rename.log"; then
    add_result PASS "accounts.offline-rename" "renamed the local offline account to KeychainRenamed"
else
    add_result FAIL "accounts.offline-rename" "exit=$LAST_STATUS $(output_excerpt "$logs_dir/offline-rename.log")"
fi

run_binary "$logs_dir/offline-list-renamed.log" --data-dir "$data_dir" accounts list
if [ "$LAST_STATUS" -eq 0 ] && grep -Fq 'KeychainRenamed' "$logs_dir/offline-list-renamed.log" && ! grep -Fq 'KeychainFree' "$logs_dir/offline-list-renamed.log"; then
    add_result PASS "accounts.offline-list-renamed" "list reflects the renamed offline account"
else
    add_result FAIL "accounts.offline-list-renamed" "exit=$LAST_STATUS $(output_excerpt "$logs_dir/offline-list-renamed.log")"
fi

run_binary "$logs_dir/offline-remove.log" --data-dir "$data_dir" accounts remove KeychainRenamed
if [ "$LAST_STATUS" -eq 0 ] && grep -Fq 'Removed offline account' "$logs_dir/offline-remove.log"; then
    add_result PASS "accounts.offline-remove" "removed the local offline account"
else
    add_result FAIL "accounts.offline-remove" "exit=$LAST_STATUS $(output_excerpt "$logs_dir/offline-remove.log")"
fi

run_binary "$logs_dir/offline-list-empty.log" --data-dir "$data_dir" accounts list
if [ "$LAST_STATUS" -eq 0 ] && grep -Fq 'No accounts.' "$logs_dir/offline-list-empty.log"; then
    add_result PASS "accounts.offline-list-empty" "accounts list is empty after removal"
else
    add_result FAIL "accounts.offline-list-empty" "exit=$LAST_STATUS $(output_excerpt "$logs_dir/offline-list-empty.log")"
fi

# Offline metadata must be owner-only and must never contain keyring secrets.
if [ -f "$accounts_file" ]; then
    accounts_mode="$(file_mode "$accounts_file")"
    leaked_metadata=0
    for candidate in "$secret_a" "$secret_b" "$secret_a_updated"; do
        if grep -Fq -e "$candidate" "$accounts_file" 2>/dev/null; then
            leaked_metadata=1
        fi
    done
    if [ "$accounts_mode" = "600" ] && [ "$leaked_metadata" -eq 0 ]; then
        add_result PASS "accounts.offline-metadata" "accounts.json is owner-only (0600) and contains no synthetic keyring secret values"
    elif [ "$leaked_metadata" -ne 0 ]; then
        add_result FAIL "accounts.offline-metadata" "synthetic keyring secret material appeared in accounts.json"
    else
        add_result FAIL "accounts.offline-metadata" "accounts.json permissions were '$accounts_mode' instead of 600"
    fi
else
    add_result FAIL "accounts.offline-metadata" "accounts.json was not created in the isolated data directory"
fi

# Offline account operations and status must not have touched production or
# legacy keyring services in the disposable Keychain.
check_no_production_services "after-offline-accounts"

# 11. Restore the user Keychain configuration and delete the disposable
# Keychain before emitting the final report. The EXIT trap repeats this
# safely if any earlier step failed.
cleanup_keychain || true

if ! emit_summary_and_report; then
    printf 'error: failed to write report\n' >&2
    report_failed=1
fi
if [ "$failed" -ne 0 ] || [ "$report_failed" -ne 0 ]; then
    exit 1
fi
exit 0
