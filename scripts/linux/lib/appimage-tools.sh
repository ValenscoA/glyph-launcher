#!/usr/bin/env bash
# Pinned, checksum-verified AppImage build tools.
#
# Upstream support verified from the tagged GitHub releases:
#   - AppImage/appimagetool 1.9.1 (x86_64 and aarch64 AppImage builds)
#   - AppImage/type2-runtime 20251108 (x86_64 and aarch64 static-pie runtimes;
#     supports FUSE2/FUSE3 via fusermount, no bundled host libraries)
# appimagetool is itself an AppImage; it is extracted with --appimage-extract
# (no FUSE required) and invoked through its extracted AppRun, which also puts
# the bundled mksquashfs on PATH.
# shellcheck shell=bash

if [[ -n "${SIGILNEST_LINUX_APPIMAGE_TOOLS_SH:-}" ]]; then
    return 0
fi
SIGILNEST_LINUX_APPIMAGE_TOOLS_SH=1

APPIMAGE_APPIMAGETOOL_VERSION="1.9.1"
APPIMAGE_RUNTIME_VERSION="20251108"

appimage_tools_cache_dir() {
    printf '%s\n' "$(linux_repo_root)/dist/linux/cache/tools"
}

appimage_appimagetool_url() {
    local arch="$1"
    case "$arch" in
        x86_64|aarch64)
            printf 'https://github.com/AppImage/appimagetool/releases/download/%s/appimagetool-%s.AppImage\n' \
                "$APPIMAGE_APPIMAGETOOL_VERSION" "$arch"
            ;;
        *) linux_die "unsupported AppImage architecture" "$arch (supported: x86_64, aarch64)" ;;
    esac
}

appimage_appimagetool_sha256() {
    local arch="$1"
    case "$arch" in
        x86_64) printf 'ed4ce84f0d9caff66f50bcca6ff6f35aae54ce8135408b3fa33abfc3cb384eb0\n' ;;
        aarch64) printf 'f0837e7448a0c1e4e650a93bb3e85802546e60654ef287576f46c71c126a9158\n' ;;
        *) linux_die "unsupported AppImage architecture" "$arch (supported: x86_64, aarch64)" ;;
    esac
}

appimage_runtime_url() {
    local arch="$1"
    case "$arch" in
        x86_64|aarch64)
            printf 'https://github.com/AppImage/type2-runtime/releases/download/%s/runtime-%s\n' \
                "$APPIMAGE_RUNTIME_VERSION" "$arch"
            ;;
        *) linux_die "unsupported AppImage architecture" "$arch (supported: x86_64, aarch64)" ;;
    esac
}

appimage_runtime_sha256() {
    local arch="$1"
    case "$arch" in
        x86_64) printf '2fca8b443c92510f1483a883f60061ad09b46b978b2631c807cd873a47ec260d\n' ;;
        aarch64) printf '00cbdfcf917cc6c0ff6d3347d59e0ca1f7f45a6df1a428a0d6d8a78664d87444\n' ;;
        *) linux_die "unsupported AppImage architecture" "$arch (supported: x86_64, aarch64)" ;;
    esac
}

# _appimage_fetch_verified <url> <dest> <expected-sha256>
_appimage_fetch_verified() {
    local url="$1"
    local dest="$2"
    local expected="$3"
    local actual
    if [[ -f "$dest" ]]; then
        actual="$(linux_sha256 "$dest")"
        if [[ "$actual" == "$expected" ]]; then
            return 0
        fi
        linux_warn "checksum mismatch in cache" "$(basename "$dest"); re-downloading"
        rm -f -- "$dest"
    fi
    linux_require_cmd curl "needed to download pinned AppImage tools"
    local tmp
    tmp="$(mktemp "$(dirname "$dest")/.download.XXXXXX")"
    if ! curl -fsSL --retry 3 --retry-delay 2 -o "$tmp" "$url"; then
        rm -f -- "$tmp"
        linux_die "tool download failed" "$url"
    fi
    actual="$(linux_sha256 "$tmp")"
    if [[ "$actual" != "$expected" ]]; then
        rm -f -- "$tmp"
        linux_die "tool checksum mismatch" "$(basename "$dest"): expected $expected, got $actual"
    fi
    mv -f -- "$tmp" "$dest"
}

# appimage_ensure_appimagetool <host-arch>
# Prints the path to the extracted appimagetool AppRun (executable).
appimage_ensure_appimagetool() {
    local arch="${1:-$(linux_arch)}"
    local cache
    cache="$(appimage_tools_cache_dir)"
    mkdir -p "$cache"
    local name="appimagetool-${arch}.AppImage"
    local file="$cache/$name"
    local expected
    expected="$(appimage_appimagetool_sha256 "$arch")"
    _appimage_fetch_verified "$(appimage_appimagetool_url "$arch")" "$file" "$expected"
    chmod 0755 "$file"

    local dir="$cache/appimagetool-${APPIMAGE_APPIMAGETOOL_VERSION}-${arch}.AppDir"
    local marker="$dir/.verified"
    if [[ -x "$dir/AppRun" && -x "$dir/usr/bin/appimagetool" && -f "$marker" ]]; then
        if [[ "$(cat "$marker" 2>/dev/null)" == "$expected" ]]; then
            printf '%s\n' "$dir/AppRun"
            return 0
        fi
    fi
    rm -rf -- "$dir"
    local tmp
    tmp="$(mktemp -d "$cache/.extract.XXXXXX")"
    if ! (cd "$tmp" && "$file" --appimage-extract >/dev/null 2>&1); then
        rm -rf -- "$tmp"
        linux_die "appimagetool extraction failed" "$file --appimage-extract"
    fi
    if [[ ! -d "$tmp/squashfs-root" ]]; then
        rm -rf -- "$tmp"
        linux_die "appimagetool extraction failed" "squashfs-root missing"
    fi
    mv -- "$tmp/squashfs-root" "$dir"
    rm -rf -- "$tmp"
    chmod 0755 "$dir/AppRun" "$dir/usr/bin/appimagetool" "$dir/usr/bin/mksquashfs" 2>/dev/null || true
    if [[ ! -x "$dir/AppRun" || ! -x "$dir/usr/bin/appimagetool" ]]; then
        linux_die "appimagetool extraction incomplete" "$dir"
    fi
    printf '%s\n' "$expected" > "$marker"
    printf '%s\n' "$dir/AppRun"
}

# appimage_ensure_runtime <arch>
# Prints the path to the verified type2-runtime binary for <arch>.
appimage_ensure_runtime() {
    local arch="${1:-$(linux_arch)}"
    local cache
    cache="$(appimage_tools_cache_dir)"
    mkdir -p "$cache"
    local file="$cache/runtime-${arch}"
    _appimage_fetch_verified "$(appimage_runtime_url "$arch")" "$file" "$(appimage_runtime_sha256 "$arch")"
    chmod 0755 "$file"
    printf '%s\n' "$file"
}
