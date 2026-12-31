#!/usr/bin/env bash
# Build the relocatable SigilNest Linux tar.gz distribution.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/linux/common.sh
source "$script_dir/common.sh"

usage() {
    cat <<'EOF'
Usage: scripts/linux/build-portable.sh [--arch <x86_64|aarch64|host>] [--help]

Builds dist/linux/out/SigilNest-<version>-linux-<arch>.tar.gz from the shared
staged tree and writes its sibling checksum file. Never rebuilds Cargo unless
the staged binary is missing (via linux_ensure_stage).

Options:
  --arch <arch>   Target architecture (default: host)
  --help          Show this help
EOF
}

arch_arg="host"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --arch) arch_arg="$2"; shift 2 ;;
        --arch=*) arch_arg="${1#*=}"; shift ;;
        --help|-h) usage; exit 0 ;;
        *) linux_die "unknown argument" "$1 (use --help)" ;;
    esac
done

if [[ "$arch_arg" == "host" ]]; then
    arch="$(linux_arch)"
else
    arch="$(SIGILNEST_ARCH="$arch_arg" linux_arch)"
    export SIGILNEST_ARCH="$arch"
fi
version="$(linux_version)"
repo="$(linux_repo_root)"
out_dir="$(linux_out_dir)"
stage="$(linux_ensure_stage "$arch")"
build_info="$(linux_build_info_file "$arch")"

if [[ ! -x "$stage/usr/bin/sigilnest" ]]; then
    linux_die "staged binary missing" "run scripts/linux/build-linux.sh --arch $arch first"
fi
if [[ ! -f "$build_info" ]]; then
    linux_die "build info missing" "$build_info (rebuild with scripts/linux/build-linux.sh --arch $arch)"
fi

portable_readme="$repo/packaging/linux/portable/README.md"
if [[ ! -f "$portable_readme" ]]; then
    linux_die "portable README missing" "$portable_readme"
fi

# linux_workdir registers an EXIT cleanup trap; call it in this shell (not in a
# command-substitution subshell) so the directory survives until script exit.
_work_pointer="$(mktemp "${TMPDIR:-/tmp}/sigilnest-portable-pointer.XXXXXX")"
linux_workdir "sigilnest-portable" > "$_work_pointer"
work="$(cat "$_work_pointer")"
rm -f -- "$_work_pointer"
archive_name="SigilNest-${version}-linux-${arch}"
root="$work/$archive_name"

# Relocatable application tree from the shared stage (desktop entry, metainfo,
# icons, license, third-party notices and docs).
linux_stage_tree "$arch" "$root"

# Root-level copies for discoverability and the portable-specific README.
install -m 0644 "$repo/LICENSE" "$root/LICENSE"
if [[ -f "$repo/THIRD-PARTY.md" ]]; then
    install -m 0644 "$repo/THIRD-PARTY.md" "$root/THIRD-PARTY.md"
else
    linux_die "third-party notices missing" "$repo/THIRD-PARTY.md"
fi
mkdir -p "$root/docs"
if [[ -f "$repo/docs/LINUX.md" ]]; then
    install -m 0644 "$repo/docs/LINUX.md" "$root/docs/LINUX.md"
else
    install -m 0644 "$repo/README.md" "$root/docs/README.md"
fi
install -m 0644 "$portable_readme" "$root/README.md"

# Build metadata plus a short note separating app files from portable user data.
cp "$build_info" "$root/build-info.txt"
printf '%s\n' \
    '# Portable archive: usr/ contains relocatable application files; user data stays outside the application directory unless portable mode (--portable or portable.marker) is enabled.' \
    >> "$root/build-info.txt"
chmod 0644 "$root/build-info.txt"

# Normalize modes so archive permissions do not depend on the build umask.
find "$root" -type d -exec chmod 0755 {} +
find "$root" -type f -exec chmod 0644 {} +
chmod 0755 "$root/usr/bin/sigilnest"
if [[ -f "$root/usr/bin/sigilnest-gui" ]]; then
    chmod 0755 "$root/usr/bin/sigilnest-gui"
fi

# Internal checksums for every file except the checksum file itself.
linux_write_sha256sums "$root" "$root/SHA256SUMS"
chmod 0644 "$root/SHA256SUMS"

# Deterministic timestamp: SOURCE_DATE_EPOCH, then the recorded build epoch,
# then the recorded build UTC time, then the Unix epoch.
mtime=""
if [[ -n "${SOURCE_DATE_EPOCH:-}" ]]; then
    mtime="$SOURCE_DATE_EPOCH"
else
    mtime="$(awk -F= '$1 == "source_date_epoch" { print $2; exit }' "$build_info")"
    if [[ -z "$mtime" ]]; then
        built_utc="$(awk -F= '$1 == "built_utc" { print $2; exit }' "$build_info")"
        if [[ -n "$built_utc" ]]; then
            mtime="$(date -u -d "$built_utc" +%s 2>/dev/null || true)"
        fi
    fi
fi
if [[ -z "$mtime" ]]; then
    mtime=0
fi
if [[ ! "$mtime" =~ ^[0-9]+$ ]]; then
    linux_die "invalid build timestamp" "expected numeric epoch, got '$mtime'"
fi

mkdir -p "$out_dir"
artifact="$out_dir/${archive_name}.tar.gz"
tmp_artifact="$(mktemp "$out_dir/.portable-archive.XXXXXX.tar.gz")"
linux_cleanup_register "$tmp_artifact"
tar --sort=name --owner=0 --group=0 --numeric-owner \
    --mtime="@${mtime}" --format=gnu \
    -C "$work" -cf - "$archive_name" | gzip -n -9 > "$tmp_artifact"
mv "$tmp_artifact" "$artifact"
chmod 0644 "$artifact"

checksum_file="$out_dir/${archive_name}-SHA256SUMS.txt"
artifact_base="$(basename "$artifact")"
artifact_sha="$(linux_sha256 "$artifact")"
lock_file="$out_dir/.sigilnest-sha256sums.lock"
tmp_checksum="$(mktemp "$out_dir/.portable-checksum.XXXXXX")"
linux_cleanup_register "$tmp_checksum"
# Sibling checksum file is shared by all formats: preserve existing entries,
# replace this archive's line, sort by relative path and replace atomically.
# The persistent lock mirrors packaging/linux/arch/arch-rootfs.sh so concurrent
# package builds do not drop each other's entries.
(
    flock 9
    {
        if [[ -f "$checksum_file" ]]; then
            awk -v base="$artifact_base" '$2 != base { print }' "$checksum_file"
        fi
        printf '%s  %s\n' "$artifact_sha" "$artifact_base"
    } | LC_ALL=C sort -k2 -u > "$tmp_checksum"
    mv "$tmp_checksum" "$checksum_file"
) 9>"$lock_file"
chmod 0644 "$checksum_file"

linux_info "portable" "built $artifact ($(linux_file_size "$artifact") bytes, sha256 $(linux_sha256 "$artifact"))"
printf '%s\n' "$artifact"
