#!/usr/bin/env bash
# Build the SigilNest Linux release binaries into the shared staged tree.
#
# Default: build inside an isolated Ubuntu 22.04 (glibc 2.35) rootfs with Rust
# 1.101.0 so packages run on Debian 12+, Ubuntu 22.04+, Fedora and Arch.
# `--baseline host` is a development shortcut only (host glibc floor).
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/linux/common.sh
source "$script_dir/common.sh"
# shellcheck source=scripts/linux/lib/rootfs.sh
source "$script_dir/lib/rootfs.sh"

usage() {
    cat <<'EOF'
Usage: scripts/linux/build-linux.sh [--arch <x86_64|aarch64|host>] [--baseline <ubuntu2204|host>] [--force] [--help]

Options:
  --arch <arch>       Target architecture (default: host)
  --baseline <name>   Build baseline: ubuntu2204 (default, glibc 2.35) or host
  --force             Rebuild even if the staged binary is current
  --help              Show this help
EOF
}

arch_arg="host"
baseline="ubuntu2204"
force=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --arch) arch_arg="$2"; shift 2 ;;
        --arch=*) arch_arg="${1#*=}"; shift ;;
        --baseline) baseline="$2"; shift 2 ;;
        --baseline=*) baseline="${1#*=}"; shift ;;
        --force) force=1; shift ;;
        --help|-h) usage; exit 0 ;;
        *) linux_die "unknown argument" "$1 (use --help)" ;;
    esac
done

if [[ "$arch_arg" == "host" ]]; then
    arch="$(linux_arch)"
else
    SIGILNEST_ARCH="$arch_arg" arch="$(SIGILNEST_ARCH="$arch_arg" linux_arch)"
fi
target="$(SIGILNEST_ARCH="$arch" linux_target)"
host_arch="$(linux_arch)"
version="$(linux_version)"
commit="$(linux_commit_describe)"
build_utc="$(linux_build_utc)"
rust_version="1.101.0"
stage="$(linux_stage_root "$arch")"
build_info="$(linux_build_info_file "$arch")"

if [[ "$arch" != "$host_arch" ]]; then
    linux_die "architecture mismatch" "cannot build $arch on $host_arch; use a native $arch runner"
fi

if [[ "$baseline" != "ubuntu2204" && "$baseline" != "host" ]]; then
    linux_die "unsupported baseline" "$baseline (supported: ubuntu2204, host)"
fi

if [[ "$force" -eq 0 && -x "$stage/usr/bin/sigilnest" && -f "$build_info" ]]; then
    recorded_version="$(awk -F= '$1 == "version" { print $2; exit }' "$build_info")"
    recorded_commit="$(awk -F= '$1 == "commit" { print $2; exit }' "$build_info")"
    recorded_baseline="$(awk -F= '$1 == "baseline" { print $2; exit }' "$build_info")"
    if [[ "$recorded_version" == "$version" && "$recorded_commit" == "$commit" && "$recorded_baseline" == "$baseline" ]]; then
        linux_info "build" "staged $arch binary is current (version=$version commit=$commit baseline=$baseline)"
        printf '%s\n' "$stage"
        exit 0
    fi
fi

repo="$(linux_repo_root)"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/sigilnest-linux-build.XXXXXX")"
linux_cleanup_register "$tmp"

build_host_baseline() {
    local cargo_cmd=(cargo)
    if linux_have rustup && rustup toolchain list 2>/dev/null | grep -q "^${rust_version}-"; then
        cargo_cmd=(cargo "+${rust_version}")
    fi
    linux_require_cmd cargo
    linux_info "build" "host baseline (development only) arch=$arch version=$version"
    local cargo_home_path="${CARGO_HOME:-$HOME/.cargo}"
    (
        cd "$repo"
        SIGILNEST_PACKAGE_VERSION="$version" \
        RUSTFLAGS="--remap-path-prefix=$HOME/.rustup=/rust --remap-path-prefix=$cargo_home_path=/cargo --remap-path-prefix=$HOME/.cargo=/cargo --remap-path-prefix=$repo=/sigilnest" \
        CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$repo/target}" \
            "${cargo_cmd[@]}" build --locked --release --bins
    )
    local target_dir="${CARGO_TARGET_DIR:-$repo/target}"
    cp "$target_dir/release/sigilnest" "$tmp/sigilnest"
    if [[ -f "$target_dir/release/sigilnest-gui" ]]; then
        cp "$target_dir/release/sigilnest-gui" "$tmp/sigilnest-gui"
    fi
    "$(command -v rustc)" --version > "$tmp/rustc-version.txt" 2>/dev/null || true
}

build_rootfs_baseline() {
    local rootfs_work="$repo/dist/linux/cache/build-ubuntu2204-$arch"
    local cargo_home="$rootfs_work/cargo-home"
    local target_dir="$rootfs_work/target"
    local deps_marker="$rootfs_work/.deps-installed"
    mkdir -p "$cargo_home" "$target_dir"
    rootfs_fetch ubuntu2204 >/dev/null

    if [[ ! -f "$deps_marker" ]]; then
        linux_info "build deps" "installing Ubuntu 22.04 build dependencies in rootfs"
        rootfs_run ubuntu2204 --work "$rootfs_work" --no-repo -- bash -c '
            set -euo pipefail
            export DEBIAN_FRONTEND=noninteractive
            apt-get -o APT::Sandbox::User=root update -qq
            apt-get -o APT::Sandbox::User=root install -y -qq --no-install-recommends \
                build-essential pkg-config \
                libfontconfig1-dev libfreetype-dev libxkbcommon-dev libwayland-dev \
                libx11-dev libxcursor-dev libxrandr-dev libxi-dev libgl1-mesa-dev
        ' || linux_die "build deps failed" "could not install Ubuntu 22.04 build dependencies"
        touch "$deps_marker"
    fi

    local toolchain="${RUSTUP_HOME:-$HOME/.rustup}/toolchains/${rust_version}-${target}"
    if [[ ! -x "$toolchain/bin/rustc" ]]; then
        linux_die "rust toolchain missing" "$toolchain (install with: rustup toolchain install ${rust_version})"
    fi
    local rustc_version
    rustc_version="$("$toolchain/bin/rustc" --version)"

    linux_info "build" "Ubuntu 22.04 baseline arch=$arch version=$version rustc=$rustc_version"
    local sde_env=()
    if [[ -n "${SOURCE_DATE_EPOCH:-}" ]]; then
        sde_env=(--env "SOURCE_DATE_EPOCH=$SOURCE_DATE_EPOCH")
    fi
    rootfs_run ubuntu2204 \
        --work "$rootfs_work" \
        --ro-bind "$toolchain" /opt/rust \
        --env "CARGO_HOME=/work/cargo-home" \
        --env "CARGO_TARGET_DIR=/work/target" \
        --env "SIGILNEST_PACKAGE_VERSION=$version" \
        --env "RUSTFLAGS=--remap-path-prefix=/work/cargo-home=/cargo --remap-path-prefix=/work/target=/target --remap-path-prefix=/repo=/sigilnest --remap-path-prefix=/opt/rust=/rust" \
        --env "RUSTUP_TOOLCHAIN=" \
        --env "PATH=/opt/rust/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
        "${sde_env[@]}" \
        -- bash -c 'cd /repo && cargo build --locked --release --bins' \
        || linux_die "release build failed" "cargo build failed inside Ubuntu 22.04 rootfs"

    cp "$target_dir/release/sigilnest" "$tmp/sigilnest"
    if [[ -f "$target_dir/release/sigilnest-gui" ]]; then
        cp "$target_dir/release/sigilnest-gui" "$tmp/sigilnest-gui"
    fi
    printf '%s\n' "$rustc_version" > "$tmp/rustc-version.txt"
}

if [[ "$baseline" == "host" ]]; then
    build_host_baseline
else
    build_rootfs_baseline
fi

if [[ ! -x "$tmp/sigilnest" ]]; then
    linux_die "build output missing" "$tmp/sigilnest"
fi

mkdir -p "$stage/usr/bin" "$(dirname "$build_info")"
install -m 0755 "$tmp/sigilnest" "$stage/usr/bin/sigilnest"
if [[ -f "$tmp/sigilnest-gui" ]]; then
    install -m 0755 "$tmp/sigilnest-gui" "$stage/usr/bin/sigilnest-gui"
fi
linux_copy_desktop_assets "$stage"

# Architecture sanity check before any package consumes the staged binary.
machine="$(readelf -h "$stage/usr/bin/sigilnest" 2>/dev/null | awk -F: '/Machine:/ { gsub(/^[ \t]+/, "", $2); print $2; exit }')"
case "$arch:$machine" in
    x86_64:"Advanced Micro Devices X86-64"|x86_64:"AMD x86-64") ;;
    aarch64:"AArch64"|aarch64:"ARM AArch64") ;;
    *) linux_die "architecture verification failed" "staged binary machine='$machine' does not match $arch" ;;
esac

rustc_line="$(cat "$tmp/rustc-version.txt" 2>/dev/null || echo unavailable)"
cargo_line="cargo $rust_version"
{
    printf 'version=%s\n' "$version"
    printf 'commit=%s\n' "$commit"
    printf 'arch=%s\n' "$arch"
    printf 'target=%s\n' "$target"
    printf 'baseline=%s\n' "$baseline"
    printf 'rustc=%s\n' "$rustc_line"
    printf 'cargo=%s\n' "$cargo_line"
    printf 'built_utc=%s\n' "$build_utc"
    printf 'source_date_epoch=%s\n' "${SOURCE_DATE_EPOCH:-}"
    printf 'binary_sha256=%s\n' "$(linux_sha256 "$stage/usr/bin/sigilnest")"
    printf 'binary_size=%s\n' "$(linux_file_size "$stage/usr/bin/sigilnest")"
    if [[ -f "$stage/usr/bin/sigilnest-gui" ]]; then
        printf 'gui_binary_sha256=%s\n' "$(linux_sha256 "$stage/usr/bin/sigilnest-gui")"
        printf 'gui_binary_size=%s\n' "$(linux_file_size "$stage/usr/bin/sigilnest-gui")"
    fi
} > "$build_info"

linux_info "build" "staged $stage (version=$version commit=$commit baseline=$baseline)"
printf '%s\n' "$stage"
