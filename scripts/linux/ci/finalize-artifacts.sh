#!/usr/bin/env bash
# Verify the combined per-architecture checksum file for a CI package job.
#
# Confirms that every expected artifact for the architecture exists, is listed
# in SigilNest-<version>-linux-<arch>-SHA256SUMS.txt with a matching SHA-256,
# that the file is sorted and mode 0644, and that no entry points at a missing
# or unsafe path. Records [PASS]/[FAIL]/[SKIP] lines through common.sh.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/linux/common.sh
source "$script_dir/../common.sh"

usage() {
    cat <<'EOF'
Usage: scripts/linux/ci/finalize-artifacts.sh --arch <x86_64|aarch64> [--output-dir <dir>] [--expect-flatpak true|false] [--help]

Options:
  --arch <arch>            Target architecture (required)
  --output-dir <dir>       Artifact directory (default: dist/linux/out)
  --expect-flatpak <bool>  Require the x86_64 Flatpak bundle (default: true)
  --help                   Show this help
EOF
}

arch_arg=""
out_dir=""
expect_flatpak=1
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
        --expect-flatpak)
            [[ $# -ge 2 ]] || linux_die "missing argument" "--expect-flatpak requires a value"
            case "$2" in
                true|1) expect_flatpak=1 ;;
                false|0) expect_flatpak=0 ;;
                *) linux_die "invalid --expect-flatpak" "$2 (expected true or false)" ;;
            esac
            shift 2
            ;;
        --expect-flatpak=*)
            case "${1#*=}" in
                true|1) expect_flatpak=1 ;;
                false|0) expect_flatpak=0 ;;
                *) linux_die "invalid --expect-flatpak" "${1#*=} (expected true or false)" ;;
            esac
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
sums_name="SigilNest-${version}-linux-${arch}-SHA256SUMS.txt"
sums_file="$out_dir/$sums_name"

if [[ ! -d "$out_dir" ]]; then
    linux_die "output directory missing" "$out_dir"
fi
if [[ ! -f "$sums_file" ]]; then
    linux_die "checksum file missing" "$sums_file"
fi

expected=(
    "SigilNest-${version}-linux-${arch}.tar.gz"
    "SigilNest-${version}-linux-${arch}.AppImage"
    "sigilnest_${deb_version}_${deb_arch}.deb"
    "sigilnest-${rpm_version}-${pkgrel}.${rpm_arch}.rpm"
)
if [[ "$arch" == "x86_64" ]]; then
    expected+=("sigilnest-bin-${arch_version}-${pkgrel}-${arch}.pkg.tar.zst")
    if [[ "$expect_flatpak" -eq 1 ]]; then
        expected+=("com.sigilnest.launcher-${version}-${arch}.flatpak")
    else
        linux_skip "flatpak-package" "Flatpak disabled by workflow_dispatch input run_flatpak=false"
    fi
else
    linux_skip "arch-package" "Arch Linux official ARM64 is not supported; arch package is x86_64-only"
    flatpak_artifact="com.sigilnest.launcher-${version}-${arch}.flatpak"
    if [[ -f "$out_dir/$flatpak_artifact" ]]; then
        expected+=("$flatpak_artifact")
    else
        linux_skip "flatpak-package" "no arm64 Flatpak bundle produced; runtime availability is reported by the flatpak build step"
    fi
fi

declare -A seen=()
declare -a listed=()
line_re='^([0-9a-f]{64})  ([^/].*)$'
line_no=0
format_errors=0
while IFS= read -r line || [[ -n "$line" ]]; do
    line_no=$((line_no + 1))
    [[ -n "$line" ]] || continue
    if [[ ! "$line" =~ $line_re ]]; then
        linux_fail "checksum-format" "line $line_no is malformed: $(printf '%s' "$line" | cut -c1-120)"
        format_errors=$((format_errors + 1))
        continue
    fi
    digest="${BASH_REMATCH[1]}"
    name="${BASH_REMATCH[2]}"
    if [[ "$name" == *".."* || "$name" == *\\* ]]; then
        linux_fail "checksum-path" "unsafe path on line $line_no: $name"
        format_errors=$((format_errors + 1))
        continue
    fi
    if [[ -n "${seen[$name]:-}" ]]; then
        linux_fail "checksum-duplicate" "duplicate entry for $name"
        format_errors=$((format_errors + 1))
        continue
    fi
    seen["$name"]=1
    listed+=("$name")
    target="$out_dir/$name"
    if [[ ! -f "$target" ]]; then
        linux_fail "checksum-missing-file" "$name is listed in $sums_name but missing from $out_dir"
        continue
    fi
    actual="$(linux_sha256 "$target")"
    if [[ "$actual" != "$digest" ]]; then
        linux_fail "checksum-mismatch" "$name expected $digest got $actual"
    fi
done < "$sums_file"

if [[ "$format_errors" -eq 0 ]]; then
    linux_pass "checksum-format" "$sums_name has $(wc -l < "$sums_file" | tr -d '[:space:]') well-formed entries"
fi

sorted_file="$(mktemp "${TMPDIR:-/tmp}/sigilnest-ci-sums.XXXXXX")"
linux_cleanup_register "$sorted_file"
LC_ALL=C sort -k2,2 "$sums_file" > "$sorted_file"
if diff -q "$sums_file" "$sorted_file" >/dev/null 2>&1; then
    linux_pass "checksum-sorted" "$sums_name is sorted by filename"
else
    linux_fail "checksum-sorted" "$sums_name is not sorted by filename"
fi
rm -f "$sorted_file"

mode="$(stat -c '%a' "$sums_file" 2>/dev/null || echo unknown)"
if [[ "$mode" == "644" ]]; then
    linux_pass "checksum-mode" "$sums_name mode 0644"
else
    linux_fail "checksum-mode" "$sums_name mode is $mode (expected 0644)"
fi

for name in "${expected[@]}"; do
    if [[ ! -f "$out_dir/$name" ]]; then
        linux_fail "artifact-missing" "$name not found in $out_dir"
        continue
    fi
    if [[ -z "${seen[$name]:-}" ]]; then
        linux_fail "artifact-uncovered" "$name is not listed in $sums_name"
        continue
    fi
    linux_pass "artifact" "$name ($(linux_file_size "$out_dir/$name") bytes, checksum verified)"
done

for name in "${listed[@]}"; do
    known=0
    for exp in "${expected[@]}"; do
        [[ "$name" == "$exp" ]] && known=1
    done
    if [[ "$known" -eq 0 ]]; then
        linux_info "extra-artifact" "$name is listed and present (not part of the expected CI set)"
    fi
done

if linux_summary; then
    exit 0
else
    exit 1
fi
