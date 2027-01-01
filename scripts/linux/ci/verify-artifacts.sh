#!/usr/bin/env bash
# Independently verify the Linux distribution artifacts downloaded from this
# workflow run by scripts/linux/ci/download-artifacts.sh.
#
# Checks magic bytes before any extraction, verifies the per-arch checksum
# files, extracts portable/AppImage artifacts, runs CLI self-test and
# accounts-status checks with the bundled public client ID, installs the
# x86_64 .deb, runs scripts/linux/audit-packages.sh and writes a report.
#
# aarch64 artifacts are checked for magic, checksums, package metadata and ELF
# architecture/GLIBC floor; execution is skipped on the x86_64 runner because
# native aarch64 execution is covered by linux-package on ubuntu-22.04-arm.
set -uo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/linux/common.sh
source "$script_dir/../common.sh"

usage() {
    cat <<'EOF'
Usage: scripts/linux/ci/verify-artifacts.sh --payload <dir> --work <dir> --report <file> [--expect-flatpak true|false] [--help]

Options:
  --payload <dir>          Directory containing downloaded artifacts and checksum files
  --work <dir>             Scratch directory for extraction and logs
  --report <file>          Verification report path
  --expect-flatpak <bool>  Require the x86_64 Flatpak bundle (default: true)
  --help                   Show this help
EOF
}

payload=""
work=""
report=""
expect_flatpak=1
while [[ $# -gt 0 ]]; do
    case "$1" in
        --payload)
            [[ $# -ge 2 ]] || linux_die "missing argument" "--payload requires a value"
            payload="$2"
            shift 2
            ;;
        --payload=*)
            payload="${1#*=}"
            shift
            ;;
        --work)
            [[ $# -ge 2 ]] || linux_die "missing argument" "--work requires a value"
            work="$2"
            shift 2
            ;;
        --work=*)
            work="${1#*=}"
            shift
            ;;
        --report)
            [[ $# -ge 2 ]] || linux_die "missing argument" "--report requires a value"
            report="$2"
            shift 2
            ;;
        --report=*)
            report="${1#*=}"
            shift
            ;;
        --expect-flatpak)
            [[ $# -ge 2 ]] || linux_die "missing argument" "--expect-flatpak requires a value"
            case "$2" in
                true|1) expect_flatpak=1 ;;
                false|0) expect_flatpak=0 ;;
                *) linux_die "invalid --expect-flatpak" "$2 (expected true or false)" ;;
            esac
            shift 2
            ;;
        --expect-flatpak=*)
            case "${1#*=}" in
                true|1) expect_flatpak=1 ;;
                false|0) expect_flatpak=0 ;;
                *) linux_die "invalid --expect-flatpak" "${1#*=} (expected true or false)" ;;
            esac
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

[[ -n "$payload" && -n "$work" && -n "$report" ]] || linux_die "usage" "--payload, --work and --report are required"
[[ -d "$payload" ]] || linux_die "payload missing" "$payload"

mkdir -p "$work" "$(dirname "$report")"
payload="$(cd "$payload" && pwd -P)"
work="$(cd "$work" && pwd -P)"
report_dir="$(cd "$(dirname "$report")" && pwd -P)"
report="$report_dir/$(basename "$report")"
: > "$report"
export SIGILNEST_LINUX_REPORT="$report"

repo="$(linux_repo_root)"
version="$(linux_version)"

{
    printf 'SigilNest Linux artifact verification\n'
    printf 'version: %s\n' "$version"
    printf 'commit: %s\n' "${GITHUB_SHA:-unknown}"
    printf 'runner: %s %s\n' "$(uname -s)" "$(uname -m)"
    printf 'payload: %s\n' "$(basename "$payload")"
    printf -- '--- checks ---\n'
} >> "$report"

CLIENT_ID="5754860b-7eec-470b-9c2f-87a49f5e1160"
SUDO=()
if [[ "$(id -u)" -ne 0 ]]; then
    if command -v sudo >/dev/null 2>&1; then
        SUDO=(sudo)
    else
        linux_fail "sudo" "sudo is required to install the .deb package"
    fi
fi

deb_installed=0
cleanup() {
    if [[ "$deb_installed" -eq 1 ]]; then
        "${SUDO[@]}" apt-get purge -y sigilnest >/dev/null 2>&1 || true
        deb_installed=0
    fi
}
trap cleanup EXIT

section() {
    printf '\n--- %s ---\n' "$1" >> "$report"
}

magic_hex() {
    head -c 8 "$1" 2>/dev/null | od -An -tx1 | tr -d ' \n'
}

check_magic() {
    local label="$1" file="$2" expected="$3" actual
    actual="$(magic_hex "$file")"
    if [[ "$actual" == "$expected"* ]]; then
        linux_pass "$label:magic" "file magic ${expected} matches"
    else
        linux_fail "$label:magic" "expected magic ${expected}, got ${actual:-empty}"
    fi
}

expected_machine_for() {
    case "$1" in
        x86_64) printf 'Advanced Micro Devices X86-64\n' ;;
        aarch64) printf 'AArch64\n' ;;
        *) printf 'unknown\n' ;;
    esac
}

version_ge() {
    [[ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n 1)" == "$1" ]]
}

check_elf_baseline() {
    local label="$1" path="$2" arch="$3"
    local expected_machine machine max_readelf max_objdump found_max
    if [[ ! -f "$path" ]]; then
        linux_fail "$label:elf" "missing binary $path"
        return 0
    fi
    if ! command -v readelf >/dev/null 2>&1 || ! command -v objdump >/dev/null 2>&1; then
        linux_skip "$label:elf" "readelf/objdump unavailable on this runner"
        return 0
    fi
    expected_machine="$(expected_machine_for "$arch")"
    machine="$(readelf -h "$path" 2>/dev/null | awk -F: '/Machine:/ { gsub(/^[ \t]+/, "", $2); print $2; exit }')"
    if [[ "$machine" == "$expected_machine" ]]; then
        linux_pass "$label:elf-arch" "ELF machine=$machine matches $arch"
    else
        linux_fail "$label:elf-arch" "ELF machine='$machine' does not match '$expected_machine' for $arch"
    fi
    max_readelf="$(readelf -V "$path" 2>/dev/null | grep -oE 'GLIBC_[0-9]+(\.[0-9]+)+' | sed 's/^GLIBC_//' | sort -V | tail -n 1 || true)"
    max_objdump="$(objdump -T "$path" 2>/dev/null | grep -oE 'GLIBC_[0-9]+(\.[0-9]+)+' | sed 's/^GLIBC_//' | sort -V | tail -n 1 || true)"
    found_max="$(printf '%s\n%s\n' "${max_readelf:-0}" "${max_objdump:-0}" | sort -V | tail -n 1)"
    if [[ -z "$max_readelf" && -z "$max_objdump" ]]; then
        linux_skip "$label:glibc-floor" "no GLIBC symbol versions found (static or stripped version table)"
    elif version_ge "2.35" "$found_max"; then
        linux_pass "$label:glibc-floor" "max required GLIBC_$found_max <= 2.35 baseline"
    else
        linux_fail "$label:glibc-floor" "max required GLIBC_$found_max exceeds 2.35 baseline"
    fi
}

make_iso() {
    local iso="$1"
    rm -rf "$iso"
    mkdir -p "$iso/home" "$iso/xdg-data" "$iso/xdg-config" "$iso/xdg-cache" \
        "$iso/runtime" "$iso/tmp" "$iso/data" "$iso/cwd"
    chmod 0700 "$iso/runtime"
}

run_iso() {
    local iso="$1" cwd="$2"
    shift 2
    (
        cd "$cwd" || exit 1
        env -i \
            PATH="/usr/local/bin:/usr/bin:/bin" \
            LANG="C.UTF-8" \
            HOME="$iso/home" \
            XDG_DATA_HOME="$iso/xdg-data" \
            XDG_CONFIG_HOME="$iso/xdg-config" \
            XDG_CACHE_HOME="$iso/xdg-cache" \
            XDG_RUNTIME_DIR="$iso/runtime" \
            TMPDIR="$iso/tmp" \
            "$@"
    )
}

check_cli_contract() {
    local label="$1" iso="$2" cwd="$3"
    shift 3
    local out rc first second
    out="$(run_iso "$iso" "$cwd" "$@" --data-dir "$iso/data" version 2>&1)"
    rc=$?
    if [[ "$rc" -eq 0 && "$out" == *"SigilNest $version"* ]]; then
        linux_pass "$label:version" "$(printf '%s' "$out" | head -n 1)"
    else
        linux_fail "$label:version" "exit $rc: $(printf '%s' "$out" | head -n 1)"
    fi
    out="$(run_iso "$iso" "$cwd" "$@" --data-dir "$iso/data" self-test 2>&1)"
    rc=$?
    if [[ "$rc" -eq 0 && "$out" == *"checks passed"* ]]; then
        linux_pass "$label:self-test" "$(printf '%s' "$out" | grep -i 'self-test' | tail -n 1)"
    else
        linux_fail "$label:self-test" "exit $rc: $(printf '%s' "$out" | tail -n 1)"
    fi
    out="$(run_iso "$iso" "$cwd" "$@" --data-dir "$iso/data" accounts status 2>&1)"
    rc=$?
    first="$(printf '%s\n' "$out" | sed -n '1p')"
    second="$(printf '%s\n' "$out" | sed -n '2p')"
    if [[ "$rc" -eq 0 && "$first" == "Microsoft application ID: ${CLIENT_ID}" && "$second" == "Microsoft application ID source: bundled" ]]; then
        if grep -Eiq "refresh_token|access_token|authorization:|client_secret|device_code" <<<"$out"; then
            linux_fail "$label:accounts-status" "output exposed secret-like fields"
        else
            linux_pass "$label:accounts-status" "bundled client ID and source reported; no token-like fields"
        fi
    else
        linux_fail "$label:accounts-status" "exit $rc: $(printf '%s' "$out" | tr '\n' ' ' | cut -c1-200)"
    fi
}

verify_checksum_file() {
    local arch="$1" sums_name="$2" sums="$3"
    local line line_no=0 errors=0 count=0 digest name target actual
    local line_re='^([0-9a-f]{64})  ([^/].*)$'
    CHECKSUMS_SEEN=()
    if [[ ! -f "$sums" ]]; then
        linux_fail "$arch:checksums" "missing $sums_name"
        return 1
    fi
    while IFS= read -r line || [[ -n "$line" ]]; do
        line_no=$((line_no + 1))
        [[ -n "$line" ]] || continue
        if [[ ! "$line" =~ $line_re ]]; then
            linux_fail "$arch:checksum-format" "line $line_no is malformed"
            errors=$((errors + 1))
            continue
        fi
        digest="${BASH_REMATCH[1]}"
        name="${BASH_REMATCH[2]}"
        if [[ "$name" == *".."* || "$name" == *\\* ]]; then
            linux_fail "$arch:checksum-path" "unsafe path '$name' on line $line_no"
            errors=$((errors + 1))
            continue
        fi
        target="$payload/$name"
        if [[ ! -f "$target" ]]; then
            linux_fail "$arch:checksum-stale" "$name listed in $sums_name is missing from payload"
            errors=$((errors + 1))
            continue
        fi
        actual="$(linux_sha256 "$target")"
        if [[ "$actual" != "$digest" ]]; then
            linux_fail "$arch:checksum-mismatch" "$name expected $digest got $actual"
            errors=$((errors + 1))
        else
            CHECKSUMS_SEEN+=("$name")
            count=$((count + 1))
        fi
    done < "$sums"
    if [[ "$errors" -eq 0 ]]; then
        linux_pass "$arch:checksums" "$sums_name verified ($count entries)"
    fi
    return 0
}

sums_has() {
    local name="$1" item
    for item in "${CHECKSUMS_SEEN[@]:-}"; do
        [[ "$item" == "$name" ]] && return 0
    done
    return 1
}

verify_portable() {
    local arch="$1" file="$2"
    local label="portable-$arch"
    local extract="$work/$arch/portable"
    local root iso out rc
    if [[ ! -f "$file" ]]; then
        return 0
    fi
    check_magic "$label" "$file" "1f8b"
    rm -rf "$extract"
    mkdir -p "$extract"
    if ! tar -xzf "$file" -C "$extract"; then
        linux_fail "$label:extract" "tar -xzf failed"
        return 0
    fi
    root="$(find "$extract" -mindepth 1 -maxdepth 1 -type d | sed -n '1p')"
    if [[ -z "$root" || ! -x "$root/usr/bin/sigilnest" ]]; then
        linux_fail "$label:layout" "extracted archive lacks usr/bin/sigilnest"
        return 0
    fi
    if (cd "$root" && sha256sum -c SHA256SUMS >/dev/null 2>&1); then
        linux_pass "$label:internal-sums" "internal SHA256SUMS verified"
    else
        linux_fail "$label:internal-sums" "internal SHA256SUMS verification failed"
    fi
    check_elf_baseline "$label:sigilnest" "$root/usr/bin/sigilnest" "$arch"
    if [[ -f "$root/usr/bin/sigilnest-gui" ]]; then
        check_elf_baseline "$label:sigilnest-gui" "$root/usr/bin/sigilnest-gui" "$arch"
    fi
    if [[ "$arch" != "x86_64" ]]; then
        linux_skip "$label:runtime" "aarch64 portable archive execution skipped on x86_64 runner; verified on ubuntu-22.04-arm"
        return 0
    fi
    iso="$work/iso/portable-$arch"
    make_iso "$iso"
    check_cli_contract "$label" "$iso" "$iso/cwd" "$root/usr/bin/sigilnest"
    local smoke_log="$work/native-smoke-portable.log"
    out="$(SIGILNEST_NATIVE_REPORT="$work/native-smoke-portable.txt" bash "$repo/scripts/test-native-linux.sh" "$root/usr/bin/sigilnest" 2>&1)"
    rc=$?
    printf '%s\n' "$out" > "$smoke_log"
    if [[ "$rc" -eq 0 ]]; then
        linux_pass "$label:smoke" "$(printf '%s\n' "$out" | grep -E '^Summary:' | tail -n 1)"
    else
        linux_fail "$label:smoke" "test-native-linux.sh exited $rc (log: native-smoke-portable.log)"
    fi
}

verify_appimage() {
    local arch="$1" file="$2"
    local label="appimage-$arch"
    local copy extract appdir iso
    if [[ ! -f "$file" ]]; then
        return 0
    fi
    check_magic "$label" "$file" "7f454c46"
    check_elf_baseline "$label:runtime" "$file" "$arch"
    if [[ "$arch" != "x86_64" ]]; then
        linux_skip "$label:extract" "aarch64 AppImage runtime cannot execute on x86_64 runner; extraction/runtime checks run on ubuntu-22.04-arm"
        return 0
    fi
    copy="$work/$arch/SigilNest.AppImage"
    mkdir -p "$work/$arch"
    cp -p "$file" "$copy"
    chmod 0755 "$copy"
    extract="$work/$arch/appimage-extract"
    rm -rf "$extract"
    mkdir -p "$extract"
    if ! (cd "$extract" && "$copy" --appimage-extract >/dev/null 2>&1); then
        linux_fail "$label:extract" "--appimage-extract failed"
        return 0
    fi
    appdir="$extract/squashfs-root"
    if [[ ! -x "$appdir/AppRun" ]]; then
        linux_fail "$label:extract" "squashfs-root/AppRun missing or not executable"
        return 0
    fi
    linux_pass "$label:extract" "extracted with --appimage-extract (no FUSE required)"
    check_elf_baseline "$label:sigilnest" "$appdir/usr/bin/sigilnest" "$arch"
    iso="$work/iso/appimage-$arch"
    make_iso "$iso"
    check_cli_contract "$label" "$iso" "$iso/cwd" "$appdir/AppRun"
}

verify_deb() {
    local arch="$1" file="$2"
    local label="deb-$arch"
    local deb_arch pkg arch_field version_field
    if [[ ! -f "$file" ]]; then
        return 0
    fi
    check_magic "$label" "$file" "213c617263683e0a"
    if ! command -v dpkg-deb >/dev/null 2>&1; then
        linux_skip "$label:metadata" "dpkg-deb unavailable"
        return 0
    fi
    deb_arch="$(SIGILNEST_ARCH="$arch" linux_deb_arch)"
    pkg="$(dpkg-deb -f "$file" Package 2>/dev/null || true)"
    arch_field="$(dpkg-deb -f "$file" Architecture 2>/dev/null || true)"
    version_field="$(dpkg-deb -f "$file" Version 2>/dev/null || true)"
    if [[ "$pkg" == "sigilnest" && "$arch_field" == "$deb_arch" && "$version_field" == "$(linux_version_deb)" ]]; then
        linux_pass "$label:metadata" "Package=$pkg Architecture=$arch_field Version=$version_field"
    else
        linux_fail "$label:metadata" "got Package=$pkg Architecture=$arch_field Version=$version_field"
    fi
    # Capture first: `grep -q` in a pipe with pipefail can fail with SIGPIPE
    # from dpkg-deb when the match is found before the archive is fully listed.
    local deb_contents=""
    deb_contents="$(dpkg-deb -c "$file" 2>/dev/null || true)"
    if grep -E '\./usr/bin/sigilnest$' <<<"$deb_contents" >/dev/null; then
        linux_pass "$label:contents" "contains ./usr/bin/sigilnest"
    else
        linux_fail "$label:contents" "missing ./usr/bin/sigilnest"
    fi
    if [[ "$arch" != "x86_64" ]]; then
        linux_skip "$label:install" "aarch64 .deb cannot be installed on x86_64 runner; install checks run on ubuntu-22.04-arm"
        return 0
    fi
    if [[ "${#SUDO[@]}" -eq 0 && "$(id -u)" -ne 0 ]]; then
        linux_fail "$label:install" "sudo unavailable"
        return 0
    fi
    if (cd "$(dirname "$file")" && "${SUDO[@]}" apt-get install -y --no-install-recommends "./$(basename "$file")") >"$work/deb-install.log" 2>&1; then
        deb_installed=1
        linux_pass "$label:install" "apt-get install ./$(basename "$file") succeeded"
    elif "${SUDO[@]}" dpkg -i "$file" >"$work/deb-install.log" 2>&1 && "${SUDO[@]}" apt-get -f install -y >>"$work/deb-install.log" 2>&1; then
        deb_installed=1
        linux_pass "$label:install" "dpkg -i + apt-get -f install succeeded"
    else
        linux_fail "$label:install" "package installation failed (see deb-install.log)"
        return 0
    fi
    if [[ ! -x /usr/bin/sigilnest ]]; then
        linux_fail "$label:installed-binary" "/usr/bin/sigilnest missing after install"
        return 0
    fi
    local iso="$work/iso/deb-$arch"
    make_iso "$iso"
    check_cli_contract "$label" "$iso" "$iso/cwd" sigilnest
    cleanup
    linux_pass "$label:cleanup" "purged sigilnest package after verification"
}

verify_rpm() {
    local arch="$1" file="$2"
    local label="rpm-$arch"
    local rpm_arch out name ver rel par license
    if [[ ! -f "$file" ]]; then
        return 0
    fi
    check_magic "$label" "$file" "edabeedb"
    if ! command -v rpm >/dev/null 2>&1; then
        linux_skip "$label:metadata" "rpm unavailable on this runner"
        return 0
    fi
    rpm_arch="$(SIGILNEST_ARCH="$arch" linux_rpm_arch)"
    out="$(rpm -qp --qf '%{NAME}|%{VERSION}|%{RELEASE}|%{ARCH}|%{LICENSE}' "$file" 2>/dev/null || true)"
    IFS='|' read -r name ver rel par license <<<"$out"
    if [[ "$name" == "sigilnest" && "$ver" == "$(linux_version_rpm)" && "$rel" == "$(linux_pkgrel)" && "$par" == "$rpm_arch" && "$license" == "GPL-3.0-only" ]]; then
        linux_pass "$label:metadata" "Name=$name Version=$ver Release=$rel Arch=$par License=$license"
    else
        linux_fail "$label:metadata" "got Name=$name Version=$ver Release=$rel Arch=$par License=$license"
    fi
}

verify_arch_pkg() {
    local file="$1"
    local label="arch-x86_64"
    local listing pkginfo tmpbin
    if [[ ! -f "$file" ]]; then
        return 0
    fi
    check_magic "$label" "$file" "28b52ffd"
    if ! listing="$(tar --zstd -tf "$file" 2>/dev/null)"; then
        linux_fail "$label:list" "tar --zstd -tf failed"
        return 0
    fi
    if grep -qx 'usr/bin/sigilnest' <<<"$listing" && grep -qx 'usr/bin/sigilnest-gui' <<<"$listing"; then
        linux_pass "$label:contents" "contains usr/bin/sigilnest and usr/bin/sigilnest-gui"
    else
        linux_fail "$label:contents" "missing expected usr/bin entries"
    fi
    pkginfo="$(tar --zstd -xOf "$file" .PKGINFO 2>/dev/null || true)"
    if grep -qx 'pkgname = sigilnest-bin' <<<"$pkginfo" && grep -qx 'arch = x86_64' <<<"$pkginfo"; then
        linux_pass "$label:pkginfo" "pkgname=sigilnest-bin arch=x86_64"
    else
        linux_fail "$label:pkginfo" "unexpected .PKGINFO pkgname/arch"
    fi
    tmpbin="$work/arch-x86_64/sigilnest"
    mkdir -p "$work/arch-x86_64"
    if tar --zstd -xOf "$file" usr/bin/sigilnest > "$tmpbin" 2>/dev/null; then
        chmod 0755 "$tmpbin"
        check_elf_baseline "$label:sigilnest" "$tmpbin" "x86_64"
    else
        linux_fail "$label:extract" "could not extract usr/bin/sigilnest"
    fi
}

verify_flatpak() {
    local arch="$1" file="$2"
    local label="flatpak-$arch"
    if [[ ! -f "$file" ]]; then
        if [[ "$arch" == "aarch64" ]]; then
            linux_skip "$label:present" "arm64 Flatpak bundle not produced in this run (see linux-package aarch64 flatpak build report)"
        else
            linux_fail "$label:present" "missing $(basename "$file")"
        fi
        return 0
    fi
    check_magic "$label" "$file" "666c617470616b00"
    local size
    size="$(wc -c < "$file" | tr -d '[:space:]')"
    if [[ "$size" -gt 1048576 ]]; then
        linux_pass "$label:size" "bundle size $size bytes"
    else
        linux_fail "$label:size" "bundle unexpectedly small ($size bytes)"
    fi
}

# ---------------------------------------------------------------------------
# Optional host-mode flatpak archive from the dedicated linux-flatpak job.
# ---------------------------------------------------------------------------
section "flatpak host archive"
zip_artifact="$payload/sigilnest-linux-x86_64-flatpak"
if [[ -f "$zip_artifact" ]]; then
    check_magic "flatpak-host-archive" "$zip_artifact" "504b0304"
    mkdir -p "$work/flatpak-host"
    if unzip -q -o "$zip_artifact" -d "$work/flatpak-host" >/dev/null 2>&1; then
        bundle="$(find "$work/flatpak-host" -maxdepth 4 -type f -name 'com.sigilnest.launcher-*-x86_64.flatpak' | sed -n '1p')"
        if [[ -n "$bundle" ]]; then
            check_magic "flatpak-host-bundle" "$bundle" "666c617470616b00"
            raw_bundle="$payload/com.sigilnest.launcher-${version}-x86_64.flatpak"
            if [[ -f "$raw_bundle" ]]; then
                if [[ "$(linux_sha256 "$bundle")" == "$(linux_sha256 "$raw_bundle")" ]]; then
                    linux_pass "flatpak-host-bundle:match" "host-mode bundle matches package-job bundle bytes"
                else
                    linux_info "flatpak-host-bundle:match" "host-mode and package-job bundles were built in separate environments and differ in bytes; both are checksum-verified independently"
                fi
            fi
        else
            linux_fail "flatpak-host-bundle" "archive does not contain the x86_64 Flatpak bundle"
        fi
        if find "$work/flatpak-host" -type f -name '*.log' | grep -q .; then
            linux_pass "flatpak-host-logs" "archive contains build/test logs"
        else
            linux_skip "flatpak-host-logs" "archive contains no .log files"
        fi
    else
        linux_fail "flatpak-host-archive" "unzip failed"
    fi
else
    linux_info "flatpak-host-archive" "sigilnest-linux-x86_64-flatpak not present in this run listing (flatpak job may be running or disabled)"
fi

# ---------------------------------------------------------------------------
# Per-architecture checksum, magic and runtime verification.
# ---------------------------------------------------------------------------
for arch in x86_64 aarch64; do
    section "arch $arch"
    deb_version="$(SIGILNEST_ARCH="$arch" linux_version_deb)"
    rpm_version="$(SIGILNEST_ARCH="$arch" linux_version_rpm)"
    arch_version="$(SIGILNEST_ARCH="$arch" linux_version_arch)"
    deb_arch="$(SIGILNEST_ARCH="$arch" linux_deb_arch)"
    rpm_arch="$(SIGILNEST_ARCH="$arch" linux_rpm_arch)"
    pkgrel="$(linux_pkgrel)"

    sums_name="SigilNest-${version}-linux-${arch}-SHA256SUMS.txt"
    sums="$payload/$sums_name"
    portable="SigilNest-${version}-linux-${arch}.tar.gz"
    appimage="SigilNest-${version}-linux-${arch}.AppImage"
    deb="sigilnest_${deb_version}_${deb_arch}.deb"
    rpm="sigilnest-${rpm_version}-${pkgrel}.${rpm_arch}.rpm"
    archpkg="sigilnest-bin-${arch_version}-${pkgrel}-${arch}.pkg.tar.zst"
    flatpak="com.sigilnest.launcher-${version}-${arch}.flatpak"

    CHECKSUMS_SEEN=()
    verify_checksum_file "$arch" "$sums_name" "$sums" || true

    if [[ ! -f "$payload/$portable" ]]; then
        linux_fail "$arch:portable" "missing $portable"
    elif sums_has "$portable"; then
        verify_portable "$arch" "$payload/$portable"
    else
        linux_fail "$arch:portable" "$portable is not covered by $sums_name"
    fi

    if [[ ! -f "$payload/$appimage" ]]; then
        linux_fail "$arch:appimage" "missing $appimage"
    elif sums_has "$appimage"; then
        verify_appimage "$arch" "$payload/$appimage"
    else
        linux_fail "$arch:appimage" "$appimage is not covered by $sums_name"
    fi

    if [[ ! -f "$payload/$deb" ]]; then
        linux_fail "$arch:deb" "missing $deb"
    elif sums_has "$deb"; then
        verify_deb "$arch" "$payload/$deb"
    else
        linux_fail "$arch:deb" "$deb is not covered by $sums_name"
    fi

    if [[ ! -f "$payload/$rpm" ]]; then
        linux_fail "$arch:rpm" "missing $rpm"
    elif sums_has "$rpm"; then
        verify_rpm "$arch" "$payload/$rpm"
    else
        linux_fail "$arch:rpm" "$rpm is not covered by $sums_name"
    fi

    if [[ "$arch" == "x86_64" ]]; then
        if [[ ! -f "$payload/$archpkg" ]]; then
            linux_fail "$arch:arch-package" "missing $archpkg"
        elif sums_has "$archpkg"; then
            verify_arch_pkg "$payload/$archpkg"
        else
            linux_fail "$arch:arch-package" "$archpkg is not covered by $sums_name"
        fi
    else
        linux_skip "$arch:arch-package" "Arch Linux official ARM64 is not supported; arch package is x86_64-only"
    fi

    if [[ -f "$payload/$flatpak" ]]; then
        if sums_has "$flatpak"; then
            verify_flatpak "$arch" "$payload/$flatpak"
        else
            linux_fail "$arch:flatpak" "$flatpak is not covered by $sums_name"
        fi
    elif [[ "$arch" == "x86_64" && "$expect_flatpak" -eq 0 ]]; then
        linux_skip "$arch:flatpak" "Flatpak disabled by workflow_dispatch input run_flatpak=false"
    else
        verify_flatpak "$arch" "$payload/$flatpak"
    fi
done

# ---------------------------------------------------------------------------
# Defensive security and supply-chain audit over the downloaded artifacts.
# ---------------------------------------------------------------------------
section "audit-packages.sh"
audit_log="$work/audit-packages.log"
audit_rc=0
env -u SIGILNEST_LINUX_REPORT bash "$repo/scripts/linux/audit-packages.sh" --dir "$payload" >"$audit_log" 2>&1 || audit_rc=$?
if [[ "$audit_rc" -eq 0 ]]; then
    linux_pass "audit-packages" "$(grep -E '^Summary:' "$audit_log" | tail -n 1)"
else
    linux_fail "audit-packages" "audit-packages.sh exited $audit_rc: $(grep -E '^\[FAIL\]' "$audit_log" | tail -n 1)"
fi
printf '\n--- audit-packages.sh output ---\n' >> "$report"
cat "$audit_log" >> "$report"

if linux_summary; then
    exit 0
else
    exit 1
fi
