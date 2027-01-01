#!/usr/bin/env bash
# Unprivileged bubblewrap rootfs harness for clean-distro Linux package tests.
#
# Used when neither Docker nor rootless Podman is available. Images are pulled
# directly from Docker Hub by pinned manifest digest (scripts/linux/lib/images.lock),
# verified, and extracted into dist/linux/rootfs/<name>. Each command runs in a
# user namespace with a fake root (uid 0) or an unprivileged uid (1000), an
# isolated HOME, a read-only bind of the repository at /repo, and a dedicated
# writable work directory at /work. Host HOME, keyrings, SSH keys, Docker
# sockets and real user data are never mounted.
# shellcheck shell=bash

if [[ -n "${SIGILNEST_LINUX_ROOTFS_SH:-}" ]]; then
    return 0
fi
SIGILNEST_LINUX_ROOTFS_SH=1

_ROOTFS_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/linux/common.sh
source "$_ROOTFS_LIB_DIR/../common.sh"

ROOTFS_IMAGE=""
ROOTFS_TAG=""
ROOTFS_INDEX_DIGEST=""
ROOTFS_AMD64_DIGEST=""
ROOTFS_ARM64_DIGEST=""

rootfs_images_lock() {
    printf '%s\n' "$_ROOTFS_LIB_DIR/images.lock"
}

# Build the rootfs-only chown shim once on the host. The shim calls no libc
# functions and is linked with -nostdlib, so it has no glibc dependency and
# loads in every rootfs (Debian/Ubuntu/Fedora/Arch). Returns the .so path.
rootfs_ensure_shim() {
    local shim_dir
    shim_dir="$(linux_repo_root)/dist/linux/cache/rootfs-shim"
    local so="$shim_dir/libchown-shim.so"
    if [[ -f "$so" ]]; then
        printf '%s\n' "$so"
        return 0
    fi
    mkdir -p "$shim_dir"
    local src="$_ROOTFS_LIB_DIR/rootfs-chown-shim.c"
    local cc=""
    if linux_have gcc; then
        cc="$(command -v gcc)"
    elif linux_have cc; then
        cc="$(command -v cc)"
    fi
    if [[ -z "$cc" ]]; then
        linux_die "rootfs shim build failed" "no host C compiler (gcc/cc) available to build $src"
    fi
    local tmp_so="$so.tmp.$$"
    "$cc" -shared -fPIC -nostdlib -O2 -o "$tmp_so" "$src" >/dev/null 2>&1 \
        || linux_die "rootfs shim build failed" "host compiler failed for $src"
    mv "$tmp_so" "$so"
    printf '%s\n' "$so"
}

rootfs_dir() {
    local name="$1"
    printf '%s\n' "${SIGILNEST_ROOTFS_DIR:-$(linux_repo_root)/dist/linux/rootfs}/$name"
}

rootfs_lookup() {
    local name="$1"
    local lock line
    lock="$(rootfs_images_lock)"
    line="$(awk -F'|' -v n="$name" '$1 == n { print; exit }' "$lock")"
    if [[ -z "$line" ]]; then
        linux_die "unknown rootfs image" "$name (see scripts/linux/lib/images.lock)"
    fi
    local _rootfs_name
    IFS='|' read -r _rootfs_name ROOTFS_IMAGE ROOTFS_TAG ROOTFS_INDEX_DIGEST ROOTFS_AMD64_DIGEST ROOTFS_ARM64_DIGEST <<< "$line"
}

rootfs_platform() {
    case "$(linux_arch)" in
        x86_64) printf 'amd64\n' ;;
        aarch64) printf 'arm64\n' ;;
    esac
}

rootfs_manifest_digest() {
    rootfs_lookup "$1"
    case "$(rootfs_platform)" in
        amd64)
            if [[ -z "$ROOTFS_AMD64_DIGEST" ]]; then
                linux_die "no amd64 rootfs digest" "image $ROOTFS_IMAGE:$ROOTFS_TAG"
            fi
            printf '%s\n' "$ROOTFS_AMD64_DIGEST"
            ;;
        arm64)
            if [[ -z "$ROOTFS_ARM64_DIGEST" ]]; then
                linux_die "no arm64 rootfs digest" "image $ROOTFS_IMAGE:$ROOTFS_TAG has no official arm64 manifest"
            fi
            printf '%s\n' "$ROOTFS_ARM64_DIGEST"
            ;;
    esac
}

_rootfs_handle_whiteouts() {
    local root="$1"
    local wh base parent
    while IFS= read -r -d '' wh; do
        base="$(basename "$wh")"
        parent="$(dirname "$wh")"
        if [[ "$base" == ".wh..wh..opq" ]]; then
            find "$parent" -mindepth 1 -maxdepth 1 ! -name '.wh.*' -exec rm -rf -- {} + 2>/dev/null || true
        else
            rm -rf -- "$parent/${base#.wh.}" 2>/dev/null || true
        fi
        rm -f -- "$wh" 2>/dev/null || true
    done < <(find "$root" -name '.wh.*' -print0 2>/dev/null)
}

_rootfs_configure() {
    local root="$1"
    mkdir -p "$root/etc" "$root/root" "$root/home/tester" "$root/tmp"
    chmod 1777 "$root/tmp" 2>/dev/null || true
    rm -f "$root/etc/resolv.conf"
    if [[ -f /etc/resolv.conf ]]; then
        cp /etc/resolv.conf "$root/etc/resolv.conf"
    else
        printf 'nameserver 1.1.1.1\n' > "$root/etc/resolv.conf"
    fi
    # Package postinst scripts chown to named system groups (adm, messagebus,
    # ...) whose gids are unmapped in the single-ID user namespace. Normalize
    # all non-tester gids to 0 right before each dpkg run so those chowns
    # succeed inside the disposable rootfs; never touches the host.
    mkdir -p "$root/usr/local/sbin"
    cat > "$root/usr/local/sbin/dpkg" <<'EOF'
#!/bin/sh
if [ -f /etc/group ]; then
    awk -F: 'BEGIN { OFS = ":" } { if ($1 != "tester") $3 = 0; print }' /etc/group > /etc/group.tmp 2>/dev/null \
        && mv /etc/group.tmp /etc/group 2>/dev/null || true
fi
exec /usr/bin/dpkg "$@"
EOF
    chmod 0755 "$root/usr/local/sbin/dpkg"
    if [[ -d "$root/etc/apt" ]]; then
        mkdir -p "$root/etc/apt/apt.conf.d"
        cat > "$root/etc/apt/apt.conf.d/99sigilnest-rootfs" <<'EOF'
APT::Sandbox::User "root";
Acquire::Retries "2";
Dir::Bin::dpkg "/usr/local/sbin/dpkg";
EOF
    fi
    # Ensure an unprivileged test user exists for getpwuid-style lookups.
    if [[ -f "$root/etc/passwd" ]] && ! grep -q '^tester:' "$root/etc/passwd"; then
        printf 'tester:x:1000:1000:SigilNest Test:/home/tester:/bin/sh\n' >> "$root/etc/passwd"
    fi
    if [[ -f "$root/etc/group" ]] && ! grep -q '^tester:' "$root/etc/group"; then
        printf 'tester:x:1000:\n' >> "$root/etc/group"
    fi
    # The unprivileged user namespace maps only gid 0 (and uid 0). Package
    # postinst scripts frequently chown to named system groups (adm, mail,
    # messagebus, ...), which fails with EINVAL when that gid is unmapped.
    # Point every non-tester group at gid 0 inside the disposable rootfs so
    # those chowns succeed; this never touches the host.
    if [[ -f "$root/etc/group" ]]; then
        awk -F: 'BEGIN { OFS = ":" } {
            if ($1 != "tester") { $3 = "0" }
            print
        }' "$root/etc/group" > "$root/etc/group.tmp" && mv "$root/etc/group.tmp" "$root/etc/group"
    fi
}

# rootfs_fetch <name> [--force]
rootfs_fetch() {
    local name="$1"
    local force="${2:-}"
    local digest dir marker current
    rootfs_lookup "$name"
    digest="$(rootfs_manifest_digest "$name")"
    dir="$(rootfs_dir "$name")"
    marker="$dir/.sigilnest-rootfs"
    current="$ROOTFS_IMAGE:$ROOTFS_TAG|$digest"
    if [[ "$force" != "--force" && -f "$marker" && "$(cat "$marker" 2>/dev/null)" == "$current" ]]; then
        printf '%s\n' "$dir"
        return 0
    fi
    linux_require_cmd curl "needed to fetch distribution rootfs"
    linux_require_cmd jq "needed to parse registry manifests"
    linux_require_cmd tar
    if ! linux_have bwrap; then
        linux_die "missing dependency" "bwrap (bubblewrap) is required for the rootfs harness"
    fi

    local repo image="$ROOTFS_IMAGE" tag="$ROOTFS_TAG"
    repo="$(linux_repo_root)"
    local tmp
    tmp="$(mktemp -d "${TMPDIR:-/tmp}/sigilnest-rootfs-$name.XXXXXX")"
    linux_cleanup_register "$tmp"

    linux_info "rootfs fetch" "$image:$tag ($digest)"
    local token
    token="$(curl -fsSL "https://auth.docker.io/token?service=registry.docker.io&scope=repository:library/$image:pull" | jq -r '.token')"
    if [[ -z "$token" || "$token" == "null" ]]; then
        linux_die "registry auth failed" "no pull token for $image"
    fi

    local manifest_url="https://registry-1.docker.io/v2/library/$image/manifests/$digest"
    local accept="application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json"
    curl -fsSL -H "Authorization: Bearer $token" -H "Accept: $accept" "$manifest_url" -o "$tmp/manifest.json"
    local layers
    layers="$(jq -r '.layers[].digest' "$tmp/manifest.json")"
    if [[ -z "$layers" ]]; then
        linux_die "registry manifest invalid" "no layers in $image@$digest"
    fi

    rm -rf "$dir"
    mkdir -p "$dir"
    local layer blob expected actual
    while IFS= read -r layer; do
        [[ -n "$layer" ]] || continue
        blob="$tmp/layer.tar"
        curl -fsSL -H "Authorization: Bearer $token" \
            "https://registry-1.docker.io/v2/library/$image/blobs/$layer" -o "$blob"
        expected="${layer#sha256:}"
        actual="$(linux_sha256 "$blob")"
        if [[ "$actual" != "$expected" ]]; then
            linux_die "rootfs layer checksum mismatch" "expected $expected, got $actual"
        fi
        tar -xf "$blob" -C "$dir" --no-same-owner 2>/dev/null || {
            if linux_have zstd; then
                zstd -dc "$blob" | tar -xf - -C "$dir" --no-same-owner
            else
                linux_die "rootfs extraction failed" "layer $layer could not be extracted (install zstd)"
            fi
        }
        _rootfs_handle_whiteouts "$dir"
        rm -f "$blob"
    done <<< "$layers"

    _rootfs_configure "$dir"
    printf '%s\n' "$current" > "$marker"
    printf '%s\n' "$dir"
}

# rootfs_run <name> [options] -- <command...>
# Options:
#   --uid <0|1000>        fake root (default) or unprivileged test uid
#   --work <dir>          writable directory bound at /work
#   --chdir <dir>         working directory inside the namespace (default /work or /root)
#   --ro-bind <src> <dst> extra read-only bind
#   --env <KEY=VALUE>     extra environment variable
#   --no-repo             do not bind the repository at /repo
rootfs_run() {
    local name="$1"
    shift
    local uid=0 work="" chdir="" no_repo=0
    local extra_ro=() extra_env=()
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --uid) uid="$2"; shift 2 ;;
            --work) work="$2"; shift 2 ;;
            --chdir) chdir="$2"; shift 2 ;;
            --ro-bind) extra_ro+=("$2" "$3"); shift 3 ;;
            --env) extra_env+=("$2"); shift 2 ;;
            --no-repo) no_repo=1; shift ;;
            --) shift; break ;;
            *) break ;;
        esac
    done
    if [[ $# -eq 0 ]]; then
        linux_die "rootfs_run usage" "no command given"
    fi
    local rootfs repo
    rootfs="$(rootfs_dir "$name")"
    if [[ ! -f "$rootfs/.sigilnest-rootfs" ]]; then
        rootfs_fetch "$name" >/dev/null
    fi
    repo="$(linux_repo_root)"
    if [[ -z "$work" ]]; then
        work="$(mktemp -d "${TMPDIR:-/tmp}/sigilnest-rootfs-work.XXXXXX")"
        linux_cleanup_register "$work"
    else
        mkdir -p "$work"
    fi
    local home="/root"
    if [[ "$uid" != "0" ]]; then
        home="/home/tester"
        mkdir -p "$rootfs/home/tester"
    fi
    if [[ -z "$chdir" ]]; then
        if [[ -n "$work" ]]; then chdir="/work"; else chdir="$home"; fi
    fi

    local args=(
        --unshare-user --uid "$uid" --gid "$uid"
        --unshare-pid --unshare-ipc --unshare-uts --new-session --die-with-parent
        --hostname sigilnest-rootfs
        --bind "$rootfs" /
        --dev /dev
        --proc /proc
        --tmpfs /tmp
        --share-net
    )
    if [[ -d /etc/ssl/certs ]]; then
        args+=(--ro-bind /etc/ssl/certs /etc/ssl/certs)
    fi
    if [[ -d /etc/ca-certificates ]]; then
        args+=(--ro-bind /etc/ca-certificates /etc/ca-certificates)
    fi
    if [[ "$no_repo" -eq 0 ]]; then
        args+=(--ro-bind "$repo" /repo)
    fi
    if [[ -n "$work" ]]; then
        args+=(--bind "$work" /work)
    fi
    if [[ "$uid" == "0" && "${SIGILNEST_ROOTFS_NO_CHOWN_SHIM:-0}" != "1" ]]; then
        local shim
        shim="$(rootfs_ensure_shim)"
        if [[ -z "$shim" || ! -f "$shim" ]]; then
            linux_die "rootfs shim unavailable" "$shim"
        fi
        mkdir -p "$rootfs/opt/sigilnest-shim"
        args+=(--ro-bind "$shim" /opt/sigilnest-shim/libchown-shim.so)
    fi
    local i=0
    while [[ $i -lt ${#extra_ro[@]} ]]; do
        args+=(--ro-bind "${extra_ro[$i]}" "${extra_ro[$((i + 1))]}")
        i=$((i + 2))
    done
    args+=(
        --chdir "$chdir"
        --clearenv
        --setenv PATH /usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
        --setenv HOME "$home"
        --setenv LANG C.UTF-8
        --setenv LC_ALL C.UTF-8
        --setenv TERM dumb
        --setenv DEBIAN_FRONTEND noninteractive
        --setenv SIGILNEST_ROOTFS_HARNESS 1
    )
    local entry
    for entry in "${extra_env[@]}"; do
        args+=(--setenv "${entry%%=*}" "${entry#*=}")
    done
    if [[ "$uid" == "0" && "${SIGILNEST_ROOTFS_NO_CHOWN_SHIM:-0}" != "1" ]]; then
        # Placed after --clearenv so the preload survives the environment reset.
        args+=(--setenv LD_PRELOAD /opt/sigilnest-shim/libchown-shim.so)
    fi
    bwrap "${args[@]}" -- "$@"
}
