#!/usr/bin/env bash
# Build the SigilNest macOS application bundle (*.app). GPL-3.0-only.
#
# Usage:
#   scripts/macos/build-app.sh --binary <path-to-sigilnest> \
#       --arch <arm64|x86_64> --version <package-version> --output-dir <dir>
#
# Creates or deterministically replaces <output-dir>/SigilNest.app per the
# fixed bundle contract:
#   Contents/Info.plist
#   Contents/MacOS/sigilnest              (0755)
#   Contents/Resources/SigilNest.icns     (0644)
#   Contents/Resources/LICENSE            (0644)
#   Contents/Resources/THIRD-PARTY.md     (0644)
#
# Info.plist is rendered from packaging/macos/Info.plist.in; CFBundleVersion
# and CFBundleShortVersionString are the numeric X.Y.Z form, while the raw
# package version is preserved in SigilNestPackageVersion. The binary must be
# a thin Mach-O executable matching --arch. Requires macOS; setting
# SIGILNEST_ALLOW_NON_MACOS=1 only relaxes the host check for non-packaging
# validation and does not make macOS-only tooling available.
# Compatible with macOS /bin/bash 3.2.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/macos/lib/common.sh
. "$script_dir/lib/common.sh"

REPO_ROOT="$(macos_repo_root)"
MINIMUM_MACOS_VERSION="11.0"
COPYRIGHT_TEXT="Copyright © SigilNest Contributors. GPL-3.0-only."
ORIG_HOME="${HOME:-}"

usage() {
    cat <<'EOF'
Usage: build-app.sh --binary <path-to-sigilnest> --arch <arm64|x86_64> --version <version> --output-dir <dir>

Options:
  --binary <path>        Release sigilnest Mach-O executable (required)
  --arch <arm64|x86_64>  Expected architecture token (required)
  --version <version>    Raw package version; numeric X.Y.Z is derived for
                         CFBundleShortVersionString/CFBundleVersion and the
                         raw value is stored in SigilNestPackageVersion
                         (required)
  --output-dir <dir>     Directory that will contain SigilNest.app; an
                         existing SigilNest.app there is replaced (required)
  -h, --help             Show this help

Requires macOS and a thin Mach-O binary matching --arch. Renders
packaging/macos/Info.plist.in, validates it with plutil -lint, and prints
app=<path> version=<raw> short-version=<numeric> arch=<arch>.
EOF
}

sanitize_text() {
    local text="${1:-}"
    local work_path="${work:-}"
    if [ -n "$work_path" ]; then
        text="${text//$work_path/<WORK>}"
    fi
    if [ -n "$ORIG_HOME" ] && [ "$ORIG_HOME" != "/" ]; then
        text="${text//$ORIG_HOME/<HOME>}"
    fi
    if [ -n "$REPO_ROOT" ] && [ "$REPO_ROOT" != "/" ]; then
        text="${text//$REPO_ROOT/<REPO>}"
    fi
    text="$(printf '%s' "$text" | LC_ALL=C tr '\r\n\t' '   ' | LC_ALL=C tr -cd '\040-\176')"
    if [ "${#text}" -gt 400 ]; then
        text="${text:0:400}"
    fi
    printf '%s' "$text"
}

path_for_summary() {
    local text="${1:-}"
    if [ -n "$ORIG_HOME" ] && [ "$ORIG_HOME" != "/" ]; then
        text="${text//$ORIG_HOME/<HOME>}"
    fi
    printf '%s' "$text"
}

xml_escape() {
    printf '%s' "${1:-}" | LC_ALL=C sed \
        -e 's/&/\&amp;/g' \
        -e 's/</\&lt;/g' \
        -e 's/>/\&gt;/g'
}

# Extract Mach-O architecture tokens from lipo/file output.
extract_arch_tokens() {
    printf '%s\n' "${1:-}" | LC_ALL=C tr ' ,():' '\n\n\n\n\n' | awk '
        $0 == "arm64" || $0 == "arm64e" || $0 == "x86_64" ||
        $0 == "i386" || $0 == "ppc" || $0 == "ppc64" { print $0 }
    ' | LC_ALL=C sort -u
}

binary=""
arch_input=""
version=""
output_dir=""

while [ "$#" -gt 0 ]; do
    case "$1" in
        --binary)
            [ "$#" -ge 2 ] || macos_die "--binary requires a path"
            binary="$2"
            shift 2
            ;;
        --binary=*)
            binary="${1#*=}"
            shift
            ;;
        --arch)
            [ "$#" -ge 2 ] || macos_die "--arch requires arm64 or x86_64"
            arch_input="$2"
            shift 2
            ;;
        --arch=*)
            arch_input="${1#*=}"
            shift
            ;;
        --version)
            [ "$#" -ge 2 ] || macos_die "--version requires a package version"
            version="$2"
            shift 2
            ;;
        --version=*)
            version="${1#*=}"
            shift
            ;;
        --output-dir)
            [ "$#" -ge 2 ] || macos_die "--output-dir requires a directory"
            output_dir="$2"
            shift 2
            ;;
        --output-dir=*)
            output_dir="${1#*=}"
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        -?*)
            macos_die "unknown option '$(sanitize_text "$1")' (use --help)"
            ;;
        *)
            macos_die "unexpected argument '$(sanitize_text "$1")' (use --help)"
            ;;
    esac
done

[ -n "$binary" ] || macos_die "missing --binary <path> (use --help)"
[ -n "$arch_input" ] || macos_die "missing --arch <arm64|x86_64> (use --help)"
[ -n "$version" ] || macos_die "missing --version <version> (use --help)"
[ -n "$output_dir" ] || macos_die "missing --output-dir <dir> (use --help)"

case "$arch_input" in
    arm64|x86_64) ;;
    *) macos_die "unsupported --arch '$(sanitize_text "$arch_input")' (expected arm64 or x86_64)" ;;
esac
arch="$(macos_macho_arch "$arch_input")"

# Validate the raw package version with the same safe semantic-version surface
# as build.rs, then derive the numeric X.Y.Z bundle version.
case "$version" in
    ''|*[!0-9A-Za-z._+-]*) macos_die "invalid --version '$(sanitize_text "$version")' (allowed: letters, digits, . _ + -)" ;;
esac
if [ "${#version}" -gt 64 ]; then
    macos_die "--version is too long (maximum 64 characters)"
fi
case "$version" in
    [0-9]*) ;;
    *) macos_die "invalid --version '$(sanitize_text "$version")' (must start with a digit)" ;;
esac
version_core="${version%%[-+]*}"
if ! printf '%s\n' "$version_core" | awk -F. '
    {
        if (NF < 1 || NF > 3) exit 1
        for (i = 1; i <= NF; i++) {
            if ($i !~ /^[0-9]+$/) exit 1
        }
        exit 0
    }
'; then
    macos_die "invalid --version '$(sanitize_text "$version")' (numeric prefix must be X.Y.Z)"
fi
short_version="$(macos_numeric_version "$version")"

macos_require_macos

if ! command -v file >/dev/null 2>&1; then
    macos_die "required tool 'file' is unavailable"
fi

# Validate the source binary before touching the output directory.
if [ ! -e "$binary" ]; then
    macos_die "binary not found: $(sanitize_text "$binary")"
fi
if [ -L "$binary" ]; then
    macos_die "binary must be a regular file, not a symlink: $(sanitize_text "$binary")"
fi
if [ ! -f "$binary" ]; then
    macos_die "binary is not a regular file: $(sanitize_text "$binary")"
fi
if [ ! -x "$binary" ]; then
    macos_die "binary is not executable: $(sanitize_text "$binary")"
fi

file_desc=""
if ! file_desc="$(file -b "$binary" 2>/dev/null)"; then
    file_desc=""
fi
case "$file_desc" in
    *Mach-O*) ;;
    *) macos_die "binary is not a Mach-O executable (file reported: $(sanitize_text "${file_desc:-no output}"))" ;;
esac
case "$file_desc" in
    *universal*) macos_die "universal Mach-O binaries are not supported; build a thin $arch binary" ;;
esac

arch_tokens=""
if command -v lipo >/dev/null 2>&1; then
    lipo_output=""
    if ! lipo_output="$(lipo -archs "$binary" 2>/dev/null)"; then
        macos_die "lipo -archs failed on the binary"
    fi
    arch_tokens="$(extract_arch_tokens "$lipo_output")"
else
    # Non-macOS dry-run fallback when lipo is absent.
    arch_tokens="$(extract_arch_tokens "$file_desc")"
fi
arch_count="$(printf '%s\n' "$arch_tokens" | awk 'NF { n++ } END { print n + 0 }')"
if [ "$arch_count" -ne 1 ]; then
    detected="$(printf '%s' "$arch_tokens" | tr '\n' ' ' | LC_ALL=C sed -e 's/[[:space:]]*$//')"
    macos_die "expected a thin $arch Mach-O binary (detected architectures: ${detected:-none})"
fi
actual_arch="$(printf '%s\n' "$arch_tokens" | awk 'NF { print; exit }')"
if [ "$actual_arch" != "$arch" ]; then
    macos_die "Mach-O architecture mismatch: expected $arch, found $actual_arch"
fi

# Validate repository inputs.
template="$REPO_ROOT/packaging/macos/Info.plist.in"
icon_src="$(macos_icon_path "$REPO_ROOT")"
license_src="$REPO_ROOT/LICENSE"
third_party_src="$REPO_ROOT/THIRD-PARTY.md"

for input_path in "$template" "$icon_src" "$license_src" "$third_party_src"; do
    if [ ! -f "$input_path" ] || [ ! -r "$input_path" ]; then
        macos_die "required input file is missing or unreadable: $(sanitize_text "$input_path")"
    fi
done
for placeholder in __SHORT_VERSION__ __PACKAGE_VERSION__ __MIN_MACOS__ __COPYRIGHT__; do
    if ! grep -Fq -e "$placeholder" "$template"; then
        macos_die "Info.plist template is missing placeholder $placeholder"
    fi
done

if ! command -v plutil >/dev/null 2>&1; then
    macos_die "required tool 'plutil' is unavailable (requires macOS)"
fi

work=""
app=""
app_created=0

cleanup() {
    local status=$?
    trap - EXIT
    if [ -n "$work" ] && [ -d "$work" ]; then
        rm -rf "$work"
    fi
    if [ "$status" -ne 0 ] && [ "$app_created" -eq 1 ] && [ -n "$app" ] && [ -d "$app" ]; then
        rm -rf "$app"
    fi
    exit "$status"
}
trap cleanup EXIT

work="$(macos_mktemp_dir sigilnest-build-app)"

# Render Info.plist from the template with XML escaping and literal
# placeholder replacement (no shell/sed replacement metacharacter hazards).
short_escaped="$(xml_escape "$short_version")"
package_escaped="$(xml_escape "$version")"
min_escaped="$(xml_escape "$MINIMUM_MACOS_VERSION")"
copyright_escaped="$(xml_escape "$COPYRIGHT_TEXT")"
rendered_plist="$work/Info.plist"
PLIST_SHORT_VERSION="$short_escaped" \
PLIST_PACKAGE_VERSION="$package_escaped" \
PLIST_MIN_MACOS="$min_escaped" \
PLIST_COPYRIGHT="$copyright_escaped" \
awk '
function replace_all(str, pat, val,    out, idx) {
    out = ""
    while ((idx = index(str, pat)) > 0) {
        out = out substr(str, 1, idx - 1) val
        str = substr(str, idx + length(pat))
    }
    return out str
}
{
    line = $0
    line = replace_all(line, "__SHORT_VERSION__", ENVIRON["PLIST_SHORT_VERSION"])
    line = replace_all(line, "__PACKAGE_VERSION__", ENVIRON["PLIST_PACKAGE_VERSION"])
    line = replace_all(line, "__MIN_MACOS__", ENVIRON["PLIST_MIN_MACOS"])
    line = replace_all(line, "__COPYRIGHT__", ENVIRON["PLIST_COPYRIGHT"])
    print line
}
' "$template" > "$rendered_plist"

if grep -Eq -e '__[A-Z][A-Z0-9_]*__' "$rendered_plist"; then
    macos_die "rendered Info.plist still contains unresolved placeholders"
fi

lint_output=""
if ! lint_output="$(plutil -lint "$rendered_plist" 2>&1)"; then
    macos_die "rendered Info.plist failed plutil -lint: $(sanitize_text "$lint_output")"
fi

# Prepare output directory and refuse to delete a source binary inside it.
mkdir -p "$output_dir"
output_abs="$(cd "$output_dir" && pwd -P)"
app_abs="$output_abs/SigilNest.app"
binary_parent_abs="$(cd "$(dirname "$binary")" && pwd -P)"
binary_abs="$binary_parent_abs/$(basename "$binary")"
case "$binary_abs" in
    "$app_abs"/*)
        macos_die "binary must not live inside the output bundle ($(sanitize_text "$app_abs"))"
        ;;
esac

while [ "${output_dir%/}" != "$output_dir" ] && [ "$output_dir" != "/" ]; do
    output_dir="${output_dir%/}"
done
app="$output_dir/SigilNest.app"

umask 022
if [ -e "$app" ] || [ -L "$app" ]; then
    rm -rf "$app"
fi
app_created=1

mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
chmod 0755 "$app" "$app/Contents" "$app/Contents/MacOS" "$app/Contents/Resources"

cp "$binary" "$app/Contents/MacOS/sigilnest"
chmod 0755 "$app/Contents/MacOS/sigilnest"

cp "$icon_src" "$app/Contents/Resources/SigilNest.icns"
chmod 0644 "$app/Contents/Resources/SigilNest.icns"
cp "$license_src" "$app/Contents/Resources/LICENSE"
chmod 0644 "$app/Contents/Resources/LICENSE"
cp "$third_party_src" "$app/Contents/Resources/THIRD-PARTY.md"
chmod 0644 "$app/Contents/Resources/THIRD-PARTY.md"

cp "$rendered_plist" "$app/Contents/Info.plist"
chmod 0644 "$app/Contents/Info.plist"

ds_store_hits="$(find "$app" -name '.DS_Store' -print 2>/dev/null || true)"
if [ -n "$ds_store_hits" ]; then
    macos_die "bundle unexpectedly contains .DS_Store metadata"
fi

if ! plutil -lint "$app/Contents/Info.plist" >/dev/null 2>&1; then
    macos_die "installed Info.plist failed plutil -lint"
fi

printf 'app=%s version=%s short-version=%s arch=%s\n' \
    "$(path_for_summary "$app")" "$version" "$short_version" "$arch"
