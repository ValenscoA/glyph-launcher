#!/usr/bin/env bash
# Generate SHA-256 checksums for the final macOS distribution packages.
# GPL-3.0-only.
#
# Usage:
#   scripts/macos/build-checksums.sh --version <version> --arch <arm64|x86_64> \
#       [--output-dir <dir>]
#
# Writes <dir>/SigilNest-<version>-macos-<arch>-SHA256SUMS.txt with one
# "<sha256>  <basename>" line per package (.dmg and .zip, sorted by name).
# Run this AFTER all packaging/signing is complete: packages must never be
# modified after their checksums are generated.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/macos/lib/common.sh
source "$script_dir/lib/common.sh"

usage() {
    cat <<'EOF'
Usage: build-checksums.sh --version <version> --arch <arm64|x86_64> [--output-dir <dir>]

Generates SigilNest-<version>-macos-<arch>-SHA256SUMS.txt over the final
.dmg and .zip packages in the output directory (default: dist/macos).
Run after packaging; never modify packages after checksums are generated.
EOF
}

version=""
arch=""
out_dir=""

while [ "$#" -gt 0 ]; do
    case "$1" in
        --version)
            [ "$#" -ge 2 ] || macos_die "--version requires a value"
            version="$2"
            shift 2
            ;;
        --arch)
            [ "$#" -ge 2 ] || macos_die "--arch requires a value"
            arch="$2"
            shift 2
            ;;
        --output-dir)
            [ "$#" -ge 2 ] || macos_die "--output-dir requires a value"
            out_dir="$2"
            shift 2
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            macos_die "unknown argument '$1' (use --help)"
            ;;
    esac
done

[ -n "$version" ] || macos_die "--version is required"
[ -n "$arch" ] || macos_die "--arch is required"
arch="$(macos_arch_token "$arch")"

if [ -z "$out_dir" ]; then
    out_dir="$(macos_default_output_dir)"
fi

dmg="$(macos_artifact_path "$out_dir" "$version" "$arch" dmg)"
zip="$(macos_artifact_path "$out_dir" "$version" "$arch" zip)"
sums="$(macos_checksums_path "$out_dir" "$version" "$arch")"

for package in "$dmg" "$zip"; do
    if [ ! -f "$package" ]; then
        macos_die "distribution package not found: $package"
    fi
    if [ -L "$package" ]; then
        macos_die "distribution package must not be a symlink: $package"
    fi
    if [ ! -s "$package" ]; then
        macos_die "distribution package is empty: $package"
    fi
done

tmp_sum="$sums.tmp.$$"
trap 'rm -f "$tmp_sum"' EXIT

: > "$tmp_sum"
for package in "$dmg" "$zip"; do
    digest="$(macos_sha256_file "$package")"
    case "$digest" in
        ''|*[!0-9a-f]*) macos_die "invalid SHA-256 digest for $package" ;;
    esac
    printf '%s  %s\n' "$digest" "$(basename "$package")" >> "$tmp_sum"
done

# Sort deterministically by file name.
sort "$tmp_sum" > "$tmp_sum.sorted"
mv "$tmp_sum.sorted" "$tmp_sum"
chmod 0644 "$tmp_sum"
mv "$tmp_sum" "$sums"
trap - EXIT

macos_log "checksums=$sums"
cat "$sums"
