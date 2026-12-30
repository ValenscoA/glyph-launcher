#!/usr/bin/env bash
# Shared macOS packaging helpers for SigilNest. GPL-3.0-only.
# Sourced by scripts/macos/*.sh. Keep compatible with macOS /bin/bash 3.2
# (no associative arrays, no mapfile/readarray, no ${var,,}) and avoid
# GNU-only flags so scripts also lint and dry-run on Linux.
#
# Conventions defined here (see docs/MACOS-PACKAGING.md):
#   * arch token:      arm64 | x86_64
#   * Rust target:     aarch64-apple-darwin | x86_64-apple-darwin
#   * Mach-O arch:     arm64 | x86_64
#   * artifact names:  SigilNest-<version>-macos-<arch>.{dmg,zip}
#                      SigilNest-<version>-macos-<arch>-SHA256SUMS.txt
#   * output dir:      $SIGILNEST_OUT_DIR (default <repo>/dist/macos)
#   * version:         SIGILNEST_PACKAGE_VERSION > SIGILNEST_VERSION > Cargo.toml

macos_repo_root() {
    local here
    here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    (cd "$here/../../.." && pwd)
}

macos_die() {
    printf 'error: %s\n' "$*" >&2
    exit 1
}

macos_log() {
    printf '%s\n' "$*"
}

# Derive the authoritative package version without duplicating it.
macos_package_version() {
    local repo_root="$1"
    if [ -n "${SIGILNEST_PACKAGE_VERSION:-}" ]; then
        printf '%s' "$SIGILNEST_PACKAGE_VERSION"
        return 0
    fi
    if [ -n "${SIGILNEST_VERSION:-}" ]; then
        printf '%s' "$SIGILNEST_VERSION"
        return 0
    fi
    local version
    version="$(awk '
        /^\[package\]/ { in_pkg = 1; next }
        /^\[/ { in_pkg = 0 }
        in_pkg && /^version[[:space:]]*=/ {
            gsub(/["\r]/, "", $3);
            print $3;
            exit
        }
    ' "$repo_root/Cargo.toml")"
    if [ -z "$version" ]; then
        return 1
    fi
    printf '%s' "$version"
}

# CFBundleShortVersionString / CFBundleVersion must be numeric X.Y.Z.
# Prerelease identifiers are preserved separately in Info.plist as
# SigilNestPackageVersion; never emit a non-numeric bundle version.
macos_numeric_version() {
    local raw="$1"
    local core major minor patch rest
    core="${raw%%[-+]*}"
    IFS=. read -r major minor patch rest <<EOF
$core
EOF
    major="${major:-0}"
    minor="${minor:-0}"
    patch="${patch:-0}"
    case "$major" in ''|*[!0-9]*) macos_die "version '$raw' has no numeric X.Y.Z prefix" ;; esac
    case "$minor" in ''|*[!0-9]*) macos_die "version '$raw' has no numeric X.Y.Z prefix" ;; esac
    case "$patch" in ''|*[!0-9]*) macos_die "version '$raw' has no numeric X.Y.Z prefix" ;; esac
    printf '%s.%s.%s' "$major" "$minor" "$patch"
}

macos_arch_for_target() {
    case "$1" in
        aarch64-apple-darwin) printf '%s' "arm64" ;;
        x86_64-apple-darwin) printf '%s' "x86_64" ;;
        *) macos_die "unsupported macOS Rust target '$1' (expected aarch64-apple-darwin or x86_64-apple-darwin)" ;;
    esac
}

macos_target_for_arch() {
    case "$1" in
        arm64|aarch64|aarch64-apple-darwin) printf '%s' "aarch64-apple-darwin" ;;
        x86_64|amd64|x86_64-apple-darwin) printf '%s' "x86_64-apple-darwin" ;;
        *) macos_die "unsupported macOS architecture '$1' (expected arm64 or x86_64)" ;;
    esac
}

macos_arch_token() {
    case "$1" in
        arm64|aarch64|aarch64-apple-darwin) printf '%s' "arm64" ;;
        x86_64|amd64|x86_64-apple-darwin) printf '%s' "x86_64" ;;
        *) macos_die "unsupported macOS architecture '$1' (expected arm64 or x86_64)" ;;
    esac
}

macos_macho_arch() {
    case "$1" in
        arm64|aarch64|aarch64-apple-darwin) printf '%s' "arm64" ;;
        x86_64|amd64|x86_64-apple-darwin) printf '%s' "x86_64" ;;
        *) macos_die "unsupported macOS architecture '$1' (expected arm64 or x86_64)" ;;
    esac
}

macos_default_output_dir() {
    if [ -n "${SIGILNEST_OUT_DIR:-}" ]; then
        printf '%s' "$SIGILNEST_OUT_DIR"
    else
        printf '%s/dist/macos' "$(macos_repo_root)"
    fi
}

macos_artifact_path() {
    local out_dir="$1" version="$2" arch="$3" extension="$4"
    printf '%s/SigilNest-%s-macos-%s.%s' "$out_dir" "$version" "$arch" "$extension"
}

macos_checksums_path() {
    local out_dir="$1" version="$2" arch="$3"
    printf '%s/SigilNest-%s-macos-%s-SHA256SUMS.txt' "$out_dir" "$version" "$arch"
}

macos_require_macos() {
    if [ "$(uname -s)" != "Darwin" ] && [ "${SIGILNEST_ALLOW_NON_MACOS:-0}" != "1" ]; then
        macos_die "this script requires macOS (set SIGILNEST_ALLOW_NON_MACOS=1 only for non-packaging validation)"
    fi
}

macos_sha256_file() {
    local file="$1"
    if command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$file" | awk '{print $1}'
    elif command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$file" | awk '{print $1}'
    else
        macos_die "no SHA-256 tool found (shasum or sha256sum)"
    fi
}

macos_mktemp_dir() {
    local prefix="$1"
    mktemp -d "${TMPDIR:-/tmp}/${prefix}.XXXXXX"
}

# Resolve the embedded icon source path (original GPL-3.0-only branding).
macos_icon_path() {
    local repo_root="$1"
    printf '%s/assets/branding/sigilnest.icns' "$repo_root"
}
