#!/usr/bin/env bash
# Ad-hoc code sign a SigilNest.app bundle for macOS development builds.
#
# Usage:
#   scripts/macos/sign-app.sh <SigilNest.app> [--identity -] [options]
#
# Options:
#   --identity <id>           Signing identity. Only '-' (ad-hoc) is supported
#                             for this milestone; '-' is the default.
#   --allow-custom-identity   Explicitly permit a non-ad-hoc --identity value
#                             as a future release-signing hook. CI never uses
#                             this; it requires an identity already present in
#                             the runner keychain (the script never requests or
#                             stores credentials).
#   --allow-extra-nested      Sign Mach-O files under Contents/ other than
#                             Contents/MacOS/sigilnest as standalone code
#                             (deterministic sorted order, derived identifiers)
#                             instead of failing. Only use after auditing why
#                             the bundle layout differs from the contract.
#   -h, --help                Show usage.
#
# Behavior (M4.4.3):
#   * Validates Contents/Info.plist (CFBundleIdentifier=com.sigilnest.launcher,
#     CFBundleExecutable=sigilnest) and Contents/MacOS/sigilnest.
#   * Inventories Mach-O files under Contents/ with `file`; fails on unexpected
#     nested Mach-O unless --allow-extra-nested is given.
#   * Signs extra nested Mach-O files first (inside-out), if explicitly
#     allowed, then signs the bundle. The main executable Contents/MacOS/
#     sigilnest is signed as part of bundle signing with the bundle
#     identifier; it is never given a mismatched standalone identifier.
#   * Signs with:
#       codesign --force --sign <id> --identifier com.sigilnest.launcher \
#         --timestamp=none SigilNest.app
#     No --deep, no hardened runtime, no entitlements (ad-hoc development
#     signing only).
#   * Verifies immediately with codesign --verify --strict --verbose=2 for the
#     bundle and the main executable, parses Identifier/Signature metadata,
#     and prints a `signed=<app> identity=<id> identifier=...` summary.
#
# The script never modifies quarantine attributes, Gatekeeper, or SIP, never
# prints raw HOME paths or secrets, and exits non-zero on any failure.
# Compatible with macOS /bin/bash 3.2.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/macos/lib/common.sh
source "$script_dir/lib/common.sh"

REPO_ROOT="$(macos_repo_root)"
WORK_DIR=""

usage() {
    cat <<'EOF'
Usage: scripts/macos/sign-app.sh <SigilNest.app> [options]

Ad-hoc code sign a SigilNest.app bundle for the M4.4.3 development
distribution. The default flow uses no hardened runtime, no entitlements,
no --deep, no Developer ID credentials, and no keychain access.

Options:
  --identity <id>           Signing identity. Only '-' (ad-hoc) is supported
                            for this milestone; '-' is the default.
  --allow-custom-identity   Explicitly permit a non-ad-hoc --identity value
                            as a future release-signing hook (not used by CI).
  --allow-extra-nested      Sign extra Mach-O files under Contents/ as
                            standalone code instead of failing.
  -h, --help                Show usage.

Steps:
  1. Validate Contents/Info.plist (CFBundleIdentifier=com.sigilnest.launcher,
     CFBundleExecutable=sigilnest) and Contents/MacOS/sigilnest.
  2. Inventory Mach-O files under Contents/ with `file`; fail on unexpected
     nested Mach-O unless --allow-extra-nested is given.
  3. Sign extra nested Mach-O files first (inside-out, if allowed).
  4. Sign the bundle with:
       codesign --force --sign <id> --identifier com.sigilnest.launcher \
         --timestamp=none SigilNest.app
  5. Verify with codesign --verify --strict --verbose=2 for the bundle and
     main executable, confirm Identifier and Signature metadata, and print
     `signed=<app> identity=<id> identifier=com.sigilnest.launcher`.

Exit status is non-zero on any failure. No secrets or raw HOME paths are
printed; Gatekeeper/SIP and quarantine attributes are never modified.
EOF
}

sanitize_text() {
    local text="${1:-}"
    local home_dir="${HOME:-}"
    if [ -n "$REPO_ROOT" ]; then
        text="${text//$REPO_ROOT/<REPO>}"
    fi
    if [ -n "$home_dir" ] && [ "$home_dir" != "/" ]; then
        text="${text//$home_dir/<HOME>}"
    fi
    text="$(printf '%s' "$text" | LC_ALL=C tr -d '\n\r\t')"
    text="$(printf '%s' "$text" | LC_ALL=C sed -E 's/[[:cntrl:]]//g')"
    printf '%s' "$text"
}

summarize_output() {
    local file="$1"
    local text=""
    if [ ! -s "$file" ]; then
        printf ''
        return 0
    fi
    text="$(head -n 8 "$file" | LC_ALL=C tr '\n\r\t' '   ')"
    text="$(sanitize_text "$text")"
    printf '%s' "${text:0:240}"
}

nested_identifier() {
    local rel="$1"
    local base=""
    local cleaned=""
    base="${rel#Contents/}"
    cleaned="$(printf '%s' "$base" | LC_ALL=C tr '/' '.')"
    cleaned="$(printf '%s' "$cleaned" | LC_ALL=C tr -c 'A-Za-z0-9._-' '-')"
    if [ -z "$cleaned" ]; then
        cleaned="item"
    fi
    printf 'com.sigilnest.launcher.nested.%s' "$cleaned"
}

identity="-"
allow_extra_nested=0
allow_custom_identity=0
app=""

while [ "$#" -gt 0 ]; do
    case "$1" in
        --identity)
            if [ "$#" -lt 2 ]; then
                macos_die "--identity requires a value (only '-' is supported for M4.4.3)"
            fi
            identity="$2"
            shift 2
            ;;
        --identity=*)
            identity="${1#--identity=}"
            shift
            ;;
        --allow-extra-nested)
            allow_extra_nested=1
            shift
            ;;
        --allow-custom-identity)
            allow_custom_identity=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        --)
            shift
            break
            ;;
        -*)
            macos_die "unknown option (use --help for usage)"
            ;;
        *)
            if [ -n "$app" ]; then
                macos_die "unexpected extra argument (only one .app bundle path is accepted)"
            fi
            app="$1"
            shift
            ;;
    esac
done

if [ "$#" -gt 0 ]; then
    if [ -n "$app" ] || [ "$#" -gt 1 ]; then
        macos_die "unexpected extra argument (only one .app bundle path is accepted)"
    fi
    app="$1"
fi

if [ -z "$app" ]; then
    usage >&2
    macos_die "missing <SigilNest.app> path"
fi

if [ -z "$identity" ]; then
    macos_die "--identity requires a non-empty value"
fi
if [ "$identity" != "-" ]; then
    case "$identity" in
        -*) macos_die "invalid --identity value (must not start with '-')" ;;
        *$'\n'*|*$'\r'*|*$'\t'*) macos_die "invalid --identity value (control characters are not allowed)" ;;
    esac
    if [ "$allow_custom_identity" -ne 1 ]; then
        macos_die "only ad-hoc signing (--identity -) is supported for M4.4.3; pass --allow-custom-identity for a future release identity"
    fi
fi

macos_require_macos

for tool in codesign file plutil; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        macos_die "required macOS tool '$tool' is unavailable"
    fi
done

while [ "${app%/}" != "$app" ]; do
    app="${app%/}"
done

case "$app" in
    *.app) ;;
    *)
        macos_die "expected a .app bundle path (got $(sanitize_text "$app"))"
        ;;
esac

if [ ! -d "$app" ]; then
    macos_die "app bundle not found: $(sanitize_text "$app")"
fi
if [ ! -r "$app" ]; then
    macos_die "app bundle not readable: $(sanitize_text "$app")"
fi

app_resolved="$(cd "$app" && pwd -P)"
APP="$app_resolved"
info_plist="$APP/Contents/Info.plist"
main_exec="$APP/Contents/MacOS/sigilnest"

if [ ! -f "$info_plist" ] || [ ! -r "$info_plist" ]; then
    macos_die "missing or unreadable Contents/Info.plist in $(sanitize_text "$APP")"
fi
if [ ! -f "$main_exec" ] || [ ! -r "$main_exec" ]; then
    macos_die "missing or unreadable Contents/MacOS/sigilnest in $(sanitize_text "$APP")"
fi
if [ ! -x "$main_exec" ]; then
    macos_die "Contents/MacOS/sigilnest is not executable in $(sanitize_text "$APP")"
fi

if ! plutil -lint "$info_plist" >/dev/null 2>&1; then
    macos_die "Contents/Info.plist is not a valid property list"
fi

plist_ident="$(plutil -extract CFBundleIdentifier raw -o - "$info_plist" 2>/dev/null || true)"
plist_ident="$(sanitize_text "$plist_ident")"
if [ "$plist_ident" != "com.sigilnest.launcher" ]; then
    macos_die "Info.plist CFBundleIdentifier is '${plist_ident:-<missing>}' (expected com.sigilnest.launcher)"
fi

plist_exec="$(plutil -extract CFBundleExecutable raw -o - "$info_plist" 2>/dev/null || true)"
plist_exec="$(sanitize_text "$plist_exec")"
if [ "$plist_exec" != "sigilnest" ]; then
    macos_die "Info.plist CFBundleExecutable is '${plist_exec:-<missing>}' (expected sigilnest)"
fi

macos_log "[PASS] bundle-structure: Contents/Info.plist CFBundleIdentifier=com.sigilnest.launcher CFBundleExecutable=sigilnest; Contents/MacOS/sigilnest executable"

identity_label="adhoc"
if [ "$identity" != "-" ]; then
    identity_label="$(sanitize_text "$identity")"
    macos_log "[INFO] custom-identity: signing with a non-adhoc identity; verify-signature.sh expects Signature=adhoc for M4.4.3 CI"
fi

WORK_DIR="$(macos_mktemp_dir sigilnest-sign-app)"
cleanup() {
    local status=$?
    trap - EXIT
    if [ -n "$WORK_DIR" ] && [ -d "$WORK_DIR" ]; then
        rm -rf "$WORK_DIR" || true
    fi
    exit "$status"
}
trap cleanup EXIT

# Inventory regular files under Contents/. Only Mach-O files other than the
# expected main executable are "nested" code; fail before signing anything if
# the bundle contains unexpected Mach-O files.
if ! find "$APP/Contents" -type f -print >"$WORK_DIR/files.raw" 2>"$WORK_DIR/find.err"; then
    macos_die "failed to enumerate bundle contents: $(summarize_output "$WORK_DIR/find.err")"
fi
LC_ALL=C sort "$WORK_DIR/files.raw" >"$WORK_DIR/files.txt"
: >"$WORK_DIR/unexpected.txt"

main_seen=0
while IFS= read -r file_path; do
    if [ -z "$file_path" ]; then
        continue
    fi
    desc="$(file -b "$file_path" 2>/dev/null || true)"
    case "$desc" in
        *Mach-O*)
            rel="${file_path#"$APP"/}"
            if [ "$rel" = "Contents/MacOS/sigilnest" ]; then
                main_seen=1
            else
                printf '%s\n' "$rel" >>"$WORK_DIR/unexpected.txt"
            fi
            ;;
        *)
            ;;
    esac
done <"$WORK_DIR/files.txt"

if [ "$main_seen" -ne 1 ]; then
    main_desc="$(file -b "$main_exec" 2>/dev/null || true)"
    macos_die "Contents/MacOS/sigilnest is not recognized as Mach-O by file (got: $(sanitize_text "$main_desc"))"
fi

if [ -s "$WORK_DIR/unexpected.txt" ]; then
    if [ "$allow_extra_nested" -ne 1 ]; then
        while IFS= read -r rel; do
            if [ -z "$rel" ]; then
                continue
            fi
            macos_log "[FAIL] unexpected-nested-macho: $(sanitize_text "$rel")"
        done <"$WORK_DIR/unexpected.txt"
        macos_die "unexpected nested Mach-O files under Contents/; refusing to sign blindly (use --allow-extra-nested only after auditing the bundle)"
    fi
    extra_count=0
    while IFS= read -r rel; do
        if [ -z "$rel" ]; then
            continue
        fi
        extra_count=$((extra_count + 1))
    done <"$WORK_DIR/unexpected.txt"
    macos_log "[INFO] macho-inventory: $extra_count extra nested Mach-O file(s) accepted via --allow-extra-nested"
else
    macos_log "[PASS] macho-inventory: only expected Mach-O under Contents/ is Contents/MacOS/sigilnest"
fi

# Sign extra nested Mach-O files first, in deterministic sorted order.
extra_signed=0
if [ -s "$WORK_DIR/unexpected.txt" ]; then
    while IFS= read -r rel; do
        if [ -z "$rel" ]; then
            continue
        fi
        nested_target="$APP/$rel"
        nested_id="$(nested_identifier "$rel")"
        if ! codesign --force --sign "$identity" --identifier "$nested_id" --timestamp=none "$nested_target" >"$WORK_DIR/codesign.out" 2>&1; then
            macos_log "[FAIL] sign-nested: $(sanitize_text "$rel"): $(summarize_output "$WORK_DIR/codesign.out")"
            macos_die "codesign failed for nested Mach-O $(sanitize_text "$rel")"
        fi
        if ! codesign --verify --strict --verbose=2 "$nested_target" >"$WORK_DIR/codesign.out" 2>&1; then
            macos_log "[FAIL] verify-nested: $(sanitize_text "$rel"): $(summarize_output "$WORK_DIR/codesign.out")"
            macos_die "nested Mach-O $(sanitize_text "$rel") failed strict codesign verification"
        fi
        macos_log "[PASS] sign-nested: $(sanitize_text "$rel") identifier=$nested_id"
        extra_signed=$((extra_signed + 1))
    done <"$WORK_DIR/unexpected.txt"
fi

if [ "$extra_signed" -eq 0 ]; then
    macos_log "[SKIP] sign-nested: no extra nested Mach-O files (bundle signing signs Contents/MacOS/sigilnest with the bundle identifier)"
fi

# Sign the bundle. The main executable is signed as part of the bundle with
# Identifier=com.sigilnest.launcher; no --deep, no hardened runtime, no
# entitlements for ad-hoc development builds.
if ! codesign --force --sign "$identity" --identifier "com.sigilnest.launcher" --timestamp=none "$APP" >"$WORK_DIR/codesign.out" 2>&1; then
    macos_log "[FAIL] sign-bundle: $(summarize_output "$WORK_DIR/codesign.out")"
    macos_die "codesign failed for bundle $(sanitize_text "$APP")"
fi
macos_log "[PASS] sign-bundle: identity=$identity_label identifier=com.sigilnest.launcher timestamp=none"

if ! codesign --verify --strict --verbose=2 "$APP" >"$WORK_DIR/codesign.out" 2>&1; then
    macos_log "[FAIL] verify-strict: $(summarize_output "$WORK_DIR/codesign.out")"
    macos_die "signed bundle failed codesign --verify --strict --verbose=2"
fi
macos_log "[PASS] verify-strict: codesign --verify --strict --verbose=2 passed for bundle"

if ! codesign --verify --strict --verbose=2 "$main_exec" >"$WORK_DIR/codesign.out" 2>&1; then
    macos_log "[FAIL] verify-main-executable: $(summarize_output "$WORK_DIR/codesign.out")"
    macos_die "main executable failed codesign --verify --strict --verbose=2"
fi
macos_log "[PASS] verify-main-executable: Contents/MacOS/sigilnest strict verification passed"

if ! codesign --display --verbose=4 "$APP" >"$WORK_DIR/metadata.out" 2>&1; then
    macos_log "[FAIL] metadata: $(summarize_output "$WORK_DIR/metadata.out")"
    macos_die "codesign --display failed after signing"
fi

actual_identifier="$(awk '/^Identifier=/{sub(/^Identifier=/,""); print; exit}' "$WORK_DIR/metadata.out")"
actual_identifier="$(sanitize_text "$actual_identifier")"
if [ "$actual_identifier" != "com.sigilnest.launcher" ]; then
    macos_log "[FAIL] metadata: Identifier='${actual_identifier:-<missing>}' (expected com.sigilnest.launcher)"
    macos_die "signed bundle Identifier mismatch"
fi

actual_signature="$(awk '/^Signature=/{sub(/^Signature=/,""); print; exit}' "$WORK_DIR/metadata.out")"
actual_signature="$(sanitize_text "$actual_signature")"
if [ "$identity" = "-" ]; then
    if [ "$actual_signature" != "adhoc" ]; then
        macos_log "[FAIL] metadata: Signature='${actual_signature:-<missing>}' (expected adhoc)"
        macos_die "signed bundle is not ad-hoc"
    fi
else
    macos_log "[INFO] metadata: Signature='${actual_signature:-<missing>}' for custom identity"
fi

macos_log "[PASS] metadata: Identifier=com.sigilnest.launcher Signature=${actual_signature:-<missing>}"
macos_log "signed=$(sanitize_text "$APP") identity=$identity_label identifier=com.sigilnest.launcher"
