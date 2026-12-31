#!/usr/bin/env bash
# Verify shared SigilNest Linux desktop integration assets and headless GUI behavior.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/linux/common.sh
source "$script_dir/common.sh"
# shellcheck source=scripts/linux/lib/rootfs.sh
source "$script_dir/lib/rootfs.sh"

usage() {
    cat <<'EOF'
Usage: scripts/linux/test-desktop.sh [--help]

Validates the shared Linux desktop integration assets and GUI entry points:
  - desktop entry keys, unsupported keys, and desktop-file-validate (host)
  - AppStream metainfo fields and appstreamcli validate/validate-tree
    inside an ubuntu2404 or debian13 rootfs (installs appstream only if missing)
  - icon identity and sizes (scalable SVG + 16..512 PNG) against original assets
  - staged layout produced by linux_stage_tree, Exec/TryExec resolution, and
    absence of MIME registrations
  - isolated headless Sway GUI session: window app_id/title, graceful close,
    supported sizes 900x620..1920x1080, output scaling 100/125/150/200%,
    dark/light/system theme persistence, optional screenshots in temp work dir

Options:
  --help    Show this help
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        -h|--help)
            usage
            exit 0
            ;;
        *)
            linux_die "usage" "unknown option: $1 (try --help)"
            ;;
    esac
done

repo="$(linux_repo_root)"
app_id="com.sigilnest.launcher"
desktop_src="$repo/packaging/linux/desktop/$app_id.desktop"
metainfo_src="$repo/packaging/linux/desktop/$app_id.metainfo.xml"
version="$(linux_version)"
arch="$(linux_arch)"
# linux_workdir registers its EXIT cleanup in the calling shell; capture its
# output through a temporary file so the directory is not cleaned by a subshell.
_work_pointer="$(mktemp "${TMPDIR:-/tmp}/sigilnest-desktop-test-pointer.XXXXXX")"
linux_workdir "sigilnest-desktop-test" > "$_work_pointer"
work="$(cat "$_work_pointer")"
rm -f -- "$_work_pointer"
stage="$work/stage"

sway_pid=""
gui_pid=""

cleanup_children() {
    if [[ -n "${gui_pid:-}" ]] && kill -0 "$gui_pid" 2>/dev/null; then
        kill -TERM "$gui_pid" 2>/dev/null || true
        wait "$gui_pid" 2>/dev/null || true
    fi
    if [[ -n "${sway_pid:-}" ]] && kill -0 "$sway_pid" 2>/dev/null; then
        kill -TERM "$sway_pid" 2>/dev/null || true
        wait "$sway_pid" 2>/dev/null || true
    fi
    linux_cleanup
}
trap cleanup_children EXIT

last_detail() {
    if [[ -f "$1" ]]; then
        tr '\n' ' ' < "$1" | cut -c1-300
    fi
}

first_line() {
    if [[ -f "$1" ]]; then
        head -n 1 "$1" 2>/dev/null | tr -d '\r'
    fi
}

desktop_value() {
    local file="$1" key="$2"
    awk -F= -v key="$key" '$1 == key { sub(/^[^=]*=/, ""); print; exit }' "$file"
}

png_sig_ok() {
    [[ "$(od -An -tx1 -N8 "$1" | tr -d ' \n')" == "89504e470d0a1a0a" ]]
}

png_dims() {
    od -An -tu1 -j16 -N8 "$1" | awk '{
        printf "%dx%d\n",
            $1*16777216+$2*65536+$3*256+$4,
            $5*16777216+$6*65536+$7*256+$8
    }'
}

first_wayland_socket() {
    local dir="$1" f
    for f in "$dir"/wayland-*; do
        if [[ -S "$f" ]]; then
            basename "$f"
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

for required in "$desktop_src" "$metainfo_src"; do
    if [[ ! -f "$required" ]]; then
        linux_die "desktop assets missing" "$required"
    fi
done

# 1. Desktop entry keys and validation (host).
desktop_missing=()
desktop_required=(
    "Type=Application"
    "Name=SigilNest"
    "Exec=sigilnest gui"
    "TryExec=sigilnest"
    "Icon=$app_id"
    "Terminal=false"
    "Categories=Game;"
    "StartupNotify=true"
    "StartupWMClass=$app_id"
)
for expected in "${desktop_required[@]}"; do
    key="${expected%%=*}"
    want="${expected#*=}"
    got="$(desktop_value "$desktop_src" "$key")"
    if [[ "$got" != "$want" ]]; then
        desktop_missing+=("$key='$got' expected '$want'")
    fi
done
if [[ ${#desktop_missing[@]} -eq 0 ]]; then
    linux_pass "desktop required keys" "Type/Name/Exec/TryExec/Icon/Terminal/Categories/StartupNotify/StartupWMClass match"
else
    linux_fail "desktop required keys" "$(IFS='; '; printf '%s' "${desktop_missing[*]}")"
fi

desktop_forbidden=()
if grep -q '^MimeType=' "$desktop_src"; then
    desktop_forbidden+=("MimeType")
fi
if grep -q '^SingleMainWindow=' "$desktop_src"; then
    desktop_forbidden+=("SingleMainWindow")
fi
if grep -q '^DBusActivatable=' "$desktop_src"; then
    desktop_forbidden+=("DBusActivatable")
fi
if grep -q '^X-' "$desktop_src"; then
    desktop_forbidden+=("X-* extension key")
fi
if [[ ${#desktop_forbidden[@]} -eq 0 ]]; then
    linux_pass "desktop unsupported keys" "no MimeType/SingleMainWindow/DBusActivatable/X-* keys"
else
    linux_fail "desktop unsupported keys" "found: $(IFS='; '; printf '%s' "${desktop_forbidden[*]}")"
fi

if linux_have desktop-file-validate; then
    if desktop-file-validate "$desktop_src" >"$work/dfv-source.out" 2>&1; then
        linux_pass "desktop-file-validate" "host validation exit 0"
    else
        linux_fail "desktop-file-validate" "$(last_detail "$work/dfv-source.out")"
    fi
else
    linux_skip "desktop-file-validate" "desktop-file-validate not installed on host"
fi

# 2. AppStream metadata field checks.
mi_identity_missing=()
if ! grep -Fq "<id>$app_id</id>" "$metainfo_src"; then
    mi_identity_missing+=("id=$app_id")
fi
if ! grep -Fq '<metadata_license>CC0-1.0</metadata_license>' "$metainfo_src"; then
    mi_identity_missing+=("metadata_license=CC0-1.0")
fi
if ! grep -Fq '<project_license>GPL-3.0-only</project_license>' "$metainfo_src"; then
    mi_identity_missing+=("project_license=GPL-3.0-only")
fi
if ! grep -Fq '<name>SigilNest</name>' "$metainfo_src"; then
    mi_identity_missing+=("name=SigilNest")
fi
if ! grep -Eq '<summary>[^<]+</summary>' "$metainfo_src"; then
    mi_identity_missing+=("non-empty summary")
fi
if ! grep -q '<description>' "$metainfo_src" || ! grep -q '</description>' "$metainfo_src"; then
    mi_identity_missing+=("description")
fi
if [[ ${#mi_identity_missing[@]} -eq 0 ]]; then
    linux_pass "metainfo identity and licenses" "id/metadata_license/project_license/name/summary/description present"
else
    linux_fail "metainfo identity and licenses" "missing: $(IFS='; '; printf '%s' "${mi_identity_missing[*]}")"
fi

mi_links_missing=()
mi_links_required=(
    "<launchable type=\"desktop-id\">$app_id.desktop</launchable>"
    '<url type="homepage">https://sigilnest.com</url>'
    '<url type="bugtracker">https://github.com/ValenscoA/sigilnest/issues</url>'
    '<binary>sigilnest</binary>'
    '<category>Game</category>'
    '<content_rating type="oars-1.1"'
)
for fragment in "${mi_links_required[@]}"; do
    if ! grep -Fq -- "$fragment" "$metainfo_src"; then
        mi_links_missing+=("$fragment")
    fi
done
if [[ ${#mi_links_missing[@]} -eq 0 ]]; then
    linux_pass "metainfo links/provides/categories/rating" "launchable/homepage/bugtracker/binary sigilnest/category Game/content_rating present"
else
    linux_fail "metainfo links/provides/categories/rating" "missing: $(IFS='; '; printf '%s' "${mi_links_missing[*]}")"
fi

mi_release_line="$(grep -m1 '<release ' "$metainfo_src" || true)"
mi_release_version="$(printf '%s\n' "$mi_release_line" | sed -nE 's/.*version="([^"]+)".*/\1/p')"
mi_release_date="$(printf '%s\n' "$mi_release_line" | sed -nE 's/.*date="([^"]+)".*/\1/p')"
mi_release_bad=()
if [[ "$mi_release_version" != "$version" ]]; then
    mi_release_bad+=("version='${mi_release_version}' expected '$version'")
fi
if [[ ! "$mi_release_date" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then
    mi_release_bad+=("date='${mi_release_date}' is not YYYY-MM-DD")
fi
if [[ ${#mi_release_bad[@]} -eq 0 ]]; then
    linux_pass "metainfo release" "version=$mi_release_version date=$mi_release_date"
else
    linux_fail "metainfo release" "$(IFS='; '; printf '%s' "${mi_release_bad[*]}")"
fi

# 3. Staged layout produced through linux_stage_tree.
linux_stage_tree "$arch" "$stage"

required_paths=(
    "usr/bin/sigilnest"
    "usr/bin/sigilnest-gui"
    "usr/share/applications/$app_id.desktop"
    "usr/share/metainfo/$app_id.metainfo.xml"
    "usr/share/icons/hicolor/scalable/apps/$app_id.svg"
    "usr/share/doc/sigilnest/LICENSE"
    "usr/share/doc/sigilnest/THIRD-PARTY.md"
)
layout_bad=()
for rel in "${required_paths[@]}"; do
    if [[ ! -f "$stage/$rel" ]]; then
        layout_bad+=("missing $rel")
    fi
done
for bin in usr/bin/sigilnest usr/bin/sigilnest-gui; do
    if [[ ! -x "$stage/$bin" ]]; then
        layout_bad+=("$bin not executable")
    fi
done
for asset in \
    "usr/share/applications/$app_id.desktop" \
    "usr/share/metainfo/$app_id.metainfo.xml" \
    "usr/share/icons/hicolor/scalable/apps/$app_id.svg"; do
    if [[ -f "$stage/$asset" ]]; then
        asset_mode="$(stat -c '%a' "$stage/$asset")"
        if [[ "$asset_mode" != "644" ]]; then
            layout_bad+=("$asset mode $asset_mode (expected 644)")
        fi
    fi
done
if [[ ${#layout_bad[@]} -eq 0 ]]; then
    linux_pass "staged layout" "binaries, desktop/metainfo, scalable icon, and docs present with expected permissions"
else
    linux_fail "staged layout" "$(IFS='; '; printf '%s' "${layout_bad[*]}")"
fi

if cmp -s "$desktop_src" "$stage/usr/share/applications/$app_id.desktop" \
    && cmp -s "$metainfo_src" "$stage/usr/share/metainfo/$app_id.metainfo.xml"; then
    linux_pass "staged assets match source" "desktop and metainfo copied from packaging/linux/desktop"
else
    linux_fail "staged assets match source" "staged desktop or metainfo differs from packaging/linux/desktop"
fi

if linux_have desktop-file-validate; then
    if desktop-file-validate "$stage/usr/share/applications/$app_id.desktop" >"$work/dfv-stage.out" 2>&1; then
        linux_pass "staged desktop-file-validate" "staged desktop entry exit 0"
    else
        linux_fail "staged desktop-file-validate" "$(last_detail "$work/dfv-stage.out")"
    fi
fi

# 4. Icons: original SVG and PNG sizes, identity, and staged names.
svg_src="$repo/ui/assets/sigilnest-app-icon.svg"
svg_stage="$stage/usr/share/icons/hicolor/scalable/apps/$app_id.svg"
svg_bad=()
if [[ ! -f "$svg_src" ]]; then
    svg_bad+=("source missing")
fi
if [[ ! -f "$svg_stage" ]]; then
    svg_bad+=("staged missing")
fi
if [[ -f "$svg_src" && -f "$svg_stage" ]]; then
    if ! cmp -s "$svg_src" "$svg_stage"; then
        svg_bad+=("staged differs from ui/assets/sigilnest-app-icon.svg")
    fi
    if ! grep -q '<svg' "$svg_stage"; then
        svg_bad+=("not an SVG document")
    fi
    if ! grep -q 'viewBox=' "$svg_stage"; then
        svg_bad+=("missing viewBox")
    fi
fi
icon_value="$(desktop_value "$desktop_src" Icon)"
if [[ "$icon_value" != "$app_id" ]]; then
    svg_bad+=("desktop Icon='$icon_value' expected '$app_id'")
fi
if [[ ${#svg_bad[@]} -eq 0 ]]; then
    linux_pass "icon SVG identity" "$app_id.svg matches ui/assets/sigilnest-app-icon.svg and desktop Icon=$app_id"
else
    linux_fail "icon SVG identity" "$(IFS='; '; printf '%s' "${svg_bad[*]}")"
fi

png_bad=()
for size in 16 24 32 48 64 128 256 512; do
    png_src="$repo/assets/branding/png/sigilnest-$size.png"
    png_stage="$stage/usr/share/icons/hicolor/${size}x${size}/apps/$app_id.png"
    if [[ ! -f "$png_src" ]]; then
        png_bad+=("missing source $size")
        continue
    fi
    if [[ ! -f "$png_stage" ]]; then
        png_bad+=("missing staged $size")
        continue
    fi
    if ! cmp -s "$png_src" "$png_stage"; then
        png_bad+=("$size differs from source")
        continue
    fi
    if ! png_sig_ok "$png_stage"; then
        png_bad+=("$size invalid PNG signature")
        continue
    fi
    dims="$(png_dims "$png_stage")"
    if [[ "$dims" != "${size}x${size}" ]]; then
        png_bad+=("$size dimensions $dims")
        continue
    fi
    png_mode="$(stat -c '%a' "$png_stage")"
    if [[ "$png_mode" != "644" ]]; then
        png_bad+=("$size mode $png_mode (expected 644)")
    fi
done
extra_icons="$(find "$stage/usr/share/icons" -type f \( ! -name "$app_id.svg" ! -name "$app_id.png" \) -print 2>/dev/null | sort | tr '\n' ' ' || true)"
if [[ -n "$extra_icons" ]]; then
    png_bad+=("unexpected icon files: $extra_icons")
fi
if [[ ${#png_bad[@]} -eq 0 ]]; then
    linux_pass "icon PNG sizes" "16/24/32/48/64/128/256/512 match assets/branding PNGs and dimensions"
else
    linux_fail "icon PNG sizes" "$(IFS='; '; printf '%s' "${png_bad[*]}")"
fi

# 5. No MIME registrations anywhere in the staged tree.
mime_bad=()
if grep -q '^MimeType=' "$desktop_src"; then
    mime_bad+=("source desktop has MimeType")
fi
if grep -q '^MimeType=' "$stage/usr/share/applications/$app_id.desktop"; then
    mime_bad+=("staged desktop has MimeType")
fi
if [[ -d "$stage/usr/share/mime" ]]; then
    mime_bad+=("staged usr/share/mime directory exists")
fi
mime_files="$(find "$stage" -type f \( -name '*.mime.xml' -o -name 'mimeinfo.cache' -o -name '*.sharedmimeinfo' \) -print 2>/dev/null | sort | tr '\n' ' ' || true)"
if [[ -n "$mime_files" ]]; then
    mime_bad+=("MIME files: $mime_files")
fi
if [[ ${#mime_bad[@]} -eq 0 ]]; then
    linux_pass "no MIME registrations" "no MimeType key, usr/share/mime tree, or MIME XML/cache files"
else
    linux_fail "no MIME registrations" "$(IFS='; '; printf '%s' "${mime_bad[*]}")"
fi

# 6. Exec/TryExec resolution against the staged tree.
exec_value="$(desktop_value "$stage/usr/share/applications/$app_id.desktop" Exec)"
tryexec_value="$(desktop_value "$stage/usr/share/applications/$app_id.desktop" TryExec)"
resolved_exec="$(env -i PATH="$stage/usr/bin:/usr/local/bin:/usr/bin:/bin" bash -c 'command -v sigilnest' 2>/dev/null || true)"
exec_bad=()
if [[ "$exec_value" != "sigilnest gui" ]]; then
    exec_bad+=("Exec='$exec_value'")
fi
if [[ "$tryexec_value" != "sigilnest" ]]; then
    exec_bad+=("TryExec='$tryexec_value'")
fi
if [[ "$resolved_exec" != "$stage/usr/bin/sigilnest" ]]; then
    exec_bad+=("sigilnest resolves to '${resolved_exec:-nothing}'")
fi
if [[ ! -x "$stage/usr/bin/sigilnest" ]]; then
    exec_bad+=("staged sigilnest not executable")
fi
if [[ ${#exec_bad[@]} -eq 0 ]]; then
    linux_pass "Exec/TryExec resolution" "Exec=sigilnest gui, TryExec=sigilnest resolves to staged usr/bin/sigilnest"
else
    linux_fail "Exec/TryExec resolution" "$(IFS='; '; printf '%s' "${exec_bad[*]}")"
fi

cli_iso="$work/cli-iso"
mkdir -p "$cli_iso/home" "$cli_iso/data" "$cli_iso/config" "$cli_iso/cache" "$cli_iso/runtime" "$cli_iso/tmp"
chmod 0700 "$cli_iso/runtime"
cli_out="$(env -i \
    PATH="$stage/usr/bin:/usr/local/bin:/usr/bin:/bin" \
    HOME="$cli_iso/home" \
    XDG_DATA_HOME="$cli_iso/data" \
    XDG_CONFIG_HOME="$cli_iso/config" \
    XDG_CACHE_HOME="$cli_iso/cache" \
    XDG_RUNTIME_DIR="$cli_iso/runtime" \
    TMPDIR="$cli_iso/tmp" \
    LANG="${LANG:-C.UTF-8}" \
    "$stage/usr/bin/sigilnest" version 2>&1 || true)"
if [[ "$cli_out" == "SigilNest $version" ]]; then
    linux_pass "staged CLI version" "$cli_out"
else
    linux_fail "staged CLI version" "got '${cli_out:-empty}' expected 'SigilNest $version'"
fi

# 7. AppStream validation with appstreamcli in a clean rootfs.
as_rootfs=""
for candidate in ubuntu2404 debian13; do
    if [[ -f "$(rootfs_dir "$candidate")/.sigilnest-rootfs" ]]; then
        as_rootfs="$candidate"
        break
    fi
done

if [[ -z "$as_rootfs" ]]; then
    linux_skip "appstreamcli validate" "neither ubuntu2404 nor debian13 rootfs is available (run rootfs_fetch)"
else
    if ! rootfs_run "$as_rootfs" --work "$work" --no-repo -- \
        bash -c 'command -v appstreamcli >/dev/null 2>&1' >/dev/null 2>&1; then
        rootfs_run "$as_rootfs" --work "$work" --no-repo -- bash -c '
            apt-get -o APT::Sandbox::User=root update -qq &&
            apt-get -o APT::Sandbox::User=root install -y -qq --no-install-recommends appstream
        ' >"$work/appstream-install.log" 2>&1 || true
    fi

    if ! rootfs_run "$as_rootfs" --work "$work" --no-repo -- \
        bash -c 'command -v appstreamcli >/dev/null 2>&1' >/dev/null 2>&1; then
        linux_skip "appstreamcli validate" "appstreamcli unavailable in $as_rootfs rootfs: $(last_detail "$work/appstream-install.log")"
    else
        if rootfs_run "$as_rootfs" --work "$work" -- bash -c \
            "appstreamcli validate --no-net /repo/packaging/linux/desktop/$app_id.metainfo.xml > /work/appstream-source.out 2> /work/appstream-source.err"; then
            summary="$(grep -m1 'Validation was successful' "$work/appstream-source.out" 2>/dev/null || true)"
            if [[ -z "$summary" ]]; then
                summary="exit 0"
            fi
            linux_pass "appstreamcli validate (source)" "$as_rootfs: $summary"
        else
            linux_fail "appstreamcli validate (source)" "$as_rootfs: $(last_detail "$work/appstream-source.out") $(last_detail "$work/appstream-source.err")"
        fi

        if rootfs_run "$as_rootfs" --work "$work" --no-repo -- bash -c \
            "appstreamcli validate-tree --no-net /work/stage > /work/appstream-tree.out 2> /work/appstream-tree.err"; then
            summary="$(grep -m1 'Validation was successful' "$work/appstream-tree.out" 2>/dev/null || true)"
            if [[ -z "$summary" ]]; then
                summary="exit 0"
            fi
            linux_pass "appstreamcli validate-tree (staged)" "$as_rootfs: $summary"
        else
            linux_fail "appstreamcli validate-tree (staged)" "$as_rootfs: $(last_detail "$work/appstream-tree.out") $(last_detail "$work/appstream-tree.err")"
        fi
    fi
fi

# 8. Isolated GUI verification in a headless Sway session.
if linux_have Xvfb && linux_have xdotool; then
    linux_skip "X11 GUI verification" "Xvfb/xdotool present; only headless Wayland verification is automated"
else
    missing_x11=()
    if ! linux_have Xvfb; then
        missing_x11+=("Xvfb")
    fi
    if ! linux_have xdotool; then
        missing_x11+=("xdotool")
    fi
    linux_skip "X11 GUI verification" "${missing_x11[*]} unavailable on host; Wayland headless Sway only"
fi

run_gui_tests() {
    local gui_iso="$work/gui-iso"
    mkdir -p \
        "$gui_iso/home" "$gui_iso/data" "$gui_iso/config" "$gui_iso/cache" \
        "$gui_iso/runtime" "$gui_iso/tmp" "$gui_iso/screenshots"
    chmod 0700 "$gui_iso/runtime"

    local sway_cfg="$gui_iso/sway.conf"
    cat > "$sway_cfg" <<'EOF'
output HEADLESS-1 resolution 1280x800
default_border none
EOF

    local -a base_env=(
        env -i
        PATH="$stage/usr/bin:/usr/local/bin:/usr/bin:/bin"
        HOME="$gui_iso/home"
        XDG_DATA_HOME="$gui_iso/data"
        XDG_CONFIG_HOME="$gui_iso/config"
        XDG_CACHE_HOME="$gui_iso/cache"
        XDG_RUNTIME_DIR="$gui_iso/runtime"
        TMPDIR="$gui_iso/tmp"
        LANG="${LANG:-C.UTF-8}"
    )

    local have_grim=0
    if linux_have grim; then
        have_grim=1
    fi

    sway_msg() {
        "${base_env[@]}" SWAYSOCK="$swaysock" WAYLAND_DISPLAY="$wayland_display" swaymsg "$@"
    }

    run_cli() {
        local data_dir="$1"
        shift
        "${base_env[@]}" "$stage/usr/bin/sigilnest" --data-dir "$data_dir" "$@"
    }

    launch_gui() {
        local data_dir="$1" log="$2" mode="${3:-sigilnest}"
        local bin="$stage/usr/bin/sigilnest"
        local -a args=(gui --data-dir "$data_dir")
        if [[ "$mode" == "gui-entry" ]]; then
            bin="$stage/usr/bin/sigilnest-gui"
            args=(--data-dir "$data_dir")
        fi
        "${base_env[@]}" WAYLAND_DISPLAY="$wayland_display" "$bin" "${args[@]}" >"$log" 2>&1 &
        gui_pid=$!
    }

    wait_for_window() {
        local pid="$1" attempts="${2:-50}" i tree
        for ((i = 0; i < attempts; i++)); do
            if ! kill -0 "$pid" 2>/dev/null; then
                return 1
            fi
            tree="$(sway_msg -t get_tree 2>/dev/null || true)"
            if [[ -n "$tree" ]] && printf '%s\n' "$tree" \
                | jq -e --arg app "$app_id" '[.. | objects | select(.app_id == $app)] | length > 0' >/dev/null 2>&1; then
                return 0
            fi
            sleep 0.2
        done
        return 1
    }

    window_json() {
        sway_msg -t get_tree 2>/dev/null \
            | jq -c --arg app "$app_id" '[.. | objects | select(.app_id == $app)] | .[0] // empty' 2>/dev/null \
            || true
    }

    window_field() {
        local json="$1" field="$2"
        printf '%s\n' "$json" | jq -r --arg field "$field" '
            if $field == "name" then (.name // "")
            elif $field == "app_id" then (.app_id // "")
            elif $field == "rect" then ((.rect.width|tostring) + "x" + (.rect.height|tostring))
            elif $field == "geometry" then ((.geometry.width|tostring) + "x" + (.geometry.height|tostring))
            else "" end' 2>/dev/null || true
    }

    gui_log_crash_detail() {
        local log="$1"
        if [[ -f "$log" ]]; then
            grep -E "panicked at|thread '.*' panicked|Segmentation fault|fatal runtime error" "$log" 2>/dev/null \
                | head -n 2 | tr '\n' ' ' || true
        fi
    }

    close_gui_rc=0

    close_gui() {
        local pid="$1" rc=0 i
        if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
            sway_msg "[app_id=\"$app_id\"] kill" >/dev/null 2>&1 || true
            for ((i = 0; i < 30; i++)); do
                if ! kill -0 "$pid" 2>/dev/null; then
                    break
                fi
                sleep 0.2
            done
            if kill -0 "$pid" 2>/dev/null; then
                kill -TERM "$pid" 2>/dev/null || true
            fi
        fi
        if [[ -n "$pid" ]]; then
            wait "$pid" 2>/dev/null || rc=$?
        fi
        gui_pid=""
        close_gui_rc="$rc"
    }

    capture_screenshot() {
        local out="$1"
        if [[ "$have_grim" -ne 1 ]]; then
            return 1
        fi
        if "${base_env[@]}" WAYLAND_DISPLAY="$wayland_display" \
            grim -o HEADLESS-1 "$out" >/dev/null 2>&1; then
            if [[ -s "$out" ]] && png_sig_ok "$out"; then
                return 0
            fi
        fi
        return 1
    }

    screenshot_luminance() {
        local img="$1"
        if linux_have python3 && python3 -c 'import PIL' >/dev/null 2>&1; then
            python3 - "$img" <<'PY'
import sys
from PIL import Image, ImageStat
image = Image.open(sys.argv[1]).convert("L")
print(f"{ImageStat.Stat(image).mean[0]:.2f}")
PY
        elif linux_have magick; then
            magick "$img" -colorspace Gray -format '%[fx:mean*255]' info: 2>/dev/null
        else
            return 1
        fi
    }

    case_found=0
    case_alive=0
    case_title=""
    case_app_id=""
    case_rect=""
    case_geom=""
    case_close_rc=""
    case_crash=""
    case_shot_ok=0
    case_log=""

    run_gui_case() {
        local data_dir="$1" log="$2" mode="${3:-sigilnest}" shot="${4:-}"
        case_found=0
        case_alive=0
        case_title=""
        case_app_id=""
        case_rect=""
        case_geom=""
        case_close_rc=""
        case_crash=""
        case_shot_ok=0
        case_log="$log"
        launch_gui "$data_dir" "$log" "$mode"
        local pid="$gui_pid"
        if wait_for_window "$pid"; then
            case_found=1
            sleep 0.5
            if kill -0 "$pid" 2>/dev/null; then
                case_alive=1
            fi
            local json
            json="$(window_json)"
            case_title="$(window_field "$json" name)"
            case_app_id="$(window_field "$json" app_id)"
            case_rect="$(window_field "$json" rect)"
            case_geom="$(window_field "$json" geometry)"
            if [[ -n "$shot" ]] && capture_screenshot "$shot"; then
                case_shot_ok=1
            fi
            close_gui "$pid"
            case_close_rc="$close_gui_rc"
        else
            if kill -0 "$pid" 2>/dev/null; then
                case_alive=1
            fi
            if [[ -n "$shot" ]] && capture_screenshot "$shot"; then
                case_shot_ok=1
            fi
            close_gui "$pid"
            case_close_rc="$close_gui_rc"
        fi
        case_crash="$(gui_log_crash_detail "$log")"
    }

    sway_pid=""
    "${base_env[@]}" \
        WLR_BACKENDS=headless \
        WLR_LIBINPUT_NO_DEVICES=1 \
        WLR_RENDERER_ALLOW_SOFTWARE=1 \
        WLR_RENDERER="${WLR_RENDERER:-pixman}" \
        sway -c "$sway_cfg" --unsupported-gpu >"$gui_iso/sway.log" 2>&1 &
    sway_pid=$!

    wayland_display=""
    swaysock=""
    for _ in $(seq 1 50); do
        if ! kill -0 "$sway_pid" 2>/dev/null; then
            break
        fi
        wayland_display="$(first_wayland_socket "$gui_iso/runtime" 2>/dev/null || true)"
        swaysock="$(first_sway_socket "$gui_iso/runtime" 2>/dev/null || true)"
        if [[ -n "$wayland_display" && -n "$swaysock" ]]; then
            break
        fi
        sleep 0.2
    done

    if [[ -z "$wayland_display" || -z "$swaysock" ]]; then
        reason="headless sway did not start: $(first_line "$gui_iso/sway.log")"
        linux_skip "GUI window identity" "$reason"
        linux_skip "sigilnest-gui entrypoint" "$reason"
        linux_skip "GUI sizes" "$reason"
        linux_skip "GUI scaling" "$reason"
        linux_skip "GUI theme persistence" "$reason"
        if [[ -n "$sway_pid" ]] && kill -0 "$sway_pid" 2>/dev/null; then
            kill -TERM "$sway_pid" 2>/dev/null || true
        fi
        if [[ -n "$sway_pid" ]]; then
            wait "$sway_pid" 2>/dev/null || true
        fi
        sway_pid=""
        return 0
    fi

    # 8a. Window identity/title and graceful close via `sigilnest gui`.
    run_gui_case "$gui_iso/data-identity" "$gui_iso/gui-identity.log"
    if [[ "$case_found" -eq 1 && "$case_alive" -eq 1 && "$case_app_id" == "$app_id" \
        && "$case_title" == "SigilNest" && -z "$case_crash" && "$case_close_rc" == "0" ]]; then
        linux_pass "GUI window identity" "app_id=$case_app_id title='$case_title' rect=$case_rect geometry=$case_geom graceful close rc=$case_close_rc"
    else
        linux_fail "GUI window identity" "found=$case_found alive=$case_alive app_id='$case_app_id' title='$case_title' rect=$case_rect close_rc=$case_close_rc crash='$case_crash' log=$(last_detail "$case_log")"
    fi
    if grep -q 'Error watching for xdg desktop settings' "$gui_iso/gui-identity.log" 2>/dev/null; then
        linux_info "GUI stderr" "benign xdg desktop settings warning in isolated session without desktop portal/D-Bus"
    fi

    # 8b. Thin `sigilnest-gui --data-dir` entrypoint.
    run_gui_case "$gui_iso/data-gui-entry" "$gui_iso/gui-entry.log" "gui-entry"
    if [[ "$case_found" -eq 1 && "$case_alive" -eq 1 && "$case_app_id" == "$app_id" \
        && "$case_title" == "SigilNest" && -z "$case_crash" && "$case_close_rc" == "0" ]]; then
        linux_pass "sigilnest-gui entrypoint" "app_id=$case_app_id title='$case_title' rect=$case_rect graceful close rc=$case_close_rc"
    else
        linux_fail "sigilnest-gui entrypoint" "found=$case_found alive=$case_alive app_id='$case_app_id' title='$case_title' close_rc=$case_close_rc crash='$case_crash' log=$(last_detail "$case_log")"
    fi

    local screenshot_count=0

    # 8c. Supported window sizes as headless output resolutions.
    for size in 900x620 1000x720 1120x760 1280x800 1920x1080; do
        set_out="$(sway_msg output HEADLESS-1 resolution "$size" 2>&1 || true)"
        sway_msg output HEADLESS-1 scale 1 >/dev/null 2>&1 || true
        if ! printf '%s\n' "$set_out" | jq -e '.[0].success == true' >/dev/null 2>&1; then
            linux_skip "GUI size $size" "headless sway rejected resolution: $(printf '%s' "$set_out" | tr '\n' ' ' | cut -c1-160)"
            continue
        fi
        sleep 0.2
        out_info="$(sway_msg -t get_outputs 2>/dev/null | jq -c '.[] | select(.name == "HEADLESS-1") | {rect, scale}' || true)"
        out_rect="$(printf '%s\n' "$out_info" | jq -r '((.rect.width|tostring) + "x" + (.rect.height|tostring))' 2>/dev/null || true)"
        if [[ "$out_rect" != "$size" ]]; then
            linux_skip "GUI size $size" "compositor output rect is '$out_rect' at scale $(printf '%s\n' "$out_info" | jq -r '.scale // "?"' 2>/dev/null || true)"
            continue
        fi
        size_data="$gui_iso/data-size-$size"
        mkdir -p "$size_data"
        run_gui_case "$size_data" "$gui_iso/gui-size-$size.log" "sigilnest" "$gui_iso/screenshots/size-$size.png"
        shot_note=""
        if [[ "$case_shot_ok" -eq 1 ]]; then
            screenshot_count=$((screenshot_count + 1))
            shot_note=" screenshot=yes"
        fi
        if [[ "$case_found" -eq 1 && "$case_alive" -eq 1 && "$case_app_id" == "$app_id" \
            && "$case_title" == "SigilNest" && "$case_rect" == "$size" \
            && -z "$case_crash" && "$case_close_rc" == "0" ]]; then
            linux_pass "GUI size $size" "rect=$case_rect geometry=$case_geom app_id=$case_app_id title='$case_title' graceful close rc=$case_close_rc$shot_note"
        else
            linux_fail "GUI size $size" "found=$case_found alive=$case_alive rect='$case_rect' geometry='$case_geom' app_id='$case_app_id' title='$case_title' close_rc=$case_close_rc crash='$case_crash' log=$(last_detail "$case_log")"
        fi
    done

    # 8d. Output scaling 100/125/150/200% with a physical output large enough
    # that the logical size stays above the 900x620 window minimum.
    sway_msg output HEADLESS-1 resolution 2560x1440 >/dev/null 2>&1 || true
    for scale in 1 1.25 1.5 2; do
        case "$scale" in
            1) pct=100 ;;
            1.25) pct=125 ;;
            1.5) pct=150 ;;
            2) pct=200 ;;
            *) pct="$scale" ;;
        esac
        set_scale="$(sway_msg output HEADLESS-1 scale "$scale" 2>&1 || true)"
        if ! printf '%s\n' "$set_scale" | jq -e '.[0].success == true' >/dev/null 2>&1; then
            linux_skip "GUI scaling ${pct}%" "headless sway rejected scale $scale: $(printf '%s' "$set_scale" | tr '\n' ' ' | cut -c1-160)"
            continue
        fi
        sleep 0.2
        out_info="$(sway_msg -t get_outputs 2>/dev/null | jq -c '.[] | select(.name == "HEADLESS-1") | {rect, scale}' || true)"
        reported_scale="$(printf '%s\n' "$out_info" | jq -r '.scale // empty' 2>/dev/null || true)"
        out_rect="$(printf '%s\n' "$out_info" | jq -r '((.rect.width|tostring) + "x" + (.rect.height|tostring))' 2>/dev/null || true)"
        if [[ -z "$reported_scale" ]] || ! awk -v a="$reported_scale" -v b="$scale" 'BEGIN { exit !(a + 0 == b + 0) }'; then
            linux_skip "GUI scaling ${pct}%" "compositor reported scale '${reported_scale:-unavailable}' for requested $scale"
            continue
        fi
        expected_w="$(awk -v p=2560 -v s="$scale" 'BEGIN { printf "%d", int(p / s + 1e-9) }')"
        expected_h="$(awk -v p=1440 -v s="$scale" 'BEGIN { printf "%d", int(p / s + 1e-9) }')"
        expected="${expected_w}x${expected_h}"
        if [[ "$out_rect" != "$expected" ]]; then
            linux_skip "GUI scaling ${pct}%" "logical output rect '$out_rect' differs from expected '$expected'"
            continue
        fi
        scale_data="$gui_iso/data-scale-$scale"
        mkdir -p "$scale_data"
        run_gui_case "$scale_data" "$gui_iso/gui-scale-$scale.log" "sigilnest" "$gui_iso/screenshots/scale-$scale.png"
        shot_note=""
        if [[ "$case_shot_ok" -eq 1 ]]; then
            screenshot_count=$((screenshot_count + 1))
            shot_note=" screenshot=yes"
        fi
        if [[ "$case_found" -eq 1 && "$case_alive" -eq 1 && "$case_app_id" == "$app_id" \
            && "$case_title" == "SigilNest" && "$case_rect" == "$expected" \
            && -z "$case_crash" && "$case_close_rc" == "0" ]]; then
            linux_pass "GUI scaling ${pct}%" "scale=$reported_scale logical=$expected rect=$case_rect geometry=$case_geom app_id=$case_app_id title='$case_title' graceful close rc=$case_close_rc$shot_note"
        else
            linux_fail "GUI scaling ${pct}%" "scale=$reported_scale expected=$expected found=$case_found alive=$case_alive rect='$case_rect' geometry='$case_geom' app_id='$case_app_id' title='$case_title' close_rc=$case_close_rc crash='$case_crash' log=$(last_detail "$case_log")"
        fi
    done

    # 8e. Theme persistence in isolated config.toml.
    sway_msg output HEADLESS-1 resolution 1280x800 >/dev/null 2>&1 || true
    sway_msg output HEADLESS-1 scale 1 >/dev/null 2>&1 || true
    declare -A theme_lum=()
    for theme in dark light system; do
        theme_data="$gui_iso/data-theme-$theme"
        mkdir -p "$theme_data"
        if ! run_cli "$theme_data" config init >"$gui_iso/theme-$theme-init.log" 2>&1; then
            linux_fail "GUI theme $theme" "config init failed: $(last_detail "$gui_iso/theme-$theme-init.log")"
            continue
        fi
        theme_cfg="$theme_data/config.toml"
        if ! grep -q '^ui_theme = ' "$theme_cfg"; then
            linux_fail "GUI theme $theme" "config.toml missing ui_theme: $(last_detail "$theme_cfg")"
            continue
        fi
        sed -i "s/^ui_theme = .*/ui_theme = \"$theme\"/" "$theme_cfg"
        theme_shot="$gui_iso/screenshots/theme-$theme.png"
        run_gui_case "$theme_data" "$gui_iso/gui-theme-$theme.log" "sigilnest" "$theme_shot"
        shot_note=""
        lum=""
        if [[ "$case_shot_ok" -eq 1 ]]; then
            screenshot_count=$((screenshot_count + 1))
            shot_note=" screenshot=yes"
            if lum="$(screenshot_luminance "$theme_shot" 2>/dev/null)"; then
                if [[ ! "$lum" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
                    lum=""
                fi
            else
                lum=""
            fi
            if [[ -n "$lum" ]]; then
                theme_lum["$theme"]="$lum"
                shot_note="$shot_note luminance=$lum"
            fi
        fi
        persisted=0
        if grep -qx "ui_theme = \"$theme\"" "$theme_cfg"; then
            persisted=1
        fi
        effective="$(run_cli "$theme_data" config 2>/dev/null | grep -m1 '^ui_theme = ' || true)"
        if [[ "$case_found" -eq 1 && "$case_alive" -eq 1 && "$case_app_id" == "$app_id" \
            && "$case_title" == "SigilNest" && -z "$case_crash" && "$case_close_rc" == "0" \
            && "$persisted" -eq 1 && "$effective" == "ui_theme = \"$theme\"" ]]; then
            linux_pass "GUI theme $theme" "persisted=yes effective=$effective close rc=$case_close_rc$shot_note"
        else
            linux_fail "GUI theme $theme" "found=$case_found alive=$case_alive app_id='$case_app_id' title='$case_title' persisted=$persisted effective='$effective' close_rc=$case_close_rc crash='$case_crash' log=$(last_detail "$case_log")"
        fi
    done

    if [[ -n "${theme_lum[dark]:-}" && -n "${theme_lum[light]:-}" ]]; then
        if awk -v d="${theme_lum[dark]}" -v l="${theme_lum[light]}" 'BEGIN { exit !(l - d >= 50) }'; then
            linux_pass "GUI theme rendering" "dark luminance=${theme_lum[dark]}, light luminance=${theme_lum[light]} (light visibly brighter)"
        else
            linux_fail "GUI theme rendering" "dark luminance=${theme_lum[dark]}, light luminance=${theme_lum[light]} (expected light to be brighter)"
        fi
    else
        linux_skip "GUI theme rendering" "screenshot luminance comparison unavailable (grim/PIL/magick missing)"
    fi

    if [[ "$have_grim" -ne 1 ]]; then
        linux_skip "GUI screenshots" "grim not installed; screenshots not captured"
    elif [[ "$screenshot_count" -gt 0 ]]; then
        linux_pass "GUI screenshots" "$screenshot_count PNG(s) captured in temporary work dir only"
    else
        linux_skip "GUI screenshots" "grim present but no screenshots captured"
    fi

    if [[ -n "$sway_pid" ]] && kill -0 "$sway_pid" 2>/dev/null; then
        kill -TERM "$sway_pid" 2>/dev/null || true
    fi
    if [[ -n "$sway_pid" ]]; then
        wait "$sway_pid" 2>/dev/null || true
    fi
    sway_pid=""
    return 0
}

if ! linux_have sway || ! linux_have swaymsg; then
    gui_reason="sway/swaymsg not available for isolated headless Wayland"
    linux_skip "GUI window identity" "$gui_reason"
    linux_skip "sigilnest-gui entrypoint" "$gui_reason"
    linux_skip "GUI sizes" "$gui_reason"
    linux_skip "GUI scaling" "$gui_reason"
    linux_skip "GUI theme persistence" "$gui_reason"
elif ! linux_have jq; then
    gui_reason="jq not available to inspect sway window tree"
    linux_skip "GUI window identity" "$gui_reason"
    linux_skip "sigilnest-gui entrypoint" "$gui_reason"
    linux_skip "GUI sizes" "$gui_reason"
    linux_skip "GUI scaling" "$gui_reason"
    linux_skip "GUI theme persistence" "$gui_reason"
else
    run_gui_tests
fi

linux_summary
