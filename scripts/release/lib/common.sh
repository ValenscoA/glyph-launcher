#!/usr/bin/env bash
# Shared helpers for SigilNest release preparation automation (dry-run only).
# Source after `set -euo pipefail`:
#   source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
# shellcheck shell=bash

if [[ -n "${SIGILNEST_RELEASE_COMMON_SH:-}" ]]; then
    return 0
fi
SIGILNEST_RELEASE_COMMON_SH=1

_RELEASE_COMMON_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SIGILNEST_RELEASE_REPO_ROOT="$(cd "$_RELEASE_COMMON_DIR/../../.." && pwd)"
RELEASE_PASS_COUNT=0
RELEASE_FAIL_COUNT=0
RELEASE_SKIP_COUNT=0
RELEASE_CLEANUP_PATHS=()
_RELEASE_CLEANUP_TRAP_SET=0

release_repo_root() {
    printf '%s\n' "$SIGILNEST_RELEASE_REPO_ROOT"
}

release_redact() {
    local text="$1"
    local path
    if [[ -n "${HOME:-}" ]]; then
        text="${text//$HOME/<HOME>}"
    fi
    text="${text//$SIGILNEST_RELEASE_REPO_ROOT/<REPO>}"
    for path in "${RELEASE_CLEANUP_PATHS[@]:-}"; do
        if [[ -n "$path" ]]; then
            text="${text//$path/<WORK>}"
        fi
    done
    printf '%s' "$text"
}

_release_record() {
    local status="$1"
    local name="$2"
    local detail="${3:-}"
    local line="[$status] $name"
    if [[ -n "$detail" ]]; then
        line+=": $detail"
    fi
    line="$(release_redact "$line")"
    printf '%s\n' "$line"
    if [[ -n "${SIGILNEST_RELEASE_REPORT:-}" ]]; then
        printf '%s\n' "$line" >> "$SIGILNEST_RELEASE_REPORT"
    fi
}

release_info() {
    _release_record INFO "$1" "${2:-}"
}

release_pass() {
    RELEASE_PASS_COUNT=$((RELEASE_PASS_COUNT + 1))
    _release_record PASS "$1" "${2:-}"
}

release_fail() {
    RELEASE_FAIL_COUNT=$((RELEASE_FAIL_COUNT + 1))
    _release_record FAIL "$1" "${2:-}"
}

release_skip() {
    RELEASE_SKIP_COUNT=$((RELEASE_SKIP_COUNT + 1))
    _release_record SKIP "$1" "${2:-}"
}

release_warn() {
    _release_record WARN "$1" "${2:-}"
}

release_die() {
    _release_record FAIL "$1" "${2:-}"
    exit 1
}

release_summary() {
    local line
    line="Summary: $RELEASE_PASS_COUNT passed, $RELEASE_FAIL_COUNT failed, $RELEASE_SKIP_COUNT skipped"
    printf '%s\n' "$line"
    if [[ -n "${SIGILNEST_RELEASE_REPORT:-}" ]]; then
        printf '%s\n' "$line" >> "$SIGILNEST_RELEASE_REPORT"
    fi
    if [[ "$RELEASE_FAIL_COUNT" -gt 0 ]]; then
        return 1
    fi
    return 0
}

release_have() {
    command -v "$1" >/dev/null 2>&1
}

release_require_cmd() {
    local cmd="$1"
    local hint="${2:-}"
    if ! release_have "$cmd"; then
        release_die "missing dependency" "required command '$cmd' is not installed${hint:+ ($hint)}"
    fi
}

release_cleanup() {
    local path
    for path in "${RELEASE_CLEANUP_PATHS[@]:-}"; do
        if [[ -n "$path" && -e "$path" ]]; then
            rm -rf -- "$path" 2>/dev/null || true
        fi
    done
}

release_cleanup_register() {
    local path="$1"
    RELEASE_CLEANUP_PATHS+=("$path")
    if [[ "$_RELEASE_CLEANUP_TRAP_SET" -eq 0 ]]; then
        _RELEASE_CLEANUP_TRAP_SET=1
        trap 'release_cleanup' EXIT
    fi
}

# Create a temporary work directory and print its path. When called in a
# command substitution (subshell) the caller MUST call release_cleanup_register
# on the returned path in the parent shell; otherwise the EXIT trap in the
# subshell would delete it immediately.
release_workdir() {
    local prefix="${1:-sigilnest-release}"
    local dir
    dir="$(mktemp -d "${TMPDIR:-/tmp}/${prefix}.XXXXXX")"
    if [[ "${BASH_SUBSHELL:-0}" -eq 0 ]]; then
        release_cleanup_register "$dir"
    fi
    printf '%s\n' "$dir"
}

release_sha256() {
    local file="$1"
    if release_have sha256sum; then
        sha256sum "$file" | awk '{print $1}'
    elif release_have shasum; then
        shasum -a 256 "$file" | awk '{print $1}'
    else
        release_die "missing dependency" "sha256sum or shasum is required"
    fi
}

release_file_size() {
    wc -c < "$1" | tr -d '[:space:]'
}

release_validate_version() {
    local version="$1"
    if [[ ! "$version" =~ ^[0-9][A-Za-z0-9.+-]{0,63}$ ]]; then
        return 1
    fi
    return 0
}

release_validate_pkgrel() {
    local pkgrel="$1"
    [[ "$pkgrel" =~ ^[0-9]+$ ]]
}

release_validate_commit() {
    local commit="$1"
    [[ "$commit" =~ ^[0-9a-fA-F]{7,40}$ ]]
}

# Debian/RPM version conversion: first '-' becomes '~'.
release_version_deb() {
    local version="$1"
    printf '%s\n' "${version/-/\~}"
}

release_version_rpm() {
    release_version_deb "$1"
}

# Arch pkgver conversion: all '-' characters are removed.
release_version_arch() {
    local version="$1"
    printf '%s\n' "${version//-/}"
}

release_epoch_to_utc() {
    local epoch="$1"
    date -u -d "@${epoch}" +%Y-%m-%dT%H:%M:%SZ
}

release_generated_utc() {
    if [[ -n "${SOURCE_DATE_EPOCH:-}" ]]; then
        release_epoch_to_utc "$SOURCE_DATE_EPOCH"
    else
        date -u +%Y-%m-%dT%H:%M:%SZ
    fi
}

release_cargo_version() {
    local repo
    repo="$(release_repo_root)"
    local version
    version="$(awk '
        /^\[package\]/ { in_pkg = 1; next }
        /^\[/ { in_pkg = 0 }
        in_pkg && /^version[[:space:]]*=/ {
            gsub(/["'\''[:space:]]/, "", $3);
            print $3;
            exit
        }
    ' "$repo/Cargo.toml")"
    if [[ -z "$version" ]]; then
        release_die "version lookup failed" "could not read [package] version from Cargo.toml"
    fi
    printf '%s\n' "$version"
}

release_cargo_license() {
    local repo
    repo="$(release_repo_root)"
    awk '
        /^\[package\]/ { in_pkg = 1; next }
        /^\[/ { in_pkg = 0 }
        in_pkg && /^license[[:space:]]*=/ {
            line = $0
            sub(/^license[[:space:]]*=[[:space:]]*/, "", line)
            gsub(/["'\''[:space:]]/, "", line)
            print line
            exit
        }
    ' "$repo/Cargo.toml"
}

release_cargo_direct_deps() {
    local repo
    repo="$(release_repo_root)"
    awk '
        /^\[dependencies\]/ { in_deps = 1; next }
        /^\[/ { in_deps = 0 }
        in_deps && /^[A-Za-z0-9_-]+[[:space:]]*=/ {
            line = $0
            sub(/[[:space:]]*=.*/, "", line)
            print line
        }
    ' "$repo/Cargo.toml" | LC_ALL=C sort -u
}

release_matrix_path() {
    printf '%s\n' "$(release_repo_root)/packaging/release/artifact-matrix.json"
}

# release_expand_template <template> <version> <debversion> <rpmversion> <archver> <pkgrel> <native_arch> <canonical_arch> <deb_arch> <rpm_arch> <target>
release_expand_template() {
    local tpl="$1"
    local version="$2"
    local debversion="$3"
    local rpmversion="$4"
    local archver="$5"
    local pkgrel="$6"
    local native_arch="$7"
    local canonical_arch="$8"
    local deb_arch="$9"
    local rpm_arch="${10}"
    local target="${11}"
    local out="$tpl"
    out="${out//\{version\}/$version}"
    out="${out//\{debversion\}/$debversion}"
    out="${out//\{rpmversion\}/$rpmversion}"
    out="${out//\{archver\}/$archver}"
    out="${out//\{pkgrel\}/$pkgrel}"
    out="${out//\{native_arch\}/$native_arch}"
    out="${out//\{canonical_arch\}/$canonical_arch}"
    out="${out//\{deb_arch\}/$deb_arch}"
    out="${out//\{rpm_arch\}/$rpm_arch}"
    out="${out//\{target\}/$target}"
    printf '%s\n' "$out"
}

# Parse a key=value build-info file into a JSON object. Non key=value lines
# (comments, human-readable headers) are ignored.
release_kv_json() {
    local file="$1"
    jq -Rn '
        [inputs
         | gsub("\r$"; "")
         | select(test("^[A-Za-z0-9_]+="))
         | capture("^(?<key>[A-Za-z0-9_]+)=(?<value>.*)$")]
        | from_entries
    ' "$file"
}

# Normalize build metadata from a raw key=value JSON object into the stable
# manifest shape.
release_normalize_build_metadata() {
    local json="$1"
    jq -c '
        def num_or_null:
            if . == null or . == "" then null
            elif (type == "string") and test("^[0-9]+$") then tonumber
            else . end;
        {
            rustc: (.rustc // null),
            cargo: (.cargo // null),
            baseline: (.baseline // null),
            target: (.target // null),
            built_utc: (.built_utc // null),
            source_date_epoch: ((.source_date_epoch // null) | num_or_null),
            binary_sha256: ((.binary_sha256 // null) | if . == "" then null else . end),
            binary_size: ((.binary_size // null) | num_or_null),
            gui_binary_sha256: ((.gui_binary_sha256 // null) | if . == "" then null else . end),
            gui_binary_size: ((.gui_binary_size // null) | num_or_null),
            file_version: ((.file_version // null) | if . == "" then null else . end),
            commit: ((.commit // null) | if . == "" then null else . end),
            synthetic: (if ((.synthetic // .fixture // "") | tostring | ascii_downcase) as $s | ($s == "true" or $s == "1" or $s == "yes") then true else null end)
        }
    ' <<<"$json"
}

# Extract a value from a JSON object as plain text (empty when absent/null).
release_json_get() {
    local json="$1"
    local filter="$2"
    jq -r "($filter) // empty" <<<"$json"
}

release_bool_truthy() {
    local value="${1:-}"
    value="$(printf '%s' "$value" | tr '[:upper:]' '[:lower:]')"
    case "$value" in
        true|1|yes) return 0 ;;
        *) return 1 ;;
    esac
}

# Print a repo-relative path when inside the repo, otherwise just the basename.
# Outputs must never contain the owner's absolute home/work paths.
release_display_path() {
    local path="$1"
    local repo
    repo="$(release_repo_root)"
    if [[ "$path" == "$repo/"* ]]; then
        printf '%s\n' "${path#"$repo"/}"
    else
        printf '%s\n' "$(basename "$path")"
    fi
}
