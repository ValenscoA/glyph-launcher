#!/usr/bin/env bash
# Build a SigilNest macOS distribution ZIP from a prepared SigilNest.app.
# GPL-3.0-only.
#
# The archive is created with:
#   ditto -c -k --keepParent --sequesterRsrc <SigilNest.app> <out.zip>
# so executable permissions, symlinks, extended attributes, and the code
# signature are preserved. The application bundle is never modified: any
# .DS_Store or AppleDouble metadata already inside it fails the build so the
# package is deterministic. Only SigilNest.app is archived; nothing outside the
# bundle is added. Only the target artifact path is removed/replaced in the
# output directory.
#
# Compatible with macOS /bin/bash 3.2.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/macos/lib/common.sh
. "$script_dir/lib/common.sh"

REPO_ROOT="$(macos_repo_root)"
ORIG_HOME="${HOME:-}"
ORIG_TMPDIR="${TMPDIR:-}"

work=""
out=""
out_dirty=0
out_ready=0

# Replace developer/work paths and control characters in reported text.
sanitize() {
    local text="${1:-}"
    local work_dir="$work"
    local repo_root="$REPO_ROOT"
    local home_dir="$ORIG_HOME"
    local tmp_dir="$ORIG_TMPDIR"
    if [ -n "$work_dir" ]; then
        text="${text//$work_dir/<WORK>}"
    fi
    if [ -n "$repo_root" ] && [ "$repo_root" != "/" ]; then
        text="${text//$repo_root/<REPO>}"
    fi
    if [ -n "$home_dir" ] && [ "$home_dir" != "/" ]; then
        text="${text//$home_dir/<HOME>}"
    fi
    if [ -n "$tmp_dir" ] && [ "$tmp_dir" != "/" ] && [ "$tmp_dir" != "." ]; then
        text="${text//$tmp_dir/<TMPDIR>}"
    fi
    text="$(printf '%s' "$text" | LC_ALL=C tr '\r\n\t' '   ' | LC_ALL=C sed -E \
        -e 's/[[:cntrl:]]//g' \
        -e 's#/Users/[^/[:space:]]+#/Users/<redacted>#g' \
        -e 's#/home/[^/[:space:]]+#/home/<redacted>#g')"
    printf '%s' "${text:0:300}"
}

# Print a repo-relative path when possible (never emit raw $HOME paths).
display_path() {
    local path="$1"
    if [ -n "$REPO_ROOT" ] && [ "$REPO_ROOT" != "/" ]; then
        case "$path" in
            "$REPO_ROOT"/*)
                printf '%s' "${path#$REPO_ROOT/}"
                return 0
                ;;
        esac
    fi
    sanitize "$path"
}

usage() {
    cat <<'EOF'
Usage: build-zip.sh --app <SigilNest.app> --arch <arm64|x86_64> --version <version> --output-dir <dir>

Options:
  --app <SigilNest.app>   Application bundle to package (required)
  --arch <arm64|x86_64>   Target architecture token (required)
  --version <version>     Package version, e.g. 0.1.0 or 0.1.0-ci.1 (required)
  --output-dir <dir>      Directory for SigilNest-<version>-macos-<arch>.zip (required)
  -h, --help              Show this help

The bundle must be named SigilNest.app, contain Contents/Info.plist and an
executable Contents/MacOS/sigilnest, and contain no .DS_Store/AppleDouble
metadata. The bundle is never modified. Requires macOS and ditto. Prints one
summary line: zip=<path> bytes=<n> sha256=<hex>
EOF
}

cleanup() {
    local status=$?
    trap - EXIT
    if [ "$status" -ne 0 ] && [ "$out_dirty" -eq 1 ] && [ "$out_ready" -eq 0 ] && [ -n "$out" ]; then
        rm -f "$out" 2>/dev/null || true
    fi
    if [ -n "$work" ] && [ -d "$work" ]; then
        rm -rf "$work" 2>/dev/null || true
    fi
    exit "$status"
}

app=""
arch_input=""
version=""
output_dir=""

while [ "$#" -gt 0 ]; do
    case "$1" in
        --app)
            [ "$#" -ge 2 ] || macos_die "--app requires a path"
            app="$2"
            shift 2
            ;;
        --app=*)
            app="${1#*=}"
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
            [ "$#" -ge 2 ] || macos_die "--version requires a value"
            version="$2"
            shift 2
            ;;
        --version=*)
            version="${1#*=}"
            shift
            ;;
        --output-dir)
            [ "$#" -ge 2 ] || macos_die "--output-dir requires a path"
            output_dir="$2"
            shift 2
            ;;
        --output-dir=*)
            output_dir="${1#*=}"
            shift
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            macos_die "unknown argument '$(sanitize "$1")' (use --help)"
            ;;
    esac
done

[ -n "$app" ] || macos_die "--app <SigilNest.app> is required"
[ -n "$arch_input" ] || macos_die "--arch <arm64|x86_64> is required"
[ -n "$version" ] || macos_die "--version <version> is required"
[ -n "$output_dir" ] || macos_die "--output-dir <dir> is required"

case "$version" in
    *[!0-9A-Za-z._+-]*)
        macos_die "version '$(sanitize "$version")' contains unsupported characters (allowed: letters, digits, . _ + -)"
        ;;
esac

numeric_version="$(macos_numeric_version "$version")"
: "$numeric_version"
arch="$(macos_arch_token "$arch_input")"

macos_require_macos

if ! command -v ditto >/dev/null 2>&1; then
    macos_die "ditto is required to build the macOS ZIP archive"
fi

if [ ! -e "$app" ]; then
    macos_die "application bundle not found: $(sanitize "$app")"
fi
if [ -L "$app" ]; then
    macos_die "application bundle path must not be a symlink: $(sanitize "$app")"
fi
if [ ! -d "$app" ]; then
    macos_die "application bundle is not a directory: $(sanitize "$app")"
fi
app_real="$(cd "$app" 2>/dev/null && pwd -P)" || macos_die "cannot resolve application bundle path: $(sanitize "$app")"
if [ "$(basename "$app_real")" != "SigilNest.app" ]; then
    macos_die "application bundle must be named SigilNest.app (got '$(basename "$app_real")')"
fi
if [ ! -f "$app_real/Contents/Info.plist" ]; then
    macos_die "application bundle is missing Contents/Info.plist"
fi
if [ ! -f "$app_real/Contents/MacOS/sigilnest" ]; then
    macos_die "application bundle is missing Contents/MacOS/sigilnest"
fi
if [ ! -x "$app_real/Contents/MacOS/sigilnest" ]; then
    macos_die "Contents/MacOS/sigilnest is not executable"
fi

# Deterministic packaging: fail instead of silently modifying the bundle.
find_status=0
junk="$(find "$app_real" \( -name '.DS_Store' -o -name '._*' -o -name '.AppleDouble' -o -name '__MACOSX' \) -print)" || find_status=$?
if [ "$find_status" -ne 0 ]; then
    macos_die "failed to scan application bundle for metadata junk"
fi
if [ -n "$junk" ]; then
    junk_count="$(printf '%s\n' "$junk" | wc -l | tr -d '[:space:]')"
    macos_die "application bundle contains $junk_count .DS_Store/AppleDouble item(s); remove them before packaging (bundle is not modified)"
fi

mkdir -p "$output_dir" 2>/dev/null || macos_die "cannot create output directory: $(sanitize "$output_dir")"
out_dir_abs="$(cd "$output_dir" 2>/dev/null && pwd -P)" || macos_die "cannot resolve output directory: $(sanitize "$output_dir")"
out="$(macos_artifact_path "$out_dir_abs" "$version" "$arch" zip)"
case "$out" in
    "$app_real"/*)
        macos_die "output artifact must not be inside the application bundle"
        ;;
esac

work="$(macos_mktemp_dir sigilnest-macos-zip)"
work="$(cd "$work" 2>/dev/null && pwd -P)" || macos_die "cannot resolve temporary directory"
trap cleanup EXIT

if [ -d "$out" ] && [ ! -L "$out" ]; then
    macos_die "output path is a directory, refusing to replace it: $(display_path "$out")"
fi
if [ -e "$out" ] || [ -L "$out" ]; then
    rm -f "$out" || macos_die "cannot remove existing artifact: $(display_path "$out")"
fi
out_dirty=1

ditto_status=0
ditto -c -k --keepParent --sequesterRsrc "$app_real" "$out" >"$work/ditto.log" 2>&1 || ditto_status=$?
if [ "$ditto_status" -ne 0 ]; then
    detail="$(sanitize "$(tail -n 5 "$work/ditto.log" 2>/dev/null || true)")"
    macos_die "ditto failed to create zip (exit $ditto_status): $detail"
fi
if [ ! -s "$out" ]; then
    macos_die "ditto produced an empty archive: $(display_path "$out")"
fi
out_ready=1

bytes="$(wc -c < "$out" | tr -d '[:space:]')"
sha="$(macos_sha256_file "$out")"
macos_log "zip=$(display_path "$out") bytes=$bytes sha256=$sha"
