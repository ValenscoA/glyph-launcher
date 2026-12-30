#!/usr/bin/env bash
# SigilNest macOS packaged GUI startup verification. GPL-3.0-only.
#
# Usage:
#   scripts/macos/test-gui-startup.sh --app <SigilNest.app> \
#       [--data-dir <dir>] [--report <path>]
#
# Launches the packaged bundle executable ($APP/Contents/MacOS/sigilnest)
# without CLI subcommands so the host takes the macOS bundle GUI path
# (is_bundle_gui_launch), with stdin redirected from /dev/null and with an
# isolated HOME/TMPDIR/cwd. The supplied --data-dir (or the default isolated
# HOME/Library/Application Support/SigilNest path) is used as launcher data.
#
# Checks:
#   * bundle structure / Info.plist lint before launch;
#   * the exact launched PID stays alive for a bounded ~10 second startup
#     window (no early exit, no zombie);
#   * the process identified by that exact PID is the expected bundled
#     executable (ps -ww -p <pid> -o command=);
#   * captured stdout/stderr contains no panic/fatal/error output;
#   * terminates ONLY its own PID (SIGTERM, bounded wait, SIGKILL fallback),
#     reaps it with `wait`, and verifies it exited;
#   * best-effort lsappinfo registration check (never required; if unavailable
#     records [SKIP] with the exact limitation; AppleScript/System Events is
#     never used, so no Automation/Accessibility permission or privacy setting
#     is touched);
#   * bundle tree hash is unchanged across the run.
#
# If the bundled executable exits early with explicit headless
# window-server/session-unavailable output (for example no display or an
# NSApplication failure), that single environment condition is recorded as
# [SKIP] with the exact captured message. Any other early exit, panic, or
# error output is [FAIL].
#
# Compatible with macOS /bin/bash 3.2. Emits [PASS]/[FAIL]/[SKIP] lines and a
# summary; atomically writes --report when given; exits non-zero on FAIL.

set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/macos/lib/common.sh
. "$script_dir/lib/common.sh"

REPO_ROOT="$(macos_repo_root)"
ORIG_HOME="${HOME:-}"
ORIG_TMPDIR="${TMPDIR:-}"

app=""
data_dir_arg=""
report=""
work=""
home_dir=""
tmp_dir=""
cwd_dir=""
log_file=""
results_file=""
child_pid=""
child_started=0
child_bin=""
passed=0
failed=0
skipped=0

sanitize() {
    local text="${1:-}"
    local work_dir="$work"
    local repo_root="$REPO_ROOT"
    local home_dir_orig="$ORIG_HOME"
    local tmp_dir_orig="$ORIG_TMPDIR"
    if [ -n "$work_dir" ]; then
        text="${text//$work_dir/<WORK>}"
    fi
    if [ -n "$repo_root" ] && [ "$repo_root" != "/" ]; then
        text="${text//$repo_root/<REPO>}"
    fi
    if [ -n "$home_dir_orig" ] && [ "$home_dir_orig" != "/" ]; then
        text="${text//$home_dir_orig/<HOME>}"
    fi
    if [ -n "$tmp_dir_orig" ] && [ "$tmp_dir_orig" != "/" ] && [ "$tmp_dir_orig" != "." ]; then
        text="${text//$tmp_dir_orig/<TMPDIR>}"
    fi
    text="$(printf '%s' "$text" | LC_ALL=C tr '\r\n\t' '   ' | LC_ALL=C sed -E \
        -e 's/[[:cntrl:]]//g' \
        -e 's#/Users/[^/[:space:]]+#/Users/<redacted>#g' \
        -e 's#/home/[^/[:space:]]+#/home/<redacted>#g')"
    printf '%s' "${text:0:400}"
}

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
Usage: test-gui-startup.sh --app <SigilNest.app> [--data-dir <dir>] [--report <path>]

Options:
  --app <SigilNest.app>   Packaged application bundle to launch (required)
  --data-dir <dir>        Launcher data directory (optional; default is an
                          isolated HOME/Library/Application Support/SigilNest
                          inside the temporary WORK tree)
  --report <path>         Atomically write the [PASS]/[FAIL]/[SKIP] report to <path>
  -h, --help              Show this help

Launches $APP/Contents/MacOS/sigilnest through the bundle GUI path with an
isolated HOME/TMPDIR/cwd, waits up to ~10 seconds for startup, verifies the
exact PID stays alive and is the expected binary, checks the captured log for
panic/error output, then terminates only that PID (SIGTERM, bounded wait,
SIGKILL fallback) and verifies exit. Never kills unrelated processes; never
uses AppleScript/Accessibility or changes privacy/security settings. Requires
macOS. Synthetic/isolated data only.
EOF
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

write_report() {
    local summary="macos GUI startup summary: PASS=$passed FAIL=$failed SKIP=$skipped"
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

pid_state() {
    local pid="$1"
    ps -p "$pid" -o stat= 2>/dev/null | LC_ALL=C tr -d '[:space:]' || true
}

pid_alive() {
    local pid="$1"
    local state=""
    state="$(pid_state "$pid")"
    case "$state" in
        ''|Z*) return 1 ;;
        *) return 0 ;;
    esac
}

pid_command() {
    local pid="$1"
    ps -ww -p "$pid" -o command= 2>/dev/null || true
}

pid_matches_binary() {
    local pid="$1"
    local expected="$2"
    local cmd=""
    cmd="$(pid_command "$pid")"
    case "$cmd" in
        *"$expected"*) return 0 ;;
        *) return 1 ;;
    esac
}

# Stop only the exact child PID if it still matches the expected executable.
# Returns 0 when the process is gone, 1 when it survives SIGTERM+SIGKILL,
# 2 when the PID no longer matches the expected binary (refuse to signal).
stop_child() {
    local pid="$1"
    local expected="$2"
    local waited=0
    local grace=5

    if ! pid_alive "$pid"; then
        return 0
    fi
    if ! pid_matches_binary "$pid" "$expected"; then
        return 2
    fi
    kill -TERM "$pid" 2>/dev/null || true
    while [ "$waited" -lt "$grace" ]; do
        if ! pid_alive "$pid"; then
            break
        fi
        sleep 1
        waited=$((waited + 1))
    done
    if pid_alive "$pid"; then
        if ! pid_matches_binary "$pid" "$expected"; then
            return 2
        fi
        kill -KILL "$pid" 2>/dev/null || true
        waited=0
        while [ "$waited" -lt 3 ]; do
            if ! pid_alive "$pid"; then
                break
            fi
            sleep 1
            waited=$((waited + 1))
        done
    fi
    if pid_alive "$pid"; then
        return 1
    fi
    return 0
}

cleanup() {
    local status=$?
    local report_failed=0
    trap - EXIT
    if [ "$child_started" -eq 1 ] && [ -n "$child_pid" ] && pid_alive "$child_pid"; then
        if pid_matches_binary "$child_pid" "$child_bin"; then
            kill -TERM "$child_pid" 2>/dev/null || true
            sleep 1
            if pid_alive "$child_pid" && pid_matches_binary "$child_pid" "$child_bin"; then
                kill -KILL "$child_pid" 2>/dev/null || true
            fi
        fi
    fi
    if [ "$status" -ne 0 ] && [ "$failed" -eq 0 ] && [ -n "$results_file" ] && [ -f "$results_file" ]; then
        failed=$((failed + 1))
        local line="[FAIL] test-gui-startup: unexpected failure (exit status $status)"
        printf '%s\n' "$line" >> "$results_file"
        printf '%s\n' "$line"
    fi
    if [ -n "$results_file" ] && [ -f "$results_file" ]; then
        if ! write_report; then
            report_failed=1
            printf 'error: failed to write report\n' >&2
        elif [ -n "$report" ]; then
            printf 'report=%s\n' "$(sanitize "$report")"
        fi
    fi
    if [ -n "$work" ] && [ -d "$work" ]; then
        rm -rf "$work" 2>/dev/null || true
    fi
    if [ "$failed" -ne 0 ] || [ "$report_failed" -ne 0 ]; then
        exit 1
    fi
    exit "$status"
}


tree_manifest() {
    local root="$1"
    local out="$2"
    local paths="$out.paths"
    local rel=""
    local full=""
    local mode=""
    local target=""
    local digest=""
    : > "$out"
    ( cd "$root" && find . -print | LC_ALL=C sort ) >"$paths"
    while IFS= read -r rel; do
        [ -n "$rel" ] || continue
        if [ "$rel" = "." ]; then
            continue
        fi
        full="$root/$rel"
        if [ -L "$full" ]; then
            target="$(readlink "$full")"
            printf '%s symlink -> %s\n' "$rel" "$target" >>"$out"
        elif [ -d "$full" ]; then
            mode="$(stat -f '%Sp' "$full")"
            printf '%s dir %s\n' "$rel" "$mode" >>"$out"
        elif [ -f "$full" ]; then
            mode="$(stat -f '%Sp' "$full")"
            digest="$(macos_sha256_file "$full")"
            printf '%s file %s %s\n' "$rel" "$mode" "$digest" >>"$out"
        else
            printf '%s other\n' "$rel" >>"$out"
        fi
    done <"$paths"
    rm -f "$paths"
    macos_sha256_file "$out"
}

log_matching_lines() {
    local pattern="$1"
    local limit="$2"
    grep -E -i -- "$pattern" "$log_file" 2>/dev/null | head -n "$limit" || true
}

# Explicit headless window-server / display / NSApplication environment
# failures. These are the ONLY conditions that map an early exit to [SKIP].
ENV_FAIL_PATTERN='failed to initialize any backend|no display|no available displays?|cannot open display|could not (open|find|connect to) (a )?display|display (is )?(not available|unavailable)|failed to (open|connect to|establish|create).*(display|window ?server)|window ?server.*(not available|unavailable|denied|failed|failure|cannot|can not)|unable to (open|connect to|establish).*(display|window ?server)|_registerapplication.*failed|_cgsdefaultconnection.*(null|fail)|cgsconnection.*(null|fail|no such)|cannot connect to (the )?(window ?server|display)|creating slint window:.*(no display|display|window ?server)|nsapplication.*(failed|failure|unavailable|not available|denied|cannot)'
PANIC_PATTERN='panicked at|thread .* panicked|fatal error|stack backtrace|segmentation fault|bus error|illegal instruction|trace/bpt trap|aborted|core dumped'
ERROR_PATTERN='(^|[[:space:]])error:'

# ---------------------------------------------------------------------------
# Arguments
# ---------------------------------------------------------------------------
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
        --data-dir)
            [ "$#" -ge 2 ] || macos_die "--data-dir requires a path"
            data_dir_arg="$2"
            shift 2
            ;;
        --data-dir=*)
            data_dir_arg="${1#*=}"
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
            macos_die "unknown argument '$(sanitize "$1")' (use --help)"
            ;;
    esac
done

[ -n "$app" ] || macos_die "--app <SigilNest.app> is required"
if [ -n "$report" ] && [ -d "$report" ]; then
    macos_die "--report path is a directory"
fi

macos_require_macos

for tool in plutil ps stat; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        macos_die "required macOS tool '$tool' is unavailable"
    fi
done

while [ "${app%/}" != "$app" ] && [ "$app" != "/" ]; do
    app="${app%/}"
done

work="$(macos_mktemp_dir sigilnest-macos-gui-startup)"
work="$(cd "$work" 2>/dev/null && pwd -P)" || macos_die "cannot resolve temporary directory"
home_dir="$work/home"
tmp_dir="$work/tmp"
cwd_dir="$work/cwd"
log_file="$work/gui-startup.log"
results_file="$work/results.txt"
mkdir -p "$home_dir" "$tmp_dir" "$cwd_dir"
: > "$results_file"
: > "$log_file"
trap cleanup EXIT

printf 'SigilNest macOS GUI startup test: app=%s\n' "$(display_path "$app")"

if [ ! -d "$app" ]; then
    add_result FAIL app-bundle "app bundle directory not found: $(display_path "$app")"
    exit 1
fi
app_abs="$(cd "$app" 2>/dev/null && pwd -P)" || {
    add_result FAIL app-bundle "cannot resolve app bundle path: $(display_path "$app")"
    exit 1
}
bin="$app_abs/Contents/MacOS/sigilnest"
info_plist="$app_abs/Contents/Info.plist"

if [ -L "$bin" ] || [ ! -f "$bin" ] || [ ! -x "$bin" ]; then
    add_result FAIL app-bundle "Contents/MacOS/sigilnest is missing, not a regular executable, or a symlink"
    exit 1
fi
if [ -L "$info_plist" ] || [ ! -f "$info_plist" ]; then
    add_result FAIL app-bundle "Contents/Info.plist is missing or a symlink"
    exit 1
fi
if ! plutil -lint "$info_plist" >"$work/plutil-lint.log" 2>&1; then
    add_result FAIL app-bundle "Info.plist failed plutil -lint: $(tail -n 2 "$work/plutil-lint.log" | tr '\n' ' ')"
    exit 1
fi
plist_exec="$(plutil -extract CFBundleExecutable raw -o - "$info_plist" 2>/dev/null || true)"
plist_id="$(plutil -extract CFBundleIdentifier raw -o - "$info_plist" 2>/dev/null || true)"
if [ "$plist_exec" != "sigilnest" ] || [ "$plist_id" != "com.sigilnest.launcher" ]; then
    add_result FAIL app-bundle "unexpected Info.plist identity (CFBundleExecutable='$plist_exec' CFBundleIdentifier='$plist_id')"
    exit 1
fi
add_result PASS app-bundle "bundle structure valid: CFBundleIdentifier=com.sigilnest.launcher CFBundleExecutable=sigilnest; executable present"

bundle_hash_before="$(tree_manifest "$app_abs" "$work/manifest-before.txt")"

# ---------------------------------------------------------------------------
# Data directory selection (always isolated from the real HOME unless the
# caller explicitly supplied --data-dir; only WORK is ever deleted)
# ---------------------------------------------------------------------------
default_data_dir="$home_dir/Library/Application Support/SigilNest"
if [ -n "$data_dir_arg" ]; then
    case "$data_dir_arg" in
        /*) ;;
        *) data_dir_arg="$(pwd)/$data_dir_arg" ;;
    esac
    if ! mkdir -p "$data_dir_arg" 2>"$work/data-dir.log"; then
        add_result FAIL data-directory "cannot create supplied --data-dir: $(tail -n 1 "$work/data-dir.log")"
        exit 1
    fi
    active_data_dir="$data_dir_arg"
    add_result PASS data-directory "using supplied --data-dir (outside the app bundle)"
else
    active_data_dir="$default_data_dir"
fi
case "$active_data_dir" in
    "$app_abs"/*|"$app_abs")
        add_result FAIL data-directory "launcher data directory resolves inside the application bundle"
        exit 1
        ;;
esac

# ---------------------------------------------------------------------------
# Launch (bundle executable -> host bundle GUI path; stdin=/dev/null)
# ---------------------------------------------------------------------------
# Use an env-prefixed direct background command (no subshell wrapper) so $!
# is the exact PID of the bundled executable: env execs the binary in place.
# Launcher-prefixed variables are removed with `env -u` so the child starts
# from an isolated environment without mutating this script's environment.
unset_args=()
while IFS= read -r env_name; do
    [ -n "$env_name" ] || continue
    unset_args+=("-u" "$env_name")
done <<EOF
$(env | awk -F= '/^(SIGILNEST_|GLYPH_)/ { print $1 }')
EOF
child_bin="$bin"
launch_pwd="$(pwd)"
if ! cd "$cwd_dir" 2>/dev/null; then
    add_result FAIL launch "cannot enter isolated working directory"
    exit 1
fi
if [ -n "$data_dir_arg" ]; then
    if [ "${#unset_args[@]}" -gt 0 ]; then
        /usr/bin/env "${unset_args[@]}" -u JAVA_HOME HOME="$home_dir" TMPDIR="$tmp_dir" \
            "$bin" --data-dir "$data_dir_arg" </dev/null >"$log_file" 2>&1 &
    else
        /usr/bin/env -u JAVA_HOME HOME="$home_dir" TMPDIR="$tmp_dir" \
            "$bin" --data-dir "$data_dir_arg" </dev/null >"$log_file" 2>&1 &
    fi
else
    if [ "${#unset_args[@]}" -gt 0 ]; then
        /usr/bin/env "${unset_args[@]}" -u JAVA_HOME HOME="$home_dir" TMPDIR="$tmp_dir" \
            "$bin" </dev/null >"$log_file" 2>&1 &
    else
        /usr/bin/env -u JAVA_HOME HOME="$home_dir" TMPDIR="$tmp_dir" \
            "$bin" </dev/null >"$log_file" 2>&1 &
    fi
fi
child_pid=$!
cd "$launch_pwd" || true
child_started=1

if [ -z "$child_pid" ]; then
    add_result FAIL launch "failed to start bundled executable (no PID returned)"
    exit 1
fi

wait_seconds=10
elapsed=0
exited_early=0
while [ "$elapsed" -lt "$wait_seconds" ]; do
    if ! pid_alive "$child_pid"; then
        exited_early=1
        break
    fi
    sleep 1
    elapsed=$((elapsed + 1))
done
if [ "$exited_early" -eq 0 ] && ! pid_alive "$child_pid"; then
    exited_early=1
fi

env_match="$(log_matching_lines "$ENV_FAIL_PATTERN" 2)"
panic_match="$(log_matching_lines "$PANIC_PATTERN" 2)"
error_match="$(log_matching_lines "$ERROR_PATTERN" 2)"

if [ "$exited_early" -eq 1 ]; then
    exit_code=0
    if wait "$child_pid" 2>/dev/null; then
        exit_code=0
    else
        exit_code=$?
    fi
    child_started=0
    log_excerpt="$(tail -n 4 "$log_file" 2>/dev/null | LC_ALL=C tr '\r\n\t' '   ')"
    if [ -n "$env_match" ]; then
        add_result SKIP gui-startup "process exited early (status=$exit_code) with window-server/session-unavailable environment message: $env_match"
        add_result SKIP window-registration "not checked because the GUI process exited early (headless environment failure)"
    elif [ -n "$panic_match" ]; then
        add_result FAIL gui-startup "process exited early (status=$exit_code) with panic/fatal output: $panic_match"
    elif [ -n "$error_match" ]; then
        add_result FAIL gui-startup "process exited early (status=$exit_code) with error output: $error_match"
    else
        add_result FAIL gui-startup "process exited early (status=$exit_code) before the ${wait_seconds}s startup window; log: $log_excerpt"
    fi
else
    add_result PASS process-stays-alive "exact PID $child_pid alive after ${wait_seconds}s"
    cmd_line="$(pid_command "$child_pid")"
    if pid_matches_binary "$child_pid" "$bin"; then
        add_result PASS process-binary "PID $child_pid command matches bundled executable: $cmd_line"
    else
        add_result FAIL process-binary "PID $child_pid command does not match expected bundled executable: $cmd_line"
    fi
    if [ -n "$panic_match" ]; then
        add_result FAIL log-clean "panic/fatal output detected in captured log: $panic_match"
    elif [ -n "$env_match" ]; then
        add_result FAIL log-clean "window-server/display failure text in captured log while process alive: $env_match"
    elif [ -n "$error_match" ]; then
        add_result FAIL log-clean "error output detected in captured log: $error_match"
    else
        add_result PASS log-clean "no panic or error output in captured GUI startup log"
    fi

    # Best-effort window-server registration confirmation. Never required and
    # never touches Automation/Accessibility privacy settings.
    window_confirmed=0
    window_limitation=""
    if command -v lsappinfo >/dev/null 2>&1; then
        ls_info_status=0
        ls_info="$(lsappinfo info -only pid -app "$child_pid" 2>&1)" || ls_info_status=$?
        if [ "$ls_info_status" -eq 0 ] && printf '%s\n' "$ls_info" | grep -Eq "(^|[^0-9])$child_pid([^0-9]|$)"; then
            window_confirmed=1
        else
            ls_list="$(lsappinfo list 2>/dev/null || true)"
            if printf '%s\n' "$ls_list" | grep -Eq "pid[[:space:]]*=[[:space:]]*$child_pid([^0-9]|$)"; then
                window_confirmed=1
            else
                window_limitation="lsappinfo did not report PID $child_pid (info status=$ls_info_status, output: $(printf '%s' "$ls_info" | head -n 1 | cut -c1-160))"
            fi
        fi
    else
        window_limitation="lsappinfo is not available on this host"
    fi
    if [ "$window_confirmed" -eq 1 ]; then
        add_result PASS window-registration "lsappinfo reported the launched process as a registered GUI application"
    else
        add_result SKIP window-registration "$window_limitation; System Events/AppleScript window enumeration deliberately not attempted (requires Automation/Accessibility permission)"
    fi

    # Terminate ONLY our exact PID (SIGTERM, bounded wait, SIGKILL fallback).
    stop_status=0
    stop_child "$child_pid" "$bin" || stop_status=$?
    if [ "$stop_status" -eq 0 ]; then
        exit_code=0
        if wait "$child_pid" 2>/dev/null; then
            exit_code=0
        else
            exit_code=$?
        fi
        child_started=0
        if pid_alive "$child_pid"; then
            add_result FAIL terminate "PID $child_pid still appears alive after wait"
        else
            add_result PASS terminate "terminated only exact PID $child_pid (SIGTERM, bounded wait, SIGKILL fallback); wait exit status=$exit_code"
        fi
    elif [ "$stop_status" -eq 2 ]; then
        child_started=0
        add_result FAIL terminate "PID $child_pid no longer matches the expected bundled executable; refused to signal an unrelated process"
    else
        add_result FAIL terminate "PID $child_pid still alive after SIGTERM and SIGKILL bounded wait"
    fi
fi

# Data location and bundle immutability hunks.
data_ok=0
if [ -n "$data_dir_arg" ]; then
    if [ -d "$data_dir_arg" ] && [ ! -L "$data_dir_arg" ]; then
        data_ok=1
    fi
    if [ "$data_ok" -eq 1 ]; then
        add_result PASS data-location "supplied --data-dir exists and is outside the application bundle"
    else
        add_result FAIL data-location "supplied --data-dir is missing or became a symlink"
    fi
else
    if [ -d "$default_data_dir" ] && [ ! -L "$default_data_dir" ]; then
        add_result PASS data-location "launcher used isolated default data directory under <WORK>/home/Library/Application Support/SigilNest"
    else
        add_result SKIP data-location "launcher did not create the default data directory during startup (optional)"
    fi
fi

bundle_hash_after="$(tree_manifest "$app_abs" "$work/manifest-after.txt")"
if [ "$bundle_hash_after" = "$bundle_hash_before" ]; then
    add_result PASS bundle-unchanged "bundle tree hash unchanged across GUI startup and termination"
else
    add_result FAIL bundle-unchanged "bundle tree changed across GUI startup (before=$bundle_hash_before after=$bundle_hash_after)"
fi

exit 0
