#!/usr/bin/env bash
# Generate clearly labeled synthetic fixtures for every expected SigilNest
# release artifact slot. Fixtures exercise scripts/release/prepare-release.sh
# without real platform builds. They are NOT real SigilNest artifacts.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$script_dir/lib/common.sh"

usage() {
    cat <<'EOF'
Usage: scripts/release/generate-fixtures.sh --version <version> --commit <sha> --output <dir> [--help]

Generates synthetic fixtures for every artifact in
packaging/release/artifact-matrix.json, plus per-platform checksum manifests and
build-info sidecars. Every generated file is labeled synthetic; the output is
never a real release artifact.

Options:
  --version <version>  Version to encode in fixture names and metadata
  --commit <sha>       Full 40-hex source commit to encode in metadata
  --output <dir>       Empty or non-existent directory to write fixtures into
  --help               Show this help

Environment:
  SOURCE_DATE_EPOCH    Optional fixed epoch for deterministic fixture timestamps
                       (default: 0)
EOF
}

version=""
commit=""
output=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --version) version="${2:-}"; shift 2 ;;
        --version=*) version="${1#*=}"; shift ;;
        --commit) commit="${2:-}"; shift 2 ;;
        --commit=*) commit="${1#*=}"; shift ;;
        --output) output="${2:-}"; shift 2 ;;
        --output=*) output="${1#*=}"; shift ;;
        --help|-h) usage; exit 0 ;;
        *) release_die "unknown argument" "$1 (use --help)" ;;
    esac
done

[[ -n "$version" ]] || release_die "missing argument" "--version is required"
[[ -n "$commit" ]] || release_die "missing argument" "--commit is required"
[[ -n "$output" ]] || release_die "missing argument" "--output is required"
release_validate_version "$version" || release_die "invalid version" "expected ^[0-9][A-Za-z0-9.+-]{0,63}$, got '$version'"
if [[ ! "$commit" =~ ^[0-9a-fA-F]{40}$ ]]; then
    release_die "invalid commit" "expected full 40-hex commit, got '$commit'"
fi
commit="$(printf '%s' "$commit" | tr '[:upper:]' '[:lower:]')"

epoch="${SOURCE_DATE_EPOCH:-0}"
if [[ ! "$epoch" =~ ^[0-9]+$ ]]; then
    release_die "invalid SOURCE_DATE_EPOCH" "expected numeric epoch, got '$epoch'"
fi
built_utc="$(release_epoch_to_utc "$epoch")"

pkgrel="${SIGILNEST_PKGREL:-1}"
release_validate_pkgrel "$pkgrel" || release_die "invalid SIGILNEST_PKGREL" "expected digits, got '$pkgrel'"
debversion="$(release_version_deb "$version")"
rpmversion="$(release_version_rpm "$version")"
archver="$(release_version_arch "$version")"
short_version="${version%%[-+]*}"
IFS='.' read -r sv_major sv_minor sv_patch <<< "$short_version"
sv_major="${sv_major:-0}"
sv_minor="${sv_minor:-0}"
sv_patch="${sv_patch:-0}"
short_version="${sv_major}.${sv_minor}.${sv_patch}"
file_version="${short_version}.0"

repo="$(release_repo_root)"
matrix="$(release_matrix_path)"
[[ -f "$matrix" ]] || release_die "artifact matrix missing" "$matrix"
release_require_cmd jq
release_require_cmd tar
release_require_cmd gzip
release_require_cmd zip
release_require_cmd sha256sum

if [[ -e "$output" ]]; then
    if [[ ! -d "$output" ]]; then
        release_die "output is not a directory" "$(release_display_path "$output")"
    fi
    if [[ -n "$(find "$output" -mindepth 1 -maxdepth 1 -print -quit)" ]]; then
        release_die "output directory is not empty" "$(release_display_path "$output")"
    fi
else
    mkdir -p "$output"
fi
mkdir -p "$output/build-info"

work="$(release_workdir "sigilnest-fixtures")"
release_cleanup_register "$work"

declare -A KEY_FILES=()

_marker_text() {
    local format="$1"
    local platform="$2"
    local arch="$3"
    printf 'SYNTHETIC FIXTURE - NOT A REAL SIGILNEST ARTIFACT\n'
    printf 'generated_by=scripts/release/generate-fixtures.sh\n'
    printf 'format=%s\n' "$format"
    printf 'platform=%s\n' "$platform"
    printf 'arch=%s\n' "$arch"
    printf 'version=%s\n' "$version"
    printf 'commit=%s\n' "$commit"
    printf 'This file is synthetic pipeline test input only.\n'
}

_write_marker_file() {
    local path="$1"
    local format="$2"
    local platform="$3"
    local arch="$4"
    _marker_text "$format" "$platform" "$arch" > "$path"
    touch -d "@${epoch}" "$path"
}

_write_internal_sums() {
    local dir="$1"
    (
        cd "$dir"
        find . -type f ! -name 'SHA256SUMS' -print | LC_ALL=C sort | sed 's|^\./||' | while IFS= read -r file; do
            printf '%s  %s\n' "$(release_sha256 "$dir/$file")" "$file"
        done
    ) > "$dir/SHA256SUMS"
    chmod 0644 "$dir/SHA256SUMS"
    touch -d "@${epoch}" "$dir/SHA256SUMS"
}

_write_zip_dir() {
    local src_parent="$1"
    local root_name="$2"
    local zip_path="$3"
    (
        cd "$src_parent"
        find "$root_name" -type f | LC_ALL=C sort | TZ=UTC zip -X -q "$zip_path" -@
    )
    chmod 0644 "$zip_path"
    touch -d "@${epoch}" "$zip_path"
}

_write_portable_archive() {
    local native="$1"
    local filename="$2"
    local root_name="SigilNest-${version}-linux-${native}"
    local base="$work/portable-$native"
    local root="$base/$root_name"
    rm -rf "$base"
    mkdir -p "$root/usr/bin"
    _write_marker_file "$root/usr/bin/sigilnest" "linux-binary" "linux" "$native"
    _write_marker_file "$root/usr/bin/sigilnest-gui" "linux-gui-binary" "linux" "$native"
    _marker_text "portable" "linux" "$native" > "$root/SYNTHETIC-FIXTURE.txt"
    {
        printf 'version=%s\n' "$version"
        printf 'commit=%s\n' "$commit"
        printf 'arch=%s\n' "$native"
        printf 'target=%s\n' "$(jq -r --arg n "$native" '.platforms[] | select(.platform == "linux") | .arches[] | select(.native_arch == $n) | .target' "$matrix")"
        printf 'baseline=ubuntu2204\n'
        printf 'rustc=rustc 1.101.0 (synthetic fixture)\n'
        printf 'cargo=cargo 1.101.0 (synthetic fixture)\n'
        printf 'built_utc=%s\n' "$built_utc"
        printf 'source_date_epoch=%s\n' "$epoch"
        printf 'binary_sha256=%s\n' "$(release_sha256 "$root/usr/bin/sigilnest")"
        printf 'binary_size=%s\n' "$(release_file_size "$root/usr/bin/sigilnest")"
        printf 'gui_binary_sha256=%s\n' "$(release_sha256 "$root/usr/bin/sigilnest-gui")"
        printf 'gui_binary_size=%s\n' "$(release_file_size "$root/usr/bin/sigilnest-gui")"
        printf 'synthetic=true\n'
        printf 'fixture_label=SYNTHETIC-FIXTURE\n'
        printf '# Synthetic fixture: not a real SigilNest build.\n'
    } > "$root/build-info.txt"
    find "$root" -type f -exec touch -d "@${epoch}" {} +
    _write_internal_sums "$root"
    tar --sort=name --owner=0 --group=0 --numeric-owner \
        --mtime="@${epoch}" --format=gnu \
        -C "$base" -cf - "$root_name" | gzip -n -9 > "$output/$filename"
    chmod 0644 "$output/$filename"
    touch -d "@${epoch}" "$output/$filename"
}

_write_windows_zip() {
    local native="$1"
    local filename="$2"
    local sidecar="$3"
    local base="$work/winzip-$native"
    local root="$base/SigilNest"
    rm -rf "$base"
    mkdir -p "$root"
    _write_marker_file "$root/sigilnest.exe" "windows-exe" "windows" "$native"
    _write_marker_file "$root/sigilnest-gui.exe" "windows-gui-exe" "windows" "$native"
    install -m 0644 "$repo/LICENSE" "$root/LICENSE"
    install -m 0644 "$repo/THIRD-PARTY.md" "$root/THIRD-PARTY.md"
    _marker_text "windows-portable" "windows" "$native" > "$root/README.txt"
    printf 'sigilnest-portable-v1\n' > "$root/portable.marker"
    _marker_text "windows-portable" "windows" "$native" > "$root/SYNTHETIC-FIXTURE.txt"
    cp "$sidecar" "$root/build-info.txt"
    find "$root" -type f -exec touch -d "@${epoch}" {} +
    _write_internal_sums "$root"
    _write_zip_dir "$base" "SigilNest" "$output/$filename"
}

_write_macos_zip() {
    local native="$1"
    local filename="$2"
    local base="$work/maczip-$native"
    local app="$base/SigilNest.app"
    rm -rf "$base"
    mkdir -p "$app/Contents/MacOS"
    cat > "$app/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleName</key>
	<string>SigilNest</string>
	<key>CFBundleIdentifier</key>
	<string>com.sigilnest.launcher</string>
	<key>CFBundleShortVersionString</key>
	<string>${short_version}</string>
	<key>CFBundleVersion</key>
	<string>${short_version}</string>
	<key>SigilNestPackageVersion</key>
	<string>${version}</string>
	<key>SigilNestCommit</key>
	<string>${commit}</string>
</dict>
</plist>
EOF
    _write_marker_file "$app/Contents/MacOS/sigilnest" "macos-binary" "macos" "$native"
    _marker_text "macos-zip" "macos" "$native" > "$app/SYNTHETIC-FIXTURE.txt"
    find "$app" -type f -exec touch -d "@${epoch}" {} +
    _write_zip_dir "$base" "SigilNest.app" "$output/$filename"
}

while IFS= read -r platform_json; do
    platform="$(jq -r '.platform' <<<"$platform_json")"
    while IFS= read -r arch_json; do
        canon="$(jq -r '.canonical_arch' <<<"$arch_json")"
        native="$(jq -r '.native_arch' <<<"$arch_json")"
        target="$(jq -r '.target' <<<"$arch_json")"
        deb_arch="$(jq -r '.deb_arch // ""' <<<"$arch_json")"
        rpm_arch="$(jq -r '.rpm_arch // ""' <<<"$arch_json")"
        key="$platform:$native"
        KEY_FILES[$key]=""
        meta_tpl="$(jq -r '.build_info_files[0]' <<<"$arch_json")"
        meta_file="$(release_expand_template "$meta_tpl" "$version" "$debversion" "$rpmversion" "$archver" "$pkgrel" "$native" "$canon" "$deb_arch" "$rpm_arch" "$target")"
        sidecar="$output/build-info/$meta_file"
        case "$platform" in
            linux)
                stub_dir="$work/stub-$native"
                mkdir -p "$stub_dir"
                _write_marker_file "$stub_dir/sigilnest" "linux-binary" "linux" "$native"
                _write_marker_file "$stub_dir/sigilnest-gui" "linux-gui-binary" "linux" "$native"
                {
                    printf 'version=%s\n' "$version"
                    printf 'commit=%s\n' "$commit"
                    printf 'arch=%s\n' "$native"
                    printf 'target=%s\n' "$target"
                    printf 'baseline=ubuntu2204\n'
                    printf 'rustc=rustc 1.101.0 (synthetic fixture)\n'
                    printf 'cargo=cargo 1.101.0 (synthetic fixture)\n'
                    printf 'built_utc=%s\n' "$built_utc"
                    printf 'source_date_epoch=%s\n' "$epoch"
                    printf 'binary_sha256=%s\n' "$(release_sha256 "$stub_dir/sigilnest")"
                    printf 'binary_size=%s\n' "$(release_file_size "$stub_dir/sigilnest")"
                    printf 'gui_binary_sha256=%s\n' "$(release_sha256 "$stub_dir/sigilnest-gui")"
                    printf 'gui_binary_size=%s\n' "$(release_file_size "$stub_dir/sigilnest-gui")"
                    printf 'synthetic=true\n'
                    printf 'fixture_label=SYNTHETIC-FIXTURE\n'
                } > "$sidecar"
                ;;
            windows)
                {
                    printf 'SigilNest Windows synthetic fixture (NOT a real release)\n'
                    printf 'version=%s\n' "$version"
                    printf 'file_version=%s\n' "$file_version"
                    printf 'commit=%s\n' "$commit"
                    printf 'target=%s\n' "$target"
                    printf 'architecture=%s\n' "$native"
                    printf 'built_utc=%s\n' "$built_utc"
                    printf 'rustc=rustc 1.101.0 (synthetic fixture)\n'
                    printf 'cargo=cargo 1.101.0 (synthetic fixture)\n'
                    printf 'synthetic=true\n'
                    printf 'fixture_label=SYNTHETIC-FIXTURE\n'
                } > "$sidecar"
                ;;
            macos)
                {
                    printf 'version=%s\n' "$version"
                    printf 'commit=%s\n' "$commit"
                    printf 'arch=%s\n' "$native"
                    printf 'target=%s\n' "$target"
                    printf 'built_utc=%s\n' "$built_utc"
                    printf 'rustc=rustc 1.101.0 (synthetic fixture)\n'
                    printf 'cargo=cargo 1.101.0 (synthetic fixture)\n'
                    printf 'synthetic=true\n'
                    printf 'fixture_label=SYNTHETIC-FIXTURE\n'
                } > "$sidecar"
                ;;
        esac
        chmod 0644 "$sidecar"
        touch -d "@${epoch}" "$sidecar"

        while IFS= read -r art_json; do
            fmt="$(jq -r '.format' <<<"$art_json")"
            tpl="$(jq -r '.filename' <<<"$art_json")"
            filename="$(release_expand_template "$tpl" "$version" "$debversion" "$rpmversion" "$archver" "$pkgrel" "$native" "$canon" "$deb_arch" "$rpm_arch" "$target")"
            case "$platform:$fmt" in
                linux:portable)
                    _write_portable_archive "$native" "$filename"
                    ;;
                windows:portable-zip)
                    _write_windows_zip "$native" "$filename" "$sidecar"
                    ;;
                macos:zip)
                    _write_macos_zip "$native" "$filename"
                    ;;
                *)
                    _write_marker_file "$output/$filename" "$fmt" "$platform" "$native"
                    ;;
            esac
            KEY_FILES[$key]+="${filename}"$'\n'
        done < <(jq -c '.artifacts[]' <<<"$arch_json")

        checksum_tpl="$(jq -r '.checksum_file' <<<"$arch_json")"
        checksum_file="$(release_expand_template "$checksum_tpl" "$version" "$debversion" "$rpmversion" "$archver" "$pkgrel" "$native" "$canon" "$deb_arch" "$rpm_arch" "$target")"
        : > "$output/$checksum_file"
        while IFS= read -r fname; do
            [[ -n "$fname" ]] || continue
            printf '%s  %s\n' "$(release_sha256 "$output/$fname")" "$fname" >> "$output/$checksum_file"
        done < <(printf '%s' "${KEY_FILES[$key]}" | LC_ALL=C sort)
        chmod 0644 "$output/$checksum_file"
        touch -d "@${epoch}" "$output/$checksum_file"
    done < <(jq -c '.arches[]' <<<"$platform_json")
done < <(jq -c '.platforms[]' "$matrix")

printf 'fixtures_dir=%s\n' "$(release_display_path "$output")"
