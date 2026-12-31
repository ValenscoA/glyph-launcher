#!/usr/bin/env bash
# Build a pinned SigilNest M4.4.4 clean test/build container image.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/linux/common.sh
source "$script_dir/../common.sh"
# shellcheck source=scripts/linux/docker/lib.sh
source "$script_dir/lib.sh"

usage() {
    cat <<'EOF'
Usage: scripts/linux/docker/build-image.sh [--distro <name>]... [--all] [options]

Builds the pinned distribution image from packaging/linux/docker/Dockerfile.<distro>
with `--target <test|build>`. Existing images with the pinned digest tag are
reused unless --rebuild is given; no image prune or unrelated cleanup is done.

Options:
  --distro <name>        Distro to build (repeatable; debian12 debian13 ubuntu2204
                         ubuntu2404 ubuntu2604 fedora45 fedora44 archlinux)
  --all                  Build all supported distros
  --role <test|build>    Image role / target (default: test)
  --engine <auto|docker|podman>
  --rebuild              Rebuild even when the pinned image tag already exists
  --help                 Show this help
EOF
}

declare -a distros=()
all_flag=0
role="test"
engine_req="auto"
rebuild=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --distro) distros+=("$2"); shift 2 ;;
        --distro=*) distros+=("${1#*=}"); shift ;;
        --all) all_flag=1; shift ;;
        --role) role="$2"; shift 2 ;;
        --role=*) role="${1#*=}"; shift ;;
        --engine) engine_req="$2"; shift 2 ;;
        --engine=*) engine_req="${1#*=}"; shift ;;
        --rebuild) rebuild=1; shift ;;
        --help|-h) usage; exit 0 ;;
        *) linux_die "unknown argument" "$1 (use --help)" ;;
    esac
done

if [[ "$all_flag" -eq 1 ]]; then
    distros=("${DOCKER_SUPPORTED_DISTROS[@]}")
fi
if [[ "${#distros[@]}" -eq 0 ]]; then
    linux_die "usage" "specify --distro <name> or --all (use --help)"
fi
docker_role_supported "$role" || linux_die "unsupported role" "$role (supported: ${DOCKER_SUPPORTED_ROLES[*]})"

docker_require_engine "$engine_req"
engine="$DOCKER_ENGINE"
linux_info "engine" "$engine"
linux_info "role" "$role"

built=0
for distro in "${distros[@]}"; do
    docker_distro_supported "$distro" || linux_die "unsupported distro" "$distro (supported: ${DOCKER_SUPPORTED_DISTROS[*]})"
    docker_verify_dockerfile_pin "$distro"
    dockerfile="$(docker_dockerfile_path "$distro")"
    tag="$(docker_image_tag "$distro" "$role")"
    digest="$(docker_lock_index_digest "$distro")"
    if [[ "$rebuild" -eq 0 ]] && docker_image_exists "$engine" "$tag"; then
        linux_info "image cached" "$tag (pinned $digest)"
        continue
    fi
    linux_info "image build" "$tag from $(basename "$dockerfile") target=$role pinned=$digest"
    # No --privileged, no socket mounts, default bridge network. The Dockerfile
    # itself contains no COPY/ADD from the host; the build context is the
    # packaging/linux/docker directory only.
    if ! "$engine" build \
        --target "$role" \
        --label "sigilnest.m444=1" \
        --label "sigilnest.m444.distro=$distro" \
        --label "sigilnest.m444.role=$role" \
        --label "sigilnest.m444.base_digest=$digest" \
        -t "$tag" \
        -f "$dockerfile" \
        "$(dirname "$dockerfile")"; then
        linux_die "image build failed" "$tag (see build output above)"
    fi
    if ! docker_image_exists "$engine" "$tag"; then
        linux_die "image missing after build" "$tag"
    fi
    built=$((built + 1))
    linux_info "image ready" "$tag"
done

linux_info "images" "$built built, ${#distros[@]} requested"
