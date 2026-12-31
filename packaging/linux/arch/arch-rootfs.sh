#!/usr/bin/env bash
# Shared helpers for the Arch Linux packaging scripts
# (scripts/linux/build-arch.sh and scripts/linux/test-arch.sh).
#
# Source after scripts/linux/common.sh and scripts/linux/lib/rootfs.sh:
#   source "$script_dir/common.sh"
#   source "$script_dir/lib/rootfs.sh"
#   source "$repo/packaging/linux/arch/arch-rootfs.sh"
# shellcheck shell=bash

if [[ -n "${SIGILNEST_ARCH_ROOTFS_SH:-}" ]]; then
    return 0
fi
SIGILNEST_ARCH_ROOTFS_SH=1

ARCH_ROOTFS_DISTRO="archlinux"

# Arch packaging is verified on x86_64 only. The pinned archlinux rootfs image
# (scripts/linux/lib/images.lock) has no arm64 manifest; Arch Linux ARM is a
# separate project and native aarch64 Arch packaging is not verified.
arch_require_x86_64() {
    local arch="$1"
    if [[ "$arch" != "x86_64" ]]; then
        linux_die "unsupported architecture for Arch packaging" \
            "$arch (Arch Linux ARM is a separate project; only x86_64 Arch packaging is verified)"
    fi
}

# Write a pacman.conf for the rootfs that drops DownloadUser and NoExtract.
# - DownloadUser: inside the unprivileged bwrap user namespace pacman cannot
#   chown download directories to the unprivileged alpm user, so database
#   syncs fail with "Invalid argument".
# - NoExtract: the cached rootfs pacman.conf may exclude usr/share/doc/*; the
#   package test must install and verify documentation files, so extraction
#   filters are disabled in the per-run config (the rootfs itself is untouched).
arch_write_pacman_conf() {
    local work="$1"
    local rootfs
    rootfs="$(rootfs_dir "$ARCH_ROOTFS_DISTRO")"
    if [[ ! -f "$rootfs/etc/pacman.conf" ]]; then
        linux_die "archlinux rootfs incomplete" "$rootfs/etc/pacman.conf is missing"
    fi
    sed -e '/^DownloadUser/d' -e '/^NoExtract/d' "$rootfs/etc/pacman.conf" > "$work/pacman.conf"
}

# Sync the Arch package databases inside the rootfs (retries on db lock).
arch_rootfs_sync() {
    local work="$1"
    arch_write_pacman_conf "$work"
    local attempt
    for attempt in 1 2 3 4 5; do
        if rootfs_run "$ARCH_ROOTFS_DISTRO" --work "$work" --no-repo -- \
            pacman --config /work/pacman.conf -Sy --noconfirm >"$work/pacman-sync.log" 2>&1; then
            return 0
        fi
        if ! grep -q 'unable to lock database' "$work/pacman-sync.log"; then
            break
        fi
        sleep 2
    done
    tail -n 20 "$work/pacman-sync.log" >&2 || true
    linux_die "pacman sync failed" "see $work/pacman-sync.log"
}

# Install packages into the rootfs as fake root (persistent rootfs cache).
arch_rootfs_install_packages() {
    local work="$1"
    shift
    if [[ $# -eq 0 ]]; then
        return 0
    fi
    arch_write_pacman_conf "$work"
    linux_info "pacman" "installing in $ARCH_ROOTFS_DISTRO rootfs: $*"
    local attempt
    for attempt in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
        if rootfs_run "$ARCH_ROOTFS_DISTRO" --work "$work" --no-repo -- \
            pacman --config /work/pacman.conf -S --noconfirm --needed "$@" \
            >"$work/pacman-install.log" 2>&1; then
            return 0
        fi
        if ! grep -q 'unable to lock database' "$work/pacman-install.log"; then
            break
        fi
        sleep 2
    done
    tail -n 30 "$work/pacman-install.log" >&2 || true
    linux_die "pacman install failed" "see $work/pacman-install.log"
}

# Install optional packages; warns instead of dying when the install fails.
arch_rootfs_try_install_packages() {
    local work="$1"
    shift
    if [[ $# -eq 0 ]]; then
        return 0
    fi
    arch_write_pacman_conf "$work"
    if ! rootfs_run "$ARCH_ROOTFS_DISTRO" --work "$work" --no-repo -- \
        pacman --config /work/pacman.conf -S --noconfirm --needed "$@" \
        >"$work/pacman-try-install.log" 2>&1; then
        return 1
    fi
    return 0
}

# Host-side parser for STATUS|name|detail lines emitted by inner scripts.
arch_parse_results() {
    local prefix="$1"
    local file="$2"
    local log="$3"
    if [[ ! -s "$file" ]]; then
        local tail_text
        tail_text="$(tail -n 3 "$log" 2>/dev/null | tr '\n' ' ' | cut -c1-300 || true)"
        linux_fail "$prefix:checks" "no check results produced${tail_text:+ (log: $tail_text)}"
        return 0
    fi
    local status name detail
    while IFS='|' read -r status name detail; do
        [[ -z "$status" ]] && continue
        case "$status" in
            PASS) linux_pass "$prefix:$name" "$detail" ;;
            FAIL) linux_fail "$prefix:$name" "$detail" ;;
            SKIP) linux_skip "$prefix:$name" "$detail" ;;
            INFO) linux_info "$prefix:$name" "$detail" ;;
            WARN) linux_warn "$prefix:$name" "$detail" ;;
            *) printf '%s|%s|%s\n' "$status" "$name" "$detail" ;;
        esac
    done < "$file"
}

# linux_workdir registers its EXIT cleanup in the calling shell; capturing its
# output with $(...) would run the cleanup in a subshell and delete the new
# directory under `set -e`. Route the path through a temporary file instead.
arch_make_workdir() {
    local prefix="$1"
    local path_file
    path_file="$(mktemp "${TMPDIR:-/tmp}/sigilnest-wdpath.XXXXXX")"
    linux_workdir "$prefix" > "$path_file"
    ARCH_WORKDIR="$(<"$path_file")"
    rm -f "$path_file"
}

# Read a key from a key=value build-info file.
arch_build_info_value() {
    local file="$1" key="$2"
    awk -F= -v k="$key" '$1 == k { sub(/^[^=]*=/, ""); print; exit }' "$file"
}

# Update the shared per-arch checksum file without clobbering other entries.
# Uses flock on a persistent hidden lock file so concurrent package builds
# cannot lose each other's entries. mktemp creates 0600; checksum files must
# be world-readable (0644).
arch_update_checksum() {
    local sums="$1" base="$2" sha="$3"
    local out_dir lock tmp
    out_dir="$(dirname "$sums")"
    lock="$out_dir/.sigilnest-sha256sums.lock"
    tmp="$(mktemp "${TMPDIR:-/tmp}/sigilnest-sums.XXXXXX")"
    (
        flock 9
        {
            if [[ -f "$sums" ]]; then
                awk -v base="$base" '$2 != base { print }' "$sums"
            fi
            printf '%s  %s\n' "$sha" "$base"
        } | LC_ALL=C sort -k2 > "$tmp"
        chmod 0644 "$tmp"
        mv "$tmp" "$sums"
        chmod 0644 "$sums"
    ) 9>"$lock"
}

# Read the pinned upstream tag / pkgver from the source PKGBUILD.
arch_source_pkgver() {
    local repo="$1"
    awk -F= '$1 == "pkgver" { print $2; exit }' "$repo/packaging/linux/arch/sigilnest/PKGBUILD"
}

arch_source_tag() {
    local repo="$1"
    awk -F'"' '/^_tag=/ { print $2; exit }' "$repo/packaging/linux/arch/sigilnest/PKGBUILD"
}
