#!/usr/bin/env bash
# Verify SigilNest Linux Secret Service / keyring behavior without touching the
# real user keyring and without performing a live Microsoft login.
#
# Checks:
#  - accounts status works with no session bus (DBUS_SESSION_BUS_ADDRESS unset)
#  - credential reads (accounts refresh on a fixture Microsoft account) fail
#    with a clear, token-free error when no session bus / Secret Service exists
#  - `login` fails immediately with a clear keyring-unavailable error when the
#    session bus address is unusable (no device-code request)
#  - the release binary ignores the debug-only SIGILNEST_KEYRING_TEST_DIR hook
#  - if dbus-run-session + gnome-keyring-daemon are available, a disposable
#    isolated DBus session/keyring is used to verify the available read path
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/linux/common.sh
source "$script_dir/common.sh"

usage() {
    cat <<'EOF'
Usage: scripts/linux/test-keyring.sh [--arch <x86_64|aarch64|host>] [--help]

Exercises Secret Service behavior with an isolated fixture account store:
  - no DBUS_SESSION_BUS_ADDRESS: accounts status and clear refresh errors
  - dead DBUS_SESSION_BUS_ADDRESS: clear keyring-unavailable errors for
    accounts refresh and login (no network request, no token material)
  - release binary ignores SIGILNEST_KEYRING_TEST_DIR (debug-only hook)
  - disposable dbus-run-session + gnome-keyring-daemon in an isolated HOME,
    XDG_RUNTIME_DIR and control directory (never the real keyring)

No live Microsoft login is attempted. If dbus-run-session or
gnome-keyring-daemon is unavailable, the disposable-keyring check is SKIPped
with the exact missing tool.

Options:
  --arch <arch>  Target architecture (default: host). Uses the shared staged
                 tree at dist/linux/stage/<arch>.
  --help, -h     Show this help.
EOF
}

arch_arg=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --arch) arch_arg="$2"; shift 2 ;;
        --help|-h) usage; exit 0 ;;
        *) linux_die "unknown argument" "$1 (use --help)" ;;
    esac
done

if [[ -n "$arch_arg" && "$arch_arg" != "host" ]]; then
    arch="$(SIGILNEST_ARCH="$arch_arg" linux_arch)"
else
    arch="$(linux_arch)"
fi

repo="$(linux_repo_root)"
stage="$(linux_ensure_stage "$arch")"
bin="$stage/usr/bin/sigilnest"
if [[ ! -x "$bin" ]]; then
    linux_die "staged binary missing" "${bin#"$repo"/}"
fi

_work_pointer="$(mktemp "${TMPDIR:-/tmp}/sigilnest-test-keyring-pointer.XXXXXX")"
linux_workdir "sigilnest-test-keyring" > "$_work_pointer"
work="$(cat "$_work_pointer")"
rm -f -- "$_work_pointer"

mkdir -p "$work/home" "$work/xdg-data" "$work/xdg-config" "$work/xdg-cache" "$work/tmp"
data_dir="$work/data/sigilnest"
hook_dir="$work/hook-keyring"
mkdir -p "$data_dir" "$hook_dir"
uuid="11111111111111111111111111111111"
cat > "$data_dir/accounts.json" <<EOF
{"schema":2,"active":"$uuid","accounts":[{"type":"microsoft","uuid":"$uuid","name":"FixtureUser","username":"FixtureUser","client_id":"5754860b-7eec-470b-9c2f-87a49f5e1160"}]}
EOF

OUT=""
RC=0
run_keyring_cli() {
    local name="$1" mode="$2" t="$3"; shift 3
    local log="$work/$name.log"
    local env_args=(
        PATH="/usr/local/bin:/usr/bin:/bin"
        HOME="$work/home"
        XDG_DATA_HOME="$work/xdg-data"
        XDG_CONFIG_HOME="$work/xdg-config"
        XDG_CACHE_HOME="$work/xdg-cache"
        TMPDIR="$work/tmp"
        LANG=C.UTF-8
    )
    case "$mode" in
        no-bus) ;;
        dead-bus) env_args+=(DBUS_SESSION_BUS_ADDRESS="unix:path=$work/nonexistent-session-bus") ;;
        dead-bus-hook)
            env_args+=(
                DBUS_SESSION_BUS_ADDRESS="unix:path=$work/nonexistent-session-bus"
                SIGILNEST_KEYRING_TEST_DIR="$hook_dir"
            )
            ;;
    esac
    if timeout "$t" env -i "${env_args[@]}" "$bin" --data-dir "$data_dir" "$@" >"$log" 2>&1; then
        RC=0
    else
        RC=$?
    fi
    OUT="$(cat "$log")"
}

has_token_material() {
    grep -qE 'access_token|refresh_token|minecraft_access_token|Bearer ' <<< "$1"
}

# ---------------------------------------------------------------------------
# 1. No DBUS_SESSION_BUS_ADDRESS: accounts status works, refresh errors clearly
# ---------------------------------------------------------------------------
run_keyring_cli "nobus-status" no-bus 30 accounts status
if [[ "$RC" -eq 0 && "$OUT" == *"Microsoft application ID:"* && "$OUT" == *"Accounts: 1"* ]]; then
    linux_pass "no-session-bus:accounts-status" "accounts status exited 0 without DBUS_SESSION_BUS_ADDRESS"
else
    linux_fail "no-session-bus:accounts-status" "exit=$RC output=$(linux_redact "$OUT" | head -n 3 | tr '\n' ' ')"
fi

run_keyring_cli "nobus-refresh" no-bus 30 accounts refresh FixtureUser
if [[ "$RC" -ne 0 && "$OUT" == *"stored credentials"* && "$OUT" != *"OS keyring operation failed"* ]]; then
    if has_token_material "$OUT"; then
        linux_fail "no-session-bus:refresh-error" "error output contained token-like material"
    else
        linux_pass "no-session-bus:refresh-error" "accounts refresh failed cleanly (no session bus; credential entry absent) without token material"
    fi
else
    linux_fail "no-session-bus:refresh-error" "exit=$RC output=$(linux_redact "$OUT" | head -n 2 | tr '\n' ' ')"
fi

# ---------------------------------------------------------------------------
# 2. Unusable session bus: Secret Service unavailable errors
# ---------------------------------------------------------------------------
run_keyring_cli "deadbus-refresh" dead-bus 30 accounts refresh FixtureUser
if [[ "$RC" -ne 0 && ( "$OUT" == *"OS keyring operation failed"* || "$OUT" == *"cannot read credentials from OS keyring"* ) ]]; then
    if has_token_material "$OUT"; then
        linux_fail "dead-bus:refresh-error" "error output contained token-like material"
    else
        linux_pass "dead-bus:refresh-error" "accounts refresh reported a clear keyring-unavailable error without token material"
    fi
else
    linux_fail "dead-bus:refresh-error" "exit=$RC output=$(linux_redact "$OUT" | head -n 2 | tr '\n' ' ')"
fi

run_keyring_cli "deadbus-login" dead-bus 15 login
if [[ "$RC" -ne 0 && ( "$OUT" == *"secure OS keyring is not available"* || "$OUT" == *"OS keyring operation failed"* ) ]] \
    && [[ "$OUT" != *"microsoft.com/link"* ]] \
    && ! has_token_material "$OUT"; then
    linux_pass "dead-bus:login-error" "login reported keyring unavailable before any device-code request, without token material"
else
    linux_fail "dead-bus:login-error" "exit=$RC output=$(linux_redact "$OUT" | head -n 2 | tr '\n' ' ')"
fi

# ---------------------------------------------------------------------------
# 3. Release binary ignores debug-only SIGILNEST_KEYRING_TEST_DIR hook
# ---------------------------------------------------------------------------
# Seed the debug hook directory with a file that a debug build would read for
# this account (sha1("sigilnest\0account:<uuid>").secret). A debug build would
# report corrupt stored credentials; a release build must still use the OS
# keyring and report the keyring-unavailable error.
hook_secret="$hook_dir/$(printf 'sigilnest\0account:%s' "$uuid" | sha1sum | awk '{print $1}').secret"
printf 'not-json-hook-secret' > "$hook_secret"
run_keyring_cli "hook-refresh" dead-bus-hook 30 accounts refresh FixtureUser
if [[ "$RC" -ne 0 \
    && ( "$OUT" == *"OS keyring operation failed"* || "$OUT" == *"cannot read credentials from OS keyring"* ) \
    && "$OUT" != *"stored credentials are corrupt"* \
    && "$OUT" != *"stored credentials for"* ]]; then
    linux_pass "release-ignores-keyring-hook" "release binary used the OS keyring path despite SIGILNEST_KEYRING_TEST_DIR fixture"
else
    linux_fail "release-ignores-keyring-hook" "exit=$RC output=$(linux_redact "$OUT" | head -n 2 | tr '\n' ' ')"
fi
if [[ -f "$hook_secret" ]]; then
    linux_pass "keyring-hook-fixture" "hook fixture remained in isolated temp dir (debug-only hook not honored by release binary)"
else
    linux_warn "keyring-hook-fixture" "hook fixture file missing"
fi

# ---------------------------------------------------------------------------
# 4. Disposable DBus session + gnome-keyring-daemon (if available)
# ---------------------------------------------------------------------------
missing_tools=()
linux_have dbus-run-session || missing_tools+=(dbus-run-session)
linux_have gnome-keyring-daemon || missing_tools+=(gnome-keyring-daemon)
if [[ ${#missing_tools[@]} -gt 0 ]]; then
    linux_skip "disposable-keyring" "missing host tool(s): ${missing_tools[*]}; no isolated Secret Service daemon available"
else
    kr_home="$work/kr-home"
    kr_run="$work/kr-run"
    kr_control="$kr_run/keyring"
    mkdir -p "$kr_home" "$kr_run" "$kr_control"
    chmod 0700 "$kr_run" "$kr_control"
    kr_probe="$work/kr-probe.txt"
    kr_status_log="$work/kr-status.log"
    kr_refresh_log="$work/kr-refresh.log"
    kr_refresh_rc="$work/kr-refresh.rc"
    kr_gk_log="$work/kr-gk.log"
    rm -f "$kr_probe" "$kr_status_log" "$kr_refresh_log" "$kr_refresh_rc" "$kr_gk_log"

    set +e
    env -i \
        PATH="/usr/local/bin:/usr/bin:/bin" \
        HOME="$kr_home" \
        XDG_RUNTIME_DIR="$kr_run" \
        XDG_DATA_HOME="$kr_home/.local/share" \
        XDG_CONFIG_HOME="$kr_home/.config" \
        XDG_CACHE_HOME="$kr_home/.cache" \
        TMPDIR="$work/tmp" \
        LANG=C.UTF-8 \
        WORK="$work" \
        BIN="$bin" \
        DATA="$data_dir" \
        KR_CONTROL="$kr_control" \
        KR_PROBE="$kr_probe" \
        KR_STATUS_LOG="$kr_status_log" \
        KR_REFRESH_LOG="$kr_refresh_log" \
        KR_REFRESH_RC="$kr_refresh_rc" \
        KR_GK_LOG="$kr_gk_log" \
        dbus-run-session -- bash -c '
set -uo pipefail
(printf "sigilnest-test-keyring-pass\n" | gnome-keyring-daemon --foreground --unlock --components=secrets --control-directory="$KR_CONTROL" >"$KR_GK_LOG" 2>&1) &
gk_pid=$!
sleep 1
if ! kill -0 "$gk_pid" 2>/dev/null; then
    exit 90
fi
if command -v secret-tool >/dev/null 2>&1; then
    if ! printf "probe-value" | secret-tool store --label=sigilnest-test sigilnest-test probe >"$WORK/kr-secret-tool.log" 2>&1; then
        kill "$gk_pid" 2>/dev/null || true
        exit 91
    fi
    if ! value="$(secret-tool lookup sigilnest-test probe 2>>"$WORK/kr-secret-tool.log")" || [ "$value" != "probe-value" ]; then
        kill "$gk_pid" 2>/dev/null || true
        exit 92
    fi
    secret-tool clear sigilnest-test probe >/dev/null 2>&1 || true
    echo "secret-tool-ok" > "$KR_PROBE"
else
    echo "secret-tool-missing" > "$KR_PROBE"
fi
run_sigilnest() {
    local log="$1"; shift
    timeout 30 env -i \
        PATH="/usr/local/bin:/usr/bin:/bin" \
        HOME="$HOME" \
        XDG_RUNTIME_DIR="$XDG_RUNTIME_DIR" \
        XDG_DATA_HOME="$XDG_DATA_HOME" \
        XDG_CONFIG_HOME="$XDG_CONFIG_HOME" \
        XDG_CACHE_HOME="$XDG_CACHE_HOME" \
        TMPDIR="$TMPDIR" \
        LANG=C.UTF-8 \
        DBUS_SESSION_BUS_ADDRESS="$DBUS_SESSION_BUS_ADDRESS" \
        "$BIN" --data-dir "$DATA" "$@" >"$log" 2>&1
}
run_sigilnest "$KR_STATUS_LOG" accounts status
echo $? > "$WORK/kr-status.rc"
run_sigilnest "$KR_REFRESH_LOG" accounts refresh FixtureUser
echo $? > "$KR_REFRESH_RC"
kill "$gk_pid" 2>/dev/null || true
wait "$gk_pid" 2>/dev/null || true
exit 0
' >"$work/kr-session.log" 2>&1
    kr_session_rc=$?
    set -e

    if [[ "$kr_session_rc" -eq 90 ]]; then
        linux_skip "disposable-keyring" "gnome-keyring-daemon --unlock failed to start in isolated DBus session: $(tail -n 2 "$kr_gk_log" 2>/dev/null | tr '\n' ' ' | cut -c1-200)"
    elif [[ "$kr_session_rc" -eq 91 || "$kr_session_rc" -eq 92 ]]; then
        linux_skip "disposable-keyring:secret-tool" "isolated Secret Service roundtrip failed (exit $kr_session_rc): $(tail -n 2 "$work/kr-secret-tool.log" 2>/dev/null | tr '\n' ' ' | cut -c1-200)"
    elif [[ "$kr_session_rc" -ne 0 ]]; then
        linux_fail "disposable-keyring:session" "isolated DBus/keyring session exited $kr_session_rc: $(tail -n 2 "$work/kr-session.log" 2>/dev/null | tr '\n' ' ' | cut -c1-200)"
    else
        probe_result="$(cat "$kr_probe" 2>/dev/null || echo missing)"
        if [[ "$probe_result" == "secret-tool-ok" ]]; then
            linux_pass "disposable-keyring:secret-service" "isolated DBus session + gnome-keyring-daemon secret-tool store/lookup/clear succeeded"
        else
            linux_skip "disposable-keyring:secret-service" "secret-tool not available; gnome-keyring-daemon started in isolated DBus session"
        fi
        if [[ -f "$kr_home/.local/share/keyrings/login.keyring" ]]; then
            linux_pass "disposable-keyring:isolation" "keyring file created under isolated HOME (never the real user keyring)"
        else
            linux_warn "disposable-keyring:isolation" "expected isolated login.keyring file not found under temp HOME"
        fi
        kr_status_out="$(cat "$kr_status_log" 2>/dev/null || true)"
        kr_status_rc="$(cat "$work/kr-status.rc" 2>/dev/null || echo 1)"
        if [[ "$kr_status_rc" == "0" && "$kr_status_out" == *"Accounts: 1"* ]]; then
            linux_pass "disposable-keyring:accounts-status" "accounts status exited 0 with disposable Secret Service"
        else
            linux_fail "disposable-keyring:accounts-status" "exit=$kr_status_rc output=$(linux_redact "$kr_status_out" | head -n 2 | tr '\n' ' ')"
        fi
        kr_refresh_out="$(cat "$kr_refresh_log" 2>/dev/null || true)"
        kr_refresh_status="$(cat "$kr_refresh_rc" 2>/dev/null || echo 1)"
        if [[ "$kr_refresh_status" -ne 0 && "$kr_refresh_out" == *"stored credentials for 'FixtureUser' are missing"* ]] \
            && [[ "$kr_refresh_out" != *"OS keyring operation failed"* ]]; then
            linux_pass "disposable-keyring:refresh-read" "credential lookup reached disposable Secret Service (NoEntry) without keyring error"
        else
            linux_fail "disposable-keyring:refresh-read" "exit=$kr_refresh_status output=$(linux_redact "$kr_refresh_out" | head -n 2 | tr '\n' ' ')"
        fi
    fi
fi

linux_summary
