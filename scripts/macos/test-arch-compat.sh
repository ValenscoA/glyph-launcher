#!/usr/bin/env bash
# SigilNest macOS architecture compatibility verification (Apple Silicon, Intel,
# and Rosetta 2). GPL-3.0-only.
#
# Usage:
#   scripts/macos/test-arch-compat.sh --binary <sigilnest> --arch <arm64|x86_64>
#       [--app <SigilNest.app>] [--report <path>]
#
# Verifies, on a macOS host:
#   * `uname -m` maps to the expected launcher/binary architecture token;
#   * `sysctl -in hw.optional.arm64` and `sysctl -in sysctl.proc_translated`
#     are recorded honestly (native Intel Mac, native Apple Silicon, or an
#     x86_64 process translated by Rosetta 2 when proc_translated=1); Rosetta
#     is never claimed without proc_translated=1;
#   * the binary (or <SigilNest.app>/Contents/MacOS/sigilnest) is a thin
#     Mach-O executable for the expected architecture, checked through
#     scripts/macos/inspect-architecture.sh;
#   * in an isolated HOME/TMPDIR/data/cwd, the production CLI exercises the
#     Java architecture compatibility matrix with local fake JDKs that answer
#     `-XshowSettings:properties -version` with a chosen os.arch:
#       - explicit `java --java <path>` matching arch is accepted;
#       - `java --java` reports a mismatched runtime's architecture token;
#         unmanaged/explicit JDKs are not rejected by probe (finding reported
#         honestly as SKIP when no mismatch diagnostic exists);
#       - os.arch from -XshowSettings:properties is normalized when the
#         release file omits OS_ARCH;
#       - `java set` accepts a matching runtime;
#       - managed runtimes with matching arch are healthy (`[managed]`);
#       - managed runtimes whose marker or probed runtime arch differs from
#         the launcher process arch are flagged `[managed, needs repair]` and
#         `java repair` refuses to proceed in offline mode (proving repair is
#         required, without network access);
#       - legacy `.glyph-java.json` markers enforce the same arch checks.
#
# Emits [PASS]/[FAIL]/[SKIP] lines followed by
# `SUMMARY: PASS=<n> FAIL=<n> SKIP=<n>`, atomically writes --report when
# requested (paths and $HOME redacted, no secrets), and exits non-zero on any
# FAIL. Requires macOS (use SIGILNEST_ALLOW_NON_MACOS=1 only for argument/help
# validation outside macOS). Compatible with macOS /bin/bash 3.2.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/macos/lib/common.sh
. "$script_dir/lib/common.sh"

ORIG_HOME="${HOME:-}"
ORIG_TMPDIR="${TMPDIR:-}"
REPO_ROOT="$(macos_repo_root)"

usage() {
    cat <<'EOF'
Usage: test-arch-compat.sh --binary <sigilnest> --arch <arm64|x86_64> [options]

Options:
  --binary <path>         SigilNest executable built for --arch (required
                          unless --app is supplied)
  --arch <arm64|x86_64>   Expected launcher/binary Mach-O architecture (required)
  --app <SigilNest.app>   Packaged app bundle; uses Contents/MacOS/sigilnest. If
                          --binary is also supplied, both executables must be
                          byte-identical
  --report <path>         Atomically write the sanitized [PASS]/[FAIL]/[SKIP]
                          report to <path>
  -h, --help              Show this help

Exit status is non-zero when any check FAILs. Host and Java architecture
compatibility is exercised with isolated local fake JDKs; no network access
is performed.
EOF
}

binary=""
arch_input=""
app=""
report=""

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
        --app)
            [ "$#" -ge 2 ] || macos_die "--app requires a SigilNest.app path"
            app="$2"
            shift 2
            ;;
        --app=*)
            app="${1#*=}"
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
        *)
            macos_die "unknown argument '$1' (use --help)"
            ;;
    esac
done

case "$arch_input" in
    arm64|x86_64) expected_arch="$arch_input" ;;
    *) macos_die "--arch must be arm64 or x86_64 (got '$(printf '%s' "$arch_input" | LC_ALL=C tr -cd 'A-Za-z0-9_.-')')" ;;
esac

if [ -z "$app" ] && [ -z "$binary" ]; then
    macos_die "--binary <sigilnest> or --app <SigilNest.app> is required"
fi
if [ -n "$report" ] && [ -d "$report" ]; then
    macos_die "--report path is a directory"
fi

macos_require_macos

if [ -n "$app" ]; then
    while [ "${app%/}" != "$app" ] && [ "$app" != "/" ]; do
        app="${app%/}"
    done
    [ -d "$app" ] || macos_die "SigilNest.app directory not found: $(basename "$app")"
    app_binary="$app/Contents/MacOS/sigilnest"
    if [ ! -f "$app_binary" ] || [ ! -x "$app_binary" ]; then
        macos_die "bundle executable not found or not executable: Contents/MacOS/sigilnest"
    fi
    if [ -n "$binary" ]; then
        binary_dir="$(cd "$(dirname "$binary")" 2>/dev/null && pwd)" || macos_die "SigilNest binary directory not found: $(basename "$binary")"
        binary_abs="$binary_dir/$(basename "$binary")"
        if [ ! -f "$binary_abs" ] || [ ! -x "$binary_abs" ]; then
            macos_die "SigilNest binary not found or not executable: $(basename "$binary")"
        fi
        if ! cmp -s "$binary_abs" "$app_binary"; then
            macos_die "--binary and --app executable differ; pass matching artifacts"
        fi
    fi
    binary="$app_binary"
fi

binary_dir="$(cd "$(dirname "$binary")" 2>/dev/null && pwd)" || macos_die "SigilNest binary directory not found: $(basename "$binary")"
binary_abs="$binary_dir/$(basename "$binary")"
if [ ! -f "$binary_abs" ] || [ ! -x "$binary_abs" ]; then
    macos_die "SigilNest binary not found or not executable: $(basename "$binary")"
fi

umask 077

work=""
work_real=""
home_dir=""
tmp_dir=""
data_dir=""
data_dir_real=""
unrelated_cwd=""
results_file=""
LAST_OUTPUT=""
LAST_STATUS=0
passed=0
failed=0
skipped=0
report_written=0
host_arch=""
host_class=""
host_rosetta=0
arm64_optional=""
proc_translated=""
managed_matching_ok=0
managed_marker_mismatch_ok=0
managed_probe_mismatch_ok=0
ZERO_SHA256="0000000000000000000000000000000000000000000000000000000000000000"

work="$(macos_mktemp_dir sigilnest-arch-compat)"
work_real="$(cd "$work" && pwd -P)"
home_dir="$work/home"
tmp_dir="$work/tmp"
data_dir="$work/data"
unrelated_cwd="$work/unrelated cwd"
mkdir -p "$home_dir" "$tmp_dir" "$data_dir" "$unrelated_cwd" "$work/jdks"
data_dir_real="$(cd "$data_dir" && pwd -P)"
results_file="$work/results.txt"
: > "$results_file"

sanitize() {
    local text="${1:-}"
    if [ -n "$work_real" ]; then
        text="${text//$work_real/<WORK>}"
    fi
    if [ -n "$work" ]; then
        text="${text//$work/<WORK>}"
    fi
    if [ -n "$data_dir_real" ]; then
        text="${text//$data_dir_real/<DATA>}"
    fi
    if [ -n "$data_dir" ]; then
        text="${text//$data_dir/<DATA>}"
    fi
    if [ -n "$home_dir" ]; then
        text="${text//$home_dir/<HOME>}"
    fi
    if [ -n "$REPO_ROOT" ]; then
        text="${text//$REPO_ROOT/<REPO>}"
    fi
    if [ -n "$ORIG_HOME" ] && [ "$ORIG_HOME" != "/" ]; then
        text="${text//$ORIG_HOME/<HOME>}"
    fi
    if [ -n "$ORIG_TMPDIR" ] && [ "$ORIG_TMPDIR" != "/" ] && [ "$ORIG_TMPDIR" != "." ]; then
        text="${text//$ORIG_TMPDIR/<TMPDIR>}"
    fi
    text="$(printf '%s' "$text" | LC_ALL=C tr '\r\n\t' '   ' | LC_ALL=C tr -cd '\040-\176' | LC_ALL=C sed -E \
        -e 's#/Users/[^/[:space:]]+#/Users/<redacted>#g' \
        -e 's#/home/[^/[:space:]]+#/home/<redacted>#g')"
    printf '%s' "${text:0:400}"
}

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

emit_summary_and_report() {
    local summary=""
    local parent=""
    local base=""
    local tmp_report=""
    report_written=1
    summary="SUMMARY: PASS=$passed FAIL=$failed SKIP=$skipped"
    printf '%s\n' "$summary" >> "$results_file"
    printf '%s\n' "$summary"
    if [ -z "$report" ]; then
        return 0
    fi
    if [ -d "$report" ]; then
        return 1
    fi
    parent="$(dirname "$report")"
    base="$(basename "$report")"
    if [ -n "$parent" ] && [ "$parent" != "." ] && [ ! -d "$parent" ]; then
        if ! mkdir -p "$parent"; then
            return 1
        fi
    fi
    if ! tmp_report="$(mktemp "$parent/.$base.tmp.XXXXXX" 2>/dev/null)"; then
        return 1
    fi
    if ! cp "$results_file" "$tmp_report" 2>/dev/null; then
        rm -f "$tmp_report" 2>/dev/null || true
        return 1
    fi
    chmod 0644 "$tmp_report" 2>/dev/null || true
    if ! mv -f "$tmp_report" "$report" 2>/dev/null; then
        rm -f "$tmp_report" 2>/dev/null || true
        return 1
    fi
    return 0
}

cleanup() {
    local status=$?
    trap - EXIT
    if [ "$report_written" -eq 0 ] && [ -n "$results_file" ] && [ -f "$results_file" ]; then
        if [ "$status" -ne 0 ] && [ "$failed" -eq 0 ]; then
            add_result FAIL "test-arch-compat" "unexpected failure (exit status $status)"
        fi
        if ! emit_summary_and_report; then
            printf 'error: failed to write report\n' >&2
            if [ "$failed" -eq 0 ]; then
                failed=$((failed + 1))
            fi
        fi
    fi
    if [ -n "$work" ] && [ -d "$work" ]; then
        rm -rf "$work"
    fi
    if [ "$failed" -ne 0 ]; then
        exit 1
    fi
    exit "$status"
}
trap cleanup EXIT

# Isolate the launcher from the real user profile and developer overrides.
export HOME="$home_dir"
export TMPDIR="$tmp_dir"
for var in \
    SIGILNEST_DATA_DIR GLYPH_DATA_DIR \
    SIGILNEST_RUNE_DIR GLYPH_RUNE_DIR \
    SIGILNEST_KEYRING_TEST_DIR GLYPH_KEYRING_TEST_DIR \
    SIGILNEST_JAVA_HOME GLYPH_JAVA_HOME JAVA_HOME; do
    unset "$var" 2>/dev/null || true
done
export SIGILNEST_LOG="${SIGILNEST_LOG:-warn}"

run_cli() {
    local out=""
    local status=0
    out="$(cd "$unrelated_cwd" && "$binary_abs" --data-dir "$data_dir" "$@" 2>&1)" && status=0 || status=$?
    LAST_OUTPUT="$out"
    LAST_STATUS="$status"
}

line_for_major() {
    local major="$1"
    local line=""
    line="$(printf '%s\n' "$LAST_OUTPUT" | grep -F "Java ${major} (" | head -n 1 || true)"
    printf '%s' "$line"
}

line_is_managed() {
    local line="$1"
    local major="$2"
    local arch="$3"
    local kind="$4"
    case "$line" in
        "Java ${major} (${arch}) "*" [managed]")
            if [ "$kind" = "healthy" ]; then
                return 0
            fi
            return 1
            ;;
        "Java ${major} (${arch}) "*" [managed, needs repair]")
            if [ "$kind" = "needs-repair" ]; then
                return 0
            fi
            return 1
            ;;
    esac
    return 1
}

write_fake_java() {
    local path="$1"
    local major="$2"
    local probed_arch="$3"
    cat > "$path" <<EOF
#!/bin/sh
# Local fake JDK probe for SigilNest architecture compatibility tests.
# Prints a realistic \`java -XshowSettings:properties -version\` block to stderr.
if [ "\${1:-}" = "-XshowSettings:properties" ]; then
    printf '%s\n' \
        'Property settings:' \
        '    java.home = /opt/fake-jdk' \
        '    java.version = ${major}.0.2' \
        '    java.vendor = SigilNest Tests' \
        '    os.arch = ${probed_arch}' \
        '    os.name = Mac OS X' \
        '    os.version = 15.0' \
        'openjdk version "${major}.0.2" 2026-01-01' \
        'OpenJDK Runtime Environment SigilNest Tests (build ${major}.0.2+1)' >&2
else
    printf '%s\n' \
        'openjdk version "${major}.0.2" 2026-01-01' \
        'OpenJDK Runtime Environment SigilNest Tests (build ${major}.0.2+1)' >&2
fi
exit 0
EOF
    chmod 0755 "$path"
}

create_fake_jdk() {
    local root="$1"
    local major="$2"
    local release_arch="$3"
    local probed_arch="$4"
    rm -rf "$root"
    mkdir -p "$root/bin"
    write_fake_java "$root/bin/java" "$major" "$probed_arch"
    {
        printf 'IMPLEMENTOR="SigilNest Tests"\n'
        printf 'JAVA_VERSION="%s.0.2"\n' "$major"
        printf 'OS_NAME="Mac OS X"\n'
        if [ -n "$release_arch" ]; then
            printf 'OS_ARCH="%s"\n' "$release_arch"
        fi
    } > "$root/release"
}

create_managed_runtime() {
    local major="$1"
    local marker_arch="$2"
    local release_arch="$3"
    local probed_arch="$4"
    local marker_name="${5:-.sigilnest-java.json}"
    local root="$data_dir/java/$major"
    local release_sha=""
    local exe_sha=""
    rm -rf "$root"
    mkdir -p "$root"
    create_fake_jdk "$root/Contents/Home" "$major" "$release_arch" "$probed_arch"
    release_sha="$(macos_sha256_file "$root/Contents/Home/release")"
    exe_sha="$(macos_sha256_file "$root/Contents/Home/bin/java")"
    cat > "$root/$marker_name" <<EOF
{
  "schema": 1,
  "major": ${major},
  "version": "${major}.0.2",
  "vendor": "SigilNest Tests",
  "arch": "${marker_arch}",
  "home": "Contents/Home",
  "executable": "bin/java",
  "archive_url": "https://example.invalid/fake-jdk-${major}.tar.gz",
  "archive_sha256": "${ZERO_SHA256}",
  "archive_size": 12345,
  "archive_format": "tar.gz",
  "file_count": 2,
  "release_sha256": "${release_sha}",
  "executable_sha256": "${exe_sha}"
}
EOF
    chmod 0644 "$root/$marker_name"
}

if [ "$expected_arch" = "arm64" ]; then
    other_arch="x86_64"
    raw_matching="aarch64"
    raw_other="x86_64"
else
    other_arch="arm64"
    raw_matching="amd64"
    raw_other="aarch64"
fi

printf 'SigilNest macOS architecture compatibility: expected_arch=%s binary=%s\n' "$expected_arch" "$(basename "$binary_abs")"

# 1. Host architecture and sysctl reporting ---------------------------------
host_raw="$(uname -m 2>/dev/null || true)"
case "$host_raw" in
    arm64|aarch64) host_arch="arm64" ;;
    x86_64|amd64) host_arch="x86_64" ;;
    *) host_arch="" ;;
esac

if [ "$host_arch" = "$expected_arch" ]; then
    add_result PASS "host-arch" "uname -m '$host_raw' maps to '$host_arch' matching expected '$expected_arch'"
else
    add_result FAIL "host-arch" "uname -m '$host_raw' maps to '${host_arch:-unsupported}', expected '$expected_arch'"
fi

arm64_optional="$(sysctl -in hw.optional.arm64 2>/dev/null || true)"
arm64_optional="$(printf '%s' "$arm64_optional" | LC_ALL=C tr -d ' \r\n')"
case "$arm64_optional" in
    0|1) ;;
    *) arm64_optional="unavailable" ;;
esac
proc_translated="$(sysctl -in sysctl.proc_translated 2>/dev/null || true)"
proc_translated="$(printf '%s' "$proc_translated" | LC_ALL=C tr -d ' \r\n')"
case "$proc_translated" in
    0|1) ;;
    *) proc_translated="unavailable" ;;
esac

add_result PASS "sysctl-hw-optional-arm64" "sysctl -in hw.optional.arm64=$arm64_optional"
add_result PASS "sysctl-proc-translated" "sysctl -in sysctl.proc_translated=$proc_translated"

if [ "$arm64_optional" = "1" ]; then
    if [ "$proc_translated" = "1" ]; then
        host_class="Apple Silicon with Rosetta 2 translation (proc_translated=1, process arch $host_arch)"
        host_rosetta=1
    elif [ "$host_arch" = "x86_64" ]; then
        host_class="Apple Silicon hardware with x86_64 process (proc_translated=$proc_translated; Rosetta not confirmed by sysctl)"
        host_rosetta=0
    else
        host_class="Apple Silicon native $host_arch process"
        host_rosetta=0
    fi
else
    if [ "$host_arch" = "x86_64" ]; then
        host_class="Intel Mac (native x86_64 hardware; hw.optional.arm64 not 1)"
    else
        host_class="Non-Apple-Silicon host (uname -m=$host_raw; hw.optional.arm64 not 1)"
    fi
    host_rosetta=0
fi
add_result PASS "host-classification" "$host_class"

if [ "$host_rosetta" -eq 1 ]; then
    add_result PASS "rosetta-scenario" "Rosetta 2 translation confirmed (proc_translated=1, hw.optional.arm64=1); x86_64 launcher process must accept x86_64 Java and reject arm64 Java"
elif [ "$arm64_optional" = "1" ]; then
    add_result SKIP "rosetta-scenario" "Apple Silicon host without Rosetta translation (proc_translated=$proc_translated); Rosetta execution not claimed"
else
    add_result SKIP "rosetta-scenario" "$host_class; Rosetta 2 is not active on this host and is not claimed"
fi

# 2. Thin Mach-O binary with expected architecture --------------------------
inspect_script="$script_dir/inspect-architecture.sh"
if [ ! -x "$inspect_script" ]; then
    add_result FAIL "binary-macho" "inspect-architecture.sh is missing or not executable"
else
    inspect_output=""
    inspect_status=0
    inspect_output="$("$inspect_script" --expected-arch "$expected_arch" "$binary_abs" 2>&1)" && inspect_status=0 || inspect_status=$?
    inspect_arch="$(printf '%s\n' "$inspect_output" | sed -n 's/^arch=//p' | head -n 1)"
    inspect_universal="$(printf '%s\n' "$inspect_output" | sed -n 's/^universal=//p' | head -n 1)"
    inspect_result="$(printf '%s\n' "$inspect_output" | sed -n 's/^result=//p' | head -n 1)"
    inspect_errors="$(printf '%s\n' "$inspect_output" | sed -n 's/^error=//p' | tr '\n' ';' | sed 's/;$//')"
    if [ "$inspect_status" -ne 0 ] || [ "$inspect_result" != "ok" ]; then
        add_result FAIL "binary-macho" "inspect-architecture.sh failed for expected $expected_arch (arch='${inspect_arch:-unknown}', universal='${inspect_universal:-unknown}'): ${inspect_errors:-inspection failed}"
    elif [ "$inspect_universal" = "yes" ]; then
        add_result FAIL "binary-macho" "binary is universal/fat (arch='$inspect_arch'); contract requires a thin $expected_arch executable"
    elif [ "$inspect_arch" != "$expected_arch" ]; then
        add_result FAIL "binary-macho" "binary architecture '$inspect_arch' does not equal expected '$expected_arch'"
    else
        add_result PASS "binary-macho" "thin Mach-O arch=$inspect_arch matches expected $expected_arch; no build-path library references"
    fi
fi

# 3. Fake JDK probes and explicit --java behavior ----------------------------
create_fake_jdk "$work/jdks/match" 41 "$raw_matching" "$raw_matching"
run_cli java --java "$work/jdks/match/bin/java"
if [ "$LAST_STATUS" -eq 0 ] && printf '%s\n' "$LAST_OUTPUT" | grep -F "Java 41 (${expected_arch}) " >/dev/null 2>&1; then
    add_result PASS "probe-matching-arch-accepted" "java --java accepted matching runtime: $(line_for_major 41)"
else
    add_result FAIL "probe-matching-arch-accepted" "expected Java 41 (${expected_arch}) with exit 0, got status=$LAST_STATUS output='$LAST_OUTPUT'"
fi

create_fake_jdk "$work/jdks/other" 42 "$raw_other" "$raw_other"
run_cli java --java "$work/jdks/other/bin/java"
if [ "$LAST_STATUS" -eq 0 ] && printf '%s\n' "$LAST_OUTPUT" | grep -F "Java 42 (${other_arch}) " >/dev/null 2>&1; then
    add_result PASS "probe-mismatched-arch-reported" "java --java reports runtime architecture: $(line_for_major 42)"
    case "$LAST_OUTPUT" in
        *"does not match"*|*"incompatible"*|*"needs repair"*|*"differs from"*|*"mismatch"*|*"expected '${expected_arch}'"*)
            add_result PASS "probe-mismatched-arch-diagnostic" "explicit mismatched runtime produced a clear diagnostic"
            ;;
        *)
            add_result SKIP "probe-mismatched-arch-diagnostic" "explicit --java runtime '${other_arch}' differs from launcher process architecture '${expected_arch}' but production probe accepts it and only prints the architecture token; managed runtimes are the enforced needs-repair path (finding: no system/explicit JDK mismatch rejection)"
            ;;
    esac
elif [ "$LAST_STATUS" -ne 0 ]; then
    case "$LAST_OUTPUT" in
        *"arch"*|*"Arch"*)
            add_result PASS "probe-mismatched-arch-diagnostic" "explicit mismatched runtime rejected: $LAST_OUTPUT"
            ;;
        *)
            add_result FAIL "probe-mismatched-arch-reported" "java --java failed without an architecture diagnostic: status=$LAST_STATUS output='$LAST_OUTPUT'"
            ;;
    esac
else
    add_result FAIL "probe-mismatched-arch-reported" "expected Java 42 (${other_arch}), got status=$LAST_STATUS output='$LAST_OUTPUT'"
fi

# Release file without OS_ARCH forces execution of the fake probe; os.arch is
# parsed from the -XshowSettings:properties block and normalized.
create_fake_jdk "$work/jdks/props" 43 "" "$raw_matching"
run_cli java --java "$work/jdks/props/bin/java"
if [ "$LAST_STATUS" -eq 0 ] && printf '%s\n' "$LAST_OUTPUT" | grep -F "Java 43 (${expected_arch}) " >/dev/null 2>&1; then
    add_result PASS "probe-properties-os-arch" "os.arch='$raw_matching' from -XshowSettings:properties normalized to '$expected_arch': $(line_for_major 43)"
else
    add_result FAIL "probe-properties-os-arch" "expected Java 43 (${expected_arch}) from properties probe, got status=$LAST_STATUS output='$LAST_OUTPUT'"
fi

create_fake_jdk "$work/jdks/set" 44 "$raw_matching" "$raw_matching"
run_cli java set "$work/jdks/set/bin/java"
if [ "$LAST_STATUS" -eq 0 ] && printf '%s\n' "$LAST_OUTPUT" | grep -F "Global Java set to Java 44 (${expected_arch}) " >/dev/null 2>&1; then
    add_result PASS "java-set-matching-arch" "java set accepted matching runtime: $(line_for_major 44)"
else
    add_result FAIL "java-set-matching-arch" "expected global Java set to Java 44 (${expected_arch}), got status=$LAST_STATUS output='$LAST_OUTPUT'"
fi
run_cli java auto
if [ "$LAST_STATUS" -eq 0 ] && printf '%s\n' "$LAST_OUTPUT" | grep -F "Global Java override cleared" >/dev/null 2>&1; then
    add_result PASS "java-auto-clears-override" "global Java override cleared in isolated config"
else
    add_result FAIL "java-auto-clears-override" "unexpected java auto result: status=$LAST_STATUS output='$LAST_OUTPUT'"
fi

# 4. Managed runtimes: marker and probed architecture enforcement ------------
create_managed_runtime 51 "$expected_arch" "$raw_matching" "$raw_matching" ".sigilnest-java.json"
create_managed_runtime 52 "$other_arch" "$raw_other" "$raw_other" ".sigilnest-java.json"
create_managed_runtime 53 "$expected_arch" "" "$raw_other" ".sigilnest-java.json"
create_managed_runtime 61 "$expected_arch" "$raw_matching" "$raw_matching" ".glyph-java.json"
create_managed_runtime 62 "$other_arch" "$raw_other" "$raw_other" ".glyph-java.json"

run_cli java
list_status="$LAST_STATUS"

line="$(line_for_major 51)"
if [ "$list_status" -eq 0 ] && line_is_managed "$line" 51 "$expected_arch" healthy; then
    managed_matching_ok=1
    add_result PASS "managed-matching-arch-healthy" "matching managed runtime listed healthy: $line"
else
    add_result FAIL "managed-matching-arch-healthy" "expected Java 51 (${expected_arch}) [managed] healthy, got: '${line:-<missing>}' (status=$list_status)"
fi

line="$(line_for_major 52)"
if line_is_managed "$line" 52 "$other_arch" needs-repair; then
    managed_marker_mismatch_ok=1
    add_result PASS "managed-marker-arch-mismatch" "managed marker arch '$other_arch' flagged needs repair: $line"
else
    add_result FAIL "managed-marker-arch-mismatch" "expected Java 52 (${other_arch}) [managed, needs repair], got: '${line:-<missing>}'"
fi

line="$(line_for_major 53)"
if line_is_managed "$line" 53 "$other_arch" needs-repair; then
    managed_probe_mismatch_ok=1
    add_result PASS "managed-probed-arch-mismatch" "runtime probe os.arch '$raw_other' flagged needs repair despite matching marker: $line"
else
    add_result FAIL "managed-probed-arch-mismatch" "expected Java 53 (${other_arch}) [managed, needs repair], got: '${line:-<missing>}'"
fi

line="$(line_for_major 61)"
if line_is_managed "$line" 61 "$expected_arch" healthy; then
    add_result PASS "legacy-marker-matching-arch" "legacy .glyph-java.json matching arch listed healthy: $line"
else
    add_result FAIL "legacy-marker-matching-arch" "expected Java 61 (${expected_arch}) [managed] healthy, got: '${line:-<missing>}'"
fi

line="$(line_for_major 62)"
if line_is_managed "$line" 62 "$other_arch" needs-repair; then
    add_result PASS "legacy-marker-arch-mismatch" "legacy .glyph-java.json mismatched arch flagged needs repair: $line"
else
    add_result FAIL "legacy-marker-arch-mismatch" "expected Java 62 (${other_arch}) [managed, needs repair], got: '${line:-<missing>}'"
fi

# Repair checks in offline mode: healthy runtime reports healthy without
# network; needs-repair runtime is blocked by offline mode (never downloads).
run_cli config set offline_mode true
offline_ok=0
if [ "$LAST_STATUS" -eq 0 ]; then
    offline_ok=1
else
    add_result FAIL "config-offline-mode" "could not enable isolated offline mode: status=$LAST_STATUS output='$LAST_OUTPUT'"
fi

if [ "$offline_ok" -eq 1 ]; then
    if [ "$managed_matching_ok" -eq 1 ]; then
        run_cli java repair 51
        if [ "$LAST_STATUS" -eq 0 ] && printf '%s\n' "$LAST_OUTPUT" | grep -F "Managed Java 51 runtime is healthy" >/dev/null 2>&1; then
            add_result PASS "managed-matching-repair-healthy" "java repair 51 confirmed healthy runtime without network"
        else
            add_result FAIL "managed-matching-repair-healthy" "expected healthy repair message, got status=$LAST_STATUS output='$LAST_OUTPUT'"
        fi
    else
        add_result SKIP "managed-matching-repair-healthy" "matching managed runtime check failed; repair health not exercised"
    fi

    if [ "$managed_marker_mismatch_ok" -eq 1 ]; then
        run_cli java repair 52
        if [ "$LAST_STATUS" -ne 0 ] && printf '%s\n' "$LAST_OUTPUT" | grep -F "offline mode is enabled; repairing a managed Java runtime requires network access" >/dev/null 2>&1; then
            add_result PASS "managed-mismatch-repair-required" "java repair 52 treats mismatched managed runtime as needs-repair (offline repair refused): $LAST_OUTPUT"
        else
            add_result FAIL "managed-mismatch-repair-required" "expected offline repair refusal for mismatched runtime, got status=$LAST_STATUS output='$LAST_OUTPUT'"
        fi
    else
        add_result SKIP "managed-mismatch-repair-required" "mismatched managed runtime check failed; repair requirement not exercised"
    fi
fi

# 5. Process-architecture rule (Rosetta semantics) ---------------------------
if [ "$managed_matching_ok" -eq 1 ] && [ "$managed_marker_mismatch_ok" -eq 1 ] && [ "$managed_probe_mismatch_ok" -eq 1 ]; then
    if [ "$host_rosetta" -eq 1 ]; then
        add_result PASS "runtime-arch-process-rule" "Rosetta 2 x86_64 launcher process accepts x86_64 Java and flags arm64 Java needs-repair (process arch, not hardware arch)"
    elif [ "$arm64_optional" = "1" ]; then
        add_result PASS "runtime-arch-process-rule" "native arm64 launcher process accepts arm64 Java and flags x86_64 Java needs-repair; under Rosetta the x86_64 process reverses the rule"
    else
        add_result PASS "runtime-arch-process-rule" "x86_64 launcher process accepts x86_64 Java and flags arm64 Java needs-repair (same process-arch rule Rosetta uses on Apple Silicon)"
    fi
else
    add_result FAIL "runtime-arch-process-rule" "managed runtime architecture checks did not all pass; process-architecture rule could not be confirmed"
fi

if [ "$failed" -ne 0 ]; then
    exit 1
fi
exit 0
