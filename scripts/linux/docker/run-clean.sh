#!/usr/bin/env bash
# Run one disposable, least-privilege container check for SigilNest M4.4.4.
#
# Creates a container named sigilnest-m444-<distro>-<runid>, bind-mounts the
# artifact read-only at /artifact/<basename>, runs an optional install step as
# root (uid 0), runs an optional application step as unprivileged uid 1000 with
# synthetic HOME/XDG directories under /work and an unrelated CWD, collects
# logs/results, and removes only the container it created (unless kept).
# No --privileged, no Docker socket mount, no host HOME mount, no host network.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/linux/common.sh
source "$script_dir/../common.sh"
# shellcheck source=scripts/linux/docker/lib.sh
source "$script_dir/lib.sh"

usage() {
    cat <<'EOF'
Usage: scripts/linux/docker/run-clean.sh --distro <name> --artifact <path> [options]

Options:
  --distro <name>         Pinned distro image (debian12 ... archlinux)
  --artifact <path>       Artifact file/directory bind-mounted read-only
  --role <test|build>     Image role (default: test)
  --engine <auto|docker|podman>
  --output <dir>          Host log/result dir
                          (default: dist/linux/build/docker/run-<distro>-<runid>)
  --install-cmd <cmd>     Shell command run as root inside the container
  --install-script <file> Host script copied to /work/scripts/install.sh (root)
  --run-cmd <cmd>         Shell command run as uid 1000 with isolated HOME/XDG
  --run-script <file>     Host script copied to /work/scripts/run.sh (uid 1000)
  --keep-failed           Keep (stopped) container on failure for inspection
  --no-remove             Always keep (stopped) container
  --help                  Show this help

Inside install/run steps:
  ARTIFACT=/artifact/<basename>  DISTRO_NAME=<distro>
  HOME=/work/home  XDG_DATA_HOME=/work/xdg-data  XDG_CONFIG_HOME=/work/xdg-config
  XDG_CACHE_HOME=/work/xdg-cache  XDG_STATE_HOME=/work/xdg-state
  XDG_RUNTIME_DIR=/work/xdg-runtime  TMPDIR=/work/tmp  CWD=/work/cwd

Artifact is read-only; install/run steps may write under /work and /tmp only
(plus the disposable container filesystem for package installation as root).
EOF
}

distro=""
artifact=""
role="test"
engine_req="auto"
output_dir=""
install_cmd=""
install_script=""
run_cmd=""
run_script=""
keep_failed=0
no_remove=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --distro) distro="$2"; shift 2 ;;
        --distro=*) distro="${1#*=}"; shift ;;
        --artifact) artifact="$2"; shift 2 ;;
        --artifact=*) artifact="${1#*=}"; shift ;;
        --role) role="$2"; shift 2 ;;
        --role=*) role="${1#*=}"; shift ;;
        --engine) engine_req="$2"; shift 2 ;;
        --engine=*) engine_req="${1#*=}"; shift ;;
        --output) output_dir="$2"; shift 2 ;;
        --output=*) output_dir="${1#*=}"; shift ;;
        --install-cmd) install_cmd="$2"; shift 2 ;;
        --install-cmd=*) install_cmd="${1#*=}"; shift ;;
        --install-script) install_script="$2"; shift 2 ;;
        --install-script=*) install_script="${1#*=}"; shift ;;
        --run-cmd) run_cmd="$2"; shift 2 ;;
        --run-cmd=*) run_cmd="${1#*=}"; shift ;;
        --run-script) run_script="$2"; shift 2 ;;
        --run-script=*) run_script="${1#*=}"; shift ;;
        --keep-failed) keep_failed=1; shift ;;
        --no-remove) no_remove=1; shift ;;
        --help|-h) usage; exit 0 ;;
        *) linux_die "unknown argument" "$1 (use --help)" ;;
    esac
done

[[ -n "$distro" ]] || linux_die "usage" "--distro is required (use --help)"
[[ -n "$artifact" ]] || linux_die "usage" "--artifact is required (use --help)"
docker_distro_supported "$distro" || linux_die "unsupported distro" "$distro (supported: ${DOCKER_SUPPORTED_DISTROS[*]})"
docker_role_supported "$role" || linux_die "unsupported role" "$role (supported: ${DOCKER_SUPPORTED_ROLES[*]})"
[[ -e "$artifact" ]] || linux_die "artifact missing" "$artifact"
artifact_abs="$(cd "$(dirname "$artifact")" && pwd -P)/$(basename "$artifact")"
artifact_base="$(basename "$artifact")"
if [[ -n "$install_script" && ! -f "$install_script" ]]; then
    linux_die "install script missing" "$install_script"
fi
if [[ -n "$run_script" && ! -f "$run_script" ]]; then
    linux_die "run script missing" "$run_script"
fi
if [[ -z "$install_cmd" && -z "$install_script" && -z "$run_cmd" && -z "$run_script" ]]; then
    linux_die "usage" "provide --install-cmd/--install-script and/or --run-cmd/--run-script"
fi

docker_require_engine "$engine_req"
engine="$DOCKER_ENGINE"
image_tag="$(docker_image_tag "$distro" "$role")"

runid="$(date -u +%Y%m%dT%H%M%SZ)-$$-${RANDOM}"
container_name="${DOCKER_NAME_PREFIX}${distro}-${runid}"
if [[ -z "$output_dir" ]]; then
    output_dir="$(linux_build_dir)/docker/run-${distro}-${runid}"
fi
mkdir -p "$output_dir"
output_dir="$(cd "$output_dir" && pwd)"

container_id=""
container_created=0
keep_container=0
step_failed=0

cleanup_container() {
    if [[ "$container_created" -eq 1 && -n "$container_id" ]]; then
        if [[ "$keep_container" -eq 1 ]]; then
            docker_stop_container "$engine" "$container_id"
            linux_info "container kept" "$container_name (stopped; id=${container_id:0:12}; inspect: $engine start $container_name && $engine exec -it -u 0 $container_name bash)"
        else
            docker_cleanup_container "$engine" "$container_id"
        fi
    fi
}
trap cleanup_container EXIT
trap 'cleanup_container; exit 130' INT
trap 'cleanup_container; exit 143' TERM

if ! docker_image_exists "$engine" "$image_tag"; then
    linux_info "image" "$image_tag missing; building pinned test image"
    if ! bash "$script_dir/build-image.sh" --distro "$distro" --role "$role" --engine "$engine" \
        >"$output_dir/image-build.log" 2>&1; then
        tail -n 20 "$output_dir/image-build.log" >&2 || true
        linux_die "image build failed" "$image_tag (see $output_dir/image-build.log)"
    fi
fi

rm -f "$output_dir/container.cid" "$output_dir/container-run.log" 2>/dev/null || true
# Launch a detached disposable container. Capabilities are dropped to the
# minimum needed by dpkg/rpm/pacman package installation as root; the app step
# runs as uid 1000 with no extra capabilities.
if ! "$engine" run -d \
    --name "$container_name" \
    --cidfile "$output_dir/container.cid" \
    --hostname "sigilnest-m444" \
    --label "sigilnest.m444=1" \
    --label "sigilnest.m444.distro=$distro" \
    --label "sigilnest.m444.role=$role" \
    --label "sigilnest.m444.run=$runid" \
    --cap-drop=ALL \
    --cap-add=CHOWN \
    --cap-add=DAC_OVERRIDE \
    --cap-add=FOWNER \
    --cap-add=SETGID \
    --cap-add=SETUID \
    --cap-add=MKNOD \
    --cap-add=AUDIT_WRITE \
    --cap-add=KILL \
    --security-opt=no-new-privileges \
    --pids-limit=1024 \
    --tmpfs /tmp:rw,nosuid,nodev,size=256m \
    --volume "$artifact_abs:/artifact/$artifact_base:ro" \
    "$image_tag" sleep infinity \
    >"$output_dir/container-run.log" 2>&1; then
    # Remove only a container this run actually created (cidfile + label).
    if [[ -s "$output_dir/container.cid" ]]; then
        failed_cid="$(tr -d '[:space:]' < "$output_dir/container.cid")"
        [[ -n "$failed_cid" ]] && docker_cleanup_container "$engine" "$failed_cid"
    fi
    tail -n 20 "$output_dir/container-run.log" >&2 2>/dev/null || cat "$output_dir/container-run.log" >&2 || true
    linux_die "container start failed" "$container_name (see $output_dir/container-run.log)"
fi
if [[ ! -s "$output_dir/container.cid" ]]; then
    linux_die "container id missing" "$output_dir/container.cid"
fi
container_id="$(tr -d '[:space:]' < "$output_dir/container.cid")"
container_created=1

# Wait for the container to be running before exec.
running=0
for _ in $(seq 1 100); do
    if [[ "$("$engine" inspect -f '{{.State.Running}}' "$container_id" 2>/dev/null || echo false)" == "true" ]]; then
        running=1
        break
    fi
    sleep 0.1
done
if [[ "$running" -ne 1 ]]; then
    linux_die "container did not stay running" "$container_name"
fi

# Prepare synthetic HOME/XDG/CWD/log directories owned by the unprivileged user.
if ! "$engine" exec -u 0:0 "$container_id" bash -lc '
    set -euo pipefail
    mkdir -p /work/home /work/xdg-data /work/xdg-config /work/xdg-cache \
        /work/xdg-state /work/xdg-runtime /work/tmp /work/cwd /work/logs \
        /work/scripts /work/data
    chown -R 1000:1000 /work
    chmod 0700 /work/xdg-runtime
' >"$output_dir/setup.log" 2>&1; then
    tail -n 20 "$output_dir/setup.log" >&2 || true
    linux_fail "container setup" "could not create /work directories (see $output_dir/setup.log)"
    step_failed=1
fi

copy_script() {
    local src="$1" dest="$2" owner="$3"
    "$engine" cp "$src" "$container_id:$dest" >/dev/null 2>&1 || return 1
    "$engine" exec -u 0:0 "$container_id" chown "$owner" "$dest" >/dev/null 2>&1 || return 1
    "$engine" exec -u 0:0 "$container_id" chmod 0755 "$dest" >/dev/null 2>&1 || return 1
}

if [[ "$step_failed" -eq 0 && -n "$install_script" ]]; then
    if ! copy_script "$install_script" /work/scripts/install.sh 0:0; then
        linux_fail "install script copy" "could not copy $install_script into container"
        step_failed=1
    fi
fi
if [[ "$step_failed" -eq 0 && -n "$run_script" ]]; then
    if ! copy_script "$run_script" /work/scripts/run.sh 1000:1000; then
        linux_fail "run script copy" "could not copy $run_script into container"
        step_failed=1
    fi
fi

exec_root() {
    "$engine" exec -u 0:0 \
        -e "ARTIFACT=/artifact/$artifact_base" \
        -e "DISTRO_NAME=$distro" \
        -e "DEBIAN_FRONTEND=noninteractive" \
        "$container_id" "$@"
}

exec_user() {
    "$engine" exec -u 1000:1000 -w /work/cwd \
        -e "ARTIFACT=/artifact/$artifact_base" \
        -e "DISTRO_NAME=$distro" \
        -e "HOME=/work/home" \
        -e "XDG_DATA_HOME=/work/xdg-data" \
        -e "XDG_CONFIG_HOME=/work/xdg-config" \
        -e "XDG_CACHE_HOME=/work/xdg-cache" \
        -e "XDG_STATE_HOME=/work/xdg-state" \
        -e "XDG_RUNTIME_DIR=/work/xdg-runtime" \
        -e "TMPDIR=/work/tmp" \
        -e "LANG=C.UTF-8" \
        -e "LC_ALL=C.UTF-8" \
        -e "SIGILNEST_LOG=error" \
        "$container_id" "$@"
}

if [[ "$step_failed" -eq 0 && ( -n "$install_cmd" || -n "$install_script" ) ]]; then
    install_rc=0
    if [[ -n "$install_script" ]]; then
        exec_root bash /work/scripts/install.sh >"$output_dir/install.log" 2>&1 || install_rc=$?
    else
        exec_root bash -lc "$install_cmd" >"$output_dir/install.log" 2>&1 || install_rc=$?
    fi
    if [[ "$install_rc" -eq 0 ]]; then
        linux_pass "install" "completed as uid 0 in $distro container"
    else
        step_failed=1
        detail="exited $install_rc (see $output_dir/install.log)"
        if [[ -f "$output_dir/install.log" ]]; then
            last="$(tail -n 2 "$output_dir/install.log" | tr '\n' ' ' | cut -c1-240)"
            [[ -n "$last" ]] && detail+=": $last"
        fi
        linux_fail "install" "$detail"
    fi
fi

if [[ "$step_failed" -eq 0 && ( -n "$run_cmd" || -n "$run_script" ) ]]; then
    run_rc=0
    if [[ -n "$run_script" ]]; then
        exec_user bash /work/scripts/run.sh >"$output_dir/run.log" 2>&1 || run_rc=$?
    else
        exec_user bash -lc "$run_cmd" >"$output_dir/run.log" 2>&1 || run_rc=$?
    fi
    if [[ "$run_rc" -eq 0 ]]; then
        linux_pass "run" "completed as uid 1000 with isolated HOME/XDG in $distro container"
    else
        step_failed=1
        detail="exited $run_rc (see $output_dir/run.log)"
        if [[ -f "$output_dir/run.log" ]]; then
            last="$(tail -n 2 "$output_dir/run.log" | tr '\n' ' ' | cut -c1-240)"
            [[ -n "$last" ]] && detail+=": $last"
        fi
        linux_fail "run" "$detail"
    fi
fi

# Collect container logs/results before any cleanup (works for stopped/running).
bash "$script_dir/collect-logs.sh" --engine "$engine" --container "$container_id" --output "$output_dir" \
    >"$output_dir/collect.log" 2>&1 || true

# The install/run scripts report per-check results as PASS|name|detail lines;
# surface any FAIL as a run-clean failure (and keep the container if asked).
if [[ "$step_failed" -eq 0 ]] && compgen -G "$output_dir/logs/*-results.txt" >/dev/null 2>&1; then
    if grep -q '^FAIL|' "$output_dir"/logs/*-results.txt 2>/dev/null; then
        step_failed=1
        linux_fail "checks" "one or more checks reported FAIL (see $output_dir/logs)"
    fi
fi

if [[ "$no_remove" -eq 1 || ( "$step_failed" -ne 0 && "$keep_failed" -eq 1 ) ]]; then
    keep_container=1
fi

{
    printf 'name=%s\n' "$container_name"
    printf 'id=%s\n' "$container_id"
    printf 'distro=%s\n' "$distro"
    printf 'role=%s\n' "$role"
    printf 'image=%s\n' "$image_tag"
    printf 'artifact=%s\n' "$artifact_base"
    printf 'kept=%s\n' "$keep_container"
} > "$output_dir/container.txt"

if linux_summary; then
    exit 0
else
    exit 1
fi
