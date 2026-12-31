#!/usr/bin/env bash
# Root-side package lifecycle checks for deb/rpm/arch, run inside a disposable
# rootfs harness (fake root) by scripts/linux/test-lifecycle.sh.
#
# Verifies package metadata, clean install, file modes/ownership, runtime
# dependencies, corrupted-file detection/repair, missing-resource recovery,
# prerelease -> final upgrade ordering, reinstall, removal, purge (where the
# package manager has one), and SHA-256 preservation of synthetic XDG user data.
#
# Inputs (environment):
#   FORMAT               deb | rpm | arch
#   PKG_FILE             Absolute path to the final package artifact in rootfs
#   RESULTS_FILE         Output STATUS|name|detail file
#   EXPECTED_VERSION     Binary version (e.g. 0.1.0)
#   EXPECTED_PKG_VERSION Package version (deb 0.1.0, rpm 0.1.0, arch 0.1.0)
#   EXPECTED_RELEASE     Package release (rpm/arch pkgrel, e.g. 1)
#   EXPECTED_ARCH        Canonical arch (x86_64/aarch64)
#   UPGRADE_FILES        Space-separated basenames in /work/upgrade (alpha3 alpha4)
#   UPGRADE_VERSIONS     Space-separated package versions matching UPGRADE_FILES
#   USER_DATA_DIR        Synthetic XDG user data dir (default /work/tester-home/.local/share/sigilnest)
#   PACMAN_CONF          Path to pacman.conf (arch only, default /work/pacman.conf)
set -uo pipefail

: "${FORMAT:?FORMAT is required}"
: "${PKG_FILE:?PKG_FILE is required}"
: "${RESULTS_FILE:?RESULTS_FILE is required}"
EXPECTED_VERSION="${EXPECTED_VERSION:-}"
EXPECTED_PKG_VERSION="${EXPECTED_PKG_VERSION:-}"
EXPECTED_RELEASE="${EXPECTED_RELEASE:-}"
EXPECTED_ARCH="${EXPECTED_ARCH:-x86_64}"
UPGRADE_FILES="${UPGRADE_FILES:-}"
UPGRADE_VERSIONS="${UPGRADE_VERSIONS:-}"
USER_DATA_DIR="${USER_DATA_DIR:-/work/tester-home/.local/share/sigilnest}"
PACMAN_CONF="${PACMAN_CONF:-/work/pacman.conf}"

: > "$RESULTS_FILE"
export DEBIAN_FRONTEND=noninteractive
emit() {
    printf '%s|%s|%s\n' "$1" "$2" "${3:-}" >> "$RESULTS_FILE"
}

log() {
    printf '%s\n' "$*"
}

snapshot_tree() {
    local dir="$1" out="$2"
    : > "$out"
    if [[ -d "$dir" ]]; then
        (
            cd "$dir" || exit 1
            find . -type f -print0 | LC_ALL=C sort -z | while IFS= read -r -d '' f; do
                printf '%s %s\n' "$(sha256sum "$f" | awk '{print $1}')" "$f"
            done
        ) > "$out"
    fi
}

assert_user_data() {
    local label="$1" before="$2" after="$3"
    snapshot_tree "$USER_DATA_DIR" "$after"
    if cmp -s "$before" "$after"; then
        emit PASS "$label" "synthetic XDG user data SHA-256 manifest unchanged"
    else
        local diff_list
        diff_list="$(diff -u "$before" "$after" 2>/dev/null | grep -E '^[-+][0-9a-f]' | head -n 3 | tr '\n' ' ' || true)"
        emit FAIL "$label" "synthetic user data changed: $diff_list"
    fi
}

check_file() {
    local path="$1" mode="$2" label="${3:-mode:$1}"
    if [[ ! -f "$path" ]]; then
        emit FAIL "$label" "missing: $path"
        return 0
    fi
    local got_mode got_owner
    got_mode="$(stat -c '%a' "$path")"
    got_owner="$(stat -c '%U:%G' "$path")"
    if [[ "$got_mode" == "$mode" && "$got_owner" == "root:root" ]]; then
        emit PASS "$label" "mode $got_mode owner $got_owner"
    else
        emit FAIL "$label" "mode $got_mode owner $got_owner (expected $mode root:root)"
    fi
}

check_ldd() {
    local label="$1"
    shift
    local bad=0 detail=""
    local bin
    for bin in "$@"; do
        if ! ldd "$bin" >"/tmp/ldd-$(basename "$bin").log" 2>&1; then
            bad=1
            detail+="$(basename "$bin") ldd failed; "
            continue
        fi
        if grep -q 'not found' "/tmp/ldd-$(basename "$bin").log"; then
            bad=1
            detail+="$(basename "$bin") unresolved $(grep 'not found' "/tmp/ldd-$(basename "$bin").log" | head -n 1); "
        fi
    done
    if [[ "$bad" -eq 0 ]]; then
        emit PASS "$label" "all shared libraries resolved"
    else
        emit FAIL "$label" "$detail"
    fi
}

cli_smoke() {
    local label="$1"
    rm -rf /tmp/sigilnest-lifecycle-home /tmp/sigilnest-lifecycle-data
    mkdir -p /tmp/sigilnest-lifecycle-home /tmp/sigilnest-lifecycle-data
    local out rc
    out="$(env -i PATH=/usr/local/bin:/usr/bin:/bin HOME=/tmp/sigilnest-lifecycle-home \
        XDG_DATA_HOME=/tmp/sigilnest-lifecycle-home/data \
        XDG_CONFIG_HOME=/tmp/sigilnest-lifecycle-home/config \
        XDG_CACHE_HOME=/tmp/sigilnest-lifecycle-home/cache \
        LANG=C.UTF-8 /usr/bin/sigilnest --data-dir /tmp/sigilnest-lifecycle-data version 2>&1)"
    rc=$?
    if [[ "$rc" -eq 0 && "$out" == *"SigilNest"* ]]; then
        emit PASS "$label" "installed CLI still runs (version)"
    else
        emit FAIL "$label" "exit=$rc output=$(head -n 1 <<<"$out" | cut -c1-200)"
    fi
}

# ---------------------------------------------------------------------------
# Format-specific operations
# ---------------------------------------------------------------------------
retry_pkg_cmd() {
    local log="$1"
    shift
    local attempt
    for attempt in 1 2 3 4 5; do
        if "$@" >"$log" 2>&1; then
            return 0
        fi
        if grep -qiE 'could not get lock|unable to lock|database is locked|waiting for|lock-frontend|lock-backend|another process' "$log"; then
            sleep 3
            continue
        fi
        return 1
    done
    return 1
}

install_file() {
    local file="$1"
    case "$FORMAT" in
        deb)
            retry_pkg_cmd /tmp/pkg-install.log apt-get -o APT::Sandbox::User=root -o DPkg::Lock::Timeout=120 install -y --no-install-recommends "$file"
            ;;
        rpm)
            (cd "$(dirname "$file")" && retry_pkg_cmd /tmp/pkg-install.log dnf --setopt=tsflags= install -y "./$(basename "$file")")
            ;;
        arch)
            retry_pkg_cmd /tmp/pkg-install.log pacman --config "$PACMAN_CONF" -U --noconfirm "$file"
            ;;
    esac
}

reinstall_final() {
    case "$FORMAT" in
        deb)
            retry_pkg_cmd /tmp/pkg-reinstall.log apt-get -o APT::Sandbox::User=root -o DPkg::Lock::Timeout=120 install -y --no-install-recommends --reinstall "$PKG_FILE"
            ;;
        rpm)
            (cd "$(dirname "$PKG_FILE")" && retry_pkg_cmd /tmp/pkg-reinstall.log dnf --setopt=tsflags= reinstall -y "./$(basename "$PKG_FILE")")
            ;;
        arch)
            retry_pkg_cmd /tmp/pkg-reinstall.log pacman --config "$PACMAN_CONF" -U --noconfirm "$PKG_FILE"
            ;;
    esac
}

remove_pkg() {
    case "$FORMAT" in
        deb)
            retry_pkg_cmd /tmp/pkg-remove.log apt-get -o APT::Sandbox::User=root -o DPkg::Lock::Timeout=120 remove -y sigilnest
            ;;
        rpm)
            retry_pkg_cmd /tmp/pkg-remove.log dnf remove -y sigilnest
            ;;
        arch)
            retry_pkg_cmd /tmp/pkg-remove.log pacman --config "$PACMAN_CONF" -R --noconfirm sigilnest-bin
            ;;
    esac
}

purge_pkg() {
    case "$FORMAT" in
        deb)
            retry_pkg_cmd /tmp/pkg-purge.log apt-get -o APT::Sandbox::User=root -o DPkg::Lock::Timeout=120 purge -y sigilnest
            ;;
        rpm|arch)
            remove_pkg
            ;;
    esac
}

clean_state() {
    case "$FORMAT" in
        deb)
            apt-get -o APT::Sandbox::User=root -o DPkg::Lock::Timeout=120 purge -y sigilnest >/dev/null 2>&1 || true
            rm -f /etc/dpkg/dpkg.cfg.d/excludes
            mkdir -p /usr/local/share/fonts
            ;;
        rpm)
            dnf remove -y sigilnest >/dev/null 2>&1 || true
            ;;
        arch)
            pacman --config "$PACMAN_CONF" -R --noconfirm sigilnest-bin sigilnest >/dev/null 2>&1 || true
            ;;
    esac
}

is_installed() {
    case "$FORMAT" in
        deb)
            dpkg-query -W -f='${Status}' sigilnest 2>/dev/null | grep -q 'install ok installed'
            ;;
        rpm)
            rpm -q sigilnest >/dev/null 2>&1
            ;;
        arch)
            pacman --config "$PACMAN_CONF" -Q sigilnest-bin >/dev/null 2>&1
            ;;
    esac
}

installed_version() {
    case "$FORMAT" in
        deb)
            dpkg-query -W -f='${Version}' sigilnest 2>/dev/null || true
            ;;
        rpm)
            rpm -q --qf '%{VERSION}-%{RELEASE}' sigilnest 2>/dev/null || true
            ;;
        arch)
            pacman --config "$PACMAN_CONF" -Q sigilnest-bin 2>/dev/null | awk '{print $2}' || true
            ;;
    esac
}

package_verify() {
    case "$FORMAT" in
        deb)
            dpkg --verify sigilnest 2>&1 || true
            ;;
        rpm)
            rpm -V sigilnest 2>&1 || true
            ;;
        arch)
            pacman --config "$PACMAN_CONF" -Qkk sigilnest-bin 2>&1 || true
            ;;
    esac
}

package_verify_clean() {
    local out rc=0
    case "$FORMAT" in
        arch)
            out="$(pacman --config "$PACMAN_CONF" -Qkk sigilnest-bin 2>&1)" || rc=$?
            [[ "$rc" -eq 0 && "$out" == *"0 altered files"* ]]
            ;;
        *)
            out="$(package_verify)"
            [[ -z "$out" ]]
            ;;
    esac
}

package_files() {
    case "$FORMAT" in
        deb)
            dpkg -L sigilnest 2>/dev/null
            ;;
        rpm)
            rpm -ql sigilnest 2>/dev/null
            ;;
        arch)
            pacman --config "$PACMAN_CONF" -Ql sigilnest-bin 2>/dev/null | awk '{print $2}'
            ;;
    esac
}

package_owns_path() {
    local path="$1"
    case "$FORMAT" in
        deb)
            dpkg-query -S "$path" >/dev/null 2>&1
            ;;
        rpm)
            rpm -qf "$path" >/dev/null 2>&1
            ;;
        arch)
            pacman --config "$PACMAN_CONF" -Qo "$path" >/dev/null 2>&1
            ;;
    esac
}

# ---------------------------------------------------------------------------
# 0. Preconditions and user data baseline
# ---------------------------------------------------------------------------
clean_state
rm -rf /tmp/sigilnest-lifecycle-home /tmp/sigilnest-lifecycle-data

if [[ -f "$USER_DATA_DIR/SYNTHETIC-FIXTURE.txt" && -f "$USER_DATA_DIR/accounts.json" ]]; then
    emit PASS "user-data-fixture" "synthetic XDG fixture present at $USER_DATA_DIR"
else
    emit FAIL "user-data-fixture" "synthetic fixture missing at $USER_DATA_DIR"
fi
snapshot_tree "$USER_DATA_DIR" /tmp/user-data-baseline.sha256
if [[ -s /tmp/user-data-baseline.sha256 ]]; then
    emit PASS "user-data-baseline-sha256" "$(wc -l < /tmp/user-data-baseline.sha256) synthetic files hashed"
else
    emit FAIL "user-data-baseline-sha256" "no fixture files hashed"
fi

# ---------------------------------------------------------------------------
# 1. Package metadata verification (before install)
# ---------------------------------------------------------------------------
case "$FORMAT" in
    deb)
        pkg_name="$(dpkg-deb -f "$PKG_FILE" Package 2>/dev/null || true)"
        pkg_ver="$(dpkg-deb -f "$PKG_FILE" Version 2>/dev/null || true)"
        pkg_arch="$(dpkg-deb -f "$PKG_FILE" Architecture 2>/dev/null || true)"
        pkg_deps="$(dpkg-deb -f "$PKG_FILE" Depends 2>/dev/null || true)"
        pkg_home="$(dpkg-deb -f "$PKG_FILE" Homepage 2>/dev/null || true)"
        want_arch="$( [[ "$EXPECTED_ARCH" == "aarch64" ]] && echo arm64 || echo amd64 )"
        if [[ "$pkg_name" == "sigilnest" && "$pkg_ver" == "$EXPECTED_PKG_VERSION" && "$pkg_arch" == "$want_arch" && "$pkg_home" == "https://sigilnest.com" ]]; then
            emit PASS "metadata-control" "Package=sigilnest Version=$pkg_ver Architecture=$pkg_arch Homepage=$pkg_home"
        else
            emit FAIL "metadata-control" "name=$pkg_name version=$pkg_ver arch=$pkg_arch (want $want_arch) homepage=$pkg_home"
        fi
        if [[ "$pkg_deps" == *libc6* && "$pkg_deps" == *libfontconfig1* ]]; then
            emit PASS "metadata-depends" "$pkg_deps"
        else
            emit FAIL "metadata-depends" "expected libc6 and libfontconfig1 in Depends: '$pkg_deps'"
        fi
        files_list="$(dpkg-deb -c "$PKG_FILE" 2>/dev/null | awk '{print $NF}' | sed 's|^\./||' || true)"
        if grep -qx 'usr/bin/sigilnest' <<<"$files_list" \
            && grep -qx 'usr/bin/sigilnest-gui' <<<"$files_list" \
            && grep -qx 'usr/share/applications/com.sigilnest.launcher.desktop' <<<"$files_list" \
            && grep -qx 'usr/share/metainfo/com.sigilnest.launcher.metainfo.xml' <<<"$files_list" \
            && grep -qx 'usr/share/icons/hicolor/scalable/apps/com.sigilnest.launcher.svg' <<<"$files_list"; then
            emit PASS "metadata-contents" "binary, desktop, metainfo and icon entries present"
        else
            emit FAIL "metadata-contents" "required entries missing from dpkg-deb -c"
        fi
        if printf '%s\n' "$files_list" | grep -vqE '^(usr/|$)' ; then
            emit FAIL "metadata-paths" "package installs paths outside /usr"
        else
            emit PASS "metadata-paths" "all package paths under /usr"
        fi
        ctrl_dir="$(mktemp -d /tmp/sigilnest-ctrl.XXXXXX)"
        if dpkg-deb -e "$PKG_FILE" "$ctrl_dir" 2>/dev/null; then
            ctrl_files="$(cd "$ctrl_dir" && find . -mindepth 1 -maxdepth 1 -printf '%f\n' | LC_ALL=C sort | tr '\n' ' ' | sed 's/[[:space:]]*$//')"
            if [[ "$ctrl_files" == "control md5sums" ]]; then
                emit PASS "metadata-control-archive" "only control and md5sums in control archive"
            else
                emit FAIL "metadata-control-archive" "unexpected control files: $ctrl_files"
            fi
            if compgen -G "$ctrl_dir/conffiles" >/dev/null || compgen -G "$ctrl_dir/preinst" >/dev/null || compgen -G "$ctrl_dir/postinst" >/dev/null; then
                emit FAIL "metadata-no-conffiles-scriptlets" "unexpected conffiles or maintainer scripts"
            else
                emit PASS "metadata-no-conffiles-scriptlets" "no conffiles or maintainer scripts"
            fi
        else
            emit FAIL "metadata-control-archive" "could not extract control archive"
        fi
        rm -rf "$ctrl_dir"
        ;;
    rpm)
        qip="$(rpm -qip "$PKG_FILE" 2>&1 || true)"
        if grep -qE '^Name[[:space:]]+: sigilnest$' <<<"$qip" \
            && grep -qE "^Version[[:space:]]+: ${EXPECTED_PKG_VERSION}$" <<<"$qip" \
            && grep -qE "^Release[[:space:]]+: ${EXPECTED_RELEASE}$" <<<"$qip" \
            && grep -qE "^Architecture[[:space:]]+: ${EXPECTED_ARCH}$" <<<"$qip" \
            && grep -qE '^License[[:space:]]+: GPL-3\.0-only$' <<<"$qip" \
            && grep -qE '^URL[[:space:]]+: https://sigilnest\.com$' <<<"$qip"; then
            emit PASS "metadata-rpm-header" "Name/Version/Release/Arch/License/URL verified"
        else
            emit FAIL "metadata-rpm-header" "$(tr '\n' ' ' <<<"$qip" | cut -c1-300)"
        fi
        requires="$(rpm -qRp "$PKG_FILE" 2>/dev/null || true)"
        if [[ "$requires" == *"libc.so.6"* && "$requires" == *"libfontconfig.so.1"* ]]; then
            emit PASS "metadata-requires" "Requires include libc.so.6 and libfontconfig.so.1"
        else
            emit FAIL "metadata-requires" "missing NEEDED Requires: $(tr '\n' ' ' <<<"$requires" | cut -c1-250)"
        fi
        qlp="$(rpm -qlp "$PKG_FILE" 2>/dev/null || true)"
        if grep -qx '/usr/bin/sigilnest' <<<"$qlp" \
            && grep -qx '/usr/bin/sigilnest-gui' <<<"$qlp" \
            && grep -qx '/usr/share/applications/com.sigilnest.launcher.desktop' <<<"$qlp" \
            && grep -qx '/usr/share/metainfo/com.sigilnest.launcher.metainfo.xml' <<<"$qlp" \
            && grep -qx '/usr/share/icons/hicolor/scalable/apps/com.sigilnest.launcher.svg' <<<"$qlp"; then
            emit PASS "metadata-contents" "binary, desktop, metainfo and icon entries present"
        else
            emit FAIL "metadata-contents" "required entries missing from rpm -qlp"
        fi
        if grep -vqE '^/usr/' <<<"$qlp"; then
            emit FAIL "metadata-paths" "package installs paths outside /usr"
        else
            emit PASS "metadata-paths" "all package paths under /usr"
        fi
        if [[ -z "$(rpm -qcp "$PKG_FILE" 2>/dev/null || true)" && -z "$(rpm -qp --scripts "$PKG_FILE" 2>/dev/null || true)" ]]; then
            emit PASS "metadata-no-conffiles-scriptlets" "no config files or scriptlets"
        else
            emit FAIL "metadata-no-conffiles-scriptlets" "unexpected config files or scriptlets"
        fi
        ;;
    arch)
        qip="$(pacman --config "$PACMAN_CONF" -Qip "$PKG_FILE" 2>&1 || true)"
        if grep -qE '^Name[[:space:]]+: sigilnest-bin$' <<<"$qip" \
            && grep -qE "^Version[[:space:]]+: ${EXPECTED_PKG_VERSION}-${EXPECTED_RELEASE}$" <<<"$qip" \
            && grep -qE "^Architecture[[:space:]]+: ${EXPECTED_ARCH}$" <<<"$qip" \
            && grep -qE '^Licenses[[:space:]]+: GPL-3\.0-only$' <<<"$qip" \
            && grep -qE '^URL[[:space:]]+: https://sigilnest\.com$' <<<"$qip"; then
            emit PASS "metadata-arch-pkg" "Name/Version/Arch/License/URL verified"
        else
            emit FAIL "metadata-arch-pkg" "$(tr '\n' ' ' <<<"$qip" | cut -c1-300)"
        fi
        if grep -qE '^Depends On[[:space:]]+:.*glibc' <<<"$qip" && grep -qE '^Depends On[[:space:]]+:.*fontconfig' <<<"$qip"; then
            emit PASS "metadata-depends" "Depends On includes glibc and fontconfig"
        else
            emit FAIL "metadata-depends" "missing glibc/fontconfig dependency: $(grep -E '^Depends On' <<<"$qip" | tr '\n' ' ' | cut -c1-250)"
        fi
        qlp="$(pacman --config "$PACMAN_CONF" -Qlp "$PKG_FILE" 2>/dev/null | awk '{print $2}' || true)"
        if grep -qx '/usr/bin/sigilnest' <<<"$qlp" \
            && grep -qx '/usr/bin/sigilnest-gui' <<<"$qlp" \
            && grep -qx '/usr/share/applications/com.sigilnest.launcher.desktop' <<<"$qlp" \
            && grep -qx '/usr/share/metainfo/com.sigilnest.launcher.metainfo.xml' <<<"$qlp" \
            && grep -qx '/usr/share/icons/hicolor/scalable/apps/com.sigilnest.launcher.svg' <<<"$qlp"; then
            emit PASS "metadata-contents" "binary, desktop, metainfo and icon entries present"
        else
            emit FAIL "metadata-contents" "required entries missing from pacman -Qlp"
        fi
        if grep -vqE '^/usr/' <<<"$qlp"; then
            emit FAIL "metadata-paths" "package installs paths outside /usr"
        else
            emit PASS "metadata-paths" "all package paths under /usr"
        fi
        ;;
esac

# ---------------------------------------------------------------------------
# 2. Clean install
# ---------------------------------------------------------------------------
if install_file "$PKG_FILE"; then
    emit PASS "clean-install" "installed $(basename "$PKG_FILE")"
else
    emit FAIL "clean-install" "$(tail -n 4 /tmp/pkg-install.log | tr '\n' ' ' | cut -c1-300)"
fi

if is_installed; then
    emit PASS "installed-state" "package registered as installed"
else
    emit FAIL "installed-state" "package not registered after install"
fi
got_version="$(installed_version)"
if [[ -n "$EXPECTED_PKG_VERSION" ]]; then
    case "$FORMAT" in
        deb) want_version="$EXPECTED_PKG_VERSION" ;;
        rpm) want_version="${EXPECTED_PKG_VERSION}-${EXPECTED_RELEASE}" ;;
        arch) want_version="${EXPECTED_PKG_VERSION}-${EXPECTED_RELEASE}" ;;
    esac
    if [[ "$got_version" == "$want_version" ]]; then
        emit PASS "installed-version" "$got_version"
    else
        emit FAIL "installed-version" "expected $want_version, got $got_version"
    fi
fi

check_file /usr/bin/sigilnest 755
check_file /usr/bin/sigilnest-gui 755
check_file /usr/share/applications/com.sigilnest.launcher.desktop 644
check_file /usr/share/metainfo/com.sigilnest.launcher.metainfo.xml 644
check_file /usr/share/icons/hicolor/scalable/apps/com.sigilnest.launcher.svg 644
check_file /usr/share/doc/sigilnest/LICENSE 644
check_file /usr/share/doc/sigilnest/THIRD-PARTY.md 644

png_count=0
png_bad=0
for png in /usr/share/icons/hicolor/*/apps/com.sigilnest.launcher.png; do
    [[ -f "$png" ]] || continue
    png_count=$((png_count + 1))
    [[ "$(stat -c '%a' "$png")" == "644" && "$(stat -c '%U:%G' "$png")" == "root:root" ]] || png_bad=1
done
if [[ "$png_count" -ge 1 && "$png_bad" -eq 0 ]]; then
    emit PASS "icons-png" "$png_count PNG icons mode 644 root:root"
else
    emit FAIL "icons-png" "count=$png_count bad_mode_or_owner=$png_bad"
fi

bad_owner=0
while IFS= read -r p; do
    [[ -z "$p" || "$p" == "/" || "$p" == "/." || "$p" == "/usr" || "$p" == "/usr/" ]] && continue
    p="${p#/}"
    [[ -f "/$p" ]] || continue
    [[ "$(stat -c '%U:%G' "/$p")" == "root:root" ]] || bad_owner=1
done < <(package_files)
if [[ "$bad_owner" -eq 0 ]]; then
    emit PASS "package-ownership" "all package files owned root:root"
else
    emit FAIL "package-ownership" "non-root ownership among package files"
fi

if package_owns_path "$USER_DATA_DIR/SYNTHETIC-FIXTURE.txt"; then
    emit FAIL "user-data-unowned" "package claims ownership of XDG user data path"
else
    emit PASS "user-data-unowned" "XDG user data path is not package-owned"
fi

check_ldd "runtime-dependencies" /usr/bin/sigilnest /usr/bin/sigilnest-gui

if package_verify_clean; then
    emit PASS "package-verify-initial" "package verification clean"
else
    emit FAIL "package-verify-initial" "$(package_verify | tr '\n' ' ' | cut -c1-300)"
fi

case "$FORMAT" in
    deb)
        if apt-get -o APT::Sandbox::User=root -o DPkg::Lock::Timeout=120 check >/tmp/apt-check.log 2>&1 && [[ -z "$(dpkg --audit 2>&1 || true)" ]]; then
            emit PASS "dependency-graph" "apt-get check and dpkg --audit clean"
        else
            emit FAIL "dependency-graph" "$(tail -n 2 /tmp/apt-check.log | tr '\n' ' ' | cut -c1-250)"
        fi
        ;;
    rpm)
        missing_req=""
        while IFS= read -r req; do
            [[ -z "$req" ]] && continue
            case "$req" in rpmlib\(*) continue ;; esac
            if ! rpm -q --whatprovides "$req" >/dev/null 2>&1; then
                missing_req+="$req "
            fi
        done < <(rpm -qR sigilnest 2>/dev/null)
        if [[ -z "$missing_req" ]]; then
            emit PASS "dependency-graph" "all package Requires satisfied"
        else
            emit FAIL "dependency-graph" "unsatisfied Requires: $missing_req"
        fi
        ;;
    arch)
        if pacman --config "$PACMAN_CONF" -Dk >/tmp/pacman-check.log 2>&1; then
            emit PASS "dependency-graph" "pacman -Dk clean"
        else
            emit FAIL "dependency-graph" "$(tail -n 2 /tmp/pacman-check.log | tr '\n' ' ' | cut -c1-250)"
        fi
        ;;
esac

if command -v desktop-file-validate >/dev/null 2>&1; then
    if desktop-file-validate /usr/share/applications/com.sigilnest.launcher.desktop >/tmp/desktop-validate.log 2>&1; then
        emit PASS "desktop-file-validate" "desktop entry valid"
    else
        emit FAIL "desktop-file-validate" "$(head -n 2 /tmp/desktop-validate.log | tr '\n' ' ' | cut -c1-250)"
    fi
else
    emit SKIP "desktop-file-validate" "desktop-file-validate not installed in rootfs"
fi
if command -v appstreamcli >/dev/null 2>&1; then
    if appstreamcli validate --no-net /usr/share/metainfo/com.sigilnest.launcher.metainfo.xml >/tmp/appstream-validate.log 2>&1; then
        emit PASS "appstreamcli-validate" "AppStream metainfo valid"
    else
        emit FAIL "appstreamcli-validate" "$(head -n 2 /tmp/appstream-validate.log | tr '\n' ' ' | cut -c1-250)"
    fi
else
    emit SKIP "appstreamcli-validate" "appstreamcli not installed in rootfs"
fi
if command -v lintian >/dev/null 2>&1 && [[ "$FORMAT" == "deb" ]]; then
    if lintian --no-tag-display-limit --profile debian "$PKG_FILE" >/tmp/lintian.log 2>&1; then
        emit PASS "lintian" "no lintian errors"
    else
        emit FAIL "lintian" "$(grep -E '^E:' /tmp/lintian.log | head -n 2 | tr '\n' ' ' | cut -c1-250)"
    fi
elif [[ "$FORMAT" == "deb" ]]; then
    emit SKIP "lintian" "lintian not installed in rootfs"
fi
if command -v rpmlint >/dev/null 2>&1 && [[ "$FORMAT" == "rpm" ]]; then
    if rpmlint "$PKG_FILE" >/tmp/rpmlint.log 2>&1; then
        emit PASS "rpmlint" "no rpmlint errors"
    else
        emit FAIL "rpmlint" "$(grep -E 'E:' /tmp/rpmlint.log | head -n 2 | tr '\n' ' ' | cut -c1-250)"
    fi
elif [[ "$FORMAT" == "rpm" ]]; then
    emit SKIP "rpmlint" "rpmlint not installed in rootfs"
fi

assert_user_data "install-user-data-sha256" /tmp/user-data-baseline.sha256 /tmp/user-data-after.sha256

# ---------------------------------------------------------------------------
# 3. Corrupted application file: detect and repair
# ---------------------------------------------------------------------------
orig_bin_sha="$(sha256sum /usr/bin/sigilnest | awk '{print $1}')"
printf 'SYNTHETIC-CORRUPTION\n' >> /usr/bin/sigilnest
corrupt_verify="$(package_verify)"
if grep -q 'usr/bin/sigilnest' <<<"$corrupt_verify"; then
    emit PASS "corruption-detected" "package verification reported modified /usr/bin/sigilnest"
else
    emit FAIL "corruption-detected" "package verification did not report modified binary: $(tr '\n' ' ' <<<"$corrupt_verify" | cut -c1-250)"
fi
if reinstall_final; then
    repaired_sha="$(sha256sum /usr/bin/sigilnest | awk '{print $1}')"
    if [[ "$repaired_sha" == "$orig_bin_sha" ]] && package_verify_clean; then
        emit PASS "corruption-repaired" "reinstall restored binary and verification is clean"
    else
        emit FAIL "corruption-repaired" "sha_restored=$([[ "$repaired_sha" == "$orig_bin_sha" ]] && echo yes || echo no) verify=$(package_verify | tr '\n' ' ' | cut -c1-200)"
    fi
else
    emit FAIL "corruption-repaired" "$(tail -n 3 /tmp/pkg-reinstall.log | tr '\n' ' ' | cut -c1-250)"
fi
assert_user_data "corruption-user-data-sha256" /tmp/user-data-baseline.sha256 /tmp/user-data-after.sha256

# ---------------------------------------------------------------------------
# 4. Missing resource: detect and repair; CLI still works from embedded data
# ---------------------------------------------------------------------------
rm -f /usr/share/applications/com.sigilnest.launcher.desktop
rm -f /usr/share/icons/hicolor/scalable/apps/com.sigilnest.launcher.svg
missing_verify="$(package_verify)"
if grep -q 'com.sigilnest.launcher.desktop' <<<"$missing_verify" || grep -q 'com.sigilnest.launcher.svg' <<<"$missing_verify"; then
    emit PASS "missing-resource-detected" "package verification reported removed desktop/icon assets"
else
    emit FAIL "missing-resource-detected" "package verification did not report missing assets: $(tr '\n' ' ' <<<"$missing_verify" | cut -c1-250)"
fi
cli_smoke "missing-resource-cli-works"
if reinstall_final && package_verify_clean; then
    if [[ -f /usr/share/applications/com.sigilnest.launcher.desktop && -f /usr/share/icons/hicolor/scalable/apps/com.sigilnest.launcher.svg ]]; then
        emit PASS "missing-resource-repaired" "reinstall restored desktop and icon assets"
    else
        emit FAIL "missing-resource-repaired" "assets still missing after reinstall"
    fi
else
    emit FAIL "missing-resource-repaired" "reinstall failed or verification not clean: $(package_verify | tr '\n' ' ' | cut -c1-200)"
fi
assert_user_data "missing-resource-user-data-sha256" /tmp/user-data-baseline.sha256 /tmp/user-data-after.sha256

# ---------------------------------------------------------------------------
# 5. Upgrade from earlier prerelease versions, then final; reinstall
# ---------------------------------------------------------------------------
if [[ -z "$UPGRADE_FILES" ]]; then
    emit SKIP "upgrade-ordering" "earlier-version package artifacts were not available"
else
    purge_pkg >/dev/null 2>&1 || true
    upgrade_ok=1
    upgrade_detail=""
    idx=0
    read -r -a upgrade_file_arr <<< "$UPGRADE_FILES"
    read -r -a upgrade_ver_arr <<< "$UPGRADE_VERSIONS"
    while [[ "$idx" -lt "${#upgrade_file_arr[@]}" ]]; do
        ufile="/work/upgrade/${upgrade_file_arr[$idx]}"
        uver="${upgrade_ver_arr[$idx]:-}"
        if [[ ! -f "$ufile" ]]; then
            upgrade_ok=0
            upgrade_detail+="missing $(basename "$ufile"); "
            idx=$((idx + 1))
            continue
        fi
        if install_file "$ufile"; then
            got="$(installed_version)"
            if [[ "$got" == "$uver" ]] && package_verify_clean; then
                upgrade_detail+="$uver ok; "
            else
                upgrade_ok=0
                upgrade_detail+="expected $uver got $got verify=$(package_verify | tr '\n' ' ' | cut -c1-120); "
            fi
        else
            upgrade_ok=0
            upgrade_detail+="install $(basename "$ufile") failed: $(tail -n 2 /tmp/pkg-install.log | tr '\n' ' ' | cut -c1-160); "
        fi
        idx=$((idx + 1))
    done
    if install_file "$PKG_FILE"; then
        got="$(installed_version)"
        case "$FORMAT" in
            deb) final_want="$EXPECTED_PKG_VERSION" ;;
            rpm|arch) final_want="${EXPECTED_PKG_VERSION}-${EXPECTED_RELEASE}" ;;
        esac
        if [[ "$got" == "$final_want" ]] && package_verify_clean; then
            upgrade_detail+="$final_want ok"
        else
            upgrade_ok=0
            upgrade_detail+="final expected $final_want got $got"
        fi
    else
        upgrade_ok=0
        upgrade_detail+="final install failed: $(tail -n 2 /tmp/pkg-install.log | tr '\n' ' ' | cut -c1-160)"
    fi
    if [[ "$upgrade_ok" -eq 1 ]]; then
        emit PASS "upgrade-ordering" "prerelease -> final upgrade sequence: $upgrade_detail"
    else
        emit FAIL "upgrade-ordering" "$upgrade_detail"
    fi
    assert_user_data "upgrade-user-data-sha256" /tmp/user-data-baseline.sha256 /tmp/user-data-after.sha256
fi

# Reinstall the same final version.
if reinstall_final; then
    got="$(installed_version)"
    if [[ -n "$got" ]] && package_verify_clean; then
        emit PASS "reinstall" "reinstalled $got; verification clean"
    else
        emit FAIL "reinstall" "version=$got verify=$(package_verify | tr '\n' ' ' | cut -c1-200)"
    fi
else
    emit FAIL "reinstall" "$(tail -n 3 /tmp/pkg-reinstall.log | tr '\n' ' ' | cut -c1-250)"
fi
assert_user_data "reinstall-user-data-sha256" /tmp/user-data-baseline.sha256 /tmp/user-data-after.sha256

# ---------------------------------------------------------------------------
# 6. Removal and purge (default removal preserves user data)
# ---------------------------------------------------------------------------
if remove_pkg; then
    if is_installed; then
        emit FAIL "remove" "package still installed after removal"
    else
        emit PASS "remove" "package removed"
    fi
else
    emit FAIL "remove" "$(tail -n 3 /tmp/pkg-remove.log | tr '\n' ' ' | cut -c1-250)"
fi
if [[ ! -e /usr/bin/sigilnest && ! -e /usr/bin/sigilnest-gui \
    && ! -e /usr/share/applications/com.sigilnest.launcher.desktop \
    && ! -e /usr/share/metainfo/com.sigilnest.launcher.metainfo.xml ]]; then
    emit PASS "remove-files" "package files removed"
else
    emit FAIL "remove-files" "package files remain after removal"
fi
assert_user_data "remove-user-data-sha256" /tmp/user-data-baseline.sha256 /tmp/user-data-after.sha256

if [[ "$FORMAT" == "deb" ]]; then
    # apt-get purge needs the package to be known to the package cache; after
    # removal with no conffiles it can be fully forgotten, so reinstall it
    # first and exercise purge from an installed state.
    if ! is_installed; then
        install_file "$PKG_FILE" >/dev/null 2>&1 || true
    fi
    if purge_pkg; then
        if is_installed; then
            emit FAIL "purge" "package still installed after purge"
        else
            emit PASS "purge" "package purged"
        fi
    else
        emit FAIL "purge" "$(tail -n 3 /tmp/pkg-purge.log | tr '\n' ' ' | cut -c1-250)"
    fi
    if [[ ! -e /usr/bin/sigilnest && ! -e /usr/share/applications/com.sigilnest.launcher.desktop ]]; then
        emit PASS "purge-files" "package files removed after purge"
    else
        emit FAIL "purge-files" "package files remain after purge"
    fi
    assert_user_data "purge-user-data-sha256" /tmp/user-data-baseline.sha256 /tmp/user-data-after.sha256
else
    emit SKIP "purge" "$FORMAT package manager has no purge operation; removal already verified to preserve XDG user data"
fi

# Leave the final package installed for the uid-1000 user regression suite.
if install_file "$PKG_FILE"; then
    if is_installed && package_verify_clean; then
        emit PASS "leave-installed-for-user-checks" "final package installed and verified for uid 1000 checks"
    else
        emit FAIL "leave-installed-for-user-checks" "install state or verification not clean"
    fi
else
    emit FAIL "leave-installed-for-user-checks" "$(tail -n 3 /tmp/pkg-install.log | tr '\n' ' ' | cut -c1-250)"
fi

exit 0
