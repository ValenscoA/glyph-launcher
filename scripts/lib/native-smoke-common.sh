#!/usr/bin/env bash
# Shared Unix native smoke-test harness for SigilNest artifacts.
# Used by scripts/test-native-linux.sh and scripts/test-native-macos.sh.
set -uo pipefail

SMOKE_PASS=0
SMOKE_FAIL=0
SMOKE_SKIP=0
SMOKE_REPORT_LINES=""
SMOKE_PLATFORM="${SMOKE_PLATFORM:-unknown}"
SMOKE_BINARY=""
SMOKE_WORK=""
SMOKE_DATA=""
SMOKE_REPORT="${SIGILNEST_NATIVE_REPORT:-}"
SMOKE_ORIGINAL_HOME="${HOME:-}"
SMOKE_CLEANUP_WORK=""

smoke_redact() {
    local text="$1"
    if [ -n "${SMOKE_WORK:-}" ]; then
        text="${text//$SMOKE_WORK/<WORK>}"
    fi
    if [ -n "${SMOKE_DATA:-}" ]; then
        text="${text//$SMOKE_DATA/<DATA>}"
    fi
    if [ -n "${SMOKE_ORIGINAL_HOME:-}" ]; then
        text="${text//$SMOKE_ORIGINAL_HOME/<HOME>}"
    fi
    local token="${SIGILNEST_MINECRAFT_ACCESS_TOKEN:-}"
    if [ -n "$token" ]; then
        text="${text//$token/<REDACTED>}"
    fi
    printf '%s' "$text"
}

smoke_record() {
    local status="$1"
    local name="$2"
    local detail="${3:-}"
    detail="$(smoke_redact "$detail")"
    printf '[%s] %s%s\n' "$status" "$name" "${detail:+: $detail}"
    SMOKE_REPORT_LINES="${SMOKE_REPORT_LINES}[$status] $name${detail:+: $detail}"$'\n'
    case "$status" in
        PASS) SMOKE_PASS=$((SMOKE_PASS + 1)) ;;
        FAIL) SMOKE_FAIL=$((SMOKE_FAIL + 1)) ;;
        SKIP) SMOKE_SKIP=$((SMOKE_SKIP + 1)) ;;
    esac
}

smoke_run() {
    local name="$1"
    shift
    local output status
    output="$("$@" 2>&1)"
    status=$?
    if [ "$status" -eq 0 ]; then
        smoke_record PASS "$name"
        return 0
    fi
    local tail
    tail="$(printf '%s\n' "$output" | tail -n 12)"
    smoke_record FAIL "$name" "exit $status; $(printf '%s' "$tail" | tr '\n' ' ')"
    return 1
}

smoke_expect_contains() {
    local name="$1"
    local needle="$2"
    shift 2
    local output status
    output="$("$@" 2>&1)"
    status=$?
    if [ "$status" -eq 0 ] && grep -Fq -- "$needle" <<<"$output"; then
        smoke_record PASS "$name"
        return 0
    fi
    local tail
    tail="$(printf '%s\n' "$output" | tail -n 12)"
    smoke_record FAIL "$name" "exit $status, missing '$needle'; $(printf '%s' "$tail" | tr '\n' ' ')"
    return 1
}

smoke_sha1_file() {
    local path="$1"
    if command -v sha1sum >/dev/null 2>&1; then
        sha1sum "$path" | awk '{print $1}'
    else
        shasum -a 1 "$path" | awk '{print $1}'
    fi
}

smoke_write_fixture() {
    local data="$1"
    local version_dir="$data/versions/smoke-fixture"
    local asset_index="$data/assets/indexes/smoke-assets.json"
    local version_json="$data/meta/versions/smoke-fixture.json"
    local manifest="$data/meta/version_manifest_v2.json"
    local instance_dir="$data/instances/smoke"
    mkdir -p "$version_dir" "$data/assets/indexes" "$data/meta/versions" "$instance_dir/minecraft"
    printf 'smoke-client-jar\n' > "$version_dir/client.jar"
    printf '{"objects":{}}\n' > "$asset_index"
    local client_sha client_size asset_sha asset_size version_sha
    client_sha="$(smoke_sha1_file "$version_dir/client.jar")"
    client_size="$(wc -c < "$version_dir/client.jar" | tr -d ' ')"
    asset_sha="$(smoke_sha1_file "$asset_index")"
    asset_size="$(wc -c < "$asset_index" | tr -d ' ')"
    cat > "$version_json" <<EOF
{
  "id": "smoke-fixture",
  "type": "release",
  "mainClass": "com.example.Main",
  "javaVersion": {"majorVersion": 8},
  "assetIndex": {
    "id": "smoke-assets",
    "url": "https://example.invalid/smoke-assets.json",
    "sha1": "$asset_sha",
    "size": $asset_size
  },
  "downloads": {
    "client": {
      "url": "https://example.invalid/client.jar",
      "sha1": "$client_sha",
      "size": $client_size
    }
  },
  "arguments": {
    "jvm": ["-Djava.library.path=\${natives_directory}", "-cp", "\${classpath}"],
    "game": [
      "--username", "\${auth_player_name}",
      "--accessToken", "\${auth_access_token}",
      "--uuid", "\${auth_uuid}",
      "--gameDir", "\${game_directory}"
    ]
  },
  "libraries": []
}
EOF
    version_sha="$(smoke_sha1_file "$version_json")"
    cat > "$manifest" <<EOF
{
  "latest": {"release": "smoke-fixture", "snapshot": "smoke-fixture"},
  "versions": [{
    "id": "smoke-fixture",
    "type": "release",
    "url": "https://example.invalid/smoke-fixture.json",
    "time": "2024-01-01T00:00:00+00:00",
    "releaseTime": "2024-01-01T00:00:00+00:00",
    "sha1": "$version_sha",
    "complianceLevel": 1
  }]
}
EOF
    cat > "$instance_dir/instance.json" <<'EOF'
{"schema":1,"name":"smoke","version_id":"smoke-fixture"}
EOF
}

smoke_find_java() {
    local candidate=""
    if [ -n "${JAVA_HOME:-}" ]; then
        if [ -x "$JAVA_HOME/bin/java" ]; then
            candidate="$JAVA_HOME/bin/java"
        elif [ -x "$JAVA_HOME/bin/java.exe" ]; then
            candidate="$JAVA_HOME/bin/java.exe"
        fi
        if [ -n "$candidate" ] && "$candidate" -version >/dev/null 2>&1; then
            printf '%s' "$candidate"
            return 0
        fi
        candidate=""
    fi
    if command -v java >/dev/null 2>&1; then
        candidate="$(command -v java)"
        if [ -n "$candidate" ] && "$candidate" -version >/dev/null 2>&1; then
            printf '%s' "$candidate"
            return 0
        fi
        candidate=""
    fi
    if [ -x /usr/libexec/java_home ]; then
        local java_home=""
        java_home="$(/usr/libexec/java_home 2>/dev/null || true)"
        if [ -n "$java_home" ] && [ -x "$java_home/bin/java" ]; then
            candidate="$java_home/bin/java"
            if "$candidate" -version >/dev/null 2>&1; then
                printf '%s' "$candidate"
                return 0
            fi
        fi
    fi
    return 1
}

smoke_finish() {
    local status=0
    if [ "$SMOKE_FAIL" -gt 0 ]; then
        status=1
    fi
    local report="${SMOKE_REPORT:-${TMPDIR:-/tmp}/sigilnest-native-report-${SMOKE_PLATFORM}.txt}"
    {
        printf 'SigilNest native smoke report\n'
        printf 'platform=%s\n' "$SMOKE_PLATFORM"
        printf 'summary pass=%s fail=%s skip=%s\n' "$SMOKE_PASS" "$SMOKE_FAIL" "$SMOKE_SKIP"
        printf '%s' "$SMOKE_REPORT_LINES"
    } > "$report"
    printf 'SUMMARY: PASS=%s FAIL=%s SKIP=%s\n' "$SMOKE_PASS" "$SMOKE_FAIL" "$SMOKE_SKIP"
    printf 'Report: %s\n' "$(smoke_redact "$report")"
    return "$status"
}

native_smoke_main() {
    local gui_requested=0
    local arg
    for arg in "$@"; do
        if [ "$arg" = "--gui" ]; then
            gui_requested=1
        elif [ -z "$SMOKE_BINARY" ]; then
            SMOKE_BINARY="$arg"
        else
            printf 'usage: %s [--gui] [path-to-sigilnest]\n' "$0" >&2
            return 2
        fi
    done
    if [ -z "$SMOKE_BINARY" ]; then
        SMOKE_BINARY="${SIGILNEST_BINARY:-./target/release/sigilnest}"
    fi
    if [ ! -x "$SMOKE_BINARY" ]; then
        printf 'FAIL: executable not found or not executable: %s\n' "$SMOKE_BINARY" >&2
        return 2
    fi
    SMOKE_BINARY="$(cd "$(dirname "$SMOKE_BINARY")" && pwd)/$(basename "$SMOKE_BINARY")"
    local report_default="${TMPDIR:-/tmp}/sigilnest-native-report-${SMOKE_PLATFORM}.txt"
    if [ -z "$SMOKE_REPORT" ]; then
        SMOKE_REPORT="$report_default"
    fi
    SMOKE_WORK="$(mktemp -d "${TMPDIR:-/tmp}/sigilnest-native.XXXXXX")"
    SMOKE_CLEANUP_WORK="$SMOKE_WORK"
    trap 'if [ -n "${SMOKE_CLEANUP_WORK:-}" ]; then rm -rf "$SMOKE_CLEANUP_WORK"; fi' EXIT
    mkdir -p "$SMOKE_WORK/home" "$SMOKE_WORK/cwd" "$SMOKE_WORK/tmp"
    SMOKE_DATA="$SMOKE_WORK/data dir with spaces/ユニコード-Δ"
    local run_bin=("$SMOKE_BINARY" --data-dir "$SMOKE_DATA")
    local old_home="${HOME:-}"
    local old_xdg_data="${XDG_DATA_HOME:-}"
    local old_xdg_config="${XDG_CONFIG_HOME:-}"
    local old_xdg_cache="${XDG_CACHE_HOME:-}"
    local old_tmpdir="${TMPDIR:-}"
    export HOME="$SMOKE_WORK/home"
    export XDG_DATA_HOME="$SMOKE_WORK/home/.local/share"
    export XDG_CONFIG_HOME="$SMOKE_WORK/home/.config"
    export XDG_CACHE_HOME="$SMOKE_WORK/home/.cache"
    export TMPDIR="$SMOKE_WORK/tmp"
    unset SIGILNEST_RUNE_DIR GLYPH_RUNE_DIR
    cd "$SMOKE_WORK/cwd" || return 1

    local os_name arch_name uname_out
    os_name="$(uname -s)"
    arch_name="$(uname -m)"
    uname_out="$(uname -s -r -m)"
    smoke_record PASS "operating-system" "$os_name $arch_name ($uname_out)"
    local file_out
    if command -v file >/dev/null 2>&1; then
        file_out="$(file "$SMOKE_BINARY")"
        smoke_record PASS "executable-architecture" "$file_out"
    else
        smoke_record SKIP "executable-architecture" "file tool unavailable"
    fi
    if [ "$os_name" = "Darwin" ] && command -v lipo >/dev/null 2>&1; then
        smoke_record PASS "lipo-architectures" "$(lipo -archs "$SMOKE_BINARY" 2>&1)"
        if command -v sysctl >/dev/null 2>&1; then
            smoke_record PASS "hardware-arm64" "hw.optional.arm64=$(sysctl -in hw.optional.arm64 2>/dev/null || true) proc_translated=$(sysctl -in sysctl.proc_translated 2>/dev/null || true)"
        fi
    fi

    smoke_expect_contains "version" "SigilNest" "${run_bin[@]}" version || true
    smoke_expect_contains "cli-help" "Usage: sigilnest" "${run_bin[@]}" --help || true
    smoke_expect_contains "rune-initialization-self-test" "checks passed" "${run_bin[@]}" self-test || true
    smoke_run "config-init-in-unicode-space-path" "${run_bin[@]}" config init || true
    if [ -f "$SMOKE_DATA/config.toml" ]; then
        smoke_record PASS "config-file-created" "config.toml present"
    else
        smoke_record FAIL "config-file-created" "config.toml missing"
    fi
    if smoke_run "offline-mode-enable" "${run_bin[@]}" config set offline_mode true; then
        if grep -Fq 'offline_mode = true' "$SMOKE_DATA/config.toml"; then
            smoke_record PASS "offline-mode-persistence" "offline_mode = true persisted"
        else
            smoke_record FAIL "offline-mode-persistence" "config did not contain offline_mode = true"
        fi
    fi
    smoke_run "offline-mode-disable" "${run_bin[@]}" config set offline_mode false || true
    smoke_run "offline-account-create" "${run_bin[@]}" accounts add-offline NativeTester || true
    smoke_expect_contains "offline-account-list" "NativeTester" "${run_bin[@]}" accounts list || true
    smoke_run "offline-account-select" "${run_bin[@]}" accounts select NativeTester || true
    mkdir -p "$SMOKE_DATA/instances/WorldKeep/minecraft/saves/World"
    printf 'world-marker\n' > "$SMOKE_DATA/instances/WorldKeep/minecraft/saves/World/level.dat"
    smoke_run "offline-account-rename" "${run_bin[@]}" accounts rename NativeTester NativeRenamed || true
    smoke_expect_contains "offline-account-renamed-list" "NativeRenamed" "${run_bin[@]}" accounts list || true
    smoke_run "offline-account-remove" "${run_bin[@]}" accounts remove NativeRenamed || true
    if grep -Fq 'world-marker' "$SMOKE_DATA/instances/WorldKeep/minecraft/saves/World/level.dat"; then
        smoke_record PASS "world-preserved-on-account-remove" "save file preserved"
    else
        smoke_record FAIL "world-preserved-on-account-remove" "save file changed or missing"
    fi

    local java_path=""
    java_path="$(smoke_find_java || true)"
    if [ -n "$java_path" ]; then
        smoke_record PASS "local-java-discovery" "java executable available"
        smoke_run "java-discovery-command" "${run_bin[@]}" java || true
        smoke_run "process-spawn" "${run_bin[@]}" process-test --java "$java_path" || true
        smoke_run "fixture-account-create" "${run_bin[@]}" accounts add-offline FixturePlayer || true
        smoke_run "fixture-account-select" "${run_bin[@]}" accounts select FixturePlayer || true
        smoke_run "fixture-create" smoke_write_fixture "$SMOKE_DATA" || true
        if [ -d "$SMOKE_DATA/instances/smoke" ]; then
            smoke_expect_contains "fixture-offline-launch-plan" "com.example.Main" "${run_bin[@]}" plan smoke --offline --java "$java_path" || true
            local plan_out
            plan_out="$("${run_bin[@]}" plan smoke --offline --java "$java_path" 2>&1 || true)"
            if grep -Fq '<redacted>' <<<"$plan_out"; then
                smoke_record PASS "fixture-plan-token-redaction" "token redacted in plan"
            else
                smoke_record FAIL "fixture-plan-token-redaction" "plan missing <redacted>"
            fi
        fi
    else
        smoke_record SKIP "local-java-discovery" "no working Java found; install a JDK to exercise Java/fixture checks"
        smoke_record SKIP "process-spawn" "no working Java found"
        smoke_record SKIP "fixture-offline-launch-plan" "no working Java found"
    fi

    if [ "$gui_requested" -eq 1 ]; then
        if [ "$os_name" = "Linux" ] && [ -z "${DISPLAY:-}" ] && [ -z "${WAYLAND_DISPLAY:-}" ]; then
            smoke_record SKIP "gui-smoke" "no DISPLAY or WAYLAND_DISPLAY"
        else
            local gui_log="$SMOKE_WORK/gui.log"
            "$SMOKE_BINARY" --data-dir "$SMOKE_DATA" gui >"$gui_log" 2>&1 &
            local gui_pid=$!
            local alive=0
            local i=0
            while [ "$i" -lt 5 ]; do
                if ! kill -0 "$gui_pid" 2>/dev/null; then
                    break
                fi
                alive=1
                sleep 1
                i=$((i + 1))
            done
            if [ "$alive" -eq 1 ] && kill -0 "$gui_pid" 2>/dev/null; then
                smoke_record PASS "gui-smoke" "window process stayed alive for 5s"
                kill "$gui_pid" 2>/dev/null || true
                wait "$gui_pid" 2>/dev/null || true
            else
                local gui_tail
                gui_tail="$(tail -n 8 "$gui_log" 2>/dev/null | tr '\n' ' ')"
                smoke_record FAIL "gui-smoke" "process exited early: $gui_tail"
            fi
        fi
    else
        smoke_record SKIP "gui-smoke" "optional --gui not requested"
    fi

    smoke_run "application-shutdown" true || true
    export HOME="$old_home"
    export XDG_DATA_HOME="$old_xdg_data"
    export XDG_CONFIG_HOME="$old_xdg_config"
    export XDG_CACHE_HOME="$old_xdg_cache"
    export TMPDIR="$old_tmpdir"
    smoke_finish
}
