#!/usr/bin/env bash
# Verify that the staged Linux release binaries match the requested
# architecture and the glibc 2.35 (Ubuntu 22.04) baseline, and that no
# development/home/work paths leaked into them.
#
# Used by the Linux Distribution CI workflow after build-linux.sh.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/linux/common.sh
source "$script_dir/../common.sh"

usage() {
    cat <<'EOF'
Usage: scripts/linux/ci/verify-binary-baseline.sh --arch <x86_64|aarch64> [--max-glibc <version>] [--help]

Options:
  --arch <arch>        Expected canonical architecture (x86_64 or aarch64)
  --max-glibc <ver>    Maximum allowed GLIBC symbol version (default: 2.35)
  --help               Show this help

Checks the staged tree dist/linux/stage/<arch>/usr/bin/{sigilnest,sigilnest-gui}:
  - build-info version/arch/target/baseline fields and binary SHA-256
  - ELF machine matches the requested architecture
  - maximum required GLIBC symbol version (readelf -V and objdump -T) <= 2.35
  - no embedded /home/<user>, /root/<user>, /work/ or /repo/ build paths
EOF
}

arch_arg=""
glibc_limit="${SIGILNEST_MAX_GLIBC:-2.35}"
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
        --max-glibc)
            [[ $# -ge 2 ]] || linux_die "missing argument" "--max-glibc requires a value"
            glibc_limit="$2"
            shift 2
            ;;
        --max-glibc=*)
            glibc_limit="${1#*=}"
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
arch="$(SIGILNEST_ARCH="$arch_arg" linux_arch)"
export SIGILNEST_ARCH="$arch"

linux_require_cmd readelf
linux_require_cmd objdump
linux_require_cmd grep

# version_ge A B -> true when A >= B under version sort.
version_ge() {
    [[ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n 1)" == "$1" ]]
}

expected_machine_for() {
    case "$1" in
        x86_64) printf 'Advanced Micro Devices X86-64\n' ;;
        aarch64) printf 'AArch64\n' ;;
        *) linux_die "unsupported architecture" "$1" ;;
    esac
}

stage="$(linux_stage_root "$arch")"
build_info="$(linux_build_info_file "$arch")"
expected_version="$(linux_version)"
expected_target="$(linux_target)"

if [[ ! -f "$build_info" ]]; then
    linux_die "build-info missing" "$build_info (run scripts/linux/build-linux.sh --arch $arch first)"
fi

bi_version="$(awk -F= '$1 == "version" { print $2; exit }' "$build_info")"
bi_arch="$(awk -F= '$1 == "arch" { print $2; exit }' "$build_info")"
bi_target="$(awk -F= '$1 == "target" { print $2; exit }' "$build_info")"
bi_baseline="$(awk -F= '$1 == "baseline" { print $2; exit }' "$build_info")"
bi_sha="$(awk -F= '$1 == "binary_sha256" { print $2; exit }' "$build_info")"

if [[ "$bi_version" == "$expected_version" && "$bi_arch" == "$arch" && "$bi_target" == "$expected_target" ]]; then
    linux_pass "build-info" "version=$bi_version arch=$bi_arch target=$bi_target baseline=$bi_baseline"
else
    linux_fail "build-info" "got version=$bi_version arch=$bi_arch target=$bi_target (expected $expected_version/$arch/$expected_target)"
fi
case "$bi_baseline" in
    ubuntu2204|host) ;;
    *) linux_fail "build-info-baseline" "unexpected baseline '$bi_baseline' (expected ubuntu2204 or host)" ;;
esac

expected_machine="$(expected_machine_for "$arch")"

check_binary() {
    local name="$1"
    local path="$2"
    local expected_sha="${3:-}"
    local machine max_readelf max_objdump found_max leaks

    if [[ ! -f "$path" ]]; then
        linux_fail "$name:present" "missing $path"
        return 0
    fi
    if [[ ! -x "$path" ]]; then
        linux_fail "$name:executable" "$path is not executable"
    fi
    machine="$(readelf -h "$path" 2>/dev/null | awk -F: '/Machine:/ { gsub(/^[ \t]+/, "", $2); print $2; exit }')"
    if [[ "$machine" == "$expected_machine" ]]; then
        linux_pass "$name:arch" "ELF machine=$machine matches $arch"
    else
        linux_fail "$name:arch" "ELF machine='$machine' does not match expected '$expected_machine' for $arch"
    fi

    max_readelf="$(readelf -V "$path" 2>/dev/null | grep -oE 'GLIBC_[0-9]+(\.[0-9]+)+' | sed 's/^GLIBC_//' | sort -V | tail -n 1 || true)"
    max_objdump="$(objdump -T "$path" 2>/dev/null | grep -oE 'GLIBC_[0-9]+(\.[0-9]+)+' | sed 's/^GLIBC_//' | sort -V | tail -n 1 || true)"
    found_max="$(printf '%s\n%s\n' "${max_readelf:-0}" "${max_objdump:-0}" | sort -V | tail -n 1)"
    if [[ -z "$max_readelf" && -z "$max_objdump" ]]; then
        linux_fail "$name:glibc-floor" "no GLIBC symbol versions found (static binary or stripped version table)"
    elif version_ge "$glibc_limit" "$found_max"; then
        if [[ "$max_readelf" == "$max_objdump" ]]; then
            linux_pass "$name:glibc-floor" "max required GLIBC_$found_max (readelf -V and objdump -T agree) <= $glibc_limit baseline"
        else
            linux_warn "$name:glibc-floor" "readelf -V max GLIBC_${max_readelf:-none} differs from objdump -T max GLIBC_${max_objdump:-none}; using GLIBC_$found_max"
            linux_pass "$name:glibc-floor" "max required GLIBC_$found_max <= $glibc_limit baseline"
        fi
    else
        linux_fail "$name:glibc-floor" "max required GLIBC_$found_max exceeds $glibc_limit baseline"
    fi

    leaks="$(grep -aoE '/home/[A-Za-z0-9._-]+|/root/[A-Za-z0-9._-]+|/work/|/repo/' "$path" 2>/dev/null | sort -u | head -n 5 || true)"
    if [[ -z "$leaks" ]]; then
        linux_pass "$name:dev-paths" "no embedded /home, /root, /work or /repo paths"
    else
        linux_fail "$name:dev-paths" "embedded development paths: $(tr '\n' ' ' <<<"$leaks")"
    fi

    if [[ -n "$expected_sha" ]]; then
        local actual_sha
        actual_sha="$(linux_sha256 "$path")"
        if [[ "$actual_sha" == "$expected_sha" ]]; then
            linux_pass "$name:sha256" "binary SHA-256 matches build-info"
        else
            linux_fail "$name:sha256" "build-info records $expected_sha but binary is $actual_sha"
        fi
    fi
}

check_binary "sigilnest" "$stage/usr/bin/sigilnest" "$bi_sha"
if [[ -f "$stage/usr/bin/sigilnest-gui" ]]; then
    gui_sha="$(awk -F= '$1 == "gui_binary_sha256" { print $2; exit }' "$build_info")"
    check_binary "sigilnest-gui" "$stage/usr/bin/sigilnest-gui" "$gui_sha"
else
    linux_skip "sigilnest-gui:present" "usr/bin/sigilnest-gui not present in staged tree"
fi

if linux_summary; then
    exit 0
else
    exit 1
fi
