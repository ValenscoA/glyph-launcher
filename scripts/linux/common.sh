#!/usr/bin/env bash
# Shared helpers for SigilNest Linux packaging and verification scripts.
# Source this file after `set -euo pipefail`:
#   source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
# shellcheck shell=bash

if [[ -n "${SIGILNEST_LINUX_COMMON_SH:-}" ]]; then
    return 0
fi
SIGILNEST_LINUX_COMMON_SH=1

_LINUX_COMMON_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SIGILNEST_REPO_ROOT="$(cd "$_LINUX_COMMON_DIR/../.." && pwd)"
LINUX_PASS_COUNT=0
LINUX_FAIL_COUNT=0
LINUX_SKIP_COUNT=0
LINUX_CLEANUP_PATHS=()
_LINUX_CLEANUP_TRAP_SET=0

linux_repo_root() {
    printf '%s\n' "$SIGILNEST_REPO_ROOT"
}

linux_redact() {
    local text="$1"
    local path
    for path in "${LINUX_CLEANUP_PATHS[@]:-}"; do
        if [[ -n "$path" ]]; then
            text="${text//$path/<WORK>}"
        fi
    done
    if [[ -n "${HOME:-}" ]]; then
        text="${text//$HOME/<HOME>}"
    fi
    local token="${SIGILNEST_MINECRAFT_ACCESS_TOKEN:-}"
    if [[ -n "$token" ]]; then
        text="${text//$token/<REDACTED>}"
    fi
    printf '%s' "$text"
}

_linux_record() {
    local status="$1"
    local name="$2"
    local detail="${3:-}"
    local line="[$status] $name"
    if [[ -n "$detail" ]]; then
        line+=": $detail"
    fi
    line="$(linux_redact "$line")"
    printf '%s\n' "$line"
    if [[ -n "${SIGILNEST_LINUX_REPORT:-}" ]]; then
        printf '%s\n' "$line" >> "$SIGILNEST_LINUX_REPORT"
    fi
}

linux_info() {
    _linux_record INFO "$1" "${2:-}"
}

linux_pass() {
    LINUX_PASS_COUNT=$((LINUX_PASS_COUNT + 1))
    _linux_record PASS "$1" "${2:-}"
}

linux_fail() {
    LINUX_FAIL_COUNT=$((LINUX_FAIL_COUNT + 1))
    _linux_record FAIL "$1" "${2:-}"
}

linux_skip() {
    LINUX_SKIP_COUNT=$((LINUX_SKIP_COUNT + 1))
    _linux_record SKIP "$1" "${2:-}"
}

linux_warn() {
    _linux_record WARN "$1" "${2:-}"
}

linux_die() {
    _linux_record FAIL "$1" "${2:-}"
    exit 1
}

linux_summary() {
    local line
    line="Summary: $LINUX_PASS_COUNT passed, $LINUX_FAIL_COUNT failed, $LINUX_SKIP_COUNT skipped"
    printf '%s\n' "$line"
    if [[ -n "${SIGILNEST_LINUX_REPORT:-}" ]]; then
        printf '%s\n' "$line" >> "$SIGILNEST_LINUX_REPORT"
    fi
    if [[ "$LINUX_FAIL_COUNT" -gt 0 ]]; then
        return 1
    fi
    return 0
}

linux_have() {
    command -v "$1" >/dev/null 2>&1
}

linux_require_cmd() {
    local cmd="$1"
    local hint="${2:-}"
    if ! linux_have "$cmd"; then
        linux_die "missing dependency" "required command '$cmd' is not installed${hint:+ ($hint)}"
    fi
}

linux_cleanup() {
    local path
    for path in "${LINUX_CLEANUP_PATHS[@]:-}"; do
        if [[ -n "$path" && -e "$path" ]]; then
            rm -rf -- "$path" 2>/dev/null || true
        fi
    done
}

linux_cleanup_register() {
    local path="$1"
    LINUX_CLEANUP_PATHS+=("$path")
    if [[ "$_LINUX_CLEANUP_TRAP_SET" -eq 0 ]]; then
        _LINUX_CLEANUP_TRAP_SET=1
        trap 'linux_cleanup' EXIT
    fi
}

linux_workdir() {
    local prefix="${1:-sigilnest-linux}"
    local dir
    dir="$(mktemp -d "${TMPDIR:-/tmp}/${prefix}.XXXXXX")"
    linux_cleanup_register "$dir"
    printf '%s\n' "$dir"
}

linux_sha256() {
    local file="$1"
    if linux_have sha256sum; then
        sha256sum "$file" | awk '{print $1}'
    elif linux_have shasum; then
        shasum -a 256 "$file" | awk '{print $1}'
    else
        linux_die "missing dependency" "sha256sum or shasum is required"
    fi
}

linux_file_size() {
    wc -c < "$1" | tr -d '[:space:]'
}

linux_version() {
    if [[ -n "${SIGILNEST_VERSION:-}" ]]; then
        printf '%s\n' "$SIGILNEST_VERSION"
        return 0
    fi
    local repo
    repo="$(linux_repo_root)"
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
        linux_die "version lookup failed" "could not read [package] version from Cargo.toml"
    fi
    printf '%s\n' "$version"
}

# Debian and RPM versions: `0.1.0-alpha.4` -> `0.1.0~alpha.4` (sorts before 0.1.0).
linux_version_deb() {
    local version
    version="$(linux_version)"
    printf '%s\n' "${version/-/\~}"
}

linux_version_rpm() {
    linux_version_deb
}

# Arch pkgver: `0.1.0-alpha.4` -> `0.1.0alpha.4` (vercmp: before 0.1.0).
linux_version_arch() {
    local version
    version="$(linux_version)"
    printf '%s\n' "${version//-/}"
}

linux_pkgrel() {
    printf '%s\n' "${SIGILNEST_PKGREL:-1}"
}

linux_arch() {
    local raw="${SIGILNEST_ARCH:-$(uname -m)}"
    case "$raw" in
        x86_64|amd64) printf 'x86_64\n' ;;
        aarch64|arm64) printf 'aarch64\n' ;;
        *)
            linux_die "unsupported architecture" "$raw (supported: x86_64, aarch64)"
            ;;
    esac
}

linux_target() {
    case "$(linux_arch)" in
        x86_64) printf 'x86_64-unknown-linux-gnu\n' ;;
        aarch64) printf 'aarch64-unknown-linux-gnu\n' ;;
    esac
}

linux_deb_arch() {
    case "$(linux_arch)" in
        x86_64) printf 'amd64\n' ;;
        aarch64) printf 'arm64\n' ;;
    esac
}

linux_rpm_arch() {
    linux_arch
}

linux_commit() {
    if [[ -n "${SIGILNEST_COMMIT:-}" ]]; then
        printf '%s\n' "$SIGILNEST_COMMIT"
        return 0
    fi
    local repo
    repo="$(linux_repo_root)"
    if git -C "$repo" rev-parse --verify HEAD >/dev/null 2>&1; then
        git -C "$repo" rev-parse HEAD
    else
        printf 'unknown\n'
    fi
}

linux_commit_describe() {
    local repo
    repo="$(linux_repo_root)"
    local sha
    sha="$(linux_commit)"
    if [[ "$sha" != "unknown" ]] && git -C "$repo" rev-parse --verify HEAD >/dev/null 2>&1; then
        if [[ -n "$(git -C "$repo" status --porcelain --untracked-files=no 2>/dev/null)" ]]; then
            printf '%s-dirty\n' "$sha"
            return 0
        fi
    fi
    printf '%s\n' "$sha"
}

linux_build_utc() {
    if [[ -n "${SIGILNEST_BUILD_UTC:-}" ]]; then
        printf '%s\n' "$SIGILNEST_BUILD_UTC"
        return 0
    fi
    if [[ -n "${SOURCE_DATE_EPOCH:-}" ]]; then
        date -u -d "@${SOURCE_DATE_EPOCH}" +%Y-%m-%dT%H:%M:%SZ
        return 0
    fi
    date -u +%Y-%m-%dT%H:%M:%SZ
}

linux_out_dir() {
    printf '%s\n' "${SIGILNEST_OUT_DIR:-$(linux_repo_root)/dist/linux/out}"
}

linux_build_dir() {
    printf '%s\n' "${SIGILNEST_BUILD_DIR:-$(linux_repo_root)/dist/linux/build}"
}

linux_report_dir() {
    printf '%s\n' "${SIGILNEST_REPORT_DIR:-$(linux_repo_root)/dist/linux/reports}"
}

linux_stage_root() {
    local arch="${1:-$(linux_arch)}"
    printf '%s\n' "$(linux_repo_root)/dist/linux/stage/$arch"
}

linux_build_info_file() {
    local arch="${1:-$(linux_arch)}"
    printf '%s\n' "$(linux_repo_root)/dist/linux/build-info/$arch.txt"
}

linux_ensure_stage() {
    local arch="${1:-$(linux_arch)}"
    local stage
    stage="$(linux_stage_root "$arch")"
    if [[ "${SIGILNEST_REBUILD:-0}" == "1" || ! -x "$stage/usr/bin/sigilnest" ]]; then
        "$(linux_repo_root)/scripts/linux/build-linux.sh" --arch "$arch"
    fi
    printf '%s\n' "$stage"
}

linux_copy_desktop_assets() {
    local dest="$1"
    local repo
    repo="$(linux_repo_root)"
    local desktop_dir="$repo/packaging/linux/desktop"
    if [[ ! -f "$desktop_dir/com.sigilnest.launcher.desktop" ]]; then
        linux_die "desktop assets missing" "$desktop_dir/com.sigilnest.launcher.desktop"
    fi
    mkdir -p \
        "$dest/usr/share/applications" \
        "$dest/usr/share/metainfo" \
        "$dest/usr/share/icons/hicolor/scalable/apps" \
        "$dest/usr/share/doc/sigilnest"
    cp "$desktop_dir/com.sigilnest.launcher.desktop" \
        "$dest/usr/share/applications/com.sigilnest.launcher.desktop"
    cp "$desktop_dir/com.sigilnest.launcher.metainfo.xml" \
        "$dest/usr/share/metainfo/com.sigilnest.launcher.metainfo.xml"
    cp "$repo/ui/assets/sigilnest-app-icon.svg" \
        "$dest/usr/share/icons/hicolor/scalable/apps/com.sigilnest.launcher.svg"
    local size
    for size in 16 24 32 48 64 128 256 512; do
        local png="$repo/assets/branding/png/sigilnest-$size.png"
        if [[ -f "$png" ]]; then
            mkdir -p "$dest/usr/share/icons/hicolor/${size}x${size}/apps"
            cp "$png" "$dest/usr/share/icons/hicolor/${size}x${size}/apps/com.sigilnest.launcher.png"
        fi
    done
    cp "$repo/LICENSE" "$dest/usr/share/doc/sigilnest/LICENSE"
    if [[ -f "$repo/THIRD-PARTY.md" ]]; then
        cp "$repo/THIRD-PARTY.md" "$dest/usr/share/doc/sigilnest/THIRD-PARTY.md"
    fi
    if [[ -f "$repo/docs/LINUX.md" ]]; then
        cp "$repo/docs/LINUX.md" "$dest/usr/share/doc/sigilnest/LINUX.md"
    fi
    if [[ -f "$repo/README.md" ]]; then
        cp "$repo/README.md" "$dest/usr/share/doc/sigilnest/README.md"
    fi
    chmod 0644 \
        "$dest/usr/share/applications/com.sigilnest.launcher.desktop" \
        "$dest/usr/share/metainfo/com.sigilnest.launcher.metainfo.xml" \
        "$dest/usr/share/icons/hicolor/scalable/apps/com.sigilnest.launcher.svg"
}

linux_stage_tree() {
    local arch="${1:-$(linux_arch)}"
    local dest="$2"
    local stage
    stage="$(linux_stage_root "$arch")"
    if [[ ! -x "$stage/usr/bin/sigilnest" ]]; then
        linux_die "staged binary missing" "run scripts/linux/build-linux.sh --arch $arch first"
    fi
    rm -rf "$dest"
    mkdir -p "$dest"
    cp -a "$stage/." "$dest/"
    linux_copy_desktop_assets "$dest"
    chmod 0755 "$dest/usr/bin/sigilnest"
    if [[ -f "$dest/usr/bin/sigilnest-gui" ]]; then
        chmod 0755 "$dest/usr/bin/sigilnest-gui"
    fi
}

linux_write_sha256sums() {
    local dir="$1"
    local out="${2:-$1/SHA256SUMS}"
    local tmp
    tmp="$(mktemp "${TMPDIR:-/tmp}/sigilnest-sums.XXXXXX")"
    (
        cd "$dir" || exit 1
        find . -type f \
            ! -name 'SHA256SUMS' \
            ! -name 'SHA256SUMS.*' \
            ! -name '*-SHA256SUMS.txt' \
            -print | LC_ALL=C sort | sed 's|^\./||' | while IFS= read -r file; do
                printf '%s  %s\n' "$(linux_sha256 "$dir/$file")" "$file"
            done
    ) > "$tmp"
    mv "$tmp" "$out"
}

linux_verify_sha256sums() {
    local dir="$1"
    local file="${2:-$1/SHA256SUMS}"
    if [[ ! -f "$file" ]]; then
        return 1
    fi
    (cd "$dir" && sha256sum -c "$file" >/dev/null 2>&1)
}

# Atomically add/replace one artifact's line in the shared per-arch checksum file.
# Usage: linux_merge_checksum <out-dir> <artifact-path>
# Writes <out-dir>/SigilNest-<version>-linux-<arch>-SHA256SUMS.txt (sorted by
# filename, mode 0644) under an exclusive flock, preserving other formats' lines.
linux_merge_checksum() {
    local out_dir="$1"
    local artifact="$2"
    local arch sums base sha tmp lock
    arch="$(linux_arch)"
    sums="$out_dir/SigilNest-$(linux_version)-linux-${arch}-SHA256SUMS.txt"
    base="$(basename "$artifact")"
    sha="$(linux_sha256 "$artifact")"
    lock="$out_dir/.sigilnest-sha256sums.lock"
    mkdir -p "$out_dir"
    (
        flock 9
        tmp="$(mktemp "$out_dir/.sigilnest-sums.XXXXXX")"
        if [[ -f "$sums" ]]; then
            awk -v base="$base" '$2 != base { print }' "$sums" > "$tmp"
        fi
        printf '%s  %s\n' "$sha" "$base" >> "$tmp"
        LC_ALL=C sort -k2,2 -u "$tmp" -o "$tmp"
        chmod 0644 "$tmp"
        mv "$tmp" "$sums"
    ) 9>"$lock"
    printf '%s\n' "$sums"
}

linux_detect_backend() {
    if linux_have docker && docker info >/dev/null 2>&1; then
        printf 'docker\n'
    elif linux_have podman && podman info >/dev/null 2>&1; then
        printf 'podman\n'
    elif linux_have bwrap; then
        printf 'rootfs\n'
    else
        printf 'none\n'
    fi
}
