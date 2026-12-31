#!/usr/bin/env bash
# Build a Debian-compatible .deb package for SigilNest from the shared staged tree.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/linux/common.sh
source "$script_dir/common.sh"
# shellcheck source=scripts/linux/lib/rootfs.sh
source "$script_dir/lib/rootfs.sh"

usage() {
    cat <<'EOF'
Usage: scripts/linux/build-deb.sh [--arch <x86_64|aarch64|host>] [--output-dir <dir>] [--version <version>] [--help]

Options:
  --arch <arch>        Target architecture (default: host)
  --output-dir <dir>   Artifact output directory (default: dist/linux/out)
  --version <version>  Override package version (sets SIGILNEST_VERSION)
  --help               Show this help

Builds sigilnest_<debversion>_<debarch>.deb with dpkg-deb inside the Ubuntu
22.04 rootfs harness and writes a sibling
SigilNest-<version>-linux-<arch>-SHA256SUMS.txt checksum file.
EOF
}

arch_arg=""
output_dir=""
version_arg=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --arch) arch_arg="$2"; shift 2 ;;
        --arch=*) arch_arg="${1#*=}"; shift ;;
        --output-dir) output_dir="$2"; shift 2 ;;
        --output-dir=*) output_dir="${1#*=}"; shift ;;
        --version) version_arg="$2"; shift 2 ;;
        --version=*) version_arg="${1#*=}"; shift ;;
        --help|-h) usage; exit 0 ;;
        *) linux_die "unknown argument" "$1 (use --help)" ;;
    esac
done

if [[ -n "$arch_arg" && "$arch_arg" != "host" ]]; then
    export SIGILNEST_ARCH="$arch_arg"
fi
arch="$(linux_arch)"
debarch="$(linux_deb_arch)"

if [[ -n "$version_arg" ]]; then
    export SIGILNEST_VERSION="$version_arg"
fi
version="$(linux_version)"
debversion="$(linux_version_deb)"

stage="$(linux_stage_root "$arch")"
if [[ ! -x "$stage/usr/bin/sigilnest" ]]; then
    linux_die "staged binary missing" "run scripts/linux/build-linux.sh --arch $arch first"
fi
if [[ ! -x "$stage/usr/bin/sigilnest-gui" ]]; then
    linux_die "staged GUI binary missing" "$stage/usr/bin/sigilnest-gui (run scripts/linux/build-linux.sh --arch $arch first)"
fi

repo="$(linux_repo_root)"
if [[ ! -f "$repo/packaging/linux/debian/copyright" || ! -f "$repo/packaging/linux/debian/control.in" ]]; then
    linux_die "Debian packaging metadata missing" "$repo/packaging/linux/debian"
fi

out_dir="${output_dir:-$(linux_out_dir)}"
mkdir -p "$out_dir"
artifact="$out_dir/sigilnest_${debversion}_${debarch}.deb"
checksum="$out_dir/SigilNest-${version}-linux-${arch}-SHA256SUMS.txt"

work="$(linux_build_dir)/deb/$arch"
rm -rf "$work"
mkdir -p "$work"
pkgroot="$work/pkgroot"
linux_stage_tree "$arch" "$pkgroot"

install -m 0644 "$repo/packaging/linux/debian/copyright" \
    "$pkgroot/usr/share/doc/sigilnest/copyright"

changelog_date="$(LC_ALL=C date -u -R -d "@${SOURCE_DATE_EPOCH:-$(date +%s)}")"
{
    printf 'sigilnest (%s) unstable; urgency=medium\n\n' "$debversion"
    printf '  * Release %s.\n\n' "$version"
    printf ' -- SigilNest Contributors <sigilnest@users.noreply.github.com>  %s\n' "$changelog_date"
} > "$work/changelog"
# The Debian version has no Debian revision, so this is a native package and
# lintian expects changelog.gz rather than changelog.Debian.gz.
gzip -n -9 -c "$work/changelog" > "$pkgroot/usr/share/doc/sigilnest/changelog.gz"

mkdir -p "$pkgroot/usr/share/man/man1" "$pkgroot/usr/share/lintian/overrides"
gzip -n -9 -c "$repo/packaging/linux/debian/man/sigilnest.1" > "$pkgroot/usr/share/man/man1/sigilnest.1.gz"
gzip -n -9 -c "$repo/packaging/linux/debian/man/sigilnest-gui.1" > "$pkgroot/usr/share/man/man1/sigilnest-gui.1.gz"
install -m 0644 "$repo/packaging/linux/debian/lintian-overrides" \
    "$pkgroot/usr/share/lintian/overrides/sigilnest"

# Normalize modes: directories 0755, files 0644, executables 0755.
find "$pkgroot" -type d -exec chmod 0755 {} +
find "$pkgroot" -type f -exec chmod 0644 {} +
chmod 0755 "$pkgroot/usr/bin/sigilnest" "$pkgroot/usr/bin/sigilnest-gui"

if [[ -n "${SOURCE_DATE_EPOCH:-}" ]]; then
    find "$pkgroot" -exec touch -h -d "@${SOURCE_DATE_EPOCH}" {} +
fi

installed_size="$(du -sk "$pkgroot" | awk '{print $1}')"

rootfs_fetch ubuntu2204 >/dev/null

rootfs_log="$work/rootfs.log"

# Install build/validation tools inside the Ubuntu 22.04 rootfs only.
if ! rootfs_run ubuntu2204 --work "$work" --no-repo -- bash -c '
    set -euo pipefail
    export DEBIAN_FRONTEND=noninteractive
    missing=0
    for c in dpkg-deb dpkg-shlibdeps desktop-file-validate appstreamcli readelf ldd; do
        command -v "$c" >/dev/null 2>&1 || missing=1
    done
    for pkg in libfontconfig1 libfreetype6; do
        dpkg-query -W -f="\${Status}" "$pkg" 2>/dev/null | grep -q "install ok installed" || missing=1
    done
    if [[ "$missing" -eq 1 ]]; then
        # fontconfig-config postinst chowns this directory to root:staff, which
        # is unmapped in the unprivileged rootfs; pre-creating it skips chown.
        mkdir -p /usr/local/share/fonts
        apt-get -o APT::Sandbox::User=root update -qq
        apt-get -o APT::Sandbox::User=root install -y -qq --no-install-recommends \
            dpkg-dev binutils file desktop-file-utils appstream \
            libfontconfig1 libfreetype6 >/dev/null
        dpkg --configure -a >/dev/null 2>&1 || true
    fi
' >"$rootfs_log" 2>&1; then
    linux_die "build rootfs setup failed" "could not install packaging tools in ubuntu2204 rootfs (see $rootfs_log)"
fi

# Lintian depends on man-db, whose archive contains non-root group ownership
# that the unprivileged rootfs cannot chown. Download the dependency closure
# without installing it, then extract it with host tar --no-same-owner so all
# files remain root:root inside the rootfs.
rootfs="$(rootfs_dir ubuntu2204)"
if [[ ! -x "$rootfs/usr/bin/lintian" ]]; then
    mkdir -p "$work/lintian-debs/partial"
    if rootfs_run ubuntu2204 --work "$work" --no-repo -- bash -c '
        set -euo pipefail
        export DEBIAN_FRONTEND=noninteractive
        apt-get -o APT::Sandbox::User=root -o Dir::Cache::archives=/work/lintian-debs \
            --download-only --no-upgrade install -y --no-install-recommends lintian >/dev/null
    ' >"$work/lintian-download.log" 2>&1 && linux_have ar && linux_have tar; then
        for deb in "$work"/lintian-debs/*.deb; do
            [[ -f "$deb" ]] || continue
            member="$(ar t "$deb" 2>/dev/null | grep '^data\.tar' | head -n 1 || true)"
            case "$member" in
                data.tar.xz) ar p "$deb" "$member" | tar -xJ --no-same-owner --keep-directory-symlink -C "$rootfs" ;;
                data.tar.gz) ar p "$deb" "$member" | tar -xz --no-same-owner --keep-directory-symlink -C "$rootfs" ;;
                data.tar) ar p "$deb" "$member" | tar -x --no-same-owner --keep-directory-symlink -C "$rootfs" ;;
                data.tar.zst) ar p "$deb" "$member" | zstd -dc | tar -x --no-same-owner --keep-directory-symlink -C "$rootfs" ;;
                *) linux_warn "lintian-extract" "unknown data member in $deb" ;;
            esac
        done
    else
        linux_warn "lintian" "could not prepare lintian in ubuntu2204 rootfs (see $work/lintian-download.log)"
    fi
fi

# Prepare a minimal debian/ tree so dpkg-shlibdeps can compute shared-library deps.
mkdir -p "$work/shlibdeps/debian"
cat > "$work/shlibdeps/debian/control" <<EOF
Source: sigilnest
Section: games
Priority: optional
Maintainer: SigilNest Contributors <sigilnest@users.noreply.github.com>
Standards-Version: 4.6.2

Package: sigilnest
Architecture: $debarch
Depends: \${shlibs:Depends}
Description: Open-source cross-platform Minecraft launcher
 SigilNest launcher.
EOF
cat > "$work/shlibdeps/debian/changelog" <<EOF
sigilnest ($debversion) unstable; urgency=medium

  * Package build.

 -- SigilNest Contributors <sigilnest@users.noreply.github.com>  $changelog_date
EOF

if ! rootfs_run ubuntu2204 --work "$work" --no-repo -- bash -c '
    set -uo pipefail
    cd /work/shlibdeps
    if dpkg-shlibdeps -O /work/pkgroot/usr/bin/sigilnest /work/pkgroot/usr/bin/sigilnest-gui \
        > /work/shlibdeps.out 2> /work/shlibdeps.err; then
        exit 0
    fi
    exit 1
' >"$work/shlibdeps.log" 2>&1; then
    linux_warn "dpkg-shlibdeps" "failed in ubuntu2204 rootfs; using explicit minimum dependencies"
fi

deps=""
if [[ -f "$work/shlibdeps.out" ]]; then
    deps="$(sed -n 's/^shlibs:Depends=//p' "$work/shlibdeps.out" | head -n 1)"
fi
if [[ -z "$deps" ]]; then
    deps="libc6 (>= 2.35), libfontconfig1, libfreetype6, libgcc-s1"
    linux_warn "dependencies" "dpkg-shlibdeps unavailable or empty; using explicit minimum dependencies"
else
    linux_info "dependencies" "dpkg-shlibdeps: $deps"
fi

mkdir -p "$pkgroot/DEBIAN"
sed \
    -e "s|@DEBVERSION@|$debversion|g" \
    -e "s|@DEBARCH@|$debarch|g" \
    -e "s|@INSTALLED_SIZE@|$installed_size|g" \
    -e "s|@DEPENDS@|$deps|g" \
    "$repo/packaging/linux/debian/control.in" > "$pkgroot/DEBIAN/control"
chmod 0644 "$pkgroot/DEBIAN/control"
chmod 0755 "$pkgroot/DEBIAN"

(
    cd "$pkgroot"
    find . -type f ! -path './DEBIAN/*' -print | LC_ALL=C sort | sed 's|^\./||' | while IFS= read -r file; do
        printf '%s  %s\n' "$(md5sum "$file" | awk '{print $1}')" "$file"
    done
) > "$pkgroot/DEBIAN/md5sums"
chmod 0644 "$pkgroot/DEBIAN/md5sums"

# Build the .deb inside the Ubuntu 22.04 rootfs with dpkg-deb.
rm -f "$work/out.deb"
if ! rootfs_run ubuntu2204 --work "$work" --no-repo -- bash -c '
    set -euo pipefail
    dpkg-deb --root-owner-group --build /work/pkgroot /work/out.deb
' >"$work/dpkg-deb.log" 2>&1; then
    linux_die "dpkg-deb build failed" "see $work/dpkg-deb.log"
fi

# Write validation script executed inside the rootfs.
cat > "$work/validate.sh" <<'VEOF'
#!/bin/bash
set -uo pipefail
out=/work/validate.out
: > "$out"
emit() {
    local line
    line="$(printf '%s|%s|%s' "$1" "$2" "${3:-}")"
    printf '%s\n' "$line"
    printf '%s\n' "$line" >> "$out"
}
deb=/work/out.deb
expected_version="${EXPECTED_DEBVERSION:?}"
expected_arch="${EXPECTED_DEBARCH:?}"

if dpkg-deb -I "$deb" >/work/dpkg-I.txt 2>&1; then
    emit PASS "dpkg-deb -I" "control archive readable"
else
    emit FAIL "dpkg-deb -I" "could not read control archive"
fi
if dpkg-deb -c "$deb" >/work/dpkg-c.txt 2>&1; then
    emit PASS "dpkg-deb -c" "data archive readable"
else
    emit FAIL "dpkg-deb -c" "could not list data archive"
fi

check_field() {
    local field="$1" want="$2" actual
    actual="$(dpkg-deb -f "$deb" "$field" 2>/dev/null || true)"
    if [[ "$actual" == "$want" ]]; then
        emit PASS "control-$field" "$actual"
    else
        emit FAIL "control-$field" "expected '$want', got '$actual'"
    fi
}
check_field Package "sigilnest"
check_field Version "$expected_version"
check_field Architecture "$expected_arch"
check_field Maintainer "SigilNest Contributors <sigilnest@users.noreply.github.com>"
check_field Section "games"
check_field Priority "optional"
check_field Homepage "https://sigilnest.com"

isize="$(dpkg-deb -f "$deb" Installed-Size 2>/dev/null || true)"
if [[ "$isize" =~ ^[0-9]+$ && "$isize" -gt 0 ]]; then
    emit PASS "control-Installed-Size" "$isize KiB"
else
    emit FAIL "control-Installed-Size" "invalid value '$isize'"
fi
depends="$(dpkg-deb -f "$deb" Depends 2>/dev/null || true)"
if [[ -n "$depends" ]]; then
    emit PASS "control-Depends" "$depends"
else
    emit FAIL "control-Depends" "empty"
fi
description="$(dpkg-deb -f "$deb" Description 2>/dev/null || true)"
if [[ "$description" == *"SigilNest"* ]]; then
    emit PASS "control-Description" "present"
else
    emit FAIL "control-Description" "missing SigilNest text"
fi

# Control archive must contain only control and md5sums (no conffiles/scripts).
ctrl="$(mktemp -d /tmp/sigilnest-ctrl.XXXXXX)"
rm -rf "$ctrl"
mkdir -p "$ctrl"
dpkg-deb -e "$deb" "$ctrl"
ctrl_files="$(cd "$ctrl" && find . -mindepth 1 -maxdepth 1 -printf '%f\n' | LC_ALL=C sort | tr '\n' ' ' | sed 's/[[:space:]]*$//')"
if [[ "$ctrl_files" == "control md5sums" ]]; then
    emit PASS "control-archive-files" "control md5sums"
else
    emit FAIL "control-archive-files" "unexpected control files: $ctrl_files"
fi
for bad in conffiles preinst postinst prerm postrm config triggers; do
    if [[ -e "$ctrl/$bad" ]]; then
        emit FAIL "no-$bad" "unexpected $bad in control archive"
    fi
done
rm -rf "$ctrl"

# Data archive ownership and content checks.
if awk '{ if ($2 != "root/root") exit 1 }' /work/dpkg-c.txt; then
    emit PASS "file-ownership" "all archive entries owned root/root"
else
    emit FAIL "file-ownership" "non-root ownership found in dpkg-deb -c"
fi
if awk '{ if (substr($1,4,1) ~ /[sS]/ || substr($1,7,1) ~ /[sS]/) exit 1 }' /work/dpkg-c.txt; then
    emit PASS "no-setuid" "no setuid/setgid entries"
else
    emit FAIL "no-setuid" "setuid/setgid entry found"
fi

data="$(mktemp -d /tmp/sigilnest-data.XXXXXX)"
rm -rf "$data"
mkdir -p "$data"
dpkg-deb -x "$deb" "$data"
check_path() {
    local rel="$1" want_mode="$2"
    local path="$data/$rel" mode owner
    if [[ ! -f "$path" ]]; then
        emit FAIL "path-$rel" "missing"
        return
    fi
    mode="$(stat -c '%a' "$path")"
    owner="$(stat -c '%U:%G' "$path")"
    if [[ "$mode" == "$want_mode" && "$owner" == "root:root" ]]; then
        emit PASS "path-$rel" "mode $mode owner $owner"
    else
        emit FAIL "path-$rel" "mode $mode owner $owner (expected $want_mode root:root)"
    fi
}
check_path "usr/bin/sigilnest" "755"
check_path "usr/bin/sigilnest-gui" "755"
check_path "usr/share/applications/com.sigilnest.launcher.desktop" "644"
check_path "usr/share/metainfo/com.sigilnest.launcher.metainfo.xml" "644"
check_path "usr/share/icons/hicolor/scalable/apps/com.sigilnest.launcher.svg" "644"
check_path "usr/share/doc/sigilnest/LICENSE" "644"
check_path "usr/share/doc/sigilnest/THIRD-PARTY.md" "644"
check_path "usr/share/doc/sigilnest/copyright" "644"
check_path "usr/share/doc/sigilnest/changelog.gz" "644"
check_path "usr/share/man/man1/sigilnest.1.gz" "644"
check_path "usr/share/man/man1/sigilnest-gui.1.gz" "644"
check_path "usr/share/lintian/overrides/sigilnest" "644"
if compgen -G "$data/usr/share/icons/hicolor/*/apps/com.sigilnest.launcher.png" >/dev/null; then
    png_ok=1
    for png in "$data"/usr/share/icons/hicolor/*/apps/com.sigilnest.launcher.png; do
        [[ "$(stat -c '%a' "$png")" == "644" && "$(stat -c '%U:%G' "$png")" == "root:root" ]] || png_ok=0
    done
    if [[ "$png_ok" -eq 1 ]]; then
        emit PASS "icons-png" "$(find "$data/usr/share/icons/hicolor" -name 'com.sigilnest.launcher.png' | wc -l) PNG icons mode 644 root:root"
    else
        emit FAIL "icons-png" "PNG icon mode/ownership mismatch"
    fi
else
    emit FAIL "icons-png" "no hicolor PNG icons installed"
fi
if gzip -t "$data/usr/share/doc/sigilnest/changelog.gz" 2>/dev/null; then
    emit PASS "changelog-gzip" "changelog.gz valid"
else
    emit FAIL "changelog-gzip" "changelog.gz invalid"
fi
if grep -q '^Format: https://www.debian.org/doc/packaging-manuals/copyright-format/1.0/' "$data/usr/share/doc/sigilnest/copyright" \
    && grep -q '^License: GPL-3.0-only' "$data/usr/share/doc/sigilnest/copyright"; then
    emit PASS "copyright-dep5" "machine-readable copyright with GPL-3.0-only"
else
    emit FAIL "copyright-dep5" "copyright not DEP-5/GPL-3.0-only"
fi

# Runtime library resolution inside the baseline rootfs.
for bin in sigilnest sigilnest-gui; do
    ldd_out="$(ldd "$data/usr/bin/$bin" 2>&1 || true)"
    if grep -q 'not found' <<<"$ldd_out"; then
        emit FAIL "ldd-$bin" "unresolved shared library: $(grep 'not found' <<<"$ldd_out" | head -n 1)"
    else
        emit PASS "ldd-$bin" "all shared libraries resolved"
        emit INFO "ldd-$bin-libs" "$(awk '{print $1}' <<<"$ldd_out" | grep -v '^linux-vdso' | tr '\n' ' ' | sed 's/[[:space:]]*$//')"
    fi
done

# Desktop and AppStream validation where tools are available in the rootfs.
desktop="$data/usr/share/applications/com.sigilnest.launcher.desktop"
if command -v desktop-file-validate >/dev/null 2>&1; then
    if desktop-file-validate "$desktop" >/work/desktop-validate.log 2>&1; then
        emit PASS "desktop-file-validate" "desktop entry valid"
    else
        emit FAIL "desktop-file-validate" "$(tr '\n' ' ' </work/desktop-validate.log)"
    fi
else
    emit SKIP "desktop-file-validate" "tool not installed in ubuntu2204 rootfs"
fi
metainfo="$data/usr/share/metainfo/com.sigilnest.launcher.metainfo.xml"
if command -v appstreamcli >/dev/null 2>&1; then
    if appstreamcli validate --no-net "$metainfo" >/work/appstream-validate.log 2>&1; then
        emit PASS "appstreamcli validate" "metainfo valid"
    else
        emit FAIL "appstreamcli validate" "$(tr '\n' ' ' </work/appstream-validate.log | cut -c1-400)"
    fi
else
    emit SKIP "appstreamcli validate" "tool not installed in ubuntu2204 rootfs"
fi

# Lintian validation.
if command -v lintian >/dev/null 2>&1; then
    lintian --no-tag-display-limit --profile debian "$deb" >/work/lintian.out 2>&1
    lrc=$?
    errors="$(grep -c '^E:' /work/lintian.out || true)"
    warnings="$(grep -c '^W:' /work/lintian.out || true)"
    if [[ "$errors" -eq 0 ]]; then
        emit PASS "lintian" "no errors, $warnings warning(s)"
        if [[ "$warnings" -gt 0 ]]; then
            emit INFO "lintian-tags" "$(grep '^[WE]:' /work/lintian.out | sed 's/^\([EW]\): sigilnest: /\1 /' | tr '\n' ';' | cut -c1-500)"
        fi
    else
        emit FAIL "lintian" "$errors error(s), $warnings warning(s): $(grep '^E:' /work/lintian.out | tr '\n' ';' | cut -c1-400)"
    fi
    if [[ "$lrc" -gt 1 && "$errors" -eq 0 ]]; then
        emit FAIL "lintian-exit" "lintian exited $lrc"
    fi
else
    emit SKIP "lintian" "tool not installed in ubuntu2204 rootfs"
fi
rm -rf "$data"
VEOF
chmod 0755 "$work/validate.sh"

if ! rootfs_run ubuntu2204 --work "$work" --no-repo \
    --env "EXPECTED_DEBVERSION=$debversion" \
    --env "EXPECTED_DEBARCH=$debarch" \
    -- bash /work/validate.sh >"$work/validate-run.log" 2>&1; then
    linux_warn "validation-run" "rootfs validation exited non-zero; see $work/validate-run.log"
fi

if [[ ! -f "$work/validate.out" ]]; then
    linux_die "validation output missing" "see $work/validate-run.log"
fi
while IFS='|' read -r status name detail; do
    [[ -z "$status" ]] && continue
    case "$status" in
        PASS) linux_pass "$name" "$detail" ;;
        FAIL) linux_fail "$name" "$detail" ;;
        SKIP) linux_skip "$name" "$detail" ;;
        INFO) linux_info "$name" "$detail" ;;
        *) printf '%s|%s|%s\n' "$status" "$name" "$detail" ;;
    esac
done < "$work/validate.out"

if [[ "$LINUX_FAIL_COUNT" -gt 0 ]]; then
    linux_summary || true
    exit 1
fi

cp "$work/out.deb" "$artifact.tmp"
mv "$artifact.tmp" "$artifact"

# Sibling checksum file (flock + atomic merge, preserves other formats).
sha="$(linux_sha256 "$artifact")"
checksum="$(linux_merge_checksum "$out_dir" "$artifact")"

linux_info "artifact" "$artifact ($(linux_file_size "$artifact") bytes, sha256 $sha)"
linux_info "checksum" "$checksum"
linux_summary
