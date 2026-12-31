#!/usr/bin/env bash
# Build an Arch Linux package for SigilNest with makepkg inside the pinned
# archlinux rootfs harness (scripts/linux/lib/rootfs.sh).
#
# Default: build the binary package (sigilnest-bin) from the shared staged
# release tree (linux_stage_tree). With --source, build the source package
# (sigilnest) from the PKGBUILD pinned to the latest upstream release tag.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/linux/common.sh
source "$script_dir/common.sh"
# shellcheck source=scripts/linux/lib/rootfs.sh
source "$script_dir/lib/rootfs.sh"
# shellcheck source=packaging/linux/arch/arch-rootfs.sh
source "$(linux_repo_root)/packaging/linux/arch/arch-rootfs.sh"

usage() {
    cat <<'EOF'
Usage: scripts/linux/build-arch.sh [--arch <x86_64|host>] [--output-dir <dir>] [--version <version>] [--source] [--help]

Options:
  --arch <arch>        Target architecture (default: host; only x86_64 is verified)
  --output-dir <dir>   Artifact output directory (default: dist/linux/out)
  --version <version>  Override upstream version (sets SIGILNEST_VERSION);
                       binary package only, except --source accepts the pinned
                       tag version (0.1.0-alpha.3)
  --source             Build the source package (sigilnest) instead of the
                       binary package (sigilnest-bin)
  --help               Show this help

Binary package: installs the shared staged tree via linux_stage_tree and
writes sigilnest-bin-<archver>-<pkgrel>-x86_64.pkg.tar.zst.
Source package: runs cargo build --locked --release --bins from the pinned
release tag and writes sigilnest-<archver>-<pkgrel>-x86_64.pkg.tar.zst.
Both append an entry to the shared
SigilNest-<version>-linux-<arch>-SHA256SUMS.txt checksum file.
EOF
}

arch_arg=""
output_dir=""
version_arg=""
build_source=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --arch) arch_arg="$2"; shift 2 ;;
        --arch=*) arch_arg="${1#*=}"; shift ;;
        --output-dir) output_dir="$2"; shift 2 ;;
        --output-dir=*) output_dir="${1#*=}"; shift ;;
        --version) version_arg="$2"; shift 2 ;;
        --version=*) version_arg="${1#*=}"; shift ;;
        --source) build_source=1; shift ;;
        --help|-h) usage; exit 0 ;;
        *) linux_die "unknown argument" "$1 (use --help)" ;;
    esac
done

if [[ -n "$arch_arg" && "$arch_arg" != "host" ]]; then
    export SIGILNEST_ARCH="$arch_arg"
fi
# Validate before capturing linux_arch: its linux_die message would otherwise
# be captured by the command substitution and lost.
case "${SIGILNEST_ARCH:-$(uname -m)}" in
    x86_64|amd64|aarch64|arm64) ;;
    *) linux_die "unsupported architecture" "${SIGILNEST_ARCH:-$(uname -m)} (supported: x86_64, aarch64)" ;;
esac
arch="$(linux_arch)"
arch_require_x86_64 "$arch"
pkgrel="$(linux_pkgrel)"

repo="$(linux_repo_root)"

if [[ "$build_source" -eq 1 ]]; then
    pkgname="sigilnest"
    pkgbuild_dir="$repo/packaging/linux/arch/sigilnest"
    pinned_pkgver="$(arch_source_pkgver "$repo")"
    pinned_tag="$(arch_source_tag "$repo")"
    pinned_version="${pinned_tag#v}"
    if [[ -z "$pinned_pkgver" || -z "$pinned_tag" ]]; then
        linux_die "source PKGBUILD invalid" "could not read pkgver/_tag from $pkgbuild_dir/PKGBUILD"
    fi
    if [[ -n "$version_arg" ]]; then
        export SIGILNEST_VERSION="$version_arg"
        requested_archver="$(linux_version_arch)"
        if [[ "$requested_archver" != "$pinned_pkgver" ]]; then
            linux_die "source package version mismatch" \
                "source PKGBUILD is pinned to $pinned_tag (pkgver $pinned_pkgver); cannot build --version $version_arg"
        fi
    elif [[ -n "${SIGILNEST_VERSION:-}" ]]; then
        requested_archver="$(linux_version_arch)"
        if [[ "$requested_archver" != "$pinned_pkgver" ]]; then
            linux_warn "version" "ignoring SIGILNEST_VERSION=$SIGILNEST_VERSION for pinned source PKGBUILD ($pinned_tag)"
        fi
    fi
    version="$pinned_version"
    archver="$pinned_pkgver"
else
    pkgname="sigilnest-bin"
    pkgbuild_dir="$repo/packaging/linux/arch/sigilnest-bin"
    if [[ -n "$version_arg" ]]; then
        export SIGILNEST_VERSION="$version_arg"
    fi
    version="$(linux_version)"
    archver="$(linux_version_arch)"
fi

if [[ ! -f "$pkgbuild_dir/PKGBUILD" ]]; then
    linux_die "PKGBUILD missing" "$pkgbuild_dir/PKGBUILD"
fi
if [[ ! -f "$pkgbuild_dir/.SRCINFO" ]]; then
    linux_warn "srcinfo" "$pkgbuild_dir/.SRCINFO is missing"
fi

out_dir="${output_dir:-$(linux_out_dir)}"
mkdir -p "$out_dir"
artifact_base="${pkgname}-${archver}-${pkgrel}-${arch}.pkg.tar.zst"
artifact="$out_dir/$artifact_base"
checksum="$out_dir/SigilNest-${version}-linux-${arch}-SHA256SUMS.txt"

stage=""
if [[ "$build_source" -eq 0 ]]; then
    stage="$(linux_stage_root "$arch")"
    if [[ ! -x "$stage/usr/bin/sigilnest" ]]; then
        linux_die "staged binary missing" "run scripts/linux/build-linux.sh --arch $arch first"
    fi
    if [[ ! -x "$stage/usr/bin/sigilnest-gui" ]]; then
        linux_die "staged GUI entrypoint missing" "$stage/usr/bin/sigilnest-gui"
    fi
    if [[ -f "$(linux_build_info_file "$arch")" ]]; then
        stage_version="$(arch_build_info_value "$(linux_build_info_file "$arch")" version)"
        if [[ -n "$stage_version" && "$stage_version" != "$version" ]]; then
            linux_info "version" "package version $version (staged binary built as $stage_version)"
        fi
    fi
fi

work="$(linux_build_dir)/arch/$arch/$pkgname"
rm -rf "$work"
mkdir -p "$work/pkgbuild" "$work/out" "$work/src"

if [[ "$build_source" -eq 0 ]]; then
    linux_stage_tree "$arch" "$work/stage"
fi

cp "$pkgbuild_dir/PKGBUILD" "$work/pkgbuild/PKGBUILD"
if [[ "$build_source" -eq 1 ]]; then
    cp "$pkgbuild_dir/com.sigilnest.launcher.desktop" "$work/pkgbuild/"
    cp "$pkgbuild_dir/com.sigilnest.launcher.metainfo.xml" "$work/pkgbuild/"
fi
# makepkg reads pkgver/pkgrel from the PKGBUILD; rewrite the work copy so
# --version and SIGILNEST_PKGREL overrides match the requested artifact name.
sed -i -e "s|^pkgver=.*|pkgver=${archver}|" -e "s|^pkgrel=.*|pkgrel=${pkgrel}|" "$work/pkgbuild/PKGBUILD"

rootfs_fetch "$ARCH_ROOTFS_DISTRO" >/dev/null
arch_rootfs_sync "$work"

if [[ "$build_source" -eq 0 ]]; then
    arch_rootfs_install_packages "$work" fakeroot fontconfig hicolor-icon-theme
else
    arch_rootfs_install_packages "$work" \
        base-devel rust pkgconf \
        fontconfig freetype2 libxkbcommon wayland libx11 libxcursor libxrandr libxi mesa \
        hicolor-icon-theme
fi

# Use /build inside the rootfs (real directory staged from $work) so makepkg's
# .BUILDINFO records /build/... rather than /work/... paths.
rootfs_arch="$(rootfs_dir "$ARCH_ROOTFS_DISTRO")"
build_root="$rootfs_arch/build"
# Serialize /build staging across concurrent Arch builds on the shared rootfs
# cache (other agents may run build-arch.sh/test-arch.sh at the same time).
exec 8>"$rootfs_arch/.sigilnest-arch-build.lock"
flock 8
rm -rf "$build_root"
mkdir -p "$build_root/pkgbuild" "$build_root/out" "$build_root/src" "$build_root/build"
cp -a "$work/pkgbuild/." "$build_root/pkgbuild/"
if [[ "$build_source" -eq 0 ]]; then
    mkdir -p "$build_root/stage"
    cp -a "$work/stage/." "$build_root/stage/"
fi

makepkg_env=(
    --env "HOME=/home/tester"
    --env "PKGDEST=/build/out"
    --env "SRCDEST=/build/src"
    --env "BUILDDIR=/build/build"
    --env "PACKAGER=SigilNest Contributors <sigilnest@users.noreply.github.com>"
)
if [[ "$build_source" -eq 0 ]]; then
    makepkg_env+=(--env "SIGILNEST_STAGE=/build/stage")
fi
if [[ -n "${SOURCE_DATE_EPOCH:-}" ]]; then
    makepkg_env+=(--env "SOURCE_DATE_EPOCH=$SOURCE_DATE_EPOCH")
fi

linux_info "build" "makepkg $pkgname $archver-$pkgrel in $ARCH_ROOTFS_DISTRO rootfs"
if ! rootfs_run "$ARCH_ROOTFS_DISTRO" --uid 1000 --work "$work" --no-repo \
    "${makepkg_env[@]}" \
    -- bash -c 'cd /build/pkgbuild && makepkg --noconfirm --cleanbuild' \
    >"$work/makepkg.log" 2>&1; then
    tail -n 40 "$work/makepkg.log" >&2 || true
    rm -rf "$build_root"
    flock -u 8
    linux_die "makepkg failed" "see $work/makepkg.log"
fi

# Copy results out of the rootfs /build staging area and clean it up.
if [[ -d "$build_root/out" ]]; then
    cp -a "$build_root/out/." "$work/out/" 2>/dev/null || true
fi
if [[ -d "$build_root/src" ]]; then
    cp -a "$build_root/src/." "$work/src/" 2>/dev/null || true
fi
rm -rf "$build_root"
flock -u 8

built="$work/out/$artifact_base"
if [[ ! -f "$built" ]]; then
    built="$(find "$work/out" "$work/pkgbuild" -maxdepth 1 -type f -name '*.pkg.tar.zst' 2>/dev/null | LC_ALL=C sort | awk 'NR == 1 { print }')"
fi
if [[ -z "$built" || ! -f "$built" ]]; then
    tail -n 20 "$work/makepkg.log" >&2 || true
    linux_die "package artifact missing" "makepkg produced no .pkg.tar.zst under $work/out"
fi
built_base="$(basename "$built")"
if [[ "$built_base" != "$artifact_base" ]]; then
    linux_die "package name mismatch" "expected $artifact_base, makepkg produced $built_base"
fi

install -m 0644 "$built" "$artifact.tmp"
mv "$artifact.tmp" "$artifact"

# --- Package integrity verification (host side) ----------------------------
verify_dir="$work/verify"
rm -rf "$verify_dir"
mkdir -p "$verify_dir"

check_pass() {
    linux_pass "$1" "${2:-}"
}

check_fail() {
    linux_fail "$1" "${2:-}"
}

if zstd -dc "$artifact" | tar -xf - -C "$verify_dir"; then
    check_pass "package-archive" "zstd/tar extraction succeeded"
else
    check_fail "package-archive" "zstd/tar extraction failed"
fi

if [[ -f "$verify_dir/.PKGINFO" ]]; then
    check_pass "package-pkginfo" ".PKGINFO present"
    pkginfo() { awk -F' = ' -v k="$1" '$1 == k { print $2; exit }' "$verify_dir/.PKGINFO"; }
    pkginfo_all() { awk -F' = ' -v k="$1" '$1 == k { print $2 }' "$verify_dir/.PKGINFO"; }

    expect_pkginfo() {
        local key="$1" want="$2" got
        got="$(pkginfo "$key")"
        if [[ "$got" == "$want" ]]; then
            check_pass "pkginfo-$key" "$got"
        else
            check_fail "pkginfo-$key" "expected '$want', got '$got'"
        fi
    }
    expect_pkginfo pkgname "$pkgname"
    expect_pkginfo pkgver "${archver}-${pkgrel}"
    expect_pkginfo arch "$arch"
    expect_pkginfo license "GPL-3.0-only"
    expect_pkginfo url "https://sigilnest.com"
    if grep -q '^install = ' "$verify_dir/.PKGINFO"; then
        check_fail "pkginfo-install" "unexpected install scriptlet"
    else
        check_pass "pkginfo-install" "no install scriptlet"
    fi

    if [[ "$pkgname" == "sigilnest-bin" ]]; then
        expected_deps=('glibc>=2.35' 'fontconfig' 'hicolor-icon-theme')
    else
        expected_deps=('glibc' 'fontconfig' 'hicolor-icon-theme')
    fi
    dep_ok=1
    for dep in "${expected_deps[@]}"; do
        if ! grep -Fxq "depend = $dep" "$verify_dir/.PKGINFO"; then
            dep_ok=0
            check_fail "pkginfo-depend" "missing depend = $dep"
        fi
    done
    if [[ "$dep_ok" -eq 1 ]]; then
        check_pass "pkginfo-depends" "$(IFS=', '; echo "${expected_deps[*]}")"
    fi

    if [[ "$pkgname" == "sigilnest-bin" ]]; then
        if grep -Fxq 'provides = sigilnest' "$verify_dir/.PKGINFO" \
            && grep -Fxq 'conflict = sigilnest' "$verify_dir/.PKGINFO"; then
            check_pass "pkginfo-provides-conflicts" "provides sigilnest, conflicts sigilnest"
        else
            check_fail "pkginfo-provides-conflicts" "expected provides = sigilnest and conflict = sigilnest"
        fi
    else
        if grep -Fxq 'conflict = sigilnest-bin' "$verify_dir/.PKGINFO"; then
            check_pass "pkginfo-conflicts" "conflicts sigilnest-bin"
        else
            check_fail "pkginfo-conflicts" "expected conflict = sigilnest-bin"
        fi
    fi
else
    check_fail "package-pkginfo" ".PKGINFO missing from package"
fi

if [[ ! -e "$verify_dir/.INSTALL" ]]; then
    check_pass "package-no-install" "no .INSTALL scriptlet"
else
    check_fail "package-no-install" "unexpected .INSTALL scriptlet"
fi

if [[ -f "$verify_dir/.BUILDINFO" ]]; then
    if grep -q '/work/' "$verify_dir/.BUILDINFO"; then
        check_fail "package-buildinfo" ".BUILDINFO leaks /work paths"
    else
        check_pass "package-buildinfo" ".BUILDINFO uses sanitized /build paths"
    fi
fi

# Exact file set under /usr.
expected_files="$work/expected-files.txt"
{
    printf '%s\n' \
        'usr/bin/sigilnest' \
        'usr/share/applications/com.sigilnest.launcher.desktop' \
        'usr/share/metainfo/com.sigilnest.launcher.metainfo.xml' \
        'usr/share/icons/hicolor/scalable/apps/com.sigilnest.launcher.svg'
    for size in 16 24 32 48 64 128 256 512; do
        printf 'usr/share/icons/hicolor/%sx%s/apps/com.sigilnest.launcher.png\n' "$size" "$size"
    done
    if [[ "$pkgname" == "sigilnest-bin" ]]; then
        printf '%s\n' \
            'usr/bin/sigilnest-gui' \
            'usr/share/doc/sigilnest/LICENSE' \
            'usr/share/doc/sigilnest/README.md' \
            'usr/share/doc/sigilnest/THIRD-PARTY.md' \
            'usr/share/doc/sigilnest/LINUX.md'
    else
        printf '%s\n' \
            'usr/share/licenses/sigilnest/LICENSE' \
            'usr/share/doc/sigilnest/README.md'
        # The pinned release tag loads Rune sources from
        # /usr/share/sigilnest/rune; derive the exact list from the downloaded
        # source tarball when available.
        tarball="$(find "$work/src" -maxdepth 1 -type f -name 'sigilnest-*.tar.gz' 2>/dev/null | LC_ALL=C sort | awk 'NR == 1 { print }')"
        top=""
        if [[ -n "$tarball" && -f "$tarball" ]]; then
            top="$(tar -tzf "$tarball" | awk -F/ 'NR == 1 { print $1 }')"
            tar -tzf "$tarball" | awk -v top="${top}/" \
                '$0 ~ "^" top "rune/" && $0 !~ /\/$/ { sub("^" top, "usr/share/sigilnest/", $0); print }'
        else
            printf '%s\n' 'usr/share/sigilnest/rune/main.rn'
        fi
    fi
} | LC_ALL=C sort > "$expected_files"

actual_files="$work/actual-files.txt"
(cd "$verify_dir" && find usr -type f | LC_ALL=C sort) > "$actual_files"
if [[ "$pkgname" == "sigilnest" ]]; then
    # Future tags may add the thin GUI entrypoint and THIRD-PARTY.md.
    grep -v -x -e 'usr/bin/sigilnest-gui' -e 'usr/share/doc/sigilnest/THIRD-PARTY.md' \
        "$actual_files" > "$actual_files.filtered" || true
    actual_cmp="$actual_files.filtered"
else
    actual_cmp="$actual_files"
fi
if diff -u "$expected_files" "$actual_cmp" > "$work/files-diff.txt" 2>&1; then
    check_pass "package-files" "$(wc -l < "$actual_files" | tr -d '[:space:]') files match expected FHS layout"
else
    check_fail "package-files" "file list mismatch: $(head -n 8 "$work/files-diff.txt" | tr '\n' ' ' | cut -c1-300)"
fi

mode_failed=0
while IFS= read -r rel; do
    [[ -n "$rel" ]] || continue
    want="644"
    case "$rel" in
        usr/bin/sigilnest|usr/bin/sigilnest-gui) want="755" ;;
    esac
    got="$(stat -c '%a' "$verify_dir/$rel")"
    if [[ "$got" != "$want" ]]; then
        mode_failed=1
        check_fail "package-mode" "$rel mode $got (expected $want)"
    fi
done < "$actual_files"
if [[ "$mode_failed" -eq 0 ]]; then
    check_pass "package-modes" "binaries 755, data files 644"
fi

if [[ "$pkgname" == "sigilnest-bin" ]]; then
    hash_ok=1
    for bin in sigilnest sigilnest-gui; do
        want_hash="$(linux_sha256 "$stage/usr/bin/$bin")"
        got_hash="$(linux_sha256 "$verify_dir/usr/bin/$bin")"
        if [[ "$got_hash" != "$want_hash" ]]; then
            hash_ok=0
            check_fail "package-binary-hash" "$bin sha256 mismatch ($got_hash != $want_hash)"
        fi
    done
    if [[ "$hash_ok" -eq 1 ]]; then
        check_pass "package-binary-hash" "packaged binaries match staged tree byte-for-byte"
    fi
fi

sha="$(linux_sha256 "$artifact")"
arch_update_checksum "$checksum" "$artifact_base" "$sha"

linux_info "artifact" "$artifact ($(linux_file_size "$artifact") bytes, sha256 $sha)"
linux_info "checksum" "$checksum"
linux_summary
