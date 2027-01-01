#!/usr/bin/env bash
# Shared helpers for SigilNest M4.4.4 local container (Docker/Podman) tooling.
# Source after `set -euo pipefail` and scripts/linux/common.sh.
# shellcheck shell=bash

if [[ -n "${SIGILNEST_LINUX_DOCKER_LIB_SH:-}" ]]; then
    return 0
fi
SIGILNEST_LINUX_DOCKER_LIB_SH=1

_LINUX_DOCKER_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/linux/common.sh
source "$_LINUX_DOCKER_LIB_DIR/../common.sh"

DOCKER_NAME_PREFIX="sigilnest-m444-"
DOCKER_IMAGE_PREFIX="sigilnest-m444-"
DOCKER_SUPPORTED_DISTROS=(debian12 debian13 ubuntu2204 ubuntu2404 ubuntu2604 fedora45 fedora44 archlinux)
DOCKER_SUPPORTED_ROLES=(test build)

docker_distro_supported() {
    local distro="$1" d
    for d in "${DOCKER_SUPPORTED_DISTROS[@]}"; do
        [[ "$d" == "$distro" ]] && return 0
    done
    return 1
}

docker_role_supported() {
    local role="$1" r
    for r in "${DOCKER_SUPPORTED_ROLES[@]}"; do
        [[ "$r" == "$role" ]] && return 0
    done
    return 1
}

docker_dockerfile_path() {
    local distro="$1"
    printf '%s\n' "$(linux_repo_root)/packaging/linux/docker/Dockerfile.$distro"
}

# Prints `image|tag|index_digest|amd64_digest|arm64_digest` for a locked distro.
docker_lock_line() {
    local distro="$1"
    local lock line
    lock="$(linux_repo_root)/scripts/linux/lib/images.lock"
    line="$(awk -F'|' -v n="$distro" '$1 == n { print; exit }' "$lock")"
    if [[ -z "$line" ]]; then
        linux_die "unknown distro" "$distro (see scripts/linux/lib/images.lock)"
    fi
    printf '%s\n' "$line"
}

docker_lock_index_digest() {
    local distro="$1"
    local line image tag digest amd64 arm64
    line="$(docker_lock_line "$distro")"
    IFS='|' read -r _ image tag digest amd64 arm64 <<< "$line"
    if [[ ! "$digest" =~ ^sha256:[0-9a-f]{64}$ ]]; then
        linux_die "invalid pinned digest" "$distro: $digest"
    fi
    printf '%s\n' "$digest"
}

docker_lock_image() {
    local distro="$1"
    local line image tag digest amd64 arm64
    line="$(docker_lock_line "$distro")"
    IFS='|' read -r _ image tag digest amd64 arm64 <<< "$line"
    printf '%s\n' "$image"
}

docker_lock_tag() {
    local distro="$1"
    local line image tag digest amd64 arm64
    line="$(docker_lock_line "$distro")"
    IFS='|' read -r _ image tag digest amd64 arm64 <<< "$line"
    printf '%s\n' "$tag"
}

# Image tag is pinned to the images.lock digest prefix so a lock update
# produces a new tag instead of silently reusing a stale local image.
docker_image_tag() {
    local distro="$1"
    local role="${2:-test}"
    local digest short
    docker_distro_supported "$distro" || linux_die "unsupported distro" "$distro (supported: ${DOCKER_SUPPORTED_DISTROS[*]})"
    docker_role_supported "$role" || linux_die "unsupported role" "$role (supported: ${DOCKER_SUPPORTED_ROLES[*]})"
    digest="$(docker_lock_index_digest "$distro")"
    short="${digest#sha256:}"
    short="${short:0:12}"
    printf '%s%s-%s:%s\n' "$DOCKER_IMAGE_PREFIX" "$distro" "$role" "$short"
}

# Verify the Dockerfile literally pins the images.lock digest in a FROM line.
docker_verify_dockerfile_pin() {
    local distro="$1"
    local dockerfile image digest
    docker_distro_supported "$distro" || linux_die "unsupported distro" "$distro"
    dockerfile="$(docker_dockerfile_path "$distro")"
    if [[ ! -f "$dockerfile" ]]; then
        linux_die "Dockerfile missing" "$dockerfile"
    fi
    image="$(docker_lock_image "$distro")"
    digest="$(docker_lock_index_digest "$distro")"
    if ! grep -Eq "^[[:space:]]*FROM[[:space:]]+${image}@${digest}([[:space:]]|$)" "$dockerfile"; then
        linux_die "Dockerfile digest mismatch" "$(basename "$dockerfile") does not pin ${image}@${digest} from images.lock"
    fi
}

_docker_probe_output_reason() {
    local out="$1" fallback="$2"
    out="$(printf '%s\n' "$out" | tr '\n' ' ' | sed 's/[[:space:]]\{1,\}/ /g; s/^ //; s/ $//')"
    if [[ -z "$out" ]]; then
        out="$fallback"
    fi
    printf '%s\n' "${out:0:240}"
}

# Probe functions set DOCKER_PROBE_REASON on failure.
docker_probe_docker() {
    DOCKER_PROBE_REASON=""
    if ! linux_have docker; then
        DOCKER_PROBE_REASON="docker CLI not installed"
        return 1
    fi
    local out
    if out="$(docker info 2>&1 >/dev/null)"; then
        return 0
    fi
    DOCKER_PROBE_REASON="$(_docker_probe_output_reason "$out" "docker info exited non-zero")"
    return 1
}

docker_probe_podman() {
    DOCKER_PROBE_REASON=""
    if ! linux_have podman; then
        DOCKER_PROBE_REASON="podman CLI not installed"
        return 1
    fi
    local out
    if out="$(podman info 2>&1 >/dev/null)"; then
        return 0
    fi
    DOCKER_PROBE_REASON="$(_docker_probe_output_reason "$out" "podman info exited non-zero")"
    return 1
}

docker_authorization_hint() {
    local engine="$1"
    case "$engine" in
        docker)
            printf '%s\n' "Docker authorization required: start/enable the daemon (sudo systemctl enable --now docker) and grant socket access (sudo usermod -aG docker \"\$USER\", then log out and back in) or run as root."
            ;;
        podman)
            printf '%s\n' "Rootless Podman requires working newuidmap/newgidmap (file capabilities or setuid) and /etc/subuid,/etc/subgid entries for the user (e.g. sudo usermod --add-subuids 100000-165535 --add-subgids 100000-165535 \"\$USER\")."
            ;;
        *)
            printf '%s\n' "No container backend is available; use --backend rootfs (bwrap) or fix Docker/Podman access."
            ;;
    esac
}

# docker_require_engine <auto|docker|podman>
# Sets DOCKER_ENGINE to the usable engine name, or dies with an actionable
# message. Kept as a global (not stdout) so callers can run it directly without
# losing diagnostics inside command substitution.
DOCKER_ENGINE=""
docker_require_engine() {
    local requested="${1:-auto}"
    local docker_reason="" podman_reason=""
    DOCKER_ENGINE=""
    case "$requested" in
        auto)
            if docker_probe_docker; then
                DOCKER_ENGINE="docker"
                return 0
            fi
            docker_reason="$DOCKER_PROBE_REASON"
            if docker_probe_podman; then
                DOCKER_ENGINE="podman"
                return 0
            fi
            podman_reason="$DOCKER_PROBE_REASON"
            linux_info "docker" "$docker_reason"
            linux_info "podman" "$podman_reason"
            printf '%s\n' "$(docker_authorization_hint docker)" >&2
            linux_die "no container engine available" "docker: $docker_reason; podman: $podman_reason (use --backend rootfs if bwrap is available)"
            ;;
        docker)
            if docker_probe_docker; then
                DOCKER_ENGINE="docker"
                return 0
            fi
            linux_info "docker" "$DOCKER_PROBE_REASON"
            printf '%s\n' "$(docker_authorization_hint docker)" >&2
            linux_die "docker unavailable" "$DOCKER_PROBE_REASON"
            ;;
        podman)
            if docker_probe_podman; then
                DOCKER_ENGINE="podman"
                return 0
            fi
            linux_info "podman" "$DOCKER_PROBE_REASON"
            printf '%s\n' "$(docker_authorization_hint podman)" >&2
            linux_die "podman unavailable" "$DOCKER_PROBE_REASON"
            ;;
        *)
            linux_die "invalid container engine" "$requested (supported: auto, docker, podman)"
            ;;
    esac
}

docker_image_exists() {
    local engine="$1" tag="$2"
    "$engine" image inspect "$tag" >/dev/null 2>&1
}

# Remove only the exact container ID created by this run, after verifying our
# label. Never prunes images, volumes or unrelated containers.
docker_cleanup_container() {
    local engine="$1" cid="$2"
    [[ -n "$cid" ]] || return 0
    if ! "$engine" inspect "$cid" >/dev/null 2>&1; then
        return 0
    fi
    local label=""
    label="$("$engine" inspect -f '{{index .Config.Labels "sigilnest.m444"}}' "$cid" 2>/dev/null || true)"
    if [[ "$label" != "1" ]]; then
        linux_warn "container cleanup skipped" "$cid does not carry sigilnest.m444=1"
        return 0
    fi
    "$engine" rm -f "$cid" >/dev/null 2>&1 || true
}

docker_stop_container() {
    local engine="$1" cid="$2"
    [[ -n "$cid" ]] || return 0
    "$engine" stop -t 5 "$cid" >/dev/null 2>&1 || true
}
