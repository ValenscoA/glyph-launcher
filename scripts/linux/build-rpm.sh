#!/usr/bin/env bash
# Build a native .rpm package for SigilNest from the shared staged tree.
#
# The package is assembled by rpmbuild inside a clean Fedora 45 rootfs harness
# (scripts/linux/lib/rootfs.sh). No binaries are rebuilt here.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/linux/common.sh
source "$script_dir/common.sh"
# shellcheck source=scripts/linux/lib/rootfs.sh
source "$script_dir/lib/rootfs.sh"

usage() {
    cat <<'EOF'
Usage: scripts/linux/build-rpm.sh [--arch <x86_64|aarch64|host>] [--output-dir <dir>] [--version <version>] [--help]

Options:
  --arch <arch>        Target architecture (default: host)
  --output-dir <dir>   Artifact output directory (default: dist/linux/out)
  --version <version>  Override upstream version (sets SIGILNEST_VERSION)
  --help               Show this help

Builds sigilnest-<rpmversion>-<pkgrel>.<rpmarch>.rpm with rpmbuild inside the
Fedora 45 rootfs harness and writes a sibling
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
# Validate before capturing linux_arch: its linux_die message would otherwise
# be captured by the command substitution and lost.
case "${SIGILNEST_ARCH:-$(uname -m)}" in
    x86_64|amd64|aarch64|arm64) ;;
    *) linux_die "unsupported architecture" "${SIGILNEST_ARCH:-$(uname -m)} (supported: x86_64, aarch64)" ;;
esac
arch="$(linux_arch)"
rpmarch="$(linux_rpm_arch)"

if [[ -n "$version_arg" ]]; then
    export SIGILNEST_VERSION="$version_arg"
fi
version="$(linux_version)"
rpmversion="$(linux_version_rpm)"
pkgrel="$(linux_pkgrel)"

stage="$(linux_stage_root "$arch")"
if [[ ! -x "$stage/usr/bin/sigilnest" ]]; then
    linux_die "staged binary missing" "run scripts/linux/build-linux.sh --arch $arch first"
fi
if [[ ! -x "$stage/usr/bin/sigilnest-gui" ]]; then
    linux_die "staged GUI entrypoint missing" "$stage/usr/bin/sigilnest-gui"
fi

repo="$(linux_repo_root)"
spec="$repo/packaging/linux/rpm/sigilnest.spec"
if [[ ! -f "$spec" ]]; then
    linux_die "RPM spec missing" "$spec"
fi

out_dir="${output_dir:-$(linux_out_dir)}"
mkdir -p "$out_dir"
artifact_base="sigilnest-${rpmversion}-${pkgrel}.${rpmarch}.rpm"
artifact="$out_dir/$artifact_base"
checksum="$out_dir/SigilNest-${version}-linux-${arch}-SHA256SUMS.txt"

# Fedora container images ship /usr/bin, /usr/lib and /usr/lib64 as mode 0555.
# The unprivileged bwrap namespace has no CAP_DAC_OVERRIDE, so dnf/rpm cannot
# unpack packages into those directories until the rootfs owner adds write
# permission. This only touches directories in our local rootfs cache.
rpm_ensure_writable_dirs() {
    local rootfs
    rootfs="$(rootfs_dir "$1")"
    find "$rootfs" -type d ! -perm -u+w -exec chmod u+w {} + 2>/dev/null || true
}

# Fedora 45 is the packaging toolchain rootfs (rpmbuild, rpmlint).
build_distro="fedora45"
rootfs_fetch "$build_distro" >/dev/null
rpm_ensure_writable_dirs "$build_distro"

work="$(linux_build_dir)/rpm/$arch"
rm -rf "$work"
mkdir -p "$work/stage" "$work/home"
linux_stage_tree "$arch" "$work/stage"

# Install rpm-build (and the add-determinism/linkdupes brp helpers that
# Fedora's rpm macros invoke) inside the rootfs if it does not already have them.
if ! rootfs_run "$build_distro" --work "$work" --no-repo -- \
    bash -c 'set -euo pipefail; rpm -q rpm-build add-determinism linkdupes >/dev/null 2>&1' >/dev/null 2>&1; then
    linux_info "rpm-build" "installing rpm-build, add-determinism and linkdupes in $build_distro rootfs"
    if ! rootfs_run "$build_distro" --work "$work" --no-repo -- bash -c '
        set -euo pipefail
        dnf install -y --setopt=install_weak_deps=False rpm-build add-determinism linkdupes >/work/dnf-rpm-build.log 2>&1
    ' >"$work/dnf-rpm-build-run.log" 2>&1; then
        tail -n 30 "$work/dnf-rpm-build.log" >&2 || true
        linux_die "rpm-build install failed" "see $work/dnf-rpm-build.log"
    fi
fi

cat > "$work/run-rpmbuild.sh" <<'SCRIPT'
#!/bin/bash
set -euo pipefail
export HOME=/work/home
topdir=/work/rpmbuild
rm -rf "$topdir"
mkdir -p "$topdir"/{BUILD,BUILDROOT,RPMS,SOURCES,SPECS,SRPMS}
cp /work/sigilnest.spec "$topdir/SPECS/sigilnest.spec"

extra=()
if [[ -n "${SOURCE_DATE_EPOCH:-}" ]]; then
    extra+=(--define "clamp_mtime_to_source_date_epoch 1")
    extra+=(--define "use_source_date_epoch_as_buildtime 1")
fi

rpmbuild -bb \
    --define "_topdir $topdir" \
    --define "sigilnest_stage /work/stage" \
    --define "sigilnest_version ${SIGILNEST_RPMVERSION}" \
    --define "sigilnest_release ${SIGILNEST_PKGREL}" \
    --define "sigilnest_arch ${SIGILNEST_RPMARCH}" \
    --target "${SIGILNEST_RPMARCH}" \
    "${extra[@]}" \
    "$topdir/SPECS/sigilnest.spec"
SCRIPT
chmod 0755 "$work/run-rpmbuild.sh"
cp "$spec" "$work/sigilnest.spec"

sde_env=()
if [[ -n "${SOURCE_DATE_EPOCH:-}" ]]; then
    sde_env=(--env "SOURCE_DATE_EPOCH=$SOURCE_DATE_EPOCH")
fi

if ! rootfs_run "$build_distro" --work "$work" --no-repo \
    --env "SIGILNEST_RPMVERSION=$rpmversion" \
    --env "SIGILNEST_PKGREL=$pkgrel" \
    --env "SIGILNEST_RPMARCH=$rpmarch" \
    "${sde_env[@]}" \
    -- bash /work/run-rpmbuild.sh >"$work/rpmbuild.log" 2>&1; then
    tail -n 40 "$work/rpmbuild.log" >&2 || true
    linux_die "rpmbuild failed" "see $work/rpmbuild.log"
fi

built="$work/rpmbuild/RPMS/$rpmarch/$artifact_base"
if [[ ! -f "$built" ]]; then
    # rpmbuild may normalise the filename; fall back to the only RPM produced.
    built="$(find "$work/rpmbuild/RPMS" -type f -name '*.rpm' | head -n 1)"
fi
if [[ -z "$built" || ! -f "$built" ]]; then
    linux_die "RPM artifact missing" "rpmbuild produced no package under $work/rpmbuild/RPMS"
fi

install -m 0644 "$built" "$artifact.tmp"
mv "$artifact.tmp" "$artifact"

# Sibling checksum file (flock + atomic merge, preserves other formats).
sha="$(linux_sha256 "$artifact")"
checksum="$(linux_merge_checksum "$out_dir" "$artifact")"

linux_info "artifact" "$artifact ($(linux_file_size "$artifact") bytes, sha256 $sha)"
linux_info "checksum" "$checksum"
linux_summary
