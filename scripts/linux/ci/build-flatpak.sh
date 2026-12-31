#!/usr/bin/env bash
# CI wrapper around scripts/linux/build-flatpak.sh.
#
# Adds bounded retries for transient Flathub/runtime download failures and,
# when --allow-unavailable-runtime is passed (aarch64), records an explicit
# [SKIP] if the Freedesktop 26.08 runtime/SDK for that architecture is not
# published on Flathub. Other build failures remain hard failures.
#
# Writes `built=true|false` and `artifact=<path>` to $GITHUB_OUTPUT when set.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/linux/common.sh
source "$script_dir/../common.sh"

usage() {
    cat <<'EOF'
Usage: scripts/linux/ci/build-flatpak.sh --arch <x86_64|aarch64> [options]

Options:
  --arch <arch>                   Target architecture (required)
  --output-dir <dir>              Artifact output directory (default: dist/linux/out)
  --log <file>                    Build log path (required)
  --attempts <n>                  Maximum attempts for transient failures (default: 3)
  --allow-unavailable-runtime     Record [SKIP] instead of failing when the
                                  Freedesktop runtime/SDK is unavailable for the
                                  requested architecture (use for aarch64)
  --help                          Show this help
EOF
}

arch_arg=""
output_dir=""
log_file=""
attempts=3
allow_unavailable=0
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
        --log)
            [[ $# -ge 2 ]] || linux_die "missing argument" "--log requires a value"
            log_file="$2"
            shift 2
            ;;
        --log=*)
            log_file="${1#*=}"
            shift
            ;;
        --attempts)
            [[ $# -ge 2 ]] || linux_die "missing argument" "--attempts requires a value"
            attempts="$2"
            shift 2
            ;;
        --attempts=*)
            attempts="${1#*=}"
            shift
            ;;
        --allow-unavailable-runtime)
            allow_unavailable=1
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
[[ -n "$log_file" ]] || linux_die "usage" "--log is required"
[[ "$attempts" =~ ^[0-9]+$ && "$attempts" -ge 1 ]] || linux_die "invalid --attempts" "$attempts"

case "$arch_arg" in
    x86_64|amd64) arch="x86_64" ;;
    aarch64|arm64) arch="aarch64" ;;
    *) linux_die "unsupported architecture" "$arch_arg (supported: x86_64, aarch64)" ;;
esac
export SIGILNEST_ARCH="$arch"
if [[ -z "$output_dir" ]]; then
    output_dir="$(linux_out_dir)"
fi
mkdir -p "$output_dir" "$(dirname "$log_file")"

repo="$(linux_repo_root)"
build_script="$repo/scripts/linux/build-flatpak.sh"
version="$(linux_version)"
artifact="$output_dir/com.sigilnest.launcher-${version}-${arch}.flatpak"
sums_file="$output_dir/SigilNest-${version}-linux-${arch}-SHA256SUMS.txt"

if [[ ! -f "$build_script" ]]; then
    linux_die "build script missing" "$build_script"
fi

# Bounded retry only for clearly transient network/registry failures.
transient_re='Could not resolve host|Temporary failure in name resolution|timed out|timeout|Connection reset|connection reset|Failed to download|failed to download|HTTP 50[234]|Network is unreachable|Could not connect|SSL connect error|TLS'
# Runtime/SDK availability on Flathub for this architecture.
unavailable_re='No remote refs found|No such ref|No such remote ref|org\.freedesktop\.(Platform|Sdk).*(not installed|not found|unavailable)|error:.*org\.freedesktop\.(Platform|Sdk)|Unable to load.*org\.freedesktop|Failed to install.*org\.freedesktop|Could not find.*org\.freedesktop'

attempt=1
rc=0
while true; do
    : > "$log_file"
    linux_info "flatpak-build" "attempt $attempt/$attempts: build-flatpak.sh --arch $arch --output-dir $(basename "$output_dir") (log: $(basename "$log_file"))"
    rc=0
    if bash "$build_script" --arch "$arch" --output-dir "$output_dir" >"$log_file" 2>&1; then
        rc=0
    else
        rc=$?
    fi
    if [[ "$rc" -eq 0 && -s "$artifact" ]]; then
        break
    fi
    [[ "$rc" -eq 0 ]] && rc=1
    if [[ "$attempt" -lt "$attempts" ]] && grep -Eiq "$transient_re" "$log_file"; then
        linux_warn "flatpak-build" "transient failure on attempt $attempt/$attempts; retrying after backoff"
        attempt=$((attempt + 1))
        sleep $((attempt * 5))
        continue
    fi
    break
done

if [[ "$rc" -eq 0 && -s "$artifact" ]]; then
    if [[ ! -f "$sums_file" ]] || ! awk -v name="$(basename "$artifact")" '$2 == name { found = 1 } END { exit !found }' "$sums_file"; then
        linux_fail "flatpak-build" "bundle built but no checksum entry in $(basename "$sums_file")"
        [[ -n "${GITHUB_OUTPUT:-}" ]] && printf 'built=false\nartifact=\n' >> "$GITHUB_OUTPUT"
        exit 1
    fi
    linux_pass "flatpak-build" "built $(basename "$artifact") ($(linux_file_size "$artifact") bytes, sha256 $(linux_sha256 "$artifact"))"
    if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
        printf 'built=true\nartifact=%s\n' "$artifact" >> "$GITHUB_OUTPUT"
    fi
    printf '%s\n' "$artifact"
    exit 0
fi

blocker="$(grep -Ei 'error|failed|not found|No remote|runtime|not installed|Unable' "$log_file" | tail -n 3 | tr '\n' ' ' | cut -c1-300 || true)"
[[ -n "$blocker" ]] || blocker="$(tail -n 1 "$log_file" | cut -c1-300 || true)"

if [[ "$allow_unavailable" -eq 1 ]] && grep -Eiq "$unavailable_re" "$log_file"; then
    linux_skip "flatpak-build" "Freedesktop 26.08 ${arch} runtime/SDK unavailable on Flathub: ${blocker}"
    if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
        printf 'built=false\nartifact=\n' >> "$GITHUB_OUTPUT"
    fi
    exit 0
fi

linux_fail "flatpak-build" "build-flatpak.sh exited $rc after $attempt attempt(s): ${blocker}"
if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    printf 'built=false\nartifact=\n' >> "$GITHUB_OUTPUT"
fi
exit 1
