#!/usr/bin/env bash
# Compare two equivalent Linux portable tar.gz rebuilds from the existing
# staged tree with a fixed SOURCE_DATE_EPOCH. Reports honestly when the check
# is skipped (for example, staged binaries are not present).
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$script_dir/lib/common.sh"

usage() {
    cat <<'EOF'
Usage: scripts/release/check-reproducibility.sh --version <version> --commit <sha>
       [--arch <host|x86_64|aarch64>] [--output-json <file>] [--help]

Rebuilds dist/linux/out-equivalent portable tar.gz archives twice into temporary
output directories using scripts/linux/build-portable.sh with a fixed
SOURCE_DATE_EPOCH and the existing staged tree (no Cargo rebuild), then compares
their SHA-256 hashes. The repository dist/ directory is not modified.

Options:
  --version <version>     Version matching Cargo.toml [package] version
  --commit <sha>          Expected source commit (40-hex or resolvable)
  --arch <arch>           Architecture to check (default: host)
  --output-json <file>    Write the machine-readable result to <file>
  --help                  Show this help

Environment:
  SOURCE_DATE_EPOCH       Fixed epoch; otherwise build-info source_date_epoch or
                          built_utc is used, falling back to 0.
EOF
}

version=""
commit=""
arch_arg="host"
output_json=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --version) version="${2:-}"; shift 2 ;;
        --version=*) version="${1#*=}"; shift ;;
        --commit) commit="${2:-}"; shift 2 ;;
        --commit=*) commit="${1#*=}"; shift ;;
        --arch) arch_arg="${2:-}"; shift 2 ;;
        --arch=*) arch_arg="${1#*=}"; shift ;;
        --output-json) output_json="${2:-}"; shift 2 ;;
        --output-json=*) output_json="${1#*=}"; shift ;;
        --help|-h) usage; exit 0 ;;
        *) release_die "unknown argument" "$1 (use --help)" ;;
    esac
done

[[ -n "$version" ]] || release_die "missing argument" "--version is required"
[[ -n "$commit" ]] || release_die "missing argument" "--commit is required"
release_validate_version "$version" || release_die "invalid version" "expected ^[0-9][A-Za-z0-9.+-]{0,63}$, got '$version'"
release_validate_commit "$commit" || release_die "invalid commit" "expected 7-40 hex characters, got '$commit'"

repo="$(release_repo_root)"
cargo_version="$(release_cargo_version)"
if [[ "$version" != "$cargo_version" ]]; then
    release_die "version mismatch" "--version '$version' does not match Cargo.toml version '$cargo_version'"
fi

case "$arch_arg" in
    host)
        case "$(uname -m)" in
            x86_64|amd64) arch="x86_64" ;;
            aarch64|arm64) arch="aarch64" ;;
            *) release_die "unsupported host architecture" "$(uname -m)" ;;
        esac
        ;;
    x86_64|aarch64) arch="$arch_arg" ;;
    *) release_die "unsupported architecture" "$arch_arg (supported: host, x86_64, aarch64)" ;;
esac

if [[ "$commit" =~ ^[0-9a-fA-F]{40}$ ]]; then
    commit="$(printf '%s' "$commit" | tr '[:upper:]' '[:lower:]')"
elif git -C "$repo" rev-parse --verify "$commit^{commit}" >/dev/null 2>&1; then
    commit="$(git -C "$repo" rev-parse --verify "$commit^{commit}")"
else
    release_die "commit not resolvable" "provide a full 40-hex commit or a resolvable ref"
fi

stage_bin="$repo/dist/linux/stage/$arch/usr/bin/sigilnest"
build_info="$repo/dist/linux/build-info/$arch.txt"
scope="linux portable tar.gz (existing staged tree; no Cargo rebuild)"

_write_result() {
    local status="$1"
    local detail="$2"
    local epoch_json="$3"
    local sha1="${4:-}"
    local size1="${5:-}"
    local sha2="${6:-}"
    local size2="${7:-}"
    local json
    json="$(jq -n \
        --arg status "$status" \
        --arg scope "$scope" \
        --arg arch "$arch" \
        --arg detail "$detail" \
        --argjson source_date_epoch "$epoch_json" \
        --arg sha1 "$sha1" \
        --arg size1 "$size1" \
        --arg sha2 "$sha2" \
        --arg size2 "$size2" \
        '{
            requested: true,
            status: $status,
            scope: $scope,
            arch: $arch,
            source_date_epoch: $source_date_epoch,
            detail: $detail,
            runs: (
                if $sha1 != "" and $sha2 != "" then
                    [
                        {run: 1, sha256: $sha1, size: ($size1 | tonumber)},
                        {run: 2, sha256: $sha2, size: ($size2 | tonumber)}
                    ]
                else []
                end
            ),
            limitations: [
                "Compares only Linux portable tar.gz from the existing staged binary; does not rebuild Rust.",
                "Rust binary reproducibility, Flatpak/SquashFS, AppImage, deb/rpm/Arch timestamps, Windows ZIP/installer, and macOS DMG are not byte-reproducible in general."
            ]
        }')"
    if [[ -n "$output_json" ]]; then
        mkdir -p "$(dirname "$output_json")"
        printf '%s\n' "$json" > "$output_json"
        chmod 0644 "$output_json"
    fi
    case "$status" in
        passed) release_pass "reproducibility" "$detail" ;;
        failed) release_fail "reproducibility" "$detail" ;;
        *) release_skip "reproducibility" "$detail" ;;
    esac
}

if [[ ! -x "$stage_bin" ]]; then
    _write_result "skipped" "staged $arch binary missing; run scripts/linux/build-linux.sh --arch $arch first" "null"
    release_summary
    exit 0
fi
if [[ ! -f "$build_info" ]]; then
    _write_result "skipped" "build-info missing for $arch; run scripts/linux/build-linux.sh --arch $arch first" "null"
    release_summary
    exit 0
fi

info_version="$(awk -F= '$1 == "version" { print $2; exit }' "$build_info")"
info_commit="$(awk -F= '$1 == "commit" { print $2; exit }' "$build_info")"
if [[ -n "$info_version" && "$info_version" != "$version" ]]; then
    _write_result "skipped" "staged build-info version '$info_version' does not match requested '$version'; rebuild before checking" "null"
    release_summary
    exit 0
fi
if [[ -n "$info_commit" && "$info_commit" != "$commit" ]]; then
    _write_result "skipped" "staged build-info commit '$info_commit' does not match requested '$commit'; rebuild before checking" "null"
    release_summary
    exit 0
fi
if [[ "$info_commit" == *-dirty ]]; then
    _write_result "skipped" "staged build-info records a dirty commit; rebuild a clean baseline before checking" "null"
    release_summary
    exit 0
fi

epoch=""
if [[ -n "${SOURCE_DATE_EPOCH:-}" ]]; then
    epoch="$SOURCE_DATE_EPOCH"
else
    epoch="$(awk -F= '$1 == "source_date_epoch" { print $2; exit }' "$build_info")"
    if [[ -z "$epoch" ]]; then
        info_built_utc="$(awk -F= '$1 == "built_utc" { print $2; exit }' "$build_info")"
        if [[ -n "$info_built_utc" ]]; then
            epoch="$(date -u -d "$info_built_utc" +%s 2>/dev/null || true)"
        fi
    fi
fi
if [[ -z "$epoch" ]]; then
    epoch=0
fi
if [[ ! "$epoch" =~ ^[0-9]+$ ]]; then
    release_die "invalid reproducibility epoch" "expected numeric epoch, got '$epoch'"
fi

work="$(release_workdir "sigilnest-repro")"
release_cleanup_register "$work"
out1="$work/out1"
out2="$work/out2"
mkdir -p "$out1" "$out2"
artifact_name="SigilNest-${version}-linux-${arch}.tar.gz"

run_build() {
    local out_dir="$1"
    local log="$2"
    local run="$3"
    if ! env \
        SIGILNEST_OUT_DIR="$out_dir" \
        SIGILNEST_VERSION="$version" \
        SOURCE_DATE_EPOCH="$epoch" \
        SIGILNEST_REBUILD=0 \
        bash "$repo/scripts/linux/build-portable.sh" --arch "$arch" > "$log" 2>&1; then
        local tail
        tail="$(tail -n 3 "$log" 2>/dev/null | tr '\n' ' ' | cut -c1-240 || true)"
        tail="$(release_redact "$tail")"
        _write_result "failed" "build-portable.sh run $run failed: ${tail:-no output}" "$epoch"
        release_summary
        exit 1
    fi
}

run_build "$out1" "$work/run1.log" 1
run_build "$out2" "$work/run2.log" 2

artifact1="$out1/$artifact_name"
artifact2="$out2/$artifact_name"
if [[ ! -f "$artifact1" || ! -f "$artifact2" ]]; then
    _write_result "failed" "build-portable.sh did not produce $artifact_name in temporary output directories" "$epoch"
    release_summary
    exit 1
fi

sha1="$(release_sha256 "$artifact1")"
size1="$(release_file_size "$artifact1")"
sha2="$(release_sha256 "$artifact2")"
size2="$(release_file_size "$artifact2")"

if [[ "$sha1" == "$sha2" ]]; then
    _write_result "passed" "two portable tar.gz rebuilds matched with SOURCE_DATE_EPOCH=$epoch (sha256=$sha1, size=$size1)" "$epoch" "$sha1" "$size1" "$sha2" "$size2"
    release_summary
    exit 0
fi
_write_result "failed" "portable tar.gz rebuilds differ: run1 sha256=$sha1 (size $size1), run2 sha256=$sha2 (size $size2)" "$epoch" "$sha1" "$size1" "$sha2" "$size2"
release_summary
exit 1
