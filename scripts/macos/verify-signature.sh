#!/usr/bin/env bash
# Strictly verify the ad-hoc code signature of a SigilNest.app bundle.
#
# Usage:
#   scripts/macos/verify-signature.sh <SigilNest.app> [--report <path>]
#
# Checks (read-only; safe on a read-only mounted app):
#   * codesign --verify --strict --verbose=2 <app> (sealed bundle/resources)
#   * codesign --verify --strict --verbose=2 <app>/Contents/MacOS/sigilnest
#     and any other Mach-O files under Contents/ independently
#   * codesign --display --verbose=4 metadata:
#       - Identifier=com.sigilnest.launcher
#       - Signature=adhoc (this milestone only produces ad-hoc dev builds)
#       - CDHash present and well formed (recorded for Keychain ACL docs)
#   * codesign -d --entitlements :- contains no <key> entries (expected none
#     for ad-hoc development builds)
#   * spctl --assess --type execute --verbose=4 is recorded as [INFO] only;
#     rejection is expected for ad-hoc/unnotarized builds and never fails CI.
#
# Emits human-readable [PASS]/[FAIL]/[INFO]/[SKIP] lines plus a summary line,
# writes the same content atomically to --report when given, and exits
# non-zero if any check failed. Gatekeeper, SIP, and quarantine attributes are
# never modified; no secrets or raw HOME paths are printed.
# Compatible with macOS /bin/bash 3.2.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/macos/lib/common.sh
source "$script_dir/lib/common.sh"

REPO_ROOT="$(macos_repo_root)"
WORK_DIR=""
results_file=""
REPORT_TMP=""
report_done=0
passed=0
failed=0
info=0
skipped=0
observed_identifier=""
observed_signature=""
observed_cdhash=""
spctl_status="not-run"

usage() {
    cat <<'EOF'
Usage: scripts/macos/verify-signature.sh <SigilNest.app> [--report <path>]

Strictly verify the ad-hoc code signature of a SigilNest.app bundle.

Options:
  --report <path>   Write the PASS/FAIL/INFO/SKIP report atomically to <path>.
  -h, --help        Show usage.

Checks:
  1. codesign --verify --strict --verbose=2 on the bundle (covers sealed
     resources such as Contents/Resources and Info.plist).
  2. codesign --verify --strict --verbose=2 on Contents/MacOS/sigilnest and
     on any other Mach-O files under Contents/.
  3. codesign --display --verbose=4 metadata: Identifier must be
     com.sigilnest.launcher, Signature must be adhoc (M4.4.3 dev builds only),
     and CDHash must be present.
  4. codesign -d --entitlements :- must have no entitlement entries.
  5. spctl --assess --type execute --verbose=4 is informational only; an
     ad-hoc/unnotarized build is expected to be rejected and is recorded as
     [INFO], never as a failure.

Exit status is non-zero if any check emits [FAIL]. The script performs only
read-only operations on the app bundle (safe for read-only mounts), never
modifies Gatekeeper/SIP/quarantine attributes, and prints no secrets or raw
HOME paths.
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

summary_line() {
    printf 'macos signature summary: PASS=%s FAIL=%s INFO=%s SKIP=%s identifier=%s signature=%s cdhash=%s spctl=%s' \
        "$passed" "$failed" "$info" "$skipped" \
        "${observed_identifier:-none}" "${observed_signature:-none}" \
        "${observed_cdhash:-none}" "${spctl_status:-not-run}"
}

record() {
    local status="$1"
    local name="$2"
    local detail="${3:-}"
    local line=""
    if [ -n "$detail" ]; then
        line="[$status] $name: $detail"
    else
        line="[$status] $name"
    fi
    printf '%s\n' "$line" >>"$results_file"
    printf '%s\n' "$line"
    case "$status" in
        PASS) passed=$((passed + 1)) ;;
        FAIL) failed=$((failed + 1)) ;;
        INFO) info=$((info + 1)) ;;
        SKIP) skipped=$((skipped + 1)) ;;
        *)
            macos_die "internal error: unknown status '$status'"
            ;;
    esac
}

write_report() {
    local summary=""
    summary="$(summary_line)"
    if [ -n "$report" ] && [ -d "$report" ]; then
        printf '[FAIL] report: target path is a directory\n'
        failed=$((failed + 1))
        summary="$(summary_line)"
    elif [ -n "$report" ]; then
        local parent=""
        parent="$(dirname "$report")"
        if [ -n "$parent" ] && [ "$parent" != "." ]; then
            mkdir -p "$parent" 2>/dev/null || true
        fi
        REPORT_TMP="$(mktemp "${parent:-.}/.sigilnest-signature-report.XXXXXX" 2>/dev/null || true)"
        if [ -z "$REPORT_TMP" ]; then
            printf '[FAIL] report: unable to create temporary report file next to target\n'
            failed=$((failed + 1))
            summary="$(summary_line)"
        elif cp "$results_file" "$REPORT_TMP" 2>/dev/null && printf '%s\n' "$summary" >>"$REPORT_TMP" 2>/dev/null; then
            chmod 0644 "$REPORT_TMP" 2>/dev/null || true
            if mv -f "$REPORT_TMP" "$report" 2>/dev/null; then
                REPORT_TMP=""
            else
                rm -f "$REPORT_TMP" 2>/dev/null || true
                REPORT_TMP=""
                printf '[FAIL] report: unable to replace report file atomically\n'
                failed=$((failed + 1))
                summary="$(summary_line)"
            fi
        else
            rm -f "$REPORT_TMP" 2>/dev/null || true
            REPORT_TMP=""
            printf '[FAIL] report: unable to write temporary report file\n'
            failed=$((failed + 1))
            summary="$(summary_line)"
        fi
    fi
    printf '%s\n' "$summary" >>"$results_file"
    printf '%s\n' "$summary"
}

cleanup() {
    local status=$?
    trap - EXIT
    if [ "$status" -ne 0 ] && [ "$failed" -eq 0 ]; then
        record FAIL "signature-verification" "unexpected failure (exit status $status)"
    fi
    if [ "$report_done" -eq 0 ]; then
        report_done=1
        write_report || true
    fi
    if [ -n "$REPORT_TMP" ] && [ -f "$REPORT_TMP" ]; then
        rm -f "$REPORT_TMP" 2>/dev/null || true
    fi
    if [ -n "$WORK_DIR" ] && [ -d "$WORK_DIR" ]; then
        rm -rf "$WORK_DIR" || true
    fi
    if [ "$failed" -ne 0 ]; then
        exit 1
    fi
    exit "$status"
}

app=""
report=""

while [ "$#" -gt 0 ]; do
    case "$1" in
        --report)
            if [ "$#" -lt 2 ]; then
                macos_die "--report requires a path"
            fi
            report="$2"
            if [ -z "$report" ]; then
                macos_die "--report requires a non-empty path"
            fi
            shift 2
            ;;
        --report=*)
            report="${1#--report=}"
            if [ -z "$report" ]; then
                macos_die "--report requires a non-empty path"
            fi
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
if [ -n "$report" ]; then
    case "$report" in
        *$'\n'*|*$'\r'*) macos_die "invalid --report path (control characters are not allowed)" ;;
    esac
fi

macos_require_macos

if ! command -v codesign >/dev/null 2>&1; then
    macos_die "required macOS tool 'codesign' is unavailable"
fi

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
app_name="$(basename "$APP")"
app_name="$(sanitize_text "$app_name")"
info_plist="$APP/Contents/Info.plist"
main_exec="$APP/Contents/MacOS/sigilnest"

WORK_DIR="$(macos_mktemp_dir sigilnest-verify-signature)"
results_file="$WORK_DIR/results.txt"
: >"$results_file"
trap cleanup EXIT

# 1. Minimal bundle structure (structural validation is verify-bundle.sh's
#    job; these entries are required before signature verification makes sense).
structure_ok=1
if [ -f "$info_plist" ] && [ -r "$info_plist" ]; then
    record PASS "bundle-structure" "Contents/Info.plist present"
else
    record FAIL "bundle-structure" "Contents/Info.plist missing or unreadable"
    structure_ok=0
fi
if [ -f "$main_exec" ] && [ -r "$main_exec" ]; then
    record PASS "main-executable" "Contents/MacOS/sigilnest present"
else
    record FAIL "main-executable" "Contents/MacOS/sigilnest missing or unreadable"
    structure_ok=0
fi

# 2. Strict bundle verification (seals and validates resources including
#    Contents/Resources and Info.plist).
if codesign --verify --strict --verbose=2 "$APP" >"$WORK_DIR/verify-bundle.out" 2>&1; then
    record PASS "codesign-verify-strict" "codesign --verify --strict --verbose=2 $app_name passed"
else
    record FAIL "codesign-verify-strict" "$(summarize_output "$WORK_DIR/verify-bundle.out")"
fi
record INFO "sealed-resources" "Contents/Resources and Info.plist are covered by codesign --verify --strict (no separate resource check)"

# 3. Verify the main executable independently. Bundle signing signs it with
#    the bundle identifier, so its embedded Mach-O signature must verify on
#    its own as well.
if [ -f "$main_exec" ]; then
    if codesign --verify --strict --verbose=2 "$main_exec" >"$WORK_DIR/verify-main.out" 2>&1; then
        record PASS "codesign-verify-main-executable" "codesign --verify --strict --verbose=2 Contents/MacOS/sigilnest passed"
    else
        record FAIL "codesign-verify-main-executable" "$(summarize_output "$WORK_DIR/verify-main.out")"
    fi
else
    record SKIP "codesign-verify-main-executable" "Contents/MacOS/sigilnest missing"
fi

# 4. Inventory Mach-O files under Contents/ and verify any unexpected nested
#    Mach-O independently (bundle verification does not recursively validate
#    arbitrary extra code unless it is sealed as nested code).
if command -v file >/dev/null 2>&1; then
    : >"$WORK_DIR/files.txt"
    if find "$APP/Contents" -type f -print >"$WORK_DIR/files.raw" 2>"$WORK_DIR/find.err"; then
        LC_ALL=C sort "$WORK_DIR/files.raw" >"$WORK_DIR/files.txt"
        macho_count=0
        while IFS= read -r file_path; do
            if [ -z "$file_path" ]; then
                continue
            fi
            desc="$(file -b "$file_path" 2>/dev/null || true)"
            case "$desc" in
                *Mach-O*)
                    macho_count=$((macho_count + 1))
                    rel="${file_path#"$APP"/}"
                    if [ "$rel" != "Contents/MacOS/sigilnest" ]; then
                        rel_clean="$(sanitize_text "$rel")"
                        if codesign --verify --strict --verbose=2 "$file_path" >"$WORK_DIR/verify-nested.out" 2>&1; then
                            record PASS "nested-executable" "$rel_clean strict verification passed"
                        else
                            record FAIL "nested-executable" "$rel_clean: $(summarize_output "$WORK_DIR/verify-nested.out")"
                        fi
                    fi
                    ;;
                *)
                    ;;
            esac
        done <"$WORK_DIR/files.txt"
        record INFO "macho-inventory" "$macho_count Mach-O file(s) under Contents/ (main executable verified above; additional Mach-O files verified individually)"
    else
        record FAIL "macho-inventory" "unable to enumerate Contents/: $(summarize_output "$WORK_DIR/find.err")"
    fi
else
    record SKIP "macho-inventory" "file tool unavailable; nested Mach-O inventory not checked"
fi

# 5. Metadata: Identifier, Signature=adhoc, and CDHash presence.
#    `codesign --display --verbose=4` is equivalent to `codesign -dvvv`-style
#    display output; -d/--display with --verbose=4 includes Identifier,
#    Signature, and CDHash lines.
metadata_ok=0
if codesign --display --verbose=4 "$APP" >"$WORK_DIR/metadata.out" 2>&1; then
    metadata_ok=1
    observed_identifier="$(awk '/^Identifier=/{sub(/^Identifier=/,""); print; exit}' "$WORK_DIR/metadata.out")"
    observed_identifier="$(sanitize_text "$observed_identifier")"
    observed_signature="$(awk '/^Signature=/{sub(/^Signature=/,""); print; exit}' "$WORK_DIR/metadata.out")"
    observed_signature="$(sanitize_text "$observed_signature")"
    observed_cdhash="$(awk '/^CDHash=/{sub(/^CDHash=/,""); print; exit}' "$WORK_DIR/metadata.out")"
    observed_cdhash="$(sanitize_text "$observed_cdhash")"
else
    record FAIL "codesign-display" "$(summarize_output "$WORK_DIR/metadata.out")"
    record SKIP "bundle-identifier" "codesign metadata unavailable"
    record SKIP "signature-type" "codesign metadata unavailable"
    record SKIP "cdhash" "codesign metadata unavailable"
fi

if [ "$metadata_ok" -eq 1 ]; then
    if [ "$observed_identifier" = "com.sigilnest.launcher" ]; then
        record PASS "bundle-identifier" "Identifier=com.sigilnest.launcher"
    else
        record FAIL "bundle-identifier" "expected Identifier=com.sigilnest.launcher, got '${observed_identifier:-<missing>}'"
    fi

    if [ "$observed_signature" = "adhoc" ]; then
        record PASS "signature-type" "Signature=adhoc"
    else
        record FAIL "signature-type" "expected Signature=adhoc (M4.4.3 produces ad-hoc development builds only), got '${observed_signature:-<missing>}'"
    fi

    case "$observed_cdhash" in
        ""|*[!0-9a-fA-F]*)
            record FAIL "cdhash" "CDHash missing or malformed ('${observed_cdhash:-<missing>}')"
            ;;
        *)
            if [ "${#observed_cdhash}" -ge 32 ]; then
                record PASS "cdhash" "$observed_cdhash"
            else
                record FAIL "cdhash" "CDHash too short ('$observed_cdhash')"
            fi
            ;;
    esac
fi

# 6. Entitlements: no embedded entitlements are expected for this ad-hoc build.
ent_out="$WORK_DIR/entitlements.out"
ent_err="$WORK_DIR/entitlements.err"
if codesign -d --entitlements :- "$APP" >"$ent_out" 2>"$ent_err"; then
    ent_status=0
else
    ent_status=$?
fi

if [ "$ent_status" -ne 0 ]; then
    record FAIL "entitlements" "codesign -d --entitlements :- failed (exit $ent_status): $(summarize_output "$ent_err")"
elif grep -q '<key>' "$ent_out" 2>/dev/null; then
    ent_keys="$(sed -n 's/.*<key>\([^<]*\)<\/key>.*/\1/p' "$ent_out" | awk 'BEGIN{sep=""} {printf "%s%s", sep, $0; sep=","}')"
    record FAIL "entitlements" "unexpected entitlements present (expected none for ad-hoc development builds): $(sanitize_text "${ent_keys:-<unknown>}")"
else
    ent_nonwhite="$(LC_ALL=C tr -d '[:space:]' <"$ent_out" 2>/dev/null || true)"
    if [ -z "$ent_nonwhite" ] || grep -q '<dict' "$ent_out" 2>/dev/null; then
        record PASS "entitlements" "none (no embedded entitlements)"
    else
        record FAIL "entitlements" "unparseable entitlements output: $(summarize_output "$ent_out")"
    fi
fi

# 7. Gatekeeper assessment is informational only. An ad-hoc, unnotarized
#    build is expected to be rejected; this is recorded and never fails CI.
if command -v spctl >/dev/null 2>&1; then
    spctl_out="$WORK_DIR/spctl.out"
    if spctl --assess --type execute --verbose=4 "$APP" >"$spctl_out" 2>&1; then
        spctl_status="accepted"
    else
        spctl_status="rejected"
    fi
    spctl_reason="$(summarize_output "$spctl_out")"
    if [ -n "$spctl_reason" ]; then
        record INFO "spctl=$spctl_status" "informational only; ad-hoc/unnotarized builds are expected to be rejected and never fail CI: $spctl_reason"
    else
        record INFO "spctl=$spctl_status" "informational only; ad-hoc/unnotarized builds are expected to be rejected and never fail CI"
    fi
else
    record SKIP "spctl" "spctl unavailable; Gatekeeper assessment not recorded"
fi

if [ "$structure_ok" -ne 1 ]; then
    # Structure failures are already recorded as FAIL; this note keeps the
    # summary honest about why codesign checks may also have failed.
    record INFO "structure" "bundle structure is incomplete; signature checks above may report dependent failures"
fi

# Normal completion: cleanup trap writes the report and chooses exit status.
exit 0
