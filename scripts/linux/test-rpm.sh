#!/usr/bin/env bash
# Verify the SigilNest .rpm in clean Fedora rootfs environments.
#
# Installs with dnf (dependency resolution online), runs the installed
# binaries as uid 1000 with isolated HOME/XDG directories, checks package
# metadata/files/modes/dependencies, exercises the prerelease -> final upgrade
# ordering, reinstall and removal, and confirms XDG user data survives removal.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/linux/common.sh
source "$script_dir/common.sh"
# shellcheck source=scripts/linux/lib/rootfs.sh
source "$script_dir/lib/rootfs.sh"

usage() {
    cat <<'EOF'
Usage: scripts/linux/test-rpm.sh [--artifact <path>] [--arch <x86_64|aarch64|host>] [--help]

Options:
  --artifact <path>   Test an already built .rpm (default: build if missing)
  --arch <arch>       Target architecture (default: host)
  --help              Show this help

Tests the package in clean fedora45 and fedora44 rootfs images using the
unprivileged bwrap rootfs harness. RHEL/Rocky/Alma/openSUSE are not tested.
EOF
}

artifact_arg=""
arch_arg=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --artifact) artifact_arg="$2"; shift 2 ;;
        --artifact=*) artifact_arg="${1#*=}"; shift ;;
        --arch) arch_arg="$2"; shift 2 ;;
        --arch=*) arch_arg="${1#*=}"; shift ;;
        --help|-h) usage; exit 0 ;;
        *) linux_die "unknown argument" "$1 (use --help)" ;;
    esac
done

if [[ -n "$arch_arg" && "$arch_arg" != "host" ]]; then
    export SIGILNEST_ARCH="$arch_arg"
fi
# Validate before capturing linux_arch: its linux_die message would otherwise
# be captured by the command substitution and lost.
case "${SIGILNEST_ARCH:-$(uname -m)}" in
    x86_64|amd64|aarch64|arm64) ;;
    *) linux_die "unsupported architecture" "${SIGILNEST_ARCH:-$(uname -m)} (supported: x86_64, aarch64)" ;;
esac
arch="$(linux_arch)"
rpmarch="$(linux_rpm_arch)"
repo="$(linux_repo_root)"
out_dir="$(linux_out_dir)"

if [[ -n "$artifact_arg" ]]; then
    if [[ ! -f "$artifact_arg" ]]; then
        linux_die "artifact missing" "$artifact_arg"
    fi
    artifact="$(cd "$(dirname "$artifact_arg")" && pwd)/$(basename "$artifact_arg")"
else
    artifact="$out_dir/sigilnest-$(linux_version_rpm)-$(linux_pkgrel).${rpmarch}.rpm"
    if [[ ! -f "$artifact" ]]; then
        linux_info "build" "RPM artifact missing; running scripts/linux/build-rpm.sh --arch $arch"
        "$repo/scripts/linux/build-rpm.sh" --arch "$arch" --output-dir "$out_dir" >/dev/null
    fi
    if [[ ! -f "$artifact" ]]; then
        linux_die "artifact missing" "run scripts/linux/build-rpm.sh --arch $arch first"
    fi
fi

artifact_base="$(basename "$artifact")"
# Derive expected package fields from the artifact filename.
rpmversion="$(linux_version_rpm)"
pkgrel="$(linux_pkgrel)"
if [[ "$artifact_base" =~ ^sigilnest-(.+)-([^-]+)\.([^.]+)\.rpm$ ]]; then
    rpmversion="${BASH_REMATCH[1]}"
    pkgrel="${BASH_REMATCH[2]}"
    artifact_arch="${BASH_REMATCH[3]}"
    if [[ "$artifact_arch" != "$rpmarch" ]]; then
        linux_die "architecture mismatch" "artifact is $artifact_arch but host is $rpmarch; use a native $artifact_arch runner"
    fi
fi
artifact_sha="$(linux_sha256 "$artifact")"
linux_info "artifact" "$artifact_base ($(linux_file_size "$artifact") bytes, sha256 $artifact_sha)"

# Verify a sibling checksum file entry if present.
checksum_file=""
for candidate in "$(dirname "$artifact")"/SigilNest-*-linux-*-SHA256SUMS.txt "$(dirname "$artifact")"/SHA256SUMS; do
    [[ -f "$candidate" ]] || continue
    if grep -q "  ${artifact_base}$" "$candidate"; then
        checksum_file="$candidate"
        break
    fi
done
if [[ -n "$checksum_file" ]]; then
    if grep -q "^${artifact_sha}  ${artifact_base}$" "$checksum_file"; then
        linux_pass "checksum" "sibling $(basename "$checksum_file") matches artifact sha256"
    else
        linux_fail "checksum" "sibling $(basename "$checksum_file") does not match artifact sha256"
    fi
else
    linux_skip "checksum" "no sibling SHA256SUMS entry for $artifact_base"
fi

# Build the upgrade-ordering packages from the same staged tree using
# SIGILNEST_VERSION overrides: 0.1.0-alpha.3 -> 0.1.0-alpha.4 -> 0.1.0.
# linux_workdir registers its EXIT cleanup in the calling shell; capturing its
# output with $(...) would run the cleanup in a subshell and delete the new
# directory under `set -e`. Route the path through a temporary file instead.
make_workdir() {
    local prefix="$1" path_file
    path_file="$(mktemp "${TMPDIR:-/tmp}/sigilnest-wdpath.XXXXXX")"
    linux_workdir "$prefix" > "$path_file"
    WORKDIR="$(<"$path_file")"
    rm -f "$path_file"
}

upgrade_versions=("0.1.0-alpha.3" "0.1.0-alpha.4" "0.1.0")
upgrade_rpm_names=()
make_workdir "sigilnest-rpm-upgrade"
upgrade_dir="$WORKDIR"
for v in "${upgrade_versions[@]}"; do
    rpmv="${v/-/\~}"
    name="sigilnest-${rpmv}-1.${rpmarch}.rpm"
    upgrade_rpm_names+=("$name")
    if [[ -f "$upgrade_dir/$name" ]]; then
        continue
    fi
    if "$repo/scripts/linux/build-rpm.sh" --arch "$arch" --output-dir "$upgrade_dir" --version "$v" \
        > "$upgrade_dir/build-$v.log" 2>&1; then
        if [[ -f "$upgrade_dir/$name" ]]; then
            linux_pass "build-upgrade-$rpmv" "$name built"
        else
            linux_fail "build-upgrade-$rpmv" "artifact $name missing after build"
        fi
    else
        linux_fail "build-upgrade-$rpmv" "build-rpm.sh --version $v failed (see $upgrade_dir/build-$v.log)"
    fi
done

# Fedora container images ship /usr/bin, /usr/lib and /usr/lib64 as mode 0555.
# The unprivileged bwrap namespace has no CAP_DAC_OVERRIDE, so dnf/rpm cannot
# unpack packages into those directories until the rootfs owner adds write
# permission. This only touches directories in our local rootfs cache.
rpm_ensure_writable_dirs() {
    local rootfs
    rootfs="$(rootfs_dir "$1")"
    find "$rootfs" -type d ! -perm -u+w -exec chmod u+w {} + 2>/dev/null || true
}

# Host-side parser for STATUS|name|detail lines emitted by inner scripts.
parse_results() {
    local distro="$1"
    local file="$2"
    local log="$3"
    if [[ ! -s "$file" ]]; then
        local tail_text
        tail_text="$(tail -n 3 "$log" 2>/dev/null | tr '\n' ' ' | cut -c1-300 || true)"
        linux_fail "$distro:checks" "no check results produced${tail_text:+ (log: $tail_text)}"
        return 0
    fi
    local status name detail
    while IFS='|' read -r status name detail; do
        [[ -z "$status" ]] && continue
        case "$status" in
            PASS) linux_pass "$distro:$name" "$detail" ;;
            FAIL) linux_fail "$distro:$name" "$detail" ;;
            SKIP) linux_skip "$distro:$name" "$detail" ;;
            INFO) linux_info "$distro:$name" "$detail" ;;
            *) printf '%s|%s|%s\n' "$status" "$name" "$detail" ;;
        esac
    done < "$file"
}

# Install validators (rpmlint, desktop-file-validate) inside the rootfs if
# missing. Network is only used for tooling here, never by the package.
ensure_test_tools() {
    local distro="$1"
    local work="$2"
    if rootfs_run "$distro" --work "$work" --no-repo -- \
        bash -c 'command -v rpmlint >/dev/null 2>&1 && command -v desktop-file-validate >/dev/null 2>&1' >/dev/null 2>&1; then
        return 0
    fi
    rootfs_run "$distro" --work "$work" --no-repo -- bash -c '
        set -euo pipefail
        missing=()
        command -v rpmlint >/dev/null 2>&1 || missing+=(rpmlint)
        command -v desktop-file-validate >/dev/null 2>&1 || missing+=(desktop-file-utils)
        if [[ ${#missing[@]} -gt 0 ]]; then
            dnf install -y --setopt=install_weak_deps=False "${missing[@]}" >/work/dnf-tools.log 2>&1
        fi
    ' >"$work/scripts/ensure-tools.log" 2>&1 || true
}

install_checks_script() {
    cat > "$1" <<'SCRIPT'
#!/bin/bash
set -uo pipefail
results=/work/scripts/install-results.txt
: > "$results"
emit() { printf '%s|%s|%s\n' "$1" "$2" "${3:-}" >> "$results"; }
rpm_file="${RPM_FILE:?}"
base="$(basename "$rpm_file")"
expected_version="${EXPECTED_VERSION:?}"
expected_release="${EXPECTED_RELEASE:?}"
expected_arch="${EXPECTED_ARCH:?}"
distro="${DISTRO_NAME:?}"

# Start from a clean package state (rootfs caches persist between runs).
if rpm -q sigilnest >/dev/null 2>&1; then
    dnf remove -y sigilnest >/work/scripts/dnf-preclean.log 2>&1 || true
fi

# --- Package metadata: rpm -qip / rpm -qp --qf -----------------------------
if qip="$(rpm -qip "$rpm_file" 2>&1)"; then
    if grep -qE '^Name[[:space:]]*:[[:space:]]+sigilnest$' <<<"$qip" \
        && grep -qE '^License[[:space:]]*:[[:space:]]+GPL-3\.0-only$' <<<"$qip" \
        && grep -qE '^URL[[:space:]]*:[[:space:]]+https://sigilnest\.com$' <<<"$qip" \
        && grep -qE '^Architecture[[:space:]]*:[[:space:]]+'"$expected_arch"'$' <<<"$qip"; then
        emit PASS "rpm-qip" "Name/Architecture/License/URL metadata present"
    else
        emit FAIL "rpm-qip" "unexpected metadata fields"
    fi
else
    emit FAIL "rpm-qip" "rpm -qip failed"
fi

meta="$(rpm -qp --qf '%{NAME}|%{VERSION}|%{RELEASE}|%{ARCH}|%{LICENSE}|%{URL}|%{SUMMARY}' "$rpm_file" 2>/dev/null || true)"
IFS='|' read -r m_name m_version m_release m_arch m_license m_url m_summary <<<"$meta"
check_field() {
    local field="$1" want="$2" got="$3"
    if [[ "$got" == "$want" ]]; then
        emit PASS "meta-$field" "$got"
    else
        emit FAIL "meta-$field" "expected '$want', got '$got'"
    fi
}
check_field name "sigilnest" "$m_name"
check_field version "$expected_version" "$m_version"
check_field release "$expected_release" "$m_release"
check_field arch "$expected_arch" "$m_arch"
check_field license "GPL-3.0-only" "$m_license"
check_field url "https://sigilnest.com" "$m_url"
check_field summary "Open-source, cross-platform Minecraft launcher" "$m_summary"

# --- rpm -qlp: exact file set from the staged tree -------------------------
expected=/work/scripts/expected-files.txt
{
    printf '%s\n' \
        /usr/bin/sigilnest \
        /usr/bin/sigilnest-gui \
        /usr/share/applications/com.sigilnest.launcher.desktop \
        /usr/share/metainfo/com.sigilnest.launcher.metainfo.xml \
        /usr/share/icons/hicolor/scalable/apps/com.sigilnest.launcher.svg \
        /usr/share/doc/sigilnest/LICENSE \
        /usr/share/doc/sigilnest/README.md \
        /usr/share/doc/sigilnest/THIRD-PARTY.md \
        /usr/share/doc/sigilnest/LINUX.md
    for s in 16 24 32 48 64 128 256 512; do
        printf '/usr/share/icons/hicolor/%sx%s/apps/com.sigilnest.launcher.png\n' "$s" "$s"
    done
} | LC_ALL=C sort > "$expected"
actual=/work/scripts/rpm-qlp.txt
rpm -qlp "$rpm_file" | LC_ALL=C sort > "$actual"
if diff -u "$expected" "$actual" >/work/scripts/qlp-diff.txt 2>&1; then
    emit PASS "rpm-qlp-files" "$(wc -l < "$actual" | tr -d '[:space:]') files match staged layout"
else
    emit FAIL "rpm-qlp-files" "file list mismatch: $(head -n 6 /work/scripts/qlp-diff.txt | tr '\n' ' ' | cut -c1-300)"
fi
if awk '$0 !~ /^\/usr\// { bad=1 } END { exit bad }' "$actual"; then
    emit PASS "fhs-usr-only" "all package paths under /usr"
else
    emit FAIL "fhs-usr-only" "package installs paths outside /usr"
fi

# --- Dependencies: native ELF generation, no scriptlets ---------------------
requires="$(rpm -qpR "$rpm_file" 2>/dev/null || true)"
dep_ok=1
for lib in libc.so.6 libfontconfig.so.1 libgcc_s.so.1 libm.so.6; do
    if ! awk -v lib="$lib" 'index($0, lib) == 1 { found=1; exit } END { exit !found }' <<<"$requires"; then
        dep_ok=0
    fi
done
if [[ "$dep_ok" -eq 1 ]]; then
    emit PASS "dependencies-native" "auto-generated Requires cover direct NEEDED libraries"
else
    emit FAIL "dependencies-native" "missing expected library Requires"
fi
emit INFO "dependencies-list" "$(tr '\n' ' ' <<<"$requires" | cut -c1-400)"

scripts_out="$(rpm -qp --scripts "$rpm_file" 2>&1 || true)"
if [[ -z "$scripts_out" ]]; then
    emit PASS "no-scriptlets" "no %pre/%post/%preun/%postun scriptlets"
else
    emit FAIL "no-scriptlets" "unexpected scriptlets: $(tr '\n' ' ' <<<"$scripts_out" | cut -c1-200)"
fi
script_macros="$(rpm -qp --qf '%{PREIN}|%{POSTIN}|%{PREUN}|%{POSTUN}|%{PRETRANS}|%{POSTTRANS}|%{VERIFYSCRIPT}' "$rpm_file" 2>/dev/null || true)"
script_macros="${script_macros//(none)/}"
script_macros="${script_macros//|/}"
if [[ -z "$script_macros" ]]; then
    emit PASS "no-scriptlet-macros" "all scriptlet fields empty"
else
    emit FAIL "no-scriptlet-macros" "scriptlet fields populated: $(tr '\n' ' ' <<<"$script_macros" | cut -c1-200)"
fi

# --- Install with dnf (dependency resolution online) -----------------------
cd /work/main
if dnf --setopt=tsflags= install -y "./$base" >/work/scripts/dnf-install.log 2>&1; then
    installed="$(rpm -q --qf '%{NAME}-%{VERSION}-%{RELEASE}.%{ARCH}' sigilnest 2>/dev/null || true)"
    if [[ "$installed" == "sigilnest-${expected_version}-${expected_release}.${expected_arch}" ]]; then
        emit PASS "dnf-install" "installed $installed"
    else
        emit FAIL "dnf-install" "unexpected installed package: $installed"
    fi
else
    emit FAIL "dnf-install" "$(tail -n 3 /work/scripts/dnf-install.log | tr '\n' ' ' | cut -c1-300)"
fi

if [[ -x /usr/bin/sigilnest ]]; then
    if verify_out="$(rpm -V sigilnest 2>&1)" && [[ -z "$verify_out" ]]; then
        emit PASS "rpm-verify" "rpm -V reports no discrepancies"
    else
        emit FAIL "rpm-verify" "$(tr '\n' ' ' <<<"$verify_out" | cut -c1-300)"
    fi
else
    emit FAIL "rpm-verify" "/usr/bin/sigilnest not installed"
fi

if qi="$(rpm -qi sigilnest 2>&1)"; then
    if grep -qE '^Name[[:space:]]+: sigilnest$' <<<"$qi" && grep -qE '^License[[:space:]]+: GPL-3\.0-only$' <<<"$qi"; then
        emit PASS "rpm-qi-installed" "installed metadata query succeeded"
    else
        emit FAIL "rpm-qi-installed" "installed metadata missing fields"
    fi
else
    emit FAIL "rpm-qi-installed" "rpm -qi failed"
fi

# --- Installed files, modes, ownership, conffiles --------------------------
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
check_file /usr/bin/sigilnest-gui 755
check_file /usr/share/applications/com.sigilnest.launcher.desktop 644
check_file /usr/share/metainfo/com.sigilnest.launcher.metainfo.xml 644
check_file /usr/share/icons/hicolor/scalable/apps/com.sigilnest.launcher.svg 644
check_file /usr/share/doc/sigilnest/LICENSE 644
check_file /usr/share/doc/sigilnest/THIRD-PARTY.md 644
check_file /usr/share/doc/sigilnest/README.md 644
check_file /usr/share/doc/sigilnest/LINUX.md 644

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
done < <(rpm -ql sigilnest 2>/dev/null)
if [[ "$bad_owner" -eq 0 ]]; then
    emit PASS "ownership-all" "all package files owned root:root"
else
    emit FAIL "ownership-all" "non-root file ownership in package"
fi

conffiles="$(rpm -qc sigilnest 2>/dev/null || true)"
if [[ -z "$conffiles" ]]; then
    emit PASS "no-conffiles" "package installs no configuration files"
else
    emit FAIL "no-conffiles" "unexpected conffiles: $conffiles"
fi

installed_scripts="$(rpm -q --scripts sigilnest 2>&1 || true)"
if [[ -z "$installed_scripts" ]]; then
    emit PASS "installed-no-scriptlets" "installed package has no scriptlets"
else
    emit FAIL "installed-no-scriptlets" "installed package has scriptlets"
fi

# --- ldd: every direct NEEDED library is covered by Requires ---------------
ldd_ok=1
for bin in /usr/bin/sigilnest /usr/bin/sigilnest-gui; do
    if ldd "$bin" >/work/scripts/ldd-$(basename "$bin").log 2>&1; then
        if grep -q 'not found' /work/scripts/ldd-$(basename "$bin").log; then
            ldd_ok=0
        fi
    else
        ldd_ok=0
    fi
    if command -v readelf >/dev/null 2>&1; then
        needed="$(readelf -d "$bin" | awk -F'[][]' '/NEEDED/ { print $2 }')"
        for lib in $needed; do
            if ! awk -v lib="$lib" 'index($0, lib) == 1 { found=1; exit } END { exit !found }' <<<"$requires"; then
                ldd_ok=0
                emit INFO "ldd-missing-require" "$(basename "$bin") NEEDED $lib not in Requires"
            fi
        done
    fi
done
if [[ "$ldd_ok" -eq 1 ]]; then
    emit PASS "ldd-resolved" "all shared libraries resolved and covered by Requires"
else
    emit FAIL "ldd-resolved" "missing shared library or uncovered NEEDED entry"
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
    emit SKIP "desktop-file-validate" "desktop-file-validate not installed in $distro rootfs"
fi

metainfo=/usr/share/metainfo/com.sigilnest.launcher.metainfo.xml
if command -v appstreamcli >/dev/null 2>&1; then
    if appstreamcli validate --no-net "$metainfo" >/work/scripts/appstream-validate.log 2>&1; then
        emit PASS "appstreamcli-validate" "metainfo valid"
    else
        emit FAIL "appstreamcli-validate" "$(tr '\n' ' ' </work/scripts/appstream-validate.log | cut -c1-300)"
    fi
else
    emit SKIP "appstreamcli-validate" "appstreamcli not installed in $distro rootfs"
fi

if command -v rpmlint >/dev/null 2>&1; then
    rpmlint "$rpm_file" >/work/scripts/rpmlint.log 2>&1
    rc=$?
    summary_line="$(grep -E 'packages and [0-9]+ specfiles checked' /work/scripts/rpmlint.log | tail -n 1 | sed 's/^ *//')"
    if [[ "$rc" -eq 0 ]] && grep -q '0 errors' <<<"$summary_line"; then
        emit PASS "rpmlint" "${summary_line:-rpmlint exited 0}"
    else
        emit FAIL "rpmlint" "${summary_line:-rpmlint exited $rc}"
    fi
else
    emit SKIP "rpmlint" "rpmlint not installed in $distro rootfs"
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
if [[ "$rc" -eq 0 && "$rc2" -eq 0 && "$out" =~ ^SigilNest\ [0-9] && "$out" == "$out2" ]]; then
    emit PASS "version" "$out"
else
    emit FAIL "version" "rc=$rc/$rc2 version='$out' flag='$out2'"
fi
out="$("$bin" self-test 2>&1)"; rc=$?
if [[ "$rc" -eq 0 ]] && grep -q 'Rune self-test:' <<<"$out" && grep -q 'checks passed' <<<"$out"; then
    emit PASS "self-test" "$(grep 'Rune self-test:' <<<"$out" | tail -n 1)"
else
    emit FAIL "self-test" "rc=$rc output=$(tail -c 300 <<<"$out" | tr '\n' ' ')"
fi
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
if grep -Eiq '(access|refresh|session)[_-]?token|client_secret|Bearer[[:space:]]+[A-Za-z0-9._~+/-]{8,}|eyJ[A-Za-z0-9_-]{10,}\.' <<<"$out"; then
    emit FAIL "no-token-output" "token-like output detected in accounts status"
else
    emit PASS "no-token-output" "no token-like output in accounts status"
fi

data_home="${XDG_DATA_HOME:?}"
data_dir="$data_home/sigilnest"
mkdir -p "$data_dir"
printf 'synthetic-user-data\n' > "$data_dir/.sigilnest-test-marker"
if [[ -f "$data_dir/.sigilnest-test-marker" ]]; then
    emit PASS "user-data-created" "$data_dir/.sigilnest-test-marker"
else
    emit FAIL "user-data-created" "could not create synthetic user data"
fi
if rpm -qf "$data_dir/.sigilnest-test-marker" >/dev/null 2>&1; then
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
arch="${EXPECTED_ARCH:?}"
data_file=/work/tester-home/.local/share/sigilnest/.sigilnest-test-marker
marker_ok() { [[ -f "$data_file" ]] && grep -q '^synthetic-user-data$' "$data_file"; }
installed_evr() { rpm -q --qf '%{VERSION}-%{RELEASE}' sigilnest 2>/dev/null || true; }

# Ensure a clean start before exercising the upgrade chain.
if rpm -q sigilnest >/dev/null 2>&1; then
    dnf remove -y sigilnest >/work/scripts/lifecycle-preclean.log 2>&1 || true
fi

alpha3="sigilnest-0.1.0~alpha.3-1.${arch}.rpm"
alpha4="sigilnest-0.1.0~alpha.4-1.${arch}.rpm"
final="sigilnest-0.1.0-1.${arch}.rpm"

step_install() {
    local rpm="$1" want="$2" label="$3"
    if [[ ! -f "/work/upgrade/$rpm" ]]; then
        emit FAIL "$label" "package file missing: /work/upgrade/$rpm"
        return 1
    fi
    if (cd /work/upgrade && dnf --setopt=tsflags= install -y "./$rpm" >"/work/scripts/$label.log" 2>&1); then
        local got
        got="$(installed_evr)"
        if [[ "$got" == "$want" ]]; then
            emit PASS "$label" "installed $got"
            return 0
        fi
        emit FAIL "$label" "expected $want, installed $got"
        return 1
    fi
    emit FAIL "$label" "$(tail -n 3 "/work/scripts/$label.log" | tr '\n' ' ' | cut -c1-300)"
    return 1
}

step_upgrade() {
    local rpm="$1" want="$2" label="$3"
    if [[ ! -f "/work/upgrade/$rpm" ]]; then
        emit FAIL "$label" "package file missing: /work/upgrade/$rpm"
        return 1
    fi
    if (cd /work/upgrade && dnf --setopt=tsflags= upgrade -y "./$rpm" >"/work/scripts/$label.log" 2>&1); then
        local got
        got="$(installed_evr)"
        if [[ "$got" == "$want" ]]; then
            emit PASS "$label" "upgraded to $got"
            return 0
        fi
        emit FAIL "$label" "expected $want, installed $got"
        return 1
    fi
    emit FAIL "$label" "$(tail -n 3 "/work/scripts/$label.log" | tr '\n' ' ' | cut -c1-300)"
    return 1
}

step_install "$alpha3" "0.1.0~alpha.3-1" "install-alpha3"
step_upgrade "$alpha4" "0.1.0~alpha.4-1" "upgrade-alpha4"
step_upgrade "$final" "0.1.0-1" "upgrade-final"

# Reinstall the final version.
if [[ -f "/work/upgrade/$final" ]]; then
    if (cd /work/upgrade && dnf --setopt=tsflags= reinstall -y "./$final" >/work/scripts/reinstall.log 2>&1); then
        got="$(installed_evr)"
        verify_out="$(rpm -V sigilnest 2>&1)"
        if [[ "$got" == "0.1.0-1" && -z "$verify_out" ]]; then
            emit PASS "reinstall" "reinstalled $got; rpm -V clean"
        else
            emit FAIL "reinstall" "evr=$got rpm -V='$(tr '\n' ' ' <<<"$verify_out" | cut -c1-200)'"
        fi
    else
        emit FAIL "reinstall" "$(tail -n 3 /work/scripts/reinstall.log | tr '\n' ' ' | cut -c1-300)"
    fi
else
    emit FAIL "reinstall" "package file missing: $final"
fi

# Remove and confirm files are gone while XDG user data survives.
if dnf remove -y sigilnest >/work/scripts/remove.log 2>&1; then
    if rpm -q sigilnest >/dev/null 2>&1; then
        emit FAIL "remove" "package still installed"
    else
        emit PASS "remove" "package removed"
    fi
else
    emit FAIL "remove" "$(tail -n 3 /work/scripts/remove.log | tr '\n' ' ' | cut -c1-300)"
fi
if [[ ! -e /usr/bin/sigilnest && ! -e /usr/share/applications/com.sigilnest.launcher.desktop ]]; then
    emit PASS "remove-files" "package files removed"
else
    emit FAIL "remove-files" "package files remain after removal"
fi
if marker_ok; then
    emit PASS "remove-user-data" "XDG user data preserved across removal"
else
    emit FAIL "remove-user-data" "XDG user data missing after removal"
fi
exit 0
SCRIPT
}

for distro in fedora45 fedora44; do
    linux_info "distro" "$distro"
    if ! rootfs_fetch "$distro" >/dev/null 2>&1; then
        linux_fail "$distro:rootfs" "could not fetch rootfs image"
        continue
    fi
    rpm_ensure_writable_dirs "$distro"
    make_workdir "sigilnest-rpm-$distro"
    work="$WORKDIR"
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
    for name in "${upgrade_rpm_names[@]}"; do
        if [[ -f "$upgrade_dir/$name" ]]; then
            cp "$upgrade_dir/$name" "$work/upgrade/$name"
        fi
    done
    install_checks_script "$work/scripts/install-checks.sh"
    user_checks_script "$work/scripts/user-checks.sh"
    lifecycle_script "$work/scripts/lifecycle.sh"
    chmod 0755 "$work/scripts/"*.sh

    ensure_test_tools "$distro" "$work"

    # 1. Package metadata, install, files/modes, validators (uid 0).
    if ! rootfs_run "$distro" --work "$work" --no-repo \
        --env "RPM_FILE=/work/main/$artifact_base" \
        --env "EXPECTED_VERSION=$rpmversion" \
        --env "EXPECTED_RELEASE=$pkgrel" \
        --env "EXPECTED_ARCH=$rpmarch" \
        --env "DISTRO_NAME=$distro" \
        -- bash /work/scripts/install-checks.sh >"$work/scripts/install-run.log" 2>&1; then
        linux_warn "$distro:install-checks" "rootfs script exited non-zero; see results/log"
    fi
    parse_results "$distro" "$work/scripts/install-results.txt" "$work/scripts/install-run.log"

    # 2. Installed CLI as uid 1000 with isolated HOME/XDG from unrelated CWD.
    if ! rootfs_run "$distro" --uid 1000 --work "$work" --no-repo --chdir /work/empty-cwd \
        --env "HOME=/work/tester-home" \
        --env "XDG_DATA_HOME=/work/tester-home/.local/share" \
        --env "XDG_CONFIG_HOME=/work/tester-home/.config" \
        --env "XDG_CACHE_HOME=/work/tester-home/.cache" \
        --env "XDG_STATE_HOME=/work/tester-home/.local/state" \
        --env "TMPDIR=/work/tester-tmp" \
        -- bash /work/scripts/user-checks.sh >"$work/scripts/user-run.log" 2>&1; then
        linux_warn "$distro:user-checks" "rootfs script exited non-zero; see results/log"
    fi
    parse_results "$distro" "$work/scripts/user-results.txt" "$work/scripts/user-run.log"

    # 3. Upgrade ordering, reinstall, remove, user data preservation (uid 0).
    if ! rootfs_run "$distro" --work "$work" --no-repo \
        --env "EXPECTED_ARCH=$rpmarch" \
        -- bash /work/scripts/lifecycle.sh >"$work/scripts/lifecycle-run.log" 2>&1; then
        linux_warn "$distro:lifecycle" "rootfs script exited non-zero; see results/log"
    fi
    parse_results "$distro" "$work/scripts/lifecycle-results.txt" "$work/scripts/lifecycle-run.log"
done

linux_summary
