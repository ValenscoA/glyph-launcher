#!/usr/bin/env bash
# Verify SigilNest Linux Java discovery, explicit override handling and the
# managed Temurin JDK lifecycle (install -> repair -> corruption -> remove).
#
# All state lives under an isolated --data-dir temp directory. Host JDKs in
# /usr/lib/jvm are only inspected, never modified. The managed install performs
# one bounded live Adoptium download; when the downloaded archive can be
# captured, the corruption-repair check serves it from a local HTTP server so
# the identical archive is not downloaded twice.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/linux/common.sh
source "$script_dir/common.sh"

usage() {
    cat <<'EOF'
Usage: scripts/linux/test-java.sh [--arch <x86_64|aarch64|host>] [--help]

Exercises Java runtime handling with an isolated --data-dir:
  - host Java discovery (reports Java 8/17/25 availability, SKIP if absent)
  - fake JDK fixture for `java set <path>`, `java --java <path>` and `java auto`
  - one bounded live Adoptium Temurin install (`java install 21`) with marker,
    SHA-256, executable permission, probe and architecture verification
  - `java repair 21` on a healthy runtime
  - corruption detection and repair of a managed file in the isolated data dir
  - `java remove 21` and global override cleanup

Options:
  --arch <arch>  Target architecture (default: host). Uses the shared staged
                 tree at dist/linux/stage/<arch>.
  --help, -h     Show this help.

Network: Adoptium metadata/GitHub release access is bounded by config
timeouts (30s HTTP, 240s download, 1 retry). No host files are modified.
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
linux_require_cmd jq
linux_require_cmd sha256sum

# linux_workdir registers an EXIT cleanup trap; call it in this shell (not in a
# command-substitution subshell) so the directory survives until script exit.
_work_pointer="$(mktemp "${TMPDIR:-/tmp}/sigilnest-test-java-pointer.XXXXXX")"
linux_workdir "sigilnest-test-java" > "$_work_pointer"
work="$(cat "$_work_pointer")"
rm -f -- "$_work_pointer"

http_server_pid=""
cleanup() {
    if [[ -n "$http_server_pid" ]]; then
        kill "$http_server_pid" 2>/dev/null || true
        wait "$http_server_pid" 2>/dev/null || true
        http_server_pid=""
    fi
    linux_cleanup
}
trap cleanup EXIT

mkdir -p "$work/home" "$work/xdg-data" "$work/xdg-config" "$work/xdg-cache" "$work/tmp"
data_dir="$work/data/sigilnest"
mkdir -p "$data_dir"

api_arch_for() {
    case "$1" in
        x86_64) printf 'x64\n' ;;
        aarch64) printf 'aarch64\n' ;;
        *) printf '%s\n' "$1" ;;
    esac
}
api_arch="$(api_arch_for "$arch")"

cli() {
    local t="$1"; shift
    local env_args=(
        PATH="/usr/local/bin:/usr/bin:/bin"
        HOME="$work/home"
        XDG_DATA_HOME="$work/xdg-data"
        XDG_CONFIG_HOME="$work/xdg-config"
        XDG_CACHE_HOME="$work/xdg-cache"
        TMPDIR="$work/tmp"
        LANG=C.UTF-8
    )
    if [[ -n "${EXTRA_JAVA_HOME:-}" ]]; then
        env_args+=(JAVA_HOME="$EXTRA_JAVA_HOME")
    fi
    timeout "$t" env -i "${env_args[@]}" "$bin" --data-dir "$data_dir" "$@"
}

OUT=""
RC=0
run_capture() {
    local name="$1" t="$2"; shift 2
    local log="$work/$name.log"
    if cli "$t" "$@" >"$log" 2>&1; then
        RC=0
    else
        RC=$?
    fi
    OUT="$(cat "$log")"
}

sha256_file() {
    linux_sha256 "$1"
}

# ---------------------------------------------------------------------------
# 1. Host Java discovery (8/17/25 reported where available)
# ---------------------------------------------------------------------------
run_capture "discovery-host" 30 java
if [[ "$RC" -eq 0 && "$OUT" == *"Java "* ]]; then
    linux_pass "discovery:host" "java discovery exited 0"
    for major in 8 17 25; do
        if grep -qE "^Java ${major} \(" <<< "$OUT"; then
            line="$(grep -E "^Java ${major} \(" <<< "$OUT" | head -n 1)"
            linux_pass "discovery:java-${major}" "$(linux_redact "$line")"
        else
            linux_skip "discovery:java-${major}" "no Java ${major} runtime installed on host or reported by discovery"
        fi
    done
    if grep -qE '^Java 21 \(' <<< "$OUT"; then
        linux_info "discovery:java-21" "$(linux_redact "$(grep -E '^Java 21 \(' <<< "$OUT" | head -n 1)")"
    fi
else
    linux_fail "discovery:host" "exit=$RC output=$(linux_redact "$OUT" | head -n 1)"
    for major in 8 17 25; do
        linux_skip "discovery:java-${major}" "host discovery failed (exit=$RC)"
    done
fi

# ---------------------------------------------------------------------------
# 2. Fake JDK fixture: discovery, java set, --java, java auto
# ---------------------------------------------------------------------------
fake_jdk="$work/fake-jdk-17"
mkdir -p "$fake_jdk/bin"
cat > "$fake_jdk/bin/java" <<EOF
#!/bin/sh
if [ "\${1:-}" = "-XshowSettings:properties" ]; then
    printf '%s\n' \\
        'Property settings:' \\
        '    java.home = /opt/fake-jdk' \\
        '    java.version = 17.0.2' \\
        '    java.vendor = SigilNest Tests' \\
        '    os.arch = ${arch}' \\
        '    os.name = Linux' \\
        '    os.version = 6.0' \\
        'openjdk version "17.0.2" 2026-01-01' \\
        'OpenJDK Runtime Environment SigilNest Tests (build 17.0.2+1)' >&2
else
    printf '%s\n' \\
        'openjdk version "17.0.2" 2026-01-01' \\
        'OpenJDK Runtime Environment SigilNest Tests (build 17.0.2+1)' >&2
fi
exit 0
EOF
chmod 0755 "$fake_jdk/bin/java"
{
    printf 'IMPLEMENTOR="SigilNest Tests"\n'
    printf 'JAVA_VERSION="17.0.2"\n'
    printf 'OS_ARCH="%s"\n' "$arch"
} > "$fake_jdk/release"

EXTRA_JAVA_HOME="$fake_jdk" run_capture "discovery-fake17" 30 java
EXTRA_JAVA_HOME=""
if [[ "$RC" -eq 0 ]] && grep -qE "^Java 17 \(.*${fake_jdk}/bin/java" <<< "$OUT"; then
    linux_pass "fake-jdk-17:discovery" "JAVA_HOME fake JDK 17 discovered"
else
    linux_fail "fake-jdk-17:discovery" "exit=$RC output=$(linux_redact "$OUT" | head -n 2 | tr '\n' ' ')"
fi

run_capture "set-fake" 30 java set "$fake_jdk/bin/java"
config="$data_dir/config.toml"
if [[ "$RC" -eq 0 && "$OUT" == *"Global Java set to Java 17"* ]] \
    && grep -qF "java_path = \"$fake_jdk/bin/java\"" "$config"; then
    linux_pass "java-set:fake" "java set recorded fake JDK 17 override in config.toml"
else
    linux_fail "java-set:fake" "exit=$RC output=$(linux_redact "$OUT" | head -n 2 | tr '\n' ' ')"
fi

run_capture "explicit-fake" 30 java --java "$fake_jdk/bin/java"
if [[ "$RC" -eq 0 ]] && grep -qE "^Java 17 \(.*${fake_jdk}/bin/java" <<< "$OUT"; then
    linux_pass "java-explicit:fake" "java --java probed fake JDK 17"
else
    linux_fail "java-explicit:fake" "exit=$RC output=$(linux_redact "$OUT" | head -n 2 | tr '\n' ' ')"
fi

run_capture "auto" 30 java auto
if [[ "$RC" -eq 0 && "$OUT" == *"Global Java override cleared"* ]] \
    && grep -qE '^java_path = ""' "$config"; then
    linux_pass "java-auto" "java auto cleared the global override"
else
    linux_fail "java-auto" "exit=$RC output=$(linux_redact "$OUT" | head -n 2 | tr '\n' ' ')"
fi

host_jdk21="/usr/lib/jvm/java-21-openjdk/bin/java"
if [[ -x "$host_jdk21" ]]; then
    run_capture "set-host21" 30 java set "$host_jdk21"
    if [[ "$RC" -eq 0 && "$OUT" == *"Global Java set to Java 21"* ]]; then
        linux_pass "java-set:host-21" "java set accepted host JDK 21 (inspect only)"
    else
        linux_fail "java-set:host-21" "exit=$RC output=$(linux_redact "$OUT" | head -n 2 | tr '\n' ' ')"
    fi
    run_capture "auto-after-host" 30 java auto
    if [[ "$RC" -eq 0 ]]; then
        linux_pass "java-auto:host-21" "override cleared after host JDK test"
    else
        linux_fail "java-auto:host-21" "exit=$RC"
    fi
else
    linux_skip "java-set:host-21" "no host JDK 21 at /usr/lib/jvm/java-21-openjdk/bin/java"
fi

# ---------------------------------------------------------------------------
# 3. Managed Java 21 install (one bounded live Adoptium download)
# ---------------------------------------------------------------------------
cat > "$config" <<'EOF'
adoptium_api_url = "https://api.adoptium.net/v3"
http_timeout_secs = 30
download_timeout_secs = 240
download_retries = 1
java_auto_install = true
offline_mode = false
EOF

install_log="$work/install-21.log"
install_rc_file="$work/install-21.rc"
cache_archive="$work/adoptium-jdk21.tar.gz"
rm -f "$cache_archive" "$install_rc_file"
(
    if cli 300 java install 21 >"$install_log" 2>&1; then
        echo 0 > "$install_rc_file"
    else
        echo $? > "$install_rc_file"
    fi
) &
install_pid=$!
# The CLI downloads to a temp file and renames it to <package>.tar.gz before
# extraction, so a hardlink captured while it exists is the complete archive.
while kill -0 "$install_pid" 2>/dev/null; do
    for candidate in "$data_dir"/java/.work-*/*.tar.gz "$data_dir"/java/.work-*/*.zip; do
        if [[ -f "$candidate" && ! -e "$cache_archive" ]]; then
            ln "$candidate" "$cache_archive" 2>/dev/null || cp "$candidate" "$cache_archive" 2>/dev/null || true
        fi
    done
    sleep 0.05
done
wait "$install_pid" 2>/dev/null || true
install_rc=1
if [[ -f "$install_rc_file" ]]; then
    install_rc="$(cat "$install_rc_file")"
fi
OUT="$(cat "$install_log" 2>/dev/null || true)"

managed_root="$data_dir/java/21"
marker="$managed_root/.sigilnest-java.json"
managed_ok=0
if [[ "$install_rc" -eq 0 && "$OUT" == *"Java 21 runtime ready"* && -f "$marker" ]]; then
    linux_pass "managed-install:21" "java install 21 completed via live Adoptium download"
    managed_ok=1
else
    linux_fail "managed-install:21" "exit=$install_rc output=$(linux_redact "$OUT" | tail -n 3 | tr '\n' ' ' | cut -c1-300)"
fi

if [[ "$managed_ok" -eq 1 ]]; then
    marker_schema="$(jq -r '.schema // empty' "$marker")"
    marker_major="$(jq -r '.major // empty' "$marker")"
    marker_arch="$(jq -r '.arch // empty' "$marker")"
    marker_version="$(jq -r '.version // empty' "$marker")"
    marker_executable="$(jq -r '.executable // empty' "$marker")"
    marker_archive_url="$(jq -r '.archive_url // empty' "$marker")"
    marker_archive_sha="$(jq -r '.archive_sha256 // empty' "$marker")"
    marker_archive_size="$(jq -r '.archive_size // 0' "$marker")"
    marker_release_sha="$(jq -r '.release_sha256 // empty' "$marker")"
    marker_exe_sha="$(jq -r '.executable_sha256 // empty' "$marker")"
    if [[ "$marker_schema" == "1" && "$marker_major" == "21" \
        && "$marker_arch" == "$arch" && "$marker_executable" == "bin/java" \
        && -n "$marker_version" && -n "$marker_archive_url" \
        && "$marker_archive_sha" =~ ^[0-9a-f]{64}$ \
        && "$marker_archive_size" -gt 0 ]]; then
        linux_pass "managed-marker:21" "schema=1 major=21 arch=$marker_arch version=$marker_version executable=$marker_executable"
    else
        linux_fail "managed-marker:21" "schema=$marker_schema major=$marker_major arch=$marker_arch version=$marker_version executable=$marker_executable"
    fi
    if [[ "$marker_arch" == "$arch" ]]; then
        linux_pass "managed-arch:21" "managed runtime architecture '$marker_arch' matches host '$arch'"
    else
        linux_fail "managed-arch:21" "marker arch '$marker_arch' != host '$arch'"
    fi

    if [[ -f "$managed_root/release" ]] \
        && [[ "$(sha256_file "$managed_root/release")" == "$marker_release_sha" ]]; then
        linux_pass "managed-release-sha256:21" "release file SHA-256 matches marker"
    else
        linux_fail "managed-release-sha256:21" "release file missing or SHA-256 mismatch"
    fi
    if [[ -x "$managed_root/bin/java" ]] \
        && [[ "$(sha256_file "$managed_root/bin/java")" == "$marker_exe_sha" ]]; then
        perms="$(stat -c '%a' "$managed_root/bin/java" 2>/dev/null || echo unknown)"
        linux_pass "managed-executable:21" "bin/java executable (mode $perms), SHA-256 matches marker"
    else
        linux_fail "managed-executable:21" "bin/java missing, not executable, or SHA-256 mismatch"
    fi

    # Archive integrity: verify captured archive against marker, and verify the
    # marker checksum against live Adoptium metadata (small metadata request).
    if [[ -f "$cache_archive" ]]; then
        cached_size="$(linux_file_size "$cache_archive")"
        cached_sha="$(sha256_file "$cache_archive")"
        if [[ "$cached_size" == "$marker_archive_size" && "$cached_sha" == "$marker_archive_sha" ]]; then
            linux_pass "managed-archive-sha256:21" "captured archive size=$cached_size sha256=$cached_sha matches marker"
        else
            linux_fail "managed-archive-sha256:21" "captured archive mismatch (size=$cached_size sha=$cached_sha)"
        fi
    else
        linux_skip "managed-archive-sha256:21" "archive was not captured during install; extracted release/executable hashes verified"
    fi
    if linux_have curl; then
        meta_url="https://api.adoptium.net/v3/assets/latest/21/hotspot?architecture=${api_arch}&image_type=jdk&os=linux&vendor=eclipse"
        meta_json="$work/adoptium-meta.json"
        if timeout 30 curl -fsSL "$meta_url" -o "$meta_json" 2>/dev/null; then
            upstream_sha="$(jq -r --arg url "$marker_archive_url" '.[] | select(.binary.package.link == $url) | .binary.package.checksum' "$meta_json" 2>/dev/null | head -n 1)"
            upstream_size="$(jq -r --arg url "$marker_archive_url" '.[] | select(.binary.package.link == $url) | .binary.package.size' "$meta_json" 2>/dev/null | head -n 1)"
            if [[ -n "$upstream_sha" && "$upstream_sha" == "$marker_archive_sha" && "$upstream_size" == "$marker_archive_size" ]]; then
                linux_pass "managed-upstream-sha256:21" "marker archive_sha256/size match Adoptium metadata"
            else
                linux_fail "managed-upstream-sha256:21" "Adoptium metadata mismatch (sha=$upstream_sha size=$upstream_size)"
            fi
        else
            linux_skip "managed-upstream-sha256:21" "Adoptium metadata fetch failed or timed out"
        fi
    else
        linux_skip "managed-upstream-sha256:21" "curl not available"
    fi

    run_capture "managed-probe" 30 java
    if [[ "$RC" -eq 0 ]] \
        && grep -qF "$managed_root/bin/java [managed]" <<< "$OUT"; then
        linux_pass "managed-probe:21" "java discovery probes managed runtime as healthy [managed]"
    else
        linux_fail "managed-probe:21" "exit=$RC output=$(linux_redact "$OUT" | head -n 3 | tr '\n' ' ')"
    fi

    # Healthy repair must not download again.
    run_capture "repair-healthy" 60 java repair 21
    if [[ "$RC" -eq 0 && "$OUT" == *"healthy"* && "$OUT" != *"Downloading"* ]]; then
        linux_pass "managed-repair:healthy" "java repair 21 reported healthy without downloading"
    else
        linux_fail "managed-repair:healthy" "exit=$RC output=$(linux_redact "$OUT" | tail -n 2 | tr '\n' ' ')"
    fi

    # Corruption detection in the isolated managed runtime.
    printf 'corrupt\n' >> "$managed_root/release"
    run_capture "corruption-detect" 30 java
    if [[ "$RC" -eq 0 ]] \
        && grep -qF "$managed_root/bin/java [managed, needs repair]" <<< "$OUT"; then
        linux_pass "managed-corruption:detect" "modified release file reported as [managed, needs repair]"
    else
        linux_fail "managed-corruption:detect" "exit=$RC output=$(linux_redact "$OUT" | head -n 3 | tr '\n' ' ')"
    fi

    # Repair the corrupted runtime. Serve the captured archive from a local
    # HTTP server when available to avoid downloading the same archive twice.
    repair_ok=0
    cache_valid=0
    if [[ -f "$cache_archive" && "$(sha256_file "$cache_archive")" == "$marker_archive_sha" ]] && linux_have python3; then
        cache_valid=1
    fi
    if [[ "$cache_valid" -eq 1 ]]; then
        serve_dir="$work/http-serve"
        port_file="$work/http-port"
        mkdir -p "$serve_dir/v3/assets/latest/21"
        pkg_name="$(jq -r '.package_name // empty' "$marker")"
        [[ -n "$pkg_name" ]] || pkg_name="adoptium-jdk21.tar.gz"
        ln "$cache_archive" "$serve_dir/$pkg_name" 2>/dev/null || cp "$cache_archive" "$serve_dir/$pkg_name"
        cat > "$work/http_server.py" <<'PYEOF'
import http.server
import socketserver
import sys
import urllib.parse

directory, port_file = sys.argv[1], sys.argv[2]


class Handler(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, directory=directory, **kwargs)

    def do_GET(self):
        self.path = urllib.parse.urlsplit(self.path).path
        return super().do_GET()

    def log_message(self, *args):
        pass


with socketserver.TCPServer(("127.0.0.1", 0), Handler) as server:
    with open(port_file, "w", encoding="utf-8") as handle:
        handle.write(str(server.server_address[1]))
    server.serve_forever()
PYEOF
        rm -f "$port_file"
        python3 "$work/http_server.py" "$serve_dir" "$port_file" >"$work/http-server.log" 2>&1 &
        http_server_pid=$!
        port=""
        for _ in $(seq 1 50); do
            if [[ -s "$port_file" ]]; then
                port="$(cat "$port_file")"
                break
            fi
            sleep 0.1
        done
        if [[ -n "$port" ]]; then
            jq -n \
                --arg url "http://127.0.0.1:${port}/${pkg_name}" \
                --arg name "$pkg_name" \
                --argjson size "$marker_archive_size" \
                --arg checksum "$marker_archive_sha" \
                --arg version "$marker_version" \
                --arg release "$(jq -r '.release_name // .version' "$marker")" \
                --arg api_arch "$api_arch" \
                '[{binary:{os:"linux",architecture:$api_arch,image_type:"jdk",package:{link:$url,name:$name,size:$size,checksum:$checksum}},version:{major:21,openjdk_version:$version},release_name:$release}]' \
                > "$serve_dir/v3/assets/latest/21/hotspot"
            sed -i "s#^adoptium_api_url = .*#adoptium_api_url = \"http://127.0.0.1:${port}/v3\"#" "$config"
            run_capture "repair-corrupt-cached" 120 java repair 21
            if [[ "$RC" -eq 0 && "$OUT" == *"Repaired managed Java 21 runtime"* ]]; then
                linux_pass "managed-repair:corrupt" "java repair 21 repaired corruption using cached archive (no second Adoptium download)"
                repair_ok=1
            else
                linux_fail "managed-repair:corrupt" "cached repair failed exit=$RC output=$(linux_redact "$OUT" | tail -n 3 | tr '\n' ' ' | cut -c1-300)"
            fi
        else
            linux_warn "managed-repair:cache" "local HTTP server did not start; falling back to live repair"
        fi
        if [[ -n "$http_server_pid" ]]; then
            kill "$http_server_pid" 2>/dev/null || true
            wait "$http_server_pid" 2>/dev/null || true
            http_server_pid=""
        fi
    fi
    if [[ "$repair_ok" -eq 0 && "$cache_valid" -eq 0 ]]; then
        sed -i 's#^adoptium_api_url = .*#adoptium_api_url = "https://api.adoptium.net/v3"#' "$config"
        run_capture "repair-corrupt-live" 240 java repair 21
        if [[ "$RC" -eq 0 && "$OUT" == *"Repaired managed Java 21 runtime"* ]]; then
            linux_pass "managed-repair:corrupt" "java repair 21 repaired corruption via live Adoptium download"
            repair_ok=1
        else
            linux_fail "managed-repair:corrupt" "exit=$RC output=$(linux_redact "$OUT" | tail -n 3 | tr '\n' ' ' | cut -c1-300)"
        fi
    fi

    if [[ "$repair_ok" -eq 1 ]]; then
        if ! grep -q 'corrupt' "$managed_root/release" \
            && [[ "$(sha256_file "$managed_root/release")" == "$(jq -r '.release_sha256' "$marker")" ]] \
            && [[ "$(sha256_file "$managed_root/bin/java")" == "$(jq -r '.executable_sha256' "$marker")" ]]; then
            linux_pass "managed-repair:verify" "repaired runtime release/executable hashes match refreshed marker"
        else
            linux_fail "managed-repair:verify" "repaired runtime hashes do not match marker or corrupt text remains"
        fi
        run_capture "post-repair-probe" 30 java
        if [[ "$RC" -eq 0 ]] && grep -qF "$managed_root/bin/java [managed]" <<< "$OUT"; then
            linux_pass "managed-repair:probe" "repaired runtime is healthy [managed]"
        else
            linux_fail "managed-repair:probe" "exit=$RC output=$(linux_redact "$OUT" | head -n 2 | tr '\n' ' ')"
        fi
    fi

    # Remove: select the managed runtime first to confirm override cleanup.
    run_capture "set-managed" 30 java set "$managed_root/bin/java"
    if [[ "$RC" -eq 0 ]] && grep -qF "java_path = \"$managed_root/bin/java\"" "$config"; then
        linux_pass "java-set:managed" "global override pointed at managed Java 21"
    else
        linux_fail "java-set:managed" "exit=$RC output=$(linux_redact "$OUT" | head -n 2 | tr '\n' ' ')"
    fi
    run_capture "remove-21" 60 java remove 21
    if [[ "$RC" -eq 0 && "$OUT" == *"Removed managed Java 21 runtime"* && ! -e "$managed_root" ]]; then
        linux_pass "managed-remove:21" "java remove 21 deleted the managed runtime directory"
    else
        linux_fail "managed-remove:21" "exit=$RC output=$(linux_redact "$OUT" | tail -n 2 | tr '\n' ' ')"
    fi
    if grep -qE '^java_path = ""' "$config"; then
        linux_pass "managed-remove:override" "global java_path override cleared after removing managed runtime"
    else
        linux_fail "managed-remove:override" "java_path still set after removing managed runtime"
    fi
    run_capture "post-remove-list" 30 java
    if [[ "$RC" -eq 0 ]] && ! grep -qF "$managed_root/bin/java" <<< "$OUT"; then
        linux_pass "managed-remove:discovery" "managed Java 21 no longer listed after removal"
    else
        linux_fail "managed-remove:discovery" "exit=$RC managed runtime still listed"
    fi
else
    linux_skip "managed-marker:21" "managed install failed"
    linux_skip "managed-repair:21" "managed install failed"
    linux_skip "managed-corruption:21" "managed install failed"
    linux_skip "managed-remove:21" "managed install failed"
fi

linux_summary
