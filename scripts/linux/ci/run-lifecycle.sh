#!/usr/bin/env bash
# Run the shared Linux install/lifecycle regression suite for the artifacts
# built in a CI package job.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/linux/common.sh
source "$script_dir/../common.sh"

usage() {
    cat <<'EOF'
Usage: scripts/linux/ci/run-lifecycle.sh --arch <x86_64|aarch64> [--output-dir <dir>] [--help]

Options:
  --arch <arch>        Target architecture (required)
  --output-dir <dir>   Artifact directory (default: dist/linux/out)
  --help               Show this help

Runs scripts/linux/test-lifecycle.sh --format <fmt> --artifact <path> for
portable, appimage, deb, rpm and (x86_64 only) arch. Flatpak lifecycle is
covered by scripts/linux/test-flatpak.sh in the dedicated flatpak job.
EOF
}

arch_arg=""
out_dir=""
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
            out_dir="$2"
            shift 2
            ;;
        --output-dir=*)
            out_dir="${1#*=}"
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

[[ -n "$arch_arg" ]] || linux_die "usage" "--arch is required"
case "$arch_arg" in
    x86_64|amd64) arch="x86_64" ;;
    aarch64|arm64) arch="aarch64" ;;
    *) linux_die "unsupported architecture" "$arch_arg (supported: x86_64, aarch64)" ;;
esac
export SIGILNEST_ARCH="$arch"

repo="$(linux_repo_root)"
lifecycle_script="$repo/scripts/linux/test-lifecycle.sh"
version="$(linux_version)"
deb_version="$(linux_version_deb)"
rpm_version="$(linux_version_rpm)"
arch_version="$(linux_version_arch)"
pkgrel="$(linux_pkgrel)"
deb_arch="$(linux_deb_arch)"
rpm_arch="$(linux_rpm_arch)"

if [[ -z "$out_dir" ]]; then
    out_dir="$(linux_out_dir)"
fi
if [[ ! -f "$lifecycle_script" ]]; then
    linux_die "lifecycle script missing" "$lifecycle_script"
fi

report_dir="$(linux_report_dir)"
mkdir -p "$report_dir"

artifact_for() {
    local fmt="$1"
    case "$fmt" in
        portable) printf '%s\n' "$out_dir/SigilNest-${version}-linux-${arch}.tar.gz" ;;
        appimage) printf '%s\n' "$out_dir/SigilNest-${version}-linux-${arch}.AppImage" ;;
        deb) printf '%s\n' "$out_dir/sigilnest_${deb_version}_${deb_arch}.deb" ;;
        rpm) printf '%s\n' "$out_dir/sigilnest-${rpm_version}-${pkgrel}.${rpm_arch}.rpm" ;;
        arch) printf '%s\n' "$out_dir/sigilnest-bin-${arch_version}-${pkgrel}-${arch}.pkg.tar.zst" ;;
    esac
}

formats=(portable appimage deb rpm)
if [[ "$arch" == "x86_64" ]]; then
    formats+=(arch)
else
    linux_skip "lifecycle:arch" "Arch Linux official ARM64 is not supported; skipped on aarch64"
fi

for fmt in "${formats[@]}"; do
    artifact="$(artifact_for "$fmt")"
    if [[ ! -f "$artifact" ]]; then
        linux_skip "lifecycle:$fmt" "artifact missing: $(basename "$artifact")"
        continue
    fi
    log="$report_dir/ci-lifecycle-${arch}-${fmt}.log"
    linux_info "lifecycle:$fmt" "test-lifecycle.sh --format $fmt --artifact $(basename "$artifact") (log: $(basename "$log"))"
    rc=0
    env -u SIGILNEST_LINUX_REPORT bash "$lifecycle_script" --format "$fmt" --artifact "$artifact" >"$log" 2>&1 || rc=$?
    if [[ "$rc" -eq 0 ]]; then
        summary_line="$(grep -E '^Summary:' "$log" | tail -n 1 || true)"
        linux_pass "lifecycle:$fmt" "${summary_line:-passed}"
    else
        tail_line="$(grep -E '^\[FAIL\]' "$log" | tail -n 1 || true)"
        linux_fail "lifecycle:$fmt" "test-lifecycle.sh exited $rc${tail_line:+: $tail_line}"
    fi
done

if linux_summary; then
    exit 0
else
    exit 1
fi
