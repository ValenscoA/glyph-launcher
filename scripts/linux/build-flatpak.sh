#!/usr/bin/env bash
# Build a SigilNest Flatpak bundle from the shared staged release tree.
#
# Uses flatpak-builder on the host when flatpak, flatpak-builder and
# unprivileged bubblewrap are available. Otherwise it attempts the build in an
# isolated Ubuntu 24.04 rootfs harness (installing flatpak tools and the
# Freedesktop runtime/SDK inside the isolated user installation). Manifest,
# desktop and AppStream validation always run when the tools exist.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/linux/common.sh
source "$script_dir/common.sh"
# shellcheck source=scripts/linux/lib/rootfs.sh
source "$script_dir/lib/rootfs.sh"
# shellcheck source=packaging/linux/flatpak/lib.sh
source "$(linux_repo_root)/packaging/linux/flatpak/lib.sh"

usage() {
    cat <<'EOF'
Usage: scripts/linux/build-flatpak.sh [--arch <x86_64|aarch64|host>] [--output-dir <dir>] [--version <version>] [--help]

Builds com.sigilnest.launcher-<version>-<arch>.flatpak from the shared staged
tree (dist/linux/stage/<arch>). Sources are local staged files only; the
Freedesktop runtime/SDK is installed into an isolated Flatpak user directory.

Options:
  --arch <arch>        Target architecture (default: host)
  --output-dir <dir>   Directory for the bundle and checksum file (default: dist/linux/out)
  --version <version>  Package version override (default: Cargo.toml version)
  --help               Show this help
EOF
}

arch_arg="host"
output_dir=""
version_arg=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --arch)
            [[ $# -ge 2 ]] || linux_die "missing argument" "--arch requires a value"
            arch_arg="$2"
            shift 2
            ;;
        --arch=*)
            arch_arg="${1#*=}"
            shift
            ;;
        --output-dir)
            [[ $# -ge 2 ]] || linux_die "missing argument" "--output-dir requires a value"
            output_dir="$2"
            shift 2
            ;;
        --output-dir=*)
            output_dir="${1#*=}"
            shift
            ;;
        --version)
            [[ $# -ge 2 ]] || linux_die "missing argument" "--version requires a value"
            version_arg="$2"
            shift 2
            ;;
        --version=*)
            version_arg="${1#*=}"
            shift
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            linux_die "unknown argument" "$1 (use --help)"
            ;;
    esac
done

if [[ -n "$version_arg" ]]; then
    export SIGILNEST_VERSION="$version_arg"
fi

host_arch="$(linux_arch)"
if [[ "$arch_arg" == "host" ]]; then
    arch="$host_arch"
else
    arch="$(SIGILNEST_ARCH="$arch_arg" linux_arch)"
fi
if [[ "$arch" != "$host_arch" ]]; then
    linux_die "architecture mismatch" "cannot build Flatpak for $arch on $host_arch; use a native $arch runner"
fi

version="$(linux_version)"
artifact_name="$(flatpak_artifact_filename "$version" "$arch")"
sums_name="$(flatpak_sums_filename "$version" "$arch")"
if [[ -z "$output_dir" ]]; then
    output_dir="$(linux_out_dir)"
fi
mkdir -p "$output_dir"
output_dir="$(cd "$output_dir" && pwd -P)"
artifact="$output_dir/$artifact_name"
sums_file="$output_dir/$sums_name"

stage="$(linux_stage_root "$arch")"
if [[ ! -x "$stage/usr/bin/sigilnest" || ! -x "$stage/usr/bin/sigilnest-gui" ]]; then
    linux_die "staged binary missing" "run scripts/linux/build-linux.sh --arch $arch first ($stage/usr/bin/sigilnest)"
fi

work="$(linux_build_dir)/flatpak/$arch"
rm -rf "$work/manifest" "$work/build" "$work/repo" "$work/state" "$work/rootfs-out"
mkdir -p "$work"
manifest="$(flatpak_render_manifest "$stage" "$work/manifest")"
manifest_json="$work/manifest.json"
show_log="$work/show-manifest.log"
manifest_rel="manifest/$(basename "$manifest")"

rootfs_name="ubuntu2404"

ensure_rootfs_tools() {
    local probe='command -v flatpak >/dev/null 2>&1 && command -v flatpak-builder >/dev/null 2>&1 && command -v bwrap >/dev/null 2>&1 && command -v desktop-file-validate >/dev/null 2>&1 && { dpkg -s librsvg2-common >/dev/null 2>&1 || ls /usr/lib/*/gdk-pixbuf-2.0/*/loaders/libpixbufloader-svg.so >/dev/null 2>&1; }'
    if rootfs_run "$rootfs_name" --work "$work" --no-repo -- bash -c "$probe" >/dev/null 2>&1; then
        return 0
    fi
    local apt_log="$work/rootfs-apt.log"
    if ! rootfs_run "$rootfs_name" --work "$work" --no-repo -- bash -c '
        set -e
        export DEBIAN_FRONTEND=noninteractive
        apt-get -o APT::Sandbox::User=root update -qq
        apt-get -o APT::Sandbox::User=root install -y -qq --no-install-recommends \
            flatpak flatpak-builder bubblewrap desktop-file-utils appstream librsvg2-common
    ' >"$apt_log" 2>&1; then
        if ! rootfs_run "$rootfs_name" --work "$work" --no-repo -- bash -c "$probe" >/dev/null 2>&1; then
            tail -n 20 "$apt_log" >&2 || true
            return 1
        fi
        linux_warn "rootfs-apt" "apt-get returned non-zero but Flatpak tools are installed (see $apt_log)"
    fi
    return 0
}

# --- Static validation (always runs when validators are available) ----------

manifest_parsed=0
if linux_have flatpak-builder; then
    if flatpak-builder --show-manifest "$manifest" >"$manifest_json" 2>"$show_log"; then
        manifest_parsed=1
    fi
fi

if [[ "$manifest_parsed" -eq 0 ]] && linux_have bwrap; then
    if rootfs_fetch "$rootfs_name" >/dev/null 2>&1 && ensure_rootfs_tools; then
        if rootfs_run "$rootfs_name" --work "$work" --no-repo -- bash -c \
            "flatpak-builder --show-manifest /work/$manifest_rel > /work/manifest.json 2> /work/show-manifest.log"; then
            manifest_parsed=1
        fi
    fi
fi

if [[ "$manifest_parsed" -eq 1 && -s "$manifest_json" ]]; then
    if detail="$(flatpak_validate_manifest_json "$manifest_json" "$SIGILNEST_FLATPAK_RUNTIME_VERSION" 2>&1)"; then
        linux_pass "manifest-show" "$detail"
    else
        linux_fail "manifest-show" "$detail"
    fi
else
    if linux_have python3; then
        yaml_rc=0
        detail="$(flatpak_validate_yaml_manifest "$manifest" "$SIGILNEST_FLATPAK_RUNTIME_VERSION" 2>&1)" || yaml_rc=$?
        if [[ "$yaml_rc" -eq 0 ]]; then
            linux_pass "manifest-yaml" "$detail"
        elif [[ "$yaml_rc" -eq 2 ]]; then
            linux_skip "manifest-show" "flatpak-builder unavailable and PyYAML not installed"
        else
            linux_fail "manifest-yaml" "$detail"
        fi
    else
        linux_skip "manifest-show" "flatpak-builder unavailable and python3 not installed"
    fi
fi

desktop_file="$work/manifest/stage/usr/share/applications/com.sigilnest.launcher.desktop"
metainfo_file="$work/manifest/stage/usr/share/metainfo/com.sigilnest.launcher.metainfo.xml"

if linux_have desktop-file-validate; then
    if detail="$(desktop-file-validate "$desktop_file" 2>&1)"; then
        linux_pass "desktop-file-validate" "com.sigilnest.launcher.desktop valid"
    else
        linux_fail "desktop-file-validate" "$(tr '\n' ' ' <<<"$detail" | cut -c1-300)"
    fi
elif linux_have bwrap && rootfs_fetch "$rootfs_name" >/dev/null 2>&1 && ensure_rootfs_tools; then
    if detail="$(rootfs_run "$rootfs_name" --work "$work" --no-repo -- desktop-file-validate /work/manifest/stage/usr/share/applications/com.sigilnest.launcher.desktop 2>&1)"; then
        linux_pass "desktop-file-validate" "com.sigilnest.launcher.desktop valid (rootfs)"
    else
        linux_fail "desktop-file-validate" "$(tr '\n' ' ' <<<"$detail" | cut -c1-300)"
    fi
else
    linux_skip "desktop-file-validate" "desktop-file-validate unavailable on host and rootfs harness unavailable"
fi

if linux_have appstreamcli; then
    if detail="$(appstreamcli validate --no-net "$metainfo_file" 2>&1)"; then
        linux_pass "appstreamcli-validate" "com.sigilnest.launcher.metainfo.xml valid"
    else
        linux_fail "appstreamcli-validate" "$(tr '\n' ' ' <<<"$detail" | cut -c1-300)"
    fi
elif linux_have bwrap && rootfs_fetch "$rootfs_name" >/dev/null 2>&1 && ensure_rootfs_tools; then
    if detail="$(rootfs_run "$rootfs_name" --work "$work" --no-repo -- appstreamcli validate --no-net /work/manifest/stage/usr/share/metainfo/com.sigilnest.launcher.metainfo.xml 2>&1)"; then
        linux_pass "appstreamcli-validate" "com.sigilnest.launcher.metainfo.xml valid (rootfs)"
    else
        linux_fail "appstreamcli-validate" "$(tr '\n' ' ' <<<"$detail" | cut -c1-300)"
    fi
else
    linux_skip "appstreamcli-validate" "appstreamcli unavailable on host and rootfs harness unavailable"
fi

if [[ "$LINUX_FAIL_COUNT" -gt 0 ]]; then
    linux_summary
    exit 1
fi

# --- Build -----------------------------------------------------------------

build_log="$work/build.log"
build_ok=0
blocker=""

if flatpak_host_build_tools && flatpak_bwrap_works; then
    env_root="$work/host-env"
    flatpak_env_init "$env_root"
    rm -f "$work/$artifact_name"
    if {
        flatpak_run_host_isolated "$env_root" flatpak --user remote-add --if-not-exists flathub "$SIGILNEST_FLATPAK_FLATHUB_REPO"
        flatpak_run_host_isolated "$env_root" flatpak --user install -y --noninteractive flathub \
            "org.freedesktop.Platform//$SIGILNEST_FLATPAK_RUNTIME_VERSION" \
            "org.freedesktop.Sdk//$SIGILNEST_FLATPAK_RUNTIME_VERSION"
        flatpak_run_host_isolated "$env_root" flatpak-builder --user --force-clean --disable-rofiles-fuse \
            --repo="$work/repo" --state-dir="$work/state" --default-branch="$SIGILNEST_FLATPAK_BRANCH" \
            "$work/build" "$manifest"
        flatpak_run_host_isolated "$env_root" flatpak build-bundle --arch="$arch" \
            "$work/repo" "$work/$artifact_name" "$SIGILNEST_FLATPAK_APP_ID" "$SIGILNEST_FLATPAK_BRANCH"
    } >"$build_log" 2>&1; then
        if [[ -s "$work/$artifact_name" ]]; then
            build_ok=1
            linux_info "flatpak-build" "built on host with flatpak-builder (isolated user installation)"
        fi
    fi
    if [[ "$build_ok" -eq 0 ]]; then
        blocker="$(grep -E 'error|Error|failed|bwrap|uid map|Operation not permitted|runtime' "$build_log" | tail -n 1 | cut -c1-300 || true)"
        [[ -n "$blocker" ]] || blocker="$(tail -n 1 "$build_log" | cut -c1-300 || true)"
    fi
elif linux_have bwrap; then
    if ! rootfs_fetch "$rootfs_name" >/dev/null 2>&1; then
        blocker="could not fetch $rootfs_name rootfs image"
    elif ! ensure_rootfs_tools; then
        blocker="could not install flatpak/flatpak-builder inside $rootfs_name rootfs"
    else
        env_root="$work/rootfs-env"
        flatpak_env_init "$env_root"
        rm -f "$work/$artifact_name"
        if ! rootfs_run "$rootfs_name" --uid 1000 --work "$work" --no-repo --ro-bind /sys /sys -- bash -c 'bwrap --unshare-user --ro-bind / / -- true' >"$work/nested-bwrap.log" 2>&1; then
            linux_warn "nested-userns" "rootfs nested bubblewrap unavailable: $(head -n 1 "$work/nested-bwrap.log" | cut -c1-240)"
        fi
        if rootfs_run "$rootfs_name" --uid 1000 --work "$work" --no-repo --ro-bind /sys /sys -- bash -c '
            set -euo pipefail
            export HOME=/work/rootfs-env/home
            export XDG_DATA_HOME=/work/rootfs-env/xdg-data
            export XDG_CONFIG_HOME=/work/rootfs-env/xdg-config
            export XDG_CACHE_HOME=/work/rootfs-env/xdg-cache
            export XDG_RUNTIME_DIR=/work/rootfs-env/runtime
            export TMPDIR=/work/rootfs-env/tmp
            export FLATPAK_USER_DIR=/work/rootfs-env/flatpak-user
            export FLATPAK_SYSTEM_DIR=/work/rootfs-env/flatpak-system
            mkdir -p "$HOME" "$XDG_DATA_HOME" "$XDG_CONFIG_HOME" "$XDG_CACHE_HOME" "$XDG_RUNTIME_DIR" "$TMPDIR" "$FLATPAK_USER_DIR" "$FLATPAK_SYSTEM_DIR"
            chmod 0700 "$XDG_RUNTIME_DIR"
            flatpak --user remote-add --if-not-exists flathub "$1"
            flatpak --user install -y --noninteractive flathub "org.freedesktop.Platform//$2" "org.freedesktop.Sdk//$2"
            flatpak-builder --user --force-clean --disable-rofiles-fuse --repo=/work/repo --state-dir=/work/state --default-branch="$3" /work/build "/work/$4"
            flatpak build-bundle --arch="$5" /work/repo "/work/$6" com.sigilnest.launcher "$3"
        ' _ "$SIGILNEST_FLATPAK_FLATHUB_REPO" "$SIGILNEST_FLATPAK_RUNTIME_VERSION" "$SIGILNEST_FLATPAK_BRANCH" "$manifest_rel" "$arch" "$artifact_name" >"$build_log" 2>&1; then
            if [[ -s "$work/$artifact_name" ]]; then
                build_ok=1
                linux_info "flatpak-build" "built inside isolated $rootfs_name rootfs with flatpak-builder"
            fi
        fi
        if [[ "$build_ok" -eq 0 ]]; then
            blocker="$(grep -E 'bwrap|uid map|Operation not permitted|error:|Error|failed|runtime' "$build_log" | tail -n 1 | cut -c1-300 || true)"
            [[ -n "$blocker" ]] || blocker="$(tail -n 1 "$build_log" | cut -c1-300 || true)"
        fi
    fi
else
    blocker="neither host flatpak-builder nor bwrap rootfs harness is available"
fi

if [[ "$build_ok" -ne 1 ]]; then
    linux_fail "flatpak-build" "${blocker:-flatpak-builder failed; see $build_log}"
    linux_info "build-log" "$build_log"
    linux_summary
    exit 1
fi

install -m 0644 "$work/$artifact_name" "$artifact"
sha="$(linux_sha256 "$artifact")"
flatpak_merge_sha256 "$output_dir" "$artifact_name" "$sums_file"

linux_pass "artifact" "$artifact ($(linux_file_size "$artifact") bytes, sha256 $sha)"
linux_pass "checksum" "$sums_file"
linux_info "artifact" "$artifact"
linux_info "checksum" "$sums_file"
linux_summary
