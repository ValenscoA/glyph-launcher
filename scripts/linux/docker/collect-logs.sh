#!/usr/bin/env bash
# Collect logs/results from a SigilNest M4.4.4 test container into a host dir.
# Works for running or stopped containers; never modifies or removes them.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/linux/common.sh
source "$script_dir/../common.sh"
# shellcheck source=scripts/linux/docker/lib.sh
source "$script_dir/lib.sh"

usage() {
    cat <<'EOF'
Usage: scripts/linux/docker/collect-logs.sh --container <id|name> --output <dir> [options]

Copies /work/logs -> <output>/logs and /work/results -> <output>/results from
the container when present, plus any extra --path entries under <output>/extra.
The container is never removed by this helper.

Options:
  --container <id|name>   Container to read from
  --output <dir>          Host destination directory
  --engine <auto|docker|podman>
  --path <container-path> Extra path to copy into <output>/extra (repeatable)
  --help                  Show this help
EOF
}

container=""
output_dir=""
engine_req="auto"
declare -a extra_paths=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        --container) container="$2"; shift 2 ;;
        --container=*) container="${1#*=}"; shift ;;
        --output) output_dir="$2"; shift 2 ;;
        --output=*) output_dir="${1#*=}"; shift ;;
        --engine) engine_req="$2"; shift 2 ;;
        --engine=*) engine_req="${1#*=}"; shift ;;
        --path) extra_paths+=("$2"); shift 2 ;;
        --path=*) extra_paths+=("${1#*=}"); shift ;;
        --help|-h) usage; exit 0 ;;
        *) linux_die "unknown argument" "$1 (use --help)" ;;
    esac
done

[[ -n "$container" ]] || linux_die "usage" "--container is required (use --help)"
[[ -n "$output_dir" ]] || linux_die "usage" "--output is required (use --help)"

docker_require_engine "$engine_req"
engine="$DOCKER_ENGINE"
if ! "$engine" inspect "$container" >/dev/null 2>&1; then
    linux_die "container not found" "$container"
fi
mkdir -p "$output_dir"
output_dir="$(cd "$output_dir" && pwd)"

collected=0
copy_dir() {
    local cpath="$1" dest="$2"
    mkdir -p "$dest"
    if "$engine" cp "$container:$cpath/." "$dest" >/dev/null 2>&1; then
        linux_info "collected" "$cpath -> $dest"
        collected=$((collected + 1))
    else
        rmdir "$dest" 2>/dev/null || true
    fi
}

copy_dir /work/logs "$output_dir/logs"
copy_dir /work/results "$output_dir/results"

if [[ "${#extra_paths[@]}" -gt 0 ]]; then
    mkdir -p "$output_dir/extra"
    for cpath in "${extra_paths[@]}"; do
        [[ -n "$cpath" ]] || continue
        dest="$output_dir/extra/$(basename "$cpath")"
        if "$engine" cp "$container:$cpath" "$dest" >/dev/null 2>&1; then
            linux_info "collected" "$cpath -> $dest"
            collected=$((collected + 1))
        else
            linux_warn "collect skipped" "$cpath not present in $container"
        fi
    done
fi

if [[ "$collected" -eq 0 ]]; then
    linux_info "collected" "no /work/logs, /work/results or extra paths present"
fi
