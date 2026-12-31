#!/usr/bin/env bash
# Verify a SigilNest AppImage artifact.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/linux/common.sh
source "$script_dir/common.sh"

usage() {
    cat <<'EOF'
Usage: scripts/linux/test-appimage.sh [--artifact <path>] [--help]

Verifies a built SigilNest AppImage: checksum, ELF architecture, runtime
requirements, extraction, AppRun behavior (CLI forwarding, GUI, isolation,
relocation, Unicode/space paths, read-only directory), FUSE direct execution
and --appimage-extract-and-run fallback.

Options:
  --artifact <path>  AppImage to test (default: dist/linux/out for host arch)
  --help             Show this help
EOF
}

artifact=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --artifact) artifact="$2"; shift 2 ;;
        --artifact=*) artifact="${1#*=}"; shift ;;
        --help|-h) usage; exit 0 ;;
        *) linux_die "unknown argument" "$1 (use --help)" ;;
    esac
done

if [[ -z "$artifact" ]]; then
    artifact="$(linux_out_dir)/SigilNest-$(linux_version)-linux-$(linux_arch).AppImage"
fi
if [[ ! -f "$artifact" ]]; then
    linux_die "artifact missing" "$artifact"
fi
artifact="$(cd "$(dirname "$artifact")" && pwd -P)/$(basename "$artifact")"
base_name="$(basename "$artifact")"

if [[ "$base_name" =~ ^SigilNest-(.+)-linux-(x86_64|aarch64)\.AppImage$ ]]; then
    version="${BASH_REMATCH[1]}"
    artifact_arch="${BASH_REMATCH[2]}"
else
    linux_die "unexpected artifact name" "$base_name (expected SigilNest-<version>-linux-<arch>.AppImage)"
fi

sums_file="${artifact%.AppImage}-SHA256SUMS.txt"
host_arch="$(SIGILNEST_ARCH='' linux_arch)"
client_id="5754860b-7eec-470b-9c2f-87a49f5e1160"

# The checksum file may be shared with the portable tarball; use GNU find
# when available so sockets/symlinks are inspected consistently.
find_tree() {
    if [[ -x /usr/bin/find ]]; then
        /usr/bin/find "$@"
    else
        find "$@"
    fi
}

first_wayland_socket() {
    local dir="$1" f
    for f in "$dir"/wayland-*; do
        if [[ -S "$f" ]]; then
            printf '%s\n' "$f"
            return 0
        fi
    done
    return 1
}

first_sway_socket() {
    local dir="$1" f
    for f in "$dir"/sway-ipc.*.sock; do
        if [[ -S "$f" ]]; then
            printf '%s\n' "$f"
            return 0
        fi
    done
    return 1
}

work="$(linux_workdir sigilnest-appimage-test)"
mkdir -p "$work/cwd" "$work/tmp"

make_env_root() {
    local root="$1"
    mkdir -p "$root/home" "$root/data" "$root/config" "$root/cache" "$root/runtime" "$root/tmp"
    chmod 0700 "$root/runtime"
}

run_isolated() {
    local envroot="$1"
    local cwd="$2"
    shift 2
    (
        cd "$cwd"
        env -i \
            PATH="/usr/local/bin:/usr/bin:/bin" \
            HOME="$envroot/home" \
            XDG_DATA_HOME="$envroot/data" \
            XDG_CONFIG_HOME="$envroot/config" \
            XDG_CACHE_HOME="$envroot/cache" \
            XDG_RUNTIME_DIR="$envroot/runtime" \
            TMPDIR="$envroot/tmp" \
            LANG="${LANG:-C.UTF-8}" \
            "$@"
    )
}

# 1. Checksum.
if [[ ! -f "$sums_file" ]]; then
    linux_fail "checksum file" "missing $sums_file"
else
    expected_sha="$(awk -v name="$base_name" '$2 == name { print $1; exit }' "$sums_file")"
    actual_sha="$(linux_sha256 "$artifact")"
    if [[ -z "$expected_sha" ]]; then
        linux_fail "checksum file" "no entry for '$base_name' in $sums_file"
    elif [[ "$expected_sha" != "$actual_sha" ]]; then
        linux_fail "checksum file" "SHA-256 mismatch (expected $expected_sha, got $actual_sha)"
    else
        linux_pass "checksum file" "$base_name sha256=$actual_sha"
    fi
fi

# 2. ELF architecture and runtime requirements.
machine="$(readelf -h "$artifact" 2>/dev/null | awk -F: '/Machine:/ { gsub(/^[ \t]+/, "", $2); print $2; exit }')"
case "$artifact_arch:$machine" in
    x86_64:"Advanced Micro Devices X86-64"|x86_64:"AMD x86-64"|aarch64:"AArch64"|aarch64:"ARM AArch64")
        linux_pass "ELF architecture" "$artifact_arch ($machine)"
        ;;
    *)
        linux_fail "ELF architecture" "expected $artifact_arch, readelf reported '$machine'"
        ;;
esac
if readelf -d "$artifact" 2>/dev/null | grep -q 'NEEDED'; then
    linux_fail "runtime dependencies" "AppImage runtime has dynamic NEEDED libraries"
else
    linux_pass "runtime dependencies" "static-pie runtime (no NEEDED libraries)"
fi
if [[ "$artifact_arch" != "$host_arch" ]]; then
    linux_skip "native execution" "artifact is $artifact_arch, host is $host_arch"
fi

# 3. Extract with --appimage-extract (no FUSE).
extract_dir="$work/extract"
mkdir -p "$extract_dir"
if (cd "$extract_dir" && "$artifact" --appimage-extract >/dev/null 2>"$work/extract.err"); then
    appdir="$extract_dir/squashfs-root"
    linux_pass "appimage-extract" "extracted to squashfs-root"
else
    linux_fail "appimage-extract" "runtime extraction failed: $(head -n 1 "$work/extract.err" 2>/dev/null || true)"
    appdir=""
fi

if [[ -n "$appdir" && -d "$appdir" ]]; then
    for path in \
        AppRun \
        usr/bin/sigilnest \
        usr/bin/sigilnest-gui \
        com.sigilnest.launcher.desktop \
        com.sigilnest.launcher.svg \
        com.sigilnest.launcher.png \
        usr/share/applications/com.sigilnest.launcher.desktop \
        usr/share/metainfo/com.sigilnest.launcher.metainfo.xml \
        usr/share/icons/hicolor/scalable/apps/com.sigilnest.launcher.svg \
        usr/share/doc/sigilnest/LICENSE \
        usr/share/doc/sigilnest/THIRD-PARTY.md \
        build-info.txt \
        usr/share/doc/sigilnest/build-info.txt; do
        if [[ ! -e "$appdir/$path" ]]; then
            linux_fail "appdir contents" "missing $path"
        fi
    done
    if [[ -x "$appdir/AppRun" && -x "$appdir/usr/bin/sigilnest" && -x "$appdir/usr/bin/sigilnest-gui" ]]; then
        linux_pass "appdir permissions" "AppRun, sigilnest and sigilnest-gui are executable"
    else
        linux_fail "appdir permissions" "one of AppRun/sigilnest/sigilnest-gui is not executable"
    fi
    if [[ -L "$appdir/.DirIcon" && -e "$appdir/.DirIcon" ]]; then
        linux_pass "appdir icon" ".DirIcon -> $(readlink "$appdir/.DirIcon")"
    else
        linux_fail "appdir icon" ".DirIcon missing or broken"
    fi
    if [[ -f "$appdir/usr/share/icons/hicolor/512x512/apps/com.sigilnest.launcher.png" || -f "$appdir/usr/share/icons/hicolor/256x256/apps/com.sigilnest.launcher.png" ]]; then
        linux_pass "appdir icons" "hicolor PNG present"
    else
        linux_fail "appdir icons" "no hicolor PNG icon found"
    fi

    # Binary matches build-info.
    if [[ -f "$appdir/build-info.txt" ]]; then
        recorded_bin_sha="$(awk -F= '$1 == "binary_sha256" { print $2; exit }' "$appdir/build-info.txt")"
        actual_bin_sha="$(linux_sha256 "$appdir/usr/bin/sigilnest")"
        if [[ -n "$recorded_bin_sha" && "$recorded_bin_sha" == "$actual_bin_sha" ]]; then
            linux_pass "bundled binary" "sha256 matches build-info ($actual_bin_sha)"
        else
            linux_fail "bundled binary" "sha256 mismatch with build-info"
        fi
        recorded_arch="$(awk -F= '$1 == "arch" { print $2; exit }' "$appdir/build-info.txt")"
        recorded_version="$(awk -F= '$1 == "version" { print $2; exit }' "$appdir/build-info.txt")"
        if [[ "$recorded_arch" == "$artifact_arch" && "$recorded_version" == "$version" ]]; then
            linux_pass "build-info" "arch=$recorded_arch version=$recorded_version"
        else
            linux_fail "build-info" "arch=$recorded_arch version=$recorded_version, expected $artifact_arch/$version"
        fi
    fi

    # glibc baseline audit.
    if linux_have objdump; then
        glibc_max="$(objdump -T "$appdir/usr/bin/sigilnest" 2>/dev/null \
            | grep -oE 'GLIBC_[0-9]+(\.[0-9]+)+' | sed 's/^GLIBC_//' | sort -V | tail -n 1 || true)"
        if [[ -z "$glibc_max" ]]; then
            linux_skip "glibc baseline" "no GLIBC symbol versions found"
        elif [[ "$(printf '%s\n%s\n' "$glibc_max" "2.35" | sort -V | tail -n 1)" == "2.35" ]]; then
            linux_pass "glibc baseline" "max required GLIBC_$glibc_max <= 2.35"
        else
            linux_fail "glibc baseline" "max required GLIBC_$glibc_max exceeds 2.35"
        fi
    else
        linux_skip "glibc baseline" "objdump not available"
    fi

    # Desktop entry validation.
    if linux_have desktop-file-validate; then
        if desktop-file-validate "$appdir/com.sigilnest.launcher.desktop" 2>"$work/dfv.err"; then
            linux_pass "desktop entry" "root desktop file validates"
        else
            linux_fail "desktop entry" "$(head -n 2 "$work/dfv.err" | tr '\n' ' ')"
        fi
        if cmp -s "$appdir/com.sigilnest.launcher.desktop" \
            "$appdir/usr/share/applications/com.sigilnest.launcher.desktop"; then
            linux_pass "desktop identity" "root and usr/share desktop files match"
        else
            linux_fail "desktop identity" "root and usr/share desktop files differ"
        fi
    else
        linux_skip "desktop entry" "desktop-file-validate not available"
    fi
    if grep -qx 'Name=SigilNest' "$appdir/com.sigilnest.launcher.desktop" \
        && grep -qx 'Icon=com.sigilnest.launcher' "$appdir/com.sigilnest.launcher.desktop" \
        && grep -qx 'Exec=sigilnest gui' "$appdir/com.sigilnest.launcher.desktop"; then
        linux_pass "desktop identity" "Name/Icon/Exec preserved (Exec=sigilnest gui)"
    else
        linux_fail "desktop identity" "unexpected Name/Icon/Exec in desktop entry"
    fi
fi

# 4. Extracted AppRun behavior from an unrelated CWD with isolated HOME/XDG.
iso="$work/iso-cli"
make_env_root "$iso"
if [[ -n "$appdir" && -x "$appdir/AppRun" ]]; then
    if out="$(run_isolated "$iso" "$work/cwd" timeout 30 "$appdir/AppRun" --help 2>&1)"; then
        if printf '%s\n' "$out" | grep -q 'SigilNest' && printf '%s\n' "$out" | grep -q 'self-test'; then
            linux_pass "AppRun --help" "CLI help printed"
        else
            linux_fail "AppRun --help" "unexpected output"
        fi
    else
        linux_fail "AppRun --help" "exit non-zero: $(printf '%s\n' "$out" | head -n 1)"
    fi

    if out="$(run_isolated "$iso" "$work/cwd" timeout 30 "$appdir/AppRun" version 2>&1)"; then
        if [[ "$out" == "SigilNest $version" ]]; then
            linux_pass "AppRun version" "$out"
        else
            linux_fail "AppRun version" "expected 'SigilNest $version', got '$(printf '%s\n' "$out" | head -n 1)'"
        fi
    else
        linux_fail "AppRun version" "exit non-zero: $(printf '%s\n' "$out" | head -n 1)"
    fi

    if out="$(run_isolated "$iso" "$work/cwd" timeout 120 "$appdir/AppRun" self-test 2>&1)"; then
        if printf '%s\n' "$out" | grep -q 'self-test' && printf '%s\n' "$out" | grep -q 'passed'; then
            linux_pass "AppRun self-test" "$(printf '%s\n' "$out" | grep -i 'self-test' | tail -n 1)"
        else
            linux_fail "AppRun self-test" "unexpected output: $(printf '%s\n' "$out" | head -n 1)"
        fi
    else
        linux_fail "AppRun self-test" "exit non-zero: $(printf '%s\n' "$out" | tail -n 1)"
    fi

    if out="$(run_isolated "$iso" "$work/cwd" timeout 30 "$appdir/AppRun" accounts status 2>&1)"; then
        if printf '%s\n' "$out" | grep -q "Microsoft application ID: $client_id" \
            && printf '%s\n' "$out" | grep -q 'Microsoft application ID source: bundled'; then
            linux_pass "AppRun accounts status" "bundled application ID reported"
        else
            linux_fail "AppRun accounts status" "bundled application ID not reported"
        fi
        if printf '%s\n' "$out" | grep -qiE 'access_token|refresh_token|bearer '; then
            linux_fail "AppRun accounts status secrets" "unexpected secret-like output"
        else
            linux_pass "AppRun accounts status secrets" "no tokens printed"
        fi
    else
        linux_fail "AppRun accounts status" "exit non-zero: $(printf '%s\n' "$out" | head -n 1)"
    fi
else
    linux_skip "AppRun CLI tests" "AppDir not extracted"
fi

# 5. CLI argument forwarding/quoting with a spaced/Unicode data dir.
if [[ -n "$appdir" && -x "$appdir/AppRun" ]]; then
    spaced_data="$work/Data Dir 测试/with space"
    iso_q="$work/iso-quote"
    make_env_root "$iso_q"
    if out="$(run_isolated "$iso_q" "$work/cwd" timeout 30 "$appdir/AppRun" --data-dir "$spaced_data" config init 2>&1)"; then
        if [[ -d "$spaced_data" ]]; then
            linux_pass "argument quoting" "--data-dir with spaces/Unicode created exact directory"
        else
            linux_fail "argument quoting" "expected data dir '$spaced_data' not created"
        fi
    else
        linux_fail "argument quoting" "config init failed: $(printf '%s\n' "$out" | head -n 1)"
    fi
    if out="$(run_isolated "$iso_q" "$work/cwd" timeout 30 "$appdir/AppRun" --data-dir "$spaced_data" accounts add-offline QuotedUser 2>&1)"; then
        if out="$(run_isolated "$iso_q" "$work/cwd" timeout 30 "$appdir/AppRun" --data-dir "$spaced_data" accounts list 2>&1)" \
            && printf '%s\n' "$out" | grep -q 'QuotedUser'; then
            linux_pass "argument forwarding" "spaced --data-dir forwarded through AppRun"
        else
            linux_fail "argument forwarding" "account added but not listed"
        fi
    else
        linux_fail "argument forwarding" "add-offline failed: $(printf '%s\n' "$out" | head -n 1)"
    fi
fi

# 6. Data directory isolation and preservation.
if [[ -n "$appdir" && -x "$appdir/AppRun" ]]; then
    iso_a="$work/iso-data-a"
    iso_b="$work/iso-data-b"
    make_env_root "$iso_a"
    make_env_root "$iso_b"
    appdir_before_data="$(find_tree "$appdir" -print | LC_ALL=C sort)"
    if out="$(run_isolated "$iso_a" "$work/cwd" timeout 30 "$appdir/AppRun" accounts add-offline IsoUser 2>&1)"; then
        if [[ -d "$iso_a/data/sigilnest" ]]; then
            linux_pass "data dir default" "stored under XDG_DATA_HOME/sigilnest"
        else
            linux_fail "data dir default" "XDG_DATA_HOME/sigilnest not created"
        fi
    else
        linux_fail_msg="$(printf '%s\n' "$out" | head -n 1)"
        linux_fail "data dir default" "add-offline failed: $linux_fail_msg"
    fi
    if out="$(run_isolated "$iso_a" "$work/cwd" timeout 30 "$appdir/AppRun" accounts list 2>&1)" \
        && printf '%s\n' "$out" | grep -q 'IsoUser'; then
        linux_pass "data dir preservation" "account persisted across runs"
    else
        linux_fail "data dir preservation" "account not persisted"
    fi
    if out="$(run_isolated "$iso_b" "$work/cwd" timeout 30 "$appdir/AppRun" accounts list 2>&1)" \
        && ! printf '%s\n' "$out" | grep -q 'IsoUser'; then
        linux_pass "data dir isolation" "separate XDG_DATA_HOME does not see account"
    else
        linux_fail "data dir isolation" "account leaked into separate XDG_DATA_HOME"
    fi
    if [[ -e "$iso_a/home/.local/share/sigilnest" ]]; then
        linux_fail "data dir location" "data written to HOME fallback despite XDG_DATA_HOME"
    else
        linux_pass "data dir location" "nothing written to HOME fallback"
    fi
    appdir_after_data="$(find_tree "$appdir" -print | LC_ALL=C sort)"
    if [[ "$appdir_before_data" == "$appdir_after_data" ]]; then
        linux_pass "data dir appdir" "AppDir remains read-only in practice (no data written)"
    else
        linux_fail "data dir appdir" "AppDir contents changed during data-dir tests"
    fi
fi

# 7. Relocation: AppImage copied to Unicode/space path, and moved AppDir.
if [[ -n "$appdir" ]]; then
    reloc_dir="$work/Relocated App 测试"
    mkdir -p "$reloc_dir"
    reloc_image="$reloc_dir/SigilNest App 测试.AppImage"
    cp "$artifact" "$reloc_image"
    chmod 0755 "$reloc_image"
    iso_reloc="$work/iso-reloc"
    make_env_root "$iso_reloc"
    if out="$(run_isolated "$iso_reloc" "$work/cwd" timeout 60 "$reloc_image" --appimage-extract-and-run version 2>&1)"; then
        if [[ "$out" == "SigilNest $version" ]]; then
            linux_pass "relocation AppImage" "extract-and-run from Unicode/space path"
        else
            linux_fail "relocation AppImage" "unexpected output: $(printf '%s\n' "$out" | head -n 1)"
        fi
    else
        linux_fail "relocation AppImage" "extract-and-run failed: $(printf '%s\n' "$out" | head -n 1)"
    fi

    moved_appdir="$work/Moved AppDir 测试/Sigil Nest AppDir"
    mkdir -p "$(dirname "$moved_appdir")"
    cp -a "$appdir" "$moved_appdir"
    if out="$(run_isolated "$iso_reloc" "$reloc_dir" timeout 30 "$moved_appdir/AppRun" version 2>&1)" \
        && [[ "$out" == "SigilNest $version" ]]; then
        linux_pass "relocation AppRun" "moved AppDir runs from Unicode/space path and CWD"
    else
        linux_fail "relocation AppRun" "moved AppDir failed: $(printf '%s\n' "$out" | head -n 1)"
    fi
    if out="$(run_isolated "$iso_reloc" "$reloc_dir" timeout 30 "$moved_appdir/AppRun" accounts status 2>&1)" \
        && printf '%s\n' "$out" | grep -q "Microsoft application ID: $client_id"; then
        linux_pass "relocation AppRun CLI" "accounts status works from moved AppDir"
    else
        linux_fail "relocation AppRun CLI" "accounts status failed from moved AppDir"
    fi

    # 8. Read-only AppDir directory behavior.
    ro_appdir="$work/ReadOnly AppDir 测试"
    cp -a "$appdir" "$ro_appdir"
    before_list="$(cd "$ro_appdir" && find_tree . -print | LC_ALL=C sort)"
    chmod -R a-w "$ro_appdir"
    iso_ro="$work/iso-readonly"
    make_env_root "$iso_ro"
    ro_ok=1
    if out="$(run_isolated "$iso_ro" "$work/cwd" timeout 30 "$ro_appdir/AppRun" version 2>&1)" \
        && [[ "$out" == "SigilNest $version" ]]; then
        :
    else
        ro_ok=0
        ro_detail="version failed: $(printf '%s\n' "$out" | head -n 1)"
    fi
    if [[ "$ro_ok" -eq 1 ]]; then
        if out="$(run_isolated "$iso_ro" "$work/cwd" timeout 30 "$ro_appdir/AppRun" --data-dir "$work/ro-data" accounts add-offline ReadOnlyUser 2>&1)" \
            && out="$(run_isolated "$iso_ro" "$work/cwd" timeout 30 "$ro_appdir/AppRun" --data-dir "$work/ro-data" accounts list 2>&1)" \
            && printf '%s\n' "$out" | grep -q 'ReadOnlyUser'; then
            :
        else
            ro_ok=0
            ro_detail="CLI failed: $(printf '%s\n' "$out" | head -n 1)"
        fi
    fi
    after_list="$(cd "$ro_appdir" && find_tree . -print | LC_ALL=C sort)"
    if [[ "$ro_ok" -eq 1 && "$before_list" == "$after_list" ]]; then
        linux_pass "read-only directory" "AppRun runs and writes nothing into AppDir"
    else
        if [[ "$ro_ok" -eq 1 ]]; then
            ro_detail="AppDir contents changed during run"
        fi
        linux_fail "read-only directory" "${ro_detail:-failed}"
    fi
    chmod -R u+w "$ro_appdir"
fi

# 9. Headless GUI startup check (optional, isolated compositor only).
if [[ -n "$appdir" && -x "$appdir/AppRun" ]]; then
    if linux_have sway && linux_have swaymsg; then
        gui_iso="$work/iso-gui"
        make_env_root "$gui_iso"
        sway_cfg="$gui_iso/sway.conf"
        cat > "$sway_cfg" <<'EOF'
output HEADLESS-1 resolution 1280x800
EOF
        sway_env=(env -i
            PATH="/usr/local/bin:/usr/bin:/bin"
            HOME="$gui_iso/home"
            XDG_DATA_HOME="$gui_iso/data"
            XDG_CONFIG_HOME="$gui_iso/config"
            XDG_CACHE_HOME="$gui_iso/cache"
            XDG_RUNTIME_DIR="$gui_iso/runtime"
            TMPDIR="$gui_iso/tmp"
            LANG="${LANG:-C.UTF-8}"
            WLR_BACKENDS=headless
            WLR_LIBINPUT_NO_DEVICES=1
            WLR_RENDERER_ALLOW_SOFTWARE=1
            "WLR_RENDERER=${WLR_RENDERER:-pixman}")
        "${sway_env[@]}" sway -c "$sway_cfg" --unsupported-gpu >"$gui_iso/sway.log" 2>&1 &
        sway_pid=$!
        sock=""
        for _ in $(seq 1 50); do
            sock="$(first_wayland_socket "$gui_iso/runtime" 2>/dev/null || true)"
            if [[ -n "$sock" ]] || ! kill -0 "$sway_pid" 2>/dev/null; then
                break
            fi
            sleep 0.2
        done
        if [[ -z "$sock" ]]; then
            linux_skip "GUI startup" "headless sway did not start: $(head -n 1 "$gui_iso/sway.log" 2>/dev/null || true)"
            kill "$sway_pid" 2>/dev/null || true
            wait "$sway_pid" 2>/dev/null || true
        else
            wayland_display="$(basename "$sock")"
            run_isolated "$gui_iso" "$work/cwd" timeout 30 "$appdir/AppRun" config init >/dev/null 2>&1 || true
            run_isolated "$gui_iso" "$work/cwd" timeout 30 "$appdir/AppRun" accounts add-offline NativeTester >/dev/null 2>&1 || true
            run_isolated "$gui_iso" "$work/cwd" timeout 30 "$appdir/AppRun" config set offline_mode true >/dev/null 2>&1 || true
            (
                cd "$work/cwd"
                env -i \
                    PATH="/usr/local/bin:/usr/bin:/bin" \
                    HOME="$gui_iso/home" \
                    XDG_DATA_HOME="$gui_iso/data" \
                    XDG_CONFIG_HOME="$gui_iso/config" \
                    XDG_CACHE_HOME="$gui_iso/cache" \
                    XDG_RUNTIME_DIR="$gui_iso/runtime" \
                    TMPDIR="$gui_iso/tmp" \
                    LANG="${LANG:-C.UTF-8}" \
                    WAYLAND_DISPLAY="$wayland_display" \
                    SWAYSOCK="$(first_sway_socket "$gui_iso/runtime" 2>/dev/null || true)" \
                    "$appdir/AppRun"
            ) >"$gui_iso/gui.log" 2>&1 &
            gui_pid=$!
            sleep 3
            gui_alive=0
            if kill -0 "$gui_pid" 2>/dev/null; then
                gui_alive=1
            fi
            tree_out="$(env -i PATH="/usr/local/bin:/usr/bin:/bin" HOME="$gui_iso/home" \
                XDG_RUNTIME_DIR="$gui_iso/runtime" WAYLAND_DISPLAY="$wayland_display" \
                SWAYSOCK="$(first_sway_socket "$gui_iso/runtime" 2>/dev/null || true)" \
                swaymsg -t get_tree 2>/dev/null || true)"
            kill "$gui_pid" 2>/dev/null || true
            wait "$gui_pid" 2>/dev/null || true
            kill "$sway_pid" 2>/dev/null || true
            wait "$sway_pid" 2>/dev/null || true
            if [[ "$gui_alive" -eq 1 ]] && printf '%s\n' "$tree_out" | grep -qi 'sigilnest'; then
                linux_pass "GUI startup" "headless Wayland window created by no-arg AppRun (default GUI)"
            elif [[ "$gui_alive" -eq 1 ]]; then
                linux_fail "GUI startup" "process alive but no SigilNest window in headless sway tree"
            else
                linux_fail "GUI startup" "GUI exited early: $(head -n 2 "$gui_iso/gui.log" | tr '\n' ' ')"
            fi
        fi
    else
        linux_skip "GUI startup" "sway/swaymsg not available for headless Wayland test"
    fi
fi

# 10. Default GUI with no arguments: verify AppRun selects `gui` without
# touching a real display by checking that it fails on a missing display
# rather than printing CLI help.
if [[ -n "$appdir" && -x "$appdir/AppRun" ]]; then
    iso_nogui="$work/iso-nogui"
    make_env_root "$iso_nogui"
    if out="$(run_isolated "$iso_nogui" "$work/cwd" timeout 20 "$appdir/AppRun" 2>&1)"; then
        linux_fail "AppRun default GUI" "no-arg invocation unexpectedly succeeded without a display"
    else
        if printf '%s\n' "$out" | grep -q 'self-test' || printf '%s\n' "$out" | grep -q 'Usage:'; then
            linux_fail "AppRun default GUI" "no-arg invocation printed CLI help instead of launching GUI"
        else
            linux_pass "AppRun default GUI" "no-arg invocation enters GUI path (display unavailable in isolated env)"
        fi
    fi
fi

# 11. FUSE direct execution (separate from extraction/fallback).
fuse_available=0
fuse_reason=""
if [[ ! -e /dev/fuse ]]; then
    fuse_reason="/dev/fuse missing"
elif [[ ! -r /dev/fuse || ! -w /dev/fuse ]]; then
    fuse_reason="/dev/fuse not readable/writable"
elif ! linux_have fusermount3 && ! linux_have fusermount; then
    fuse_reason="fusermount3/fusermount missing"
else
    fuse_available=1
fi

if [[ "$artifact_arch" != "$host_arch" ]]; then
    linux_skip "FUSE direct run" "artifact is $artifact_arch, host is $host_arch"
elif [[ "$fuse_available" -eq 0 ]]; then
    linux_skip "FUSE direct run" "$fuse_reason"
else
    iso_fuse="$work/iso-fuse"
    make_env_root "$iso_fuse"
    if out="$(run_isolated "$iso_fuse" "$work/cwd" timeout 60 "$artifact" version 2>&1)"; then
        if [[ "$out" == "SigilNest $version" ]]; then
            linux_pass "FUSE direct run" "AppImage mounted and ran directly (version)"
        else
            linux_fail "FUSE direct run" "unexpected output: $(printf '%s\n' "$out" | head -n 1)"
        fi
    else
        if printf '%s\n' "$out" | grep -qiE 'fuse|fusermount|failed to mount|dlopen|Cannot mount'; then
            linux_skip "FUSE direct run" "FUSE mount unavailable: $(printf '%s\n' "$out" | head -n 1)"
        else
            linux_fail "FUSE direct run" "exit non-zero: $(printf '%s\n' "$out" | head -n 1)"
        fi
    fi
fi

# 12. --appimage-extract-and-run fallback (always available, no FUSE).
if [[ "$artifact_arch" == "$host_arch" ]]; then
    iso_fb="$work/iso-fallback"
    make_env_root "$iso_fb"
    if out="$(run_isolated "$iso_fb" "$work/cwd" timeout 60 "$artifact" --appimage-extract-and-run version 2>&1)"; then
        if [[ "$out" == "SigilNest $version" ]]; then
            linux_pass "extract-and-run fallback" "version via --appimage-extract-and-run"
        else
            linux_fail "extract-and-run fallback" "unexpected output: $(printf '%s\n' "$out" | head -n 1)"
        fi
    else
        linux_fail "extract-and-run fallback" "exit non-zero: $(printf '%s\n' "$out" | head -n 1)"
    fi
    if out="$(run_isolated "$iso_fb" "$work/cwd" timeout 60 "$artifact" --appimage-extract-and-run accounts status 2>&1)" \
        && printf '%s\n' "$out" | grep -q "Microsoft application ID: $client_id"; then
        linux_pass "extract-and-run CLI" "accounts status via --appimage-extract-and-run"
    else
        linux_fail "extract-and-run CLI" "accounts status failed via --appimage-extract-and-run"
    fi
fi

linux_summary
