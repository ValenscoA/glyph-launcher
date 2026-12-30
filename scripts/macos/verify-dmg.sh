#!/usr/bin/env bash
# Verify a SigilNest macOS DMG distribution image. GPL-3.0-only.
#
# Checks performed (all under a unique temporary work directory):
#   1. hdiutil verify on the image.
#   2. Attach read-only with -readonly -nobrowse -noautoopen -mountpoint.
#   3. Volume name matches the sanitized "SigilNest <version>" name.
#   4. Volume is read-only; root contains SigilNest.app and an Applications
#      symlink whose target is exactly /Applications (no other entries except
#      macOS dot-prefixed metadata directories, which are reported as SKIP).
#   5. verify-bundle.sh on the mounted app (read-only safe, isolated HOME/cwd).
#   6. ditto-copy the app to an isolated Applications-like directory and run
#      verify-bundle.sh on the installed copy with an isolated HOME; confirm
#      the installed copy matches the mounted app.
#   7. Detach only this script's own mountpoint, verify it is gone, remove the
#      mountpoint directory, and clean up temporary data.
#
# The mount is detached in an EXIT trap using only our own mountpoint. Other
# volumes are never touched. Emits [PASS]/[FAIL]/[SKIP] lines and a summary;
# writes the report atomically when --report is given; exits non-zero on any
# FAIL. Compatible with macOS /bin/bash 3.2.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/macos/lib/common.sh
. "$script_dir/lib/common.sh"

REPO_ROOT="$(macos_repo_root)"
ORIG_HOME="${HOME:-}"
ORIG_TMPDIR="${TMPDIR:-}"

work=""
mnt=""
results_file=""
report=""
passed=0
failed=0
skipped=0
attached=0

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
    text="$(printf '%s' "$text" | LC_ALL=C tr '\r\n\t' '   ' | LC_ALL=C sed \
        -e 's/[[:cntrl:]]//g' \
        -e 's#/Users/[^/[:space:]]+#/Users/<redacted>#g' \
        -e 's#/home/[^/[:space:]]+#/home/<redacted>#g')"
    printf '%s' "${text:0:300}"
}

usage() {
    cat <<'EOF'
Usage: verify-dmg.sh <path.dmg> --arch <arm64|x86_64> --version <version> [--report <path>]

Options:
  --arch <arm64|x86_64>  Expected architecture token (required)
  --version <version>    Package version baked into the app/volume name (required)
  --report <path>        Atomically write the [PASS]/[FAIL]/[SKIP] report to <path>
  -h, --help             Show this help

Verifies the DMG image integrity, read-only mount, volume name, root layout
(SigilNest.app plus Applications -> /Applications), the mounted app bundle via
verify-bundle.sh, and an isolated installed copy. Requires macOS and hdiutil.
Emits [PASS]/[FAIL]/[SKIP] lines and a summary; exits non-zero on any FAIL.
EOF
}

# Keep in sync with scripts/macos/build-dmg.sh::dmg_volume_name.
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

# Extract a "Key: value" field from `diskutil info` output.
extract_diskutil_field() {
    local key="$1"
    local file="$2"
    awk -v key="$key" '
        index($0, key ":") > 0 {
            line = $0
            sub("^.*" key ":[[:space:]]*", "", line)
            sub(/[[:space:]]+$/, "", line)
            print line
            exit
        }
    ' "$file"
}

dmg=""
arch_input=""
version=""

while [ "$#" -gt 0 ]; do
    case "$1" in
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
        --report)
            [ "$#" -ge 2 ] || macos_die "--report requires a path"
            report="$2"
            shift 2
            ;;
        --report=*)
            report="${1#*=}"
            shift
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        -?*)
            macos_die "unknown option '$(sanitize "$1")' (use --help)"
            ;;
        *)
            if [ -n "$dmg" ]; then
                macos_die "unexpected extra argument '$(sanitize "$1")' (use --help)"
            fi
            dmg="$1"
            shift
            ;;
    esac
done

[ -n "$dmg" ] || macos_die "missing <path.dmg> (use --help)"
[ -n "$arch_input" ] || macos_die "--arch <arm64|x86_64> is required"
[ -n "$version" ] || macos_die "--version <version> is required"

case "$version" in
    *[!0-9A-Za-z._+-]*)
        macos_die "version '$(sanitize "$version")' contains unsupported characters (allowed: letters, digits, . _ + -)"
        ;;
esac

numeric_version="$(macos_numeric_version "$version")"
arch="$(macos_arch_token "$arch_input")"

macos_require_macos

if [ ! -f "$script_dir/verify-bundle.sh" ]; then
    macos_die "required helper script not found: scripts/macos/verify-bundle.sh"
fi

if [ ! -e "$dmg" ]; then
    macos_die "DMG not found: $(sanitize "$dmg")"
fi
if [ ! -f "$dmg" ]; then
    macos_die "DMG path is not a regular file: $(sanitize "$dmg")"
fi
if [ ! -r "$dmg" ]; then
    macos_die "DMG is not readable: $(sanitize "$dmg")"
fi
if [ ! -s "$dmg" ]; then
    macos_die "DMG is empty: $(sanitize "$dmg")"
fi
dmg_parent="$(cd "$(dirname "$dmg")" 2>/dev/null && pwd -P)" || macos_die "DMG directory not found: $(sanitize "$dmg")"
dmg_abs="$dmg_parent/$(basename "$dmg")"

work="$(macos_mktemp_dir sigilnest-dmg-verify)"
work="$(cd "$work" && pwd -P)"
mnt="$work/mnt"
results_file="$work/results.txt"
: > "$results_file"

add_result() {
    local status="$1"
    local name="$2"
    local detail="${3:-}"
    local clean=""
    local line=""
    clean="$(sanitize "$detail")"
    if [ -n "$clean" ]; then
        line="[$status] $name: $clean"
    else
        line="[$status] $name"
    fi
    printf '%s\n' "$line" >> "$results_file"
    printf '%s\n' "$line"
    case "$status" in
        PASS) passed=$((passed + 1)) ;;
        FAIL) failed=$((failed + 1)) ;;
        SKIP) skipped=$((skipped + 1)) ;;
    esac
}

write_report() {
    local summary="macos dmg summary: PASS=$passed FAIL=$failed SKIP=$skipped"
    printf '%s\n' "$summary" >> "$results_file"
    printf '%s\n' "$summary"
    if [ -n "$report" ]; then
        if [ -d "$report" ]; then
            return 1
        fi
        local parent=""
        local base=""
        local tmp=""
        parent="$(dirname "$report")"
        base="$(basename "$report")"
        if [ -n "$parent" ] && [ "$parent" != "." ] && [ ! -d "$parent" ]; then
            mkdir -p "$parent" || return 1
        fi
        tmp="$parent/.$base.tmp.$$"
        if cp "$results_file" "$tmp" 2>/dev/null; then
            chmod 0644 "$tmp" 2>/dev/null || true
            if mv -f "$tmp" "$report" 2>/dev/null; then
                return 0
            fi
        fi
        rm -f "$tmp" 2>/dev/null || true
        return 1
    fi
    return 0
}

run_verify_bundle() {
    local label="$1"
    local app_path="$2"
    local home_dir="$3"
    local tmp_dir="$4"
    local log_file="$5"
    local rc=0
    ( cd "$work" && env HOME="$home_dir" TMPDIR="$tmp_dir" \
        bash "$script_dir/verify-bundle.sh" "$app_path" \
        --arch "$arch" --version "$numeric_version" --package-version "$version" ) \
        >"$log_file" 2>&1 || rc=$?
    if [ "$rc" -eq 0 ]; then
        add_result PASS "$label" "verify-bundle passed"
    else
        local detail=""
        detail="$(tail -n 5 "$log_file" 2>/dev/null || true)"
        add_result FAIL "$label" "verify-bundle failed (exit $rc): $detail"
    fi
}

cleanup() {
    local status=$?
    local report_failed=0
    local mount_still=0
    trap - EXIT
    if [ "$attached" -eq 1 ] && [ -n "$mnt" ]; then
        if hdiutil detach -quiet "$mnt" >/dev/null 2>&1 || hdiutil detach -force "$mnt" >/dev/null 2>&1; then
            attached=0
        else
            if [ -e "$mnt/SigilNest.app" ] || [ -L "$mnt/SigilNest.app" ] || [ -n "$(ls -A "$mnt" 2>/dev/null || true)" ]; then
                mount_still=1
            else
                attached=0
            fi
        fi
    fi
    if [ "$status" -ne 0 ] && [ "$failed" -eq 0 ]; then
        failed=$((failed + 1))
        local line="[FAIL] verify-dmg: unexpected failure (exit status $status)"
        printf '%s\n' "$line" >> "$results_file"
        printf '%s\n' "$line"
    fi
    if ! write_report; then
        report_failed=1
        printf 'error: failed to write report\n' >&2
    elif [ -n "$report" ]; then
        printf 'report=%s\n' "$(sanitize "$report")"
    fi
    if [ -n "$work" ] && [ -d "$work" ]; then
        if [ "$mount_still" -eq 1 ]; then
            # Never recursively delete across a still-mounted image volume.
            rm -rf "${work:?}/Applications" "${work:?}/home" "${work:?}/tmp" \
                "${work:?}/install-home" "${work:?}/install-tmp" 2>/dev/null || true
            rm -f "${work:?}"/*.log "${work:?}"/*.txt 2>/dev/null || true
            printf 'error: image is still attached at the script mountpoint; temporary directory left in place\n' >&2
        else
            rm -rf "$work" 2>/dev/null || true
        fi
    fi
    if [ "$failed" -ne 0 ] || [ "$report_failed" -ne 0 ]; then
        exit 1
    fi
    exit "$status"
}
trap cleanup EXIT

mkdir -p "$mnt" "$work/Applications" "$work/home" "$work/tmp" \
    "$work/install-home" "$work/install-tmp"

expected_volume="$(dmg_volume_name "$version")"

# 1. Image integrity.
verify_status=0
hdiutil verify "$dmg_abs" >"$work/hdiutil-verify.log" 2>&1 || verify_status=$?
if [ "$verify_status" -eq 0 ]; then
    add_result PASS hdiutil-verify "image integrity verified"
else
    detail="$(tail -n 5 "$work/hdiutil-verify.log" 2>/dev/null || true)"
    add_result FAIL hdiutil-verify "hdiutil verify failed (exit $verify_status): $detail"
    exit 1
fi

# 2. Read-only mount at our own unique mountpoint.
attach_status=0
hdiutil attach -readonly -nobrowse -noautoopen -mountpoint "$mnt" "$dmg_abs" \
    >"$work/hdiutil-attach.log" 2>&1 || attach_status=$?
if [ "$attach_status" -eq 0 ]; then
    attached=1
    add_result PASS hdiutil-attach "mounted read-only at own temporary mountpoint"
else
    detail="$(tail -n 5 "$work/hdiutil-attach.log" 2>/dev/null || true)"
    add_result FAIL hdiutil-attach "hdiutil attach failed (exit $attach_status): $detail"
    exit 1
fi

# 3. Volume metadata via diskutil info (volume name + read-only status).
diskutil_status=0
LC_ALL=C diskutil info "$mnt" >"$work/diskutil-info.txt" 2>&1 || diskutil_status=$?
if [ "$diskutil_status" -eq 0 ]; then
    add_result PASS diskutil-info "volume metadata read"
    volume_actual="$(extract_diskutil_field "Volume Name" "$work/diskutil-info.txt")"
    if [ "$volume_actual" = "$expected_volume" ]; then
        add_result PASS volume-name "volume name matches SigilNest version"
    else
        add_result FAIL volume-name "expected '$(sanitize "$expected_volume")', got '$(sanitize "$volume_actual")'"
    fi
    ro_status="$(extract_diskutil_field "Read-Only Volume" "$work/diskutil-info.txt")"
    if [ -z "$ro_status" ]; then
        ro_status="$(extract_diskutil_field "Read-Only Media" "$work/diskutil-info.txt")"
    fi
    case "$ro_status" in
        Yes) add_result PASS mounted-readonly "diskutil reports a read-only volume" ;;
        No) add_result FAIL mounted-readonly "diskutil reports a writable volume" ;;
        *) add_result SKIP mounted-readonly "diskutil did not report read-only status" ;;
    esac
else
    detail="$(tail -n 3 "$work/diskutil-info.txt" 2>/dev/null || true)"
    add_result FAIL diskutil-info "diskutil info failed (exit $diskutil_status): $detail"
    add_result FAIL volume-name "volume metadata unavailable"
    add_result SKIP mounted-readonly "volume metadata unavailable"
fi

# 4. Volume root layout: exactly SigilNest.app + Applications -> /Applications.
seen_app=0
app_valid=0
seen_applications=0
applications_valid=0
shopt -s nullglob
shopt -s dotglob
for entry in "$mnt"/*; do
    base="$(basename "$entry")"
    case "$base" in
        SigilNest.app)
            seen_app=1
            if [ -d "$entry" ] && [ ! -L "$entry" ]; then
                app_valid=1
            else
                add_result FAIL root-app "SigilNest.app at volume root is not a directory"
            fi
            ;;
        Applications)
            seen_applications=1
            if [ -L "$entry" ]; then
                target="$(readlink "$entry" 2>/dev/null || true)"
                if [ "$target" = "/Applications" ]; then
                    applications_valid=1
                else
                    add_result FAIL root-applications-symlink "Applications symlink target is '$(sanitize "$target")' (expected /Applications)"
                fi
            else
                add_result FAIL root-applications-symlink "Applications is not a symbolic link"
            fi
            ;;
        .*)
            # Dot-prefixed directories are macOS volume metadata (for example
            # .fseventsd, .Trashes, .Spotlight-V100); report and ignore them.
            # Dot-prefixed files (.DS_Store, hidden payloads) are unexpected.
            if [ -d "$entry" ] && [ ! -L "$entry" ]; then
                add_result SKIP root-system-entry "ignored dot-prefixed directory $base"
            else
                add_result FAIL root-entry "unexpected dot-prefixed entry '$(sanitize "$base")' at volume root"
            fi
            ;;
        *)
            add_result FAIL root-entry "unexpected entry '$(sanitize "$base")' at volume root"
            ;;
    esac
done
shopt -u dotglob
shopt -u nullglob

if [ "$seen_app" -eq 0 ]; then
    add_result FAIL root-app "SigilNest.app missing from volume root"
elif [ "$app_valid" -eq 1 ]; then
    add_result PASS root-app "SigilNest.app present at volume root"
fi
if [ "$seen_applications" -eq 0 ]; then
    add_result FAIL root-applications-symlink "Applications symlink missing from volume root"
elif [ "$applications_valid" -eq 1 ]; then
    add_result PASS root-applications-symlink "Applications symlink points to /Applications"
fi

# 5. Verify the mounted bundle (read-only safe) with isolated HOME/cwd.
if [ "$app_valid" -eq 1 ]; then
    run_verify_bundle "verify-bundle-mounted" "$mnt/SigilNest.app" \
        "$work/home" "$work/tmp" "$work/verify-bundle-mounted.log"
else
    add_result SKIP verify-bundle-mounted "SigilNest.app is missing or not a directory"
fi

# 6. Copy to an isolated Applications-like directory and verify the copy.
copy_ok=0
if [ "$app_valid" -eq 1 ]; then
    copy_status=0
    ditto "$mnt/SigilNest.app" "$work/Applications/SigilNest.app" \
        >"$work/ditto.log" 2>&1 || copy_status=$?
    if [ "$copy_status" -eq 0 ]; then
        copy_ok=1
        add_result PASS copy-installed "copied SigilNest.app to isolated Applications directory"
    else
        detail="$(tail -n 5 "$work/ditto.log" 2>/dev/null || true)"
        add_result FAIL copy-installed "ditto copy failed (exit $copy_status): $detail"
    fi
else
    add_result SKIP copy-installed "SigilNest.app is missing or not a directory"
fi

if [ "$copy_ok" -eq 1 ]; then
    run_verify_bundle "verify-bundle-installed" "$work/Applications/SigilNest.app" \
        "$work/install-home" "$work/install-tmp" "$work/verify-bundle-installed.log"
    diff_status=0
    diff -r -q "$mnt/SigilNest.app" "$work/Applications/SigilNest.app" \
        >"$work/diff.log" 2>&1 || diff_status=$?
    if [ "$diff_status" -eq 0 ]; then
        add_result PASS install-copy-matches "installed copy contents match mounted app"
    else
        detail="$(tail -n 3 "$work/diff.log" 2>/dev/null || true)"
        add_result FAIL install-copy-matches "installed copy differs from mounted app: $detail"
    fi
else
    add_result SKIP verify-bundle-installed "installed copy unavailable"
    add_result SKIP install-copy-matches "installed copy unavailable"
fi

# 7. Detach ONLY our own mountpoint, then verify and remove it.
if [ "$attached" -eq 1 ]; then
    detach_ok=0
    if hdiutil detach -quiet "$mnt" >"$work/detach.log" 2>&1; then
        detach_ok=1
    elif hdiutil detach -force "$mnt" >>"$work/detach.log" 2>&1; then
        detach_ok=1
    fi
    if [ "$detach_ok" -eq 1 ]; then
        attached=0
        add_result PASS detach "detached own mountpoint"
    else
        detail="$(tail -n 3 "$work/detach.log" 2>/dev/null || true)"
        add_result FAIL detach "failed to detach own mountpoint: $detail"
    fi
fi

if [ ! -e "$mnt/SigilNest.app" ] && [ ! -L "$mnt/SigilNest.app" ]; then
    add_result PASS unmounted "mounted app no longer visible after detach"
else
    add_result FAIL unmounted "mounted app still visible after detach"
fi
if rmdir "$mnt" 2>/dev/null; then
    add_result PASS mountpoint-removed "own mountpoint directory removed"
else
    add_result FAIL mountpoint-removed "own mountpoint directory is not empty or still mounted"
fi

exit 0
