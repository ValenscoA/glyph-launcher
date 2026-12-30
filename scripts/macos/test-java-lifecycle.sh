#!/usr/bin/env bash
# SigilNest macOS managed Java lifecycle verification. GPL-3.0-only.
#
# Exercises the production SigilNest CLI/Rune managed Java workflow against
# live Adoptium Temurin on macOS: discovery/listing, install, marker and
# executable/release integrity, Mach-O architecture match, process execution,
# selection, corruption detection, repair, and removal. Everything runs in an
# isolated temporary HOME/data directory; real user data and system Java are
# never modified. Compatible with macOS /bin/bash 3.2.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/macos/lib/common.sh
. "$script_dir/lib/common.sh"

usage() {
    cat <<'EOF'
Usage: test-java-lifecycle.sh --binary <path-to-sigilnest> [options]

Options:
  --binary <path>   SigilNest executable to test (required)
  --majors <list>   Comma- or space-separated Java majors (default: 21)
  --extended        Use the CI matrix majors 8,17,25 (a major without an
                    upstream Temurin build for this architecture is SKIP)
  --report <path>   Write the sanitized PASS/FAIL/SKIP report to <path>
  --help            Show this help

Examples:
  test-java-lifecycle.sh --binary dist/macos/SigilNest.app/Contents/MacOS/sigilnest
  test-java-lifecycle.sh --binary ./target/release/sigilnest --extended --report /tmp/java-report.txt
EOF
}

binary=""
majors_arg=""
majors_given=0
extended=0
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
        --majors)
            [ "$#" -ge 2 ] || macos_die "--majors requires a list"
            majors_arg="$2"
            majors_given=1
            shift 2
            ;;
        --majors=*)
            majors_arg="${1#*=}"
            majors_given=1
            shift
            ;;
        --extended)
            extended=1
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

[ -n "$binary" ] || macos_die "--binary <path-to-sigilnest> is required"
macos_require_macos

binary_dir="$(cd "$(dirname "$binary")" 2>/dev/null && pwd)" || macos_die "SigilNest binary directory not found: $(basename "$binary")"
binary_abs="$binary_dir/$(basename "$binary")"
if [ ! -f "$binary_abs" ] || [ ! -x "$binary_abs" ]; then
    macos_die "SigilNest binary not found or not executable: $(basename "$binary")"
fi

if [ "$majors_given" -eq 1 ]; then
    majors_base="$(printf '%s' "$majors_arg" | tr ',' ' ')"
else
    if [ "$extended" -eq 1 ]; then
        majors_base="8 17 25"
    else
        majors_base="21"
    fi
fi
if [ "$extended" -eq 1 ] && [ "$majors_given" -eq 1 ]; then
    majors_base="$majors_base 8 17 25"
fi
majors=""
for candidate_major in $majors_base; do
    case "$candidate_major" in
        ''|*[!0-9]*) macos_die "invalid Java major '$candidate_major'" ;;
    esac
    case " $majors " in
        *" $candidate_major "*) ;;
        *) majors="$majors $candidate_major" ;;
    esac
done
majors="${majors# }"
[ -n "$majors" ] || macos_die "no Java majors selected"

if [ -z "$report" ]; then
    report="${TMPDIR:-/tmp}/sigilnest-macos-java-report.txt"
fi

work=""
work_real=""
home_dir=""
data_dir=""
data_dir_real=""
unrelated_cwd=""
results_file=""
LAST_OUTPUT=""
LAST_STATUS=0
LAST_ERROR=""
passed=0
failed=0
skipped=0
orig_home="${HOME:-}"
orig_tmpdir="${TMPDIR:-}"

work="$(macos_mktemp_dir sigilnest-macos-java)"
work_real="$(cd "$work" && pwd -P)"
home_dir="$work/home"
data_dir="$work/data"
unrelated_cwd="$work/unrelated cwd"
mkdir -p "$home_dir" "$data_dir" "$unrelated_cwd" "$work/tmp"
data_dir_real="$(cd "$data_dir" && pwd -P)"
results_file="$work/results.txt"
: > "$results_file"

host_raw="$(uname -m)"
host_arch="$(macos_arch_token "$host_raw")"
case "$host_arch" in
    arm64) expected_api_arch="aarch64" ;;
    x86_64) expected_api_arch="x64" ;;
    *) macos_die "unsupported host architecture '$host_arch'" ;;
esac

sanitize() {
    local text="$1"
    if [ -n "$work_real" ]; then
        text="${text//$work_real/<WORK>}"
    fi
    if [ -n "$work" ]; then
        text="${text//$work/<WORK>}"
    fi
    if [ -n "$data_dir" ]; then
        text="${text//$data_dir/<DATA>}"
    fi
    if [ -n "$home_dir" ]; then
        text="${text//$home_dir/<HOME>}"
    fi
    if [ -n "$orig_home" ] && [ "$orig_home" != "/" ]; then
        text="${text//$orig_home/<HOME>}"
    fi
    if [ -n "$orig_tmpdir" ] && [ "$orig_tmpdir" != "/" ]; then
        text="${text//$orig_tmpdir/<TMPDIR>}"
    fi
    text="$(printf '%s' "$text" | LC_ALL=C tr '\r\n' '  ' | LC_ALL=C tr -cd '\40-\176')"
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
        line="$status $name: $clean"
    else
        line="$status $name"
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
    local summary="macos java summary: PASS=$passed FAIL=$failed SKIP=$skipped"
    printf '%s\n' "$summary" >> "$results_file"
    printf '%s\n' "$summary"
    local parent=""
    parent="$(dirname "$report")"
    if [ -n "$parent" ] && [ "$parent" != "." ]; then
        mkdir -p "$parent"
    fi
    cp "$results_file" "$report"
    chmod 0644 "$report" 2>/dev/null || true
}

cleanup() {
    local status=$?
    trap - EXIT
    if [ "$status" -ne 0 ] && [ "$failed" -eq 0 ]; then
        failed=$((failed + 1))
        local line="FAIL macos-java-integration: unexpected failure (exit status $status)"
        printf '%s\n' "$line" >> "$results_file"
        printf '%s\n' "$line"
    fi
    write_report || true
    if [ -n "$work" ] && [ -d "$work" ]; then
        rm -rf "$work"
    fi
    if [ "$failed" -ne 0 ]; then
        exit 1
    fi
    exit "$status"
}
trap cleanup EXIT

# Isolate the launcher from the real user profile and any developer overrides.
export HOME="$home_dir"
export TMPDIR="$work/tmp"
unset SIGILNEST_DATA_DIR GLYPH_DATA_DIR SIGILNEST_RUNE_DIR GLYPH_RUNE_DIR
unset SIGILNEST_KEYRING_TEST_DIR GLYPH_KEYRING_TEST_DIR
unset SIGILNEST_JAVA_HOME GLYPH_JAVA_HOME JAVA_HOME

run_cli() {
    local out=""
    local status=0
    out="$(cd "$unrelated_cwd" && "$binary_abs" --data-dir "$data_dir" "$@" 2>&1)" && status=0 || status=$?
    LAST_OUTPUT="$out"
    LAST_STATUS="$status"
}

expect_cli() {
    local expected="$1"
    shift
    run_cli "$@"
    if [ "$LAST_STATUS" -ne "$expected" ]; then
        LAST_ERROR="sigilnest $* exited $LAST_STATUS (expected $expected): $LAST_OUTPUT"
        return 1
    fi
    return 0
}

json_string_field() {
    local file="$1"
    local key="$2"
    sed -n 's/.*"'"$key"'"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$file" | head -n 1
}

json_number_field() {
    local file="$1"
    local key="$2"
    sed -n 's/.*"'"$key"'"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$file" | head -n 1
}

is_sha256() {
    local value="$1"
    case "$value" in
        ''|*[!0-9A-Fa-f]*) return 1 ;;
    esac
    [ "${#value}" -eq 64 ]
}

list_has_healthy_managed() {
    local major="$1"
    local output="$2"
    printf '%s\n' "$output" | grep -E "^Java ${major} \\([^)]*\\) .*\\[managed\\]$" >/dev/null 2>&1
}

list_has_needs_repair() {
    local major="$1"
    local output="$2"
    printf '%s\n' "$output" | grep -E "^Java ${major} \\([^)]*\\) .*\\[managed, needs repair\\]$" >/dev/null 2>&1
}

list_has_any_managed() {
    local major="$1"
    local output="$2"
    printf '%s\n' "$output" | grep -E "^Java ${major} \\([^)]*\\) .*\\[managed" >/dev/null 2>&1
}

snapshot_system_java() {
    local target="$1"
    if [ -x /usr/libexec/java_home ]; then
        { /usr/libexec/java_home -V 2>&1 || true; } > "$target"
        { /usr/libexec/java_home 2>/dev/null || true; } >> "$target"
    else
        printf 'unavailable\n' > "$target"
    fi
}

run_major() {
    local major="$1"
    local prefix="java-$major"
    local java_root="$data_dir/java/$major"
    local java_root_real="$data_dir_real/java/$major"
    local jdk_home="$java_root/Contents/Home"
    local exe="$jdk_home/bin/java"
    local javac="$jdk_home/bin/javac"
    local marker="$java_root/.sigilnest-java.json"
    local release="$jdk_home/release"
    local step="$prefix-install-and-execute"
    local marker_major=""
    local marker_os=""
    local marker_arch=""
    local marker_api_arch=""
    local marker_home=""
    local marker_exec=""
    local marker_format=""
    local marker_size=""
    local marker_archive_sha=""
    local marker_release_sha=""
    local marker_exe_sha=""
    local actual_release_sha=""
    local actual_exe_sha=""
    local arch_output=""

    LAST_ERROR=""
    if ! expect_cli 0 java install "$major"; then
        case "$LAST_OUTPUT" in
            *"no Adoptium Temurin JDK is available"*|*"no usable Adoptium Temurin JDK"*)
                add_result "SKIP" "$prefix-install" "$LAST_ERROR"
                return 0
                ;;
        esac
        add_result "FAIL" "$step" "$LAST_ERROR"
        return 1
    fi

    if [ -e "$data_dir/java/.work-interrupted-check" ]; then
        add_result "FAIL" "$step" "stale interrupted-install work directory was not cleaned up"
        return 1
    fi
    if [ ! -f "$exe" ] || [ ! -x "$exe" ]; then
        add_result "FAIL" "$step" "managed Java executable missing or not executable at <managed>/java/$major/Contents/Home/bin/java"
        return 1
    fi
    if [ ! -x "$javac" ]; then
        add_result "FAIL" "$step" "managed javac executable missing or not executable; archive executable bits were not preserved"
        return 1
    fi
    if [ ! -f "$release" ]; then
        add_result "FAIL" "$step" "managed Contents/Home/release metadata file missing after install"
        return 1
    fi
    if [ ! -f "$marker" ]; then
        add_result "FAIL" "$step" "managed Java marker missing after install"
        return 1
    fi

    marker_major="$(json_number_field "$marker" major)"
    marker_os="$(json_string_field "$marker" os)"
    marker_arch="$(json_string_field "$marker" arch)"
    marker_api_arch="$(json_string_field "$marker" api_arch)"
    marker_home="$(json_string_field "$marker" home)"
    marker_exec="$(json_string_field "$marker" executable)"
    marker_format="$(json_string_field "$marker" archive_format)"
    marker_size="$(json_number_field "$marker" archive_size)"
    marker_archive_sha="$(json_string_field "$marker" archive_sha256)"
    marker_release_sha="$(json_string_field "$marker" release_sha256)"
    marker_exe_sha="$(json_string_field "$marker" executable_sha256)"

    if [ "$marker_major" != "$major" ]; then
        add_result "FAIL" "$step" "marker major '$marker_major' does not match requested Java $major"
        return 1
    fi
    if [ "$marker_os" != "osx" ]; then
        add_result "FAIL" "$step" "marker os '$marker_os' is not osx"
        return 1
    fi
    if [ "$marker_home" != "Contents/Home" ] || [ "$marker_exec" != "bin/java" ]; then
        add_result "FAIL" "$step" "marker layout home='$marker_home' executable='$marker_exec' is not macOS Contents/Home/bin/java"
        return 1
    fi
    if [ "$marker_format" != "tar.gz" ]; then
        add_result "FAIL" "$step" "marker archive format '$marker_format' is not macOS tar.gz"
        return 1
    fi
    case "$marker_size" in
        ''|*[!0-9]*)
            add_result "FAIL" "$step" "marker archive_size is missing or not numeric: '$marker_size'"
            return 1
            ;;
    esac
    if [ "$marker_size" -le 0 ]; then
        add_result "FAIL" "$step" "marker archive_size is not positive: $marker_size"
        return 1
    fi
    if ! is_sha256 "$marker_archive_sha"; then
        add_result "FAIL" "$step" "marker archive_sha256 is not a valid SHA-256 digest"
        return 1
    fi
    if [ "$marker_arch" != "$host_arch" ]; then
        add_result "FAIL" "$step" "marker arch '$marker_arch' does not match host architecture '$host_arch'"
        return 1
    fi
    if [ "$marker_api_arch" != "$expected_api_arch" ]; then
        add_result "FAIL" "$step" "marker api_arch '$marker_api_arch' does not match expected '$expected_api_arch' for $host_arch"
        return 1
    fi

    actual_release_sha="$(macos_sha256_file "$release")"
    actual_exe_sha="$(macos_sha256_file "$exe")"
    if [ "$marker_release_sha" != "$actual_release_sha" ]; then
        add_result "FAIL" "$step" "Contents/Home/release SHA-256 does not match marker release_sha256"
        return 1
    fi
    if [ "$marker_exe_sha" != "$actual_exe_sha" ]; then
        add_result "FAIL" "$step" "Contents/Home/bin/java SHA-256 does not match marker executable_sha256"
        return 1
    fi

    arch_output="$(lipo -archs "$exe" 2>/dev/null || true)"
    if [ -z "$arch_output" ]; then
        arch_output="$(file "$exe" 2>/dev/null || true)"
    fi
    case "$arch_output" in
        *"$host_arch"*) ;;
        *)
            add_result "FAIL" "$step" "Mach-O architecture '$arch_output' does not include host architecture '$host_arch'"
            return 1
            ;;
    esac

    if ! expect_cli 0 process-test --java "$exe"; then
        add_result "FAIL" "$step" "$LAST_ERROR"
        return 1
    fi
    case "$LAST_OUTPUT" in
        *"Java process exited with code 0"*) ;;
        *)
            add_result "FAIL" "$step" "java -version did not exit 0 through process-test: $LAST_OUTPUT"
            return 1
            ;;
    esac
    add_result "PASS" "$prefix-install-and-execute" "managed runtime installed under Contents/Home; archive size/SHA-256 verified by installer; marker hashes matched; architecture '$arch_output' matches host $host_arch; java -version exited 0"

    step="$prefix-selection"
    if ! expect_cli 0 java; then
        add_result "FAIL" "$step" "java listing failed after install: $LAST_ERROR"
        return 1
    fi
    if ! list_has_healthy_managed "$major" "$LAST_OUTPUT"; then
        add_result "FAIL" "$step" "installed runtime not listed as healthy managed: $LAST_OUTPUT"
        return 1
    fi
    if ! expect_cli 0 java set "$exe"; then
        add_result "FAIL" "$step" "java set managed runtime failed: $LAST_ERROR"
        return 1
    fi
    case "$LAST_OUTPUT" in
        *"Global Java set to Java $major"*) ;;
        *)
            add_result "FAIL" "$step" "unexpected java set output: $LAST_OUTPUT"
            return 1
            ;;
    esac
    if ! expect_cli 0 java --java "$exe"; then
        add_result "FAIL" "$step" "java --java managed runtime failed: $LAST_ERROR"
        return 1
    fi
    case "$LAST_OUTPUT" in
        "Java $major ("*) ;;
        *)
            add_result "FAIL" "$step" "unexpected java --java output: $LAST_OUTPUT"
            return 1
            ;;
    esac
    add_result "PASS" "$prefix-selection" "java listing reports healthy managed runtime; java set and java --java resolve it"

    step="$prefix-corruption-detection-and-repair"
    if ! printf '\n# corruption sentinel\n' >> "$release"; then
        add_result "FAIL" "$step" "could not modify disposable managed release metadata"
        return 1
    fi
    if ! expect_cli 0 java; then
        add_result "FAIL" "$step" "java listing failed after corruption: $LAST_ERROR"
        return 1
    fi
    if ! list_has_needs_repair "$major" "$LAST_OUTPUT"; then
        add_result "FAIL" "$step" "corruption not detected in java listing: $LAST_OUTPUT"
        return 1
    fi
    if ! expect_cli 0 java repair "$major"; then
        add_result "FAIL" "$step" "java repair failed: $LAST_ERROR"
        return 1
    fi
    case "$LAST_OUTPUT" in
        *"Repaired managed Java $major runtime"*) ;;
        *)
            add_result "FAIL" "$step" "unexpected java repair output: $LAST_OUTPUT"
            return 1
            ;;
    esac
    if ! expect_cli 0 java; then
        add_result "FAIL" "$step" "java listing failed after repair: $LAST_ERROR"
        return 1
    fi
    if list_has_needs_repair "$major" "$LAST_OUTPUT"; then
        add_result "FAIL" "$step" "runtime still needs repair after repair: $LAST_OUTPUT"
        return 1
    fi
    if ! list_has_healthy_managed "$major" "$LAST_OUTPUT"; then
        add_result "FAIL" "$step" "repaired runtime is not listed as healthy managed: $LAST_OUTPUT"
        return 1
    fi
    marker_release_sha="$(json_string_field "$marker" release_sha256)"
    marker_exe_sha="$(json_string_field "$marker" executable_sha256)"
    actual_release_sha="$(macos_sha256_file "$release")"
    actual_exe_sha="$(macos_sha256_file "$exe")"
    if [ "$marker_release_sha" != "$actual_release_sha" ] || [ "$marker_exe_sha" != "$actual_exe_sha" ]; then
        add_result "FAIL" "$step" "repaired runtime hashes do not match marker"
        return 1
    fi
    if ! expect_cli 0 process-test --java "$exe"; then
        add_result "FAIL" "$step" "repaired runtime process-test failed: $LAST_ERROR"
        return 1
    fi
    case "$LAST_OUTPUT" in
        *"Java process exited with code 0"*) ;;
        *)
            add_result "FAIL" "$step" "repaired runtime did not execute: $LAST_OUTPUT"
            return 1
            ;;
    esac
    add_result "PASS" "$prefix-corruption-detection-and-repair" "tampered release hash detected as needs-repair; java repair restored healthy runtime with matching marker hashes and java -version exit 0"

    step="$prefix-marker-corruption-detection"
    if ! cp "$marker" "$work/marker-backup-$major.json"; then
        add_result "FAIL" "$step" "could not back up disposable marker"
        return 1
    fi
    if ! printf '{"schema":1,"major":%s,"version":"tampered"}\n' "$major" > "$marker"; then
        add_result "FAIL" "$step" "could not corrupt disposable marker"
        return 1
    fi
    if ! expect_cli 0 java; then
        add_result "FAIL" "$step" "java listing failed after marker corruption: $LAST_ERROR"
        return 1
    fi
    if ! list_has_needs_repair "$major" "$LAST_OUTPUT"; then
        add_result "FAIL" "$step" "tampered marker not detected in java listing: $LAST_OUTPUT"
        return 1
    fi
    if ! cp "$work/marker-backup-$major.json" "$marker"; then
        add_result "FAIL" "$step" "could not restore disposable marker"
        return 1
    fi
    if ! expect_cli 0 java; then
        add_result "FAIL" "$step" "java listing failed after marker restore: $LAST_ERROR"
        return 1
    fi
    if ! list_has_healthy_managed "$major" "$LAST_OUTPUT"; then
        add_result "FAIL" "$step" "restored marker is not healthy: $LAST_OUTPUT"
        return 1
    fi
    add_result "PASS" "$prefix-marker-corruption-detection" "incomplete marker detected as needs-repair; restored marker healthy"

    step="$prefix-remove"
    if ! expect_cli 0 java remove "$major"; then
        add_result "FAIL" "$step" "java remove failed: $LAST_ERROR"
        return 1
    fi
    case "$LAST_OUTPUT" in
        *"Removed managed Java $major runtime"*) ;;
        *)
            add_result "FAIL" "$step" "unexpected java remove output: $LAST_OUTPUT"
            return 1
            ;;
    esac
    case "$LAST_OUTPUT" in
        *"Cleared global Java override"*) ;;
        *)
            add_result "FAIL" "$step" "remove did not clear global Java override: $LAST_OUTPUT"
            return 1
            ;;
    esac
    if [ -e "$java_root" ] || [ -e "$java_root_real" ]; then
        add_result "FAIL" "$step" "managed runtime directory remained after remove"
        return 1
    fi
    run_cli java
    if [ "$LAST_STATUS" -eq 0 ]; then
        if list_has_any_managed "$major" "$LAST_OUTPUT"; then
            add_result "FAIL" "$step" "removed runtime still listed as managed: $LAST_OUTPUT"
            return 1
        fi
    else
        case "$LAST_OUTPUT" in
            *"no Java runtime found"*) ;;
            *)
                add_result "FAIL" "$step" "java listing failed unexpectedly after remove: $LAST_OUTPUT"
                return 1
                ;;
        esac
    fi
    if [ -f "$data_dir/config.toml" ]; then
        if grep -F "$java_root_real" "$data_dir/config.toml" >/dev/null 2>&1 || grep -F "$java_root" "$data_dir/config.toml" >/dev/null 2>&1; then
            add_result "FAIL" "$step" "config.toml still references removed managed runtime"
            return 1
        fi
    fi
    add_result "PASS" "$prefix-remove" "managed runtime removed; global override cleared; directory absent and no managed listing remains"
    return 0
}

main_run() {
    local before_hash=""
    local after_hash=""
    local major=""

    # Seed a stale interrupted-install work directory; the next managed
    # install acquires the lock and must clean it up without touching runtimes.
    mkdir -p "$data_dir/java/.work-interrupted-check"
    printf 'partial\n' > "$data_dir/java/.work-interrupted-check/partial"
    touch -t 200001010000 "$data_dir/java/.work-interrupted-check"

    snapshot_system_java "$work/system-java-before.txt"
    before_hash="$(macos_sha256_file "$work/system-java-before.txt")"

    for major in $majors; do
        if ! run_major "$major"; then
            :
        fi
    done

    if [ -x /usr/libexec/java_home ]; then
        snapshot_system_java "$work/system-java-after.txt"
        after_hash="$(macos_sha256_file "$work/system-java-after.txt")"
        if [ "$before_hash" != "$after_hash" ]; then
            add_result "FAIL" "unrelated-system-java-unchanged" "/usr/libexec/java_home -V output changed during managed Java operations"
        else
            add_result "PASS" "unrelated-system-java-unchanged" "recorded /usr/libexec/java_home output unchanged"
        fi
    else
        add_result "PASS" "unrelated-system-java-unchanged" "no /usr/libexec/java_home present; nothing modified"
    fi
}

printf 'SigilNest macOS Java lifecycle: host_arch=%s majors=%s\n' "$host_arch" "$majors"
main_run
if [ "$failed" -ne 0 ]; then
    exit 1
fi
exit 0
