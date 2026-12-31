#!/usr/bin/env bash
# Verify the SigilNest .deb in clean Debian/Ubuntu rootfs environments.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/linux/common.sh
source "$script_dir/common.sh"
# shellcheck source=scripts/linux/lib/rootfs.sh
source "$script_dir/lib/rootfs.sh"

usage() {
    cat <<'EOF'
Usage: scripts/linux/test-deb.sh [--artifact <path>] [--distros "<names>"] [--help]

Options:
  --artifact <path>   .deb to test (default: newest matching artifact in dist/linux/out)
  --distros "<list>"  Space-separated rootfs names (default: debian12 ubuntu2204 ubuntu2404 ubuntu2604)
  --help              Show this help

Runs install, metadata/path/mode, unprivileged runtime, removal/purge data
preservation, and version upgrade ordering checks inside clean rootfs harness
instances. Output is [PASS]/[FAIL]/[SKIP] with a final summary; exits non-zero
when any check fails.
EOF
}

artifact=""
distros="debian12 ubuntu2204 ubuntu2404 ubuntu2604"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --artifact) artifact="$2"; shift 2 ;;
        --artifact=*) artifact="${1#*=}"; shift ;;
        --distros) distros="$2"; shift 2 ;;
        --distros=*) distros="${1#*=}"; shift ;;
        --help|-h) usage; exit 0 ;;
        *) linux_die "unknown argument" "$1 (use --help)" ;;
    esac
done

repo="$(linux_repo_root)"
arch="$(linux_arch)"
host_debarch="$(linux_deb_arch)"
out_dir="$(linux_out_dir)"

if [[ -z "$artifact" ]]; then
    default_artifact="$out_dir/sigilnest_$(linux_version_deb)_${host_debarch}.deb"
    if [[ -f "$default_artifact" ]]; then
        artifact="$default_artifact"
    else
        shopt -s nullglob
        matches=("$out_dir"/sigilnest_*_"${host_debarch}".deb)
        shopt -u nullglob
        if [[ "${#matches[@]}" -eq 1 ]]; then
            artifact="${matches[0]}"
        elif [[ "${#matches[@]}" -eq 0 ]]; then
            linux_die "artifact missing" "run scripts/linux/build-deb.sh --arch $arch first"
        else
            linux_die "multiple artifacts found" "specify --artifact (${matches[*]})"
        fi
    fi
fi
if [[ ! -f "$artifact" ]]; then
    linux_die "artifact missing" "$artifact"
fi
artifact="$(cd "$(dirname "$artifact")" && pwd)/$(basename "$artifact")"
artifact_base="$(basename "$artifact")"
if [[ ! "$artifact_base" =~ ^sigilnest_(.+)_(amd64|arm64)\.deb$ ]]; then
    linux_die "unexpected artifact name" "$artifact_base (expected sigilnest_<version>_<arch>.deb)"
fi
debversion="${BASH_REMATCH[1]}"
debarch="${BASH_REMATCH[2]}"
if [[ "$debarch" != "$host_debarch" ]]; then
    linux_die "architecture mismatch" "artifact is $debarch, host harness is $host_debarch"
fi

# Verify sibling checksum file if present.
sha="$(linux_sha256 "$artifact")"
checksum_file=""
for candidate in "$(dirname "$artifact")"/SigilNest-*-linux-*-SHA256SUMS.txt; do
    [[ -f "$candidate" ]] || continue
    if grep -q "  ${artifact_base}$" "$candidate"; then
        checksum_file="$candidate"
        break
    fi
done
if [[ -n "$checksum_file" ]]; then
    if grep -q "^${sha}  ${artifact_base}$" "$checksum_file"; then
        linux_pass "checksum" "sibling $(basename "$checksum_file") matches artifact sha256"
    else
        linux_fail "checksum" "sibling $(basename "$checksum_file") does not match artifact sha256"
    fi
else
    linux_skip "checksum" "no sibling SHA256SUMS entry for $artifact_base"
fi
linux_info "artifact" "$artifact ($(linux_file_size "$artifact") bytes, sha256 $sha)"

# Build three version-ordered packages for the upgrade test (package version is
# independent from the staged binary version; no Cargo rebuild is performed).
upgrade_src_versions=("0.1.0-alpha.3" "0.1.0-alpha.4" "0.1.0")
upgrade_deb_versions=()
upgrade_dir="$(mktemp -d "${TMPDIR:-/tmp}/sigilnest-deb-upgrade.XXXXXX")"
linux_cleanup_register "$upgrade_dir"
for v in "${upgrade_src_versions[@]}"; do
    if ! "$repo/scripts/linux/build-deb.sh" --arch "$arch" --output-dir "$upgrade_dir" --version "$v" \
        > "$upgrade_dir/build-$v.log" 2>&1; then
        linux_fail "build-upgrade-$v" "build-deb.sh --version $v failed (see log)"
        continue
    fi
    dv="${v/-/\~}"
    upgrade_deb_versions+=("$dv")
    if [[ -f "$upgrade_dir/sigilnest_${dv}_${debarch}.deb" ]]; then
        linux_pass "build-upgrade-$dv" "built sigilnest_${dv}_${debarch}.deb"
    else
        linux_fail "build-upgrade-$dv" "artifact missing after build"
    fi
done

# Scripts executed inside each rootfs. Results are written to a file so the
# host can feed them through the shared logging helpers.
scripts_dir="$(mktemp -d "${TMPDIR:-/tmp}/sigilnest-deb-scripts.XXXXXX")"
linux_cleanup_register "$scripts_dir"

cat > "$scripts_dir/root-checks.sh" <<'SCRIPT'
#!/bin/bash
set -uo pipefail
results=/work/scripts/root-results.txt
: > "$results"
emit() { printf '%s|%s|%s\n' "$1" "$2" "${3:-}" >> "$results"; }
deb="$(ls /work/main/sigilnest_*.deb | head -n 1)"
expected_version="${EXPECTED_DEBVERSION:?}"
expected_arch="${EXPECTED_DEBARCH:?}"
distro="${DISTRO_NAME:-unknown}"

if dpkg-query -W -f='${Status}' sigilnest 2>/dev/null | grep -q 'install ok installed'; then
    emit PASS "dpkg-installed" "package installed"
else
    emit FAIL "dpkg-installed" "package not installed"
fi
version="$(dpkg-query -W -f='${Version}' sigilnest 2>/dev/null || true)"
if [[ "$version" == "$expected_version" ]]; then
    emit PASS "package-version" "$version"
else
    emit FAIL "package-version" "expected $expected_version, got $version"
fi
pararch="$(dpkg-query -W -f='${Architecture}' sigilnest 2>/dev/null || true)"
if [[ "$pararch" == "$expected_arch" ]]; then
    emit PASS "package-arch" "$pararch"
else
    emit FAIL "package-arch" "expected $expected_arch, got $pararch"
fi
depends="$(dpkg-query -W -f='${Depends}' sigilnest 2>/dev/null || true)"
if [[ -n "$depends" && "$depends" == *libc6* ]]; then
    emit PASS "package-depends" "$depends"
else
    emit FAIL "package-depends" "missing/invalid Depends: '$depends'"
fi
if apt-get -o APT::Sandbox::User=root check >/tmp/apt-check.log 2>&1; then
    emit PASS "apt-check" "dependency graph consistent"
else
    emit FAIL "apt-check" "$(tail -n 3 /tmp/apt-check.log | tr '\n' ' ' | cut -c1-300)"
fi
audit="$(dpkg --audit 2>&1 || true)"
if [[ -z "$audit" ]]; then
    emit PASS "dpkg-audit" "no broken packages"
else
    emit FAIL "dpkg-audit" "$(tr '\n' ' ' <<<"$audit" | cut -c1-300)"
fi
for bin in sigilnest sigilnest-gui; do
    ldd_out="$(ldd "/usr/bin/$bin" 2>&1 || true)"
    if grep -q 'not found' <<<"$ldd_out"; then
        emit FAIL "ldd-$bin" "unresolved: $(grep 'not found' <<<"$ldd_out" | head -n 1)"
    else
        emit PASS "ldd-$bin" "all shared libraries resolved"
    fi
done
check_path() {
    local path="$1" want="$2"
    if [[ ! -f "$path" ]]; then
        emit FAIL "mode:$path" "missing"
        return
    fi
    local mode owner
    mode="$(stat -c '%a' "$path")"
    owner="$(stat -c '%U:%G' "$path")"
    if [[ "$mode" == "$want" && "$owner" == "root:root" ]]; then
        emit PASS "mode:$path" "mode $mode owner $owner"
    else
        emit FAIL "mode:$path" "mode $mode owner $owner (expected $want root:root)"
    fi
}
check_path /usr/bin/sigilnest 755
check_path /usr/bin/sigilnest-gui 755
check_path /usr/share/applications/com.sigilnest.launcher.desktop 644
check_path /usr/share/metainfo/com.sigilnest.launcher.metainfo.xml 644
check_path /usr/share/icons/hicolor/scalable/apps/com.sigilnest.launcher.svg 644
check_path /usr/share/doc/sigilnest/LICENSE 644
check_path /usr/share/doc/sigilnest/THIRD-PARTY.md 644
check_path /usr/share/doc/sigilnest/copyright 644
check_path /usr/share/doc/sigilnest/changelog.gz 644
check_path /usr/share/man/man1/sigilnest.1.gz 644
check_path /usr/share/man/man1/sigilnest-gui.1.gz 644
check_path /usr/share/lintian/overrides/sigilnest 644
if compgen -G "/usr/share/icons/hicolor/*/apps/com.sigilnest.launcher.png" >/dev/null; then
    png_ok=1
    png_count=0
    for png in /usr/share/icons/hicolor/*/apps/com.sigilnest.launcher.png; do
        png_count=$((png_count + 1))
        [[ "$(stat -c '%a' "$png")" == "644" && "$(stat -c '%U:%G' "$png")" == "root:root" ]] || png_ok=0
    done
    if [[ "$png_ok" -eq 1 ]]; then
        emit PASS "mode:icons-png" "$png_count PNG icons mode 644 owner root:root"
    else
        emit FAIL "mode:icons-png" "PNG icon mode/ownership mismatch"
    fi
else
    emit FAIL "mode:icons-png" "no hicolor PNG icons installed"
fi
bad_owner=0
outside_usr=0
while IFS= read -r p; do
    [[ -z "$p" ]] && continue
    # dpkg records the archive root directory as "/."; ignore it.
    [[ "$p" == / || "$p" == /. || "$p" == /usr || "$p" == /usr/* ]] || outside_usr=1
    if [[ -f "$p" ]]; then
        [[ "$(stat -c '%U:%G' "$p")" == "root:root" ]] || bad_owner=1
    fi
done < <(dpkg -L sigilnest 2>/dev/null)
if [[ "$bad_owner" -eq 0 ]]; then
    emit PASS "ownership-all" "all package files owned root:root"
else
    emit FAIL "ownership-all" "non-root file ownership in package"
fi
if [[ "$outside_usr" -eq 0 ]]; then
    emit PASS "fhs-usr-only" "all package paths under /usr"
else
    emit FAIL "fhs-usr-only" "package installs paths outside /usr"
fi
conffiles="$(dpkg-query -W -f='${Conffiles}' sigilnest 2>/dev/null || true)"
if [[ -z "$conffiles" ]]; then
    emit PASS "no-conffiles" "package has no conffiles"
else
    emit FAIL "no-conffiles" "unexpected conffiles: $conffiles"
fi
ctrl="$(mktemp -d /tmp/sigilnest-ctrl.XXXXXX)"
dpkg-deb -e "$deb" "$ctrl"
ctrl_files="$(cd "$ctrl" && find . -mindepth 1 -maxdepth 1 -printf '%f\n' | LC_ALL=C sort | tr '\n' ' ' | sed 's/[[:space:]]*$//')"
if [[ "$ctrl_files" == "control md5sums" ]]; then
    emit PASS "control-archive" "only control and md5sums"
else
    emit FAIL "control-archive" "unexpected control files: $ctrl_files"
fi
for bad in conffiles preinst postinst prerm postrm config triggers; do
    if [[ -e "$ctrl/$bad" ]]; then
        emit FAIL "no-$bad" "unexpected $bad in control archive"
    fi
done
rm -rf "$ctrl"
check_field() {
    local field="$1" want="$2" actual
    actual="$(dpkg-deb -f "$deb" "$field" 2>/dev/null || true)"
    if [[ "$actual" == "$want" ]]; then
        emit PASS "control-$field" "$actual"
    else
        emit FAIL "control-$field" "expected '$want', got '$actual'"
    fi
}
check_field Package "sigilnest"
check_field Maintainer "SigilNest Contributors <sigilnest@users.noreply.github.com>"
check_field Section "games"
check_field Priority "optional"
check_field Homepage "https://sigilnest.com"
desktop=/usr/share/applications/com.sigilnest.launcher.desktop
if command -v desktop-file-validate >/dev/null 2>&1; then
    if desktop-file-validate "$desktop" >/tmp/desktop-validate.log 2>&1; then
        emit PASS "desktop-file-validate" "desktop entry valid"
    else
        emit FAIL "desktop-file-validate" "$(tr '\n' ' ' </tmp/desktop-validate.log | cut -c1-300)"
    fi
else
    emit SKIP "desktop-file-validate" "not installed in $distro rootfs"
fi
metainfo=/usr/share/metainfo/com.sigilnest.launcher.metainfo.xml
if command -v appstreamcli >/dev/null 2>&1; then
    if appstreamcli validate --no-net "$metainfo" >/tmp/appstream-validate.log 2>&1; then
        emit PASS "appstreamcli-validate" "metainfo valid"
    else
        emit FAIL "appstreamcli-validate" "$(tr '\n' ' ' </tmp/appstream-validate.log | cut -c1-300)"
    fi
else
    emit SKIP "appstreamcli-validate" "not installed in $distro rootfs"
fi
SCRIPT

cat > "$scripts_dir/user-checks.sh" <<'SCRIPT'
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
if dpkg-query -S "$data_dir/.sigilnest-test-marker" >/dev/null 2>&1; then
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
SCRIPT

cat > "$scripts_dir/lifecycle.sh" <<'SCRIPT'
#!/bin/bash
set -uo pipefail
results=/work/scripts/lifecycle-results.txt
: > "$results"
emit() { printf '%s|%s|%s\n' "$1" "$2" "${3:-}" >> "$results"; }
data_file=/work/tester-home/.local/share/sigilnest/.sigilnest-test-marker
marker_ok() { [[ -f "$data_file" ]] && grep -q '^synthetic-user-data$' "$data_file"; }
if apt-get -o APT::Sandbox::User=root remove -y sigilnest >/tmp/lifecycle-remove.log 2>&1; then
    if dpkg-query -W -f='${Status}' sigilnest 2>/dev/null | grep -q 'install ok installed'; then
        emit FAIL "remove" "package still installed"
    else
        emit PASS "remove" "package removed"
    fi
else
    emit FAIL "remove" "$(tail -n 3 /tmp/lifecycle-remove.log | tr '\n' ' ' | cut -c1-300)"
fi
if [[ ! -e /usr/bin/sigilnest ]]; then
    emit PASS "remove-binary" "/usr/bin/sigilnest removed"
else
    emit FAIL "remove-binary" "binary still present after remove"
fi
if marker_ok; then
    emit PASS "remove-user-data" "XDG user data preserved across remove"
else
    emit FAIL "remove-user-data" "XDG user data missing after remove"
fi
if (cd /work/main && apt-get -o APT::Sandbox::User=root install -y --no-install-recommends ./sigilnest_*.deb >/tmp/lifecycle-reinstall.log 2>&1); then
    if dpkg-query -W -f='${Status}' sigilnest 2>/dev/null | grep -q 'install ok installed'; then
        emit PASS "reinstall" "package reinstalled"
    else
        emit FAIL "reinstall" "package not installed after reinstall"
    fi
else
    emit FAIL "reinstall" "$(tail -n 3 /tmp/lifecycle-reinstall.log | tr '\n' ' ' | cut -c1-300)"
fi
if apt-get -o APT::Sandbox::User=root purge -y sigilnest >/tmp/lifecycle-purge.log 2>&1; then
    if dpkg-query -W -f='${Status}' sigilnest 2>/dev/null | grep -q 'install ok installed'; then
        emit FAIL "purge" "package still installed"
    else
        emit PASS "purge" "package purged"
    fi
else
    emit FAIL "purge" "$(tail -n 3 /tmp/lifecycle-purge.log | tr '\n' ' ' | cut -c1-300)"
fi
if [[ ! -e /usr/bin/sigilnest && ! -e /usr/share/applications/com.sigilnest.launcher.desktop ]]; then
    emit PASS "purge-files" "package files removed"
else
    emit FAIL "purge-files" "package files remain after purge"
fi
if marker_ok; then
    emit PASS "purge-user-data" "XDG user data preserved across purge"
else
    emit FAIL "purge-user-data" "XDG user data missing after purge"
fi
SCRIPT

cat > "$scripts_dir/upgrade.sh" <<'SCRIPT'
#!/bin/bash
set -uo pipefail
results=/work/scripts/upgrade-results.txt
: > "$results"
emit() { printf '%s|%s|%s\n' "$1" "$2" "${3:-}" >> "$results"; }
debarch="${EXPECTED_DEBARCH:?}"
data_file=/work/tester-home/.local/share/sigilnest/.sigilnest-test-marker
marker_ok() { [[ -f "$data_file" ]] && grep -q '^synthetic-user-data$' "$data_file"; }
apt_opts=(-o APT::Sandbox::User=root)
if dpkg --compare-versions "0.1.0~alpha.3" lt "0.1.0~alpha.4" \
    && dpkg --compare-versions "0.1.0~alpha.4" lt "0.1.0" \
    && dpkg --compare-versions "0.1.0~alpha.3" lt "0.1.0"; then
    emit PASS "version-ordering" "0.1.0~alpha.3 < 0.1.0~alpha.4 < 0.1.0"
else
    emit FAIL "version-ordering" "dpkg version ordering incorrect"
fi
apt-get "${apt_opts[@]}" purge -y sigilnest >/tmp/upgrade-clean.log 2>&1 || true
for v in "0.1.0~alpha.3" "0.1.0~alpha.4" "0.1.0"; do
    deb="/work/upgrade/sigilnest_${v}_${debarch}.deb"
    if [[ ! -f "$deb" ]]; then
        emit FAIL "upgrade-$v" "package file missing: $deb"
        continue
    fi
    if (cd /work/upgrade && apt-get "${apt_opts[@]}" install -y --no-install-recommends "./sigilnest_${v}_${debarch}.deb" >/tmp/upgrade-install.log 2>&1); then
        installed="$(dpkg-query -W -f='${Version}' sigilnest 2>/dev/null || true)"
        if [[ "$installed" == "$v" ]]; then
            emit PASS "upgrade-$v" "installed version $installed"
        else
            emit FAIL "upgrade-$v" "expected $v, installed $installed"
        fi
    else
        emit FAIL "upgrade-$v" "$(tail -n 3 /tmp/upgrade-install.log | tr '\n' ' ' | cut -c1-300)"
    fi
done
if (cd /work/upgrade && apt-get "${apt_opts[@]}" install -y --no-install-recommends --reinstall "./sigilnest_0.1.0_${debarch}.deb" >/tmp/upgrade-reinstall.log 2>&1); then
    emit PASS "reinstall-same-version" "reinstalled 0.1.0"
else
    emit FAIL "reinstall-same-version" "$(tail -n 3 /tmp/upgrade-reinstall.log | tr '\n' ' ' | cut -c1-300)"
fi
apt-get "${apt_opts[@]}" remove -y sigilnest >/tmp/upgrade-remove.log 2>&1 || true
if ! dpkg-query -W -f='${Status}' sigilnest 2>/dev/null | grep -q 'install ok installed'; then
    emit PASS "upgrade-remove" "package removed after upgrade sequence"
else
    emit FAIL "upgrade-remove" "package still installed after remove"
fi
if marker_ok; then
    emit PASS "upgrade-user-data" "XDG user data preserved after upgrade/remove"
else
    emit FAIL "upgrade-user-data" "XDG user data missing after upgrade/remove"
fi
apt-get "${apt_opts[@]}" purge -y sigilnest >/tmp/upgrade-purge.log 2>&1 || true
if ! dpkg-query -W -f='${Status}' sigilnest 2>/dev/null | grep -q 'install ok installed' && marker_ok; then
    emit PASS "upgrade-purge" "purged; XDG user data preserved"
else
    emit FAIL "upgrade-purge" "purge state or user data check failed"
fi
SCRIPT
chmod 0755 "$scripts_dir"/*.sh

consume_results() {
    local distro="$1" file="$2" log="$3"
    if [[ ! -s "$file" ]]; then
        linux_fail "$distro:checks" "no check results produced (see $log)"
        return 0
    fi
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

for distro in $distros; do
    linux_info "distro" "$distro"
    if ! rootfs_fetch "$distro" >/dev/null 2>&1; then
        linux_fail "$distro:rootfs" "could not fetch rootfs image"
        continue
    fi
    work="$(mktemp -d "${TMPDIR:-/tmp}/sigilnest-deb-$distro.XXXXXX")"
    linux_cleanup_register "$work"
    mkdir -p "$work/main" "$work/upgrade" "$work/scripts" "$work/empty-cwd" "$work/tester-home" "$work/tester-tmp"
    cp "$artifact" "$work/main/$artifact_base"
    for v in "${upgrade_deb_versions[@]}"; do
        if [[ -f "$upgrade_dir/sigilnest_${v}_${debarch}.deb" ]]; then
            cp "$upgrade_dir/sigilnest_${v}_${debarch}.deb" "$work/upgrade/"
        fi
    done
    cp "$scripts_dir"/*.sh "$work/scripts/"
    chmod 0755 "$work/scripts"/*.sh

    if ! rootfs_run "$distro" --work "$work" --no-repo -- bash -c '
        set -euo pipefail
        export DEBIAN_FRONTEND=noninteractive
        dpkg --purge sigilnest >/dev/null 2>&1 || true
        rm -rf /home/tester/.local /home/tester/.config /home/tester/.cache
        # fontconfig-config postinst chowns this directory to root:staff, which
        # is unmapped in the unprivileged rootfs; pre-creating it skips chown.
        mkdir -p /usr/local/share/fonts
        # Official Ubuntu Docker images exclude docs/man from dpkg extraction;
        # remove that image-local exclude so installed paths can be verified.
        rm -f /etc/dpkg/dpkg.cfg.d/excludes
        apt-get -o APT::Sandbox::User=root update -qq
        cd /work/main
        apt-get -o APT::Sandbox::User=root install -y --no-install-recommends ./sigilnest_*.deb
    ' >"$work/apt-install.log" 2>&1; then
        linux_fail "$distro:install" "apt-get install failed: $(tail -n 4 "$work/apt-install.log" | tr '\n' ' ' | cut -c1-400)"
        rootfs_run "$distro" --work "$work" --no-repo -- bash -c 'dpkg --purge sigilnest >/dev/null 2>&1 || true' >/dev/null 2>&1 || true
        continue
    fi
    linux_pass "$distro:install" "apt-get install --no-install-recommends ./sigilnest_*.deb succeeded"

    rootfs_run "$distro" --work "$work" --no-repo \
        --env "EXPECTED_DEBVERSION=$debversion" \
        --env "EXPECTED_DEBARCH=$debarch" \
        --env "DISTRO_NAME=$distro" \
        -- bash /work/scripts/root-checks.sh >"$work/root-checks.log" 2>&1 || true
    consume_results "$distro" "$work/scripts/root-results.txt" "$work/root-checks.log"

    rootfs_run "$distro" --uid 1000 --work "$work" --no-repo --chdir /work/empty-cwd \
        --env "HOME=/work/tester-home" \
        --env "XDG_CONFIG_HOME=/work/tester-home/.config" \
        --env "XDG_DATA_HOME=/work/tester-home/.local/share" \
        --env "XDG_CACHE_HOME=/work/tester-home/.cache" \
        --env "XDG_STATE_HOME=/work/tester-home/.local/state" \
        --env "TMPDIR=/work/tester-tmp" \
        --env "DISTRO_NAME=$distro" \
        -- bash /work/scripts/user-checks.sh >"$work/user-checks.log" 2>&1 || true
    consume_results "$distro" "$work/scripts/user-results.txt" "$work/user-checks.log"

    rootfs_run "$distro" --work "$work" --no-repo \
        --env "DISTRO_NAME=$distro" \
        -- bash /work/scripts/lifecycle.sh >"$work/lifecycle.log" 2>&1 || true
    consume_results "$distro" "$work/scripts/lifecycle-results.txt" "$work/lifecycle.log"

    rootfs_run "$distro" --work "$work" --no-repo \
        --env "EXPECTED_DEBARCH=$debarch" \
        --env "DISTRO_NAME=$distro" \
        -- bash /work/scripts/upgrade.sh >"$work/upgrade.log" 2>&1 || true
    consume_results "$distro" "$work/scripts/upgrade-results.txt" "$work/upgrade.log"

    rootfs_run "$distro" --work "$work" --no-repo -- bash -c 'dpkg --purge sigilnest >/dev/null 2>&1 || true' >/dev/null 2>&1 || true
done

linux_summary
