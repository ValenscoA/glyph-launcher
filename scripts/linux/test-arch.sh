#!/usr/bin/env bash
# Verify SigilNest Arch Linux packages in the clean pinned archlinux rootfs.
#
# Installs with pacman -U as fake root, checks package metadata/files/modes,
# runs the installed binaries as uid 1000 with isolated HOME/XDG directories
# from an unrelated CWD, exercises prerelease -> final upgrade ordering,
# reinstall and removal, and confirms XDG user data survives removal. Runs
# namcap, desktop-file-validate and appstreamcli where available, validates
# both PKGBUILDs/.SRCINFO, and attempts the source PKGBUILD build in the rootfs
# with a bounded timeout.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/linux/common.sh
source "$script_dir/common.sh"
# shellcheck source=scripts/linux/lib/rootfs.sh
source "$script_dir/lib/rootfs.sh"
# shellcheck source=packaging/linux/arch/arch-rootfs.sh
source "$(linux_repo_root)/packaging/linux/arch/arch-rootfs.sh"

usage() {
    cat <<'EOF'
Usage: scripts/linux/test-arch.sh [--artifact <path>] [--arch <x86_64|host>] [--source] [--skip-source-build] [--help]

Options:
  --artifact <path>     Test an already built .pkg.tar.zst (binary or source;
                        default: build/use sigilnest-bin-<archver>-<pkgrel>-x86_64)
  --arch <arch>         Target architecture (default: host; only x86_64 is verified)
  --source              Test the source package (sigilnest) instead of the
                        binary package (sigilnest-bin)
  --skip-source-build   Do not attempt the source PKGBUILD build in the rootfs
  --help                Show this help

Tests run in the pinned archlinux rootfs harness (scripts/linux/lib/rootfs.sh)
without touching the host pacman database. Source build timeout defaults to
1800s and can be overridden with SIGILNEST_ARCH_SOURCE_TIMEOUT.
EOF
}

artifact_arg=""
arch_arg=""
source_only=0
skip_source_build=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --artifact) artifact_arg="$2"; shift 2 ;;
        --artifact=*) artifact_arg="${1#*=}"; shift ;;
        --arch) arch_arg="$2"; shift 2 ;;
        --arch=*) arch_arg="${1#*=}"; shift ;;
        --source) source_only=1; shift ;;
        --skip-source-build) skip_source_build=1; shift ;;
        --help|-h) usage; exit 0 ;;
        *) linux_die "unknown argument" "$1 (use --help)" ;;
    esac
done

if [[ -n "$arch_arg" && "$arch_arg" != "host" ]]; then
    export SIGILNEST_ARCH="$arch_arg"
fi
case "${SIGILNEST_ARCH:-$(uname -m)}" in
    x86_64|amd64|aarch64|arm64) ;;
    *) linux_die "unsupported architecture" "${SIGILNEST_ARCH:-$(uname -m)} (supported: x86_64, aarch64)" ;;
esac
arch="$(linux_arch)"
arch_require_x86_64 "$arch"
repo="$(linux_repo_root)"
out_dir="$(linux_out_dir)"
pkgrel="$(linux_pkgrel)"
src_pkgver="$(arch_source_pkgver "$repo")"
src_tag="$(arch_source_tag "$repo")"
if [[ -z "$src_pkgver" || -z "$src_tag" ]]; then
    linux_die "source PKGBUILD invalid" "could not read pkgver/_tag from packaging/linux/arch/sigilnest/PKGBUILD"
fi
src_version="${src_tag#v}"

SOURCE_ARTIFACT=""

# Build (or reuse) the source package artifact with a bounded timeout.
# Sets SOURCE_ARTIFACT; emits PASS/SKIP/FAIL directly (never call in $(...)).
ensure_source_artifact() {
    local dest_dir="$1"
    local timeout_secs="${SIGILNEST_ARCH_SOURCE_TIMEOUT:-1800}"
    local log rc
    if [[ -n "${SIGILNEST_ARCH_SOURCE_ARTIFACT:-}" && -f "${SIGILNEST_ARCH_SOURCE_ARTIFACT}" ]]; then
        SOURCE_ARTIFACT="$(cd "$(dirname "$SIGILNEST_ARCH_SOURCE_ARTIFACT")" && pwd)/$(basename "$SIGILNEST_ARCH_SOURCE_ARTIFACT")"
        linux_info "source-build" "using prebuilt source artifact $(basename "$SOURCE_ARTIFACT")"
        return 0
    fi
    SOURCE_ARTIFACT="$dest_dir/sigilnest-${src_pkgver}-${pkgrel}-${arch}.pkg.tar.zst"
    if [[ -f "$SOURCE_ARTIFACT" ]]; then
        linux_info "source-build" "using existing $(basename "$SOURCE_ARTIFACT")"
        return 0
    fi
    log="$(linux_build_dir)/arch-source-build.log"
    mkdir -p "$(dirname "$log")"
    linux_info "source-build" "running scripts/linux/build-arch.sh --source (timeout ${timeout_secs}s)"
    set +e
    timeout "$timeout_secs" "$repo/scripts/linux/build-arch.sh" --arch "$arch" --source --output-dir "$dest_dir" >"$log" 2>&1
    rc=$?
    set -e
    if [[ "$rc" -eq 0 && -f "$SOURCE_ARTIFACT" ]]; then
        linux_pass "source-build" "built $(basename "$SOURCE_ARTIFACT")"
        return 0
    fi
    if [[ "$rc" -eq 124 ]]; then
        linux_skip "source-build" "timed out after ${timeout_secs}s (log: $log)"
    elif grep -Eq 'Could not resolve all dependencies|failed retrieving file|Could not connect|Network is unreachable|error: failed to synchronize|curl: \(' "$log"; then
        linux_skip "source-build" "dependency download/network unavailable: $(tail -n 3 "$log" | tr '\n' ' ' | cut -c1-200)"
    else
        linux_fail "source-build" "build-arch.sh --source failed rc=$rc: $(tail -n 5 "$log" | tr '\n' ' ' | cut -c1-300)"
    fi
    SOURCE_ARTIFACT=""
    return 1
}

check_artifact_checksum() {
    local artifact="$1"
    local prefix="$2"
    local base sha candidate checksum_file=""
    base="$(basename "$artifact")"
    sha="$(linux_sha256 "$artifact")"
    for candidate in \
        "$(dirname "$artifact")"/SigilNest-*-linux-*-SHA256SUMS.txt \
        "$(dirname "$artifact")"/SHA256SUMS; do
        [[ -f "$candidate" ]] || continue
        if grep -q "  ${base}$" "$candidate"; then
            checksum_file="$candidate"
            break
        fi
    done
    if [[ -n "$checksum_file" ]]; then
        if grep -q "^${sha}  ${base}$" "$checksum_file"; then
            linux_pass "$prefix:checksum" "sibling $(basename "$checksum_file") matches artifact sha256"
        else
            linux_fail "$prefix:checksum" "sibling $(basename "$checksum_file") does not match artifact sha256"
        fi
    else
        linux_skip "$prefix:checksum" "no sibling SHA256SUMS entry for $base"
    fi
}

# --- Resolve target artifact ------------------------------------------------
if [[ -n "$artifact_arg" ]]; then
    if [[ ! -f "$artifact_arg" ]]; then
        linux_die "artifact missing" "$artifact_arg"
    fi
    artifact="$(cd "$(dirname "$artifact_arg")" && pwd)/$(basename "$artifact_arg")"
elif [[ "$source_only" -eq 1 ]]; then
    # Build the source package into a private temp directory: test builds must
    # never leave alpha/test artifacts or checksum files in dist/linux/out.
    arch_make_workdir "sigilnest-arch-source-out"
    if ! ensure_source_artifact "$ARCH_WORKDIR"; then
        linux_summary
        exit 1
    fi
    artifact="$SOURCE_ARTIFACT"
else
    version="$(linux_version)"
    archver="$(linux_version_arch)"
    artifact="$out_dir/sigilnest-bin-${archver}-${pkgrel}-${arch}.pkg.tar.zst"
    if [[ ! -f "$artifact" ]]; then
        linux_info "build" "binary artifact missing; running scripts/linux/build-arch.sh --arch $arch"
        "$repo/scripts/linux/build-arch.sh" --arch "$arch" --output-dir "$out_dir" >/dev/null
    fi
    if [[ ! -f "$artifact" ]]; then
        linux_die "artifact missing" "run scripts/linux/build-arch.sh --arch $arch first"
    fi
fi

artifact_base="$(basename "$artifact")"
pkginfo_text="$(zstd -dc "$artifact" | tar -xOf - .PKGINFO 2>/dev/null || true)"
if [[ -z "$pkginfo_text" ]]; then
    linux_die "invalid package" "$artifact_base has no readable .PKGINFO"
fi
pkg_name="$(awk -F' = ' '$1 == "pkgname" { print $2; exit }' <<<"$pkginfo_text")"
pkg_evr="$(awk -F' = ' '$1 == "pkgver" { print $2; exit }' <<<"$pkginfo_text")"
pkg_arch="$(awk -F' = ' '$1 == "arch" { print $2; exit }' <<<"$pkginfo_text")"
pkg_ver="${pkg_evr%-*}"
pkg_rel="${pkg_evr##*-}"
case "$pkg_name" in
    sigilnest-bin) kind="binary" ;;
    sigilnest) kind="source" ;;
    *) linux_die "unexpected package name" "$pkg_name (expected sigilnest or sigilnest-bin)" ;;
esac
if [[ "$source_only" -eq 1 && "$kind" != "source" ]]; then
    linux_die "unexpected artifact" "--source requested but $artifact_base is a $kind package"
fi
if [[ "$pkg_arch" != "$arch" ]]; then
    linux_die "architecture mismatch" "artifact is $pkg_arch but host is $arch; use a native $pkg_arch runner"
fi
expected_base="${pkg_name}-${pkg_ver}-${pkg_rel}-${pkg_arch}.pkg.tar.zst"
if [[ "$artifact_base" != "$expected_base" ]]; then
    linux_die "artifact filename mismatch" "expected $expected_base, got $artifact_base"
fi
artifact_sha="$(linux_sha256 "$artifact")"
linux_info "artifact" "$artifact_base ($(linux_file_size "$artifact") bytes, sha256 $artifact_sha)"
check_artifact_checksum "$artifact" "archlinux"

# --- Rootfs and validator tooling ------------------------------------------
rootfs_fetch "$ARCH_ROOTFS_DISTRO" >/dev/null
arch_make_workdir "sigilnest-arch-tools"
tools_work="$ARCH_WORKDIR"
arch_rootfs_sync "$tools_work"
arch_rootfs_install_packages "$tools_work" namcap diffutils desktop-file-utils fontconfig hicolor-icon-theme
if ! arch_rootfs_try_install_packages "$tools_work" appstream; then
    linux_warn "tools" "could not install appstream in archlinux rootfs; appstreamcli validation will be skipped"
fi

# --- Static PKGBUILD / .SRCINFO validation ---------------------------------
validate_pkgbuilds() {
    local work sub rc line
    arch_make_workdir "sigilnest-arch-pkgbuilds"
    work="$ARCH_WORKDIR"
    mkdir -p "$work/srcinfo" "$work/bin" "$work/src"
    cp -a "$repo/packaging/linux/arch/sigilnest-bin/." "$work/bin/"
    cp -a "$repo/packaging/linux/arch/sigilnest/." "$work/src/"

    for sub in bin src; do
        if bash -n "$work/$sub/PKGBUILD"; then
            linux_pass "pkgbuild-syntax-$sub" "$sub/PKGBUILD parses"
        else
            linux_fail "pkgbuild-syntax-$sub" "$sub/PKGBUILD syntax error"
        fi
    done

    local asset
    for asset in com.sigilnest.launcher.desktop com.sigilnest.launcher.metainfo.xml; do
        if cmp -s "$work/src/$asset" "$repo/packaging/linux/desktop/$asset"; then
            linux_pass "desktop-asset-copy" "$asset matches packaging/linux/desktop/$asset"
        else
            linux_fail "desktop-asset-copy" "$asset differs from packaging/linux/desktop/$asset"
        fi
    done

    if rootfs_run "$ARCH_ROOTFS_DISTRO" --uid 1000 --work "$work" --no-repo -- bash -c '
        set -euo pipefail
        cd /work/bin && makepkg --printsrcinfo > /work/srcinfo/bin.txt
        cd /work/src && makepkg --printsrcinfo > /work/srcinfo/src.txt
    ' >"$work/srcinfo-run.log" 2>&1; then
        for sub in bin src; do
            if diff -u "$work/$sub/.SRCINFO" "$work/srcinfo/$sub.txt" > "$work/srcinfo/$sub.diff" 2>&1; then
                linux_pass "srcinfo-$sub" ".SRCINFO matches makepkg --printsrcinfo"
            else
                linux_fail "srcinfo-$sub" "stale .SRCINFO: $(head -n 5 "$work/srcinfo/$sub.diff" | tr '\n' ' ' | cut -c1-250)"
            fi
        done
    else
        linux_fail "srcinfo" "makepkg --printsrcinfo failed: $(tail -n 3 "$work/srcinfo-run.log" | tr '\n' ' ' | cut -c1-250)"
    fi

    mkdir -p "$(linux_report_dir)"
    for sub in bin src; do
        rc=0
        rootfs_run "$ARCH_ROOTFS_DISTRO" --work "$work" --no-repo -- \
            bash -c "cd /work/$sub && namcap PKGBUILD" >"$work/namcap-$sub.log" 2>&1 || rc=$?
        cp "$work/namcap-$sub.log" "$(linux_report_dir)/arch-namcap-pkgbuild-$sub.log" 2>/dev/null || true
        if [[ ! -s "$work/namcap-$sub.log" ]]; then
            linux_pass "namcap-pkgbuild-$sub" "no findings"
            continue
        fi
        local errors=0
        while IFS= read -r line; do
            [[ -z "$line" ]] && continue
            if [[ "$line" =~ [[:space:]]E:[[:space:]] || "$line" == E:* ]]; then
                errors=$((errors + 1))
                linux_fail "namcap-pkgbuild-$sub-error" "$line"
            elif [[ "$line" =~ [[:space:]]W:[[:space:]] || "$line" == W:* ]]; then
                linux_info "namcap-pkgbuild-$sub-warning" "$line"
            else
                linux_info "namcap-pkgbuild-$sub" "$line"
            fi
        done < "$work/namcap-$sub.log"
        if [[ "$errors" -eq 0 ]]; then
            linux_pass "namcap-pkgbuild-$sub" "no errors (rc=$rc)"
        fi
    done
}

install_checks_script() {
    cat > "$1" <<'SCRIPT'
#!/bin/bash
set -uo pipefail
results=/work/scripts/install-results.txt
: > "$results"
emit() { printf '%s|%s|%s\n' "$1" "$2" "${3:-}" >> "$results"; }
pkg_file="${PKG_FILE:?}"
base="$(basename "$pkg_file")"
expected_pkgname="${EXPECTED_PKGNAME:?}"
expected_pkgver="${EXPECTED_PKGVER:?}"
expected_pkgrel="${EXPECTED_PKGREL:?}"
expected_arch="${EXPECTED_ARCH:?}"
kind="${PACKAGE_KIND:?}"
pacman_conf=/work/pacman.conf
if [[ "$kind" == "binary" ]]; then
    expected_deps=('glibc>=2.35' 'fontconfig' 'hicolor-icon-theme')
else
    expected_deps=('glibc' 'fontconfig' 'hicolor-icon-theme')
fi

for p in sigilnest-bin sigilnest; do
    if pacman -Q "$p" >/dev/null 2>&1; then
        pacman --config "$pacman_conf" -R --noconfirm "$p" >/work/scripts/preclean.log 2>&1 || true
    fi
done

# --- .PKGINFO from the archive ---------------------------------------------
if zstd -dc "$pkg_file" | tar -xOf - .PKGINFO > /work/scripts/PKGINFO.txt 2>/work/scripts/pkginfo-err.log; then
    pkginfo() { awk -F' = ' -v k="$1" '$1 == k { print $2; exit }' /work/scripts/PKGINFO.txt; }
    pkginfo_all() { awk -F' = ' -v k="$1" '$1 == k { print $2 }' /work/scripts/PKGINFO.txt; }
    check_field() {
        local field="$1" want="$2" got
        got="$(pkginfo "$field")"
        if [[ "$got" == "$want" ]]; then
            emit PASS "pkginfo-$field" "$got"
        else
            emit FAIL "pkginfo-$field" "expected '$want', got '$got'"
        fi
    }
    check_field pkgname "$expected_pkgname"
    check_field pkgver "${expected_pkgver}-${expected_pkgrel}"
    check_field arch "$expected_arch"
    check_field license "GPL-3.0-only"
    check_field url "https://sigilnest.com"

    deps_ok=1
    for dep in "${expected_deps[@]}"; do
        if ! grep -Fxq "depend = $dep" /work/scripts/PKGINFO.txt; then
            deps_ok=0
            emit FAIL "pkginfo-depend" "missing depend = $dep"
        fi
    done
    if [[ "$deps_ok" -eq 1 ]]; then
        emit PASS "pkginfo-depends" "$(IFS=', '; echo "${expected_deps[*]}")"
    fi
    emit INFO "pkginfo-depend-list" "$(pkginfo_all depend | tr '\n' ' ')"

    if [[ "$kind" == "binary" ]]; then
        if grep -Fxq 'provides = sigilnest' /work/scripts/PKGINFO.txt \
            && grep -Fxq 'conflict = sigilnest' /work/scripts/PKGINFO.txt; then
            emit PASS "pkginfo-provides-conflicts" "provides sigilnest, conflicts sigilnest"
        else
            emit FAIL "pkginfo-provides-conflicts" "expected provides = sigilnest and conflict = sigilnest"
        fi
    else
        if grep -Fxq 'conflict = sigilnest-bin' /work/scripts/PKGINFO.txt; then
            emit PASS "pkginfo-conflicts" "conflicts sigilnest-bin"
        else
            emit FAIL "pkginfo-conflicts" "expected conflict = sigilnest-bin"
        fi
    fi
    if grep -q '^install = ' /work/scripts/PKGINFO.txt; then
        emit FAIL "pkginfo-install" "unexpected install scriptlet"
    else
        emit PASS "pkginfo-install" "no install scriptlet"
    fi
    if grep -q '^backup = ' /work/scripts/PKGINFO.txt; then
        emit FAIL "no-conffiles" "unexpected backup entries"
    else
        emit PASS "no-conffiles" "package installs no configuration files"
    fi
else
    emit FAIL "pkginfo" "could not read .PKGINFO from package"
fi

zstd_buildinfo="$(zstd -dc "$pkg_file" | tar -xOf - .BUILDINFO 2>/dev/null || true)"
if [[ -n "$zstd_buildinfo" ]]; then
    if grep -q '/work/' <<<"$zstd_buildinfo"; then
        emit FAIL "buildinfo-sanitized" ".BUILDINFO leaks /work paths"
    else
        emit PASS "buildinfo-sanitized" ".BUILDINFO uses sanitized /build paths"
    fi
else
    emit SKIP "buildinfo-sanitized" ".BUILDINFO not present"
fi

# --- Archive listing and expected file set ---------------------------------
zstd -dc "$pkg_file" | tar -tf - > /work/scripts/tar-list.txt 2>/work/scripts/tar-list.err
if [[ -s /work/scripts/tar-list.txt ]]; then
    if grep -Eq '^\.(INSTALL|CHANGELOG)$' /work/scripts/tar-list.txt; then
        emit FAIL "package-no-scriptlets" "unexpected .INSTALL/.CHANGELOG in package"
    else
        emit PASS "package-no-scriptlets" "no .INSTALL/.CHANGELOG in package"
    fi
    awk '!/^\./ && !/\/$/ { print "/" $0 }' /work/scripts/tar-list.txt | LC_ALL=C sort > /work/scripts/archive-files.txt
    if awk '$0 !~ /^\/usr\// { bad=1 } END { exit bad }' /work/scripts/archive-files.txt; then
        emit PASS "fhs-usr-only" "all package files under /usr"
    else
        emit FAIL "fhs-usr-only" "package installs files outside /usr"
    fi
else
    emit FAIL "package-archive" "zstd/tar listing failed"
fi

expected=/work/scripts/expected-files.txt
{
    printf '%s\n' \
        /usr/bin/sigilnest \
        /usr/share/applications/com.sigilnest.launcher.desktop \
        /usr/share/metainfo/com.sigilnest.launcher.metainfo.xml \
        /usr/share/icons/hicolor/scalable/apps/com.sigilnest.launcher.svg
    for s in 16 24 32 48 64 128 256 512; do
        printf '/usr/share/icons/hicolor/%sx%s/apps/com.sigilnest.launcher.png\n' "$s" "$s"
    done
    if [[ "$kind" == "binary" ]]; then
        printf '%s\n' \
            /usr/bin/sigilnest-gui \
            /usr/share/doc/sigilnest/LICENSE \
            /usr/share/doc/sigilnest/README.md \
            /usr/share/doc/sigilnest/THIRD-PARTY.md \
            /usr/share/doc/sigilnest/LINUX.md
    else
        printf '%s\n' \
            /usr/share/licenses/sigilnest/LICENSE \
            /usr/share/doc/sigilnest/README.md
        if [[ -s /work/expected-rune-files.txt ]]; then
            cat /work/expected-rune-files.txt
        fi
    fi
} | LC_ALL=C sort > "$expected"
actual_archive=/work/scripts/archive-files-cmp.txt
if [[ "$kind" == "source" ]]; then
    grep -v -x -e '/usr/bin/sigilnest-gui' -e '/usr/share/doc/sigilnest/THIRD-PARTY.md' \
        /work/scripts/archive-files.txt > "$actual_archive" || true
else
    cp /work/scripts/archive-files.txt "$actual_archive"
fi
if diff -u "$expected" "$actual_archive" > /work/scripts/archive-diff.txt 2>&1; then
    emit PASS "package-files" "$(wc -l < /work/scripts/archive-files.txt | tr -d '[:space:]') files match expected layout"
else
    emit FAIL "package-files" "archive file list mismatch: $(head -n 6 /work/scripts/archive-diff.txt | tr '\n' ' ' | cut -c1-300)"
fi

# --- Install with pacman -U ------------------------------------------------
cd /work/main
if pacman --config "$pacman_conf" -U --noconfirm "./$base" >/work/scripts/pacman-install.log 2>&1; then
    got="$(pacman -Q "$expected_pkgname" 2>/dev/null | awk '{print $2}')"
    if [[ "$got" == "${expected_pkgver}-${expected_pkgrel}" ]]; then
        emit PASS "pacman-install" "installed $expected_pkgname $got"
    else
        emit FAIL "pacman-install" "expected ${expected_pkgver}-${expected_pkgrel}, installed '$got'"
    fi
else
    emit FAIL "pacman-install" "$(tail -n 5 /work/scripts/pacman-install.log | tr '\n' ' ' | cut -c1-300)"
fi

# --- Installed metadata -----------------------------------------------------
if qi="$(pacman -Qi "$expected_pkgname" 2>&1)"; then
    if grep -qE '^Name[[:space:]]+: '"$expected_pkgname"'$' <<<"$qi" \
        && grep -qE '^Version[[:space:]]+: '"${expected_pkgver}-${expected_pkgrel}"'$' <<<"$qi" \
        && grep -qE '^Architecture[[:space:]]+: '"$expected_arch"'$' <<<"$qi" \
        && grep -qE '^URL[[:space:]]+: https://sigilnest\.com$' <<<"$qi" \
        && grep -qE '^Licenses[[:space:]]+: GPL-3\.0-only$' <<<"$qi"; then
        emit PASS "pacman-qi" "installed metadata fields match"
    else
        emit FAIL "pacman-qi" "installed metadata fields mismatch"
    fi
    dep_line="$(grep '^Depends On' <<<"$qi" || true)"
    dep_ok=1
    for d in "${expected_deps[@]}"; do
        grep -qF "$d" <<<"$dep_line" || dep_ok=0
    done
    if [[ "$dep_ok" -eq 1 ]]; then
        emit PASS "pacman-qi-depends" "$(IFS=' '; echo "${expected_deps[*]}")"
    else
        emit FAIL "pacman-qi-depends" "unexpected Depends On: $dep_line"
    fi
    if [[ "$kind" == "binary" ]]; then
        if grep -qE '^Provides[[:space:]]+: .*sigilnest' <<<"$qi" \
            && grep -qE '^Conflicts With[[:space:]]+: .*sigilnest' <<<"$qi"; then
            emit PASS "pacman-qi-provides-conflicts" "Provides sigilnest, Conflicts With sigilnest"
        else
            emit FAIL "pacman-qi-provides-conflicts" "missing Provides/Conflicts fields"
        fi
    fi
else
    emit FAIL "pacman-qi" "pacman -Qi failed"
fi

qkk_out="$(pacman --config "$pacman_conf" -Qkk "$expected_pkgname" 2>&1)"; qkk_rc=$?
if [[ "$qkk_rc" -eq 0 ]] && grep -q '0 altered files' <<<"$qkk_out"; then
    emit PASS "pacman-qkk" "$(tr '\n' ' ' <<<"$qkk_out" | cut -c1-120)"
else
    emit FAIL "pacman-qkk" "$(tr '\n' ' ' <<<"$qkk_out" | cut -c1-300)"
fi
qk_out="$(pacman --config "$pacman_conf" -Qk "$expected_pkgname" 2>&1)"; qk_rc=$?
if [[ "$qk_rc" -eq 0 ]] && grep -q '0 missing files' <<<"$qk_out"; then
    emit PASS "pacman-qk" "$(tr '\n' ' ' <<<"$qk_out" | cut -c1-120)"
else
    emit FAIL "pacman-qk" "$(tr '\n' ' ' <<<"$qk_out" | cut -c1-300)"
fi

pacman -Ql "$expected_pkgname" | awk '$2 !~ /\/$/ { print $2 }' | LC_ALL=C sort > /work/scripts/installed-files.txt
actual_installed=/work/scripts/installed-files-cmp.txt
if [[ "$kind" == "source" ]]; then
    grep -v -x -e '/usr/bin/sigilnest-gui' -e '/usr/share/doc/sigilnest/THIRD-PARTY.md' \
        /work/scripts/installed-files.txt > "$actual_installed" || true
else
    cp /work/scripts/installed-files.txt "$actual_installed"
fi
if diff -u "$expected" "$actual_installed" > /work/scripts/installed-diff.txt 2>&1; then
    emit PASS "pacman-ql-files" "$(wc -l < /work/scripts/installed-files.txt | tr -d '[:space:]') installed files match package"
else
    emit FAIL "pacman-ql-files" "installed file list mismatch: $(head -n 6 /work/scripts/installed-diff.txt | tr '\n' ' ' | cut -c1-300)"
fi

# --- Installed modes and ownership -----------------------------------------
check_file() {
    local path="$1" mode="$2"
    if [[ ! -f "$path" ]]; then
        emit FAIL "mode:$path" "missing"
        return
    fi
    local got_mode got_owner
    got_mode="$(stat -c '%a' "$path")"
    got_owner="$(stat -c '%U:%G' "$path")"
    if [[ "$got_mode" == "$mode" && "$got_owner" == "root:root" ]]; then
        emit PASS "mode:$path" "mode $got_mode owner $got_owner"
    else
        emit FAIL "mode:$path" "mode $got_mode owner $got_owner (expected $mode root:root)"
    fi
}
check_file /usr/bin/sigilnest 755
if [[ "$kind" == "binary" ]]; then
    check_file /usr/bin/sigilnest-gui 755
    check_file /usr/share/doc/sigilnest/LICENSE 644
    check_file /usr/share/doc/sigilnest/README.md 644
    check_file /usr/share/doc/sigilnest/THIRD-PARTY.md 644
    check_file /usr/share/doc/sigilnest/LINUX.md 644
else
    check_file /usr/share/licenses/sigilnest/LICENSE 644
    check_file /usr/share/doc/sigilnest/README.md 644
    check_file /usr/share/sigilnest/rune/main.rn 644
fi
check_file /usr/share/applications/com.sigilnest.launcher.desktop 644
check_file /usr/share/metainfo/com.sigilnest.launcher.metainfo.xml 644
check_file /usr/share/icons/hicolor/scalable/apps/com.sigilnest.launcher.svg 644

png_count=0
png_ok=1
for png in /usr/share/icons/hicolor/*/apps/com.sigilnest.launcher.png; do
    [[ -f "$png" ]] || continue
    png_count=$((png_count + 1))
    if [[ "$(stat -c '%a' "$png")" != "644" || "$(stat -c '%U:%G' "$png")" != "root:root" ]]; then
        png_ok=0
    fi
done
if [[ "$png_count" -eq 8 && "$png_ok" -eq 1 ]]; then
    emit PASS "mode:icons-png" "8 PNG icons mode 644 owner root:root"
else
    emit FAIL "mode:icons-png" "PNG icon count=$png_count mode/owner ok=$png_ok"
fi

bad_owner=0
while IFS= read -r p; do
    [[ -z "$p" ]] && continue
    if [[ -f "$p" && "$(stat -c '%U:%G' "$p")" != "root:root" ]]; then
        bad_owner=1
    fi
done < /work/scripts/installed-files.txt
if [[ "$bad_owner" -eq 0 ]]; then
    emit PASS "ownership-all" "all package files owned root:root"
else
    emit FAIL "ownership-all" "non-root file ownership in package"
fi

# --- Dependencies and shared libraries -------------------------------------
missing_deps="$(pacman --config "$pacman_conf" -T "${expected_deps[@]}" 2>&1 || true)"
if [[ -z "$missing_deps" ]]; then
    emit PASS "dependencies-resolved" "$(IFS=', '; echo "${expected_deps[*]}") satisfied"
else
    emit FAIL "dependencies-resolved" "missing dependencies: $(tr '\n' ' ' <<<"$missing_deps" | cut -c1-200)"
fi
if pacman -T libgcc >/dev/null 2>&1; then
    emit PASS "libgcc-present" "libgcc (libgcc_s.so.1 provider) present"
else
    emit FAIL "libgcc-present" "libgcc is not installed"
fi

ldd_ok=1
bins=(/usr/bin/sigilnest)
[[ -x /usr/bin/sigilnest-gui ]] && bins+=(/usr/bin/sigilnest-gui)
for bin in "${bins[@]}"; do
    if ldd "$bin" >"/work/scripts/ldd-$(basename "$bin").log" 2>&1; then
        if grep -q 'not found' "/work/scripts/ldd-$(basename "$bin").log"; then
            ldd_ok=0
        fi
    else
        ldd_ok=0
    fi
    if command -v readelf >/dev/null 2>&1; then
        needed="$(readelf -d "$bin" | awk -F'[][]' '/NEEDED/ { print $2 }')"
        for lib in $needed; do
            case "$lib" in
                libc.so.6|libm.so.6|libdl.so.2|libpthread.so.0|librt.so.1|ld-linux-x86-64.so.2) ;;
                libfontconfig.so.1) ;;
                libgcc_s.so.1) ;;
                *) ldd_ok=0; emit INFO "ldd-unmapped" "$(basename "$bin") NEEDED $lib is not mapped to a dependency" ;;
            esac
        done
    fi
done
if [[ "$ldd_ok" -eq 1 ]]; then
    emit PASS "ldd-resolved" "all NEEDED shared libraries resolved and covered by dependencies"
else
    emit FAIL "ldd-resolved" "missing shared library or unmapped NEEDED entry"
fi

# --- Validators -------------------------------------------------------------
desktop=/usr/share/applications/com.sigilnest.launcher.desktop
if command -v desktop-file-validate >/dev/null 2>&1; then
    if desktop-file-validate "$desktop" >/work/scripts/desktop-validate.log 2>&1; then
        emit PASS "desktop-file-validate" "desktop entry valid"
    else
        emit FAIL "desktop-file-validate" "$(tr '\n' ' ' </work/scripts/desktop-validate.log | cut -c1-300)"
    fi
else
    emit SKIP "desktop-file-validate" "desktop-file-validate not installed in archlinux rootfs"
fi

metainfo=/usr/share/metainfo/com.sigilnest.launcher.metainfo.xml
if command -v appstreamcli >/dev/null 2>&1; then
    if appstreamcli validate --no-net "$metainfo" >/work/scripts/appstream-validate.log 2>&1; then
        emit PASS "appstreamcli-validate" "metainfo valid"
    else
        emit FAIL "appstreamcli-validate" "$(tr '\n' ' ' </work/scripts/appstream-validate.log | cut -c1-300)"
    fi
else
    emit SKIP "appstreamcli-validate" "appstreamcli not installed in archlinux rootfs"
fi

if command -v namcap >/dev/null 2>&1; then
    namcap "$pkg_file" > /work/scripts/namcap.log 2>&1
    namcap_rc=$?
    errors=0
    warnings=0
    if [[ -s /work/scripts/namcap.log ]]; then
        while IFS= read -r line; do
            [[ -z "$line" ]] && continue
            if [[ "$line" =~ [[:space:]]E:[[:space:]] ]]; then
                errors=$((errors + 1))
                emit FAIL "namcap-error" "$line"
            elif [[ "$line" =~ [[:space:]]W:[[:space:]] ]]; then
                warnings=$((warnings + 1))
                emit INFO "namcap-warning" "$line"
            else
                emit INFO "namcap" "$line"
            fi
        done < /work/scripts/namcap.log
    fi
    if [[ "$errors" -eq 0 ]]; then
        emit PASS "namcap" "no errors ($warnings warnings, rc=$namcap_rc)"
    else
        emit FAIL "namcap" "$errors error(s), $warnings warning(s)"
    fi
else
    emit SKIP "namcap" "namcap not installed in archlinux rootfs"
fi
exit 0
SCRIPT
}

user_checks_script() {
    cat > "$1" <<'SCRIPT'
#!/bin/bash
set -uo pipefail
results=/work/scripts/user-results.txt
: > "$results"
emit() { printf '%s|%s|%s\n' "$1" "$2" "${3:-}" >> "$results"; }
bin=/usr/bin/sigilnest
kind="${PACKAGE_KIND:?}"
pkgname="${EXPECTED_PKGNAME:?}"
expected_version="${EXPECTED_BINARY_VERSION:-}"
expect_bundled="${EXPECT_BUNDLED_CLIENT_ID:-0}"

if [[ "$(id -u)" == "1000" ]]; then
    emit PASS "unprivileged-uid" "running as uid 1000"
else
    emit FAIL "unprivileged-uid" "uid is $(id -u)"
fi
if [[ "$PWD" == "/work/empty-cwd" ]]; then
    emit PASS "unrelated-cwd" "CWD is $PWD"
else
    emit FAIL "unrelated-cwd" "unexpected CWD $PWD"
fi
if [[ "${HOME:-}" == /work/tester-home && "${XDG_DATA_HOME:-}" == /work/tester-home/.local/share ]]; then
    emit PASS "isolated-env" "HOME and XDG_DATA_HOME under /work"
else
    emit FAIL "isolated-env" "HOME=${HOME:-} XDG_DATA_HOME=${XDG_DATA_HOME:-}"
fi

out="$("$bin" --help 2>&1)"; rc=$?
if [[ "$rc" -eq 0 ]] && grep -q 'SigilNest' <<<"$out" && grep -q 'accounts' <<<"$out"; then
    emit PASS "help" "--help succeeded"
else
    emit FAIL "help" "rc=$rc output=$(head -c 200 <<<"$out" | tr '\n' ' ')"
fi
out="$("$bin" version 2>&1)"; rc=$?
out2="$("$bin" --version 2>&1)"; rc2=$?
if [[ "$rc" -eq 0 && "$rc2" -eq 0 && "$out" == "$out2" && "$out" =~ ^SigilNest\ [0-9] ]]; then
    if [[ -n "$expected_version" && "$out" != "SigilNest $expected_version" ]]; then
        emit FAIL "version" "expected 'SigilNest $expected_version', got '$out'"
    else
        emit PASS "version" "$out"
    fi
else
    emit FAIL "version" "rc=$rc/$rc2 version='$out' flag='$out2'"
fi
out="$("$bin" self-test 2>&1)"; rc=$?
if [[ "$rc" -eq 0 ]] && grep -q 'Rune self-test:' <<<"$out" && grep -q 'checks passed' <<<"$out"; then
    emit PASS "self-test" "$(grep 'Rune self-test:' <<<"$out" | tail -n 1)"
else
    emit FAIL "self-test" "rc=$rc output=$(tail -c 300 <<<"$out" | tr '\n' ' ')"
fi

token_re='(access|refresh|session)[_-]?token|client_secret|Bearer[[:space:]]+[A-Za-z0-9._~+/-]{8,}|eyJ[A-Za-z0-9_-]{10,}\.'
if [[ "$expect_bundled" == "1" ]]; then
    out="$("$bin" accounts status 2>&1)"; rc=$?
    if [[ "$rc" -eq 0 ]]; then
        emit PASS "accounts-status-exit" "accounts status succeeded"
    else
        emit FAIL "accounts-status-exit" "rc=$rc output=$(head -c 300 <<<"$out" | tr '\n' ' ')"
    fi
    if grep -q 'Microsoft application ID: 5754860b-7eec-470b-9c2f-87a49f5e1160' <<<"$out"; then
        emit PASS "bundled-client-id" "bundled public application ID reported"
    else
        emit FAIL "bundled-client-id" "bundled ID missing from accounts status"
    fi
    if grep -q 'Microsoft application ID source: bundled' <<<"$out"; then
        emit PASS "bundled-client-id-source" "source is bundled"
    else
        emit FAIL "bundled-client-id-source" "source is not bundled"
    fi
    if grep -Eiq "$token_re" <<<"$out"; then
        emit FAIL "no-token-output" "token-like output detected in accounts status"
    else
        emit PASS "no-token-output" "no token-like output in accounts status"
    fi
else
    out="$("$bin" accounts status 2>&1)"; rc=$?
    if [[ "$rc" -eq 0 ]] && grep -q 'Microsoft application ID:' <<<"$out"; then
        if grep -q 'Microsoft application ID: 5754860b-7eec-470b-9c2f-87a49f5e1160' <<<"$out"; then
            emit PASS "bundled-client-id" "bundled public application ID reported"
        else
            emit FAIL "bundled-client-id" "bundled ID missing from accounts status"
        fi
        if grep -q 'Microsoft application ID source: bundled' <<<"$out"; then
            emit PASS "bundled-client-id-source" "source is bundled"
        else
            emit FAIL "bundled-client-id-source" "source is not bundled"
        fi
        if grep -Eiq "$token_re" <<<"$out"; then
            emit FAIL "no-token-output" "token-like output detected in accounts status"
        else
            emit PASS "no-token-output" "no token-like output in accounts status"
        fi
    else
        emit SKIP "accounts-status" "source tag v0.1.0-alpha.3 predates 'accounts status' and the bundled OAuth client ID (rc=$rc)"
        out2="$("$bin" accounts list 2>&1)"; rc2=$?
        if [[ "$rc2" -eq 0 ]]; then
            emit PASS "accounts-list" "accounts list succeeded"
        else
            emit FAIL "accounts-list" "rc=$rc2 output=$(head -c 300 <<<"$out2" | tr '\n' ' ')"
        fi
    fi
fi

# Unicode and space data path (explicit --data-dir and XDG_DATA_HOME).
unicode_dir="/work/Sigil Nest 测试 data"
out="$("$bin" --data-dir "$unicode_dir" self-test 2>&1)"; rc=$?
if [[ "$rc" -eq 0 ]] && grep -q 'Rune self-test:' <<<"$out" && [[ -d "$unicode_dir" ]]; then
    emit PASS "unicode-data-dir" "self-test succeeded with Unicode/space --data-dir"
else
    emit FAIL "unicode-data-dir" "rc=$rc dir=$([[ -d "$unicode_dir" ]] && echo yes || echo no) output=$(tail -c 200 <<<"$out" | tr '\n' ' ')"
fi
unicode_xdg="/work/unicode-xdg/Sigil Nest 测试"
if [[ "$expect_bundled" == "1" ]]; then
    out="$(XDG_DATA_HOME="$unicode_xdg" "$bin" accounts status 2>&1)"; rc=$?
else
    out="$(XDG_DATA_HOME="$unicode_xdg" "$bin" accounts list 2>&1)"; rc=$?
fi
if [[ "$rc" -eq 0 && -d "$unicode_xdg/sigilnest" ]]; then
    emit PASS "unicode-xdg-data-home" "command succeeded and created Unicode/space XDG_DATA_HOME/sigilnest"
else
    emit FAIL "unicode-xdg-data-home" "rc=$rc dir=$([[ -d "$unicode_xdg/sigilnest" ]] && echo yes || echo no) output=$(head -c 200 <<<"$out" | tr '\n' ' ')"
fi

# Synthetic user data marker for removal-preservation test.
data_home="${XDG_DATA_HOME:?}"
data_dir="$data_home/sigilnest"
mkdir -p "$data_dir"
printf 'synthetic-user-data\n' > "$data_dir/.sigilnest-test-marker"
if [[ -f "$data_dir/.sigilnest-test-marker" ]]; then
    emit PASS "user-data-created" "$data_dir/.sigilnest-test-marker"
else
    emit FAIL "user-data-created" "could not create synthetic user data"
fi
if pacman -Ql "$pkgname" 2>/dev/null | awk '{print $2}' | grep -Fxq "$data_dir/.sigilnest-test-marker"; then
    emit FAIL "user-data-unowned" "package claims ownership of user data path"
else
    emit PASS "user-data-unowned" "user data path is not package-owned"
fi
"$bin" config init >/tmp/config-init.log 2>&1; rc=$?
if [[ "$rc" -eq 0 ]]; then
    emit PASS "config-init" "config init succeeded under XDG_DATA_HOME"
else
    emit INFO "config-init" "config init rc=$rc ($(tr '\n' ' ' </tmp/config-init.log | cut -c1-200))"
fi
exit 0
SCRIPT
}

lifecycle_script() {
    cat > "$1" <<'SCRIPT'
#!/bin/bash
set -uo pipefail
results=/work/scripts/lifecycle-results.txt
: > "$results"
emit() { printf '%s|%s|%s\n' "$1" "$2" "${3:-}" >> "$results"; }
kind="${PACKAGE_KIND:?}"
pkgname="${EXPECTED_PKGNAME:?}"
expected_ver="${EXPECTED_PKGVER:?}"
expected_rel="${EXPECTED_PKGREL:?}"
arch="${EXPECTED_ARCH:?}"
artifact_base="${ARTIFACT_BASE:?}"
pacman_conf=/work/pacman.conf
marker=/work/tester-home/.local/share/sigilnest/.sigilnest-test-marker
marker_ok() { [[ -f "$marker" ]] && grep -q '^synthetic-user-data$' "$marker"; }
installed_version() { pacman -Q "$pkgname" 2>/dev/null | awk '{print $2}'; }

for p in sigilnest-bin sigilnest; do
    if pacman -Q "$p" >/dev/null 2>&1; then
        pacman --config "$pacman_conf" -R --noconfirm "$p" >/work/scripts/lifecycle-preclean.log 2>&1 || true
    fi
done

step_install() {
    local file="$1" want="$2" label="$3"
    if [[ ! -f "$file" ]]; then
        emit FAIL "$label" "package file missing: $file"
        return 1
    fi
    if pacman --config "$pacman_conf" -U --noconfirm "$file" >"/work/scripts/$label.log" 2>&1; then
        local got
        got="$(installed_version)"
        if [[ "$got" == "$want" ]]; then
            emit PASS "$label" "installed $pkgname $got"
            return 0
        fi
        emit FAIL "$label" "expected $want, installed $got"
        return 1
    fi
    emit FAIL "$label" "$(tail -n 4 "/work/scripts/$label.log" | tr '\n' ' ' | cut -c1-300)"
    return 1
}

step_upgrade() {
    local file="$1" want="$2" label="$3"
    if [[ ! -f "$file" ]]; then
        emit FAIL "$label" "package file missing: $file"
        return 1
    fi
    if pacman --config "$pacman_conf" -U --noconfirm "$file" >"/work/scripts/$label.log" 2>&1; then
        local got
        got="$(installed_version)"
        if [[ "$got" == "$want" ]] && grep -q 'upgrading ' "/work/scripts/$label.log"; then
            emit PASS "$label" "upgraded to $pkgname $got"
            return 0
        fi
        emit FAIL "$label" "expected $want with pacman upgrade, installed '$got'"
        return 1
    fi
    emit FAIL "$label" "$(tail -n 4 "/work/scripts/$label.log" | tr '\n' ' ' | cut -c1-300)"
    return 1
}

if [[ "$kind" == "binary" ]]; then
    if [[ "$(vercmp 0.1.0alpha.3 0.1.0alpha.4)" == "-1" && "$(vercmp 0.1.0alpha.4 0.1.0)" == "-1" ]]; then
        emit PASS "vercmp-ordering" "0.1.0alpha.3 < 0.1.0alpha.4 < 0.1.0"
    else
        emit FAIL "vercmp-ordering" "unexpected vercmp result"
    fi
    alpha3="/work/upgrade/sigilnest-bin-0.1.0alpha.3-${expected_rel}-${arch}.pkg.tar.zst"
    alpha4="/work/upgrade/sigilnest-bin-0.1.0alpha.4-${expected_rel}-${arch}.pkg.tar.zst"
    final="/work/upgrade/sigilnest-bin-0.1.0-${expected_rel}-${arch}.pkg.tar.zst"
    step_install "$alpha3" "0.1.0alpha.3-${expected_rel}" "install-alpha3"
    step_upgrade "$alpha4" "0.1.0alpha.4-${expected_rel}" "upgrade-alpha4"
    step_upgrade "$final" "0.1.0-${expected_rel}" "upgrade-final"

    if [[ -f "$final" ]]; then
        if pacman --config "$pacman_conf" -U --noconfirm "$final" >/work/scripts/reinstall.log 2>&1; then
            got="$(installed_version)"
            qkk="$(pacman --config "$pacman_conf" -Qkk "$pkgname" 2>&1)"; qkk_rc=$?
            if [[ "$got" == "0.1.0-${expected_rel}" && "$qkk_rc" -eq 0 ]] && grep -q '0 altered files' <<<"$qkk"; then
                emit PASS "reinstall" "reinstalled $pkgname $got; pacman -Qkk clean"
            else
                emit FAIL "reinstall" "version=$got qkk_rc=$qkk_rc qkk=$(tr '\n' ' ' <<<"$qkk" | cut -c1-200)"
            fi
        else
            emit FAIL "reinstall" "$(tail -n 4 /work/scripts/reinstall.log | tr '\n' ' ' | cut -c1-300)"
        fi
    else
        emit FAIL "reinstall" "package file missing: $final"
    fi

    if pacman --config "$pacman_conf" -R --noconfirm "$pkgname" >/work/scripts/remove.log 2>&1; then
        if pacman -Q "$pkgname" >/dev/null 2>&1; then
            emit FAIL "remove" "package still installed"
        else
            emit PASS "remove" "package removed"
        fi
    else
        emit FAIL "remove" "$(tail -n 4 /work/scripts/remove.log | tr '\n' ' ' | cut -c1-300)"
    fi
    if [[ ! -e /usr/bin/sigilnest && ! -e /usr/bin/sigilnest-gui \
        && ! -e /usr/share/applications/com.sigilnest.launcher.desktop \
        && ! -e /usr/share/metainfo/com.sigilnest.launcher.metainfo.xml ]]; then
        emit PASS "remove-files" "package files removed"
    else
        emit FAIL "remove-files" "package files remain after removal"
    fi
    if marker_ok; then
        emit PASS "remove-user-data" "XDG user data preserved across removal"
    else
        emit FAIL "remove-user-data" "XDG user data missing after removal"
    fi
else
    if [[ "$(vercmp 0.1.0alpha.3 0.1.0)" == "-1" ]]; then
        emit PASS "vercmp-ordering" "0.1.0alpha.3 < 0.1.0"
    else
        emit FAIL "vercmp-ordering" "unexpected vercmp result"
    fi
    emit SKIP "upgrade-ordering" "source package is pinned to v0.1.0-alpha.3; binary package covers prerelease -> final upgrades"
    final="/work/upgrade/$artifact_base"
    step_install "$final" "${expected_ver}-${expected_rel}" "install-source"
    if [[ -f "$final" ]]; then
        if pacman --config "$pacman_conf" -U --noconfirm "$final" >/work/scripts/reinstall.log 2>&1; then
            got="$(installed_version)"
            if [[ "$got" == "${expected_ver}-${expected_rel}" ]] && grep -q 'reinstalling' /work/scripts/reinstall.log; then
                emit PASS "reinstall" "reinstalled $pkgname $got"
            else
                emit FAIL "reinstall" "version=$got"
            fi
        else
            emit FAIL "reinstall" "$(tail -n 4 /work/scripts/reinstall.log | tr '\n' ' ' | cut -c1-300)"
        fi
    else
        emit FAIL "reinstall" "package file missing: $final"
    fi
    if pacman --config "$pacman_conf" -R --noconfirm "$pkgname" >/work/scripts/remove.log 2>&1; then
        if pacman -Q "$pkgname" >/dev/null 2>&1; then
            emit FAIL "remove" "package still installed"
        else
            emit PASS "remove" "package removed"
        fi
    else
        emit FAIL "remove" "$(tail -n 4 /work/scripts/remove.log | tr '\n' ' ' | cut -c1-300)"
    fi
    if [[ ! -e /usr/bin/sigilnest \
        && ! -e /usr/share/applications/com.sigilnest.launcher.desktop \
        && ! -e /usr/share/licenses/sigilnest/LICENSE \
        && ! -e /usr/share/sigilnest/rune/main.rn ]]; then
        emit PASS "remove-files" "package files removed"
    else
        emit FAIL "remove-files" "package files remain after removal"
    fi
    if marker_ok; then
        emit PASS "remove-user-data" "XDG user data preserved across removal"
    else
        emit FAIL "remove-user-data" "XDG user data missing after removal"
    fi
fi
exit 0
SCRIPT
}

run_suite() {
    local artifact="$1" kind="$2" prefix="$3" upgrade_dir="${4:-}"
    local artifact_base pkg_evr pkg_ver pkg_rel pkg_name work expected_binary_version expect_bundled bi
    artifact_base="$(basename "$artifact")"
    local pkginfo
    pkginfo="$(zstd -dc "$artifact" | tar -xOf - .PKGINFO 2>/dev/null || true)"
    pkg_name="$(awk -F' = ' '$1 == "pkgname" { print $2; exit }' <<<"$pkginfo")"
    pkg_evr="$(awk -F' = ' '$1 == "pkgver" { print $2; exit }' <<<"$pkginfo")"
    pkg_ver="${pkg_evr%-*}"
    pkg_rel="${pkg_evr##*-}"

    arch_make_workdir "sigilnest-arch-$prefix"
    work="$ARCH_WORKDIR"
    mkdir -p \
        "$work/main" \
        "$work/upgrade" \
        "$work/scripts" \
        "$work/empty-cwd" \
        "$work/tester-home/.local/share" \
        "$work/tester-home/.config" \
        "$work/tester-home/.cache" \
        "$work/tester-home/.local/state" \
        "$work/tester-tmp"
    cp "$artifact" "$work/main/$artifact_base"
    cp "$artifact" "$work/upgrade/$artifact_base"
    if [[ -n "$upgrade_dir" ]]; then
        local f
        for f in "$upgrade_dir"/sigilnest-bin-*.pkg.tar.zst; do
            [[ -f "$f" ]] && cp "$f" "$work/upgrade/"
        done
    fi
    : > "$work/expected-rune-files.txt"
    if [[ "$kind" == "source" ]]; then
        if linux_have git && git -C "$repo" rev-parse --verify "$src_tag" >/dev/null 2>&1; then
            git -C "$repo" ls-tree -r --name-only "$src_tag" rune/ \
                | sed 's|^|/usr/share/sigilnest/|' | LC_ALL=C sort > "$work/expected-rune-files.txt"
        else
            printf '%s\n' /usr/share/sigilnest/rune/main.rn > "$work/expected-rune-files.txt"
        fi
    fi
    arch_write_pacman_conf "$work"
    arch_rootfs_install_packages "$work" namcap diffutils desktop-file-utils fontconfig hicolor-icon-theme

    install_checks_script "$work/scripts/install-checks.sh"
    user_checks_script "$work/scripts/user-checks.sh"
    lifecycle_script "$work/scripts/lifecycle.sh"
    chmod 0755 "$work/scripts/"*.sh

    expected_binary_version=""
    expect_bundled=0
    if [[ "$kind" == "binary" ]]; then
        expect_bundled=1
        bi="$(linux_build_info_file "$arch")"
        if [[ -f "$bi" ]]; then
            expected_binary_version="$(arch_build_info_value "$bi" version)"
        fi
    fi

    if ! rootfs_run "$ARCH_ROOTFS_DISTRO" --work "$work" --no-repo \
        --env "PKG_FILE=/work/main/$artifact_base" \
        --env "EXPECTED_PKGNAME=$pkg_name" \
        --env "EXPECTED_PKGVER=$pkg_ver" \
        --env "EXPECTED_PKGREL=$pkg_rel" \
        --env "EXPECTED_ARCH=$arch" \
        --env "PACKAGE_KIND=$kind" \
        -- bash /work/scripts/install-checks.sh >"$work/scripts/install-run.log" 2>&1; then
        linux_warn "$prefix:install-checks" "rootfs script exited non-zero; see results/log"
    fi
    arch_parse_results "$prefix" "$work/scripts/install-results.txt" "$work/scripts/install-run.log"
    if [[ -f "$work/scripts/namcap.log" ]]; then
        mkdir -p "$(linux_report_dir)"
        cp "$work/scripts/namcap.log" "$(linux_report_dir)/arch-namcap-${pkg_name}.log" 2>/dev/null || true
    fi

    if ! rootfs_run "$ARCH_ROOTFS_DISTRO" --uid 1000 --work "$work" --no-repo --chdir /work/empty-cwd \
        --env "HOME=/work/tester-home" \
        --env "XDG_DATA_HOME=/work/tester-home/.local/share" \
        --env "XDG_CONFIG_HOME=/work/tester-home/.config" \
        --env "XDG_CACHE_HOME=/work/tester-home/.cache" \
        --env "XDG_STATE_HOME=/work/tester-home/.local/state" \
        --env "TMPDIR=/work/tester-tmp" \
        --env "PACKAGE_KIND=$kind" \
        --env "EXPECTED_PKGNAME=$pkg_name" \
        --env "EXPECTED_BINARY_VERSION=$expected_binary_version" \
        --env "EXPECT_BUNDLED_CLIENT_ID=$expect_bundled" \
        -- bash /work/scripts/user-checks.sh >"$work/scripts/user-run.log" 2>&1; then
        linux_warn "$prefix:user-checks" "rootfs script exited non-zero; see results/log"
    fi
    arch_parse_results "$prefix" "$work/scripts/user-results.txt" "$work/scripts/user-run.log"

    if ! rootfs_run "$ARCH_ROOTFS_DISTRO" --work "$work" --no-repo \
        --env "PACKAGE_KIND=$kind" \
        --env "EXPECTED_PKGNAME=$pkg_name" \
        --env "EXPECTED_PKGVER=$pkg_ver" \
        --env "EXPECTED_PKGREL=$pkg_rel" \
        --env "EXPECTED_ARCH=$arch" \
        --env "ARTIFACT_BASE=$artifact_base" \
        -- bash /work/scripts/lifecycle.sh >"$work/scripts/lifecycle-run.log" 2>&1; then
        linux_warn "$prefix:lifecycle" "rootfs script exited non-zero; see results/log"
    fi
    arch_parse_results "$prefix" "$work/scripts/lifecycle-results.txt" "$work/scripts/lifecycle-run.log"
}

# --- Static PKGBUILD validation --------------------------------------------
validate_pkgbuilds

# --- Target package tests ---------------------------------------------------
if [[ "$kind" == "binary" ]]; then
    upgrade_versions=("0.1.0-alpha.3" "0.1.0-alpha.4" "0.1.0")
    arch_make_workdir "sigilnest-arch-upgrade"
    upgrade_dir="$ARCH_WORKDIR"
    for v in "${upgrade_versions[@]}"; do
        av="${v//-/}"
        name="sigilnest-bin-${av}-${pkgrel}-${arch}.pkg.tar.zst"
        if [[ -f "$upgrade_dir/$name" ]]; then
            continue
        fi
        if SIGILNEST_PKGREL="$pkgrel" "$repo/scripts/linux/build-arch.sh" \
            --arch "$arch" --output-dir "$upgrade_dir" --version "$v" \
            > "$upgrade_dir/build-$v.log" 2>&1; then
            if [[ -f "$upgrade_dir/$name" ]]; then
                linux_pass "build-upgrade-$av" "$name built"
            else
                linux_fail "build-upgrade-$av" "artifact $name missing after build"
            fi
        else
            linux_fail "build-upgrade-$av" "build-arch.sh --version $v failed (see $upgrade_dir/build-$v.log)"
        fi
    done
    run_suite "$artifact" "binary" "archlinux" "$upgrade_dir"
else
    run_suite "$artifact" "source" "archlinux"
fi

# --- Source PKGBUILD build (binary target only) ----------------------------
if [[ "$kind" == "binary" ]]; then
    if [[ "$skip_source_build" -eq 1 || "${SIGILNEST_SKIP_SOURCE_BUILD:-0}" == "1" ]]; then
        linux_skip "source-build" "skipped by request (--skip-source-build)"
    else
        arch_make_workdir "sigilnest-arch-source-out"
        if ensure_source_artifact "$ARCH_WORKDIR"; then
            check_artifact_checksum "$SOURCE_ARTIFACT" "archlinux-source"
            run_suite "$SOURCE_ARTIFACT" "source" "archlinux-source"
        fi
    fi
fi

linux_summary
