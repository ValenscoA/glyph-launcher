#!/usr/bin/env bash
# Shared helpers for the SigilNest Flatpak build and verification scripts.
# shellcheck shell=bash

if [[ -n "${SIGILNEST_FLATPAK_LIB_SH:-}" ]]; then
    return 0
fi
SIGILNEST_FLATPAK_LIB_SH=1

SIGILNEST_FLATPAK_APP_ID="com.sigilnest.launcher"
SIGILNEST_FLATPAK_RUNTIME="org.freedesktop.Platform"
SIGILNEST_FLATPAK_SDK="org.freedesktop.Sdk"
# Freedesktop 24.08 reached EOL in 2026-09; 26.08 is current and supported
# until 2028-09. See packaging/linux/flatpak/README.md for the rationale.
SIGILNEST_FLATPAK_RUNTIME_VERSION="${SIGILNEST_FLATPAK_RUNTIME_VERSION:-26.08}"
SIGILNEST_FLATPAK_BRANCH="${SIGILNEST_FLATPAK_BRANCH:-master}"
SIGILNEST_FLATPAK_FLATHUB_REPO="https://dl.flathub.org/repo/flathub.flatpakrepo"
_SIGILNEST_FLATPAK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SIGILNEST_FLATPAK_TEMPLATE="$_SIGILNEST_FLATPAK_DIR/com.sigilnest.launcher.yml.in"
SIGILNEST_FLATPAK_COMMITTED_MANIFEST="$_SIGILNEST_FLATPAK_DIR/com.sigilnest.launcher.yml"

flatpak_artifact_filename() {
    local version="$1"
    local arch="$2"
    printf '%s-%s-%s.flatpak\n' "$SIGILNEST_FLATPAK_APP_ID" "$version" "$arch"
}

flatpak_sums_filename() {
    local version="$1"
    local arch="$2"
    printf 'SigilNest-%s-linux-%s-SHA256SUMS.txt\n' "$version" "$arch"
}

# Render the committed manifest template into <dest_dir> with a self-contained
# local stage copy, so flatpak-builder needs no network sources.
flatpak_render_manifest() {
    local stage="$1"
    local dest_dir="$2"
    mkdir -p "$dest_dir"
    rm -rf "$dest_dir/stage"
    cp -a "$stage/." "$dest_dir/stage/"
    chmod 0755 "$dest_dir/stage/usr/bin/sigilnest"
    if [[ -f "$dest_dir/stage/usr/bin/sigilnest-gui" ]]; then
        chmod 0755 "$dest_dir/stage/usr/bin/sigilnest-gui"
    fi
    sed \
        -e "s|@RUNTIME_VERSION@|$SIGILNEST_FLATPAK_RUNTIME_VERSION|g" \
        -e "s|@STAGE_DIR@|stage|g" \
        "$SIGILNEST_FLATPAK_TEMPLATE" > "$dest_dir/$SIGILNEST_FLATPAK_APP_ID.yml"
    printf '%s\n' "$dest_dir/$SIGILNEST_FLATPAK_APP_ID.yml"
}

# Create an isolated Flatpak/HOME/XDG environment root. Never point this at
# the owner's real HOME, XDG dirs, keyrings, or Flatpak installations.
flatpak_env_init() {
    local root="$1"
    mkdir -p \
        "$root/home" \
        "$root/xdg-data" \
        "$root/xdg-config" \
        "$root/xdg-cache" \
        "$root/runtime" \
        "$root/tmp" \
        "$root/flatpak-user" \
        "$root/flatpak-system"
    chmod 0700 "$root/runtime"
}

# Run a command on the host with only the isolated environment variables.
flatpak_run_host_isolated() {
    local root="$1"
    shift
    env -i \
        PATH="/usr/local/bin:/usr/bin:/bin" \
        LANG="${LANG:-C.UTF-8}" \
        HOME="$root/home" \
        XDG_DATA_HOME="$root/xdg-data" \
        XDG_CONFIG_HOME="$root/xdg-config" \
        XDG_CACHE_HOME="$root/xdg-cache" \
        XDG_RUNTIME_DIR="$root/runtime" \
        TMPDIR="$root/tmp" \
        FLATPAK_USER_DIR="$root/flatpak-user" \
        FLATPAK_SYSTEM_DIR="$root/flatpak-system" \
        "$@"
}

flatpak_host_build_tools() {
    command -v flatpak >/dev/null 2>&1 && command -v flatpak-builder >/dev/null 2>&1
}

flatpak_bwrap_works() {
    command -v bwrap >/dev/null 2>&1 || return 1
    bwrap --unshare-user --ro-bind / / -- true >/dev/null 2>&1
}

flatpak_host_usable() {
    flatpak_host_build_tools && flatpak_bwrap_works
}

# Merge <filename> into the shared per-arch SHA256SUMS file without dropping
# entries written by other formats, replacing only an older entry for the same
# filename and keeping the file sorted by relative path.
flatpak_merge_sha256() {
    local dir="$1"
    local filename="$2"
    local sums="$3"
    local lock_dir lock sums_name tmp
    lock_dir="$(linux_build_dir)/locks"
    mkdir -p "$lock_dir"
    sums_name="$(basename "$sums")"
    lock="$lock_dir/${sums_name}.lock"
    (
        flock -x 9
        tmp="$(mktemp "$dir/.${filename}.XXXXXX")"
        if [[ -f "$sums" ]]; then
            awk -v name="$filename" '$2 != name { print }' "$sums" > "$tmp"
        fi
        printf '%s  %s\n' "$(linux_sha256 "$dir/$filename")" "$filename" >> "$tmp"
        LC_ALL=C sort -k2 "$tmp" -o "$tmp"
        chmod 0644 "$tmp"
        mv -f "$tmp" "$sums"
        chmod 0644 "$sums"
    ) 9>"$lock"
}

# Validate the parsed manifest JSON (from `flatpak-builder --show-manifest`).
# Prints a one-line reason and returns non-zero on failure.
flatpak_validate_manifest_json() {
    local json="$1"
    local expected_runtime_version="${2:-$SIGILNEST_FLATPAK_RUNTIME_VERSION}"
    python3 - "$json" "$expected_runtime_version" <<'PY'
import json
import sys

path, expected_rv = sys.argv[1], sys.argv[2]
with open(path, encoding="utf-8") as fh:
    m = json.load(fh)

errors = []
if m.get("id") != "com.sigilnest.launcher":
    errors.append(f"app-id is {m.get('id')!r}")
if m.get("runtime") != "org.freedesktop.Platform":
    errors.append(f"runtime is {m.get('runtime')!r}")
if m.get("sdk") != "org.freedesktop.Sdk":
    errors.append(f"sdk is {m.get('sdk')!r}")
if str(m.get("runtime-version", "")) != expected_rv:
    errors.append(f"runtime-version is {m.get('runtime-version')!r} (expected {expected_rv!r})")
if m.get("command") != "sigilnest":
    errors.append(f"command is {m.get('command')!r}")
modules = m.get("modules") or []
if not modules:
    errors.append("no modules defined")
else:
    mod = modules[0]
    if mod.get("buildsystem") != "simple":
        errors.append(f"first module buildsystem is {mod.get('buildsystem')!r}")
    cmds = mod.get("build-commands") or []
    joined = "\n".join(cmds)
    required_paths = [
        "/app/bin/sigilnest",
        "/app/bin/sigilnest-gui",
        "/app/share/applications/com.sigilnest.launcher.desktop",
        "/app/share/metainfo/com.sigilnest.launcher.metainfo.xml",
        "/app/share/icons/hicolor/scalable/apps/com.sigilnest.launcher.svg",
        "/app/share/licenses/com.sigilnest.launcher/LICENSE",
        "/app/share/licenses/com.sigilnest.launcher/THIRD-PARTY.md",
    ]
    for required in required_paths:
        if required not in joined:
            errors.append(f"build-commands missing install of {required}")
    sources = mod.get("sources") or []
    if not sources:
        errors.append("no sources defined")
    for src in sources:
        if src.get("type") not in ("dir", "file"):
            errors.append(f"non-local source type {src.get('type')!r}")
        if "path" not in src:
            errors.append(f"source missing local path: {src!r}")
        if any(k in src for k in ("url", "git", "commit", "tag", "sha256")):
            errors.append(f"source is not a plain local file/dir: {src!r}")

args = m.get("finish-args") or []
# Strict allowlist: every approved permission must be justified in
# packaging/linux/flatpak/README.md. Any new/unknown argument fails closed.
approved_args = {
    "--share=network",
    "--share=ipc",
    "--socket=wayland",
    "--socket=fallback-x11",
    "--device=dri",
    "--socket=pulseaudio",
    "--talk-name=org.freedesktop.secrets",
}
for req in sorted(approved_args):
    if req not in args:
        errors.append(f"missing finish-arg {req}")
unknown = [a for a in args if a not in approved_args]
if unknown:
    errors.append(f"unapproved finish-arg(s): {unknown}")
if len(args) != len(set(args)):
    errors.append("duplicate finish-arg(s)")

if errors:
    print("; ".join(errors))
    sys.exit(1)
print(f"id={m['id']} runtime={m['runtime']}//{m['runtime-version']} sdk={m['sdk']} command={m['command']} modules={len(modules)} finish-args={len(args)}")
PY
}

# Fallback manifest validation using PyYAML (used only when flatpak-builder is
# unavailable on both host and rootfs). Returns 2 if PyYAML is unavailable.
flatpak_validate_yaml_manifest() {
    local manifest="$1"
    local expected_runtime_version="${2:-$SIGILNEST_FLATPAK_RUNTIME_VERSION}"
    local tmp
    tmp="$(mktemp "${TMPDIR:-/tmp}/sigilnest-flatpak-manifest.XXXXXX")"
    if ! python3 - "$manifest" "$tmp" <<'PY'
import json
import sys
try:
    import yaml
except ImportError:
    sys.exit(2)
with open(sys.argv[1], encoding="utf-8") as fh:
    data = yaml.safe_load(fh)
if not isinstance(data, dict):
    sys.exit(1)
if "app-id" in data:
    data["id"] = data.pop("app-id")
with open(sys.argv[2], "w", encoding="utf-8") as fh:
    json.dump(data, fh)
PY
    then
        local rc=$?
        rm -f "$tmp"
        return "$rc"
    fi
    local rc=0
    flatpak_validate_manifest_json "$tmp" "$expected_runtime_version" || rc=$?
    rm -f "$tmp"
    return "$rc"
}
