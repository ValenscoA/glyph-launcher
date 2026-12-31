#!/usr/bin/env bash
# Verify a built SigilNest portable Linux tar.gz archive.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/linux/common.sh
source "$script_dir/common.sh"

usage() {
    cat <<'EOF'
Usage: scripts/linux/test-portable.sh [--artifact <path>] [--arch <x86_64|aarch64|host>] [--help]

Verifies archive checksums, layout, permissions, ELF architecture, absence of
developer paths/RPATHs, normal-mode CLI behavior with isolated HOME/XDG,
read-only application directory behavior, user-data preservation and portable
mode (portable.marker -> <exe-dir>/data). When --artifact is omitted, the
archive is built with scripts/linux/build-portable.sh.

Options:
  --artifact <path>  Test an already built tar.gz
  --arch <arch>      Architecture passed to the build when --artifact is omitted
  --help             Show this help
EOF
}

artifact=""
arch_arg=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --artifact) artifact="$2"; shift 2 ;;
        --artifact=*) artifact="${1#*=}"; shift ;;
        --arch) arch_arg="$2"; shift 2 ;;
        --arch=*) arch_arg="${1#*=}"; shift ;;
        --help|-h) usage; exit 0 ;;
        *) linux_die "unknown argument" "$1 (use --help)" ;;
    esac
done

repo="$(linux_repo_root)"
if [[ -z "$artifact" ]]; then
    build_args=()
    if [[ -n "$arch_arg" && "$arch_arg" != "host" ]]; then
        build_args=(--arch "$arch_arg")
    fi
    artifact="$("$repo/scripts/linux/build-portable.sh" "${build_args[@]}" | tail -n 1)"
fi
if [[ ! -f "$artifact" ]]; then
    linux_die "artifact missing" "$artifact"
fi

base="$(basename "$artifact")"
if [[ ! "$base" =~ ^SigilNest-(.+)-linux-(x86_64|aarch64)\.tar\.gz$ ]]; then
    linux_die "unexpected artifact name" "$base"
fi
version="${BASH_REMATCH[1]}"
arch="${BASH_REMATCH[2]}"
if [[ -n "$arch_arg" && "$arch_arg" != "host" ]]; then
    expected_arch="$(SIGILNEST_ARCH="$arch_arg" linux_arch)"
    if [[ "$arch" != "$expected_arch" ]]; then
        linux_die "architecture mismatch" "artifact is $arch but --arch requested $expected_arch"
    fi
fi
archive_name="SigilNest-${version}-linux-${arch}"
sibling="${artifact%.tar.gz}-SHA256SUMS.txt"
linux_info "artifact" "$artifact (version=$version arch=$arch)"

# linux_workdir registers an EXIT cleanup trap; call it in this shell (not in a
# command-substitution subshell) so the directory survives until script exit.
_work_pointer="$(mktemp "${TMPDIR:-/tmp}/sigilnest-test-portable-pointer.XXXXXX")"
linux_workdir "sigilnest-test-portable" > "$_work_pointer"
work="$(cat "$_work_pointer")"
rm -f -- "$_work_pointer"

# ---------------------------------------------------------------------------
# Archive checksum and listing
# ---------------------------------------------------------------------------
if [[ -f "$sibling" ]]; then
    checksum_matches="$(awk -v f="$base" '$2 == f { print $1 }' "$sibling")"
    checksum_count="$(printf '%s\n' "$checksum_matches" | grep -c . || true)"
    if [[ "$checksum_count" -eq 1 ]] \
        && [[ "$checksum_matches" =~ ^[0-9a-f]{64}$ ]] \
        && [[ "$checksum_matches" == "$(linux_sha256 "$artifact")" ]]; then
        linux_pass "archive checksum" "sibling $base checksum matches"
    elif [[ "$checksum_count" -eq 0 ]]; then
        linux_fail "archive checksum" "sibling checksum file has no entry for $base"
    elif [[ "$checksum_count" -gt 1 ]]; then
        linux_fail "archive checksum" "sibling checksum file has duplicate entries for $base"
    else
        linux_fail "archive checksum" "sibling checksum mismatch or malformed for $base"
    fi
else
    linux_fail "archive checksum" "missing sibling checksum file $(basename "$sibling")"
fi

tar -tzf "$artifact" > "$work/archive-entries.txt"
tar -tvzf "$artifact" > "$work/archive-list.txt"

top_level="$(cut -d/ -f1 "$work/archive-entries.txt" | LC_ALL=C sort -u)"
if [[ "$top_level" == "$archive_name" ]]; then
    linux_pass "archive root" "single top-level directory $archive_name"
else
    linux_fail "archive root" "unexpected top-level entries"
fi

if grep -Eq '(^/|(^|/)\.\.(/|$))' "$work/archive-entries.txt"; then
    linux_fail "archive paths" "absolute or parent-relative entry found"
else
    linux_pass "archive paths" "all entries are relative without '..'"
fi

# Extract to a path with spaces and Unicode.
extract_base="$work/Extract Dir Ünicode 测试"
mkdir -p "$extract_base"
if tar -xzf "$artifact" -C "$extract_base"; then
    linux_pass "archive extraction" "extracted to path with spaces and Unicode"
else
    linux_fail "archive extraction" "tar -xzf failed"
fi
root="$extract_base/$archive_name"
if [[ ! -d "$root" ]]; then
    linux_die "extracted root missing" "$archive_name"
fi

if (cd "$root" && sha256sum -c SHA256SUMS >/dev/null 2>&1); then
    linux_pass "internal SHA256SUMS" "all files verify"
else
    linux_fail "internal SHA256SUMS" "sha256sum -c failed"
fi

# Internal checksums must cover every archive file except SHA256SUMS itself.
archive_files="$(tar -tzf "$artifact" | grep -v '/$' | sed "s|^${archive_name}/||" | LC_ALL=C sort)"
expected_sums="$(printf '%s\n' "$archive_files" | grep -vx 'SHA256SUMS' | LC_ALL=C sort)"
sums_files="$(awk '{ sub(/^[0-9a-f]+  /, ""); print }' "$root/SHA256SUMS" | LC_ALL=C sort)"
if [[ -n "$archive_files" ]] \
    && printf '%s\n' "$archive_files" | grep -qx 'SHA256SUMS' \
    && [[ "$expected_sums" == "$sums_files" ]] \
    && ! printf '%s\n' "$sums_files" | grep -qx 'SHA256SUMS'; then
    linux_pass "SHA256SUMS coverage" "every file except SHA256SUMS is listed"
else
    linux_fail "SHA256SUMS coverage" "checksum list does not match archive files"
fi

# Expected files.
missing=()
for rel in \
    usr/bin/sigilnest \
    usr/share/applications/com.sigilnest.launcher.desktop \
    usr/share/metainfo/com.sigilnest.launcher.metainfo.xml \
    usr/share/icons/hicolor/scalable/apps/com.sigilnest.launcher.svg \
    usr/share/doc/sigilnest/LICENSE \
    usr/share/doc/sigilnest/THIRD-PARTY.md \
    LICENSE \
    THIRD-PARTY.md \
    build-info.txt \
    README.md \
    SHA256SUMS; do
    [[ -f "$root/$rel" ]] || missing+=("$rel")
done
if [[ ! -f "$root/docs/LINUX.md" && ! -f "$root/docs/README.md" ]]; then
    missing+=("docs/LINUX.md or docs/README.md")
fi
if [[ -z "$(find "$root/usr/share/icons/hicolor" -type f -path '*/apps/com.sigilnest.launcher.png' -print -quit 2>/dev/null)" ]]; then
    missing+=("usr/share/icons/hicolor/<N>x<N>/apps/com.sigilnest.launcher.png")
fi
if [[ ${#missing[@]} -eq 0 ]]; then
    linux_pass "expected files" "layout contains binaries, desktop assets, notices, docs and metadata"
else
    linux_fail "expected files" "missing: ${missing[*]}"
fi

if [[ -f "$root/usr/bin/sigilnest-gui" ]]; then
    linux_pass "gui binary" "usr/bin/sigilnest-gui present"
else
    linux_skip "gui binary" "usr/bin/sigilnest-gui not included in this build"
fi

# Permissions: tar listing and extracted tree.
perms_ok=1
perms_detail=""
if grep -Eq '^-rwxr-xr-x[[:space:]].*usr/bin/sigilnest$' "$work/archive-list.txt"; then
    :
else
    perms_ok=0; perms_detail+="archive tar mode for sigilnest; "
fi
if [[ "$(stat -c '%a' "$root/usr/bin/sigilnest")" != "755" ]]; then
    perms_ok=0; perms_detail+="sigilnest mode $(stat -c '%a' "$root/usr/bin/sigilnest"); "
fi
if [[ -f "$root/usr/bin/sigilnest-gui" ]]; then
    if ! grep -Eq '^-rwxr-xr-x[[:space:]].*usr/bin/sigilnest-gui$' "$work/archive-list.txt"; then
        perms_ok=0; perms_detail+="archive tar mode for sigilnest-gui; "
    fi
    if [[ "$(stat -c '%a' "$root/usr/bin/sigilnest-gui")" != "755" ]]; then
        perms_ok=0; perms_detail+="sigilnest-gui mode; "
    fi
fi
while IFS= read -r rel; do
    [[ -n "$rel" ]] || continue
    mode="$(stat -c '%a' "$root/$rel")"
    if [[ "$mode" != "644" ]]; then
        perms_ok=0; perms_detail+="$rel mode $mode; "
    fi
done < <(printf '%s\n' LICENSE THIRD-PARTY.md build-info.txt README.md SHA256SUMS \
    usr/share/applications/com.sigilnest.launcher.desktop \
    usr/share/metainfo/com.sigilnest.launcher.metainfo.xml \
    usr/share/icons/hicolor/scalable/apps/com.sigilnest.launcher.svg)
if [[ "$perms_ok" -eq 1 ]]; then
    linux_pass "archive permissions" "binaries 0755, metadata and docs 0644"
else
    linux_fail "archive permissions" "${perms_detail%; }"
fi

# Build info consistency.
if grep -qx "version=${version}" "$root/build-info.txt" \
    && grep -qx "arch=${arch}" "$root/build-info.txt" \
    && grep -q '^# Portable archive:' "$root/build-info.txt"; then
    linux_pass "build-info" "version, arch and portable note present"
else
    linux_fail "build-info" "version/arch/note mismatch in build-info.txt"
fi

# Portable README documentation.
if grep -qi 'keyring' "$root/README.md" \
    && grep -q 'portable\.marker' "$root/README.md" \
    && grep -q 'sigilnest-portable-v1' "$root/README.md" \
    && grep -q -- '--portable' "$root/README.md"; then
    linux_pass "portable README" "documents relocatable files, portable.marker/--portable and OS keyring"
else
    linux_fail "portable README" "missing portable mode or keyring documentation"
fi

# No absolute developer paths in shipped text files (grep -I skips binaries).
dev_hits="$(grep -rIl -E '(/home/[A-Za-z0-9._-]+|/Users/[A-Za-z0-9._-]+|/root/[A-Za-z0-9._-]+)' "$root" 2>/dev/null || true)"
if [[ -n "${HOME:-}" ]]; then
    home_hits="$(grep -rIlF "$HOME" "$root" 2>/dev/null || true)"
    if [[ -n "$home_hits" ]]; then
        dev_hits="${dev_hits}${dev_hits:+$'\n'}${home_hits}"
    fi
fi
if [[ -n "$dev_hits" ]]; then
    rel_list=""
    while IFS= read -r hit; do
        [[ -n "$hit" ]] || continue
        rel_list+=" ${hit#"$root"/}"
    done <<< "$(printf '%s\n' "$dev_hits" | LC_ALL=C sort -u)"
    linux_fail "developer paths" "shipped text files contain absolute paths:${rel_list}"
else
    linux_pass "developer paths" "no absolute developer paths in shipped text files"
fi

# ELF architecture and RPATH/RUNPATH checks.
machine_for() {
    readelf -h "$1" 2>/dev/null | awk -F: '/Machine:/ { sub(/^[ \t]+/, "", $2); print $2; exit }'
}
elf_ok=1
elf_detail=""
rpath_ok=1
rpath_detail=""
for bin_rel in usr/bin/sigilnest usr/bin/sigilnest-gui; do
    bin_path="$root/$bin_rel"
    [[ -f "$bin_path" ]] || continue
    if ! readelf -h "$bin_path" >/dev/null 2>&1; then
        elf_ok=0; elf_detail+="$bin_rel is not an ELF binary; "
        continue
    fi
    machine="$(machine_for "$bin_path")"
    case "${arch}:${machine}" in
        x86_64:"Advanced Micro Devices X86-64"|x86_64:"AMD x86-64") ;;
        aarch64:"AArch64"|aarch64:"ARM AArch64") ;;
        *) elf_ok=0; elf_detail+="$bin_rel machine '$machine' != $arch; " ;;
    esac
    dynamic="$(readelf -d "$bin_path" 2>/dev/null || true)"
    if printf '%s\n' "$dynamic" | grep -qE '\((RPATH|RUNPATH)\)'; then
        rpath_line="$(printf '%s\n' "$dynamic" | grep -E '\((RPATH|RUNPATH)\)')"
        bad_rpath=0
        if printf '%s\n' "$rpath_line" | grep -qF "$repo"; then bad_rpath=1; fi
        if [[ -n "${HOME:-}" ]] && printf '%s\n' "$rpath_line" | grep -qF "$HOME"; then bad_rpath=1; fi
        if printf '%s\n' "$rpath_line" | grep -qE '(/home/|/Users/|target/)'; then bad_rpath=1; fi
        if [[ "$bad_rpath" -eq 1 ]]; then
            rpath_ok=0; rpath_detail+="$bin_rel has developer RPATH/RUNPATH; "
        fi
    fi
done
if [[ "$elf_ok" -eq 1 ]]; then
    linux_pass "ELF architecture" "binaries match $arch"
else
    linux_fail "ELF architecture" "${elf_detail%; }"
fi
if [[ "$rpath_ok" -eq 1 ]]; then
    linux_pass "RPATH/RUNPATH" "no developer-directory RPATH/RUNPATH"
else
    linux_fail "RPATH/RUNPATH" "${rpath_detail%; }"
fi

# ---------------------------------------------------------------------------
# Helpers for runtime tests
# ---------------------------------------------------------------------------
new_iso() {
    local dir="$1"
    mkdir -p "$dir/home" "$dir/xdg-data" "$dir/xdg-config" "$dir/xdg-cache" "$dir/xdg-state" "$dir/runtime"
    chmod 0700 "$dir/runtime"
}

iso_user_dirs_empty() {
    local dir="$1"
    [[ -z "$(find "$dir/home" "$dir/xdg-data" "$dir/xdg-config" "$dir/xdg-cache" "$dir/xdg-state" -mindepth 1 -print -quit 2>/dev/null)" ]]
}

RUN_OUT=""
RUN_RC=0
run_bin() {
    local bin="$1" cwd="$2" iso="$3"
    shift 3
    RUN_OUT=""
    RUN_RC=0
    if RUN_OUT="$(cd "$cwd" && env \
        -u SIGILNEST_DATA_DIR -u GLYPH_DATA_DIR \
        -u SIGILNEST_RUNE_DIR -u GLYPH_RUNE_DIR \
        -u SIGILNEST_KEYRING_TEST_DIR -u GLYPH_KEYRING_TEST_DIR \
        HOME="$iso/home" \
        XDG_DATA_HOME="$iso/xdg-data" \
        XDG_CONFIG_HOME="$iso/xdg-config" \
        XDG_CACHE_HOME="$iso/xdg-cache" \
        XDG_STATE_HOME="$iso/xdg-state" \
        XDG_RUNTIME_DIR="$iso/runtime" \
        SIGILNEST_LOG=error \
        "$bin" "$@" 2>&1)"; then
        RUN_RC=0
    else
        RUN_RC=$?
    fi
}

manifest_tree() {
    find "$1" -printf '%P|%y|%m|%s|%T@\n' | LC_ALL=C sort
}

file_digests() {
    local dir="$1"
    shift
    (
        cd "$dir"
        find . -type f "$@" -print0 | LC_ALL=C sort -z | while IFS= read -r -d '' f; do
            printf '%s  %s\n' "$(linux_sha256 "$f")" "$f"
        done
    )
}

unrelated_cwd="$work/unrelated cwd"
mkdir -p "$unrelated_cwd"
bin="$root/usr/bin/sigilnest"

# Baseline manifest before any runtime test.
manifest_before="$(manifest_tree "$root")"

# ---------------------------------------------------------------------------
# Normal mode: isolated HOME/XDG, explicit --data-dir, sentinel preservation
# ---------------------------------------------------------------------------
data_dir="$work/user data 数据"
mkdir -p "$data_dir/keep"
sentinel_value="sigilnest-sentinel-$$-$(date +%s)"
printf '%s\n' "$sentinel_value" > "$data_dir/sentinel.txt"
printf '%s\n' 'nested-sentinel-value' > "$data_dir/keep/inner.txt"
iso_normal="$work/iso-normal"
new_iso "$iso_normal"

# --help
run_bin "$bin" "$unrelated_cwd" "$iso_normal" --data-dir "$data_dir" --help
if [[ "$RUN_RC" -eq 0 ]] && [[ "$RUN_OUT" == *"Usage: sigilnest"* ]] && [[ "$RUN_OUT" == *"self-test"* ]]; then
    linux_pass "cli --help" "usage shown from unrelated CWD"
else
    linux_fail "cli --help" "exit=$RUN_RC or missing usage text"
fi

# version
run_bin "$bin" "$unrelated_cwd" "$iso_normal" --data-dir "$data_dir" version
if [[ "$RUN_RC" -eq 0 ]] && [[ "$RUN_OUT" == *"SigilNest ${version}"* ]]; then
    linux_pass "cli version" "reports SigilNest ${version}"
else
    linux_fail "cli version" "exit=$RUN_RC output did not match SigilNest ${version}"
fi

# self-test
run_bin "$bin" "$unrelated_cwd" "$iso_normal" --data-dir "$data_dir" self-test
if [[ "$RUN_RC" -eq 0 ]] && [[ "$RUN_OUT" == *"Rune self-test:"* ]] && [[ "$RUN_OUT" == *"checks passed"* ]]; then
    linux_pass "cli self-test" "Rune self-test passed"
else
    linux_fail "cli self-test" "exit=$RUN_RC output did not report passing self-test"
fi

# accounts status
run_bin "$bin" "$unrelated_cwd" "$iso_normal" --data-dir "$data_dir" accounts status
if [[ "$RUN_RC" -eq 0 ]] \
    && [[ "$RUN_OUT" == *"5754860b-7eec-470b-9c2f-87a49f5e1160"* ]] \
    && printf '%s\n' "$RUN_OUT" | grep -q 'Microsoft application ID source: bundled'; then
    linux_pass "accounts status bundled ID" "bundled client ID and source reported"
else
    linux_fail "accounts status bundled ID" "exit=$RUN_RC missing bundled client ID or source"
fi
if printf '%s\n' "$RUN_OUT" | grep -qE '(access_token|refresh_token|client_secret|Bearer [A-Za-z0-9._-]+|eyJ[A-Za-z0-9_-]{10,}|-----BEGIN)'; then
    linux_fail "accounts status token safety" "token-like output detected"
else
    linux_pass "accounts status token safety" "no token-like output"
fi

if [[ "$(cat "$data_dir/sentinel.txt" 2>/dev/null || true)" == "$sentinel_value" ]] \
    && [[ "$(cat "$data_dir/keep/inner.txt" 2>/dev/null || true)" == "nested-sentinel-value" ]]; then
    linux_pass "user-data preservation" "sentinel files intact after commands"
else
    linux_fail "user-data preservation" "sentinel files were modified or removed"
fi

if [[ -z "$(find "$root/usr/bin" -maxdepth 1 -name 'data' -print -quit)" ]] \
    && [[ ! -e "$root/usr/bin/portable.marker" ]]; then
    linux_pass "normal mode data location" "no data directory or portable marker created in application tree"
else
    linux_fail "normal mode data location" "data directory or portable marker appeared in application tree"
fi

if iso_user_dirs_empty "$iso_normal"; then
    linux_pass "normal mode isolated HOME" "no writes to isolated HOME/XDG with --data-dir"
else
    linux_fail "normal mode isolated HOME" "files were written to isolated HOME/XDG despite --data-dir"
fi

manifest_after_normal="$(manifest_tree "$root")"
if [[ "$manifest_before" == "$manifest_after_normal" ]]; then
    linux_pass "normal mode read-only app tree" "application tree unchanged after normal commands"
else
    linux_fail "normal mode read-only app tree" "application tree changed during normal commands"
fi

# ---------------------------------------------------------------------------
# Read-only application directory
# ---------------------------------------------------------------------------
chmod -R a-w "$root"
manifest_ro_before="$(manifest_tree "$root")"
iso_ro="$work/iso-ro"
new_iso "$iso_ro"
ro_data="$work/ro-data"
mkdir -p "$ro_data"

run_bin "$bin" "$unrelated_cwd" "$iso_ro" --data-dir "$ro_data" version
ro_version_rc="$RUN_RC"
run_bin "$bin" "$unrelated_cwd" "$iso_ro" --data-dir "$ro_data" accounts status
ro_accounts_rc="$RUN_RC"
ro_accounts_out="$RUN_OUT"
run_bin "$bin" "$unrelated_cwd" "$iso_ro" --data-dir "$ro_data" self-test
ro_selftest_rc="$RUN_RC"
manifest_ro_after="$(manifest_tree "$root")"
chmod -R u+w "$root"

if [[ "$ro_version_rc" -eq 0 && "$ro_accounts_rc" -eq 0 && "$ro_selftest_rc" -eq 0 ]]; then
    linux_pass "read-only app directory" "version, accounts status and self-test succeeded"
else
    linux_fail "read-only app directory" "exit codes: version=$ro_version_rc accounts=$ro_accounts_rc self-test=$ro_selftest_rc"
fi
if [[ "$manifest_ro_before" == "$manifest_ro_after" ]]; then
    linux_pass "read-only app directory writes" "no files or metadata changed inside read-only tree"
else
    linux_fail "read-only app directory writes" "application tree changed while read-only"
fi

# ---------------------------------------------------------------------------
# Portable mode in a writable copy with portable.marker
# ---------------------------------------------------------------------------
portable_parent="$work/Portable Dir 便携"
mkdir -p "$portable_parent"
portable_root="$portable_parent/$archive_name"
cp -a "$root" "$portable_root"
chmod -R u+rwX "$portable_root"
printf 'sigilnest-portable-v1\n' > "$portable_root/usr/bin/portable.marker"
chmod 0644 "$portable_root/usr/bin/portable.marker"

iso_portable="$work/iso-portable"
new_iso "$iso_portable"
portable_bin="$portable_root/usr/bin/sigilnest"
portable_data="$portable_root/usr/bin/data"

run_bin "$portable_bin" "$unrelated_cwd" "$iso_portable" config init
portable_init_rc="$RUN_RC"
if [[ "$portable_init_rc" -eq 0 && -f "$portable_data/config.toml" ]]; then
    linux_pass "portable mode data" "config init wrote <exe-dir>/data/config.toml"
else
    linux_fail "portable mode data" "exit=$portable_init_rc or config.toml missing under <exe-dir>/data"
fi

run_bin "$portable_bin" "$unrelated_cwd" "$iso_portable" accounts status
if [[ "$RUN_RC" -eq 0 ]] \
    && [[ "$RUN_OUT" == *"5754860b-7eec-470b-9c2f-87a49f5e1160"* ]] \
    && printf '%s\n' "$RUN_OUT" | grep -q 'Microsoft application ID source: bundled'; then
    linux_pass "portable mode accounts status" "bundled client ID reported in portable mode"
else
    linux_fail "portable mode accounts status" "exit=$RUN_RC missing bundled client ID or source"
fi

if iso_user_dirs_empty "$iso_portable"; then
    linux_pass "portable mode isolated HOME" "no writes to isolated HOME/XDG"
else
    linux_fail "portable mode isolated HOME" "files were written to isolated HOME/XDG in portable mode"
fi

if [[ -d "$portable_data" ]] && [[ "$(cat "$portable_root/usr/bin/portable.marker")" == "sigilnest-portable-v1" ]]; then
    linux_pass "portable mode marker" "marker preserved and data created under <exe-dir>/data"
else
    linux_fail "portable mode marker" "marker changed or data directory missing"
fi

digests_before="$(file_digests "$root")"
digests_portable="$(file_digests "$portable_root" ! -path './usr/bin/data/*' ! -path './usr/bin/portable.marker')"
if [[ "$digests_before" == "$digests_portable" ]]; then
    linux_pass "portable mode isolation" "no application files changed outside <exe-dir>/data"
else
    linux_fail "portable mode isolation" "application files changed outside <exe-dir>/data"
fi

cred_files="$(find "$portable_root" -type f \( -iname '*token*' -o -iname '*credential*' -o -iname '*secret*' -o -iname '*password*' \) -print 2>/dev/null || true)"
cred_content=""
if [[ -d "$portable_data" ]]; then
    cred_content="$(grep -rIlE '(access_token|refresh_token|client_secret|eyJ[A-Za-z0-9_-]{10,}|-----BEGIN)' "$portable_data" 2>/dev/null || true)"
fi
if [[ -z "$cred_files" && -z "$cred_content" ]]; then
    linux_pass "portable mode credentials" "no plaintext credential or token files beside executable"
else
    linux_fail "portable mode credentials" "credential-like files or token content found in portable tree"
fi

# Final integrity check after all runtime tests.
if (cd "$root" && sha256sum -c SHA256SUMS >/dev/null 2>&1); then
    linux_pass "post-test integrity" "extracted tree still matches SHA256SUMS"
else
    linux_fail "post-test integrity" "extracted tree changed during tests"
fi

if linux_summary; then
    exit 0
else
    exit 1
fi
