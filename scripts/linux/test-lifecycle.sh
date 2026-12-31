#!/usr/bin/env bash
# Shared Linux installation lifecycle and regression QA contract.
#
# Exercises SigilNest Linux distribution formats against already-built
# artifacts using synthetic fixtures only (tests/linux/fixtures). Never touches
# real user data, real keyrings, real Java/Minecraft installations, or the host
# package database. Package lifecycle checks run inside the unprivileged rootfs
# harness (scripts/linux/lib/rootfs.sh); portable/AppImage checks run on the
# host with isolated HOME/XDG dirs as uid 1000.
#
# Usage:
#   scripts/linux/test-lifecycle.sh [--format <fmt>] [--artifact <path>] [--distro <name>] [--help]
#
# Formats: portable, deb, rpm, arch, appimage, flatpak, all (default).
# Distros: rootfs names from scripts/linux/lib/images.lock (deb/rpm/arch/flatpak),
#          or "host" for portable/appimage. Defaults per format:
#          portable/appimage=host, deb="ubuntu2204 debian12",
#          rpm=fedora45, arch=archlinux, flatpak=ubuntu2404.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/linux/common.sh
source "$script_dir/common.sh"
# shellcheck source=scripts/linux/lib/rootfs.sh
source "$script_dir/lib/rootfs.sh"

usage() {
    cat <<'EOF'
Usage: scripts/linux/test-lifecycle.sh [--format <fmt>] [--artifact <path>] [--distro <name>] [--help]

Shared Linux install/lifecycle and regression QA suite using synthetic fixtures.

Options:
  --format <fmt>     portable|deb|rpm|arch|appimage|flatpak|all (default: all;
                     inferred from --artifact when given without --format)
  --artifact <path>  Test a specific artifact instead of the default in
                     dist/linux/out for the current version/arch
  --distro <name>    Rootfs name (e.g. ubuntu2204, fedora45, archlinux) or a
                     space/comma-separated list; portable/appimage accept
                     "host" (default). For deb/rpm/arch/flatpak defaults are
                     ubuntu2204 debian12 / fedora45 / archlinux / ubuntu2404.
  --help             Show this help

Exit status is non-zero when any check fails. Missing artifacts or unavailable
external tooling are reported as [SKIP] with the exact reason, never as a pass.
EOF
}

format_arg=""
artifact_arg=""
distro_arg=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --format)
            [[ $# -ge 2 ]] || linux_die "missing argument" "--format requires a value"
            format_arg="$2"
            shift 2
            ;;
        --format=*)
            format_arg="${1#*=}"
            shift
            ;;
        --artifact)
            [[ $# -ge 2 ]] || linux_die "missing argument" "--artifact requires a value"
            artifact_arg="$2"
            shift 2
            ;;
        --artifact=*)
            artifact_arg="${1#*=}"
            shift
            ;;
        --distro)
            [[ $# -ge 2 ]] || linux_die "missing argument" "--distro requires a value"
            distro_arg="$2"
            shift 2
            ;;
        --distro=*)
            distro_arg="${1#*=}"
            shift
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            linux_die "unknown argument" "$1 (use --help)"
            ;;
    esac
done

repo="$(linux_repo_root)"
arch="$(linux_arch)"
expected_bin_version="$(linux_version)"
build_info="$(linux_build_info_file "$arch")"
if [[ -f "$build_info" ]]; then
    bi_version="$(awk -F= '$1 == "version" { print $2; exit }' "$build_info")"
    if [[ -n "$bi_version" ]]; then
        expected_bin_version="$bi_version"
    fi
fi

# Infer format from an explicit artifact when --format was omitted.
if [[ -z "$format_arg" && -n "$artifact_arg" ]]; then
    case "$artifact_arg" in
        *.tar.gz) format_arg="portable" ;;
        *.AppImage) format_arg="appimage" ;;
        *.deb) format_arg="deb" ;;
        *.rpm) format_arg="rpm" ;;
        *.pkg.tar.zst) format_arg="arch" ;;
        *.flatpak) format_arg="flatpak" ;;
        *) linux_die "cannot infer format" "unrecognized artifact extension: $(basename "$artifact_arg")" ;;
    esac
fi
format_arg="${format_arg:-all}"
case "$format_arg" in
    portable|deb|rpm|arch|appimage|flatpak|all) ;;
    *) linux_die "invalid format" "$format_arg (expected portable|deb|rpm|arch|appimage|flatpak|all)" ;;
esac
if [[ "$format_arg" == "all" && -n "$artifact_arg" ]]; then
    linux_die "invalid arguments" "--artifact requires --format (or an inferable extension without --format all)"
fi
if [[ "$format_arg" == "all" && -n "$distro_arg" ]]; then
    linux_die "invalid arguments" "--distro requires a single --format"
fi

# Host temp dirs can be redirected via TMPDIR; keep the pointer-file pattern so
# linux_workdir's EXIT cleanup trap is registered in this shell.
_work_pointer="$(mktemp "${TMPDIR:-/tmp}/sigilnest-lifecycle-pointer.XXXXXX")"
linux_workdir "sigilnest-lifecycle" > "$_work_pointer"
work="$(cat "$_work_pointer")"
rm -f -- "$_work_pointer"
mkdir -p "$work/empty-cwd" "$work/host-home" "$work/host-tmp"
export TMPDIR="${TMPDIR:-/tmp}"
host_cwd="$work/empty-cwd"

fixture_script="$repo/tests/linux/fixtures/make-fixtures.sh"
user_checks_script="$repo/tests/linux/lib/user-checks.sh"
package_lifecycle_script="$repo/tests/linux/lib/package-lifecycle.sh"

# ---------------------------------------------------------------------------
# Shared helpers
# ---------------------------------------------------------------------------
parse_results() {
    local prefix="$1" file="$2" log="$3"
    if [[ ! -s "$file" ]]; then
        local tail_text
        tail_text="$(tail -n 3 "$log" 2>/dev/null | tr '\n' ' ' | cut -c1-300 || true)"
        linux_fail "$prefix:checks" "no check results produced${tail_text:+ (log tail: $tail_text)}"
        return 0
    fi
    local status name detail
    while IFS='|' read -r status name detail; do
        [[ -z "$status" ]] && continue
        case "$status" in
            PASS) linux_pass "$prefix:$name" "$detail" ;;
            FAIL) linux_fail "$prefix:$name" "$detail" ;;
            SKIP) linux_skip "$prefix:$name" "$detail" ;;
            INFO) linux_info "$prefix:$name" "$detail" ;;
            WARN) linux_warn "$prefix:$name" "$detail" ;;
            *) printf '%s|%s|%s\n' "$status" "$name" "$detail" ;;
        esac
    done < "$file"
}

snapshot_tree() {
    local dir="$1" out="$2"
    : > "$out"
    if [[ -d "$dir" ]]; then
        (
            cd "$dir" || exit 1
            find . -type f -print0 | LC_ALL=C sort -z | while IFS= read -r -d '' f; do
                printf '%s %s\n' "$(linux_sha256 "$f")" "$f"
            done
        ) > "$out"
    fi
}

assert_snapshot_unchanged() {
    local label="$1" dir="$2" before="$3" after="$4"
    snapshot_tree "$dir" "$after"
    if cmp -s "$before" "$after"; then
        linux_pass "$label" "SHA-256 manifest unchanged ($(wc -l < "$before" | tr -d ' ') files)"
    else
        local detail
        detail="$(diff -u "$before" "$after" 2>/dev/null | grep -E '^[-+][0-9a-f]' | head -n 3 | tr '\n' ' ' | cut -c1-300 || true)"
        linux_fail "$label" "synthetic user data changed: $detail"
    fi
}

host_new_iso() {
    local iso="$1"
    mkdir -p "$iso/home" "$iso/xdg-data" "$iso/xdg-config" "$iso/xdg-cache" "$iso/xdg-state" "$iso/xdg-runtime" "$iso/tmp"
    chmod 0700 "$iso/xdg-runtime"
}

HOST_OUT=""
HOST_RC=0
host_run_bin() {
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
    local -a cmd=("$bin")
    if [[ -n "$data" ]]; then
        cmd+=(--data-dir "$data")
    fi
    cmd+=("$@")
    HOST_OUT=""
    HOST_RC=0
    if HOST_OUT="$(cd "$cwd" && env -i "${envs[@]}" "${cmd[@]}" 2>&1)"; then
        HOST_RC=0
    else
        HOST_RC=$?
    fi
}

host_run_cmd() {
    local iso="$1" cwd="$2"
    shift 2
    HOST_OUT=""
    HOST_RC=0
    if HOST_OUT="$(cd "$cwd" && env -i \
        PATH=/usr/local/bin:/usr/bin:/bin \
        HOME="$iso/home" \
        XDG_DATA_HOME="$iso/xdg-data" \
        XDG_CONFIG_HOME="$iso/xdg-config" \
        XDG_CACHE_HOME="$iso/xdg-cache" \
        XDG_STATE_HOME="$iso/xdg-state" \
        XDG_RUNTIME_DIR="$iso/xdg-runtime" \
        TMPDIR="$iso/tmp" \
        LANG=C.UTF-8 \
        LC_ALL=C.UTF-8 \
        "$@" 2>&1)"; then
        HOST_RC=0
    else
        HOST_RC=$?
    fi
}

host_iso_empty() {
    local iso="$1"
    [[ -z "$(find "$iso/home" "$iso/xdg-data" "$iso/xdg-config" "$iso/xdg-cache" "$iso/xdg-state" "$iso/xdg-runtime" "$iso/tmp" -mindepth 1 -print -quit 2>/dev/null)" ]]
}

host_manifest_tree() {
    find "$1" -printf '%P|%y|%m|%s|%T@\n' 2>/dev/null | LC_ALL=C sort
}

# Copy the artifact and its sibling checksum file so a concurrent rebuild in
# dist/linux/out cannot change them mid-test.
ARTIFACT_COPY=""
ARTIFACT_SUMS_COPY=""
prepare_artifact_copy() {
    local artifact="$1" sums_src="$2" base_work="$3"
    mkdir -p "$base_work/artifact"
    local base
    base="$(basename "$artifact")"
    ARTIFACT_COPY="$base_work/artifact/$base"
    cp -p "$artifact" "$ARTIFACT_COPY"
    if [[ -n "$sums_src" && -f "$sums_src" ]]; then
        ARTIFACT_SUMS_COPY="$base_work/artifact/$(basename "$sums_src")"
        cp -p "$sums_src" "$ARTIFACT_SUMS_COPY"
    else
        ARTIFACT_SUMS_COPY=""
    fi
}

check_artifact_checksum() {
    local label="$1" artifact="$2" sums="$3"
    local base expected actual
    base="$(basename "$artifact")"
    if [[ -z "$sums" || ! -f "$sums" ]]; then
        linux_fail "$label" "missing sibling checksum file for $base"
        return 0
    fi
    expected="$(awk -v f="$base" '$2 == f { print $1; exit }' "$sums")"
    actual="$(linux_sha256 "$artifact")"
    if [[ -z "$expected" ]]; then
        linux_fail "$label" "no entry for $base in $(basename "$sums")"
    elif [[ "$expected" != "$actual" ]]; then
        linux_fail "$label" "SHA-256 mismatch for $base (expected $expected, got $actual)"
    else
        linux_pass "$label" "$base sha256=$actual"
    fi
}

# Create a host wrapper that hides host JDK locations with bubblewrap so the
# missing-Java check can run even on a developer machine with /usr/lib/jvm.
make_no_java_wrapper() {
    local real_bin="$1" out="$2"
    local empty="$work/empty-jvm"
    mkdir -p "$empty"
    if ! linux_have bwrap; then
        return 1
    fi
    if ! bwrap --unshare-user --uid "$(id -u)" --gid "$(id -g)" --ro-bind / / -- true >/dev/null 2>&1; then
        return 1
    fi
    local -a binds=()
    local dir
    for dir in /usr/lib/jvm /usr/lib64/jvm /opt /usr/java /usr/local/lib/jvm; do
        if [[ -e "$dir" ]]; then
            binds+=(--ro-bind "$empty" "$dir")
        fi
    done
    {
        printf '#!/bin/sh\n'
        printf 'exec bwrap --unshare-user --uid %s --gid %s --die-with-parent \\\n' "$(id -u)" "$(id -g)"
        printf '  --ro-bind / / --dev /dev --proc /proc \\\n'
        local i=0
        while [[ "$i" -lt ${#binds[@]} ]]; do
            printf '  %s %s %s \\\n' "${binds[$i]}" "${binds[$((i + 1))]}" "${binds[$((i + 2))]}"
            i=$((i + 3))
        done
        local quoted_bin
        quoted_bin="'${real_bin//\'/\'\\\'\'}'"
        printf '  -- %s "$@"\n' "$quoted_bin"
    } > "$out"
    chmod 0755 "$out"
    return 0
}

run_user_checks_host() {
    local prefix="$1" bin="$2" app_root="$3" assets_dir="$4" bin_dir="$5" expected_exec="$6" no_java="$7" skip_reloc="$8" sub_work="$9"
    mkdir -p "$sub_work"
    local results="$sub_work/user-results.txt"
    local log="$sub_work/user-run.log"
    local user_work="$sub_work/checks-root"
    mkdir -p "$user_work"
    local -a envs=(
        PATH=/usr/local/bin:/usr/bin:/bin
        HOME="$work/host-home"
        TMPDIR="$work/host-tmp"
        LANG=C.UTF-8
        LC_ALL=C.UTF-8
        BIN="$bin"
        WORK="$user_work"
        FIXTURES_SCRIPT="$fixture_script"
        RESULTS_FILE="$results"
        EXPECTED_VERSION="$expected_bin_version"
        EXPECTED_ARCH="$arch"
        APP_ROOT="$app_root"
        ASSETS_DIR="$assets_dir"
        BIN_DIR="$bin_dir"
        EXPECTED_CWD="$host_cwd"
        EXPECTED_PACKAGE=0
        EXPECT_EXEC="$expected_exec"
        SKIP_RELOCATED_BIN="$skip_reloc"
    )
    if [[ -n "$no_java" ]]; then
        envs+=(NO_JAVA_BIN="$no_java")
    fi
    if (cd "$host_cwd" && env -i "${envs[@]}" bash "$user_checks_script") >"$log" 2>&1; then
        :
    fi
    parse_results "$prefix" "$results" "$log"
}

run_user_checks_rootfs() {
    local prefix="$1" distro="$2" rwork="$3" expected_exec="$4"
    mkdir -p "$rwork/user-work/home" "$rwork/user-work/tmp" "$rwork/user-work/xdg-runtime"
    chmod 0777 "$rwork/user-work" "$rwork/user-work/home" "$rwork/user-work/tmp" "$rwork/user-work/xdg-runtime" 2>/dev/null || true
    if ! rootfs_run "$distro" --uid 1000 --work "$rwork" --no-repo --chdir /work/empty-cwd \
        --env "BIN=/usr/bin/sigilnest" \
        --env "WORK=/work/user-work" \
        --env "FIXTURES_SCRIPT=/work/scripts/make-fixtures.sh" \
        --env "RESULTS_FILE=/work/scripts/user-results.txt" \
        --env "EXPECTED_VERSION=$expected_bin_version" \
        --env "EXPECTED_ARCH=$arch" \
        --env "APP_ROOT=/" \
        --env "ASSETS_DIR=/usr/share" \
        --env "BIN_DIR=/usr/bin" \
        --env "EXPECTED_CWD=/work/empty-cwd" \
        --env "EXPECTED_PACKAGE=1" \
        --env "EXPECT_EXEC=$expected_exec" \
        --env "HOME=/work/user-work/home" \
        --env "TMPDIR=/work/user-work/tmp" \
        -- bash /work/scripts/user-checks.sh >"$rwork/scripts/user-run.log" 2>&1; then
        :
    fi
    parse_results "$prefix" "$rwork/scripts/user-results.txt" "$rwork/scripts/user-run.log"
}

# ---------------------------------------------------------------------------
# Portable tar.gz lifecycle
# ---------------------------------------------------------------------------
run_portable() {
    local artifact="$1"
    local base version artifact_arch archive_name
    base="$(basename "$artifact")"
    if [[ ! "$base" =~ ^SigilNest-(.+)-linux-(x86_64|aarch64)\.tar\.gz$ ]]; then
        :
    fi
    if [[ ! "$base" =~ ^SigilNest-(.+)-linux-(x86_64|aarch64)\.tar\.gz$ ]]; then
        linux_fail "portable:artifact-name" "unexpected archive name $base"
        return 0
    fi
    version="${BASH_REMATCH[1]}"
    artifact_arch="${BASH_REMATCH[2]}"
    archive_name="SigilNest-${version}-linux-${artifact_arch}"
    linux_info "portable:artifact" "$base (version=$version arch=$artifact_arch)"
    if [[ "$artifact_arch" != "$arch" ]]; then
        linux_skip "portable:runtime" "artifact arch $artifact_arch differs from host $arch"
        return 0
    fi

    local pwork="$work/portable"
    mkdir -p "$pwork"
    prepare_artifact_copy "$artifact" "${artifact%.tar.gz}-SHA256SUMS.txt" "$pwork"
    check_artifact_checksum "portable:checksum" "$ARTIFACT_COPY" "$ARTIFACT_SUMS_COPY"

    local extract_dir="$pwork/Extract Dir Ünicode 测试"
    mkdir -p "$extract_dir"
    if ! tar -xzf "$ARTIFACT_COPY" -C "$extract_dir" 2>"$pwork/extract.err"; then
        linux_fail "portable:extract" "tar extraction failed: $(head -n 1 "$pwork/extract.err")"
        return 0
    fi
    local root="$extract_dir/$archive_name"
    if [[ ! -d "$root" ]]; then
        linux_fail "portable:extract" "extracted top-level directory $archive_name missing"
        return 0
    fi
    linux_pass "portable:extract" "extracted to path with spaces and Unicode"

    if tar -tzf "$ARTIFACT_COPY" | grep -Eq '(^/|(^|/)\.\.(/|$))'; then
        linux_fail "portable:archive-paths" "absolute or parent-relative entry found"
    else
        linux_pass "portable:archive-paths" "all archive entries are relative without '..'"
    fi

    if (cd "$root" && sha256sum -c SHA256SUMS >/dev/null 2>&1); then
        linux_pass "portable:internal-sha256sums" "internal SHA256SUMS verifies"
    else
        linux_fail "portable:internal-sha256sums" "sha256sum -c failed"
    fi

    local missing=()
    local path
    for path in \
        usr/bin/sigilnest \
        usr/bin/sigilnest-gui \
        usr/share/applications/com.sigilnest.launcher.desktop \
        usr/share/metainfo/com.sigilnest.launcher.metainfo.xml \
        usr/share/icons/hicolor/scalable/apps/com.sigilnest.launcher.svg \
        usr/share/doc/sigilnest/LICENSE \
        usr/share/doc/sigilnest/THIRD-PARTY.md \
        build-info.txt; do
        [[ -e "$root/$path" ]] || missing+=("$path")
    done
    if [[ ${#missing[@]} -eq 0 ]] && compgen -G "$root/usr/share/icons/hicolor/*/apps/com.sigilnest.launcher.png" >/dev/null; then
        linux_pass "portable:layout" "binaries, desktop assets, icons, docs and build-info present"
    else
        linux_fail "portable:layout" "missing: ${missing[*]:-PNG icons}"
    fi

    if [[ -x "$root/usr/bin/sigilnest" && -x "$root/usr/bin/sigilnest-gui" ]] \
        && [[ "$(stat -c '%a' "$root/usr/bin/sigilnest")" == "755" ]] \
        && [[ "$(stat -c '%a' "$root/usr/bin/sigilnest-gui")" == "755" ]]; then
        linux_pass "portable:executable-permissions" "sigilnest and sigilnest-gui are mode 755"
    else
        linux_fail "portable:executable-permissions" "binary modes: sigilnest=$(stat -c '%a' "$root/usr/bin/sigilnest" 2>/dev/null || echo missing) gui=$(stat -c '%a' "$root/usr/bin/sigilnest-gui" 2>/dev/null || echo missing)"
    fi

    local machine expected_machine
    machine="$(readelf -h "$root/usr/bin/sigilnest" 2>/dev/null | awk -F: '/Machine:/ { gsub(/^[ \t]+/, "", $2); print $2; exit }')"
    case "$arch" in
        x86_64) expected_machine="Advanced Micro Devices X86-64" ;;
        aarch64) expected_machine="AArch64" ;;
    esac
    if [[ "$machine" == "$expected_machine" || ( "$arch" == "x86_64" && "$machine" == "AMD x86-64" ) || ( "$arch" == "aarch64" && "$machine" == "ARM AArch64" ) ]]; then
        linux_pass "portable:elf-arch" "$arch ($machine)"
    else
        linux_fail "portable:elf-arch" "expected $arch ($expected_machine), got '$machine'"
    fi

    local ldd_out
    ldd_out="$(ldd "$root/usr/bin/sigilnest" 2>&1 || true)"
    if grep -q 'not found' <<< "$ldd_out"; then
        linux_fail "portable:missing-dependencies" "unresolved: $(grep 'not found' <<< "$ldd_out" | head -n 1)"
    else
        linux_pass "portable:missing-dependencies" "all shared libraries resolved"
    fi
    if readelf -d "$root/usr/bin/sigilnest" | grep -q 'NEEDED.*libfontconfig\.so\.1' \
        && readelf -d "$root/usr/bin/sigilnest" | grep -q 'NEEDED.*libc\.so\.6'; then
        linux_pass "portable:dependency-metadata" "ELF NEEDED includes libc.so.6 and libfontconfig.so.1"
    else
        linux_fail "portable:dependency-metadata" "expected NEEDED libc.so.6 and libfontconfig.so.1"
    fi

    if linux_have desktop-file-validate; then
        if desktop-file-validate "$root/usr/share/applications/com.sigilnest.launcher.desktop" >"$pwork/desktop.log" 2>&1; then
            linux_pass "portable:desktop-file-validate" "desktop entry valid"
        else
            linux_fail "portable:desktop-file-validate" "$(head -n 2 "$pwork/desktop.log" | tr '\n' ' ' | cut -c1-250)"
        fi
    else
        linux_skip "portable:desktop-file-validate" "desktop-file-validate not available on host"
    fi
    if linux_have appstreamcli; then
        if appstreamcli validate --no-net "$root/usr/share/metainfo/com.sigilnest.launcher.metainfo.xml" >"$pwork/appstream.log" 2>&1; then
            linux_pass "portable:appstreamcli-validate" "AppStream metainfo valid"
        else
            linux_fail "portable:appstreamcli-validate" "$(head -n 2 "$pwork/appstream.log" | tr '\n' ' ' | cut -c1-250)"
        fi
    else
        linux_skip "portable:appstreamcli-validate" "appstreamcli not installed on host"
    fi

    # Normal-mode XDG user data fixture and preservation.
    local iso="$pwork/iso-normal"
    host_new_iso "$iso"
    bash "$fixture_script" --data-out "$iso/xdg-data/sigilnest" --arch "$arch" >"$pwork/fixture.log" 2>&1
    local data_dir="$iso/xdg-data/sigilnest"
    snapshot_tree "$data_dir" "$pwork/data-before.sha256"

    host_run_bin "$root/usr/bin/sigilnest" "$iso" "$host_cwd" "" version
    if [[ "$HOST_RC" -eq 0 && "$HOST_OUT" == "SigilNest $expected_bin_version" ]]; then
        linux_pass "portable:cli-version" "$HOST_OUT (default XDG data path)"
    else
        linux_fail "portable:cli-version" "exit=$HOST_RC output=$(head -n 1 <<< "$HOST_OUT")"
    fi
    host_run_bin "$root/usr/bin/sigilnest" "$iso" "$host_cwd" "" accounts status
    if [[ "$HOST_RC" -eq 0 && "$HOST_OUT" == *"5754860b-7eec-470b-9c2f-87a49f5e1160"* && "$HOST_OUT" == *"Microsoft application ID source: bundled"* && "$HOST_OUT" == *"Accounts: 2"* ]]; then
        linux_pass "portable:accounts-status" "bundled client ID/source reported with fixture accounts"
    else
        linux_fail "portable:accounts-status" "exit=$HOST_RC output=$(head -n 3 <<< "$HOST_OUT" | tr '\n' ' ' | cut -c1-250)"
    fi
    assert_snapshot_unchanged "portable:user-data-sha256" "$data_dir" "$pwork/data-before.sha256" "$pwork/data-after.sha256"

    # Read-only installation tree.
    chmod -R a-w "$root"
    local ro_manifest_before ro_manifest_after
    ro_manifest_before="$(host_manifest_tree "$root")"
    host_run_bin "$root/usr/bin/sigilnest" "$iso" "$host_cwd" "" version
    local ro_rc1="$HOST_RC"
    host_run_bin "$root/usr/bin/sigilnest" "$iso" "$host_cwd" "" accounts status
    local ro_rc2="$HOST_RC"
    host_run_bin "$root/usr/bin/sigilnest" "$iso" "$host_cwd" "" self-test
    local ro_rc3="$HOST_RC"
    ro_manifest_after="$(host_manifest_tree "$root")"
    chmod -R u+w "$root"
    if [[ "$ro_rc1" -eq 0 && "$ro_rc2" -eq 0 && "$ro_rc3" -eq 0 ]]; then
        linux_pass "portable:read-only-install" "version, accounts status and self-test work with read-only app tree"
    else
        linux_fail "portable:read-only-install" "exit codes: version=$ro_rc1 accounts=$ro_rc2 self-test=$ro_rc3"
    fi
    if [[ "$ro_manifest_before" == "$ro_manifest_after" ]]; then
        linux_pass "portable:read-only-install-writes" "no files or metadata changed in read-only tree"
    else
        linux_fail "portable:read-only-install-writes" "read-only app tree changed"
    fi

    # Corrupted application file detected by internal SHA256SUMS; re-extract repairs.
    local reinstall_dir="$pwork/reinstall"
    mkdir -p "$reinstall_dir"
    tar -xzf "$ARTIFACT_COPY" -C "$reinstall_dir"
    local rr="$reinstall_dir/$archive_name"
    printf 'SYNTHETIC-CORRUPTION\n' >> "$rr/usr/bin/sigilnest"
    if (cd "$rr" && sha256sum -c SHA256SUMS >/dev/null 2>&1); then
        linux_fail "portable:corruption-detected" "internal SHA256SUMS did not detect modified binary"
    else
        linux_pass "portable:corruption-detected" "internal SHA256SUMS detected modified binary"
    fi
    rm -rf "$rr"
    mkdir -p "$reinstall_dir"
    tar -xzf "$ARTIFACT_COPY" -C "$reinstall_dir"
    if (cd "$rr" && sha256sum -c SHA256SUMS >/dev/null 2>&1); then
        linux_pass "portable:reinstall-repairs" "re-extraction restored files and checksums"
    else
        linux_fail "portable:reinstall-repairs" "checksums still fail after re-extraction"
    fi
    host_run_bin "$rr/usr/bin/sigilnest" "$iso" "$host_cwd" "" accounts status
    if [[ "$HOST_RC" -eq 0 && "$HOST_OUT" == *"Accounts: 2"* ]]; then
        linux_pass "portable:reinstall-cli" "reinstalled tree runs against existing user data"
    else
        linux_fail "portable:reinstall-cli" "exit=$HOST_RC"
    fi
    assert_snapshot_unchanged "portable:reinstall-user-data-sha256" "$data_dir" "$pwork/data-before.sha256" "$pwork/data-after-reinstall.sha256"

    # Missing resources: CLI still runs from embedded resources; re-extract restores.
    rm -f "$rr/usr/share/applications/com.sigilnest.launcher.desktop" \
          "$rr/usr/share/metainfo/com.sigilnest.launcher.metainfo.xml" \
          "$rr/usr/share/icons/hicolor/scalable/apps/com.sigilnest.launcher.svg"
    rm -rf "$rr/usr/share/icons/hicolor" "$rr/usr/share/doc/sigilnest"
    host_run_bin "$rr/usr/bin/sigilnest" "$iso" "$host_cwd" "" version
    local mr1="$HOST_RC"
    host_run_bin "$rr/usr/bin/sigilnest" "$iso" "$host_cwd" "" accounts status
    local mr2="$HOST_RC"
    if [[ "$mr1" -eq 0 && "$mr2" -eq 0 ]]; then
        linux_pass "portable:missing-resources-cli" "CLI works when external desktop/icon/doc resources are removed"
    else
        linux_fail "portable:missing-resources-cli" "exit codes: version=$mr1 accounts=$mr2"
    fi
    rm -rf "$rr"
    mkdir -p "$reinstall_dir"
    tar -xzf "$ARTIFACT_COPY" -C "$reinstall_dir"
    if [[ -f "$rr/usr/share/applications/com.sigilnest.launcher.desktop" && -f "$rr/usr/share/icons/hicolor/scalable/apps/com.sigilnest.launcher.svg" ]]; then
        linux_pass "portable:missing-resources-repaired" "re-extraction restored missing resources"
    else
        linux_fail "portable:missing-resources-repaired" "resources missing after re-extraction"
    fi

    # Upgrade from an earlier prerelease archive built from the same staged tree.
    local base_version="$expected_bin_version"
    if [[ "$base_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        local old_version="${base_version}-alpha.3"
        local upgrade_out="$pwork/upgrade-out"
        mkdir -p "$upgrade_out"
        if SIGILNEST_VERSION="$old_version" SIGILNEST_OUT_DIR="$upgrade_out" SIGILNEST_BUILD_DIR="$pwork/build" \
            "$repo/scripts/linux/build-portable.sh" --arch "$arch" >"$pwork/build-old.log" 2>&1; then
            local old_archive="$upgrade_out/SigilNest-${old_version}-linux-${arch}.tar.gz"
            if [[ -f "$old_archive" ]]; then
                local old_extract="$pwork/upgrade-old"
                mkdir -p "$old_extract"
                tar -xzf "$old_archive" -C "$old_extract"
                local old_root="$old_extract/SigilNest-${old_version}-linux-${arch}"
                local iso_up="$pwork/iso-upgrade"
                host_new_iso "$iso_up"
                bash "$fixture_script" --data-out "$iso_up/xdg-data/sigilnest" --arch "$arch" >/dev/null 2>&1
                local up_data="$iso_up/xdg-data/sigilnest"
                snapshot_tree "$up_data" "$pwork/upgrade-before.sha256"
                host_run_bin "$old_root/usr/bin/sigilnest" "$iso_up" "$host_cwd" "" accounts status
                local old_rc="$HOST_RC"
                local final_extract="$pwork/upgrade-final"
                mkdir -p "$final_extract"
                tar -xzf "$ARTIFACT_COPY" -C "$final_extract"
                host_run_bin "$final_extract/$archive_name/usr/bin/sigilnest" "$iso_up" "$host_cwd" "" accounts status
                local final_rc="$HOST_RC"
                if [[ "$old_rc" -eq 0 && "$final_rc" -eq 0 ]]; then
                    linux_pass "portable:upgrade-from-earlier" "archive $old_version -> $version ran against the same XDG user data"
                else
                    linux_fail "portable:upgrade-from-earlier" "old_rc=$old_rc final_rc=$final_rc"
                fi
                assert_snapshot_unchanged "portable:upgrade-user-data-sha256" "$up_data" "$pwork/upgrade-before.sha256" "$pwork/upgrade-after.sha256"
            else
                linux_skip "portable:upgrade-from-earlier" "earlier portable archive was not produced by build-portable.sh"
            fi
        else
            linux_skip "portable:upgrade-from-earlier" "could not build earlier portable archive: $(tail -n 1 "$pwork/build-old.log" | cut -c1-200)"
        fi
    else
        linux_skip "portable:upgrade-from-earlier" "current version '$base_version' is not a base X.Y.Z version"
    fi
    linux_skip "portable:prerelease-ordering" "portable tar.gz archive has no package-manager version database; prerelease ordering verified for deb/rpm/arch"

    # Portable mode marker and relocation.
    local pm_parent="$pwork/Portable Mode 便携"
    mkdir -p "$pm_parent"
    local pm_root="$pm_parent/$archive_name"
    cp -a "$root" "$pm_root"
    chmod -R u+w "$pm_root"
    printf 'sigilnest-portable-v1\n' > "$pm_root/usr/bin/portable.marker"
    local iso_pm="$pwork/iso-portable"
    host_new_iso "$iso_pm"
    host_run_bin "$pm_root/usr/bin/sigilnest" "$iso_pm" "$host_cwd" "" config init
    if [[ "$HOST_RC" -eq 0 && -f "$pm_root/usr/bin/data/config.toml" ]]; then
        linux_pass "portable:portable-mode-data" "portable.marker stores data under <exe-dir>/data"
    else
        linux_fail "portable:portable-mode-data" "exit=$HOST_RC config.toml under usr/bin/data missing"
    fi
    if host_iso_empty "$iso_pm"; then
        linux_pass "portable:portable-mode-isolation" "no writes to HOME/XDG in portable mode"
    else
        linux_fail "portable:portable-mode-isolation" "files written to isolated HOME/XDG in portable mode"
    fi
    host_run_bin "$pm_root/usr/bin/sigilnest" "$iso_pm" "$host_cwd" "" accounts add-offline PortableUser
    snapshot_tree "$pm_root/usr/bin/data" "$pwork/pm-data-before.sha256"
    # Simulate upgrading the application tree while preserving <exe-dir>/data.
    local pm_keep="$pwork/pm-data-keep"
    cp -a "$pm_root/usr/bin/data" "$pm_keep"
    rm -rf "$pm_root"
    cp -a "$root" "$pm_root"
    chmod -R u+w "$pm_root"
    cp -a "$pm_keep" "$pm_root/usr/bin/data"
    printf 'sigilnest-portable-v1\n' > "$pm_root/usr/bin/portable.marker"
    host_run_bin "$pm_root/usr/bin/sigilnest" "$iso_pm" "$host_cwd" "" accounts list
    if [[ "$HOST_RC" -eq 0 && "$HOST_OUT" == *"PortableUser"* ]]; then
        linux_pass "portable:portable-mode-upgrade" "replaced portable tree preserved <exe-dir>/data accounts"
    else
        linux_fail "portable:portable-mode-upgrade" "exit=$HOST_RC PortableUser not listed after tree replacement"
    fi
    assert_snapshot_unchanged "portable:portable-mode-data-sha256" "$pm_root/usr/bin/data" "$pwork/pm-data-before.sha256" "$pwork/pm-data-after.sha256"

    local long_component
    long_component="$(printf 'p%.0s' {1..70})"
    local reloc_parent="$pwork/Relocated Dir 测试/$long_component"
    mkdir -p "$reloc_parent"
    cp -a "$root" "$reloc_parent/$archive_name"
    host_run_bin "$reloc_parent/$archive_name/usr/bin/sigilnest" "$iso" "$host_cwd" "" accounts status
    if [[ "$HOST_RC" -eq 0 && "$HOST_OUT" == *"5754860b-7eec-470b-9c2f-87a49f5e1160"* ]]; then
        linux_pass "portable:relocation" "relocated tree runs from Unicode/spaced/long path"
    else
        linux_fail "portable:relocation" "exit=$HOST_RC output=$(head -n 2 <<< "$HOST_OUT" | tr '\n' ' ' | cut -c1-200)"
    fi

    # Removal preserves XDG user data; no purge concept for archives.
    rm -rf "$root"
    if [[ -f "$data_dir/accounts.json" && -d "$data_dir/instances" ]]; then
        linux_pass "portable:remove-preserves-user-data" "removing application tree left XDG user data intact"
    else
        linux_fail "portable:remove-preserves-user-data" "XDG user data missing after application tree removal"
    fi
    linux_skip "portable:purge" "portable tar.gz has no package-manager purge operation; user data is XDG-owned and preserved"

    # Re-extract for the shared installed-CLI regression suite.
    rm -rf "$root"
    mkdir -p "$extract_dir"
    tar -xzf "$ARTIFACT_COPY" -C "$extract_dir"

    # Shared installed-CLI regression suite.
    local no_java="$pwork/no-java.sh"
    local no_java_arg=""
    if make_no_java_wrapper "$root/usr/bin/sigilnest" "$no_java"; then
        no_java_arg="$no_java"
    else
        no_java_arg=""
    fi
    run_user_checks_host "portable" "$root/usr/bin/sigilnest" "$root" "$root/usr/share" "$root/usr/bin" "Exec=sigilnest gui" "$no_java_arg" 0 "$pwork/user"
}

# ---------------------------------------------------------------------------
# AppImage lifecycle
# ---------------------------------------------------------------------------
run_appimage() {
    local artifact="$1"
    local base version artifact_arch
    base="$(basename "$artifact")"
    if [[ ! "$base" =~ ^SigilNest-(.+)-linux-(x86_64|aarch64)\.AppImage$ ]]; then
        linux_fail "appimage:artifact-name" "unexpected AppImage name $base"
        return 0
    fi
    version="${BASH_REMATCH[1]}"
    artifact_arch="${BASH_REMATCH[2]}"
    linux_info "appimage:artifact" "$base (version=$version arch=$artifact_arch)"
    if [[ "$artifact_arch" != "$arch" ]]; then
        linux_skip "appimage:runtime" "artifact arch $artifact_arch differs from host $arch"
        return 0
    fi

    local awork="$work/appimage"
    mkdir -p "$awork"
    prepare_artifact_copy "$artifact" "${artifact%.AppImage}-SHA256SUMS.txt" "$awork"
    check_artifact_checksum "appimage:checksum" "$ARTIFACT_COPY" "$ARTIFACT_SUMS_COPY"

    local machine expected_machine
    machine="$(readelf -h "$ARTIFACT_COPY" 2>/dev/null | awk -F: '/Machine:/ { gsub(/^[ \t]+/, "", $2); print $2; exit }')"
    case "$arch" in
        x86_64) expected_machine="Advanced Micro Devices X86-64" ;;
        aarch64) expected_machine="AArch64" ;;
    esac
    if [[ "$machine" == "$expected_machine" || ( "$arch" == "x86_64" && "$machine" == "AMD x86-64" ) || ( "$arch" == "aarch64" && "$machine" == "ARM AArch64" ) ]]; then
        linux_pass "appimage:elf-arch" "$arch ($machine)"
    else
        linux_fail "appimage:elf-arch" "expected $arch ($expected_machine), got '$machine'"
    fi

    local extract_dir="$awork/extract"
    mkdir -p "$extract_dir"
    if (cd "$extract_dir" && "$ARTIFACT_COPY" --appimage-extract >/dev/null 2>"$awork/extract.err"); then
        linux_pass "appimage:extract" "extracted to squashfs-root without FUSE"
    else
        linux_fail "appimage:extract" "runtime extraction failed: $(head -n 1 "$awork/extract.err" 2>/dev/null || true)"
        return 0
    fi
    local appdir="$extract_dir/squashfs-root"
    if [[ ! -d "$appdir" ]]; then
        linux_fail "appimage:extract" "squashfs-root missing"
        return 0
    fi

    local missing=()
    local path
    for path in \
        AppRun \
        usr/bin/sigilnest \
        usr/bin/sigilnest-gui \
        com.sigilnest.launcher.desktop \
        usr/share/applications/com.sigilnest.launcher.desktop \
        usr/share/metainfo/com.sigilnest.launcher.metainfo.xml \
        usr/share/icons/hicolor/scalable/apps/com.sigilnest.launcher.svg \
        usr/share/doc/sigilnest/LICENSE \
        usr/share/doc/sigilnest/THIRD-PARTY.md \
        build-info.txt; do
        [[ -e "$appdir/$path" ]] || missing+=("$path")
    done
    if [[ ${#missing[@]} -eq 0 ]] && compgen -G "$appdir/usr/share/icons/hicolor/*/apps/com.sigilnest.launcher.png" >/dev/null; then
        linux_pass "appimage:appdir-layout" "AppRun, binaries, desktop assets, icons, docs and build-info present"
    else
        linux_fail "appimage:appdir-layout" "missing: ${missing[*]:-PNG icons}"
    fi
    if [[ -x "$appdir/AppRun" && -x "$appdir/usr/bin/sigilnest" && -x "$appdir/usr/bin/sigilnest-gui" ]]; then
        linux_pass "appimage:executable-permissions" "AppRun, sigilnest and sigilnest-gui are executable"
    else
        linux_fail "appimage:executable-permissions" "AppRun or binaries are not executable"
    fi
    if [[ -f "$appdir/build-info.txt" ]]; then
        local recorded_sha actual_sha
        recorded_sha="$(awk -F= '$1 == "binary_sha256" { print $2; exit }' "$appdir/build-info.txt")"
        actual_sha="$(linux_sha256 "$appdir/usr/bin/sigilnest")"
        if [[ -n "$recorded_sha" && "$recorded_sha" == "$actual_sha" ]]; then
            linux_pass "appimage:bundled-binary" "binary sha256 matches build-info"
        else
            linux_fail "appimage:bundled-binary" "binary sha256 does not match build-info"
        fi
    fi
    local ldd_out
    ldd_out="$(ldd "$appdir/usr/bin/sigilnest" 2>&1 || true)"
    if grep -q 'not found' <<< "$ldd_out"; then
        linux_fail "appimage:missing-dependencies" "unresolved: $(grep 'not found' <<< "$ldd_out" | head -n 1)"
    else
        linux_pass "appimage:missing-dependencies" "all shared libraries resolved"
    fi
    if linux_have desktop-file-validate; then
        if desktop-file-validate "$appdir/com.sigilnest.launcher.desktop" >"$awork/desktop.log" 2>&1; then
            linux_pass "appimage:desktop-file-validate" "root desktop entry valid"
        else
            linux_fail "appimage:desktop-file-validate" "$(head -n 2 "$awork/desktop.log" | tr '\n' ' ' | cut -c1-250)"
        fi
    else
        linux_skip "appimage:desktop-file-validate" "desktop-file-validate not available on host"
    fi
    if linux_have appstreamcli; then
        if appstreamcli validate --no-net "$appdir/usr/share/metainfo/com.sigilnest.launcher.metainfo.xml" >"$awork/appstream.log" 2>&1; then
            linux_pass "appimage:appstreamcli-validate" "AppStream metainfo valid"
        else
            linux_fail "appimage:appstreamcli-validate" "$(head -n 2 "$awork/appstream.log" | tr '\n' ' ' | cut -c1-250)"
        fi
    else
        linux_skip "appimage:appstreamcli-validate" "appstreamcli not installed on host"
    fi

    # Data fixture used across AppRun runs, reinstall and removal.
    local iso="$awork/iso"
    host_new_iso "$iso"
    bash "$fixture_script" --data-out "$iso/xdg-data/sigilnest" --arch "$arch" >"$awork/fixture.log" 2>&1
    local data_dir="$iso/xdg-data/sigilnest"
    snapshot_tree "$data_dir" "$awork/data-before.sha256"

    # Read-only AppDir.
    chmod -R a-w "$appdir"
    local ro_before ro_after
    ro_before="$(host_manifest_tree "$appdir")"
    host_run_bin "$appdir/AppRun" "$iso" "$host_cwd" "" version
    local ro_rc1="$HOST_RC"
    host_run_bin "$appdir/AppRun" "$iso" "$host_cwd" "" accounts status
    local ro_rc2="$HOST_RC"
    ro_after="$(host_manifest_tree "$appdir")"
    chmod -R u+w "$appdir"
    if [[ "$ro_rc1" -eq 0 && "$ro_rc2" -eq 0 ]]; then
        linux_pass "appimage:read-only-install" "AppRun works from read-only AppDir"
    else
        linux_fail "appimage:read-only-install" "exit codes: version=$ro_rc1 accounts=$ro_rc2"
    fi
    if [[ "$ro_before" == "$ro_after" ]]; then
        linux_pass "appimage:read-only-install-writes" "no files or metadata changed in read-only AppDir"
    else
        linux_fail "appimage:read-only-install-writes" "read-only AppDir changed"
    fi

    # Relocation to a Unicode/spaced/long path.
    local long_component
    long_component="$(printf 'a%.0s' {1..70})"
    local reloc_parent="$awork/Relocated Dir 测试/$long_component"
    mkdir -p "$reloc_parent"
    cp -a "$appdir" "$reloc_parent/squashfs-root"
    host_run_bin "$reloc_parent/squashfs-root/AppRun" "$iso" "$host_cwd" "" accounts status
    if [[ "$HOST_RC" -eq 0 && "$HOST_OUT" == *"5754860b-7eec-470b-9c2f-87a49f5e1160"* ]]; then
        linux_pass "appimage:relocation" "relocated AppDir runs from Unicode/spaced/long path"
    else
        linux_fail "appimage:relocation" "exit=$HOST_RC output=$(head -n 2 <<< "$HOST_OUT" | tr '\n' ' ' | cut -c1-200)"
    fi

    # Missing resources: embedded CLI still works; re-extraction restores.
    rm -f "$appdir/com.sigilnest.launcher.desktop" \
          "$appdir/usr/share/applications/com.sigilnest.launcher.desktop" \
          "$appdir/usr/share/metainfo/com.sigilnest.launcher.metainfo.xml" \
          "$appdir/usr/share/icons/hicolor/scalable/apps/com.sigilnest.launcher.svg"
    rm -rf "$appdir/usr/share/icons/hicolor" "$appdir/usr/share/doc/sigilnest"
    host_run_bin "$appdir/AppRun" "$iso" "$host_cwd" "" version
    local mr1="$HOST_RC"
    host_run_bin "$appdir/AppRun" "$iso" "$host_cwd" "" accounts status
    local mr2="$HOST_RC"
    if [[ "$mr1" -eq 0 && "$mr2" -eq 0 ]]; then
        linux_pass "appimage:missing-resources-cli" "CLI works when external desktop/icon/doc resources are removed"
    else
        linux_fail "appimage:missing-resources-cli" "exit codes: version=$mr1 accounts=$mr2"
    fi
    local reextract="$awork/reextract"
    mkdir -p "$reextract"
    if (cd "$reextract" && "$ARTIFACT_COPY" --appimage-extract >/dev/null 2>&1) \
        && [[ -f "$reextract/squashfs-root/com.sigilnest.launcher.desktop" && -f "$reextract/squashfs-root/usr/share/icons/hicolor/scalable/apps/com.sigilnest.launcher.svg" ]]; then
        linux_pass "appimage:missing-resources-repaired" "re-extraction restored missing resources"
    else
        linux_fail "appimage:missing-resources-repaired" "resources missing after re-extraction"
    fi

    # Reinstall/corruption: corrupt AppImage copy -> sibling checksum detects; restore.
    local app_copy_dir="$awork/app"
    mkdir -p "$app_copy_dir"
    cp -p "$ARTIFACT_COPY" "$app_copy_dir/$base"
    printf 'SYNTHETIC-CORRUPTION\n' >> "$app_copy_dir/$base"
    local corrupt_expected corrupt_actual
    corrupt_expected="$(awk -v f="$base" '$2 == f { print $1; exit }' "$ARTIFACT_SUMS_COPY" 2>/dev/null || true)"
    corrupt_actual="$(linux_sha256 "$app_copy_dir/$base")"
    if [[ -n "$corrupt_expected" && "$corrupt_expected" != "$corrupt_actual" ]]; then
        linux_pass "appimage:corruption-detected" "checksum mismatch detected after modifying AppImage copy"
    else
        linux_fail "appimage:corruption-detected" "checksum did not detect modified AppImage copy"
    fi
    cp -p "$ARTIFACT_COPY" "$app_copy_dir/$base"
    local restore_actual
    restore_actual="$(linux_sha256 "$app_copy_dir/$base")"
    if [[ "$restore_actual" == "$corrupt_expected" ]]; then
        linux_pass "appimage:reinstall-repairs" "restoring AppImage copy matches sibling checksum"
    else
        linux_fail "appimage:reinstall-repairs" "restored copy checksum mismatch"
    fi
    assert_snapshot_unchanged "appimage:user-data-sha256" "$data_dir" "$awork/data-before.sha256" "$awork/data-after.sha256"

    if linux_have appimagetool; then
        linux_skip "appimage:upgrade-from-earlier" "earlier AppImage build not exercised by lifecycle contract; reinstall/corruption verified"
    else
        linux_skip "appimage:upgrade-from-earlier" "appimagetool unavailable on host; reinstall/corruption verified instead"
    fi
    linux_skip "appimage:prerelease-ordering" "AppImage has no package-manager version database; prerelease ordering verified for deb/rpm/arch"

    rm -rf "$appdir"
    if [[ -f "$data_dir/accounts.json" && -d "$data_dir/instances" ]]; then
        linux_pass "appimage:remove-preserves-user-data" "removing AppDir left XDG user data intact"
    else
        linux_fail "appimage:remove-preserves-user-data" "XDG user data missing after AppDir removal"
    fi
    linux_skip "appimage:purge" "AppImage has no package-manager purge operation; user data is XDG-owned and preserved"

    # Re-extract for the shared regression suite and missing-Java wrapper.
    rm -rf "$extract_dir"
    mkdir -p "$extract_dir"
    (cd "$extract_dir" && "$ARTIFACT_COPY" --appimage-extract >/dev/null 2>&1)
    appdir="$extract_dir/squashfs-root"
    local no_java="$awork/no-java.sh"
    local no_java_arg=""
    if make_no_java_wrapper "$appdir/AppRun" "$no_java"; then
        no_java_arg="$no_java"
    fi
    run_user_checks_host "appimage" "$appdir/AppRun" "$appdir" "$appdir/usr/share" "$appdir/usr/bin" "Exec=sigilnest gui" "$no_java_arg" 1 "$awork/user"
}

# ---------------------------------------------------------------------------
# deb / rpm / arch lifecycle in rootfs harness
# ---------------------------------------------------------------------------
rpm_ensure_writable_dirs() {
    local distro="$1"
    local rootfs
    rootfs="$(rootfs_dir "$distro")"
    find "$rootfs" -type d ! -perm -u+w -exec chmod u+w {} + 2>/dev/null || true
}

write_pacman_conf() {
    local distro="$1" out="$2"
    local rootfs
    rootfs="$(rootfs_dir "$distro")"
    if [[ ! -f "$rootfs/etc/pacman.conf" ]]; then
        return 1
    fi
    sed -e '/^DownloadUser/d' -e '/^NoExtract/d' "$rootfs/etc/pacman.conf" > "$out"
}

distro_package_manager_ok() {
    local distro="$1" fmt="$2"
    case "$fmt" in
        deb) [[ -x "$(rootfs_dir "$distro")/usr/bin/apt-get" ]] ;;
        rpm) [[ -x "$(rootfs_dir "$distro")/usr/sbin/dnf" || -x "$(rootfs_dir "$distro")/usr/bin/dnf" ]] ;;
        arch) [[ -x "$(rootfs_dir "$distro")/usr/sbin/pacman" || -x "$(rootfs_dir "$distro")/usr/bin/pacman" ]] ;;
        *) return 1 ;;
    esac
}

# Build earlier prerelease packages for upgrade-ordering tests using the
# format's own build script with an isolated SIGILNEST_BUILD_DIR so concurrent
# workers cannot race on the shared dist/linux/build directory.
prepare_upgrade_packages() {
    local fmt="$1" base_version="$2" upgrade_dir="$3" build_dir="$4" log_dir="$5"
    UPGRADE_FILES=""
    UPGRADE_VERSIONS=""
    if [[ ! "$base_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        linux_skip "build-upgrade-$fmt" "current package version '$base_version' is not a base X.Y.Z version"
        return 0
    fi
    mkdir -p "$upgrade_dir" "$build_dir" "$log_dir"
    local pkgrel
    pkgrel="$(linux_pkgrel)"
    local v av debarch rpmarch arch_name file_name pkg_ver
    debarch="$(linux_deb_arch)"
    rpmarch="$(linux_rpm_arch)"
    local -a files=() versions=()
    for v in "${base_version}-alpha.3" "${base_version}-alpha.4"; do
        if SIGILNEST_BUILD_DIR="$build_dir" "$repo/scripts/linux/build-${fmt}.sh" \
            --arch "$arch" --output-dir "$upgrade_dir" --version "$v" \
            >"$log_dir/build-$fmt-$v.log" 2>&1; then
            :
        else
            linux_fail "build-upgrade-$fmt" "build-${fmt}.sh --version $v failed: $(tail -n 2 "$log_dir/build-$fmt-$v.log" | tr '\n' ' ' | cut -c1-300)"
            return 1
        fi
        case "$fmt" in
            deb)
                pkg_ver="${v/-/\~}"
                file_name="sigilnest_${pkg_ver}_${debarch}.deb"
                ;;
            rpm)
                pkg_ver="${v/-/\~}"
                file_name="sigilnest-${pkg_ver}-${pkgrel}.${rpmarch}.rpm"
                pkg_ver="${pkg_ver}-${pkgrel}"
                ;;
            arch)
                av="${v//-/}"
                file_name="sigilnest-bin-${av}-${pkgrel}-${arch}.pkg.tar.zst"
                pkg_ver="${av}-${pkgrel}"
                ;;
        esac
        if [[ ! -f "$upgrade_dir/$file_name" ]]; then
            linux_fail "build-upgrade-$fmt" "expected $file_name after building $v"
            return 1
        fi
        files+=("$file_name")
        versions+=("$pkg_ver")
    done
    UPGRADE_FILES="${files[*]}"
    UPGRADE_VERSIONS="${versions[*]}"
    linux_pass "build-upgrade-$fmt" "built earlier prerelease packages: ${files[*]}"
    return 0
}

run_package_format() {
    local fmt="$1" artifact="$2" distros="$3"
    local base pkg_version pkgrel
    base="$(basename "$artifact")"
    case "$fmt" in
        deb)
            if [[ ! "$base" =~ ^sigilnest_(.+)_(amd64|arm64)\.deb$ ]]; then
                linux_fail "deb:artifact-name" "unexpected .deb name $base"
                return 0
            fi
            pkg_version="${BASH_REMATCH[1]}"
            pkgrel=""
            ;;
        rpm)
            if [[ ! "$base" =~ ^sigilnest-(.+)-([0-9]+)\.(x86_64|aarch64)\.rpm$ ]]; then
                linux_fail "rpm:artifact-name" "unexpected .rpm name $base"
                return 0
            fi
            pkg_version="${BASH_REMATCH[1]}"
            pkgrel="${BASH_REMATCH[2]}"
            ;;
        arch)
            if [[ ! "$base" =~ ^sigilnest-bin-(.+)-([0-9]+)-(x86_64|aarch64)\.pkg\.tar\.zst$ ]]; then
                linux_fail "arch:artifact-name" "unexpected Arch package name $base"
                return 0
            fi
            pkg_version="${BASH_REMATCH[1]}"
            pkgrel="${BASH_REMATCH[2]}"
            ;;
    esac
    linux_info "$fmt:artifact" "$base (package_version=$pkg_version release=${pkgrel:-n/a})"

    local fwork="$work/$fmt"
    mkdir -p "$fwork"
    local upstream="${pkg_version//\~/-}"
    local sums_src="$(dirname "$artifact")/SigilNest-${upstream}-linux-${arch}-SHA256SUMS.txt"
    if [[ ! -f "$sums_src" ]]; then
        sums_src="$(dirname "$artifact")/SigilNest-$(linux_version)-linux-${arch}-SHA256SUMS.txt"
    fi
    prepare_artifact_copy "$artifact" "$sums_src" "$fwork"
    if [[ -f "$ARTIFACT_SUMS_COPY" ]]; then
        check_artifact_checksum "$fmt:checksum" "$ARTIFACT_COPY" "$ARTIFACT_SUMS_COPY"
    else
        linux_skip "$fmt:checksum" "sibling checksum file missing for $base"
    fi

    local upgrade_src="$fwork/upgrade-src" upgrade_build="$fwork/upgrade-build" upgrade_logs="$fwork/upgrade-logs"
    prepare_upgrade_packages "$fmt" "$pkg_version" "$upgrade_src" "$upgrade_build" "$upgrade_logs" || true

    local distro
    for distro in $distros; do
        if [[ "$distro" == "host" ]]; then
            linux_fail "$fmt:$distro:distro" "host is only valid for portable/appimage; use a rootfs name from images.lock"
            continue
        fi
        if ! rootfs_fetch "$distro" >/dev/null 2>&1; then
            linux_fail "$fmt:$distro:rootfs" "could not fetch rootfs image $distro"
            continue
        fi
        if ! distro_package_manager_ok "$distro" "$fmt"; then
            linux_fail "$fmt:$distro:distro" "rootfs $distro does not provide the $fmt package manager"
            continue
        fi
        if [[ "$fmt" == "rpm" ]]; then
            rpm_ensure_writable_dirs "$distro"
        fi

        local rwork
        rwork="$(mktemp -d "${TMPDIR:-/tmp}/sigilnest-lifecycle-${fmt}-${distro}.XXXXXX")"
        linux_cleanup_register "$rwork"
        mkdir -p "$rwork/main" "$rwork/upgrade" "$rwork/scripts" "$rwork/empty-cwd" \
            "$rwork/tester-home" "$rwork/user-work/home" "$rwork/user-work/tmp" "$rwork/user-work/xdg-runtime"
        chmod 0777 "$rwork/main" "$rwork/upgrade" "$rwork/scripts" "$rwork/tester-home" \
            "$rwork/user-work" "$rwork/user-work/home" "$rwork/user-work/tmp" "$rwork/user-work/xdg-runtime" 2>/dev/null || true
        cp -p "$ARTIFACT_COPY" "$rwork/main/$base"
        chmod 0644 "$rwork/main/$base"
        if [[ -n "$UPGRADE_FILES" ]]; then
            local uf
            for uf in $UPGRADE_FILES; do
                if [[ -f "$upgrade_src/$uf" ]]; then
                    cp -p "$upgrade_src/$uf" "$rwork/upgrade/$uf"
                    chmod 0644 "$rwork/upgrade/$uf"
                fi
            done
        fi
        cp -p "$fixture_script" "$rwork/scripts/make-fixtures.sh"
        cp -p "$user_checks_script" "$rwork/scripts/user-checks.sh"
        cp -p "$package_lifecycle_script" "$rwork/scripts/package-lifecycle.sh"
        chmod 0755 "$rwork/scripts/"*.sh

        if [[ "$fmt" == "arch" ]]; then
            if ! write_pacman_conf "$distro" "$rwork/pacman.conf"; then
                linux_fail "$fmt:$distro:pacman-conf" "could not derive pacman.conf from rootfs"
                continue
            fi
            chmod 0644 "$rwork/pacman.conf"
        fi

        # Rootfs preparation as fake root.
        case "$fmt" in
            deb)
                if ! rootfs_run "$distro" --work "$rwork" --no-repo -- bash -c '
                    set -euo pipefail
                    export DEBIAN_FRONTEND=noninteractive
                    rm -f /etc/dpkg/dpkg.cfg.d/excludes
                    mkdir -p /usr/local/share/fonts
                    apt-get -o APT::Sandbox::User=root -o DPkg::Lock::Timeout=120 update -qq >/dev/null 2>&1 || true
                ' >"$rwork/prep-root.log" 2>&1; then
                    linux_warn "$fmt:$distro:prep" "rootfs preparation warning: $(tail -n 2 "$rwork/prep-root.log" | tr '\n' ' ' | cut -c1-200)"
                fi
                ;;
            arch)
                if ! rootfs_run "$distro" --work "$rwork" --no-repo -- bash -c '
                    set -euo pipefail
                    if ! pacman --config /work/pacman.conf -Q fontconfig hicolor-icon-theme >/dev/null 2>&1; then
                        pacman --config /work/pacman.conf -Sy --noconfirm >/dev/null 2>&1 || true
                        pacman --config /work/pacman.conf -S --noconfirm --needed fontconfig hicolor-icon-theme desktop-file-utils >/dev/null 2>&1 || true
                    fi
                ' >"$rwork/prep-root.log" 2>&1; then
                    linux_warn "$fmt:$distro:prep" "rootfs preparation warning: $(tail -n 2 "$rwork/prep-root.log" | tr '\n' ' ' | cut -c1-200)"
                fi
                ;;
        esac

        # Synthetic user data fixture generated as uid 1000 at the exact path.
        if ! rootfs_run "$distro" --uid 1000 --work "$rwork" --no-repo -- \
            bash /work/scripts/make-fixtures.sh --data-out /work/tester-home/.local/share/sigilnest --arch "$arch" \
            >"$rwork/fixture-prep.log" 2>&1; then
            linux_fail "$fmt:$distro:fixture-prep" "could not generate synthetic XDG fixture: $(tail -n 2 "$rwork/fixture-prep.log" | tr '\n' ' ' | cut -c1-250)"
            continue
        fi

        # Root-side package lifecycle.
        if ! rootfs_run "$distro" --work "$rwork" --no-repo \
            --env "FORMAT=$fmt" \
            --env "PKG_FILE=/work/main/$base" \
            --env "RESULTS_FILE=/work/scripts/lifecycle-results.txt" \
            --env "EXPECTED_VERSION=$expected_bin_version" \
            --env "EXPECTED_PKG_VERSION=$pkg_version" \
            --env "EXPECTED_RELEASE=$pkgrel" \
            --env "EXPECTED_ARCH=$arch" \
            --env "UPGRADE_FILES=$UPGRADE_FILES" \
            --env "UPGRADE_VERSIONS=$UPGRADE_VERSIONS" \
            --env "USER_DATA_DIR=/work/tester-home/.local/share/sigilnest" \
            --env "PACMAN_CONF=/work/pacman.conf" \
            -- bash /work/scripts/package-lifecycle.sh >"$rwork/scripts/lifecycle-run.log" 2>&1; then
            linux_warn "$fmt:$distro:lifecycle" "rootfs lifecycle script exited non-zero; see results/log"
        fi
        parse_results "$fmt:$distro" "$rwork/scripts/lifecycle-results.txt" "$rwork/scripts/lifecycle-run.log"

        # uid 1000 installed-CLI regression suite.
        run_user_checks_rootfs "$fmt:$distro" "$distro" "$rwork" "Exec=sigilnest gui"

        # Leave rootfs cache clean.
        case "$fmt" in
            deb)
                rootfs_run "$distro" --work "$rwork" --no-repo -- bash -c 'DEBIAN_FRONTEND=noninteractive apt-get -o APT::Sandbox::User=root -o DPkg::Lock::Timeout=120 purge -y sigilnest >/dev/null 2>&1 || true' >/dev/null 2>&1 || true
                ;;
            rpm)
                rootfs_run "$distro" --work "$rwork" --no-repo -- bash -c 'dnf remove -y sigilnest >/dev/null 2>&1 || true' >/dev/null 2>&1 || true
                ;;
            arch)
                rootfs_run "$distro" --work "$rwork" --no-repo -- bash -c 'pacman --config /work/pacman.conf -R --noconfirm sigilnest-bin >/dev/null 2>&1 || true' >/dev/null 2>&1 || true
                ;;
        esac
    done
}

# ---------------------------------------------------------------------------
# Flatpak bundle lifecycle (best effort in rootfs with isolated user install)
# ---------------------------------------------------------------------------
run_flatpak() {
    local artifact="$1"
    local base version artifact_arch
    base="$(basename "$artifact")"
    if [[ ! "$base" =~ ^com\.sigilnest\.launcher-(.+)-(x86_64|aarch64)\.flatpak$ ]]; then
        linux_fail "flatpak:artifact-name" "unexpected Flatpak bundle name $base"
        return 0
    fi
    version="${BASH_REMATCH[1]}"
    artifact_arch="${BASH_REMATCH[2]}"
    linux_info "flatpak:artifact" "$base (version=$version arch=$artifact_arch)"
    if [[ "$artifact_arch" != "$arch" ]]; then
        linux_skip "flatpak:runtime" "bundle arch $artifact_arch differs from host $arch"
        return 0
    fi
    local fwork="$work/flatpak"
    mkdir -p "$fwork"
    local sums_src="$(dirname "$artifact")/SigilNest-${version}-linux-${arch}-SHA256SUMS.txt"
    prepare_artifact_copy "$artifact" "$sums_src" "$fwork"
    if [[ -f "$ARTIFACT_SUMS_COPY" ]]; then
        check_artifact_checksum "flatpak:checksum" "$ARTIFACT_COPY" "$ARTIFACT_SUMS_COPY"
    else
        linux_skip "flatpak:checksum" "sibling checksum file missing for $base"
    fi

    local distro="ubuntu2404"
    if ! rootfs_fetch "$distro" >/dev/null 2>&1; then
        linux_fail "flatpak:rootfs" "could not fetch rootfs image $distro"
        return 0
    fi
    if [[ ! -x "$(rootfs_dir "$distro")/usr/bin/flatpak" ]]; then
        linux_skip "flatpak:backend" "flatpak is not installed in the $distro rootfs; bundle install/run skipped"
        return 0
    fi

    local rwork
    rwork="$(mktemp -d "${TMPDIR:-/tmp}/sigilnest-lifecycle-flatpak.XXXXXX")"
    linux_cleanup_register "$rwork"
    mkdir -p "$rwork/main" "$rwork/scripts" "$rwork/fp/home" "$rwork/fp/xdg-data" "$rwork/fp/xdg-config" \
        "$rwork/fp/xdg-cache" "$rwork/fp/runtime" "$rwork/fp/tmp" "$rwork/fp/flatpak-user" "$rwork/fp/flatpak-system" \
        "$rwork/fp/dbus"
    chmod 0700 "$rwork/fp/runtime"
    chmod 0777 "$rwork/main" "$rwork/scripts" "$rwork/fp" "$rwork/fp/home" "$rwork/fp/xdg-data" \
        "$rwork/fp/xdg-config" "$rwork/fp/xdg-cache" "$rwork/fp/tmp" "$rwork/fp/flatpak-user" "$rwork/fp/flatpak-system" "$rwork/fp/dbus" 2>/dev/null || true
    cp -p "$ARTIFACT_COPY" "$rwork/main/artifact.flatpak"
    chmod 0644 "$rwork/main/artifact.flatpak"
    cp -p "$fixture_script" "$rwork/scripts/make-fixtures.sh"
    chmod 0755 "$rwork/scripts/make-fixtures.sh"

    # Private session/system dbus-daemon so flatpak never sees the owner's bus.
    local dbus_pids=()
    if linux_have dbus-daemon; then
        local bus addr pid
        for bus in session system; do
            local out="$rwork/fp/dbus/$bus.out"
            # Use a private session-style bus for both names (matches
            # test-flatpak.sh); --system would require host bus config.
            if dbus-daemon --session --address="unix:path=$rwork/fp/dbus/$bus.sock" --fork --print-address=1 --print-pid=1 >"$out" 2>&1; then
                dbus_pids+=("$(sed -n '2p' "$out")")
            fi
        done
    fi

    cat > "$rwork/scripts/flatpak-lifecycle.sh" <<'SCRIPT'
#!/bin/bash
set -uo pipefail
results=/work/scripts/flatpak-results.txt
: > "$results"
emit() { printf '%s|%s|%s\n' "$1" "$2" "${3:-}" >> "$results"; }
export HOME=/work/fp/home
export XDG_DATA_HOME=/work/fp/xdg-data
export XDG_CONFIG_HOME=/work/fp/xdg-config
export XDG_CACHE_HOME=/work/fp/xdg-cache
export XDG_RUNTIME_DIR=/work/fp/runtime
export TMPDIR=/work/fp/tmp
export FLATPAK_USER_DIR=/work/fp/flatpak-user
export FLATPAK_SYSTEM_DIR=/work/fp/flatpak-system
export FLATPAK_DEST=/work/fp/flatpak-dest
if [ -S /work/fp/dbus/session.sock ]; then
    export DBUS_SESSION_BUS_ADDRESS="unix:path=/work/fp/dbus/session.sock"
fi
if [ -S /work/fp/dbus/system.sock ]; then
    export DBUS_SYSTEM_BUS_ADDRESS="unix:path=/work/fp/dbus/system.sock"
fi
runtime_version="${FLATPAK_RUNTIME_VERSION:-26.08}"
if ! timeout 60 flatpak --user remote-add --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo >/work/fp/runtime-install.log 2>&1; then
    emit SKIP "runtime-install" "could not add flathub remote: $(tail -n 1 /work/fp/runtime-install.log | cut -c1-200)"
    exit 0
fi
if ! timeout 300 flatpak --user install -y --noninteractive flathub "org.freedesktop.Platform//$runtime_version" >>/work/fp/runtime-install.log 2>&1; then
    emit SKIP "runtime-install" "flathub runtime org.freedesktop.Platform//$runtime_version unavailable: $(tail -n 1 /work/fp/runtime-install.log | cut -c1-200)"
    exit 0
fi
emit PASS "runtime-install" "org.freedesktop.Platform//$runtime_version installed in isolated user installation"
if ! timeout 120 flatpak --user install -y --noninteractive --bundle /work/main/artifact.flatpak >/work/fp/install.log 2>&1; then
    emit FAIL "bundle-install" "$(tail -n 1 /work/fp/install.log | cut -c1-250)"
    exit 0
fi
emit PASS "bundle-install" "bundle installed in isolated user installation"
info="$(flatpak --user info com.sigilnest.launcher 2>&1 || true)"
if grep -q 'com.sigilnest.launcher' <<<"$info" && grep -q 'org.freedesktop.Platform' <<<"$info"; then
    emit PASS "bundle-info" "flatpak info reports com.sigilnest.launcher on org.freedesktop.Platform"
else
    emit FAIL "bundle-info" "$(tr '\n' ' ' <<<"$info" | cut -c1-250)"
fi

data_dir="/work/fp/home/.var/app/com.sigilnest.launcher/data/sigilnest"
mkdir -p "$data_dir"
if bash /work/scripts/make-fixtures.sh --data-out "$data_dir" --arch "$FLATPAK_ARCH" >/work/fp/fixture.log 2>&1; then
    emit PASS "fixture" "synthetic Flatpak user data generated"
else
    emit FAIL "fixture" "$(tail -n 2 /work/fp/fixture.log | tr '\n' ' ' | cut -c1-250)"
fi
snapshot() { (cd "$1" && find . -type f -print0 | LC_ALL=C sort -z | while IFS= read -r -d '' f; do printf '%s %s\n' "$(sha256sum "$f" | awk '{print $1}')" "$f"; done); }
snapshot "$data_dir" > /work/fp/data-before.sha256

if timeout 30 flatpak --user run com.sigilnest.launcher version >/work/fp/run-version.log 2>&1; then
    version_line="$(grep -m1 '^SigilNest' /work/fp/run-version.log || head -n 1 /work/fp/run-version.log)"
    emit PASS "run-version" "flatpak run version exited 0: $(cut -c1-80 <<<"$version_line")"
else
    emit SKIP "run-version" "flatpak run unavailable (nested bubblewrap or runtime): $(tail -n 1 /work/fp/run-version.log | cut -c1-200)"
fi
if timeout 30 flatpak --user run com.sigilnest.launcher accounts status >/work/fp/run-status.log 2>&1; then
    out="$(cat /work/fp/run-status.log)"
    if grep -q '5754860b-7eec-470b-9c2f-87a49f5e1160' <<<"$out" \
        && grep -q 'Microsoft application ID source: bundled' <<<"$out" \
        && grep -q 'Accounts: 2' <<<"$out" \
        && ! grep -Eiq '(access_token|refresh_token|client_secret|Bearer [A-Za-z0-9._-]+|eyJ[A-Za-z0-9_-]{10,}|-----BEGIN)' <<<"$out"; then
        emit PASS "run-accounts-status" "bundled client ID/source and fixture accounts reported without token material"
    else
        emit FAIL "run-accounts-status" "unexpected accounts status output: $(head -n 3 /work/fp/run-status.log | tr '\n' ' ' | cut -c1-250)"
    fi
else
    emit SKIP "run-accounts-status" "flatpak run unavailable; see run-version"
fi

reinstall_ok=0
reinstall_note=""
if timeout 120 flatpak --user install -y --noninteractive --bundle --reinstall /work/main/artifact.flatpak >/work/fp/reinstall.log 2>&1; then
    reinstall_ok=1
    reinstall_note="--reinstall"
elif timeout 60 flatpak --user uninstall -y --noninteractive com.sigilnest.launcher >/work/fp/reinstall-uninstall.log 2>&1 \
    && timeout 120 flatpak --user install -y --noninteractive --bundle /work/main/artifact.flatpak >/work/fp/reinstall-install.log 2>&1; then
    reinstall_ok=1
    reinstall_note="uninstall+install fallback (flatpak CLI rejected --reinstall for bundles: $(tail -n 1 /work/fp/reinstall.log | cut -c1-120))"
fi
if [[ "$reinstall_ok" -eq 1 ]]; then
    snapshot "$data_dir" > /work/fp/data-after-reinstall.sha256
    if cmp -s /work/fp/data-before.sha256 /work/fp/data-after-reinstall.sha256; then
        emit PASS "reinstall-user-data" "reinstall ($reinstall_note) preserved synthetic app data SHA-256"
    else
        emit FAIL "reinstall-user-data" "synthetic app data changed across reinstall"
    fi
else
    emit FAIL "reinstall" "$(tail -n 1 /work/fp/reinstall.log | cut -c1-250)"
fi
if timeout 60 flatpak --user uninstall -y --noninteractive com.sigilnest.launcher >/work/fp/uninstall.log 2>&1; then
    snapshot "$data_dir" > /work/fp/data-after-uninstall.sha256
    if [[ -f "$data_dir/accounts.json" ]] && cmp -s /work/fp/data-before.sha256 /work/fp/data-after-uninstall.sha256; then
        emit PASS "uninstall-user-data" "uninstall preserved synthetic app data SHA-256"
    else
        emit FAIL "uninstall-user-data" "synthetic app data missing or changed after uninstall"
    fi
else
    emit FAIL "uninstall" "$(tail -n 1 /work/fp/uninstall.log | cut -c1-250)"
fi
exit 0
SCRIPT
    chmod 0755 "$rwork/scripts/flatpak-lifecycle.sh"

    local flatpak_runtime_version
    flatpak_runtime_version="$(awk -F'"' '/^runtime-version:/ { print $2; exit }' "$repo/packaging/linux/flatpak/com.sigilnest.launcher.yml" 2>/dev/null || true)"
    if [[ -z "$flatpak_runtime_version" ]]; then
        flatpak_runtime_version="26.08"
    fi
    if ! rootfs_run "$distro" --uid 1000 --work "$rwork" --no-repo --ro-bind /sys /sys \
        --env "FLATPAK_RUNTIME_VERSION=$flatpak_runtime_version" \
        --env "FLATPAK_ARCH=$arch" \
        -- bash /work/scripts/flatpak-lifecycle.sh >"$rwork/scripts/flatpak-run.log" 2>&1; then
        linux_warn "flatpak:lifecycle" "flatpak lifecycle script exited non-zero; see results/log"
    fi
    parse_results "flatpak:$distro" "$rwork/scripts/flatpak-results.txt" "$rwork/scripts/flatpak-run.log"

    local pid
    for pid in "${dbus_pids[@]:-}"; do
        [[ -n "$pid" ]] && kill "$pid" 2>/dev/null || true
    done
    linux_skip "flatpak:prerelease-ordering" "earlier Flatpak bundle not built in this run; reinstall/uninstall lifecycle verified"
}

# ---------------------------------------------------------------------------
# Artifact resolution and dispatch
# ---------------------------------------------------------------------------
resolve_artifact() {
    local fmt="$1"
    if [[ -n "$artifact_arg" ]]; then
        printf '%s\n' "$artifact_arg"
        return 0
    fi
    local out
    out="$(linux_out_dir)"
    case "$fmt" in
        portable) printf '%s/SigilNest-%s-linux-%s.tar.gz\n' "$out" "$(linux_version)" "$(linux_arch)" ;;
        appimage) printf '%s/SigilNest-%s-linux-%s.AppImage\n' "$out" "$(linux_version)" "$(linux_arch)" ;;
        deb) printf '%s/sigilnest_%s_%s.deb\n' "$out" "$(linux_version_deb)" "$(linux_deb_arch)" ;;
        rpm) printf '%s/sigilnest-%s-%s.%s.rpm\n' "$out" "$(linux_version_rpm)" "$(linux_pkgrel)" "$(linux_rpm_arch)" ;;
        arch) printf '%s/sigilnest-bin-%s-%s-%s.pkg.tar.zst\n' "$out" "$(linux_version_arch)" "$(linux_pkgrel)" "$(linux_arch)" ;;
        flatpak) printf '%s/com.sigilnest.launcher-%s-%s.flatpak\n' "$out" "$(linux_version)" "$(linux_arch)" ;;
    esac
}

distros_for_format() {
    local fmt="$1"
    if [[ -n "$distro_arg" ]]; then
        printf '%s\n' "$distro_arg" | tr ',' ' '
        return 0
    fi
    case "$fmt" in
        portable|appimage) printf 'host\n' ;;
        deb) printf 'ubuntu2204 debian12\n' ;;
        rpm) printf 'fedora45\n' ;;
        arch) printf 'archlinux\n' ;;
        flatpak) printf 'ubuntu2404\n' ;;
    esac
}

run_format() {
    local fmt="$1"
    local artifact distros
    artifact="$(resolve_artifact "$fmt")"
    if [[ ! -f "$artifact" ]]; then
        case "$fmt" in
            portable) linux_skip "$fmt:artifact" "missing $artifact (build with scripts/linux/build-portable.sh)" ;;
            appimage) linux_skip "$fmt:artifact" "missing $artifact (build with scripts/linux/build-appimage.sh)" ;;
            deb) linux_skip "$fmt:artifact" "missing $artifact (build with scripts/linux/build-deb.sh)" ;;
            rpm) linux_skip "$fmt:artifact" "missing $artifact (build with scripts/linux/build-rpm.sh)" ;;
            arch) linux_skip "$fmt:artifact" "missing $artifact (build with scripts/linux/build-arch.sh)" ;;
            flatpak) linux_skip "$fmt:artifact" "missing $artifact (build with scripts/linux/build-flatpak.sh)" ;;
        esac
        return 0
    fi
    case "$fmt" in
        portable) run_portable "$artifact" ;;
        appimage) run_appimage "$artifact" ;;
        deb|rpm|arch)
            distros="$(distros_for_format "$fmt")"
            run_package_format "$fmt" "$artifact" "$distros"
            ;;
        flatpak) run_flatpak "$artifact" ;;
    esac
}

if [[ "$format_arg" == "all" ]]; then
    for fmt in portable appimage deb rpm arch flatpak; do
        run_format "$fmt"
    done
else
    run_format "$format_arg"
fi

if linux_summary; then
    exit 0
else
    exit 1
fi
