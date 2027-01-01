#!/usr/bin/env bash
# Build a SigilNest AppImage (x86_64 or aarch64) from the shared staged tree.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/linux/common.sh
source "$script_dir/common.sh"
# shellcheck source=scripts/linux/lib/appimage-tools.sh
source "$script_dir/lib/appimage-tools.sh"

usage() {
    cat <<'EOF'
Usage: scripts/linux/build-appimage.sh [--arch <x86_64|aarch64>] [--help]

Builds dist/linux/out/SigilNest-<version>-linux-<arch>.AppImage plus its
sibling SigilNest-<version>-linux-<arch>-SHA256SUMS.txt from the shared staged
tree (Ubuntu 22.04 / glibc 2.35 baseline).

Options:
  --arch <arch>   Target architecture (default: host)
  --help          Show this help
EOF
}

arch_arg="host"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --arch) arch_arg="$2"; shift 2 ;;
        --arch=*) arch_arg="${1#*=}"; shift ;;
        --help|-h) usage; exit 0 ;;
        *) linux_die "unknown argument" "$1 (use --help)" ;;
    esac
done

if [[ "$arch_arg" == "host" ]]; then
    arch="${SIGILNEST_ARCH:-$(uname -m)}"
else
    arch="$arch_arg"
fi
case "$arch" in
    x86_64|amd64) arch="x86_64" ;;
    aarch64|arm64) arch="aarch64" ;;
    *) linux_die "unsupported architecture" "$arch (supported: x86_64, aarch64)" ;;
esac
host_arch="$(SIGILNEST_ARCH='' linux_arch)"
version="$(linux_version)"
out_dir="$(linux_out_dir)"
build_dir="$(linux_build_dir)"
artifact="$out_dir/SigilNest-${version}-linux-${arch}.AppImage"
sums="$out_dir/SigilNest-${version}-linux-${arch}-SHA256SUMS.txt"
appdir="$build_dir/appimage-${arch}/SigilNest.AppDir"

stage="$(linux_stage_root "$arch")"
if [[ "$arch" == "$host_arch" ]]; then
    stage="$(linux_ensure_stage "$arch")"
elif [[ ! -x "$stage/usr/bin/sigilnest" ]]; then
    linux_die "staged $arch binary missing" \
        "build the $arch stage on a native $arch runner (scripts/linux/build-linux.sh --arch $arch) before packaging"
fi
if [[ ! -x "$stage/usr/bin/sigilnest" ]]; then
    linux_die "staged binary missing" "$stage/usr/bin/sigilnest"
fi
if [[ ! -x "$stage/usr/bin/sigilnest-gui" ]]; then
    linux_die "staged GUI binary missing" "$stage/usr/bin/sigilnest-gui"
fi

build_info="$(linux_build_info_file "$arch")"
if [[ ! -f "$build_info" ]]; then
    linux_die "build info missing" "$build_info (run scripts/linux/build-linux.sh --arch $arch)"
fi
recorded_arch="$(awk -F= '$1 == "arch" { print $2; exit }' "$build_info")"
recorded_version="$(awk -F= '$1 == "version" { print $2; exit }' "$build_info")"
if [[ "$recorded_arch" != "$arch" ]]; then
    linux_die "build info mismatch" "$build_info records arch=$recorded_arch, expected $arch"
fi
if [[ -n "$recorded_version" && "$recorded_version" != "$version" ]]; then
    linux_die "version mismatch" "build info records $recorded_version, packaging $version"
fi

appimagetool_run="$(appimage_ensure_appimagetool "$host_arch")"
runtime_file="$(appimage_ensure_runtime "$arch")"

linux_info "appimage" "building $arch AppDir version=$version"

rm -rf -- "$appdir"
linux_stage_tree "$arch" "$appdir"

# Root AppImage metadata: AppRun, desktop entry, icons, docs, build info.
install -m 0755 "$(linux_repo_root)/packaging/linux/appimage/AppRun" "$appdir/AppRun"
install -m 0644 "$stage/usr/share/applications/com.sigilnest.launcher.desktop" \
    "$appdir/com.sigilnest.launcher.desktop"
install -m 0644 "$stage/usr/share/icons/hicolor/scalable/apps/com.sigilnest.launcher.svg" \
    "$appdir/com.sigilnest.launcher.svg"

icon_png=""
for size in 512 256 128 64 48 32 24 16; do
    candidate="$stage/usr/share/icons/hicolor/${size}x${size}/apps/com.sigilnest.launcher.png"
    if [[ -f "$candidate" ]]; then
        icon_png="$candidate"
        break
    fi
done
if [[ -z "$icon_png" ]]; then
    linux_die "PNG icon missing" "no hicolor PNG icon in $stage"
fi
install -m 0644 "$icon_png" "$appdir/com.sigilnest.launcher.png"
ln -sfn com.sigilnest.launcher.png "$appdir/.DirIcon"

install -m 0644 "$build_info" "$appdir/build-info.txt"
mkdir -p "$appdir/usr/share/doc/sigilnest"
install -m 0644 "$build_info" "$appdir/usr/share/doc/sigilnest/build-info.txt"
if [[ -f "$(linux_repo_root)/LICENSE" ]]; then
    install -m 0644 "$(linux_repo_root)/LICENSE" "$appdir/LICENSE"
fi
if [[ -f "$(linux_repo_root)/THIRD-PARTY.md" ]]; then
    install -m 0644 "$(linux_repo_root)/THIRD-PARTY.md" "$appdir/THIRD-PARTY.md"
fi

if [[ ! -f "$appdir/usr/share/doc/sigilnest/LICENSE" || ! -f "$appdir/usr/share/doc/sigilnest/THIRD-PARTY.md" ]]; then
    linux_die "documentation missing" "LICENSE or THIRD-PARTY.md missing from staged docs"
fi
if [[ ! -f "$appdir/usr/share/metainfo/com.sigilnest.launcher.metainfo.xml" ]]; then
    linux_die "metainfo missing" "$appdir/usr/share/metainfo/com.sigilnest.launcher.metainfo.xml"
fi

if linux_have desktop-file-validate; then
    if ! desktop-file-validate "$appdir/com.sigilnest.launcher.desktop"; then
        linux_die "desktop entry invalid" "$appdir/com.sigilnest.launcher.desktop"
    fi
fi

mkdir -p "$out_dir"
tmp_artifact="$(mktemp "$out_dir/.SigilNest-appimage.XXXXXX")"
cleanup_tmp() {
    rm -f -- "$tmp_artifact"
}
trap cleanup_tmp EXIT

linux_info "appimage" "running appimagetool $APPIMAGE_APPIMAGETOOL_VERSION with type2-runtime $APPIMAGE_RUNTIME_VERSION"
if [[ -n "${SOURCE_DATE_EPOCH:-}" ]]; then
    export SOURCE_DATE_EPOCH
fi
if ! ARCH="$arch" "$appimagetool_run" --no-appstream --runtime-file "$runtime_file" \
    "$appdir" "$tmp_artifact"; then
    rm -f -- "$tmp_artifact"
    linux_die "appimagetool failed" "could not build $artifact"
fi
chmod 0755 "$tmp_artifact"
mv -f -- "$tmp_artifact" "$artifact"
trap - EXIT

sha="$(linux_sha256 "$artifact")"
size="$(linux_file_size "$artifact")"
sums="$(linux_merge_checksum "$out_dir" "$artifact")"

linux_info "appimage artifact" "$artifact (size=$size sha256=$sha)"
linux_info "appimage checksum" "$sums"
printf '%s\n' "$artifact"
