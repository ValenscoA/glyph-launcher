#!/usr/bin/env bash
# Shared installed-CLI regression suite for the SigilNest Linux lifecycle tests.
#
# Runs as an unprivileged user (uid 1000 on the host or inside a rootfs
# harness) from an unrelated CWD, with isolated HOME/XDG directories and
# synthetic fixtures only. Results are written as `STATUS|name|detail` lines
# to $RESULTS_FILE so the host orchestrator can feed them through common.sh.
#
# Inputs (environment):
#   BIN                 Executable/entrypoint to test (e.g. /usr/bin/sigilnest,
#                       extracted portable binary, or AppImage AppRun)
#   WORK                Writable work root (e.g. /work or host temp dir)
#   FIXTURES_SCRIPT     Path to tests/linux/fixtures/make-fixtures.sh
#   RESULTS_FILE        Output results file
#   EXPECTED_VERSION    Version the binary should report (optional)
#   EXPECTED_ARCH       x86_64 or aarch64
#   APP_ROOT            Application tree root (default: /)
#   ASSETS_DIR          Share dir holding desktop/metainfo/icons/docs
#                       (default: $APP_ROOT/usr/share)
#   BIN_DIR             Dir holding sigilnest/sigilnest-gui (default: $APP_ROOT/usr/bin)
#   EXPECTED_CWD        CWD the suite is launched from (optional check)
#   EXPECTED_PACKAGE    Set to 1 for system package installs (/usr not writable)
#   NO_JAVA_BIN         Wrapper that hides host JDKs for the missing-Java check
#   SKIP_RELOCATED_BIN  Set to 1 when copying BIN alone is not valid (AppRun)
#   EXPECT_EXEC         Exact Exec= line for desktop entry (optional)
#
# No real user data, keyrings, Java installations or network services are
# touched. All fixture content is synthetic (see tests/linux/fixtures/README.md).
set -uo pipefail

: "${BIN:?BIN is required}"
: "${WORK:?WORK is required}"
: "${FIXTURES_SCRIPT:?FIXTURES_SCRIPT is required}"
: "${RESULTS_FILE:?RESULTS_FILE is required}"

EXPECTED_ARCH="${EXPECTED_ARCH:-$(uname -m)}"
EXPECTED_VERSION="${EXPECTED_VERSION:-}"
APP_ROOT="${APP_ROOT:-/}"
ASSETS_DIR="${ASSETS_DIR:-$APP_ROOT/usr/share}"
BIN_DIR="${BIN_DIR:-$APP_ROOT/usr/bin}"
EXPECTED_CWD="${EXPECTED_CWD:-}"
EXPECTED_PACKAGE="${EXPECTED_PACKAGE:-0}"
NO_JAVA_BIN="${NO_JAVA_BIN:-}"
SKIP_RELOCATED_BIN="${SKIP_RELOCATED_BIN:-0}"
EXPECT_EXEC="${EXPECT_EXEC:-}"

CLIENT_ID="5754860b-7eec-470b-9c2f-87a49f5e1160"
TOKEN_RE='(access_token|refresh_token|client_secret|Bearer[[:space:]]+[A-Za-z0-9._~+/-]{8,}|eyJ[A-Za-z0-9_-]{10,}|-----BEGIN)'

: > "$RESULTS_FILE"

emit() {
    printf '%s|%s|%s\n' "$1" "$2" "${3:-}" >> "$RESULTS_FILE"
}

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
new_iso() {
    local dir="$1"
    mkdir -p \
        "$dir/home" \
        "$dir/xdg-data" \
        "$dir/xdg-config" \
        "$dir/xdg-cache" \
        "$dir/xdg-state" \
        "$dir/xdg-runtime" \
        "$dir/tmp"
    chmod 0700 "$dir/xdg-runtime"
}

RUN_OUT=""
RUN_RC=0
RUN_TIMEOUT=""
EXTRA_ENV=()

run_cli() {
    local bin="$1" iso="$2" cwd="$3" data="$4"
    shift 4
    local -a envs=(
        PATH=/usr/local/bin:/usr/bin:/bin
        HOME="$iso/home"
        XDG_DATA_HOME="$iso/xdg-data"
        XDG_CONFIG_HOME="$iso/xdg-config"
        XDG_CACHE_HOME="$iso/xdg-cache"
        XDG_STATE_HOME="$iso/xdg-state"
        XDG_RUNTIME_DIR="$iso/xdg-runtime"
        TMPDIR="$iso/tmp"
        LANG=C.UTF-8
        LC_ALL=C.UTF-8
    )
    if [[ ${#EXTRA_ENV[@]} -gt 0 ]]; then
        envs+=("${EXTRA_ENV[@]}")
    fi
    local -a cmd=("$bin")
    if [[ -n "$data" ]]; then
        cmd+=(--data-dir "$data")
    fi
    cmd+=("$@")
    if [[ -n "$RUN_TIMEOUT" ]]; then
        cmd=(timeout "$RUN_TIMEOUT" "${cmd[@]}")
    fi
    RUN_OUT=""
    RUN_RC=0
    if RUN_OUT="$(cd "$cwd" && env -i "${envs[@]}" "${cmd[@]}" 2>&1)"; then
        RUN_RC=0
    else
        RUN_RC=$?
    fi
}

has_token_material() {
    grep -Eiq "$TOKEN_RE" <<< "$1"
}

snapshot_tree() {
    local dir="$1" out="$2"
    : > "$out"
    if [[ -d "$dir" ]]; then
        (
            cd "$dir" || exit 1
            find . -type f -print0 | LC_ALL=C sort -z | while IFS= read -r -d '' f; do
                printf '%s %s\n' "$(sha256sum "$f" | awk '{print $1}')" "$f"
            done
        ) > "$out"
    fi
}

changed_paths() {
    local before="$1" after="$2"
    awk '
        NR == FNR { b[$2] = $1; next }
        { a[$2] = $1 }
        END {
            for (p in b) if (!(p in a) || a[p] != b[p]) print p
            for (p in a) if (!(p in b)) print p
        }
    ' "$before" "$after" | LC_ALL=C sort
}

assert_unchanged() {
    local label="$1" before="$2" after="$3"
    local changed
    changed="$(changed_paths "$before" "$after" | tr '\n' ' ')"
    if [[ -z "$changed" ]]; then
        emit PASS "$label" "SHA-256 manifest unchanged"
    else
        emit FAIL "$label" "unexpected changes: $changed"
    fi
}

assert_changed_exact() {
    local label="$1" before="$2" after="$3"
    shift 3
    local actual expected
    actual="$(changed_paths "$before" "$after")"
    expected="$(printf '%s\n' "$@" | LC_ALL=C sort)"
    if [[ "$actual" == "$expected" ]]; then
        emit PASS "$label" "changed exactly: $(printf '%s' "$expected" | tr '\n' ' ')"
    else
        emit FAIL "$label" "expected [$(printf '%s' "$expected" | tr '\n' ' ')] got [$(printf '%s' "$actual" | tr '\n' ' ')]"
    fi
}

iso_dirs_empty() {
    local dir="$1"
    [[ -z "$(find "$dir/home" "$dir/xdg-data" "$dir/xdg-config" "$dir/xdg-cache" "$dir/xdg-state" "$dir/xdg-runtime" "$dir/tmp" -mindepth 1 -print -quit 2>/dev/null)" ]]
}

file_hash() {
    sha256sum "$1" | awk '{print $1}'
}

# ---------------------------------------------------------------------------
# 0. Environment and fixture generation
# ---------------------------------------------------------------------------
if [[ "$(id -u)" != "0" ]]; then
    emit PASS "unprivileged-uid" "running as unprivileged uid $(id -u)"
else
    emit FAIL "unprivileged-uid" "refusing to run host checks as root (uid 0)"
fi

if [[ -n "$EXPECTED_CWD" ]]; then
    if [[ "$(pwd -P)" == "$(cd "$EXPECTED_CWD" 2>/dev/null && pwd -P)" ]]; then
        emit PASS "unrelated-cwd" "CWD is $EXPECTED_CWD"
    else
        emit FAIL "unrelated-cwd" "CWD is $(pwd -P), expected $EXPECTED_CWD"
    fi
fi

if [[ "$EXPECTED_PACKAGE" == "1" ]]; then
    pkg_mode="$(stat -c '%a' "$BIN_DIR/sigilnest" 2>/dev/null || echo missing)"
    if [[ "$pkg_mode" == "755" ]]; then
        emit PASS "app-tree-permissions" "$BIN_DIR/sigilnest mode 755 (no group/other write)"
    else
        emit FAIL "app-tree-permissions" "$BIN_DIR/sigilnest mode $pkg_mode, expected 755"
    fi
fi

CHECKS="$WORK/checks"
mkdir -p "$CHECKS/cwd" "$CHECKS/fixtures"
CWD="$CHECKS/cwd"

if bash "$FIXTURES_SCRIPT" --dest "$CHECKS/fixtures" --arch "$EXPECTED_ARCH" >"$CHECKS/fixtures-generate.log" 2>&1; then
    emit PASS "fixtures-generate" "generated synthetic fixtures (data, legacy glyph, fake JDK)"
else
    emit FAIL "fixtures-generate" "$(tail -n 2 "$CHECKS/fixtures-generate.log" | tr '\n' ' ' | cut -c1-300)"
fi

if [[ -f "$CHECKS/fixtures/sigilnest-data/config.toml" ]] \
    && [[ -f "$CHECKS/fixtures/sigilnest-data/accounts.json" ]] \
    && [[ -f "$CHECKS/fixtures/legacy-glyph/config.toml" ]] \
    && [[ -x "$CHECKS/fixtures/fake-jdk-17/bin/java" ]]; then
    emit PASS "fixtures-layout" "current data, legacy glyph data and fake JDK present"
else
    emit FAIL "fixtures-layout" "expected fixture files missing"
fi

if grep -q 'SYNTHETIC SIGILNEST TEST FIXTURE' "$CHECKS/fixtures/sigilnest-data/SYNTHETIC-FIXTURE.txt" 2>/dev/null \
    && ! grep -rIlE "$TOKEN_RE" "$CHECKS/fixtures" >/dev/null 2>&1; then
    emit PASS "fixtures-synthetic" "fixtures clearly marked synthetic and contain no token-like content"
else
    emit FAIL "fixtures-synthetic" "fixture notice missing or token-like content found"
fi

# Generator must refuse to overwrite a non-empty directory without its marker.
mkdir -p "$CHECKS/safety"
printf 'precious-synthetic-sentinel\n' > "$CHECKS/safety/precious.txt"
if bash "$FIXTURES_SCRIPT" --data-out "$CHECKS/safety" --arch "$EXPECTED_ARCH" >"$CHECKS/safety.log" 2>&1; then
    emit FAIL "fixtures-overwrite-guard" "generator overwrote a non-empty directory without marker"
elif [[ "$(cat "$CHECKS/safety/precious.txt" 2>/dev/null || true)" == "precious-synthetic-sentinel" ]] \
    && [[ ! -e "$CHECKS/safety/config.toml" ]]; then
    emit PASS "fixtures-overwrite-guard" "generator refused non-empty unmarked target and left it intact"
else
    emit FAIL "fixtures-overwrite-guard" "generator failed but modified the protected directory"
fi

DATA_RO="$CHECKS/data-ro"
DATA_MUT="$CHECKS/data-mut"
DATA_EMPTY="$CHECKS/data-empty"
FAKE_JDK="$CHECKS/fixtures/fake-jdk-17"
if bash "$FIXTURES_SCRIPT" --data-out "$DATA_RO" --arch "$EXPECTED_ARCH" >"$CHECKS/fixture-ro.log" 2>&1 \
    && bash "$FIXTURES_SCRIPT" --data-out "$DATA_MUT" --arch "$EXPECTED_ARCH" >"$CHECKS/fixture-mut.log" 2>&1; then
    emit PASS "fixtures-data-dirs" "generated isolated data fixtures at exact paths"
else
    emit FAIL "fixtures-data-dirs" "could not generate data fixtures"
fi
mkdir -p "$DATA_EMPTY"

# ---------------------------------------------------------------------------
# 1. Read-only CLI regression against the current fixture
# ---------------------------------------------------------------------------
ISO_RO="$CHECKS/iso-ro"
new_iso "$ISO_RO"
snapshot_tree "$DATA_RO" "$CHECKS/data-ro-before.sha256"

# --help
run_cli "$BIN" "$ISO_RO" "$CWD" "$DATA_RO" --help
if [[ "$RUN_RC" -eq 0 && "$RUN_OUT" == *"Usage: sigilnest"* && "$RUN_OUT" == *"accounts"* && "$RUN_OUT" == *"self-test"* ]]; then
    emit PASS "cli-help" "--help exited 0 and printed usage"
else
    emit FAIL "cli-help" "exit=$RUN_RC output=$(head -n 2 <<<"$RUN_OUT" | tr '\n' ' ' | cut -c1-200)"
fi

# version
run_cli "$BIN" "$ISO_RO" "$CWD" "$DATA_RO" version
if [[ "$RUN_RC" -eq 0 ]] && [[ "$RUN_OUT" =~ ^SigilNest\ [0-9] ]] \
    && { [[ -z "$EXPECTED_VERSION" ]] || [[ "$RUN_OUT" == "SigilNest $EXPECTED_VERSION" ]]; }; then
    emit PASS "cli-version" "$RUN_OUT"
else
    emit FAIL "cli-version" "exit=$RUN_RC output='$(head -n 1 <<<"$RUN_OUT")' expected='SigilNest $EXPECTED_VERSION'"
fi

# self-test
run_cli "$BIN" "$ISO_RO" "$CWD" "$DATA_RO" self-test
if [[ "$RUN_RC" -eq 0 && "$RUN_OUT" == *"Rune self-test:"* && "$RUN_OUT" == *"checks passed"* ]]; then
    emit PASS "cli-self-test" "$(grep 'Rune self-test:' <<<"$RUN_OUT" | tail -n 1)"
else
    emit FAIL "cli-self-test" "exit=$RUN_RC output=$(tail -n 2 <<<"$RUN_OUT" | tr '\n' ' ' | cut -c1-200)"
fi

# accounts status: bundled client ID, source bundled, no token material
run_cli "$BIN" "$ISO_RO" "$CWD" "$DATA_RO" accounts status
ACCOUNTS_STATUS_OUT="$RUN_OUT"
if [[ "$RUN_RC" -eq 0 ]] \
    && [[ "$RUN_OUT" == *"Microsoft application ID: $CLIENT_ID"* ]] \
    && [[ "$RUN_OUT" == *"Microsoft application ID source: bundled"* ]] \
    && [[ "$RUN_OUT" == *"Accounts: 2"* ]]; then
    emit PASS "accounts-status-bundled-id" "bundled client ID 5754860b-7eec-470b-9c2f-87a49f5e1160 and source=bundled"
else
    emit FAIL "accounts-status-bundled-id" "exit=$RUN_RC output=$(head -n 4 <<<"$RUN_OUT" | tr '\n' ' ' | cut -c1-300)"
fi
if has_token_material "$RUN_OUT"; then
    emit FAIL "accounts-status-token-safety" "token-like output detected"
else
    emit PASS "accounts-status-token-safety" "no token-like output"
fi

# accounts list / info on synthetic offline + Microsoft metadata fixtures
run_cli "$BIN" "$ISO_RO" "$CWD" "$DATA_RO" accounts list
if [[ "$RUN_RC" -eq 0 && "$RUN_OUT" == *"SyntheticAlex"* && "$RUN_OUT" == *"SyntheticMicrosoft"* ]]; then
    emit PASS "accounts-list-fixtures" "lists synthetic offline and Microsoft metadata accounts"
else
    emit FAIL "accounts-list-fixtures" "exit=$RUN_RC output=$(head -n 3 <<<"$RUN_OUT" | tr '\n' ' ' | cut -c1-250)"
fi
if has_token_material "$RUN_OUT"; then
    emit FAIL "accounts-list-token-safety" "token-like output detected"
else
    emit PASS "accounts-list-token-safety" "no token-like output"
fi
run_cli "$BIN" "$ISO_RO" "$CWD" "$DATA_RO" accounts info SyntheticMicrosoft
if [[ "$RUN_RC" -eq 0 && "$RUN_OUT" == *"Type:"*"microsoft"* && "$RUN_OUT" == *"0123456789abcdef0123456789abcdef"* ]]; then
    emit PASS "accounts-info-fixture" "synthetic Microsoft metadata readable"
else
    emit FAIL "accounts-info-fixture" "exit=$RUN_RC output=$(head -n 3 <<<"$RUN_OUT" | tr '\n' ' ' | cut -c1-250)"
fi
if has_token_material "$RUN_OUT"; then
    emit FAIL "accounts-info-token-safety" "token-like output detected"
else
    emit PASS "accounts-info-token-safety" "no token-like output"
fi

# instances and loader support
run_cli "$BIN" "$ISO_RO" "$CWD" "$DATA_RO" instances
if [[ "$RUN_RC" -eq 0 ]] \
    && [[ "$RUN_OUT" == *"SyntheticVanilla"* ]] \
    && [[ "$RUN_OUT" == *"SyntheticFabric"* ]] \
    && [[ "$RUN_OUT" == *"SyntheticQuilt"* ]] \
    && [[ "$RUN_OUT" == *"SyntheticForge"* ]] \
    && [[ "$RUN_OUT" == *"SyntheticNeoForge"* ]]; then
    emit PASS "instances-fixtures" "lists Vanilla/Fabric/Quilt/Forge/NeoForge fixture instances"
else
    emit FAIL "instances-fixtures" "exit=$RUN_RC output=$(head -n 4 <<<"$RUN_OUT" | tr '\n' ' ' | cut -c1-300)"
fi

run_cli "$BIN" "$ISO_RO" "$CWD" "$DATA_RO" instance logs SyntheticFabric
if [[ "$RUN_RC" -eq 0 && "$RUN_OUT" == *"synthetic instance log for SyntheticFabric"* ]]; then
    emit PASS "instance-logs-fixture" "synthetic instance log readable"
else
    emit FAIL "instance-logs-fixture" "exit=$RUN_RC output=$(head -n 2 <<<"$RUN_OUT" | tr '\n' ' ' | cut -c1-200)"
fi

# Loader profile integrity for all non-vanilla fixtures.
loader_ok=1
loader_detail=""
for inst in SyntheticFabric SyntheticQuilt SyntheticForge SyntheticNeoForge; do
    meta="$DATA_RO/instances/$inst/instance.json"
    mc_ver="$(grep -o '"version_id"[[:space:]]*:[[:space:]]*"[^"]*"' "$meta" | sed -E 's/.*"([^"]*)"$/\1/')"
    loader_id="$(grep -o '"loader_id"[[:space:]]*:[[:space:]]*"[^"]*"' "$meta" | sed -E 's/.*"([^"]*)"$/\1/')"
    expected_sha="$(grep -o '"loader_profile_sha256"[[:space:]]*:[[:space:]]*"[0-9a-fA-F]*"' "$meta" | sed -E 's/.*"([0-9a-fA-F]{64})"/\1/')"
    profile="$DATA_RO/meta/loaders/$mc_ver/$loader_id.json"
    if [[ ! -f "$profile" ]] || [[ -z "$expected_sha" ]]; then
        loader_ok=0
        loader_detail+="$inst missing profile/sha; "
        continue
    fi
    actual_sha="$(file_hash "$profile")"
    if [[ "$actual_sha" != "$expected_sha" ]]; then
        loader_ok=0
        loader_detail+="$inst sha mismatch; "
    fi
done
if [[ "$loader_ok" -eq 1 ]]; then
    emit PASS "loader-profiles" "Fabric/Quilt/Forge/NeoForge loader profile SHA-256 values match instance metadata"
else
    emit FAIL "loader-profiles" "$loader_detail"
fi

# Java discovery: managed current marker + legacy .glyph-java.json marker.
run_cli "$BIN" "$ISO_RO" "$CWD" "$DATA_RO" java
if [[ "$RUN_RC" -eq 0 ]] \
    && grep -q "java/17/bin/java \[managed\]" <<< "$RUN_OUT" \
    && grep -q "java/21/bin/java \[managed\]" <<< "$RUN_OUT"; then
    emit PASS "java-managed-discovery" "managed Java 17 (.sigilnest-java.json) and 21 (.glyph-java.json) discovered"
else
    emit FAIL "java-managed-discovery" "exit=$RUN_RC output=$(head -n 5 <<<"$RUN_OUT" | tr '\n' ' ' | cut -c1-300)"
fi

run_cli "$BIN" "$ISO_RO" "$CWD" "$DATA_RO" java --java "$FAKE_JDK/bin/java"
if [[ "$RUN_RC" -eq 0 && "$RUN_OUT" == *"Java 17"* && "$RUN_OUT" == *"$FAKE_JDK/bin/java"* ]]; then
    emit PASS "java-explicit-fixture" "java --java probed synthetic JDK 17"
else
    emit FAIL "java-explicit-fixture" "exit=$RUN_RC output=$(head -n 2 <<<"$RUN_OUT" | tr '\n' ' ' | cut -c1-250)"
fi

run_cli "$BIN" "$ISO_RO" "$CWD" "$DATA_RO" process-test --java "$FAKE_JDK/bin/java"
if [[ "$RUN_RC" -eq 0 && "$RUN_OUT" == *"Java process exited with code 0"* ]]; then
    emit PASS "java-process-test-fixture" "process-test launched synthetic JDK 17"
else
    emit FAIL "java-process-test-fixture" "exit=$RUN_RC output=$(tail -n 2 <<<"$RUN_OUT" | tr '\n' ' ' | cut -c1-250)"
fi

run_cli "$BIN" "$ISO_RO" "$CWD" "$DATA_RO" config
if [[ "$RUN_RC" -eq 0 ]] \
    && [[ "$RUN_OUT" == *"offline_mode = false"* ]] \
    && [[ "$RUN_OUT" == *'ui_theme = "dark"'* ]] \
    && [[ "$RUN_OUT" == *"$DATA_RO/java/17/bin/java"* ]]; then
    emit PASS "config-fixture" "effective config shows fixture values"
else
    emit FAIL "config-fixture" "exit=$RUN_RC output=$(head -n 5 <<<"$RUN_OUT" | tr '\n' ' ' | cut -c1-300)"
fi

# Branding and packaged assets.
if [[ -f "$ASSETS_DIR/applications/com.sigilnest.launcher.desktop" ]] \
    && [[ -f "$ASSETS_DIR/metainfo/com.sigilnest.launcher.metainfo.xml" ]] \
    && [[ -f "$ASSETS_DIR/icons/hicolor/scalable/apps/com.sigilnest.launcher.svg" ]] \
    && compgen -G "$ASSETS_DIR/icons/hicolor/*/apps/com.sigilnest.launcher.png" >/dev/null \
    && [[ -f "$ASSETS_DIR/doc/sigilnest/LICENSE" ]] \
    && [[ -f "$ASSETS_DIR/doc/sigilnest/THIRD-PARTY.md" ]]; then
    emit PASS "branding-assets" "desktop, metainfo, SVG/PNG icons and docs present under $ASSETS_DIR"
else
    emit FAIL "branding-assets" "missing branding asset under $ASSETS_DIR"
fi
desktop_file="$ASSETS_DIR/applications/com.sigilnest.launcher.desktop"
if [[ -f "$desktop_file" ]] \
    && grep -qx 'Name=SigilNest' "$desktop_file" \
    && grep -qx 'Icon=com.sigilnest.launcher' "$desktop_file" \
    && { [[ -z "$EXPECT_EXEC" ]] || grep -qx "$EXPECT_EXEC" "$desktop_file"; }; then
    emit PASS "desktop-identity" "Name/Icon/Exec preserved"
else
    emit FAIL "desktop-identity" "desktop entry identity mismatch"
fi
if command -v desktop-file-validate >/dev/null 2>&1; then
    if desktop-file-validate "$desktop_file" >"$CHECKS/desktop-validate.log" 2>&1; then
        emit PASS "desktop-file-validate" "desktop entry validates"
    else
        emit FAIL "desktop-file-validate" "$(head -n 2 "$CHECKS/desktop-validate.log" | tr '\n' ' ' | cut -c1-250)"
    fi
else
    emit SKIP "desktop-file-validate" "desktop-file-validate not installed in this environment"
fi
if command -v appstreamcli >/dev/null 2>&1; then
    if appstreamcli validate --no-net "$ASSETS_DIR/metainfo/com.sigilnest.launcher.metainfo.xml" >"$CHECKS/appstream-validate.log" 2>&1; then
        emit PASS "appstreamcli-validate" "AppStream metainfo validates"
    else
        emit FAIL "appstreamcli-validate" "$(head -n 2 "$CHECKS/appstream-validate.log" | tr '\n' ' ' | cut -c1-250)"
    fi
else
    emit SKIP "appstreamcli-validate" "appstreamcli not installed in this environment"
fi

# The fixture tree must be untouched by all read-only commands.
snapshot_tree "$DATA_RO" "$CHECKS/data-ro-after.sha256"
assert_unchanged "readonly-user-data-sha256" "$CHECKS/data-ro-before.sha256" "$CHECKS/data-ro-after.sha256"

if iso_dirs_empty "$ISO_RO"; then
    emit PASS "isolated-home-clean" "no writes to isolated HOME/XDG with --data-dir"
else
    emit FAIL "isolated-home-clean" "files were written to isolated HOME/XDG despite --data-dir"
fi

# ---------------------------------------------------------------------------
# 2. Mutating operations: expected changes, persistence, credential policy
# ---------------------------------------------------------------------------
ISO_MUT="$CHECKS/iso-mut"
new_iso "$ISO_MUT"
snapshot_tree "$DATA_MUT" "$CHECKS/data-mut-before.sha256"

# config init writes defaults
run_cli "$BIN" "$ISO_MUT" "$CWD" "$DATA_MUT" config init
snapshot_tree "$DATA_MUT" "$CHECKS/data-mut-step.sha256"
if [[ "$RUN_RC" -eq 0 ]]; then
    assert_changed_exact "config-init-changes" "$CHECKS/data-mut-before.sha256" "$CHECKS/data-mut-step.sha256" "./config.toml"
else
    emit FAIL "config-init" "exit=$RUN_RC output=$(head -n 2 <<<"$RUN_OUT" | tr '\n' ' ' | cut -c1-200)"
fi
cp "$CHECKS/data-mut-step.sha256" "$CHECKS/data-mut-prev.sha256"

# offline mode persistence and login refusal
run_cli "$BIN" "$ISO_MUT" "$CWD" "$DATA_MUT" config set offline_mode true
snapshot_tree "$DATA_MUT" "$CHECKS/data-mut-step.sha256"
if [[ "$RUN_RC" -eq 0 ]] && grep -q '^offline_mode = true$' "$DATA_MUT/config.toml"; then
    assert_changed_exact "offline-mode-set-true-changes" "$CHECKS/data-mut-prev.sha256" "$CHECKS/data-mut-step.sha256" "./config.toml"
else
    emit FAIL "offline-mode-set-true" "exit=$RUN_RC config=$(grep -m1 offline_mode "$DATA_MUT/config.toml" || true)"
fi
cp "$CHECKS/data-mut-step.sha256" "$CHECKS/data-mut-prev.sha256"

run_cli "$BIN" "$ISO_MUT" "$CWD" "$DATA_MUT" config
if [[ "$RUN_RC" -eq 0 && "$RUN_OUT" == *"offline_mode = true"* ]]; then
    emit PASS "offline-mode-persist" "offline_mode=true persisted across invocations"
else
    emit FAIL "offline-mode-persist" "exit=$RUN_RC output=$(grep -m1 offline_mode <<<"$RUN_OUT" || true)"
fi

run_cli "$BIN" "$ISO_MUT" "$CWD" "$DATA_MUT" login
if [[ "$RUN_RC" -ne 0 && "$RUN_OUT" == *"offline mode is enabled"* ]]; then
    emit PASS "offline-mode-login-refused" "login refused while offline_mode=true"
else
    emit FAIL "offline-mode-login-refused" "exit=$RUN_RC output=$(head -n 2 <<<"$RUN_OUT" | tr '\n' ' ' | cut -c1-250)"
fi

run_cli "$BIN" "$ISO_MUT" "$CWD" "$DATA_MUT" config set offline_mode false
snapshot_tree "$DATA_MUT" "$CHECKS/data-mut-step.sha256"
if [[ "$RUN_RC" -eq 0 ]] && grep -q '^offline_mode = false$' "$DATA_MUT/config.toml"; then
    assert_changed_exact "offline-mode-set-false-changes" "$CHECKS/data-mut-prev.sha256" "$CHECKS/data-mut-step.sha256" "./config.toml"
else
    emit FAIL "offline-mode-set-false" "exit=$RUN_RC config=$(grep -m1 offline_mode "$DATA_MUT/config.toml" || true)"
fi
cp "$CHECKS/data-mut-step.sha256" "$CHECKS/data-mut-prev.sha256"

# offline account creation and persistence
run_cli "$BIN" "$ISO_MUT" "$CWD" "$DATA_MUT" accounts add-offline FreshTester
snapshot_tree "$DATA_MUT" "$CHECKS/data-mut-step.sha256"
if [[ "$RUN_RC" -eq 0 ]] && grep -q 'FreshTester' "$DATA_MUT/accounts.json"; then
    assert_changed_exact "offline-account-add-changes" "$CHECKS/data-mut-prev.sha256" "$CHECKS/data-mut-step.sha256" "./accounts.json"
else
    emit FAIL "offline-account-add" "exit=$RUN_RC output=$(head -n 2 <<<"$RUN_OUT" | tr '\n' ' ' | cut -c1-250)"
fi
cp "$CHECKS/data-mut-step.sha256" "$CHECKS/data-mut-prev.sha256"

mode="$(stat -c '%a' "$DATA_MUT/accounts.json" 2>/dev/null || echo unknown)"
if [[ "$mode" == "600" ]]; then
    emit PASS "accounts-file-private" "accounts.json mode 600"
else
    emit FAIL "accounts-file-private" "accounts.json mode $mode, expected 600"
fi
if grep -Eiq '(access_token|refresh_token|client_secret|"password"|"token")' "$DATA_MUT/accounts.json"; then
    emit FAIL "accounts-file-no-tokens" "credential-like fields found in accounts.json"
else
    emit PASS "accounts-file-no-tokens" "accounts.json has no token/credential fields"
fi

run_cli "$BIN" "$ISO_MUT" "$CWD" "$DATA_MUT" accounts list
if [[ "$RUN_RC" -eq 0 && "$RUN_OUT" == *"FreshTester"* && "$RUN_OUT" == *"SyntheticAlex"* ]]; then
    emit PASS "offline-account-persist" "added offline account persisted across runs"
else
    emit FAIL "offline-account-persist" "exit=$RUN_RC output=$(head -n 3 <<<"$RUN_OUT" | tr '\n' ' ' | cut -c1-250)"
fi

# select synthetic Microsoft metadata account; no token material
run_cli "$BIN" "$ISO_MUT" "$CWD" "$DATA_MUT" accounts select SyntheticMicrosoft
snapshot_tree "$DATA_MUT" "$CHECKS/data-mut-step.sha256"
if [[ "$RUN_RC" -eq 0 ]] && grep -q 'SyntheticMicrosoft' "$DATA_MUT/accounts.json"; then
    assert_changed_exact "microsoft-select-changes" "$CHECKS/data-mut-prev.sha256" "$CHECKS/data-mut-step.sha256" "./accounts.json"
else
    emit FAIL "microsoft-select" "exit=$RUN_RC output=$(head -n 2 <<<"$RUN_OUT" | tr '\n' ' ' | cut -c1-250)"
fi
cp "$CHECKS/data-mut-step.sha256" "$CHECKS/data-mut-prev.sha256"

run_cli "$BIN" "$ISO_MUT" "$CWD" "$DATA_MUT" accounts status
if [[ "$RUN_RC" -eq 0 ]] \
    && [[ "$RUN_OUT" == *"Active account: SyntheticMicrosoft (0123456789abcdef0123456789abcdef)"* ]] \
    && [[ "$RUN_OUT" == *"Account type: microsoft"* ]] \
    && [[ "$RUN_OUT" == *"Microsoft application ID: $CLIENT_ID"* ]] \
    && [[ "$RUN_OUT" == *"Microsoft application ID source: bundled"* ]]; then
    emit PASS "microsoft-account-active" "synthetic Microsoft account selectable and active"
else
    emit FAIL "microsoft-account-active" "exit=$RUN_RC output=$(head -n 6 <<<"$RUN_OUT" | tr '\n' ' ' | cut -c1-350)"
fi
if has_token_material "$RUN_OUT"; then
    emit FAIL "microsoft-status-token-safety" "token-like output detected"
else
    emit PASS "microsoft-status-token-safety" "no token-like output"
fi

# remove the temporary offline account
run_cli "$BIN" "$ISO_MUT" "$CWD" "$DATA_MUT" accounts remove FreshTester
snapshot_tree "$DATA_MUT" "$CHECKS/data-mut-step.sha256"
if [[ "$RUN_RC" -eq 0 ]] && ! grep -q 'FreshTester' "$DATA_MUT/accounts.json"; then
    assert_changed_exact "offline-account-remove-changes" "$CHECKS/data-mut-prev.sha256" "$CHECKS/data-mut-step.sha256" "./accounts.json"
else
    emit FAIL "offline-account-remove" "exit=$RUN_RC output=$(head -n 2 <<<"$RUN_OUT" | tr '\n' ' ' | cut -c1-250)"
fi
cp "$CHECKS/data-mut-step.sha256" "$CHECKS/data-mut-prev.sha256"

# Java override selection and clearing
run_cli "$BIN" "$ISO_MUT" "$CWD" "$DATA_MUT" java set "$FAKE_JDK/bin/java"
snapshot_tree "$DATA_MUT" "$CHECKS/data-mut-step.sha256"
if [[ "$RUN_RC" -eq 0 ]] && grep -qF "java_path = \"$FAKE_JDK/bin/java\"" "$DATA_MUT/config.toml"; then
    assert_changed_exact "java-set-changes" "$CHECKS/data-mut-prev.sha256" "$CHECKS/data-mut-step.sha256" "./config.toml"
else
    emit FAIL "java-set" "exit=$RUN_RC output=$(head -n 2 <<<"$RUN_OUT" | tr '\n' ' ' | cut -c1-250)"
fi
cp "$CHECKS/data-mut-step.sha256" "$CHECKS/data-mut-prev.sha256"

run_cli "$BIN" "$ISO_MUT" "$CWD" "$DATA_MUT" process-test
if [[ "$RUN_RC" -eq 0 && "$RUN_OUT" == *"$FAKE_JDK/bin/java"* && "$RUN_OUT" == *"Java process exited with code 0"* ]]; then
    emit PASS "java-global-selection" "process-test used selected synthetic JDK 17"
else
    emit FAIL "java-global-selection" "exit=$RUN_RC output=$(tail -n 2 <<<"$RUN_OUT" | tr '\n' ' ' | cut -c1-250)"
fi

run_cli "$BIN" "$ISO_MUT" "$CWD" "$DATA_MUT" java auto
snapshot_tree "$DATA_MUT" "$CHECKS/data-mut-step.sha256"
if [[ "$RUN_RC" -eq 0 ]] && grep -q '^java_path = ""$' "$DATA_MUT/config.toml"; then
    assert_changed_exact "java-auto-changes" "$CHECKS/data-mut-prev.sha256" "$CHECKS/data-mut-step.sha256" "./config.toml"
else
    emit FAIL "java-auto" "exit=$RUN_RC config=$(grep -m1 java_path "$DATA_MUT/config.toml" || true)"
fi
cp "$CHECKS/data-mut-step.sha256" "$CHECKS/data-mut-prev.sha256"

# Instance settings update
run_cli "$BIN" "$ISO_MUT" "$CWD" "$DATA_MUT" instance settings SyntheticVanilla --width 1280 --height 720 --jvm-arg -Xmx2G
snapshot_tree "$DATA_MUT" "$CHECKS/data-mut-step.sha256"
if [[ "$RUN_RC" -eq 0 ]] \
    && grep -qE '"window_width"[[:space:]]*:[[:space:]]*1280' "$DATA_MUT/instances/SyntheticVanilla/instance.json" \
    && grep -qE '"window_height"[[:space:]]*:[[:space:]]*720' "$DATA_MUT/instances/SyntheticVanilla/instance.json" \
    && grep -q -- '-Xmx2G' "$DATA_MUT/instances/SyntheticVanilla/instance.json"; then
    assert_changed_exact "instance-settings-changes" "$CHECKS/data-mut-prev.sha256" "$CHECKS/data-mut-step.sha256" "./instances/SyntheticVanilla/instance.json"
else
    emit FAIL "instance-settings-update" "exit=$RUN_RC output=$(head -n 4 <<<"$RUN_OUT" | tr '\n' ' ' | cut -c1-300)"
fi
cp "$CHECKS/data-mut-step.sha256" "$CHECKS/data-mut-prev.sha256"

# Instance copy preserves all instance files, delete removes only the copy.
run_cli "$BIN" "$ISO_MUT" "$CWD" "$DATA_MUT" instance settings SyntheticFabric
snapshot_tree "$DATA_MUT" "$CHECKS/data-mut-step.sha256"
if [[ "$RUN_RC" -eq 0 && "$RUN_OUT" == *"Window: 854x480"* && "$RUN_OUT" == *"JVM args: -Xmx1G"* && "$RUN_OUT" == *"java/17/bin/java"* ]]; then
    assert_changed_exact "instance-settings-fixture-changes" "$CHECKS/data-mut-prev.sha256" "$CHECKS/data-mut-step.sha256" "./instances/SyntheticFabric/instance.json"
else
    emit FAIL "instance-settings-fixture" "exit=$RUN_RC output=$(head -n 4 <<<"$RUN_OUT" | tr '\n' ' ' | cut -c1-300)"
fi
cp "$CHECKS/data-mut-step.sha256" "$CHECKS/data-mut-prev.sha256"

run_cli "$BIN" "$ISO_MUT" "$CWD" "$DATA_MUT" instance copy SyntheticVanilla SyntheticCopy
snapshot_tree "$DATA_MUT" "$CHECKS/data-mut-copy.sha256"
if [[ "$RUN_RC" -eq 0 ]] \
    && cmp -s "$DATA_MUT/instances/SyntheticVanilla/minecraft/saves/Synthetic Vanilla World/level.dat" \
              "$DATA_MUT/instances/SyntheticCopy/minecraft/saves/Synthetic Vanilla World/level.dat"; then
    copy_changes="$(changed_paths "$CHECKS/data-mut-prev.sha256" "$CHECKS/data-mut-copy.sha256" | grep -v '^./instances/SyntheticCopy/' || true)"
    if [[ -z "$copy_changes" ]]; then
        emit PASS "instance-copy-preserve" "copy created under instances/SyntheticCopy without changing other files"
    else
        emit FAIL "instance-copy-preserve" "unexpected changes outside copy: $(tr '\n' ' ' <<<"$copy_changes")"
    fi
else
    emit FAIL "instance-copy" "exit=$RUN_RC output=$(head -n 2 <<<"$RUN_OUT" | tr '\n' ' ' | cut -c1-250)"
fi

run_cli "$BIN" "$ISO_MUT" "$CWD" "$DATA_MUT" instance delete SyntheticCopy --yes
snapshot_tree "$DATA_MUT" "$CHECKS/data-mut-step.sha256"
if [[ "$RUN_RC" -eq 0 && ! -d "$DATA_MUT/instances/SyntheticCopy" ]]; then
    assert_unchanged "instance-delete-restores" "$CHECKS/data-mut-prev.sha256" "$CHECKS/data-mut-step.sha256"
else
    emit FAIL "instance-delete" "exit=$RUN_RC output=$(head -n 2 <<<"$RUN_OUT" | tr '\n' ' ' | cut -c1-250)"
fi
cp "$CHECKS/data-mut-step.sha256" "$CHECKS/data-mut-prev.sha256"

# No credential/token files anywhere in the mutated data tree.
if grep -rIlE "$TOKEN_RE" "$DATA_MUT" >/dev/null 2>&1; then
    emit FAIL "data-tree-no-token-files" "token-like content found in mutated data tree"
else
    emit PASS "data-tree-no-token-files" "no token-like content in mutated data tree"
fi

# ---------------------------------------------------------------------------
# 3. Keyring unavailable (dead session bus), no token leakage
# ---------------------------------------------------------------------------
snapshot_tree "$DATA_MUT" "$CHECKS/data-mut-before-keyring.sha256"
EXTRA_ENV=("DBUS_SESSION_BUS_ADDRESS=unix:path=$CHECKS/nonexistent-session-bus")

run_cli "$BIN" "$ISO_MUT" "$CWD" "$DATA_MUT" accounts status
if [[ "$RUN_RC" -eq 0 && "$RUN_OUT" == *"Accounts:"* && "$RUN_OUT" == *"$CLIENT_ID"* ]]; then
    emit PASS "keyring-unavailable-status" "accounts status works without a session bus"
else
    emit FAIL "keyring-unavailable-status" "exit=$RUN_RC output=$(head -n 3 <<<"$RUN_OUT" | tr '\n' ' ' | cut -c1-250)"
fi
if has_token_material "$RUN_OUT"; then
    emit FAIL "keyring-unavailable-status-tokens" "token-like output detected"
else
    emit PASS "keyring-unavailable-status-tokens" "no token-like output"
fi

run_cli "$BIN" "$ISO_MUT" "$CWD" "$DATA_MUT" accounts refresh SyntheticMicrosoft
if [[ "$RUN_RC" -ne 0 ]] \
    && { [[ "$RUN_OUT" == *"OS keyring operation failed"* ]] || [[ "$RUN_OUT" == *"stored credentials"* ]] || [[ "$RUN_OUT" == *"keyring"* ]]; } \
    && ! has_token_material "$RUN_OUT"; then
    emit PASS "keyring-unavailable-refresh" "refresh reported keyring/credential error without token material"
else
    emit FAIL "keyring-unavailable-refresh" "exit=$RUN_RC output=$(head -n 2 <<<"$RUN_OUT" | tr '\n' ' ' | cut -c1-300)"
fi

RUN_TIMEOUT=15
run_cli "$BIN" "$ISO_MUT" "$CWD" "$DATA_MUT" login
RUN_TIMEOUT=""
if [[ "$RUN_RC" -ne 0 ]] \
    && { [[ "$RUN_OUT" == *"OS keyring operation failed"* ]] || [[ "$RUN_OUT" == *"secure OS keyring is not available"* ]] || [[ "$RUN_OUT" == *"keyring"* ]]; } \
    && [[ "$RUN_OUT" != *"microsoft.com/link"* ]] \
    && ! has_token_material "$RUN_OUT"; then
    emit PASS "keyring-unavailable-login" "login reported keyring unavailable before device-code request"
else
    emit FAIL "keyring-unavailable-login" "exit=$RUN_RC output=$(head -n 2 <<<"$RUN_OUT" | tr '\n' ' ' | cut -c1-300)"
fi
EXTRA_ENV=()

snapshot_tree "$DATA_MUT" "$CHECKS/data-mut-after-keyring.sha256"
assert_unchanged "keyring-failure-no-data-changes" "$CHECKS/data-mut-before-keyring.sha256" "$CHECKS/data-mut-after-keyring.sha256"

# ---------------------------------------------------------------------------
# 4. Missing Java (empty data dir, host JDKs hidden when possible)
# ---------------------------------------------------------------------------
NOJAVA_BIN="${NO_JAVA_BIN:-$BIN}"
run_cli "$NOJAVA_BIN" "$ISO_RO" "$CWD" "$DATA_EMPTY" java
if [[ "$RUN_RC" -ne 0 && "$RUN_OUT" == *"no Java runtime found"* ]]; then
    emit PASS "missing-java-runtime" "java reported missing runtime clearly"
elif [[ "$RUN_OUT" == *"Java "* ]]; then
    emit SKIP "missing-java-runtime" "host Java candidates visible in this environment; invalid-path checks below still run"
else
    emit FAIL "missing-java-runtime" "exit=$RUN_RC output=$(head -n 2 <<<"$RUN_OUT" | tr '\n' ' ' | cut -c1-250)"
fi

run_cli "$BIN" "$ISO_RO" "$CWD" "$DATA_RO" java --java "$CHECKS/no-such-java/bin/java"
if [[ "$RUN_RC" -ne 0 && "$RUN_OUT" == *"cannot resolve Java path"* ]]; then
    emit PASS "java-invalid-path" "invalid --java path rejected clearly"
else
    emit FAIL "java-invalid-path" "exit=$RUN_RC output=$(head -n 2 <<<"$RUN_OUT" | tr '\n' ' ' | cut -c1-250)"
fi

run_cli "$BIN" "$ISO_RO" "$CWD" "$DATA_RO" instance settings SyntheticVanilla --java "$CHECKS/no-such-java/bin/java"
if [[ "$RUN_RC" -ne 0 && "$RUN_OUT" == *"cannot resolve Java path"* ]]; then
    emit PASS "instance-invalid-java" "invalid instance Java path rejected clearly"
else
    emit FAIL "instance-invalid-java" "exit=$RUN_RC output=$(head -n 2 <<<"$RUN_OUT" | tr '\n' ' ' | cut -c1-250)"
fi

# ---------------------------------------------------------------------------
# 5. Unicode, spaces, long paths, long instance names
# ---------------------------------------------------------------------------
WEIRD_BASE="$CHECKS/Ünicode Dir 测试"
WEIRD_DATA="$WEIRD_BASE/sigilnest data"
mkdir -p "$WEIRD_BASE"
if bash "$FIXTURES_SCRIPT" --data-out "$WEIRD_DATA" --arch "$EXPECTED_ARCH" >"$CHECKS/fixture-weird.log" 2>&1; then
    run_cli "$BIN" "$ISO_RO" "$CWD" "$WEIRD_DATA" accounts status
    if [[ "$RUN_RC" -eq 0 && "$RUN_OUT" == *"Accounts: 2"* && "$RUN_OUT" == *"$CLIENT_ID"* ]]; then
        emit PASS "unicode-space-data-path" "CLI works with Unicode and spaces in --data-dir"
    else
        emit FAIL "unicode-space-data-path" "exit=$RUN_RC output=$(head -n 3 <<<"$RUN_OUT" | tr '\n' ' ' | cut -c1-250)"
    fi
else
    emit FAIL "unicode-space-data-path" "fixture generation failed for Unicode/space path"
fi

long_component="$(printf 'l%.0s' {1..80})"
LONG_BASE="$CHECKS/long/$long_component"
LONG_DATA="$LONG_BASE/$long_component/data"
mkdir -p "$LONG_BASE"
run_cli "$BIN" "$ISO_RO" "$CWD" "$LONG_DATA" config init
if [[ "$RUN_RC" -eq 0 && -f "$LONG_DATA/config.toml" ]]; then
    run_cli "$BIN" "$ISO_RO" "$CWD" "$LONG_DATA" accounts add-offline LongPathUser
    if [[ "$RUN_RC" -eq 0 ]] && grep -q 'LongPathUser' "$LONG_DATA/accounts.json"; then
        emit PASS "long-path" "config init and offline account creation work under a long path"
    else
        emit FAIL "long-path" "add-offline failed under long path: exit=$RUN_RC"
    fi
else
    emit FAIL "long-path" "config init failed under long path: exit=$RUN_RC output=$(head -n 2 <<<"$RUN_OUT" | tr '\n' ' ' | cut -c1-200)"
fi

long_instance="Long$(printf 'N%.0s' {1..56})"
run_cli "$BIN" "$ISO_MUT" "$CWD" "$DATA_MUT" instance copy SyntheticVanilla "$long_instance"
if [[ "$RUN_RC" -eq 0 && -f "$DATA_MUT/instances/$long_instance/instance.json" ]]; then
    emit PASS "long-instance-name" "instance copy works for 60-character instance name"
    run_cli "$BIN" "$ISO_MUT" "$CWD" "$DATA_MUT" instance delete "$long_instance" --yes >/dev/null 2>&1 || true
else
    emit FAIL "long-instance-name" "exit=$RUN_RC output=$(head -n 2 <<<"$RUN_OUT" | tr '\n' ' ' | cut -c1-250)"
fi

# Relocated executable (skip when copying the entrypoint alone is invalid).
if [[ "$SKIP_RELOCATED_BIN" == "1" ]]; then
    emit SKIP "relocated-binary" "entrypoint requires its surrounding tree; full-tree relocation checked by format runner"
else
    RELOC_DIR="$CHECKS/Relocated Bin 测试/$long_component"
    mkdir -p "$RELOC_DIR"
    cp "$BIN" "$RELOC_DIR/sigilnest"
    chmod 0755 "$RELOC_DIR/sigilnest"
    run_cli "$RELOC_DIR/sigilnest" "$ISO_RO" "$CWD" "$DATA_RO" version
    if [[ "$RUN_RC" -eq 0 && "$RUN_OUT" == *"SigilNest"* ]]; then
        run_cli "$RELOC_DIR/sigilnest" "$ISO_RO" "$CWD" "$DATA_RO" accounts status
        if [[ "$RUN_RC" -eq 0 && "$RUN_OUT" == *"$CLIENT_ID"* ]]; then
            emit PASS "relocated-binary" "relocated binary runs from Unicode/spaced/long path"
        else
            emit FAIL "relocated-binary" "relocated accounts status failed: exit=$RUN_RC"
        fi
    else
        emit FAIL "relocated-binary" "relocated version failed: exit=$RUN_RC output=$(head -n 1 <<<"$RUN_OUT")"
    fi
fi

# ---------------------------------------------------------------------------
# 6. Concurrent application startup (read-only)
# ---------------------------------------------------------------------------
snapshot_tree "$DATA_MUT" "$CHECKS/concurrent-before.sha256"
bg_pids=()
bg_run() {
    local tag="$1"
    shift
    (
        run_cli "$BIN" "$ISO_MUT" "$CWD" "$DATA_MUT" "$@"
        printf '%s\n' "$RUN_RC" > "$CHECKS/bg-$tag.rc"
        printf '%s\n' "$RUN_OUT" > "$CHECKS/bg-$tag.out"
    ) &
    bg_pids+=("$!")
}
bg_run version version
bg_run instances instances
bg_run accounts accounts status
bg_run config config
bg_run java java
bg_fail=0
for pid in "${bg_pids[@]}"; do
    wait "$pid" || true
done
for tag in version instances accounts config java; do
    rc="$(cat "$CHECKS/bg-$tag.rc" 2>/dev/null || echo 1)"
    if [[ "$rc" -ne 0 ]]; then
        bg_fail=1
    fi
done
if [[ "$bg_fail" -eq 0 ]]; then
    emit PASS "concurrent-startup" "5 concurrent CLI startups against one data dir all exited 0"
else
    emit FAIL "concurrent-startup" "at least one concurrent CLI process exited non-zero"
fi
if grep -q "$CLIENT_ID" "$CHECKS/bg-accounts.out" 2>/dev/null \
    && grep -q 'SyntheticFabric' "$CHECKS/bg-instances.out" 2>/dev/null \
    && grep -q 'java/17/bin/java \[managed\]' "$CHECKS/bg-java.out" 2>/dev/null; then
    emit PASS "concurrent-startup-output" "concurrent outputs intact"
else
    emit FAIL "concurrent-startup-output" "one or more concurrent outputs missing expected content"
fi
snapshot_tree "$DATA_MUT" "$CHECKS/concurrent-after.sha256"
assert_unchanged "concurrent-startup-no-data-changes" "$CHECKS/concurrent-before.sha256" "$CHECKS/concurrent-after.sha256"

# ---------------------------------------------------------------------------
# 7. Concurrent instance operations on distinct instances
# ---------------------------------------------------------------------------
snapshot_tree "$DATA_MUT" "$CHECKS/conc-inst-before.sha256"
inst_pids=()
inst_run() {
    local tag="$1"
    shift
    (
        run_cli "$BIN" "$ISO_MUT" "$CWD" "$DATA_MUT" "$@"
        printf '%s\n' "$RUN_RC" > "$CHECKS/inst-$tag.rc"
        printf '%s\n' "$RUN_OUT" > "$CHECKS/inst-$tag.out"
    ) &
    inst_pids+=("$!")
}
inst_run copy_a instance copy SyntheticVanilla ConcCopyA
inst_run copy_b instance copy SyntheticFabric ConcCopyB
inst_run settings_q instance settings SyntheticQuilt --width 1024 --height 768
inst_run settings_f instance settings SyntheticForge --icon modded
inst_fail=0
for pid in "${inst_pids[@]}"; do
    wait "$pid" || true
done
for tag in copy_a copy_b settings_q settings_f; do
    rc="$(cat "$CHECKS/inst-$tag.rc" 2>/dev/null || echo 1)"
    if [[ "$rc" -ne 0 ]]; then
        inst_fail=1
    fi
done
if [[ "$inst_fail" -eq 0 ]] \
    && [[ -f "$DATA_MUT/instances/ConcCopyA/instance.json" ]] \
    && [[ -f "$DATA_MUT/instances/ConcCopyB/instance.json" ]] \
    && grep -qE '"window_width"[[:space:]]*:[[:space:]]*1024' "$DATA_MUT/instances/SyntheticQuilt/instance.json" \
    && grep -qE '"icon"[[:space:]]*:[[:space:]]*"modded"' "$DATA_MUT/instances/SyntheticForge/instance.json"; then
    emit PASS "concurrent-instance-operations" "parallel copy/settings operations on distinct instances succeeded"
else
    emit FAIL "concurrent-instance-operations" "rc files: copy_a=$(cat "$CHECKS/inst-copy_a.rc" 2>/dev/null) copy_b=$(cat "$CHECKS/inst-copy_b.rc" 2>/dev/null) settings_q=$(cat "$CHECKS/inst-settings_q.rc" 2>/dev/null) settings_f=$(cat "$CHECKS/inst-settings_f.rc" 2>/dev/null)"
fi
# Copies must not have altered source instance data.
if cmp -s "$DATA_MUT/instances/SyntheticVanilla/minecraft/saves/Synthetic Vanilla World/level.dat" \
          "$DATA_MUT/instances/ConcCopyA/minecraft/saves/Synthetic Vanilla World/level.dat" \
    && cmp -s "$DATA_MUT/instances/SyntheticFabric/minecraft/mods/synthetic-fabric-mod-1.0.jar" \
              "$DATA_MUT/instances/ConcCopyB/minecraft/mods/synthetic-fabric-mod-1.0.jar"; then
    emit PASS "concurrent-instance-copy-integrity" "copied instance data matches sources"
else
    emit FAIL "concurrent-instance-copy-integrity" "copied instance data differs from source"
fi
run_cli "$BIN" "$ISO_MUT" "$CWD" "$DATA_MUT" instance delete ConcCopyA --yes >/dev/null 2>&1 || true
run_cli "$BIN" "$ISO_MUT" "$CWD" "$DATA_MUT" instance delete ConcCopyB --yes >/dev/null 2>&1 || true

# ---------------------------------------------------------------------------
# 8. Legacy Glyph default-path migration (isolated XDG tree)
# ---------------------------------------------------------------------------
MIG="$CHECKS/migration"
mkdir -p "$MIG/home" "$MIG/xdg-data" "$MIG/xdg-config" "$MIG/xdg-cache" "$MIG/xdg-state" "$MIG/xdg-runtime" "$MIG/tmp"
chmod 0700 "$MIG/xdg-runtime"
LEGACY_DIR="$MIG/xdg-data/glyph"
NEW_DIR="$MIG/xdg-data/sigilnest"
if bash "$FIXTURES_SCRIPT" --legacy-out "$LEGACY_DIR" --arch "$EXPECTED_ARCH" >"$CHECKS/fixture-legacy.log" 2>&1; then
    emit PASS "legacy-fixture-generate" "legacy Glyph fixture generated at default legacy path"
else
    emit FAIL "legacy-fixture-generate" "$(tail -n 2 "$CHECKS/fixture-legacy.log" | tr '\n' ' ' | cut -c1-250)"
fi
snapshot_tree "$LEGACY_DIR" "$CHECKS/legacy-before.sha256"

run_cli "$BIN" "$MIG" "$CWD" "" accounts status
if [[ "$RUN_RC" -eq 0 ]] \
    && [[ -d "$NEW_DIR" ]] \
    && [[ ! -e "$LEGACY_DIR" ]] \
    && [[ ! -e "$NEW_DIR/.sigilnest-migration.json" ]] \
    && [[ "$RUN_OUT" == *"Accounts: 2"* ]] \
    && [[ "$RUN_OUT" == *"$CLIENT_ID"* ]]; then
    emit PASS "legacy-migration-move" "legacy glyph dir migrated to sigilnest, marker applied and removed"
else
    emit FAIL "legacy-migration-move" "exit=$RUN_RC new=$([[ -d "$NEW_DIR" ]] && echo yes || echo no) legacy=$([[ -e "$LEGACY_DIR" ]] && echo present || echo gone) marker=$([[ -e "$NEW_DIR/.sigilnest-migration.json" ]] && echo present || echo gone) output=$(head -n 3 <<<"$RUN_OUT" | tr '\n' ' ' | cut -c1-250)"
fi

# Path references rewritten to the migrated directory.
if grep -qF "java_path = \"$NEW_DIR/java/17/bin/java\"" "$NEW_DIR/config.toml" 2>/dev/null \
    && grep -qF "\"java_path\":\"$NEW_DIR/java/17/bin/java\"" "$NEW_DIR/instances/SyntheticLegacy/instance.json" 2>/dev/null \
    && grep -q '^Name=SigilNest - SyntheticLegacy$' "$NEW_DIR/shortcuts/SyntheticLegacy.desktop" 2>/dev/null \
    && grep -qF "Exec=$NEW_DIR/java/17/bin/java" "$NEW_DIR/shortcuts/SyntheticLegacy.desktop" 2>/dev/null; then
    emit PASS "legacy-migration-path-rewrite" "config, instance and shortcut java paths rewritten to sigilnest"
else
    emit FAIL "legacy-migration-path-rewrite" "config=$(grep -m1 java_path "$NEW_DIR/config.toml" 2>/dev/null || echo missing) instance=$(grep -o '"java_path":"[^"]*"' "$NEW_DIR/instances/SyntheticLegacy/instance.json" 2>/dev/null || echo missing) shortcut=$(grep -m1 '^Exec=' "$NEW_DIR/shortcuts/SyntheticLegacy.desktop" 2>/dev/null || echo missing)"
fi

# All non-rewritten user data must be byte-identical after migration.
snapshot_tree "$NEW_DIR" "$CHECKS/legacy-after.sha256"
mig_changes="$(changed_paths "$CHECKS/legacy-before.sha256" "$CHECKS/legacy-after.sha256")"
mig_unexpected="$(printf '%s\n' "$mig_changes" | grep -v -E '^\./(config\.toml|instances/SyntheticLegacy/instance\.json|shortcuts/SyntheticLegacy\.desktop)$' || true)"
if [[ -z "$mig_unexpected" ]] \
    && printf '%s\n' "$mig_changes" | grep -qx './config.toml' \
    && printf '%s\n' "$mig_changes" | grep -qx './instances/SyntheticLegacy/instance.json' \
    && printf '%s\n' "$mig_changes" | grep -qx './shortcuts/SyntheticLegacy.desktop'; then
    emit PASS "legacy-migration-user-data-sha256" "worlds/mods/saves/accounts/java markers preserved; only path files changed"
else
    emit FAIL "legacy-migration-user-data-sha256" "changed=[$(tr '\n' ' ' <<<"$mig_changes")] unexpected=[$(tr '\n' ' ' <<<"$mig_unexpected")]"
fi

# Migrated legacy accounts and legacy Java marker are usable.
run_cli "$BIN" "$MIG" "$CWD" "" accounts list
if [[ "$RUN_RC" -eq 0 && "$RUN_OUT" == *"LegacyMicrosoft"* && "$RUN_OUT" == *"SyntheticLegacy"* ]]; then
    emit PASS "legacy-accounts-readable" "schema 1 legacy accounts readable after migration"
else
    emit FAIL "legacy-accounts-readable" "exit=$RUN_RC output=$(head -n 4 <<<"$RUN_OUT" | tr '\n' ' ' | cut -c1-300)"
fi
run_cli "$BIN" "$MIG" "$CWD" "" java
if [[ "$RUN_RC" -eq 0 ]] \
    && grep -q "java/17/bin/java \[managed\]" <<< "$RUN_OUT" \
    && ! grep -q '/glyph/' <<< "$RUN_OUT"; then
    emit PASS "legacy-java-marker" "legacy .glyph-java.json runtime discovered after migration"
else
    emit FAIL "legacy-java-marker" "exit=$RUN_RC output=$(head -n 4 <<<"$RUN_OUT" | tr '\n' ' ' | cut -c1-300)"
fi

# Explicit --data-dir must never trigger default-path migration.
MIG2="$CHECKS/migration-explicit"
mkdir -p "$MIG2/home" "$MIG2/xdg-data" "$MIG2/xdg-config" "$MIG2/xdg-cache" "$MIG2/xdg-state" "$MIG2/xdg-runtime" "$MIG2/tmp" "$MIG2/explicit"
chmod 0700 "$MIG2/xdg-runtime"
bash "$FIXTURES_SCRIPT" --legacy-out "$MIG2/xdg-data/glyph" --arch "$EXPECTED_ARCH" >"$CHECKS/fixture-legacy2.log" 2>&1
run_cli "$BIN" "$MIG2" "$CWD" "$MIG2/explicit" accounts status
if [[ -d "$MIG2/xdg-data/glyph" && ! -e "$MIG2/xdg-data/sigilnest" ]]; then
    emit PASS "migration-not-triggered-by-data-dir" "explicit --data-dir left legacy glyph directory untouched"
else
    emit FAIL "migration-not-triggered-by-data-dir" "explicit --data-dir triggered migration or removed legacy dir"
fi

exit 0
