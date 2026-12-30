#!/usr/bin/env bash
# Build a SigilNest macOS DMG distribution image. GPL-3.0-only.
#
# Stages SigilNest.app (copied with ditto to preserve permissions, extended
# attributes, and signatures) plus an Applications symlink to /Applications,
# then creates:
#   <output-dir>/SigilNest-<version>-macos-<arch>.dmg
#
# The volume name is "SigilNest <version>" (sanitized and capped at 27
# characters for HFS+ compatibility). No signing, notarization, Finder
# AppleScript automation, or administrator privileges are used.
#
# Compatible with macOS /bin/bash 3.2.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/macos/lib/common.sh
. "$script_dir/lib/common.sh"

REPO_ROOT="$(macos_repo_root)"
ORIG_HOME="${HOME:-}"
ORIG_TMPDIR="${TMPDIR:-}"
WORK=""

# Replace developer/work paths in any reported string.
sanitize() {
    local text="${1:-}"
    local work_dir="$WORK"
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
    text="$(printf '%s' "$text" | LC_ALL=C tr '\r\n\t' '   ' | LC_ALL=C sed \
        -e 's/[[:cntrl:]]//g' \
        -e 's#/Users/[^/[:space:]]+#/Users/<redacted>#g' \
        -e 's#/home/[^/[:space:]]+#/home/<redacted>#g')"
    printf '%s' "${text:0:300}"
}

usage() {
    cat <<'EOF'
Usage: build-dmg.sh --app <SigilNest.app> --arch <arm64|x86_64> --version <version> --output-dir <dir>

Options:
  --app <SigilNest.app>   Application bundle to package (required)
  --arch <arm64|x86_64>   Target architecture token (required)
  --version <version>     Package version, e.g. 0.1.0 or 0.1.0-ci.1 (required)
  --output-dir <dir>      Directory for SigilNest-<version>-macos-<arch>.dmg (required)
  -h, --help              Show this help

The app bundle must contain Contents/Info.plist and Contents/MacOS/sigilnest
(a Mach-O executable matching --arch). Requires macOS and hdiutil. Prints one
summary line: dmg=<path> bytes=<n> sha256=<hex> volume=<name>
EOF
}

# Print a repo-relative path when possible (no raw $HOME in output).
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

# Keep in sync with scripts/macos/verify-dmg.sh::dmg_volume_name.
# "SigilNest " is 10 characters, so the version part is capped at 17 characters
# to keep the full volume name within 27 characters.
dmg_volume_name() {
    local version_part
    version_part="$(printf '%s' "$1" | LC_ALL=C sed -e 's/[^A-Za-z0-9._+-]/-/g')"
    version_part="$(printf '%s' "$version_part" | cut -c1-17)"
    version_part="$(printf '%s' "$version_part" | LC_ALL=C sed -e 's/[.-]*$//')"
    if [ -z "$version_part" ]; then
        version_part="0"
    fi
    printf 'SigilNest %s' "$version_part"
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

if [ ! -f "$script_dir/inspect-architecture.sh" ]; then
    macos_die "required helper script not found: scripts/macos/inspect-architecture.sh"
fi

if [ ! -d "$app" ]; then
    macos_die "application bundle not found: $(sanitize "$app")"
fi
app_real="$(cd "$app" 2>/dev/null && pwd -P)" || macos_die "cannot resolve application bundle path: $(sanitize "$app")"
if [ ! -f "$app_real/Contents/Info.plist" ]; then
    macos_die "application bundle is missing Contents/Info.plist"
fi
if [ ! -f "$app_real/Contents/MacOS/sigilnest" ]; then
    macos_die "application bundle is missing Contents/MacOS/sigilnest"
fi
if [ ! -x "$app_real/Contents/MacOS/sigilnest" ]; then
    macos_die "Contents/MacOS/sigilnest is not executable"
fi

mkdir -p "$output_dir" || macos_die "cannot create output directory: $(sanitize "$output_dir")"
out_dir_abs="$(cd "$output_dir" 2>/dev/null && pwd -P)" || macos_die "cannot resolve output directory: $(sanitize "$output_dir")"
out="$(macos_artifact_path "$out_dir_abs" "$version" "$arch" dmg)"

WORK="$(macos_mktemp_dir sigilnest-dmg-build)"
WORK="$(cd "$WORK" && pwd -P)"

cleanup_build() {
    if [ -n "$WORK" ] && [ -d "$WORK" ]; then
        rm -rf "$WORK" || true
    fi
}
trap cleanup_build EXIT

# Verify the bundle executable is a Mach-O for the requested architecture and
# does not reference build-machine/developer paths (inspect-architecture).
inspect_status=0
bash "$script_dir/inspect-architecture.sh" --expected-arch "$arch" "$app_real/Contents/MacOS/sigilnest" \
    >"$WORK/inspect-arch.log" 2>&1 || inspect_status=$?
if [ "$inspect_status" -ne 0 ]; then
    detail="$(sanitize "$(tail -n 5 "$WORK/inspect-arch.log" 2>/dev/null || true)")"
    macos_die "application executable failed architecture check for $arch: $detail"
fi

stage="$WORK/stage"
mkdir -p "$stage"

ditto_status=0
ditto "$app_real" "$stage/SigilNest.app" >"$WORK/ditto.log" 2>&1 || ditto_status=$?
if [ "$ditto_status" -ne 0 ]; then
    detail="$(sanitize "$(tail -n 5 "$WORK/ditto.log" 2>/dev/null || true)")"
    macos_die "failed to copy application bundle with ditto (exit $ditto_status): $detail"
fi

ln -s /Applications "$stage/Applications" || macos_die "failed to create Applications symlink in staging directory"

volume_name="$(dmg_volume_name "$version")"

create_status=0
hdiutil create -ov -format UDZO -fs HFS+ -volname "$volume_name" -srcfolder "$stage" "$out" \
    >"$WORK/hdiutil-create.log" 2>&1 || create_status=$?
if [ "$create_status" -ne 0 ]; then
    detail="$(sanitize "$(tail -n 5 "$WORK/hdiutil-create.log" 2>/dev/null || true)")"
    rm -f "$out" 2>/dev/null || true
    macos_die "hdiutil create failed (exit $create_status): $detail"
fi

if [ ! -f "$out" ] || [ ! -s "$out" ]; then
    rm -f "$out" 2>/dev/null || true
    macos_die "hdiutil create did not produce a non-empty DMG: $(sanitize "$out")"
fi

bytes="$(wc -c < "$out" | tr -d '[:space:]')"
sha256="$(macos_sha256_file "$out")"

printf 'dmg=%s bytes=%s sha256=%s volume=%s\n' \
    "$(display_path "$out")" "$bytes" "$sha256" "$(sanitize "$volume_name")"
