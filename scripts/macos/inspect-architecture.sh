#!/usr/bin/env bash
# Inspect a macOS Mach-O executable or universal binary for SigilNest
# distribution checks.
#
# Usage:
#   scripts/macos/inspect-architecture.sh [--expected-arch arm64|x86_64] [--json] <macho-path>
#
# Options:
#   --expected-arch <arch>  Require the architecture token (arm64 or x86_64) to
#                           be present in the binary; missing/mismatch fails.
#   --json                  Emit one sanitized JSON object instead of key=value
#                           lines.
#   -h, --help              Show usage.
#
# On macOS the script uses `file`, `lipo -archs` (falling back to the `file`
# description when lipo is unavailable), and `otool -L` to report dynamic
# library references. It exits non-zero when:
#   * the path is missing/unreadable or is not a Mach-O file;
#   * --expected-arch is given and that architecture is absent;
#   * a dynamic library reference points at a build-machine/developer path
#     (repository checkout, Cargo target directory, user home, ~/.cargo,
#     ~/.rustup, or any /Users/<name>/ path other than /Users/Shared/);
#   * otool is unavailable or fails, so library references cannot be verified.
# Non-system references such as /opt/homebrew and /usr/local are reported but
# do not fail. Output redacts $HOME, the repository root, the Cargo target
# directory, and user-home path components; it never prints secrets.
#
# Compatible with macOS /bin/bash 3.2. Exits 0 when all checks pass and
# non-zero when any check or argument validation fails.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/macos/lib/common.sh
source "$script_dir/lib/common.sh"

usage() {
    cat <<'EOF'
Usage: inspect-architecture.sh [--expected-arch arm64|x86_64] [--json] <macho-path>

Inspect a Mach-O binary and report its architectures, dynamic libraries, and
developer/build-path references. See the script header for full behavior,
failure conditions, and redaction.
EOF
}

REPO_ROOT="$(macos_repo_root)"
if [ -n "${CARGO_TARGET_DIR:-}" ]; then
    if [ -d "$CARGO_TARGET_DIR" ]; then
        TARGET_DIR="$(cd "$CARGO_TARGET_DIR" && pwd -P)"
    else
        TARGET_DIR="$CARGO_TARGET_DIR"
    fi
else
    TARGET_DIR="$REPO_ROOT/target"
fi

# Replace developer-specific prefixes in any reported string.
sanitize_text() {
    local text
    text="${1:-}"
    local target_dir
    target_dir="$TARGET_DIR"
    local repo_root
    repo_root="$REPO_ROOT"
    local home_dir
    home_dir="${HOME:-}"
    if [ -n "$target_dir" ]; then
        text="${text//$target_dir/<TARGET>}"
    fi
    if [ -n "$repo_root" ]; then
        text="${text//$repo_root/<REPO>}"
    fi
    if [ -n "$home_dir" ] && [ "$home_dir" != "/" ]; then
        text="${text//$home_dir/<HOME>}"
    fi
    text="$(printf '%s' "$text" | LC_ALL=C tr -d '\n\r\t')"
    text="$(printf '%s' "$text" | LC_ALL=C sed -E \
        -e 's/[[:cntrl:]]//g' \
        -e 's#/Users/[^/[:space:]]+#/Users/<redacted>#g' \
        -e 's#/home/[^/[:space:]]+#/home/<redacted>#g')"
    printf '%s' "$text"
}

json_escape() {
    printf '%s' "${1:-}" | LC_ALL=C sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
}

emit_json_string_array() {
    local sep item escaped
    sep=""
    printf '['
    while IFS= read -r item; do
        if [ -z "$item" ]; then
            continue
        fi
        escaped="$(json_escape "$item")"
        printf '%s"%s"' "$sep" "$escaped"
        sep=","
    done
    printf ']'
}

append_line() {
    if [ -z "${1:-}" ]; then
        printf '%s' "${2:-}"
    else
        printf '%s\n%s' "$1" "${2:-}"
    fi
}

print_prefixed_lines() {
    local prefix items line
    prefix="$1"
    items="${2:-}"
    if [ -z "$items" ]; then
        return 0
    fi
    while IFS= read -r line; do
        if [ -n "$line" ]; then
            printf '%s=%s\n' "$prefix" "$line"
        fi
    done <<EOF
$items
EOF
}

normalize_arch_token() {
    case "${1:-}" in
        arm64|aarch64) printf '%s' "arm64" ;;
        x86_64|amd64) printf '%s' "x86_64" ;;
        arm64e|x86|i386|arm|armv7|ppc|ppc64) printf '%s' "$1" ;;
        *) printf '%s' "" ;;
    esac
}

# Prints a classification token for a dynamic library reference:
# system|bundle|non-system|repository|cargo-target|home|developer-home|build-path.
classify_library() {
    local path repo_root target_dir home_dir
    path="${1:-}"
    repo_root="$REPO_ROOT"
    target_dir="$TARGET_DIR"
    home_dir="${HOME:-}"
    if [ -n "$repo_root" ]; then
        case "$path" in
            "$repo_root"|"$repo_root"/*) printf '%s' "repository"; return 0 ;;
        esac
    fi
    if [ -n "$target_dir" ]; then
        case "$path" in
            "$target_dir"|"$target_dir"/*) printf '%s' "cargo-target"; return 0 ;;
        esac
    fi
    if [ -n "$home_dir" ] && [ "$home_dir" != "/" ]; then
        case "$path" in
            "$home_dir"|"$home_dir"/*) printf '%s' "home"; return 0 ;;
        esac
    fi
    case "$path" in
        /Users/*)
            case "$path" in
                /Users/Shared/*) : ;;
                *) printf '%s' "developer-home"; return 0 ;;
            esac
            ;;
    esac
    case "$path" in
        */target/release/*|*/target/debug/*|*/.cargo/*|*/.rustup/*)
            printf '%s' "build-path"
            return 0
            ;;
    esac
    case "$path" in
        /System/Library/*|/usr/lib/*|/Library/Apple/*) printf '%s' "system" ;;
        @rpath/*|@executable_path/*|@loader_path/*) printf '%s' "bundle" ;;
        *) printf '%s' "non-system" ;;
    esac
}

expected_arch=""
json_mode=0
target=""

while [ "$#" -gt 0 ]; do
    case "$1" in
        --expected-arch)
            if [ "$#" -lt 2 ]; then
                macos_die "--expected-arch requires a value (arm64 or x86_64)"
            fi
            expected_arch="$2"
            shift 2
            ;;
        --expected-arch=*)
            expected_arch="${1#--expected-arch=}"
            shift
            ;;
        --json)
            json_mode=1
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
            if [ -n "$target" ]; then
                macos_die "unexpected extra argument (only one Mach-O path is accepted)"
            fi
            target="$1"
            shift
            ;;
    esac
done

if [ "$#" -gt 0 ]; then
    if [ -n "$target" ] || [ "$#" -gt 1 ]; then
        macos_die "unexpected extra argument (only one Mach-O path is accepted)"
    fi
    target="$1"
fi

if [ -n "$expected_arch" ]; then
    case "$expected_arch" in
        arm64|x86_64) ;;
        *)
            macos_die "unsupported --expected-arch '$(sanitize_text "$expected_arch")' (expected arm64 or x86_64)"
            ;;
    esac
fi

if [ -z "$target" ]; then
    usage >&2
    macos_die "missing <macho-path>"
fi

sanitized_target="$(sanitize_text "$target")"
if [ ! -e "$target" ]; then
    macos_die "path not found: $sanitized_target"
fi
if [ ! -f "$target" ]; then
    macos_die "not a regular file: $sanitized_target"
fi
if [ ! -r "$target" ]; then
    macos_die "file not readable: $sanitized_target"
fi
if ! command -v file >/dev/null 2>&1; then
    macos_die "required tool 'file' is unavailable"
fi

WORK_DIR="$(macos_mktemp_dir sigilnest-inspect-arch)"
trap 'rm -rf "$WORK_DIR"' EXIT

ERRORS=""
FAILED=0
LIBRARIES=""
NON_SYSTEM_LIBS=""
DEVELOPER_REFS=""
LIBRARIES_INSPECTED=0
ARCH_TOKENS=""
EXPECTED_MATCH="null"

add_error() {
    local message
    message="$(sanitize_text "${1:-}")"
    if [ -z "$message" ]; then
        return 0
    fi
    ERRORS="$(append_line "$ERRORS" "$message")"
    FAILED=1
}

file_out=""
if file_out="$(file -b -L -- "$target" 2>/dev/null)"; then
    :
else
    file_out=""
fi

is_macho=0
case "$file_out" in
    *Mach-O*) is_macho=1 ;;
esac

arch_display=""
universal="no"

if [ "$is_macho" -eq 0 ]; then
    if [ -n "$file_out" ]; then
        add_error "not a Mach-O file (file reported: $file_out)"
    else
        add_error "not a Mach-O file (file returned no output)"
    fi
else
    token_source=""
    lipo_out=""
    if command -v lipo >/dev/null 2>&1; then
        if lipo_out="$(lipo -archs "$target" 2>/dev/null)"; then
            token_source="$lipo_out"
        fi
    fi
    if [ -z "$token_source" ]; then
        token_source="$file_out"
    fi
    while IFS= read -r token; do
        if [ -z "$token" ]; then
            continue
        fi
        normalized="$(normalize_arch_token "$token")"
        if [ -z "$normalized" ]; then
            continue
        fi
        ARCH_TOKENS="$(append_line "$ARCH_TOKENS" "$normalized")"
    done < <(printf '%s\n' "$token_source" | awk '{
        gsub(/[^A-Za-z0-9_]+/, " ");
        for (i = 1; i <= NF; i++) {
            print $i;
        }
    }')

    if [ -n "$ARCH_TOKENS" ]; then
        ARCH_TOKENS="$(printf '%s\n' "$ARCH_TOKENS" | sort -u)"
    fi
    arch_count="$(printf '%s\n' "$ARCH_TOKENS" | awk 'NF { count++ } END { print count + 0 }')"
    arch_display="$(printf '%s' "$ARCH_TOKENS" | tr '\n' ' ' | sed 's/ *$//')"

    if [ "$arch_count" -eq 0 ]; then
        add_error "could not determine Mach-O architecture"
    fi

    case "$file_out" in
        *universal*) universal="yes" ;;
    esac
    if [ "$arch_count" -gt 1 ]; then
        universal="yes"
    fi

    if [ -n "$expected_arch" ]; then
        EXPECTED_MATCH="false"
        if printf '%s\n' "$ARCH_TOKENS" | awk -v want="$expected_arch" '$0 == want { found = 1 } END { exit found ? 0 : 1 }'; then
            EXPECTED_MATCH="true"
        else
            add_error "expected architecture '$expected_arch' not found (detected: ${arch_display:-none})"
        fi
    fi

    if command -v otool >/dev/null 2>&1; then
        if otool -L "$target" > "$WORK_DIR/otool.txt" 2>/dev/null; then
            LIBRARIES_INSPECTED=1
            while IFS= read -r raw_library; do
                if [ -z "$raw_library" ]; then
                    continue
                fi
                sanitized_library="$(sanitize_text "$raw_library")"
                LIBRARIES="$(append_line "$LIBRARIES" "$sanitized_library")"
                reason="$(classify_library "$raw_library")"
                case "$reason" in
                    system|bundle)
                        ;;
                    non-system)
                        NON_SYSTEM_LIBS="$(append_line "$NON_SYSTEM_LIBS" "$sanitized_library")"
                        ;;
                    *)
                        DEVELOPER_REFS="$(append_line "$DEVELOPER_REFS" "$sanitized_library")"
                        add_error "dynamic library references build/developer path ($reason): $sanitized_library"
                        ;;
                esac
            done < <(awk '
                /^[[:space:]]/ {
                    line = $0
                    sub(/^[[:space:]]+/, "", line)
                    sub(/[[:space:]]+$/, "", line)
                    sub(/ \(compatibility version.*$/, "", line)
                    if (line != "") {
                        print line;
                    }
                }
            ' "$WORK_DIR/otool.txt")
        else
            add_error "otool -L failed; dynamic library references could not be inspected"
        fi
    else
        add_error "otool is unavailable; dynamic library references could not be inspected"
    fi
fi

if [ -n "$LIBRARIES" ]; then
    LIBRARIES="$(printf '%s\n' "$LIBRARIES" | sort -u)"
fi
if [ -n "$NON_SYSTEM_LIBS" ]; then
    NON_SYSTEM_LIBS="$(printf '%s\n' "$NON_SYSTEM_LIBS" | sort -u)"
fi
if [ -n "$DEVELOPER_REFS" ]; then
    DEVELOPER_REFS="$(printf '%s\n' "$DEVELOPER_REFS" | sort -u)"
fi
if [ -n "$ERRORS" ]; then
    ERRORS="$(printf '%s\n' "$ERRORS" | sort -u)"
fi

if [ "$json_mode" -eq 1 ]; then
    path_json="$(json_escape "$sanitized_target")"
    format_json="$(json_escape "$(sanitize_text "$file_out")")"
    arch_json="$(json_escape "$arch_display")"
    universal_json="false"
    if [ "$universal" = "yes" ]; then
        universal_json="true"
    fi
    expected_json="null"
    if [ -n "$expected_arch" ]; then
        expected_json="\"$(json_escape "$expected_arch")\""
    fi
    inspected_json="false"
    if [ "$LIBRARIES_INSPECTED" -eq 1 ]; then
        inspected_json="true"
    fi
    architectures_json="$(printf '%s\n' "$ARCH_TOKENS" | emit_json_string_array)"
    libraries_json="$(printf '%s\n' "$LIBRARIES" | emit_json_string_array)"
    non_system_json="$(printf '%s\n' "$NON_SYSTEM_LIBS" | emit_json_string_array)"
    developer_json="$(printf '%s\n' "$DEVELOPER_REFS" | emit_json_string_array)"
    errors_json="$(printf '%s\n' "$ERRORS" | emit_json_string_array)"
    ok_json="false"
    if [ "$FAILED" -eq 0 ]; then
        ok_json="true"
    fi
    printf '{"path":"%s","format":"%s","arch":"%s","architectures":%s,"universal":%s,"expected_arch":%s,"expected_ok":%s,"libraries_inspected":%s,"libraries":%s,"non_system_libraries":%s,"developer_references":%s,"errors":%s,"ok":%s}\n' \
        "$path_json" "$format_json" "$arch_json" "$architectures_json" "$universal_json" \
        "$expected_json" "$EXPECTED_MATCH" "$inspected_json" "$libraries_json" \
        "$non_system_json" "$developer_json" "$errors_json" "$ok_json"
else
    printf 'path=%s\n' "$sanitized_target"
    printf 'format=%s\n' "$(sanitize_text "$file_out")"
    printf 'arch=%s\n' "$arch_display"
    printf 'universal=%s\n' "$universal"
    if [ -n "$expected_arch" ]; then
        printf 'expected-arch=%s\n' "$expected_arch"
        if [ "$EXPECTED_MATCH" = "true" ]; then
            printf 'arch-match=yes\n'
        else
            printf 'arch-match=no\n'
        fi
    fi
    print_prefixed_lines "library" "$LIBRARIES"
    print_prefixed_lines "non-system-library" "$NON_SYSTEM_LIBS"
    print_prefixed_lines "developer-reference" "$DEVELOPER_REFS"
    print_prefixed_lines "error" "$ERRORS"
    if [ "$FAILED" -eq 0 ]; then
        printf 'result=ok\n'
    else
        printf 'result=failed\n'
    fi
fi

if [ "$FAILED" -eq 0 ]; then
    exit 0
fi
exit 1
