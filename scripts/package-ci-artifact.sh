#!/usr/bin/env bash
# Package a temporary CI development artifact with Unix executable permissions.
set -euo pipefail

if [ "$#" -ne 5 ]; then
    printf 'usage: %s <binary> <artifact-stem> <archive-extension> <rust-target> <testing-doc>\n' "$0" >&2
    exit 2
fi

binary="$1"
artifact="$2"
extension="$3"
target="$4"
testing_doc="$5"
binary_name="$(basename "$binary")"
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
dist_dir="$repo_root/dist"
stage="$repo_root/target/ci-package/$artifact"

if [ ! -f "$binary" ]; then
    printf 'binary not found: %s\n' "$binary" >&2
    exit 1
fi
rm -rf "$stage"
mkdir -p "$stage" "$dist_dir"
cp "$binary" "$stage/$binary_name"
chmod 0755 "$stage/$binary_name"
cp "$repo_root/LICENSE" "$stage/LICENSE"
if [ -f "$repo_root/THIRD-PARTY.md" ]; then
    cp "$repo_root/THIRD-PARTY.md" "$stage/THIRD-PARTY.md"
fi
if [ -f "$repo_root/$testing_doc" ]; then
    cp "$repo_root/$testing_doc" "$stage/$(basename "$testing_doc")"
fi
mkdir -p "$stage/scripts/lib"
cp "$repo_root/scripts/lib/native-smoke-common.sh" "$stage/scripts/lib/native-smoke-common.sh"
if [ "$extension" = "tar.gz" ]; then
    if [[ "$artifact" == *linux* ]]; then
        cp "$repo_root/scripts/test-native-linux.sh" "$stage/scripts/test-native-linux.sh"
    elif [[ "$artifact" == *macos* ]]; then
        cp "$repo_root/scripts/test-native-macos.sh" "$stage/scripts/test-native-macos.sh"
    fi
    chmod 0755 "$stage/scripts/lib/native-smoke-common.sh" "$stage/scripts"/test-native-*.sh 2>/dev/null || true
fi
cat > "$stage/build-info.txt" <<EOF
SigilNest CI development artifact (not an official release)
commit=${GITHUB_SHA:-local}
target=$target
binary=$binary_name
built_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)
rustc=$(rustc --version 2>/dev/null || echo unavailable)
cargo=$(cargo --version 2>/dev/null || echo unavailable)
EOF

sums_tmp="$(mktemp)"
if command -v sha256sum >/dev/null 2>&1; then
    (
        cd "$stage" || exit 1
        find . -type f ! -name SHA256SUMS -print | sort | while IFS= read -r file; do
            sha256sum "${file#./}"
        done
    ) > "$sums_tmp"
else
    (
        cd "$stage" || exit 1
        find . -type f ! -name SHA256SUMS -print | sort | while IFS= read -r file; do
            shasum -a 256 "${file#./}"
        done
    ) > "$sums_tmp"
fi
mv "$sums_tmp" "$stage/SHA256SUMS"

archive_path="$dist_dir/$artifact.$extension"
rm -f "$archive_path"
if [ "$extension" = "tar.gz" ]; then
    tar -C "$stage" -czf "$archive_path" .
else
    printf 'unsupported archive extension: %s\n' "$extension" >&2
    exit 2
fi
printf '%s\n' "$archive_path"
