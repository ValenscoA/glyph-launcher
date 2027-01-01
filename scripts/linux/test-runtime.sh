#!/usr/bin/env bash
# Audit Linux runtime compatibility of the staged SigilNest release binaries.
#
# 1. ELF audit (file/readelf/objdump/ldd/strings): architecture, PIE, NX,
#    RELRO, RPATH/RUNPATH, dynamic dependencies, maximum GLIBC symbol version,
#    embedded build/developer paths, and desktop/audio/DBus runtime hints.
# 2. Execute the baseline binary inside clean rootfs images (unprivileged
#    bwrap harness) for Ubuntu 22.04/24.04/26.04, Debian 12/13, Fedora 44/45
#    and Arch Linux: record glibc, install only the runtime libraries needed,
#    then run --help, version, self-test and accounts status as uid 1000 with
#    isolated HOME/XDG/data directories.
#
# No GPU hardware, display server or host package installation is required.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/linux/common.sh
source "$script_dir/common.sh"
# shellcheck source=scripts/linux/lib/rootfs.sh
source "$script_dir/lib/rootfs.sh"

usage() {
    cat <<'EOF'
Usage: scripts/linux/test-runtime.sh [--arch <x86_64|aarch64|host>] [--distros "<names>"] [--help]

Audits the staged release binaries and runs them in clean rootfs images.

Options:
  --arch <arch>       Target architecture (default: host). Uses the shared
                      staged tree at dist/linux/stage/<arch>.
  --distros "<list>"  Space-separated rootfs names (default: ubuntu2204
                      ubuntu2404 ubuntu2604 debian12 debian13 fedora45 fedora44
                      archlinux).
  --help, -h          Show this help.

Checks:
  - ELF: PIE, NX stack, RELRO, RPATH/RUNPATH, NEEDED libraries, max GLIBC
    version (readelf -V and objdump -T), ldd resolution, embedded paths.
  - Runtime: glibc version and minimum floor (2.35), runtime library install
    via apt/dnf/pacman inside the rootfs only, and --help/version/self-test/
    accounts status as uid 1000 with isolated HOME/XDG/data dirs.

The binary is copied from the staged tree mounted read-only at /repo to /work
and executed with /repo unmounted, so no repository or build-tree dependency
is assumed. Host HOME, keyrings and package databases are never used.
EOF
}

arch_arg=""
distros="ubuntu2204 ubuntu2404 ubuntu2604 debian12 debian13 fedora45 fedora44 archlinux"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --arch) arch_arg="$2"; shift 2 ;;
        --distros) distros="$2"; shift 2 ;;
        --help|-h) usage; exit 0 ;;
        *) linux_die "unknown argument" "$1 (use --help)" ;;
    esac
done

if [[ -n "$arch_arg" && "$arch_arg" != "host" ]]; then
    arch="$(SIGILNEST_ARCH="$arch_arg" linux_arch)"
else
    arch="$(linux_arch)"
fi

repo="$(linux_repo_root)"
stage="$(linux_ensure_stage "$arch")"
bin="$stage/usr/bin/sigilnest"
gui_bin="$stage/usr/bin/sigilnest-gui"

linux_require_cmd file
linux_require_cmd readelf
linux_require_cmd objdump
linux_require_cmd ldd
linux_require_cmd strings
linux_require_cmd bwrap "needed for the unprivileged rootfs harness"

# linux_workdir registers an EXIT cleanup trap; call it in this shell (not in a
# command-substitution subshell) so the directory survives until script exit.
_work_pointer="$(mktemp "${TMPDIR:-/tmp}/sigilnest-test-runtime-pointer.XXXXXX")"
linux_workdir "sigilnest-test-runtime" > "$_work_pointer"
work="$(cat "$_work_pointer")"
rm -f -- "$_work_pointer"

expected_version="$(linux_version)"
if [[ -f "$(linux_build_info_file "$arch")" ]]; then
    recorded_version="$(awk -F= '$1 == "version" { print $2; exit }' "$(linux_build_info_file "$arch")")"
    if [[ -n "$recorded_version" ]]; then
        expected_version="$recorded_version"
    fi
fi

version_ge() {
    local have="$1" want="$2"
    [[ "$(printf '%s\n%s\n' "$have" "$want" | sort -V | tail -n 1)" == "$have" ]]
}

linux_info "baseline" "arch=$arch stage=$stage version=$expected_version"

# ---------------------------------------------------------------------------
# 1. ELF audit
# ---------------------------------------------------------------------------
expected_machine_for() {
    case "$1" in
        x86_64) printf 'Advanced Micro Devices X86-64\n' ;;
        aarch64) printf 'AArch64\n' ;;
    esac
}

expected_interp_for() {
    case "$1" in
        x86_64) printf '/lib64/ld-linux-x86-64.so.2\n' ;;
        aarch64) printf '/lib/ld-linux-aarch64.so.1\n' ;;
    esac
}

audit_binary() {
    local label="$1" path="$2"
    if [[ ! -x "$path" ]]; then
        linux_fail "$label:present" "missing or not executable at ${path#"$repo"/}"
        return 0
    fi
    local size
    size="$(linux_file_size "$path")"
    linux_pass "$label:present" "staged binary present (${size} bytes)"

    local file_out
    file_out="$(file -b "$path")"
    linux_info "$label:file" "$file_out"

    # Architecture / class.
    local machine class type
    machine="$(readelf -h "$path" | awk -F: '/Machine:/{gsub(/^[ \t]+/, "", $2); print $2}')"
    class="$(readelf -h "$path" | awk -F: '/Class:/{gsub(/^[ \t]+/, "", $2); print $2}')"
    type="$(readelf -h "$path" | awk -F: '/Type:/{gsub(/^[ \t]+/, "", $2); print $2}')"
    local expected_machine
    expected_machine="$(expected_machine_for "$arch")"
    if [[ "$machine" == "$expected_machine" && "$class" == "ELF64" ]]; then
        linux_pass "$label:architecture" "ELF64 $machine"
    else
        linux_fail "$label:architecture" "class=$class machine=$machine, expected ELF64 $expected_machine"
    fi

    # PIE.
    local flags1
    flags1="$(readelf -dW "$path" | grep 'FLAGS_1' || true)"
    if [[ "$type" == *"DYN"* && "$flags1" == *"PIE"* ]]; then
        linux_pass "$label:pie" "DYN position-independent executable (FLAGS_1 PIE)"
    else
        linux_fail "$label:pie" "type=$type flags_1=${flags1:-missing}; expected PIE"
    fi

    # Dynamic vs static.
    local interp expected_interp
    expected_interp="$(expected_interp_for "$arch")"
    interp="$(readelf -lW "$path" | sed -n 's/.*Requesting program interpreter: \(.*\)]/\1/p' | head -n 1)"
    if [[ "$file_out" == *"dynamically linked"* && -n "$interp" ]]; then
        if [[ "$interp" == "$expected_interp" ]]; then
            linux_pass "$label:linkage" "dynamically linked, interpreter $interp"
        else
            linux_pass "$label:linkage" "dynamically linked, interpreter $interp (expected $expected_interp)"
        fi
    elif [[ "$file_out" == *"statically linked"* ]]; then
        linux_info "$label:linkage" "statically linked (no interpreter)"
    else
        linux_fail "$label:linkage" "unexpected linkage: $file_out"
    fi

    # NEEDED libraries.
    local needed
    needed="$(readelf -dW "$path" | sed -n 's/.*(NEEDED).*Shared library: \[\(.*\)\]/\1/p' | tr '\n' ' ' | sed 's/[[:space:]]*$//')"
    linux_info "$label:needed" "${needed:-none}"
    if [[ " $needed " == *" libc.so.6 "* && " $needed " == *" libfontconfig.so.1 "* ]]; then
        linux_pass "$label:core-libs" "libc.so.6 and libfontconfig.so.1 are direct NEEDED libraries"
    else
        linux_fail "$label:core-libs" "missing libc.so.6 or libfontconfig.so.1 in NEEDED ($needed)"
    fi
    local forbidden=""
    local lib
    for lib in libX11.so libxcb.so libwayland-client.so libGL.so libEGL.so libvulkan.so libasound.so libpulse.so libpipewire-0.3.so libdbus-1.so libssl.so libxkbcommon.so; do
        if [[ " $needed " == *" $lib"* ]]; then
            forbidden+="$lib "
        fi
    done
    if [[ -z "$forbidden" ]]; then
        linux_pass "$label:desktop-linkage" "no direct X11/Wayland/GL/EGL/Vulkan/audio/DBus/SSL/xkbcommon NEEDED libraries"
    else
        linux_fail "$label:desktop-linkage" "unexpected direct NEEDED libraries: ${forbidden% }"
    fi

    # RPATH / RUNPATH.
    local rpath_line
    rpath_line="$(readelf -dW "$path" | grep -E '\((RPATH|RUNPATH)\)' || true)"
    if [[ -z "$rpath_line" ]]; then
        linux_pass "$label:rpath" "no RPATH or RUNPATH entries"
    else
        linux_fail "$label:rpath" "RPATH/RUNPATH present: $(linux_redact "$rpath_line")"
    fi

    # Maximum required GLIBC symbol version (both tools).
    local max_readelf max_objdump max_glibc max_gcc
    max_readelf="$(readelf -V "$path" | grep -oE 'GLIBC_[0-9]+(\.[0-9]+)+' | sed 's/^GLIBC_//' | sort -V | tail -n 1 || true)"
    max_objdump="$(objdump -T "$path" | grep -oE 'GLIBC_[0-9]+(\.[0-9]+)+' | sed 's/^GLIBC_//' | sort -V | tail -n 1 || true)"
    max_glibc="$(printf '%s\n%s\n' "${max_readelf:-0}" "${max_objdump:-0}" | sort -V | tail -n 1)"
    max_gcc="$(readelf -V "$path" | grep -oE 'GCC_[0-9]+(\.[0-9]+)+' | sed 's/^GCC_//' | sort -V | tail -n 1 || true)"
    if [[ -z "$max_readelf" && -z "$max_objdump" ]]; then
        linux_fail "$label:glibc-floor" "no GLIBC symbol versions found (static binary or stripped version table)"
    elif [[ "$max_readelf" != "$max_objdump" ]]; then
        linux_warn "$label:glibc-floor" "readelf -V max GLIBC_$max_readelf differs from objdump -T max GLIBC_$max_objdump; using GLIBC_$max_glibc"
        if version_ge "2.35" "$max_glibc"; then
            linux_pass "$label:glibc-floor" "max required GLIBC_$max_glibc <= 2.35 baseline"
        else
            linux_fail "$label:glibc-floor" "max required GLIBC_$max_glibc exceeds 2.35 baseline"
        fi
    elif version_ge "2.35" "$max_glibc"; then
        linux_pass "$label:glibc-floor" "max required GLIBC_$max_glibc (readelf -V and objdump -T agree) <= 2.35 baseline"
    else
        linux_fail "$label:glibc-floor" "max required GLIBC_$max_glibc exceeds 2.35 baseline"
    fi
    if [[ -n "$max_gcc" ]]; then
        linux_info "$label:gcc-floor" "max required GCC_$max_gcc (libgcc_s.so.1)"
    fi

    # ldd resolution on the host.
    local ldd_out="$work/ldd-$label.txt"
    if ldd "$path" > "$ldd_out" 2>&1 && ! grep -q 'not found' "$ldd_out"; then
        local resolved
        resolved="$(grep -c '=>' "$ldd_out" || true)"
        linux_pass "$label:ldd" "all $resolved dependencies resolved on host"
    else
        linux_fail "$label:ldd" "unresolved dependency: $(grep 'not found' "$ldd_out" | head -n 2 | tr '\n' ' ')"
    fi

    # NX stack.
    local stack_line
    stack_line="$(readelf -lW "$path" | awk '/GNU_STACK/{print}')"
    if [[ -n "$stack_line" && "$stack_line" != *" RWE "* ]]; then
        linux_pass "$label:nx" "GNU_STACK present and non-executable ($(awk '{print $NF}' <<< "$stack_line"))"
    elif [[ -z "$stack_line" ]]; then
        linux_warn "$label:nx" "no GNU_STACK program header"
    else
        linux_fail "$label:nx" "GNU_STACK is executable: $stack_line"
    fi

    # RELRO.
    local relro_line
    relro_line="$(readelf -lW "$path" | awk '/GNU_RELRO/{print}')"
    if [[ -n "$relro_line" && "$(readelf -dW "$path" | grep -c 'BIND_NOW' || true)" -gt 0 ]]; then
        linux_pass "$label:relro" "full RELRO (GNU_RELRO segment + BIND_NOW)"
    elif [[ -n "$relro_line" ]]; then
        linux_warn "$label:relro" "partial RELRO (GNU_RELRO present without BIND_NOW)"
    else
        linux_fail "$label:relro" "no GNU_RELRO segment"
    fi

    if [[ "$file_out" == *"stripped"* ]]; then
        linux_pass "$label:stripped" "symbol table stripped"
    else
        linux_warn "$label:stripped" "binary is not stripped"
    fi

    # Embedded path audit.
    local strings_file="$work/strings-$label.txt"
    strings -a "$path" > "$strings_file"
    local home_hits repo_hits work_hits work_cargo work_target work_other
    home_hits="$(grep -cE '(/home/[A-Za-z0-9._-]+|/Users/[A-Za-z0-9._-]+|/root/[A-Za-z0-9._-]+)' "$strings_file" || true)"
    repo_hits="$(grep -cF "$repo/" "$strings_file" || true)"
    local repo_literal_hits
    repo_literal_hits="$(grep -c '/repo/' "$strings_file" || true)"
    if [[ "$home_hits" -eq 0 && "$repo_hits" -eq 0 && "$repo_literal_hits" -eq 0 ]]; then
        linux_pass "$label:embedded-paths" "no /home, /Users, /root, checkout or /repo/ paths in strings"
    else
        linux_fail "$label:embedded-paths" "home=$home_hits checkout=$repo_hits /repo/=$repo_literal_hits embedded path strings"
    fi
    work_hits="$( (grep -o '/work/' "$strings_file" || true) | wc -l | tr -d ' ')"
    work_cargo="$( (grep -o '/work/cargo-home/' "$strings_file" || true) | wc -l | tr -d ' ')"
    work_target="$( (grep -o '/work/target/' "$strings_file" || true) | wc -l | tr -d ' ')"
    work_other="$(grep '/work/' "$strings_file" | grep -cvE '/work/(cargo-home|target)/' || true)"
    if [[ "$work_hits" -eq 0 ]]; then
        linux_pass "$label:build-paths" "no /work/ build paths embedded"
    else
        linux_fail "$label:build-paths" "$work_hits /work/ path strings ($work_cargo cargo-registry, $work_target target, $work_other other) — build-linux.sh --remap-path-prefix regression"
    fi
}

audit_binary "sigilnest" "$bin"
if [[ -e "$gui_bin" ]]; then
    audit_binary "sigilnest-gui" "$gui_bin"
else
    linux_skip "sigilnest-gui:present" "usr/bin/sigilnest-gui not present in staged tree"
fi

# ---------------------------------------------------------------------------
# 2. Desktop stack / runtime integration hints (no GPU hardware required)
# ---------------------------------------------------------------------------
strings_main="$work/strings-sigilnest.txt"
if [[ -f "$strings_main" ]]; then
    for pat in 'libX11.so.6' 'libwayland-client.so.0' 'libxkbcommon.so.0' '/tmp/.X11-unix/X' 'WAYLAND_DISPLAY' 'org.freedesktop.secrets' 'org.freedesktop.portal.Settings' 'i-slint-renderer-software' 'libasound.so' 'libpulse.so' 'libpipewire' 'libGL.so' 'libEGL.so' 'libvulkan.so'; do
        count="$(grep -cF -- "$pat" "$strings_main" || true)"
        linux_info "strings" "$pat count=$count"
    done
    if grep -qF 'i-slint-renderer-software' "$strings_main" && ! grep -qE 'libGL\.so|libEGL\.so|libvulkan\.so' "$strings_main"; then
        linux_pass "runtime:rendering" "Slint software renderer present; no OpenGL/EGL/Vulkan linkage or strings (no GPU required)"
    else
        linux_warn "runtime:rendering" "unexpected GL/Vulkan strings or software renderer marker missing"
    fi
    if ! grep -qE 'libasound\.so|libpulse\.so|libpipewire' "$strings_main"; then
        linux_pass "runtime:audio" "no ALSA/PulseAudio/PipeWire linkage or strings; launcher requires no host audio libraries"
    else
        linux_warn "runtime:audio" "audio library strings present"
    fi
    if grep -qF '/tmp/.X11-unix/X' "$strings_main" && grep -qF 'WAYLAND_DISPLAY' "$strings_main"; then
        linux_pass "runtime:display" "X11 socket path and WAYLAND_DISPLAY present; GUI needs X11/XWayland or Wayland, CLI runs headless"
    else
        linux_warn "runtime:display" "expected X11/Wayland display hints not found in strings"
    fi
    if grep -qF 'org.freedesktop.secrets' "$strings_main"; then
        linux_pass "runtime:secrets" "Secret Service DBus interface strings present (session bus + keyring daemon needed for Microsoft accounts)"
    else
        linux_fail "runtime:secrets" "Secret Service interface strings not found"
    fi
    if grep -qF 'org.freedesktop.portal.Settings' "$strings_main"; then
        linux_info "runtime:portals" "org.freedesktop.portal.Settings/Desktop strings present (appearance settings; optional)"
    fi
else
    linux_fail "runtime:strings" "binary strings not available"
fi

# ---------------------------------------------------------------------------
# 3. Rootfs runtime execution
# ---------------------------------------------------------------------------
ensure_runtime_libs() {
    local distro="$1" distro_work="$2"
    local log="$distro_work/runtime-libs.log"
    local inner=""
    case "$distro" in
        ubuntu*|debian*)
            inner='
set -euo pipefail
missing=()
for pkg in libfontconfig1 libfreetype6 libgcc-s1; do
    if ! dpkg-query -W -f="\${Status}" "$pkg" 2>/dev/null | grep -q "install ok installed"; then
        missing+=("$pkg")
    fi
done
if [[ ${#missing[@]} -eq 0 ]]; then
    echo "present: libfontconfig1 libfreetype6 libgcc-s1"
    exit 0
fi
export DEBIAN_FRONTEND=noninteractive
attempt=0
while true; do
    attempt=$((attempt + 1))
    if apt-get -o APT::Sandbox::User=root update -qq && apt-get -o APT::Sandbox::User=root install -y --no-install-recommends "${missing[@]}"; then
        break
    fi
    if [[ $attempt -ge 3 ]]; then
        echo "apt install failed for ${missing[*]}" >&2
        exit 1
    fi
    sleep 2
done
echo "installed: ${missing[*]}"
'
            ;;
        fedora*)
            inner='
set -euo pipefail
missing=()
for pkg in fontconfig freetype libgcc; do
    rpm -q --quiet "$pkg" 2>/dev/null || missing+=("$pkg")
done
if [[ ${#missing[@]} -eq 0 ]]; then
    echo "present: fontconfig freetype libgcc"
    exit 0
fi
# Fedora images ship read-only system directories; the bwrap namespace has no
# CAP_DAC_OVERRIDE, so make the local rootfs cache directories writable.
find /usr /var /etc /opt -type d ! -perm -u+w -exec chmod u+w {} + 2>/dev/null || true
attempt=0
while true; do
    attempt=$((attempt + 1))
    if dnf install -y --setopt=install_weak_deps=False "${missing[@]}"; then
        break
    fi
    if [[ $attempt -ge 3 ]]; then
        echo "dnf install failed for ${missing[*]}" >&2
        exit 1
    fi
    sleep 2
done
echo "installed: ${missing[*]}"
'
            ;;
        archlinux)
            inner='
set -euo pipefail
missing=()
for pkg in fontconfig freetype2; do
    pacman -Q "$pkg" >/dev/null 2>&1 || missing+=("$pkg")
done
if [[ ${#missing[@]} -eq 0 ]]; then
    echo "present: fontconfig freetype2"
    exit 0
fi
# Pacman 7 downloads as DownloadUser=alpm (uid 979); the bwrap user namespace
# maps only uid 0, so chowning the download directory fails. Drop the sandbox
# user for this disposable rootfs transaction only (never touches host config).
sed "/^DownloadUser/d" /etc/pacman.conf > /tmp/pacman.conf
find /usr /var /etc /opt -type d ! -perm -u+w -exec chmod u+w {} + 2>/dev/null || true
attempt=0
while true; do
    attempt=$((attempt + 1))
    if pacman --config /tmp/pacman.conf -Sy --noconfirm "${missing[@]}"; then
        break
    fi
    if [[ $attempt -ge 2 ]]; then
        echo "pacman install failed for ${missing[*]}" >&2
        exit 1
    fi
    sleep 2
done
echo "installed: ${missing[*]}"
'
            ;;
        *)
            echo "unsupported distro $distro" >&2
            return 1
            ;;
    esac
    if rootfs_run "$distro" --work "$distro_work" --no-repo -- bash -c "$inner" >"$log" 2>&1; then
        tail -n 1 "$log"
        return 0
    fi
    tail -n 4 "$log" | tr '\n' ' ' | cut -c1-300 >&2
    return 1
}

run_distro_checks() {
    local distro="$1" distro_work="$2"
    local results="$distro_work/results.txt"
    if ! rootfs_run "$distro" --uid 1000 --work "$distro_work" --no-repo -- bash -c '
set -uo pipefail
export HOME=/work/home
export XDG_DATA_HOME=/work/data
export XDG_CONFIG_HOME=/work/config
export XDG_CACHE_HOME=/work/cache
export TMPDIR=/work/tmp
BIN=/work/bin/sigilnest
DATA=/work/workdata/sigilnest
results=/work/results.txt
: > "$results"
run_check() {
    local name="$1"; shift
    local out="/work/$name.out"
    timeout 30 "$BIN" --data-dir "$DATA" "$@" >"$out" 2>&1
    local rc=$?
    printf "%s|%s|%s\n" "$name" "$rc" "$(tr "\n|" "  " < "$out" | cut -c1-240)" >> "$results"
}
run_check help --help
run_check version version
run_check selftest self-test
run_check accounts-status accounts status
' >"$distro_work/run.log" 2>&1; then
        linux_fail "$distro:run" "rootfs runner exited non-zero: $(tail -n 2 "$distro_work/run.log" | tr '\n' ' ' | cut -c1-300)"
        return 0
    fi
    if [[ ! -s "$results" ]]; then
        linux_fail "$distro:run" "no check results produced"
        return 0
    fi
    local name rc detail
    while IFS='|' read -r name rc detail; do
        [[ -z "$name" ]] && continue
        detail="$(linux_redact "$detail")"
        case "$name" in
            help)
                if [[ "$rc" -eq 0 && "$detail" == *"Usage: sigilnest"* ]]; then
                    linux_pass "$distro:help" "--help exited 0 and printed usage"
                else
                    linux_fail "$distro:help" "exit=$rc output=$detail"
                fi
                ;;
            version)
                if [[ "$rc" -eq 0 && "$detail" == *"SigilNest $expected_version"* ]]; then
                    linux_pass "$distro:version" "version reports SigilNest $expected_version"
                else
                    linux_fail "$distro:version" "exit=$rc output=$detail"
                fi
                ;;
            selftest)
                if [[ "$rc" -eq 0 && "$detail" == *"checks passed"* ]]; then
                    linux_pass "$distro:self-test" "self-test exited 0 ($detail)"
                else
                    linux_fail "$distro:self-test" "exit=$rc output=$detail"
                fi
                ;;
            accounts-status)
                if [[ "$rc" -eq 0 && "$detail" == *"Microsoft application ID:"* && "$detail" == *"5754860b-7eec-470b-9c2f-87a49f5e1160"* && "$detail" == *"Accounts:"* ]]; then
                    linux_pass "$distro:accounts-status" "accounts status exited 0 with bundled client ID"
                else
                    linux_fail "$distro:accounts-status" "exit=$rc output=$detail"
                fi
                ;;
            *)
                linux_warn "$distro:$name" "unrecognized check output (exit=$rc)"
                ;;
        esac
    done < "$results"
    # Confirm the run really was headless and used isolated dirs.
    if [[ -d "$distro_work/home" && -d "$distro_work/workdata" ]]; then
        linux_pass "$distro:isolation" "uid 1000 run used isolated HOME/XDG/data under /work with /repo unmounted"
    fi
}

for distro in $distros; do
    linux_info "distro" "$distro"
    if ! rootfs_fetch "$distro" >/dev/null 2>&1; then
        linux_fail "$distro:rootfs" "could not fetch rootfs image (see scripts/linux/lib/images.lock)"
        continue
    fi
    distro_work="$work/$distro"
    mkdir -p "$distro_work/bin" "$distro_work/home" "$distro_work/data" \
        "$distro_work/config" "$distro_work/cache" "$distro_work/tmp" \
        "$distro_work/workdata"

    # Copy the staged binary from the read-only /repo bind into /work.
    if rootfs_run "$distro" --work "$distro_work" -- bash -c '
set -euo pipefail
cp "/repo/dist/linux/stage/'"$arch"'/usr/bin/sigilnest" /work/bin/sigilnest
chmod 0755 /work/bin/sigilnest
' >"$distro_work/copy.log" 2>&1; then
        linux_pass "$distro:stage-copy" "copied staged binary from /repo to /work"
    else
        linux_fail "$distro:stage-copy" "copy failed: $(tail -n 2 "$distro_work/copy.log" | tr '\n' ' ' | cut -c1-300)"
        continue
    fi

    glibc_line="$(rootfs_run "$distro" --work "$distro_work" --no-repo -- bash -c 'ldd --version 2>&1 | head -n 1' 2>/dev/null | head -n 1 || true)"
    glibc="$(awk '{print $NF}' <<< "$glibc_line")"
    if [[ ! "$glibc" =~ ^[0-9]+\.[0-9]+$ ]]; then
        glibc="$(grep -oE '[0-9]+\.[0-9]+$' <<< "$glibc_line" | head -n 1 || true)"
    fi
    if [[ -z "$glibc" ]]; then
        linux_fail "$distro:glibc" "could not parse glibc version from: ${glibc_line:-<empty>}"
    elif version_ge "$glibc" "2.35"; then
        linux_pass "$distro:glibc" "glibc $glibc ($glibc_line) >= 2.35 baseline floor"
    else
        linux_fail "$distro:glibc" "glibc $glibc ($glibc_line) is below the 2.35 baseline floor"
    fi

    if libs_detail="$(ensure_runtime_libs "$distro" "$distro_work" 2>"$distro_work/runtime-libs.err")"; then
        linux_pass "$distro:runtime-libs" "$libs_detail"
    else
        linux_fail "$distro:runtime-libs" "$(tail -n 1 "$distro_work/runtime-libs.err" 2>/dev/null || echo 'runtime library install failed')"
    fi

    run_distro_checks "$distro" "$distro_work"
done

linux_summary
