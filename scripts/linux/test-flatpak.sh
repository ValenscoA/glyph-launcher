#!/usr/bin/env bash
# Verify a SigilNest Flatpak bundle and the committed Flatpak manifest.
#
# All Flatpak operations use an isolated HOME/XDG/FLATPAK_USER_DIR and
# FLATPAK_SYSTEM_DIR under a temporary work directory; the owner's real
# Flatpak repositories, applications, data directories and keyrings are never
# touched.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/linux/common.sh
source "$script_dir/common.sh"
# shellcheck source=scripts/linux/lib/rootfs.sh
source "$script_dir/lib/rootfs.sh"
# shellcheck source=packaging/linux/flatpak/lib.sh
source "$(linux_repo_root)/packaging/linux/flatpak/lib.sh"

usage() {
    cat <<'EOF'
Usage: scripts/linux/test-flatpak.sh [--artifact <path>] [--help]

Verifies the SigilNest Flatpak manifest (syntax/fields/finish args), desktop
and AppStream metadata, artifact checksum, bundle contents, isolated install,
CLI and offline-account behavior, isolated keyring, optional managed Java,
headless GUI startup, reinstall/upgrade, removal, and preservation of
~/.var/app/com.sigilnest.launcher data.

Options:
  --artifact <path>  Flatpak bundle to test (default: dist/linux/out for host arch)
  --help             Show this help
EOF
}

artifact=""
artifact_provided=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --artifact)
            [[ $# -ge 2 ]] || linux_die "missing argument" "--artifact requires a value"
            artifact="$2"
            artifact_provided=1
            shift 2
            ;;
        --artifact=*)
            artifact="${1#*=}"
            artifact_provided=1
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

if [[ -n "${SIGILNEST_TMP:-}" ]]; then
    work_root="$SIGILNEST_TMP"
elif [[ -n "${TMPDIR:-}" && "${TMPDIR}" != "/tmp" && "${TMPDIR}" != "/tmp/" ]]; then
    work_root="$TMPDIR"
else
    work_root="$(linux_build_dir)/tmp"
fi
mkdir -p "$work_root"
export TMPDIR="$work_root"
work="$(mktemp -d "$work_root/sigilnest-flatpak-test.XXXXXX")"
linux_cleanup_register "$work"
mkdir -p "$work/cwd"
rootfs_name="ubuntu2404"
fp_dbus_pids=()
cleanup_flatpak_test() {
    local pid
    for pid in "${fp_dbus_pids[@]:-}"; do
        if [[ -n "$pid" ]]; then
            kill "$pid" 2>/dev/null || true
        fi
    done
    if [[ -n "${work:-}" && -e "$work" ]]; then
        chmod -R u+rwX "$work" 2>/dev/null || true
    fi
    linux_cleanup
}
trap cleanup_flatpak_test EXIT
trap 'cleanup_flatpak_test; exit 130' INT
trap 'cleanup_flatpak_test; exit 143' TERM

host_arch="$(linux_arch)"
if [[ -z "$artifact" ]]; then
    artifact_version="$(linux_version)"
    artifact_arch="$host_arch"
    artifact="$(linux_out_dir)/$(flatpak_artifact_filename "$artifact_version" "$artifact_arch")"
else
    artifact_version=""
    artifact_arch=""
fi
artifact_name="$(basename "$artifact")"
if [[ "$artifact_name" =~ ^com\.sigilnest\.launcher-(.+)-(x86_64|aarch64)\.flatpak$ ]]; then
    artifact_version="${BASH_REMATCH[1]}"
    artifact_arch="${BASH_REMATCH[2]}"
    artifact_name_ok=1
else
    artifact_name_ok=0
    if [[ -z "$artifact_version" ]]; then
        artifact_version="$(linux_version)"
        artifact_arch="$host_arch"
    fi
fi
if [[ -f "$artifact" ]]; then
    artifact="$(cd "$(dirname "$artifact")" && pwd -P)/$(basename "$artifact")"
fi

# --- Helpers ---------------------------------------------------------------

rootfs_flatpak_builder_available() {
    linux_have bwrap || return 1
    rootfs_fetch "$rootfs_name" >/dev/null 2>&1 || return 1
    rootfs_run "$rootfs_name" --work "$work" --no-repo -- bash -c 'command -v flatpak-builder >/dev/null 2>&1' >/dev/null 2>&1
}

rootfs_validator_available() {
    local cmd="$1"
    linux_have bwrap || return 1
    rootfs_fetch "$rootfs_name" >/dev/null 2>&1 || return 1
    rootfs_run "$rootfs_name" --work "$work" --no-repo -- bash -c 'command -v "$1" >/dev/null 2>&1' _ "$cmd" >/dev/null 2>&1
}

# Produce flatpak-builder's parsed JSON manifest using host tools, the rootfs
# harness, or return non-zero so the caller can fall back to PyYAML.
manifest_json_from() {
    local manifest="$1"
    local out="$2"
    local log="$3"
    if linux_have flatpak-builder; then
        if flatpak-builder --show-manifest "$manifest" >"$out" 2>"$log"; then
            return 0
        fi
    fi
    if rootfs_flatpak_builder_available; then
        cp "$manifest" "$work/parse-manifest.yml"
        if rootfs_run "$rootfs_name" --work "$work" --no-repo -- bash -c \
            'flatpak-builder --show-manifest /work/parse-manifest.yml > /work/parse-manifest.json 2> /work/parse-manifest.log'; then
            cp "$work/parse-manifest.json" "$out"
            cp "$work/parse-manifest.log" "$log" 2>/dev/null || true
            return 0
        fi
        cp "$work/parse-manifest.log" "$log" 2>/dev/null || true
    fi
    return 1
}

validate_manifest_label() {
    local label="$1"
    local manifest="$2"
    local json_out="$3"
    local log="$4"
    if manifest_json_from "$manifest" "$json_out" "$log"; then
        local detail
        if detail="$(flatpak_validate_manifest_json "$json_out" "$SIGILNEST_FLATPAK_RUNTIME_VERSION" 2>&1)"; then
            linux_pass "$label" "$detail"
            return 0
        fi
        linux_fail "$label" "$detail"
        return 1
    fi
    if linux_have python3; then
        local yaml_rc=0
        local detail=""
        detail="$(flatpak_validate_yaml_manifest "$manifest" "$SIGILNEST_FLATPAK_RUNTIME_VERSION" 2>&1)" || yaml_rc=$?
        if [[ "$yaml_rc" -eq 0 ]]; then
            linux_pass "$label" "$detail (PyYAML fallback)"
            return 0
        fi
        if [[ "$yaml_rc" -eq 2 ]]; then
            linux_skip "$label" "flatpak-builder unavailable and PyYAML not installed"
            return 0
        fi
        linux_fail "$label" "$detail"
        return 1
    fi
    linux_skip "$label" "flatpak-builder and python3 unavailable"
    return 0
}

validate_desktop() {
    local file="$1"
    local label="${2:-desktop-file-validate}"
    local detail=""
    if linux_have desktop-file-validate; then
        if detail="$(desktop-file-validate "$file" 2>&1)"; then
            linux_pass "$label" "com.sigilnest.launcher.desktop valid"
        else
            linux_fail "$label" "$(tr '\n' ' ' <<<"$detail" | cut -c1-300)"
        fi
    elif rootfs_validator_available desktop-file-validate; then
        cp "$file" "$work/validate.desktop"
        if detail="$(rootfs_run "$rootfs_name" --work "$work" --no-repo -- desktop-file-validate /work/validate.desktop 2>&1)"; then
            linux_pass "$label" "com.sigilnest.launcher.desktop valid (rootfs)"
        else
            linux_fail "$label" "$(tr '\n' ' ' <<<"$detail" | cut -c1-300)"
        fi
    else
        linux_skip "$label" "desktop-file-validate unavailable on host and rootfs"
    fi
}

validate_metainfo() {
    local file="$1"
    local label="${2:-appstreamcli-validate}"
    local detail=""
    if linux_have appstreamcli; then
        if detail="$(appstreamcli validate --no-net "$file" 2>&1)"; then
            linux_pass "$label" "com.sigilnest.launcher.metainfo.xml valid"
        else
            linux_fail "$label" "$(tr '\n' ' ' <<<"$detail" | cut -c1-300)"
        fi
    elif rootfs_validator_available appstreamcli; then
        cp "$file" "$work/validate.metainfo.xml"
        if detail="$(rootfs_run "$rootfs_name" --work "$work" --no-repo -- appstreamcli validate --no-net /work/validate.metainfo.xml 2>&1)"; then
            linux_pass "$label" "com.sigilnest.launcher.metainfo.xml valid (rootfs)"
        else
            linux_fail "$label" "$(tr '\n' ' ' <<<"$detail" | cut -c1-300)"
        fi
    else
        linux_skip "$label" "appstreamcli unavailable on host and rootfs"
    fi
}

check_finish_args_json() {
    local json="$1"
    python3 - "$json" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as fh:
    m = json.load(fh)
args = m.get("finish-args") or []
approved = {
    "--share=network",
    "--share=ipc",
    "--socket=wayland",
    "--socket=fallback-x11",
    "--device=dri",
    "--socket=pulseaudio",
    "--talk-name=org.freedesktop.secrets",
}
missing = sorted(a for a in approved if a not in args)
unknown = [a for a in args if a not in approved]
if len(args) != len(set(args)):
    unknown.append("duplicate finish-arg")
if missing or unknown:
    print(f"missing={missing} unapproved={unknown}")
    sys.exit(1)
print("strictly approved finish args: " + ", ".join(args))
PY
}

check_finish_args_yaml() {
    local manifest="$1"
    python3 - "$manifest" <<'PY'
import sys
try:
    import yaml
except ImportError:
    sys.exit(2)
with open(sys.argv[1], encoding="utf-8") as fh:
    m = yaml.safe_load(fh)
args = m.get("finish-args") or []
approved = {
    "--share=network",
    "--share=ipc",
    "--socket=wayland",
    "--socket=fallback-x11",
    "--device=dri",
    "--socket=pulseaudio",
    "--talk-name=org.freedesktop.secrets",
}
missing = sorted(a for a in approved if a not in args)
unknown = [a for a in args if a not in approved]
if len(args) != len(set(args)):
    unknown.append("duplicate finish-arg")
if missing or unknown:
    print(f"missing={missing} unapproved={unknown}")
    sys.exit(1)
print("strictly approved finish args: " + ", ".join(args))
PY
}

check_bundle_metadata() {
    local metadata_file="$1"
    local expected_arch="$2"
    local expected_runtime_version="$3"
    python3 - "$metadata_file" "$expected_arch" "$expected_runtime_version" <<'PY'
import configparser
import sys

path, arch, runtime_version = sys.argv[1], sys.argv[2], sys.argv[3]
cp = configparser.ConfigParser(interpolation=None, strict=True)
try:
    cp.read(path, encoding="utf-8")
except Exception as exc:
    print(f"cannot parse metadata: {exc}")
    sys.exit(1)
errors = []
allowed_sections = {"Application", "Context", "Session Bus Policy"}
unexpected_sections = sorted(set(cp.sections()) - allowed_sections)
if unexpected_sections:
    errors.append(f"unexpected metadata sections: {unexpected_sections}")
app = cp["Application"] if cp.has_section("Application") else {}
if app.get("name") != "com.sigilnest.launcher":
    errors.append(f"metadata name={app.get('name')!r}")
if app.get("command") != "sigilnest":
    errors.append(f"metadata command={app.get('command')!r}")
for key, prefix in (("runtime", "org.freedesktop.Platform"), ("sdk", "org.freedesktop.Sdk")):
    value = app.get(key, "")
    parts = value.split("/")
    if parts != [prefix, arch, runtime_version]:
        errors.append(f"metadata {key}={value!r} (expected {prefix}/{arch}/{runtime_version})")
ctx = cp["Context"] if cp.has_section("Context") else {}
allowed_ctx_keys = {"shared", "sockets", "devices"}
if set(ctx.keys()) != allowed_ctx_keys:
    errors.append(f"Context keys={sorted(ctx.keys())} (expected exactly {sorted(allowed_ctx_keys)})")
def as_set(value):
    return {item for item in value.split(";") if item}
if as_set(ctx.get("shared", "")) != {"network", "ipc"}:
    errors.append(f"shared={ctx.get('shared')!r}")
if as_set(ctx.get("sockets", "")) != {"x11", "wayland", "pulseaudio", "fallback-x11"}:
    errors.append(f"sockets={ctx.get('sockets')!r}")
if as_set(ctx.get("devices", "")) != {"dri"}:
    errors.append(f"devices={ctx.get('devices')!r}")
policy = cp["Session Bus Policy"] if cp.has_section("Session Bus Policy") else {}
if dict(policy.items()) != {"org.freedesktop.secrets": "talk"}:
    errors.append(f"Session Bus Policy={dict(policy.items())!r}")
if errors:
    print("; ".join(errors))
    sys.exit(1)
print("metadata permissions match strict allowlist (shared=network,ipc; sockets=wayland,fallback-x11,pulseaudio,x11; devices=dri; secrets=talk)")
PY
}

# --- Static validation -----------------------------------------------------

validate_manifest_label "manifest-committed" "$SIGILNEST_FLATPAK_COMMITTED_MANIFEST" "$work/committed.json" "$work/committed.log"

stage_for_assets=""
if [[ -n "$artifact_arch" ]]; then
    candidate_stage="$(linux_stage_root "$artifact_arch")"
    if [[ -x "$candidate_stage/usr/bin/sigilnest" && -x "$candidate_stage/usr/bin/sigilnest-gui" ]]; then
        stage_for_assets="$candidate_stage"
    fi
fi
if [[ -z "$stage_for_assets" ]]; then
    candidate_stage="$(linux_stage_root "$host_arch")"
    if [[ -x "$candidate_stage/usr/bin/sigilnest" && -x "$candidate_stage/usr/bin/sigilnest-gui" ]]; then
        stage_for_assets="$candidate_stage"
    fi
fi

rendered_manifest=""
if [[ -n "$stage_for_assets" ]]; then
    rendered_manifest="$(flatpak_render_manifest "$stage_for_assets" "$work/rendered")"
    validate_manifest_label "manifest-template" "$rendered_manifest" "$work/rendered.json" "$work/rendered.log"
else
    linux_skip "manifest-template" "staged release tree missing; run scripts/linux/build-linux.sh first"
fi

finish_json=""
if [[ -s "$work/rendered.json" ]]; then
    finish_json="$work/rendered.json"
elif [[ -s "$work/committed.json" ]]; then
    finish_json="$work/committed.json"
fi
if [[ -n "$finish_json" ]]; then
    if detail="$(check_finish_args_json "$finish_json" 2>&1)"; then
        linux_pass "finish-args" "$detail"
    else
        linux_fail "finish-args" "$detail"
    fi
elif [[ -n "$rendered_manifest" ]] && linux_have python3; then
    yaml_rc=0
    detail="$(check_finish_args_yaml "$rendered_manifest" 2>&1)" || yaml_rc=$?
    if [[ "$yaml_rc" -eq 0 ]]; then
        linux_pass "finish-args" "$detail (PyYAML)"
    elif [[ "$yaml_rc" -eq 2 ]]; then
        linux_skip "finish-args" "no parsed manifest and PyYAML unavailable"
    else
        linux_fail "finish-args" "$detail"
    fi
else
    linux_skip "finish-args" "no parsed manifest available"
fi

if [[ -n "$rendered_manifest" ]]; then
    desktop_asset="$work/rendered/stage/usr/share/applications/com.sigilnest.launcher.desktop"
    metainfo_asset="$work/rendered/stage/usr/share/metainfo/com.sigilnest.launcher.metainfo.xml"
elif [[ -n "$stage_for_assets" ]]; then
    desktop_asset="$stage_for_assets/usr/share/applications/com.sigilnest.launcher.desktop"
    metainfo_asset="$stage_for_assets/usr/share/metainfo/com.sigilnest.launcher.metainfo.xml"
else
    desktop_asset="$(linux_repo_root)/packaging/linux/desktop/com.sigilnest.launcher.desktop"
    metainfo_asset="$(linux_repo_root)/packaging/linux/desktop/com.sigilnest.launcher.metainfo.xml"
fi
validate_desktop "$desktop_asset"
validate_metainfo "$metainfo_asset"

# --- Artifact resolution ---------------------------------------------------

skip_artifact_tests=0
if [[ ! -f "$artifact" ]]; then
    if [[ "$artifact_provided" -eq 1 ]]; then
        linux_fail "artifact" "not found: $artifact"
        skip_artifact_tests=1
    else
        linux_info "artifact" "default bundle missing; invoking scripts/linux/build-flatpak.sh"
        build_log="$work/build-flatpak.log"
        if ! "$(linux_repo_root)/scripts/linux/build-flatpak.sh" \
            --arch "$artifact_arch" --version "$artifact_version" \
            --output-dir "$(dirname "$artifact")" >"$build_log" 2>&1; then
            :
        fi
        if [[ ! -f "$artifact" ]]; then
            blocker="$(grep -E '\[FAIL\]|bwrap|uid map|Operation not permitted|error|Error' "$build_log" | tail -n 1 | cut -c1-300 || true)"
            [[ -n "$blocker" ]] || blocker="$(tail -n 1 "$build_log" | cut -c1-300 || true)"
            rootfs_run_ok=0
            if linux_have bwrap && rootfs_fetch "$rootfs_name" >/dev/null 2>&1; then
                if rootfs_run "$rootfs_name" --work "$work" --no-repo -- bash -c 'bwrap --unshare-user --ro-bind / / -- true' >/dev/null 2>&1; then
                    rootfs_run_ok=1
                fi
            fi
            if flatpak_host_usable || [[ "$rootfs_run_ok" -eq 1 ]]; then
                linux_fail "artifact" "build did not produce $artifact (${blocker:-see $build_log})"
            else
                linux_skip "artifact" "bundle not built: host flatpak/bubblewrap unavailable and rootfs nested user namespaces blocked (${blocker:-see $build_log})"
            fi
            skip_artifact_tests=1
        fi
    fi
fi

if [[ "$skip_artifact_tests" -eq 0 ]]; then
    artifact="$(cd "$(dirname "$artifact")" && pwd -P)/$(basename "$artifact")"
    artifact_name="$(basename "$artifact")"
    if [[ "$artifact_name_ok" -eq 0 ]]; then
        linux_fail "artifact-name" "unexpected name '$artifact_name' (expected com.sigilnest.launcher-<version>-<arch>.flatpak)"
    else
        linux_pass "artifact-name" "$artifact_name (version=$artifact_version arch=$artifact_arch)"
    fi

    sums_file="$(dirname "$artifact")/$(flatpak_sums_filename "$artifact_version" "$artifact_arch")"
    if [[ ! -f "$sums_file" ]]; then
        linux_fail "checksum" "missing shared checksum file $sums_file"
    else
        expected_sha="$(awk -v name="$artifact_name" '$2 == name { print $1; exit }' "$sums_file")"
        actual_sha="$(linux_sha256 "$artifact")"
        if [[ -z "$expected_sha" ]]; then
            linux_fail "checksum" "no entry for '$artifact_name' in $sums_file"
        elif [[ "$expected_sha" != "$actual_sha" ]]; then
            linux_fail "checksum" "SHA-256 mismatch (expected $expected_sha, got $actual_sha)"
        else
            linux_pass "checksum" "$artifact_name sha256=$actual_sha"
        fi
    fi

    # Backend selection for isolated Flatpak operations.
    fp_backend=""
    fp_run_ok=0
    fp_run_blocker=""
    fp_env_root="$work/fp-env"
    flatpak_env_init "$fp_env_root"
    if linux_have flatpak; then
        fp_backend="host"
        if flatpak_bwrap_works; then
            fp_run_ok=1
        else
            fp_run_blocker="$(bwrap --unshare-user --ro-bind / / -- true 2>&1 | head -n 1 | cut -c1-240 || true)"
        fi
    elif linux_have bwrap && rootfs_fetch "$rootfs_name" >/dev/null 2>&1 && \
        rootfs_run "$rootfs_name" --work "$work" --no-repo -- bash -c 'command -v flatpak >/dev/null 2>&1' >/dev/null 2>&1; then
        fp_backend="rootfs"
        if rootfs_run "$rootfs_name" --uid 1000 --work "$work" --no-repo --ro-bind /sys /sys -- bash -c 'bwrap --unshare-user --ro-bind / / -- true' >"$work/fp-nested-bwrap.log" 2>&1; then
            fp_run_ok=1
        else
            fp_run_blocker="$(head -n 1 "$work/fp-nested-bwrap.log" | cut -c1-240 || true)"
        fi
    fi

    if [[ -z "$fp_backend" ]]; then
        linux_skip "flatpak-backend" "flatpak unavailable on host and in rootfs harness; cannot install/inspect bundle"
    else
        linux_info "flatpak-backend" "$fp_backend"
        cp "$artifact" "$work/artifact.flatpak"
        chmod 0644 "$work/artifact.flatpak"
        bundle_path="$work/artifact.flatpak"
        [[ "$fp_backend" == "rootfs" ]] && bundle_path="/work/artifact.flatpak"

        fp_dbus_address=""
        fp_system_bus_address=""
        if linux_have dbus-daemon; then
            for bus in session system; do
                bus_name="sigilnest-fp-$$-$bus"
                dbus_out="$work/fp-$bus-bus.out"
                if dbus-daemon --session --address="unix:abstract=$bus_name" \
                    --fork --print-address=1 --print-pid=1 >"$dbus_out" 2>&1; then
                    dbus_pid="$(sed -n '2p' "$dbus_out")"
                    fp_dbus_pids+=("$dbus_pid")
                    if [[ "$bus" == "session" ]]; then
                        fp_dbus_address="unix:abstract=$bus_name"
                    else
                        fp_system_bus_address="unix:abstract=$bus_name"
                    fi
                fi
            done
        fi
        if [[ -z "$fp_dbus_address" || -z "$fp_system_bus_address" ]]; then
            linux_warn "private-dbus" "could not start private session/system dbus-daemon; Flatpak isolation may be incomplete"
        fi

        fp_host_exec() {
            local extra=()
            if [[ -n "${fp_dbus_address:-}" ]]; then
                extra+=("DBUS_SESSION_BUS_ADDRESS=$fp_dbus_address")
            fi
            if [[ -n "${fp_system_bus_address:-}" ]]; then
                extra+=("DBUS_SYSTEM_BUS_ADDRESS=$fp_system_bus_address")
            fi
            env -i \
                PATH="/usr/local/bin:/usr/bin:/bin" \
                LANG="${LANG:-C.UTF-8}" \
                HOME="$fp_env_root/home" \
                XDG_DATA_HOME="$fp_env_root/xdg-data" \
                XDG_CONFIG_HOME="$fp_env_root/xdg-config" \
                XDG_CACHE_HOME="$fp_env_root/xdg-cache" \
                XDG_RUNTIME_DIR="$fp_env_root/runtime" \
                TMPDIR="$fp_env_root/tmp" \
                FLATPAK_USER_DIR="$fp_env_root/flatpak-user" \
                FLATPAK_SYSTEM_DIR="$fp_env_root/flatpak-system" \
                "${extra[@]}" \
                "$@"
        }

        fp_flatpak() {
            if [[ "$fp_backend" == "host" ]]; then
                fp_host_exec flatpak --user "$@"
            else
                local bus_env=()
                if [[ -n "$fp_dbus_address" ]]; then
                    bus_env+=(--env "DBUS_SESSION_BUS_ADDRESS=$fp_dbus_address")
                fi
                if [[ -n "$fp_system_bus_address" ]]; then
                    bus_env+=(--env "DBUS_SYSTEM_BUS_ADDRESS=$fp_system_bus_address")
                fi
                rootfs_run "$rootfs_name" --uid 1000 --work "$work" --no-repo --ro-bind /sys /sys "${bus_env[@]}" -- bash -c '
                    set -e
                    export HOME=/work/fp-env/home
                    export XDG_DATA_HOME=/work/fp-env/xdg-data
                    export XDG_CONFIG_HOME=/work/fp-env/xdg-config
                    export XDG_CACHE_HOME=/work/fp-env/xdg-cache
                    export XDG_RUNTIME_DIR=/work/fp-env/runtime
                    export TMPDIR=/work/fp-env/tmp
                    export FLATPAK_USER_DIR=/work/fp-env/flatpak-user
                    export FLATPAK_SYSTEM_DIR=/work/fp-env/flatpak-system
                    exec "$@"
                ' _ flatpak --user "$@"
            fi
        }

        fp_have_cmd() {
            local cmd="$1"
            if [[ "$fp_backend" == "host" ]]; then
                linux_have "$cmd"
            else
                rootfs_run "$rootfs_name" --work "$work" --no-repo -- bash -c 'command -v "$1" >/dev/null 2>&1' _ "$cmd" >/dev/null 2>&1
            fi
        }

        user_dir="$fp_env_root/flatpak-user"
        data_dir="$fp_env_root/home/.var/app/$SIGILNEST_FLATPAK_APP_ID/data/sigilnest"

        # Runtime installation into the isolated user installation.
        runtime_ok=0
        if fp_flatpak remote-add --if-not-exists flathub "$SIGILNEST_FLATPAK_FLATHUB_REPO" >"$work/runtime.log" 2>&1 && \
            fp_flatpak install -y --noninteractive flathub "org.freedesktop.Platform//$SIGILNEST_FLATPAK_RUNTIME_VERSION" >>"$work/runtime.log" 2>&1; then
            runtime_ok=1
            linux_pass "runtime-install" "org.freedesktop.Platform//$SIGILNEST_FLATPAK_RUNTIME_VERSION in isolated user installation"
        else
            linux_fail "runtime-install" "$(tail -n 1 "$work/runtime.log" | cut -c1-300)"
        fi

        installed_ok=0
        if [[ "$runtime_ok" -eq 1 ]]; then
            if fp_flatpak install -y --noninteractive --bundle "$bundle_path" >"$work/install.log" 2>&1; then
                installed_ok=1
                linux_pass "bundle-install" "installed $artifact_name into isolated user installation"
            else
                linux_fail "bundle-install" "$(tail -n 1 "$work/install.log" | cut -c1-300)"
            fi
        else
            linux_skip "bundle-install" "runtime install failed; cannot install bundle"
        fi

        if [[ "$installed_ok" -eq 1 ]]; then
            # Metadata and permissions.
            info_out="$(fp_flatpak info "$SIGILNEST_FLATPAK_APP_ID" 2>&1 || true)"
            if grep -q "$SIGILNEST_FLATPAK_APP_ID" <<<"$info_out" && grep -q "org.freedesktop.Platform" <<<"$info_out"; then
                linux_pass "bundle-info" "flatpak info reports $SIGILNEST_FLATPAK_APP_ID with Freedesktop runtime"
            else
                linux_fail "bundle-info" "$(tr '\n' ' ' <<<"$info_out" | cut -c1-300)"
            fi

            meta_out="$(fp_flatpak info --show-metadata "$SIGILNEST_FLATPAK_APP_ID" 2>&1 || true)"
            printf '%s\n' "$meta_out" > "$work/bundle-metadata.txt"
            if detail="$(check_bundle_metadata "$work/bundle-metadata.txt" "$artifact_arch" "$SIGILNEST_FLATPAK_RUNTIME_VERSION" 2>&1)"; then
                linux_pass "bundle-permissions" "$detail"
            else
                linux_fail "bundle-permissions" "$detail"
            fi

            # Deployed files.
            files_root="$user_dir/app/$SIGILNEST_FLATPAK_APP_ID/current/active/files"
            missing_files=()
            [[ -x "$files_root/bin/sigilnest" ]] || missing_files+=("bin/sigilnest")
            [[ -x "$files_root/bin/sigilnest-gui" ]] || missing_files+=("bin/sigilnest-gui")
            [[ -f "$files_root/share/applications/com.sigilnest.launcher.desktop" ]] || missing_files+=("share/applications/com.sigilnest.launcher.desktop")
            [[ -f "$files_root/share/metainfo/com.sigilnest.launcher.metainfo.xml" ]] || missing_files+=("share/metainfo/com.sigilnest.launcher.metainfo.xml")
            [[ -f "$files_root/share/icons/hicolor/scalable/apps/com.sigilnest.launcher.svg" ]] || missing_files+=("share/icons/hicolor/scalable/apps/com.sigilnest.launcher.svg")
            for size in 16 24 32 48 64 128 256 512; do
                [[ -f "$files_root/share/icons/hicolor/${size}x${size}/apps/com.sigilnest.launcher.png" ]] || missing_files+=("share/icons/hicolor/${size}x${size}/apps/com.sigilnest.launcher.png")
            done
            [[ -f "$files_root/share/licenses/com.sigilnest.launcher/LICENSE" ]] || missing_files+=("share/licenses/com.sigilnest.launcher/LICENSE")
            [[ -f "$files_root/share/licenses/com.sigilnest.launcher/THIRD-PARTY.md" ]] || missing_files+=("share/licenses/com.sigilnest.launcher/THIRD-PARTY.md")
            [[ -f "$files_root/share/doc/sigilnest/README.md" ]] || missing_files+=("share/doc/sigilnest/README.md")
            [[ -f "$files_root/share/doc/sigilnest/LINUX.md" ]] || missing_files+=("share/doc/sigilnest/LINUX.md")
            if [[ "${#missing_files[@]}" -eq 0 ]]; then
                linux_pass "bundle-contents" "all /app binaries, desktop, metainfo, icons, licenses and docs deployed"
            else
                linux_fail "bundle-contents" "missing: ${missing_files[*]}"
            fi

            if [[ -n "$stage_for_assets" && -x "$stage_for_assets/usr/bin/sigilnest" && -x "$files_root/bin/sigilnest" ]]; then
                deployed_sha="$(linux_sha256 "$files_root/bin/sigilnest")"
                staged_sha="$(linux_sha256 "$stage_for_assets/usr/bin/sigilnest")"
                if [[ "$deployed_sha" == "$staged_sha" ]]; then
                    linux_pass "binary-integrity" "deployed sigilnest matches staged binary sha256=$deployed_sha"
                else
                    linux_fail "binary-integrity" "deployed sha256=$deployed_sha staged sha256=$staged_sha"
                fi
            else
                linux_skip "binary-integrity" "staged binary unavailable for comparison"
            fi

            validate_desktop "$files_root/share/applications/com.sigilnest.launcher.desktop" "deployed-desktop-file-validate"
            validate_metainfo "$files_root/share/metainfo/com.sigilnest.launcher.metainfo.xml" "deployed-appstreamcli-validate"

            # CLI and offline account tests require `flatpak run` (bubblewrap).
            if [[ "$fp_run_ok" -eq 1 ]]; then
                fp_run() {
                    fp_flatpak run "$SIGILNEST_FLATPAK_APP_ID" "$@"
                }

                out="$(fp_run --help 2>&1 || true)"
                if grep -q "Usage: sigilnest" <<<"$out"; then
                    linux_pass "cli-help" "flatpak run --help prints CLI usage"
                else
                    linux_fail "cli-help" "$(tr '\n' ' ' <<<"$out" | cut -c1-300)"
                fi

                out="$(fp_run --version 2>&1 || true)"
                if grep -q "SigilNest $artifact_version" <<<"$out"; then
                    linux_pass "cli-version" "flatpak run --version reports $artifact_version"
                else
                    linux_fail "cli-version" "expected SigilNest $artifact_version, got $(tr '\n' ' ' <<<"$out" | cut -c1-200)"
                fi

                out="$(fp_run self-test 2>&1 || true)"
                if grep -q "checks passed" <<<"$out"; then
                    linux_pass "cli-self-test" "$(grep -m 1 'checks passed' <<<"$out" | cut -c1-160)"
                else
                    linux_fail "cli-self-test" "$(tr '\n' ' ' <<<"$out" | cut -c1-300)"
                fi

                out="$(fp_run accounts status 2>&1 || true)"
                if grep -q "Accounts: 0" <<<"$out"; then
                    linux_pass "cli-accounts-status" "isolated data has no accounts"
                else
                    linux_fail "cli-accounts-status" "$(tr '\n' ' ' <<<"$out" | cut -c1-300)"
                fi

                out="$(fp_run accounts add-offline FlatpakTester 2>&1 || true)"
                if grep -q "Added offline account FlatpakTester" <<<"$out"; then
                    linux_pass "offline-add" "added offline account"
                else
                    linux_fail "offline-add" "$(tr '\n' ' ' <<<"$out" | cut -c1-300)"
                fi
                out="$(fp_run accounts add-offline SecondUser 2>&1 || true)"
                if ! grep -q "Added offline account SecondUser" <<<"$out"; then
                    linux_fail "offline-add-second" "$(tr '\n' ' ' <<<"$out" | cut -c1-300)"
                fi
                out="$(fp_run accounts list 2>&1 || true)"
                if grep -q "FlatpakTester" <<<"$out" && grep -q "SecondUser" <<<"$out"; then
                    linux_pass "offline-list" "accounts list shows offline accounts"
                else
                    linux_fail "offline-list" "$(tr '\n' ' ' <<<"$out" | cut -c1-300)"
                fi
                out="$(fp_run accounts select FlatpakTester 2>&1 || true)"
                if grep -q "FlatpakTester" <<<"$out"; then
                    linux_pass "offline-select" "selected offline account FlatpakTester"
                else
                    linux_fail "offline-select" "$(tr '\n' ' ' <<<"$out" | cut -c1-300)"
                fi
                out="$(fp_run accounts remove SecondUser 2>&1 || true)"
                if grep -q "Removed offline account SecondUser" <<<"$out"; then
                    linux_pass "offline-remove" "removed offline account SecondUser"
                else
                    linux_fail "offline-remove" "$(tr '\n' ' ' <<<"$out" | cut -c1-300)"
                fi
                if [[ -f "$data_dir/accounts.json" ]] && grep -q "FlatpakTester" "$data_dir/accounts.json"; then
                    linux_pass "data-location" "offline account stored under ~/.var/app/$SIGILNEST_FLATPAK_APP_ID/data/sigilnest"
                else
                    linux_fail "data-location" "expected account data at $data_dir/accounts.json"
                fi

                # Keyring: isolated DBus session + isolated keyring only.
                if [[ "$fp_backend" == "host" ]] && fp_have_cmd dbus-run-session && fp_have_cmd gnome-keyring-daemon; then
                    keyring_env=(env -i
                        PATH="/usr/local/bin:/usr/bin:/bin"
                        LANG="${LANG:-C.UTF-8}"
                        HOME="$fp_env_root/home"
                        XDG_DATA_HOME="$fp_env_root/xdg-data"
                        XDG_CONFIG_HOME="$fp_env_root/xdg-config"
                        XDG_CACHE_HOME="$fp_env_root/xdg-cache"
                        XDG_RUNTIME_DIR="$fp_env_root/runtime"
                        TMPDIR="$fp_env_root/tmp"
                        FLATPAK_USER_DIR="$fp_env_root/flatpak-user"
                        FLATPAK_SYSTEM_DIR="$fp_env_root/flatpak-system")
                    if [[ -n "${fp_system_bus_address:-}" ]]; then
                        keyring_env+=("DBUS_SYSTEM_BUS_ADDRESS=$fp_system_bus_address")
                    fi
                    keyring_env+=(dbus-run-session -- bash -c '
                            set -euo pipefail
                            eval "$(printf "\n" | gnome-keyring-daemon --unlock --components=secrets --start 2>/dev/null || true)"
                            dbus-send --session --dest=org.freedesktop.DBus --type=method_call --print-reply \
                                /org/freedesktop/DBus org.freedesktop.DBus.NameHasOwner \
                                string:org.freedesktop.secrets 2>/dev/null | grep -q "boolean true"
                            echo SECRET_SERVICE_PRESENT
                            flatpak --user run com.sigilnest.launcher accounts status
                        ')
                    keyring_out="$("${keyring_env[@]}" 2>&1)" || keyring_rc=$?
                    keyring_rc="${keyring_rc:-0}"
                    if [[ "$keyring_rc" -eq 0 ]] && grep -q "Accounts:" <<<"$keyring_out"; then
                        linux_pass "keyring-isolated" "app runs against isolated session bus/Secret Service (no real keyring)"
                    elif grep -q "SECRET_SERVICE_PRESENT" <<<"$keyring_out"; then
                        linux_fail "keyring-isolated" "isolated Secret Service present but app failed: $(tr '\n' ' ' <<<"$keyring_out" | cut -c1-240)"
                    else
                        linux_skip "keyring-isolated" "isolated gnome-keyring Secret Service could not be started headlessly: $(tr '\n' ' ' <<<"$keyring_out" | cut -c1-240)"
                    fi
                    unset keyring_rc
                else
                    linux_skip "keyring-isolated" "isolated dbus-run-session/gnome-keyring-daemon unavailable in $fp_backend backend"
                fi

                # Java discovery: host JDKs must be hidden by the sandbox.
                out="$(fp_run java 2>&1 || true)"
                if grep -q "/usr/lib/jvm\|/usr/bin/java" <<<"$out"; then
                    linux_fail "java-sandbox" "host Java path visible inside sandbox: $(tr '\n' ' ' <<<"$out" | cut -c1-240)"
                else
                    linux_pass "java-sandbox" "host JDKs are not visible inside the Flatpak sandbox"
                fi
                if [[ "${SIGILNEST_FLATPAK_TEST_NETWORK:-0}" == "1" ]]; then
                    if fp_run java install 21 >"$work/java-install.log" 2>&1; then
                        if fp_run java >"$work/java-list.log" 2>&1 && grep -q "21" "$work/java-list.log"; then
                            linux_pass "managed-java" "managed Temurin Java 21 installed and detected in app data"
                        else
                            linux_fail "managed-java" "managed Java installed but not detected: $(tr '\n' ' ' <"$work/java-list.log" | cut -c1-240)"
                        fi
                    else
                        linux_fail "managed-java" "$(tail -n 1 "$work/java-install.log" | cut -c1-240)"
                    fi
                else
                    linux_skip "managed-java" "set SIGILNEST_FLATPAK_TEST_NETWORK=1 to download Adoptium JDK (~200 MB) in isolated sandbox"
                fi

                # Headless GUI startup (isolated sway, host backend only).
                if [[ "$fp_backend" == "host" ]] && linux_have sway && linux_have swaymsg; then
                    gui_iso="$work/gui"
                    mkdir -p "$gui_iso/home" "$gui_iso/data" "$gui_iso/config" "$gui_iso/cache" "$gui_iso/runtime" "$gui_iso/tmp"
                    chmod 0700 "$gui_iso/runtime"
                    cat >"$gui_iso/sway.conf" <<'EOF'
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
                    "${sway_env[@]}" sway -c "$gui_iso/sway.conf" --unsupported-gpu >"$gui_iso/sway.log" 2>&1 &
                    sway_pid=$!
                    wayland_sock=""
                    for _ in $(seq 1 50); do
                        for f in "$gui_iso/runtime"/wayland-*; do
                            if [[ -S "$f" ]]; then wayland_sock="$f"; break; fi
                        done
                        [[ -n "$wayland_sock" ]] && break
                        kill -0 "$sway_pid" 2>/dev/null || break
                        sleep 0.2
                    done
                    if [[ -z "$wayland_sock" ]]; then
                        linux_skip "gui-startup" "headless sway did not start: $(head -n 1 "$gui_iso/sway.log" 2>/dev/null | cut -c1-200)"
                        kill "$sway_pid" 2>/dev/null || true
                        wait "$sway_pid" 2>/dev/null || true
                    else
                        wayland_display="$(basename "$wayland_sock")"
                        sway_sock=""
                        for f in "$gui_iso/runtime"/sway-ipc.*.sock; do
                            [[ -S "$f" ]] && sway_sock="$f"
                        done
                        gui_env=(env -i
                            PATH="/usr/local/bin:/usr/bin:/bin"
                            LANG="${LANG:-C.UTF-8}"
                            HOME="$fp_env_root/home"
                            XDG_DATA_HOME="$fp_env_root/xdg-data"
                            XDG_CONFIG_HOME="$fp_env_root/xdg-config"
                            XDG_CACHE_HOME="$fp_env_root/xdg-cache"
                            XDG_RUNTIME_DIR="$gui_iso/runtime"
                            TMPDIR="$fp_env_root/tmp"
                            FLATPAK_USER_DIR="$fp_env_root/flatpak-user"
                            FLATPAK_SYSTEM_DIR="$fp_env_root/flatpak-system"
                            WAYLAND_DISPLAY="$wayland_display")
                        if [[ -n "${fp_dbus_address:-}" ]]; then
                            gui_env+=("DBUS_SESSION_BUS_ADDRESS=$fp_dbus_address")
                        fi
                        if [[ -n "${fp_system_bus_address:-}" ]]; then
                            gui_env+=("DBUS_SYSTEM_BUS_ADDRESS=$fp_system_bus_address")
                        fi
                        gui_env+=(timeout 30 flatpak --user run --env=WAYLAND_DISPLAY="$wayland_display" "$SIGILNEST_FLATPAK_APP_ID" gui)
                        (
                            cd "$work/cwd"
                            exec "${gui_env[@]}"
                        ) >"$gui_iso/gui.log" 2>&1 &
                        gui_pid=$!
                        sleep 3
                        gui_alive=0
                        kill -0 "$gui_pid" 2>/dev/null && gui_alive=1
                        tree_out="$(env -i PATH="/usr/local/bin:/usr/bin:/bin" HOME="$gui_iso/home" \
                            XDG_RUNTIME_DIR="$gui_iso/runtime" WAYLAND_DISPLAY="$wayland_display" \
                            SWAYSOCK="$sway_sock" swaymsg -t get_tree 2>/dev/null || true)"
                        kill "$gui_pid" 2>/dev/null || true
                        wait "$gui_pid" 2>/dev/null || true
                        kill "$sway_pid" 2>/dev/null || true
                        wait "$sway_pid" 2>/dev/null || true
                        if [[ "$gui_alive" -eq 1 ]] && grep -qi 'sigilnest' <<<"$tree_out"; then
                            linux_pass "gui-startup" "headless Wayland window created by flatpak run ... gui"
                        elif [[ "$gui_alive" -eq 1 ]]; then
                            linux_fail "gui-startup" "process alive but no SigilNest window in headless sway tree"
                        else
                            linux_fail "gui-startup" "GUI exited early: $(head -n 2 "$gui_iso/gui.log" 2>/dev/null | tr '\n' ' ' | cut -c1-300)"
                        fi
                    fi
                else
                    linux_skip "gui-startup" "headless sway/swaymsg unavailable in $fp_backend backend"
                fi

            else
                reason="${fp_run_blocker:-flatpak run unavailable}"
                linux_skip "flatpak-run" "bubblewrap/user namespaces unavailable: $reason"
                linux_skip "cli-tests" "requires flatpak run (bubblewrap)"
                linux_skip "offline-account-tests" "requires flatpak run (bubblewrap)"
                linux_skip "keyring-isolated" "requires flatpak run (bubblewrap)"
                linux_skip "java-sandbox" "requires flatpak run (bubblewrap)"
                linux_skip "gui-startup" "requires flatpak run (bubblewrap)"
            fi

            # Upgrade/reinstall and user data preservation (independent of flatpak run).
            mkdir -p "$data_dir"
            printf 'sigilnest-flatpak-test-marker\n' > "$data_dir/.flatpak-test-marker"
            reinstall_ok=0
            reinstall_note="--reinstall"
            if fp_flatpak install -y --noninteractive --bundle --reinstall "$bundle_path" >"$work/reinstall.log" 2>&1; then
                reinstall_ok=1
            else
                # Flatpak 1.14 rejects --reinstall for --bundle; exercise the
                # same user-visible reinstall path as uninstall + install.
                if fp_flatpak uninstall -y --noninteractive "$SIGILNEST_FLATPAK_APP_ID" >"$work/reinstall-uninstall.log" 2>&1 && \
                    fp_flatpak install -y --noninteractive --bundle "$bundle_path" >"$work/reinstall-install.log" 2>&1; then
                    reinstall_ok=1
                    reinstall_note="uninstall+install fallback (flatpak --bundle --reinstall rejected)"
                fi
            fi
            if [[ "$reinstall_ok" -eq 1 ]]; then
                linux_pass "reinstall" "bundle reinstalled into isolated user installation ($reinstall_note)"
                data_ok=1
                [[ -f "$data_dir/.flatpak-test-marker" ]] || data_ok=0
                if [[ -f "$data_dir/accounts.json" ]] && ! grep -q "FlatpakTester" "$data_dir/accounts.json"; then
                    data_ok=0
                fi
                if [[ "$data_ok" -eq 1 ]]; then
                    linux_pass "reinstall-data" "app data under ~/.var/app/$SIGILNEST_FLATPAK_APP_ID preserved across reinstall"
                else
                    linux_fail "reinstall-data" "app data missing after reinstall"
                fi
                if [[ "$fp_run_ok" -eq 1 ]]; then
                    out="$(fp_run accounts list 2>&1 || true)"
                    if grep -q "FlatpakTester" <<<"$out"; then
                        linux_pass "reinstall-cli" "offline account readable after reinstall"
                    else
                        linux_fail "reinstall-cli" "$(tr '\n' ' ' <<<"$out" | cut -c1-240)"
                    fi
                fi
            else
                linux_fail "reinstall" "$(tail -n 1 "$work/reinstall.log" 2>/dev/null | cut -c1-300)"
            fi

            # Removal preserves user data by default.
            if fp_flatpak uninstall -y --noninteractive "$SIGILNEST_FLATPAK_APP_ID" >"$work/uninstall.log" 2>&1; then
                if [[ ! -d "$user_dir/app/$SIGILNEST_FLATPAK_APP_ID/current" ]]; then
                    linux_pass "removal" "app deployment removed from isolated user installation"
                else
                    linux_fail "removal" "app deployment still present after uninstall"
                fi
                if [[ -f "$data_dir/.flatpak-test-marker" ]]; then
                    linux_pass "removal-data" "user data under ~/.var/app/$SIGILNEST_FLATPAK_APP_ID preserved by default"
                else
                    linux_fail "removal-data" "user data was not preserved after uninstall"
                fi
            else
                linux_fail "removal" "$(tail -n 1 "$work/uninstall.log" | cut -c1-300)"
            fi
        else
            linux_skip "bundle-inspection" "bundle not installed"
        fi
    fi
fi

linux_summary
