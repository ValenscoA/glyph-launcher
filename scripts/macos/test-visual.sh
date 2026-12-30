#!/usr/bin/env bash
# SigilNest headless visual QA verification. GPL-3.0-only.
#
# Runs the headless Slint visual harness (software renderer) with
# SIGILNEST_VISUAL_OUT and validates every expected PNG snapshot: file
# exists, non-empty, valid PNG signature/IHDR, and exact expected pixel
# dimensions. Portable: works on Linux and macOS, does not require macOS.
#
# Deterministic capture names are owned by src/gui.rs (capture_visual calls)
# and listed in expected_captures() below; keep both in sync.
#
# Scale factor limitation: i-slint-backend-testing 1.19.1 exposes no
# scale-factor option; TestingWindow renders and sizes at 1.0, so every
# snapshot in this script is a logical-size 1x render. Physical Retina/HiDPI
# and native macOS font/window rendering are verified on physical hardware in
# M4.4.5 and are never claimed here.
#
# Bash macOS /bin/bash 3.2 compatible.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/macos/lib/common.sh
. "$script_dir/lib/common.sh"

usage() {
    cat <<'EOF'
Usage: test-visual.sh --out <dir> [options]

Options:
  --out <dir>        Directory for PNG captures (required; must be outside the
                     repository, e.g. $TMPDIR/sigilnest-visual or CI $RUNNER_TEMP)
  --report <path>    Write the sanitized [PASS]/[FAIL]/[SKIP] report to <path>
                     (default: ${TMPDIR:-/tmp}/sigilnest-macos-visual-report.txt)
  --platform <name>  Optional platform label: macos | linux | auto (default: auto).
                     macOS-mode layouts (main-macos, shortcuts-dialog-macos) are
                     always captured regardless of this label.
  --help             Show this help

Environment:
  SIGILNEST_RUST_TOOLCHAIN  Rust toolchain for cargo (default: 1.101.0). Set to
                            an empty string to run cargo directly. If unset and
                            +1.101.0 is not installed, the script falls back to
                            the default cargo on PATH and records a note.

What it does:
  1. Runs:
     cargo +1.101.0 test --locked --features visual-tests --lib \
       gui::tests::headless_gui_smoke_test -- --exact --nocapture
     with SIGILNEST_VISUAL_OUT=<dir>.
  2. Validates each expected PNG (existence, non-zero size, PNG magic + IHDR
     chunk, exact width x height parsed with POSIX od).
  3. Fails on missing, invalid, wrong-size, or unexpected PNG captures.
  4. Lists captures and writes a sanitized report; non-zero exit on failure.

Examples:
  scripts/macos/test-visual.sh --out /tmp/sigilnest-visual
  scripts/macos/test-visual.sh --out "$RUNNER_TEMP/sigilnest-visual" --report "$RUNNER_TEMP/visual-report.txt"
EOF
}

out_dir=""
report=""
platform="auto"

while [ "$#" -gt 0 ]; do
    case "$1" in
        --out)
            [ "$#" -ge 2 ] || macos_die "--out requires a directory"
            out_dir="$2"
            shift 2
            ;;
        --out=*)
            out_dir="${1#*=}"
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
        --platform)
            [ "$#" -ge 2 ] || macos_die "--platform requires a value"
            platform="$2"
            shift 2
            ;;
        --platform=*)
            platform="${1#*=}"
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

[ -n "$out_dir" ] || macos_die "--out <dir> is required (use --help)"
case "$platform" in
    auto|macos|linux) ;;
    *) macos_die "invalid --platform value '$platform' (expected macos, linux, or auto)" ;;
esac

command -v od >/dev/null 2>&1 || macos_die "od is required to parse PNG dimensions"
command -v cargo >/dev/null 2>&1 || macos_die "cargo is not on PATH"

repo_root="$(macos_repo_root)"
repo_real="$(cd "$repo_root" && pwd -P)"

# Resolve an output path that may not exist yet so a path inside the
# repository is rejected before any directory is created.
resolve_output_path() {
    local target="$1"
    local suffix=""
    local probe="$target"
    local base=""
    case "$target" in
        /*) ;;
        *) target="$PWD/$target" ;;
    esac
    probe="$target"
    while [ ! -d "$probe" ] && [ "$probe" != "/" ] && [ "$probe" != "." ]; do
        suffix="/$(basename "$probe")$suffix"
        probe="$(dirname "$probe")"
    done
    base="$(cd "$probe" 2>/dev/null && pwd -P)" || base="$probe"
    printf '%s%s' "$base" "$suffix"
}

out_abs="$(resolve_output_path "$out_dir")"
case "$out_abs" in
    "$repo_real"|"$repo_real"/*)
        macos_die "output directory must be outside the repository (use a temp directory such as \$TMPDIR)"
        ;;
esac
mkdir -p "$out_dir" || macos_die "could not create output directory"
out_abs="$(cd "$out_dir" && pwd -P)"

if [ -z "$report" ]; then
    report="${TMPDIR:-/tmp}/sigilnest-macos-visual-report.txt"
fi

# Resolve the cargo invocation once.
toolchain_given=0
if [ "${SIGILNEST_RUST_TOOLCHAIN+x}" = "x" ]; then
    toolchain="${SIGILNEST_RUST_TOOLCHAIN}"
    toolchain_given=1
else
    toolchain="1.101.0"
fi
cargo_toolchain_arg=""
if [ -z "$toolchain" ]; then
    toolchain_label="cargo (SIGILNEST_RUST_TOOLCHAIN empty; default toolchain)"
elif cargo "+$toolchain" --version >/dev/null 2>&1; then
    cargo_toolchain_arg="+$toolchain"
    toolchain_label="cargo +$toolchain"
elif [ "$toolchain_given" -eq 1 ]; then
    macos_die "requested Rust toolchain +$toolchain is not installed"
else
    toolchain_label="cargo (toolchain +$toolchain unavailable; using default cargo)"
fi

run_visual_test() {
    if [ -n "$cargo_toolchain_arg" ]; then
        cargo "$cargo_toolchain_arg" test --locked --features visual-tests --lib \
            gui::tests::headless_gui_smoke_test -- --exact --nocapture
    else
        cargo test --locked --features visual-tests --lib \
            gui::tests::headless_gui_smoke_test -- --exact --nocapture
    fi
}

# Deterministic capture manifest: <name> <width> <height>.
# Must match the capture_visual() calls in src/gui.rs tests.
expected_captures() {
    cat <<'EOF'
about-dialog 1000 900
about-dialog-900x620 900 620
accounts-dialog 1000 900
accounts-light-1000x900 1000 900
create-instance-dialog 1000 900
create-instance-dialog-900x620 900 620
create-instance-dialog-light-1000x900 1000 900
delete-instance-dialog-900x620 900 620
duplicate-instance-dialog-900x620 900 620
editor-settings-dark-1000x900 1000 900
editor-version-dark-1000x900 1000 900
export-instance-dialog-900x620 900 620
import-instance-dialog-900x620 900 620
instance-editor 1000 900
instance-editor-900x620 900 620
java-manager 1000 1050
java-manager-900x620 900 620
launch-options-dialog-dark-1000x900 1000 900
launch-options-dialog-dark-900x620 900 620
log-viewer-dark-1000x900 1000 900
log-viewer-dark-900x620 900 620
login-dialog-dark-1000x900 1000 900
login-dialog-dark-900x620 900 620
login-dialog-error-dark-1000x900 1000 900
main-dark-1000x720 1000 720
main-dark-1120x760 1120 760
main-dark-1280x800 1280 800
main-dark-900x620 900 620
main-dark-list-1000x720 1000 720
main-dark-selected-1000x900 1000 900
main-light-1000x720 1000 720
main-light-1000x900 1000 900
main-light-1120x760 1120 760
main-light-1280x800 1280 800
main-light-900x620 900 620
main-loaders-dark-1000x720 1000 720
main-loaders-dark-900x620 900 620
main-loaders-light-1000x720 1000 720
main-macos-1000x720 1000 720
offline-account-dialog 1000 900
offline-account-dialog-900x620 900 620
offline-readiness-dialog-900x620 900 620
settings-advanced-dark-900x620 900 620
settings-dark 1000 900
settings-dark-900x620 900 620
settings-general 1000 900
settings-general-900x620 900 620
settings-light 1000 900
settings-light-900x620 900 620
shortcut-instance-dialog-900x620 900 620
shortcuts-dialog-macos-1000x900 1000 900
shortcuts-dialog-macos-900x620 900 620
EOF
}

work="$(macos_mktemp_dir sigilnest-visual)"
results_file="$work/results.txt"
manifest_file="$work/expected.txt"
test_log="$work/cargo-test.log"
: > "$results_file"
expected_captures > "$manifest_file"

passed=0
failed=0
skipped=0
orig_home="${HOME:-}"

sanitize_text() {
    local text="$1"
    if [ -n "$orig_home" ] && [ "$orig_home" != "/" ]; then
        text="${text//$orig_home/<HOME>}"
    fi
    printf '%s' "$text" | LC_ALL=C tr '\r\n' '  ' | LC_ALL=C tr -cd '\40-\176'
}

add_result() {
    local status="$1"
    local name="$2"
    local detail="${3:-}"
    local clean=""
    local line=""
    clean="$(sanitize_text "$detail")"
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
    local summary="Summary: PASS=$passed FAIL=$failed SKIP=$skipped"
    local parent=""
    {
        printf 'SigilNest headless visual QA report\n'
        printf 'harness: gui::tests::headless_gui_smoke_test (--features visual-tests)\n'
        printf 'renderer: i-slint-backend-testing software renderer at logical 1x\n'
        printf 'toolchain: %s\n' "$(sanitize_text "$toolchain_label")"
        printf 'platform_label: %s\n' "$platform"
        printf 'output_dir: %s\n' "$(sanitize_text "$out_abs")"
        printf 'scale_note: headless snapshots are logical-size 1x renders; no HiDPI/Retina simulation is possible with i-slint-backend-testing 1.19.1. Physical Retina, native macOS fonts, and native window captures are deferred to M4.4.5.\n'
        cat "$results_file"
        printf '%s\n' "$summary"
    } > "$work/report.txt"
    printf '%s\n' "$summary"
    parent="$(dirname "$report")"
    if [ -n "$parent" ] && [ "$parent" != "." ]; then
        mkdir -p "$parent"
    fi
    cp "$work/report.txt" "$report"
    chmod 0644 "$report" 2>/dev/null || true
}

cleanup() {
    local status=$?
    trap - EXIT
    if [ "$status" -ne 0 ] && [ "$failed" -eq 0 ]; then
        failed=$((failed + 1))
        add_result FAIL "visual-qa" "unexpected failure (exit status $status)"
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

# Never let a stale expected capture mask a missing render.
while IFS=' ' read -r name _width _height; do
    [ -n "$name" ] || continue
    rm -f "$out_abs/$name.png"
done < "$manifest_file"

# Parse PNG IHDR width/height (big-endian bytes 16..23) with POSIX od.
png_dimensions() {
    local file="$1"
    local sig=""
    local chunk=""
    local bytes=""
    local b0 b1 b2 b3 b4 b5 b6 b7 rest
    sig="$(od -An -tx1 -N8 "$file" 2>/dev/null | tr -d ' \n')"
    [ "$sig" = "89504e470d0a1a0a" ] || return 1
    chunk="$(od -An -tx1 -j12 -N4 "$file" 2>/dev/null | tr -d ' \n')"
    [ "$chunk" = "49484452" ] || return 1
    bytes="$(od -An -tu1 -j16 -N8 "$file" 2>/dev/null | tr -s ' \n' ' ' | sed 's/^ //; s/ $//')"
    IFS=' ' read -r b0 b1 b2 b3 b4 b5 b6 b7 rest <<EOF
$bytes
EOF
    for value in "$b0" "$b1" "$b2" "$b3" "$b4" "$b5" "$b6" "$b7"; do
        case "$value" in
            ''|*[!0-9]*) return 1 ;;
        esac
    done
    [ -z "${rest:-}" ] || return 1
    printf '%s %s\n' \
        "$(( (b0 << 24) | (b1 << 16) | (b2 << 8) | b3 ))" \
        "$(( (b4 << 24) | (b5 << 16) | (b6 << 8) | b7 ))"
}

# Run the headless harness.
if SIGILNEST_VISUAL_OUT="$out_abs" run_visual_test >"$test_log" 2>&1; then
    test_summary="$(grep -E '^test result:' "$test_log" | tail -n 1 || true)"
    add_result PASS "headless-visual-harness" "${test_summary:-gui::tests::headless_gui_smoke_test passed}"
else
    test_status=$?
    add_result FAIL "headless-visual-harness" "cargo test exited with status $test_status"
    printf 'cargo test output (sanitized tail):\n' >&2
    tail -n 40 "$test_log" | while IFS= read -r line; do
        printf '  %s\n' "$(sanitize_text "$line")"
    done >&2
fi

if [ "$failed" -eq 0 ]; then
    while IFS=' ' read -r name width height; do
        [ -n "$name" ] || continue
        file="$out_abs/$name.png"
        if [ ! -f "$file" ]; then
            add_result FAIL "capture-$name" "missing PNG (expected ${width}x${height})"
            continue
        fi
        bytes="$(wc -c < "$file" | tr -d ' ')"
        if [ -z "$bytes" ] || [ "$bytes" -le 0 ] || [ ! -s "$file" ]; then
            add_result FAIL "capture-$name" "empty PNG file (expected ${width}x${height})"
            continue
        fi
        if ! dims="$(png_dimensions "$file")"; then
            add_result FAIL "capture-$name" "invalid PNG signature or IHDR chunk"
            continue
        fi
        IFS=' ' read -r actual_w actual_h <<EOF
$dims
EOF
        if [ "$actual_w" != "$width" ] || [ "$actual_h" != "$height" ]; then
            add_result FAIL "capture-$name" "expected ${width}x${height}, got ${actual_w}x${actual_h} (${bytes} bytes)"
        else
            add_result PASS "capture-$name" "${actual_w}x${actual_h}, ${bytes} bytes"
        fi
    done < "$manifest_file"

    # Fail on unexpected PNGs so the manifest and harness cannot drift silently.
    expected_names="$(awk '{print $1}' "$manifest_file")"
    for png in "$out_abs"/*.png; do
        [ -e "$png" ] || continue
        base="$(basename "$png")"
        name="${base%.png}"
        if ! printf '%s\n' "$expected_names" | grep -Fxq "$name"; then
            add_result FAIL "unexpected-capture-$name" "PNG is not in the expected capture manifest"
        fi
    done
fi