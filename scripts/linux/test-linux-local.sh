#!/usr/bin/env bash
# Local Linux packaging verification orchestrator for SigilNest M4.4.4.
#
# Selects a container backend (Docker -> rootless Podman -> bwrap rootfs),
# reuses the shared staged baseline binary, runs each selected format's test
# script or clean-distro rootfs/container lifecycle checks with bounded
# parallelism, and writes summary.json + summary.txt plus failure logs.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/linux/common.sh
source "$script_dir/common.sh"
# shellcheck source=scripts/linux/lib/rootfs.sh
source "$script_dir/lib/rootfs.sh"
# shellcheck source=scripts/linux/docker/lib.sh
source "$script_dir/docker/lib.sh"

ALL_FORMATS=(portable appimage deb rpm arch flatpak desktop)
QUICK_FORMATS=(portable appimage)
QUICK_DEB_DISTROS="ubuntu2204"
FULL_DEB_DISTROS="debian12 debian13 ubuntu2204 ubuntu2404 ubuntu2604"
RPM_DISTROS="fedora45 fedora44"
ARCH_DISTROS="archlinux"

usage() {
    cat <<'EOF'
Usage: scripts/linux/test-linux-local.sh [options]

Selects a local backend automatically: Docker (daemon reachable) -> rootless
Podman -> bwrap rootfs harness. Runs the selected format verification scripts
(or clean-distro install/lifecycle checks for package formats), reusing the
shared staged baseline binary and existing artifacts when current.

Format selection (choose one or more; default: --all):
  --all                  Test every format (portable appimage deb rpm arch
                         flatpak desktop)
  --quick                Fast subset (portable appimage); when combined
                         with --deb it limits Debian to ubuntu2204
  --deb                  Debian/Ubuntu .deb across debian12 debian13 ubuntu2204
                         ubuntu2404 ubuntu2604
  --rpm                  RPM across fedora45 fedora44
  --arch                 Arch Linux .pkg.tar.zst on archlinux
  --appimage             AppImage host-isolated checks
  --portable             Portable tar.gz host-isolated checks
  --flatpak              Flatpak checks (host-side tooling; SKIP if unavailable)
  --desktop              Desktop entry / metainfo / icon asset checks

Options:
  --jobs N               Bounded parallel format jobs (default: 2)
  --output <dir>         Report/log directory
                         (default: dist/linux/reports/local-<UTC timestamp>)
  --keep-failed          Keep failed containers (stopped) and rootfs work dirs
  --no-build             Never build missing/stale baseline or artifacts; test
                         existing artifacts only (missing artifact is a failure)
  --backend <name>       auto (default), docker, podman, or rootfs
  --help                 Show this help

Outputs under --output:
  summary.json           Machine-readable backend/format/distro results
  summary.txt            Human-readable summary
  formats/<fmt>/test.log Raw per-format output; failure logs preserved
  rootfs-fetch.log       Rootfs image fetch log (rootfs backend)
  build/                 Baseline build log when the staged binary was rebuilt

Exit status is non-zero when any format/check fails; SKIPs alone do not fail.
EOF
}

backend_req="auto"
jobs=2
output_dir=""
keep_failed=0
no_build=0
quick=0
all_flag=0
declare -a explicit_formats=()

while [[ $# -gt 0 ]]; do
    case "$1" in
        --all) all_flag=1; shift ;;
        --quick) quick=1; shift ;;
        --deb|--rpm|--arch|--appimage|--portable|--flatpak|--desktop)
            explicit_formats+=("${1#--}"); shift ;;
        --jobs) jobs="$2"; shift 2 ;;
        --jobs=*) jobs="${1#*=}"; shift ;;
        --output) output_dir="$2"; shift 2 ;;
        --output=*) output_dir="${1#*=}"; shift ;;
        --keep-failed) keep_failed=1; shift ;;
        --no-build) no_build=1; shift ;;
        --backend) backend_req="$2"; shift 2 ;;
        --backend=*) backend_req="${1#*=}"; shift ;;
        --help|-h) usage; exit 0 ;;
        *) linux_die "unknown argument" "$1 (use --help)" ;;
    esac
done

if [[ ! "$jobs" =~ ^[0-9]+$ ]] || [[ "$jobs" -lt 1 ]]; then
    linux_die "invalid --jobs" "$jobs (must be a positive integer)"
fi
case "$backend_req" in
    auto|docker|podman|rootfs) ;;
    *) linux_die "invalid --backend" "$backend_req (supported: auto, docker, podman, rootfs)" ;;
esac
if [[ "$all_flag" -eq 1 && "$quick" -eq 1 ]]; then
    linux_die "usage" "--all and --quick are mutually exclusive"
fi
if [[ "$all_flag" -eq 1 && "${#explicit_formats[@]}" -gt 0 ]]; then
    linux_die "usage" "--all cannot be combined with individual format flags"
fi

declare -a formats=()
if [[ "$all_flag" -eq 1 ]]; then
    formats=("${ALL_FORMATS[@]}")
elif [[ "${#explicit_formats[@]}" -gt 0 ]]; then
    for f in "${explicit_formats[@]}"; do
        found=0
        for known in "${ALL_FORMATS[@]}"; do
            [[ "$f" == "$known" ]] && found=1
        done
        [[ "$found" -eq 1 ]] || linux_die "unknown format" "$f"
        formats+=("$f")
    done
elif [[ "$quick" -eq 1 ]]; then
    formats=("${QUICK_FORMATS[@]}")
else
    formats=("${ALL_FORMATS[@]}")
fi

# Deduplicate format list while preserving order.
declare -a unique_formats=()
for f in "${formats[@]}"; do
    seen=0
    for u in "${unique_formats[@]:-}"; do
        [[ "$u" == "$f" ]] && seen=1
    done
    [[ "$seen" -eq 0 ]] && unique_formats+=("$f")
done
formats=("${unique_formats[@]}")

if [[ -z "$output_dir" ]]; then
    output_dir="$(linux_report_dir)/local-$(date -u +%Y%m%dT%H%M%SZ)"
fi
mkdir -p "$output_dir"
output_dir="$(cd "$output_dir" && pwd)"

repo="$(linux_repo_root)"
arch="$(linux_arch)"
version="$(linux_version)"
commit="$(linux_commit_describe)"
out_dir="$(linux_out_dir)"
canonical_out_dir="$out_dir"
stage="$(linux_stage_root "$arch")"
build_info="$(linux_build_info_file "$arch")"
generated_utc="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
overall_start="$(date +%s)"

rel_path() {
    local p="$1"
    if [[ -z "$p" ]]; then
        printf ''
    elif [[ "$p" == "$repo" ]]; then
        printf '.\n'
    elif [[ "$p" == "$repo"/* ]]; then
        printf '%s\n' "${p#"$repo"/}"
    else
        printf '%s\n' "$(linux_redact "$p")"
    fi
}

disk_available() {
    df -Pk "$repo" 2>/dev/null | awk 'NR==2 { printf "%.1f GiB", $4 / 1048576 }'
}

tool_list() {
    local want=("$@") present=() missing=() t
    for t in "${want[@]}"; do
        if linux_have "$t"; then
            present+=("$t")
        else
            missing+=("$t")
        fi
    done
    printf 'available=[%s] missing=[%s]\n' "${present[*]:-}" "${missing[*]:-}"
}

# ---------------------------------------------------------------------------
# Backend selection and environment report
# ---------------------------------------------------------------------------
docker_reason=""
podman_reason=""
rootfs_reason=""
docker_ok=0
podman_ok=0
rootfs_ok=0
if docker_probe_docker; then docker_ok=1; else docker_reason="$DOCKER_PROBE_REASON"; fi
if docker_probe_podman; then podman_ok=1; else podman_reason="$DOCKER_PROBE_REASON"; fi
if linux_have bwrap; then rootfs_ok=1; else rootfs_reason="bwrap not installed"; fi

backend=""
backend_detail=""
case "$backend_req" in
    docker)
        if [[ "$docker_ok" -ne 1 ]]; then
            linux_info "docker" "$docker_reason"
            printf '%s\n' "$(docker_authorization_hint docker)" >&2
            linux_die "docker unavailable" "$docker_reason (use --backend rootfs for the bwrap harness)"
        fi
        backend="docker"
        backend_detail="docker daemon reachable"
        ;;
    podman)
        if [[ "$podman_ok" -ne 1 ]]; then
            linux_info "podman" "$podman_reason"
            printf '%s\n' "$(docker_authorization_hint podman)" >&2
            linux_die "podman unavailable" "$podman_reason (use --backend rootfs for the bwrap harness)"
        fi
        backend="podman"
        backend_detail="rootless podman reachable"
        ;;
    rootfs)
        if [[ "$rootfs_ok" -ne 1 ]]; then
            linux_die "rootfs backend unavailable" "$rootfs_reason"
        fi
        for tool in curl jq tar sha256sum; do
            linux_have "$tool" || linux_die "rootfs backend missing tool" "$tool is required"
        done
        backend="rootfs"
        backend_detail="bwrap rootfs harness"
        ;;
    auto)
        if [[ "$docker_ok" -eq 1 ]]; then
            backend="docker"
            backend_detail="docker daemon reachable"
        elif [[ "$podman_ok" -eq 1 ]]; then
            backend="podman"
            backend_detail="rootless podman reachable"
        elif [[ "$rootfs_ok" -eq 1 ]]; then
            backend="rootfs"
            backend_detail="bwrap rootfs harness"
            [[ -n "$docker_reason" ]] && backend_detail+="; docker unavailable ($docker_reason)"
            [[ -n "$podman_reason" ]] && backend_detail+="; podman unavailable ($podman_reason)"
        else
            linux_info "docker" "$docker_reason"
            linux_info "podman" "$podman_reason"
            linux_info "rootfs" "$rootfs_reason"
            printf '%s\n' "$(docker_authorization_hint docker)" >&2
            linux_die "no usable backend" "install bwrap (rootfs) or fix Docker/Podman access"
        fi
        ;;
esac

if [[ "$backend" == "docker" || "$backend" == "podman" ]]; then
    [[ -f "$script_dir/docker/run-clean.sh" ]] || linux_die "docker helper missing" "$script_dir/docker/run-clean.sh"
    [[ -f "$script_dir/docker/build-image.sh" ]] || linux_die "docker helper missing" "$script_dir/docker/build-image.sh"
fi

host_tools=(bash curl jq tar sha256sum readelf)
if [[ "$backend" == "rootfs" ]]; then
    host_tools=(bwrap curl jq tar sha256sum readelf)
else
    host_tools+=("$backend")
fi
linux_info "backend" "$backend (requested=$backend_req; $backend_detail)"
linux_info "arch" "$arch"
linux_info "disk" "available=$(disk_available) at $(rel_path "$repo")"
linux_info "tools" "$(tool_list "${host_tools[@]}")"
linux_info "selection" "formats=${formats[*]} jobs=$jobs output=$(rel_path "$output_dir")"

# ---------------------------------------------------------------------------
# Shared baseline binary: detect stale build-info and build at most once
# ---------------------------------------------------------------------------
baseline_stale=1
baseline_reason=""
if [[ -x "$stage/usr/bin/sigilnest" && -f "$build_info" ]]; then
    rec_version="$(awk -F= '$1 == "version" { print $2; exit }' "$build_info")"
    rec_commit="$(awk -F= '$1 == "commit" { print $2; exit }' "$build_info")"
    rec_baseline="$(awk -F= '$1 == "baseline" { print $2; exit }' "$build_info")"
    if [[ "$rec_version" == "$version" && "$rec_commit" == "$commit" && "$rec_baseline" == "ubuntu2204" ]]; then
        baseline_stale=0
    else
        baseline_reason="stale build-info (recorded version=$rec_version commit=$rec_commit baseline=$rec_baseline; expected version=$version commit=$commit baseline=ubuntu2204)"
    fi
else
    baseline_reason="staged binary or build-info missing"
fi

baseline_rebuilt=0
baseline_build_status="reused"
sha_before=""
if [[ -f "$stage/usr/bin/sigilnest" ]]; then
    sha_before="$(linux_sha256 "$stage/usr/bin/sigilnest")"
fi
if [[ "$baseline_stale" -eq 1 ]]; then
    if [[ "$no_build" -eq 1 ]]; then
        baseline_build_status="stale-reused-no-build"
        linux_warn "baseline" "$baseline_reason; --no-build set, reusing existing staged binary/artifacts"
    else
        linux_info "baseline" "$baseline_reason; building staged baseline once via build-linux.sh"
        mkdir -p "$output_dir/build"
        if env -u SIGILNEST_LINUX_REPORT bash "$script_dir/build-linux.sh" --arch "$arch" \
            >"$output_dir/build/baseline.log" 2>&1; then
            sha_after=""
            [[ -f "$stage/usr/bin/sigilnest" ]] && sha_after="$(linux_sha256 "$stage/usr/bin/sigilnest")"
            if [[ "$sha_before" != "$sha_after" ]]; then
                baseline_rebuilt=1
                baseline_build_status="rebuilt"
            else
                baseline_build_status="reused-after-check"
            fi
            linux_info "baseline" "staged $arch binary ready (status=$baseline_build_status; see build/baseline.log)"
        else
            baseline_build_status="failed"
            linux_fail "baseline build" "build-linux.sh failed (see build/baseline.log)"
        fi
    fi
else
    linux_info "baseline" "staged $arch binary current (version=$version commit=$commit baseline=ubuntu2204); reusing one baseline binary"
fi

# ---------------------------------------------------------------------------
# Rootfs image prefetch for the rootfs backend (only selected formats)
# ---------------------------------------------------------------------------
if [[ "$backend" == "rootfs" ]]; then
    declare -a prefetch=()
    add_prefetch() {
        local d="$1" existing
        for existing in "${prefetch[@]:-}"; do
            [[ "$existing" == "$d" ]] && return 0
        done
        prefetch+=("$d")
    }
    for f in "${formats[@]}"; do
        case "$f" in
            deb)
                if [[ "$quick" -eq 1 ]]; then
                    for d in $QUICK_DEB_DISTROS; do add_prefetch "$d"; done
                else
                    for d in $FULL_DEB_DISTROS; do add_prefetch "$d"; done
                fi
                ;;
            rpm)
                for d in $RPM_DISTROS; do add_prefetch "$d"; done
                ;;
            arch)
                for d in $ARCH_DISTROS; do add_prefetch "$d"; done
                ;;
            desktop)
                if [[ ! -f "$script_dir/test-desktop.sh" ]]; then
                    add_prefetch ubuntu2204
                fi
                ;;
        esac
    done
    : > "$output_dir/rootfs-fetch.log"
    for d in "${prefetch[@]:-}"; do
        [[ -n "$d" ]] || continue
        if [[ -f "$(rootfs_dir "$d")/.sigilnest-rootfs" ]]; then
            linux_info "rootfs" "$d cached"
            continue
        fi
        linux_info "rootfs" "$d fetching pinned image"
        if ! ( rootfs_fetch "$d" >>"$output_dir/rootfs-fetch.log" 2>&1 ); then
            linux_warn "rootfs" "$d fetch failed (see rootfs-fetch.log)"
        fi
    done
fi

# ---------------------------------------------------------------------------
# Shared worker helpers (run inside per-format subshells)
# ---------------------------------------------------------------------------
fmt_dir=""
fmt_name=""
fmt_log() {
    printf '%s\n' "$*" | tee -a "$fmt_dir/test.log"
}

emit_check() {
    local status="$1" name="$2" detail="${3:-}"
    local line="[$status] $name"
    [[ -n "$detail" ]] && line+=": $detail"
    fmt_log "$line"
}

run_cmd_log() {
    local logfile="$1"
    shift
    local rc=0
    "$@" 2>&1 | tee -a "$logfile"
    rc=${PIPESTATUS[0]}
    return "$rc"
}

run_child_report() {
    local rc=0
    run_cmd_log "$fmt_dir/test.log" env "SIGILNEST_LINUX_REPORT=$fmt_dir/report.txt" "$@" || rc=$?
    return "$rc"
}

count_log_prefix() {
    local prefix="$1" log="$2"
    # Literal prefix match avoids awk -v backslash-escape differences across
    # gawk/mawk/busybox implementations.
    awk -v prefix="$prefix" 'index($0, prefix) == 1 { c++ } END { print c + 0 }' "$log" 2>/dev/null || echo 0
}

find_artifact_in() {
    local fmt="$1" out="$2"
    local newest
    case "$fmt" in
        portable)
            printf '%s\n' "$out/SigilNest-${version}-linux-${arch}.tar.gz"
            ;;
        appimage)
            printf '%s\n' "$out/SigilNest-${version}-linux-${arch}.AppImage"
            ;;
        deb)
            printf '%s\n' "$out/sigilnest_$(linux_version_deb)_$(linux_deb_arch).deb"
            ;;
        rpm)
            printf '%s\n' "$out/sigilnest-$(linux_version_rpm)-$(linux_pkgrel).$(linux_rpm_arch).rpm"
            ;;
        arch)
            local exact1 exact2
            exact1="$out/sigilnest-$(linux_version_arch)-$(linux_pkgrel)-${arch}.pkg.tar.zst"
            exact2="$out/sigilnest-bin-$(linux_version_arch)-$(linux_pkgrel)-${arch}.pkg.tar.zst"
            if [[ -f "$exact1" ]]; then
                printf '%s\n' "$exact1"
                return 0
            fi
            if [[ -f "$exact2" ]]; then
                printf '%s\n' "$exact2"
                return 0
            fi
            newest="$(find "$out" -maxdepth 1 -type f -name 'sigilnest*.pkg.tar.zst' -printf '%T@ %p\n' 2>/dev/null | sort -nr | head -n 1 | cut -d' ' -f2-)"
            [[ -n "$newest" ]] && printf '%s\n' "$newest"
            ;;
        flatpak)
            local exact="$out/com.sigilnest.launcher-${version}-${arch}.flatpak"
            if [[ -f "$exact" ]]; then
                printf '%s\n' "$exact"
                return 0
            fi
            newest="$(find "$out" -maxdepth 1 -type f -name 'com.sigilnest.launcher-*.flatpak' -printf '%T@ %p\n' 2>/dev/null | sort -nr | head -n 1 | cut -d' ' -f2-)"
            [[ -n "$newest" ]] && printf '%s\n' "$newest"
            ;;
    esac
}

find_artifact() {
    find_artifact_in "$1" "$canonical_out_dir"
}

build_format_artifact() {
    local fmt="$1"
    local build_script="$repo/scripts/linux/build-$fmt.sh"
    if [[ ! -f "$build_script" ]]; then
        return 127
    fi
    fmt_log "[INFO] build: running $(basename "$build_script") --arch $arch (log: formats/$fmt/build.log)"
    mkdir -p "$fmt_dir/artifacts"
    local rc=0
    # Build into a private current-run directory so verification never leaves
    # test artifacts or checksum files in dist/linux/out.
    run_cmd_log "$fmt_dir/build.log" env -u SIGILNEST_LINUX_REPORT \
        SIGILNEST_OUT_DIR="$fmt_dir/artifacts" bash "$build_script" --arch "$arch" || rc=$?
    return "$rc"
}

write_result() {
    local status="$1" pass="$2" fail="$3" skip="$4" duration="$5"
    local artifact="$6" reason="$7" distros_json="$8" mode="$9"
    local artifact_rel="" report_rel=""
    [[ -n "$artifact" ]] && artifact_rel="$(rel_path "$artifact")"
    [[ -f "$fmt_dir/report.txt" ]] && report_rel="formats/$fmt_name/report.txt"
    jq -n \
        --arg name "$fmt_name" \
        --arg status "$status" \
        --arg artifact "$artifact_rel" \
        --arg log "formats/$fmt_name/test.log" \
        --arg report "$report_rel" \
        --arg reason "$reason" \
        --arg backend_mode "$mode" \
        --argjson pass "$pass" \
        --argjson fail "$fail" \
        --argjson skip "$skip" \
        --argjson duration "$duration" \
        --argjson distros "$distros_json" \
        '{
            name: $name,
            status: $status,
            artifact: (if $artifact == "" then null else $artifact end),
            log: $log,
            report: (if $report == "" then null else $report end),
            reason: (if $reason == "" then null else $reason end),
            backend_mode: $backend_mode,
            pass: $pass,
            fail: $fail,
            skip: $skip,
            duration_seconds: $duration,
            distros: $distros
        }' > "$fmt_dir/result.json"
}

build_distros_json() {
    local mode="$1" note="$2" exit_code="$3" overall_fail="$4"
    shift 4
    local distros=("$@")
    local json='{}'
    local single=0
    [[ "${#distros[@]}" -eq 1 ]] && single=1
    local d p f s st note_d
    for d in "${distros[@]}"; do
        if [[ "$d" == "host" ]]; then
            p="$(count_log_prefix '[PASS] ' "$fmt_dir/test.log")"
            f="$(count_log_prefix '[FAIL] ' "$fmt_dir/test.log")"
            s="$(count_log_prefix '[SKIP] ' "$fmt_dir/test.log")"
        else
            p="$(count_log_prefix "[PASS] ${d}:" "$fmt_dir/test.log")"
            f="$(count_log_prefix "[FAIL] ${d}:" "$fmt_dir/test.log")"
            s="$(count_log_prefix "[SKIP] ${d}:" "$fmt_dir/test.log")"
            if [[ $((p + f + s)) -eq 0 && "$single" -eq 1 ]]; then
                p="$(count_log_prefix '[PASS] ' "$fmt_dir/test.log")"
                f="$(count_log_prefix '[FAIL] ' "$fmt_dir/test.log")"
                s="$(count_log_prefix '[SKIP] ' "$fmt_dir/test.log")"
            fi
        fi
        note_d="$note"
        if [[ "$f" -gt 0 ]]; then
            st="failed"
        elif [[ "$exit_code" -ne 0 && "$overall_fail" -eq 0 ]]; then
            st="failed"
            note_d="${note_d:+$note_d; }test script exited $exit_code without a per-distro FAIL line"
        elif [[ "$p" -gt 0 ]]; then
            st="passed"
        elif [[ "$s" -gt 0 ]]; then
            st="skipped"
        elif [[ "$exit_code" -ne 0 || "$overall_fail" -gt 0 ]]; then
            st="failed"
            note_d="${note_d:+$note_d; }no per-distro checks reported (script failed)"
        else
            st="skipped"
            note_d="${note_d:+$note_d; }no checks reported"
        fi
        json="$(jq -cn \
            --argjson acc "$json" \
            --arg d "$d" \
            --arg st "$st" \
            --argjson p "$p" \
            --argjson f "$f" \
            --argjson s "$s" \
            --arg mode "$mode" \
            --arg note "$note_d" \
            '$acc + {($d): {status: $st, pass: $p, fail: $f, skip: $s, backend_mode: $mode, note: (if $note == "" then null else $note end)}}')"
    done
    printf '%s\n' "$json"
}

finish_format() {
    local exit_code="$1" artifact="$2" reason="$3" mode="$4" note="$5"
    shift 5
    local distros=("$@")
    local pass fail skip status duration now
    pass="$(count_log_prefix '[PASS] ' "$fmt_dir/test.log")"
    fail="$(count_log_prefix '[FAIL] ' "$fmt_dir/test.log")"
    skip="$(count_log_prefix '[SKIP] ' "$fmt_dir/test.log")"
    if [[ "$exit_code" -ne 0 || "$fail" -gt 0 ]]; then
        status="failed"
    elif [[ "$pass" -gt 0 ]]; then
        status="passed"
    elif [[ "$skip" -gt 0 ]]; then
        status="skipped"
    else
        status="failed"
        [[ -z "$reason" ]] && reason="no checks reported"
    fi
    if [[ "$status" == "failed" && "$exit_code" -ne 0 && -z "$reason" ]]; then
        reason="test command exited $exit_code"
    fi
    now="$(date +%s)"
    duration=$((now - worker_start))
    local distros_json
    distros_json="$(build_distros_json "$mode" "$note" "$exit_code" "$fail" "${distros[@]}")"
    write_result "$status" "$pass" "$fail" "$skip" "$duration" "$artifact" "$reason" "$distros_json" "$mode"
}

# ---------------------------------------------------------------------------
# Package lifecycle scripts shared by rootfs and container backends
# ---------------------------------------------------------------------------
generate_install_script() {
    local fmt="$1" outfile="$2"
    mkdir -p "$(dirname "$outfile")"
    case "$fmt" in
        deb)
            cat > "$outfile" <<'SCRIPT'
#!/usr/bin/env bash
set -uo pipefail
mkdir -p /work/logs
results=/work/logs/install-results.txt
: > "$results"
emit() { printf '%s|%s|%s\n' "$1" "$2" "${3:-}" >> "$results"; }
artifact="${ARTIFACT:?ARTIFACT not set}"
distro="${DISTRO_NAME:-unknown}"
if apt-get -o APT::Sandbox::User=root update -qq >/work/logs/apt-update.log 2>&1 \
    && apt-get -o APT::Sandbox::User=root install -y --no-install-recommends "$artifact" >/work/logs/apt-install.log 2>&1; then
    emit PASS package-install "apt-get installed $(basename "$artifact")"
else
    emit FAIL package-install "apt-get install failed: $(tail -n 2 /work/logs/apt-install.log 2>/dev/null | tr '\n' ' ' | cut -c1-240)"
    exit 1
fi
status="$(dpkg-query -W -f='${Status}' sigilnest 2>/dev/null || true)"
if [[ "$status" == "install ok installed" ]]; then
    emit PASS package-status "dpkg reports sigilnest installed ($(dpkg-query -W -f='${Version}' sigilnest 2>/dev/null || true))"
else
    emit FAIL package-status "dpkg-query status is '${status:-missing}'"
fi
for p in /usr/bin/sigilnest /usr/bin/sigilnest-gui \
    /usr/share/applications/com.sigilnest.launcher.desktop \
    /usr/share/metainfo/com.sigilnest.launcher.metainfo.xml; do
    if [[ -e "$p" ]]; then
        emit PASS "path:$(basename "$p")" "$p present"
    else
        emit FAIL "path:$(basename "$p")" "$p missing"
    fi
done
if command -v desktop-file-validate >/dev/null 2>&1; then
    if desktop-file-validate /usr/share/applications/com.sigilnest.launcher.desktop >/work/logs/desktop-validate.log 2>&1; then
        emit PASS desktop-file-validate "installed desktop entry valid"
    else
        emit FAIL desktop-file-validate "$(tr '\n' ' ' </work/logs/desktop-validate.log | cut -c1-300)"
    fi
else
    emit SKIP desktop-file-validate "desktop-file-validate not installed in $distro"
fi
if command -v appstreamcli >/dev/null 2>&1; then
    if appstreamcli validate --no-net /usr/share/metainfo/com.sigilnest.launcher.metainfo.xml >/work/logs/appstream.log 2>&1; then
        emit PASS appstreamcli-validate "installed metainfo valid"
    else
        emit FAIL appstreamcli-validate "$(tr '\n' ' ' </work/logs/appstream.log | cut -c1-300)"
    fi
else
    emit SKIP appstreamcli-validate "appstreamcli not installed in $distro"
fi
if command -v lintian >/dev/null 2>&1; then
    lrc=0
    lintian --no-tag-display-limit --profile debian "$artifact" >/work/logs/lintian.log 2>&1 || lrc=$?
    errors="$(grep -c '^E:' /work/logs/lintian.log 2>/dev/null || true)"
    warnings="$(grep -c '^W:' /work/logs/lintian.log 2>/dev/null || true)"
    if [[ "$lrc" -eq 0 && "$errors" -eq 0 ]]; then
        emit PASS lintian "no errors, $warnings warning(s)"
    else
        emit FAIL lintian "$errors error(s), $warnings warning(s) (see /work/logs/lintian.log)"
    fi
else
    emit SKIP lintian "lintian not installed in $distro"
fi
exit 0
SCRIPT
            ;;
        rpm)
            cat > "$outfile" <<'SCRIPT'
#!/usr/bin/env bash
set -uo pipefail
mkdir -p /work/logs
results=/work/logs/install-results.txt
: > "$results"
emit() { printf '%s|%s|%s\n' "$1" "$2" "${3:-}" >> "$results"; }
artifact="${ARTIFACT:?ARTIFACT not set}"
distro="${DISTRO_NAME:-unknown}"
if dnf install -y --setopt=install_weak_deps=False "$artifact" >/work/logs/dnf-install.log 2>&1; then
    emit PASS package-install "dnf installed $(basename "$artifact")"
else
    emit FAIL package-install "dnf install failed: $(tail -n 2 /work/logs/dnf-install.log 2>/dev/null | tr '\n' ' ' | cut -c1-240)"
    exit 1
fi
if rpm -q sigilnest >/work/logs/rpm-query.log 2>&1; then
    emit PASS package-status "rpm reports $(cat /work/logs/rpm-query.log)"
else
    emit FAIL package-status "rpm -q sigilnest failed"
fi
for p in /usr/bin/sigilnest /usr/bin/sigilnest-gui \
    /usr/share/applications/com.sigilnest.launcher.desktop \
    /usr/share/metainfo/com.sigilnest.launcher.metainfo.xml; do
    if [[ -e "$p" ]]; then
        emit PASS "path:$(basename "$p")" "$p present"
    else
        emit FAIL "path:$(basename "$p")" "$p missing"
    fi
done
if command -v desktop-file-validate >/dev/null 2>&1; then
    if desktop-file-validate /usr/share/applications/com.sigilnest.launcher.desktop >/work/logs/desktop-validate.log 2>&1; then
        emit PASS desktop-file-validate "installed desktop entry valid"
    else
        emit FAIL desktop-file-validate "$(tr '\n' ' ' </work/logs/desktop-validate.log | cut -c1-300)"
    fi
else
    emit SKIP desktop-file-validate "desktop-file-validate not installed in $distro"
fi
if command -v appstreamcli >/dev/null 2>&1; then
    if appstreamcli validate --no-net /usr/share/metainfo/com.sigilnest.launcher.metainfo.xml >/work/logs/appstream.log 2>&1; then
        emit PASS appstreamcli-validate "installed metainfo valid"
    else
        emit FAIL appstreamcli-validate "$(tr '\n' ' ' </work/logs/appstream.log | cut -c1-300)"
    fi
else
    emit SKIP appstreamcli-validate "appstreamcli not installed in $distro"
fi
if command -v rpmlint >/dev/null 2>&1; then
    rrc=0
    rpmlint "$artifact" >/work/logs/rpmlint.log 2>&1 || rrc=$?
    summary_line="$(grep -E 'packages and [0-9]+ specfiles checked' /work/logs/rpmlint.log 2>/dev/null | tail -n 1 | sed 's/^ *//' || true)"
    if [[ "$rrc" -eq 0 ]] && grep -q '0 errors' <<< "$summary_line"; then
        emit PASS rpmlint "${summary_line:-rpmlint exited 0}"
    else
        emit FAIL rpmlint "${summary_line:-rpmlint exited $rrc}"
    fi
else
    emit SKIP rpmlint "rpmlint not installed in $distro"
fi
exit 0
SCRIPT
            ;;
        arch)
            cat > "$outfile" <<'SCRIPT'
#!/usr/bin/env bash
set -uo pipefail
mkdir -p /work/logs
results=/work/logs/install-results.txt
: > "$results"
emit() { printf '%s|%s|%s\n' "$1" "$2" "${3:-}" >> "$results"; }
artifact="${ARTIFACT:?ARTIFACT not set}"
distro="${DISTRO_NAME:-unknown}"
# Drop DownloadUser (chown of the download dir fails in the unprivileged
# rootfs namespace) and NoExtract (docs/man are verified from the package).
pacman_conf=/work/pacman.conf
if [[ -f /etc/pacman.conf ]]; then
    sed -e '/^DownloadUser/d' -e '/^NoExtract/d' /etc/pacman.conf > "$pacman_conf"
else
    pacman_conf=/etc/pacman.conf
fi
if pacman --config "$pacman_conf" -Sy --noconfirm >/work/logs/pacman-sync.log 2>&1; then
    emit PASS pacman-sync "package database synced"
else
    emit SKIP pacman-sync "pacman -Sy failed: $(tail -n 1 /work/logs/pacman-sync.log 2>/dev/null | cut -c1-240)"
fi
if pacman --config "$pacman_conf" -S --noconfirm --needed fontconfig hicolor-icon-theme >/work/logs/pacman-deps.log 2>&1; then
    emit PASS pacman-deps "runtime dependencies available (fontconfig, hicolor-icon-theme)"
else
    emit SKIP pacman-deps "runtime dependencies not fetched: $(tail -n 1 /work/logs/pacman-deps.log 2>/dev/null | cut -c1-240)"
fi
if pacman --config "$pacman_conf" -U --noconfirm "$artifact" >/work/logs/pacman-install.log 2>&1; then
    emit PASS package-install "pacman installed $(basename "$artifact")"
else
    emit FAIL package-install "pacman -U failed: $(tail -n 2 /work/logs/pacman-install.log 2>/dev/null | tr '\n' ' ' | cut -c1-240)"
    exit 1
fi
if pacman -Q sigilnest-bin >/work/logs/pacman-query.log 2>&1; then
    emit PASS package-status "pacman reports $(cat /work/logs/pacman-query.log)"
elif pacman -Q sigilnest >/work/logs/pacman-query.log 2>&1; then
    emit PASS package-status "pacman reports $(cat /work/logs/pacman-query.log)"
else
    emit FAIL package-status "pacman -Q sigilnest/sigilnest-bin failed"
fi
for p in /usr/bin/sigilnest /usr/bin/sigilnest-gui \
    /usr/share/applications/com.sigilnest.launcher.desktop \
    /usr/share/metainfo/com.sigilnest.launcher.metainfo.xml; do
    if [[ -e "$p" ]]; then
        emit PASS "path:$(basename "$p")" "$p present"
    else
        emit FAIL "path:$(basename "$p")" "$p missing"
    fi
done
if command -v desktop-file-validate >/dev/null 2>&1; then
    if desktop-file-validate /usr/share/applications/com.sigilnest.launcher.desktop >/work/logs/desktop-validate.log 2>&1; then
        emit PASS desktop-file-validate "installed desktop entry valid"
    else
        emit FAIL desktop-file-validate "$(tr '\n' ' ' </work/logs/desktop-validate.log | cut -c1-300)"
    fi
else
    emit SKIP desktop-file-validate "desktop-file-validate not installed in $distro"
fi
if command -v appstreamcli >/dev/null 2>&1; then
    if appstreamcli validate --no-net /usr/share/metainfo/com.sigilnest.launcher.metainfo.xml >/work/logs/appstream.log 2>&1; then
        emit PASS appstreamcli-validate "installed metainfo valid"
    else
        emit FAIL appstreamcli-validate "$(tr '\n' ' ' </work/logs/appstream.log | cut -c1-300)"
    fi
else
    emit SKIP appstreamcli-validate "appstreamcli not installed in $distro"
fi
if command -v namcap >/dev/null 2>&1; then
    nrc=0
    namcap "$artifact" >/work/logs/namcap.log 2>&1 || nrc=$?
    if [[ "$nrc" -eq 0 ]]; then
        emit PASS namcap "namcap reported no errors"
    else
        emit FAIL namcap "namcap exited $nrc: $(head -n 2 /work/logs/namcap.log 2>/dev/null | tr '\n' ' ' | cut -c1-240)"
    fi
else
    emit SKIP namcap "namcap not installed in $distro"
fi
exit 0
SCRIPT
            ;;
        *)
            linux_die "unsupported package format" "$fmt"
            ;;
    esac
    chmod 0755 "$outfile"
}

generate_user_script() {
    local outfile="$1"
    mkdir -p "$(dirname "$outfile")"
    cat > "$outfile" <<'SCRIPT'
#!/usr/bin/env bash
set -uo pipefail
mkdir -p /work/logs 2>/dev/null || true
results=/work/logs/user-results.txt
: > "$results"
emit() { printf '%s|%s|%s\n' "$1" "$2" "${3:-}" >> "$results"; }
expected="${EXPECTED_VERSION:?EXPECTED_VERSION not set}"
distro="${DISTRO_NAME:-unknown}"
client_id="5754860b-7eec-470b-9c2f-87a49f5e1160"
export SIGILNEST_LOG=error
RUN_OUT=""
RUN_RC=0
run_bin() {
    RUN_OUT=""
    RUN_RC=0
    if RUN_OUT="$(cd /work/empty-cwd 2>/dev/null && "$@" 2>&1)"; then
        RUN_RC=0
    else
        RUN_RC=$?
    fi
}
uid="$(id -u 2>/dev/null || echo unknown)"
if [[ "$uid" == "1000" ]]; then
    emit PASS unprivileged-uid "running as uid 1000 in $distro"
else
    emit FAIL unprivileged-uid "running as uid $uid, expected 1000"
fi
bin="$(command -v sigilnest 2>/dev/null || true)"
gui_bin="$(command -v sigilnest-gui 2>/dev/null || true)"
if [[ -n "$bin" && -x "$bin" ]]; then
    emit PASS binary-path "$bin"
else
    emit FAIL binary-path "sigilnest not found on PATH"
fi
if [[ -n "$gui_bin" && -x "$gui_bin" ]]; then
    emit PASS gui-binary "$gui_bin present and executable"
else
    emit FAIL gui-binary "sigilnest-gui not found on PATH"
fi
if [[ -n "$bin" ]]; then
    run_bin "$bin" --data-dir /work/user-data --help
    if [[ "$RUN_RC" -eq 0 && "$RUN_OUT" == *"Usage: sigilnest"* && "$RUN_OUT" == *"self-test"* ]]; then
        emit PASS cli-help "usage shown from unrelated CWD"
    else
        emit FAIL cli-help "exit=$RUN_RC or missing usage text"
    fi
    run_bin "$bin" --data-dir /work/user-data version
    if [[ "$RUN_RC" -eq 0 && "$RUN_OUT" == *"SigilNest ${expected}"* ]]; then
        emit PASS cli-version "reports SigilNest ${expected}"
    else
        emit FAIL cli-version "exit=$RUN_RC output did not match SigilNest ${expected}"
    fi
    run_bin "$bin" --data-dir /work/user-data self-test
    if [[ "$RUN_RC" -eq 0 && "$RUN_OUT" == *"Rune self-test:"* && "$RUN_OUT" == *"checks passed"* ]]; then
        emit PASS cli-self-test "Rune self-test passed"
    else
        emit FAIL cli-self-test "exit=$RUN_RC output did not report passing self-test"
    fi
    run_bin "$bin" --data-dir /work/user-data accounts status
    if [[ "$RUN_RC" -eq 0 && "$RUN_OUT" == *"Microsoft application ID: $client_id"* && "$RUN_OUT" == *"Microsoft application ID source: bundled"* ]]; then
        emit PASS accounts-status "bundled client ID and source reported"
    else
        emit FAIL accounts-status "exit=$RUN_RC missing bundled client ID or source"
    fi
    if printf '%s\n' "$RUN_OUT" | grep -qiE 'access_token|refresh_token|bearer '; then
        emit FAIL accounts-status-secrets "token-like output detected"
    else
        emit PASS accounts-status-secrets "no token-like output"
    fi
    if command -v ldd >/dev/null 2>&1; then
        if ldd "$bin" 2>&1 | grep -q 'not found'; then
            emit FAIL ldd "unresolved shared library: $(ldd "$bin" 2>&1 | grep 'not found' | head -n 1)"
        else
            emit PASS ldd "all shared libraries resolved"
        fi
    else
        emit SKIP ldd "ldd not installed in $distro"
    fi
    run_bin "$bin" accounts add-offline RootfsTester
    if [[ "$RUN_RC" -eq 0 ]]; then
        emit PASS offline-account-add "added offline account with isolated HOME/XDG"
    else
        emit FAIL offline-account-add "exit=$RUN_RC: $(printf '%s\n' "$RUN_OUT" | head -n 1)"
    fi
    if [[ -d "${XDG_DATA_HOME:-}/sigilnest" ]]; then
        emit PASS data-dir-default "default data stored under XDG_DATA_HOME/sigilnest"
    else
        emit FAIL data-dir-default "XDG_DATA_HOME/sigilnest not created"
    fi
    run_bin "$bin" accounts list
    if [[ "$RUN_RC" -eq 0 && "$RUN_OUT" == *"RootfsTester"* ]]; then
        emit PASS offline-account-list "offline account persisted across runs"
    else
        emit FAIL offline-account-list "exit=$RUN_RC account not listed"
    fi
    if [[ -e "${HOME:-/nonexistent}/.local/share/sigilnest" ]]; then
        emit FAIL home-fallback "data written to HOME fallback despite XDG_DATA_HOME"
    else
        emit PASS home-fallback "nothing written to HOME fallback"
    fi
fi
desktop=/usr/share/applications/com.sigilnest.launcher.desktop
if [[ -f "$desktop" ]]; then
    if grep -qx 'Exec=sigilnest gui' "$desktop" && grep -qx 'Icon=com.sigilnest.launcher' "$desktop" \
        && grep -qx 'Name=SigilNest' "$desktop"; then
        emit PASS desktop-entry "installed desktop entry preserves Name/Icon/Exec"
    else
        emit FAIL desktop-entry "unexpected Name/Icon/Exec in installed desktop entry"
    fi
else
    emit FAIL desktop-entry "$desktop missing"
fi
if [[ -f /usr/share/metainfo/com.sigilnest.launcher.metainfo.xml ]]; then
    emit PASS metainfo "installed metainfo present"
else
    emit FAIL metainfo "/usr/share/metainfo/com.sigilnest.launcher.metainfo.xml missing"
fi
if [[ -f /usr/share/icons/hicolor/scalable/apps/com.sigilnest.launcher.svg ]]; then
    emit PASS icons-scalable "installed scalable SVG icon present"
else
    emit FAIL icons-scalable "installed scalable SVG icon missing"
fi
if compgen -G "/usr/share/icons/hicolor/*/apps/com.sigilnest.launcher.png" >/dev/null 2>&1; then
    emit PASS icons-png "installed hicolor PNG icons present"
else
    emit FAIL icons-png "installed hicolor PNG icons missing"
fi
exit 0
SCRIPT
    chmod 0755 "$outfile"
}

EMITTED_FAILS=0
emit_results_file() {
    local results_file="$1" distro="$2"
    [[ -f "$results_file" ]] || return 1
    local st name detail
    while IFS='|' read -r st name detail; do
        [[ -n "$st" ]] || continue
        case "$st" in
            PASS|FAIL|SKIP) ;;
            *) continue ;;
        esac
        [[ "$st" == "FAIL" ]] && EMITTED_FAILS=$((EMITTED_FAILS + 1))
        emit_check "$st" "$distro:$name" "$detail"
    done < "$results_file"
    return 0
}

rootfs_ensure_writable_dirs() {
    local distro="$1" rootfs
    rootfs="$(rootfs_dir "$distro")"
    find "$rootfs" -type d ! -perm -u+w -exec chmod u+w {} + 2>/dev/null || true
}

run_rootfs_matrix() {
    local fmt="$1" artifact="$2"
    shift 2
    local distros=("$@")
    local base distro d_dir work rootfs_log install_rc user_rc emitted_fail rf tail_detail
    base="$(basename "$artifact")"
    for distro in "${distros[@]}"; do
        d_dir="$fmt_dir/$distro"
        work="$d_dir/work"
        rm -rf "$d_dir" "$work"
        mkdir -p "$d_dir/logs" "$work/main" "$work/scripts" "$work/logs" "$work/empty-cwd" \
            "$work/tester-home" "$work/tester-tmp" "$work/tester-xdg-data" \
            "$work/tester-xdg-config" "$work/tester-xdg-cache" "$work/tester-xdg-state" \
            "$work/tester-xdg-runtime"
        chmod 0700 "$work/tester-xdg-runtime" 2>/dev/null || true
        cp "$artifact" "$work/main/$base"
        generate_install_script "$fmt" "$work/scripts/install.sh"
        generate_user_script "$work/scripts/run.sh"
        fmt_log "[INFO] rootfs: $distro clean install/lifecycle checks (work: formats/$fmt/$distro)"
        rootfs_log="$d_dir/rootfs-fetch.log"
        if ! rootfs_fetch "$distro" >/dev/null 2>"$rootfs_log"; then
            emit_check FAIL "$distro:rootfs" "could not fetch pinned rootfs image (see formats/$fmt/$distro/rootfs-fetch.log)"
            rm -rf "$work"
            continue
        fi
        rootfs_ensure_writable_dirs "$distro"
        install_rc=0
        user_rc=0
        if ! SIGILNEST_LINUX_REPORT="" rootfs_run "$distro" --work "$work" --no-repo \
            --env "ARTIFACT=/work/main/$base" \
            --env "DISTRO_NAME=$distro" \
            --env "EXPECTED_VERSION=$version" \
            -- bash /work/scripts/install.sh >"$d_dir/install.log" 2>&1; then
            install_rc=1
        fi
        if [[ "$install_rc" -eq 0 ]]; then
            if ! SIGILNEST_LINUX_REPORT="" rootfs_run "$distro" --uid 1000 --work "$work" --no-repo \
                --chdir /work/empty-cwd \
                --env "HOME=/work/tester-home" \
                --env "XDG_DATA_HOME=/work/tester-xdg-data" \
                --env "XDG_CONFIG_HOME=/work/tester-xdg-config" \
                --env "XDG_CACHE_HOME=/work/tester-xdg-cache" \
                --env "XDG_STATE_HOME=/work/tester-xdg-state" \
                --env "XDG_RUNTIME_DIR=/work/tester-xdg-runtime" \
                --env "TMPDIR=/work/tester-tmp" \
                --env "ARTIFACT=/work/main/$base" \
                --env "DISTRO_NAME=$distro" \
                --env "EXPECTED_VERSION=$version" \
                -- bash /work/scripts/run.sh >"$d_dir/user.log" 2>&1; then
                user_rc=1
            fi
        fi
        # Leave the shared rootfs cache clean for the next run.
        case "$fmt" in
            deb)
                SIGILNEST_LINUX_REPORT="" rootfs_run "$distro" --work "$work" --no-repo -- \
                    bash -c 'dpkg --purge sigilnest >/dev/null 2>&1 || true' \
                    >"$d_dir/cleanup.log" 2>&1 || true
                ;;
            rpm)
                SIGILNEST_LINUX_REPORT="" rootfs_run "$distro" --work "$work" --no-repo -- \
                    bash -c 'rpm -e sigilnest >/dev/null 2>&1 || true' \
                    >"$d_dir/cleanup.log" 2>&1 || true
                ;;
            arch)
                SIGILNEST_LINUX_REPORT="" rootfs_run "$distro" --work "$work" --no-repo -- \
                    bash -c 'c=/work/pacman.conf; [[ -f "$c" ]] || c=/etc/pacman.conf; pacman --config "$c" -R --noconfirm sigilnest-bin >/dev/null 2>&1 || pacman --config "$c" -R --noconfirm sigilnest >/dev/null 2>&1 || true' \
                    >"$d_dir/cleanup.log" 2>&1 || true
                ;;
        esac
        if [[ -d "$work/logs" ]]; then
            cp -a "$work/logs/." "$d_dir/logs/" 2>/dev/null || true
        fi
        EMITTED_FAILS=0
        emitted_fail=0
        for rf in "$d_dir/logs/install-results.txt" "$d_dir/logs/user-results.txt"; do
            if [[ -f "$rf" ]]; then
                emit_results_file "$rf" "$distro" || true
            fi
        done
        [[ "$EMITTED_FAILS" -gt 0 ]] && emitted_fail=1
        if [[ "$install_rc" -ne 0 && "$emitted_fail" -eq 0 ]]; then
            tail_detail="$(tail -n 2 "$d_dir/install.log" 2>/dev/null | tr '\n' ' ' | cut -c1-240)"
            emit_check FAIL "$distro:install" "install step exited non-zero${tail_detail:+: $tail_detail}"
            emitted_fail=1
        fi
        if [[ "$user_rc" -ne 0 && "$emitted_fail" -eq 0 ]]; then
            tail_detail="$(tail -n 2 "$d_dir/user.log" 2>/dev/null | tr '\n' ' ' | cut -c1-240)"
            emit_check FAIL "$distro:user" "user step exited non-zero${tail_detail:+: $tail_detail}"
            emitted_fail=1
        fi
        if [[ ! -f "$d_dir/logs/install-results.txt" && ! -f "$d_dir/logs/user-results.txt" && "$emitted_fail" -eq 0 ]]; then
            emit_check FAIL "$distro:checks" "no check results produced"
        fi
        if [[ "$keep_failed" -eq 1 && ( "$install_rc" -ne 0 || "$user_rc" -ne 0 || "$emitted_fail" -ne 0 ) ]]; then
            fmt_log "[INFO] kept rootfs work dir: formats/$fmt/$distro/work"
        else
            rm -rf "$work"
        fi
    done
}

run_container_matrix() {
    local fmt="$1" artifact="$2"
    shift 2
    local distros=("$@")
    local distro d_dir rc emitted_fail rf tail_detail
    for distro in "${distros[@]}"; do
        d_dir="$fmt_dir/$distro"
        rm -rf "$d_dir"
        mkdir -p "$d_dir"
        generate_install_script "$fmt" "$d_dir/install.sh"
        generate_user_script "$d_dir/run.sh"
        fmt_log "[INFO] container: $distro clean install/lifecycle checks via $backend"
        local -a clean_args=(
            --engine "$backend"
            --distro "$distro"
            --artifact "$artifact"
            --output "$d_dir"
            --install-script "$d_dir/install.sh"
            --run-script "$d_dir/run.sh"
        )
        [[ "$keep_failed" -eq 1 ]] && clean_args+=(--keep-failed)
        rc=0
        env -u SIGILNEST_LINUX_REPORT bash "$script_dir/docker/run-clean.sh" "${clean_args[@]}" \
            >"$d_dir/run-clean.log" 2>&1 || rc=$?
        EMITTED_FAILS=0
        emitted_fail=0
        for rf in "$d_dir/logs/install-results.txt" "$d_dir/logs/user-results.txt"; do
            if [[ -f "$rf" ]]; then
                emit_results_file "$rf" "$distro" || true
            fi
        done
        [[ "$EMITTED_FAILS" -gt 0 ]] && emitted_fail=1
        if [[ "$rc" -ne 0 && "$emitted_fail" -eq 0 ]]; then
            tail_detail="$(tail -n 2 "$d_dir/run-clean.log" 2>/dev/null | tr '\n' ' ' | cut -c1-240)"
            emit_check FAIL "$distro:container" "run-clean exited $rc${tail_detail:+: $tail_detail}"
            emitted_fail=1
        fi
        if [[ ! -f "$d_dir/logs/install-results.txt" && ! -f "$d_dir/logs/user-results.txt" && "$emitted_fail" -eq 0 ]]; then
            emit_check FAIL "$distro:container" "no check results collected (see formats/$fmt/$distro/run-clean.log)"
        fi
    done
}

run_builtin_desktop() {
    local desktop="$repo/packaging/linux/desktop/com.sigilnest.launcher.desktop"
    local metainfo="$repo/packaging/linux/desktop/com.sigilnest.launcher.metainfo.xml"
    local svg="$repo/ui/assets/sigilnest-app-icon.svg"
    if [[ ! -f "$desktop" || ! -f "$metainfo" ]]; then
        emit_check FAIL "host:desktop-assets" "desktop entry or metainfo missing under packaging/linux/desktop"
        return 0
    fi
    if linux_have desktop-file-validate; then
        if desktop-file-validate "$desktop" >"$fmt_dir/desktop-validate.log" 2>&1; then
            emit_check PASS "host:desktop-file-validate" "source desktop entry valid"
        else
            emit_check FAIL "host:desktop-file-validate" "$(tr '\n' ' ' <"$fmt_dir/desktop-validate.log" | cut -c1-300)"
        fi
    else
        emit_check SKIP "host:desktop-file-validate" "desktop-file-validate not installed on host"
    fi
    if grep -qx 'Exec=sigilnest gui' "$desktop" && grep -qx 'Icon=com.sigilnest.launcher' "$desktop" \
        && grep -qx 'Name=SigilNest' "$desktop" && grep -qx 'TryExec=sigilnest' "$desktop"; then
        emit_check PASS "host:desktop-identity" "Name/Icon/Exec/TryExec match contract"
    else
        emit_check FAIL "host:desktop-identity" "unexpected Name/Icon/Exec/TryExec in desktop entry"
    fi
    local appstream_ok=0
    if linux_have appstreamcli; then
        if appstreamcli validate --no-net "$metainfo" >"$fmt_dir/appstream.log" 2>&1; then
            emit_check PASS "host:appstreamcli-validate" "source metainfo valid (host)"
        else
            emit_check FAIL "host:appstreamcli-validate" "$(tr '\n' ' ' <"$fmt_dir/appstream.log" | cut -c1-300)"
        fi
        appstream_ok=1
    elif [[ "$backend" == "rootfs" ]] && rootfs_fetch ubuntu2204 >/dev/null 2>&1; then
        local work="$fmt_dir/desktop-work"
        mkdir -p "$work"
        cp "$metainfo" "$work/com.sigilnest.launcher.metainfo.xml"
        local out="" rc=0
        out="$(SIGILNEST_LINUX_REPORT="" rootfs_run ubuntu2204 --work "$work" --no-repo -- bash -c '
            if ! command -v appstreamcli >/dev/null 2>&1; then
                echo SIGILNEST_MISSING_APPSTREAMCLI
                exit 127
            fi
            appstreamcli validate --no-net /work/com.sigilnest.launcher.metainfo.xml
        ' 2>&1)" || rc=$?
        printf '%s\n' "$out" > "$fmt_dir/appstream.log"
        if [[ "$rc" -eq 0 ]]; then
            emit_check PASS "host:appstreamcli-validate" "source metainfo valid (ubuntu2204 rootfs)"
        elif [[ "$rc" -eq 127 || "$out" == *SIGILNEST_MISSING_APPSTREAMCLI* ]]; then
            emit_check SKIP "host:appstreamcli-validate" "appstreamcli not installed in ubuntu2204 rootfs"
        else
            emit_check FAIL "host:appstreamcli-validate" "$(printf '%s\n' "$out" | tr '\n' ' ' | cut -c1-300)"
        fi
        rm -rf "$work"
        appstream_ok=1
    elif [[ "$backend" == "docker" || "$backend" == "podman" ]]; then
        local d_dir="$fmt_dir/container-desktop"
        mkdir -p "$d_dir"
        local rc=0
        env -u SIGILNEST_LINUX_REPORT bash "$script_dir/docker/run-clean.sh" \
            --engine "$backend" --distro ubuntu2204 --artifact "$repo/packaging/linux/desktop" \
            --output "$d_dir" \
            --run-cmd 'appstreamcli validate --no-net "/artifact/desktop/com.sigilnest.launcher.metainfo.xml"' \
            >"$d_dir/run-clean.log" 2>&1 || rc=$?
        if [[ "$rc" -eq 0 ]]; then
            emit_check PASS "host:appstreamcli-validate" "source metainfo valid (ubuntu2204 container)"
        else
            emit_check FAIL "host:appstreamcli-validate" "container appstreamcli validation failed (see formats/desktop/container-desktop/run-clean.log)"
        fi
        appstream_ok=1
    fi
    if [[ "$appstream_ok" -eq 0 ]]; then
        emit_check SKIP "host:appstreamcli-validate" "appstreamcli not available on host or ubuntu2204 rootfs/container"
    fi
    local assets_ok=1 asset_detail="" size png
    if [[ ! -f "$svg" ]]; then
        assets_ok=0
        asset_detail+="scalable svg missing; "
    fi
    for size in 16 24 32 48 64 128 256 512; do
        png="$repo/assets/branding/png/sigilnest-$size.png"
        if [[ ! -f "$png" ]]; then
            assets_ok=0
            asset_detail+="png-$size missing; "
        fi
    done
    if ! grep -q "<id>com.sigilnest.launcher</id>" "$metainfo"; then
        assets_ok=0
        asset_detail+="metainfo id mismatch; "
    fi
    if ! grep -q "<release version=\"${version}\"" "$metainfo"; then
        assets_ok=0
        asset_detail+="metainfo release version != ${version}; "
    fi
    if [[ "$assets_ok" -eq 1 ]]; then
        emit_check PASS "host:desktop-assets" "desktop entry, metainfo and icon assets present for ${version}"
    else
        emit_check FAIL "host:desktop-assets" "${asset_detail%; }"
    fi
}

run_builtin_flatpak() {
    local artifact="$1"
    if [[ -z "$artifact" || ! -e "$artifact" ]]; then
        if linux_have flatpak; then
            emit_check FAIL "host:flatpak-artifact" "flatpak artifact missing (expected com.sigilnest.launcher-${version}-${arch}.flatpak)"
        else
            emit_check SKIP "host:flatpak" "flatpak CLI and flatpak artifact/build script are not available"
        fi
        return 0
    fi
    if ! linux_have flatpak; then
        emit_check SKIP "host:flatpak" "flatpak CLI not installed on host (artifact present: $(basename "$artifact"))"
        return 0
    fi
    local base
    base="$(basename "$artifact")"
    if [[ "$base" != com.sigilnest.launcher-*.flatpak ]]; then
        emit_check FAIL "host:flatpak-name" "unexpected artifact name $base"
        return 0
    fi
    emit_check PASS "host:flatpak-name" "artifact name matches contract"
    local fenv="$fmt_dir/flatpak-env"
    mkdir -p "$fenv/home" "$fenv/data" "$fenv/config" "$fenv/cache" "$fenv/runtime" "$fenv/tmp"
    chmod 0700 "$fenv/runtime"
    if env -i \
        PATH="/usr/local/bin:/usr/bin:/bin" \
        HOME="$fenv/home" \
        XDG_DATA_HOME="$fenv/data" \
        XDG_CONFIG_HOME="$fenv/config" \
        XDG_CACHE_HOME="$fenv/cache" \
        XDG_RUNTIME_DIR="$fenv/runtime" \
        TMPDIR="$fenv/tmp" \
        LANG="${LANG:-C.UTF-8}" \
        flatpak install --user --noninteractive --reinstall --no-deps "$artifact" \
        >"$fmt_dir/flatpak-install.log" 2>&1; then
        emit_check PASS "host:flatpak-install" "installed into isolated user flatpak root"
    else
        emit_check FAIL "host:flatpak-install" "$(tail -n 2 "$fmt_dir/flatpak-install.log" | tr '\n' ' ' | cut -c1-240)"
    fi
}

# ---------------------------------------------------------------------------
# Per-format worker
# ---------------------------------------------------------------------------
run_format() {
    fmt_name="$1"
    fmt_dir="$2"
    mkdir -p "$fmt_dir"
    : > "$fmt_dir/test.log"
    : > "$fmt_dir/report.txt"
    worker_start="$(date +%s)"
    local fmt="$fmt_name"
    local artifact="" exit_code=0 reason="" mode="host-isolated" note=""
    local -a distros=()

    case "$fmt" in
        portable)
            distros=(host)
            note="host-isolated tar.gz runtime checks; rootfs/container not required for this format"
            ;;
        appimage)
            distros=(host)
            note="host-isolated AppImage checks (FUSE/extract-and-run); container/rootfs FUSE not assumed"
            ;;
        flatpak)
            distros=(host)
            note="host-isolated Flatpak checks; flatpak CLI required on host"
            ;;
        desktop)
            distros=(host)
            note="host-isolated desktop entry/metainfo/icon validation"
            ;;
        deb)
            if [[ "$quick" -eq 1 ]]; then
                distros=($QUICK_DEB_DISTROS)
            else
                distros=($FULL_DEB_DISTROS)
            fi
            if [[ "$backend" == "docker" || "$backend" == "podman" ]]; then
                mode="container"
                note="disposable $backend container per distro (install root, run uid 1000)"
            else
                mode="rootfs-harness"
                note="clean pinned rootfs per distro (install fake root, run uid 1000)"
            fi
            ;;
        rpm)
            distros=($RPM_DISTROS)
            if [[ "$backend" == "docker" || "$backend" == "podman" ]]; then
                mode="container"
                note="disposable $backend container per distro (install root, run uid 1000)"
            else
                mode="rootfs-harness"
                note="clean pinned rootfs per distro (install fake root, run uid 1000)"
            fi
            ;;
        arch)
            distros=($ARCH_DISTROS)
            if [[ "$backend" == "docker" || "$backend" == "podman" ]]; then
                mode="container"
                note="disposable $backend container per distro (install root, run uid 1000)"
            else
                mode="rootfs-harness"
                note="clean pinned rootfs per distro (install fake root, run uid 1000)"
            fi
            ;;
    esac

    if [[ "$fmt" == "desktop" ]]; then
        if [[ -f "$script_dir/test-desktop.sh" ]]; then
            fmt_log "[INFO] desktop: running scripts/linux/test-desktop.sh"
            run_child_report bash "$script_dir/test-desktop.sh" || exit_code=$?
        else
            run_builtin_desktop
        fi
        finish_format "$exit_code" "" "$reason" "$mode" "$note" "${distros[@]}"
        return 0
    fi

    if [[ "$fmt" == "flatpak" ]]; then
        artifact="$(find_artifact flatpak)"
        if [[ -z "$artifact" || ! -e "$artifact" ]]; then
            if [[ "$no_build" -eq 1 ]]; then
                local expected_flatpak="$(find_artifact flatpak)"
                if [[ -z "$expected_flatpak" ]]; then
                    expected_flatpak="${canonical_out_dir}/com.sigilnest.launcher-${version}-${arch}.flatpak"
                fi
                fmt_log "[FAIL] artifact: missing $(rel_path "$expected_flatpak") (--no-build set)"
                finish_format 1 "" "artifact missing (--no-build)" "$mode" "$note" "${distros[@]}"
                return 0
            fi
            if [[ -f "$repo/scripts/linux/build-flatpak.sh" ]]; then
                build_format_artifact flatpak || exit_code=$?
                if [[ "$exit_code" -ne 0 ]]; then
                    fmt_log "[FAIL] build: build-flatpak.sh exited $exit_code (see formats/flatpak/build.log)"
                    finish_format "$exit_code" "" "build-flatpak.sh failed" "$mode" "$note" "${distros[@]}"
                    return 0
                fi
                artifact="$(find_artifact_in flatpak "$fmt_dir/artifacts")"
            fi
        fi
        if [[ -f "$script_dir/test-flatpak.sh" ]]; then
            if [[ -n "$artifact" && -e "$artifact" ]]; then
                fmt_log "[INFO] flatpak: running scripts/linux/test-flatpak.sh"
                run_child_report bash "$script_dir/test-flatpak.sh" --artifact "$artifact" || exit_code=$?
            else
                fmt_log "[INFO] flatpak: running scripts/linux/test-flatpak.sh (no artifact passed)"
                run_child_report bash "$script_dir/test-flatpak.sh" || exit_code=$?
            fi
        else
            run_builtin_flatpak "$artifact"
        fi
        finish_format "$exit_code" "$artifact" "$reason" "$mode" "$note" "${distros[@]}"
        return 0
    fi

    # Formats with a build artifact: portable, appimage, deb, rpm, arch.
    artifact="$(find_artifact "$fmt")"
    local needs_build=0
    if [[ -z "$artifact" || ! -e "$artifact" ]]; then
        needs_build=1
    fi
    if [[ "$baseline_rebuilt" -eq 1 && "$no_build" -eq 0 ]]; then
        needs_build=1
    fi
    if [[ "$needs_build" -eq 1 ]]; then
        if [[ "$no_build" -eq 1 ]]; then
            local expected="$(find_artifact "$fmt")"
            fmt_log "[FAIL] artifact: missing $(rel_path "$expected") (--no-build set)"
            finish_format 1 "" "artifact missing (--no-build)" "$mode" "$note" "${distros[@]}"
            return 0
        fi
        if [[ -f "$repo/scripts/linux/build-$fmt.sh" ]]; then
            build_format_artifact "$fmt" || exit_code=$?
            if [[ "$exit_code" -ne 0 ]]; then
                fmt_log "[FAIL] build: build-$fmt.sh exited $exit_code (see formats/$fmt/build.log)"
                finish_format "$exit_code" "" "build-$fmt.sh failed" "$mode" "$note" "${distros[@]}"
                return 0
            fi
            artifact="$(find_artifact_in "$fmt" "$fmt_dir/artifacts")"
        fi
    fi
    if [[ -z "$artifact" || ! -e "$artifact" ]]; then
        local expected="$(find_artifact "$fmt")"
        if [[ -f "$repo/scripts/linux/test-$fmt.sh" ]]; then
            # Let the format's own script handle an artifact it builds itself.
            fmt_log "[INFO] artifact: $(rel_path "$expected") missing; delegating to test-$fmt.sh"
        else
            fmt_log "[FAIL] artifact: missing $(rel_path "$expected") and build-$fmt.sh not found"
            finish_format 1 "" "artifact missing and build-$fmt.sh not found" "$mode" "$note" "${distros[@]}"
            return 0
        fi
    fi

    case "$fmt" in
        deb|rpm|arch)
            if [[ "$backend" == "docker" || "$backend" == "podman" ]]; then
                if [[ -n "$artifact" && -e "$artifact" ]]; then
                    run_container_matrix "$fmt" "$artifact" "${distros[@]}"
                else
                    emit_check FAIL "$fmt:artifact" "artifact missing for container lifecycle"
                fi
            else
                if [[ "$fmt" == "deb" && -f "$script_dir/test-deb.sh" && -n "$artifact" && -e "$artifact" ]]; then
                    fmt_log "[INFO] deb: running scripts/linux/test-deb.sh --distros \"${distros[*]}\""
                    run_child_report bash "$script_dir/test-deb.sh" --artifact "$artifact" --distros "${distros[*]}" || exit_code=$?
                elif [[ "$fmt" == "rpm" && -f "$script_dir/test-rpm.sh" && -n "$artifact" && -e "$artifact" ]]; then
                    fmt_log "[INFO] rpm: running scripts/linux/test-rpm.sh"
                    run_child_report bash "$script_dir/test-rpm.sh" --artifact "$artifact" || exit_code=$?
                elif [[ "$fmt" == "arch" && -f "$script_dir/test-arch.sh" && -n "$artifact" && -e "$artifact" ]]; then
                    fmt_log "[INFO] arch: running scripts/linux/test-arch.sh"
                    local -a arch_args=(--artifact "$artifact")
                    if [[ "$quick" -eq 1 ]]; then
                        arch_args+=(--skip-source-build)
                    fi
                    run_child_report bash "$script_dir/test-arch.sh" "${arch_args[@]}" || exit_code=$?
                else
                    if [[ -n "$artifact" && -e "$artifact" ]]; then
                        run_rootfs_matrix "$fmt" "$artifact" "${distros[@]}"
                    else
                        emit_check FAIL "$fmt:artifact" "artifact missing for rootfs lifecycle"
                    fi
                fi
            fi
            ;;
        portable|appimage)
            if [[ -f "$script_dir/test-$fmt.sh" ]]; then
                fmt_log "[INFO] $fmt: running scripts/linux/test-$fmt.sh (host-isolated)"
                if [[ -n "$artifact" && -e "$artifact" ]]; then
                    run_child_report bash "$script_dir/test-$fmt.sh" --artifact "$artifact" || exit_code=$?
                else
                    run_child_report bash "$script_dir/test-$fmt.sh" || exit_code=$?
                fi
            else
                emit_check SKIP "$fmt:test-script" "scripts/linux/test-$fmt.sh not present; cannot run $fmt checks"
            fi
            ;;
    esac

    finish_format "$exit_code" "$artifact" "$reason" "$mode" "$note" "${distros[@]}"
    return 0
}

# ---------------------------------------------------------------------------
# Run workers with bounded parallelism
# ---------------------------------------------------------------------------
mkdir -p "$output_dir/formats"
declare -a worker_pids=()
declare -a short_tmp_links=()
active=0
for fmt in "${formats[@]}"; do
    if [[ "$active" -ge "$jobs" ]]; then
        wait -n || true
        active=$((active - 1))
    fi
    fmt_dir="$output_dir/formats/$fmt"
    mkdir -p "$fmt_dir/tmp"
    (
        set +e
        # Keep format scratch, intermediate package builds and any generated
        # test artifacts under the report directory instead of the shared /tmp
        # tmpfs, shared dist/linux/build tree and dist/linux/out; successful runs
        # clean scratch/build dirs, failed runs preserve them.
        # Unix sockets (sway Wayland/IPC) must fit in sun_path (~108 bytes), so
        # expose the report scratch dir through a short /tmp symlink instead of
        # using the long report path directly.
        short_tmp="/tmp/sg-${fmt}-$$"
        ln -sfn "$fmt_dir/tmp" "$short_tmp"
        short_tmp_links+=("$short_tmp")
        export TMPDIR="$short_tmp"
        export SIGILNEST_BUILD_DIR="$fmt_dir/build"
        export SIGILNEST_OUT_DIR="$fmt_dir/artifacts"
        mkdir -p "$fmt_dir/build" "$fmt_dir/artifacts"
        run_format "$fmt" "$fmt_dir"
        exit 0
    ) 2>&1 | sed -u "s/^/[$fmt] /" &
    worker_pids+=("$!")
    active=$((active + 1))
done
for pid in "${worker_pids[@]}"; do
    wait "$pid" || true
done
for link in "${short_tmp_links[@]:-}"; do
    [[ -n "$link" ]] && rm -f -- "$link"
done

# ---------------------------------------------------------------------------
# Aggregate results, emit contract summary, write summary.json + summary.txt
# ---------------------------------------------------------------------------
formats_ok=0
formats_failed=0
formats_skipped=0
declare -a result_files=()
for fmt in "${formats[@]}"; do
    result_file="$output_dir/formats/$fmt/result.json"
    if [[ ! -f "$result_file" ]] || ! jq -e . "$result_file" >/dev/null 2>&1; then
        jq -n --arg name "$fmt" --arg log "formats/$fmt/test.log" \
            '{name:$name,status:"failed",artifact:null,log:$log,report:null,reason:"worker produced no result.json",backend_mode:"unknown",pass:0,fail:1,skip:0,duration_seconds:0,distros:{host:{status:"failed",pass:0,fail:1,skip:0,backend_mode:"unknown",note:"worker produced no result.json"}}}' \
            > "$result_file"
    fi
    result_files+=("$result_file")
    status="$(jq -r '.status' "$result_file")"
    pass="$(jq -r '.pass' "$result_file")"
    fail="$(jq -r '.fail' "$result_file")"
    skip="$(jq -r '.skip' "$result_file")"
    reason="$(jq -r '.reason // empty' "$result_file")"
    if [[ "$status" != "failed" ]]; then
        rm -rf "$output_dir/formats/$fmt/tmp" "$output_dir/formats/$fmt/build"
    fi
    case "$status" in
        passed)
            formats_ok=$((formats_ok + 1))
            linux_pass "$fmt" "pass=$pass fail=$fail skip=$skip (formats/$fmt/test.log)"
            ;;
        skipped)
            formats_skipped=$((formats_skipped + 1))
            linux_skip "$fmt" "${reason:-no checks applicable}"
            ;;
        *)
            formats_failed=$((formats_failed + 1))
            detail="pass=$pass fail=$fail skip=$skip"
            [[ -n "$reason" ]] && detail+="; $reason"
            detail+=" (log: formats/$fmt/test.log)"
            linux_fail "$fmt" "$detail"
            ;;
    esac
done

formats_json="$(jq -s 'reduce .[] as $f ({}; .[$f.name] = $f)' "${result_files[@]}")"
distro_matrix_json="$(jq 'with_entries(.value = .value.distros)' <<< "$formats_json")"
total_pass="$(jq '[.[] | .pass] | add // 0' <<< "$formats_json")"
total_fail="$(jq '[.[] | .fail] | add // 0' <<< "$formats_json")"
total_skip="$(jq '[.[] | .skip] | add // 0' <<< "$formats_json")"
overall_end="$(date +%s)"
overall_duration=$((overall_end - overall_start))
summary_success=false
if [[ "$formats_failed" -eq 0 && "$total_fail" -eq 0 && "$baseline_build_status" != "failed" ]]; then
    summary_success=true
fi

jq -n \
    --arg schema "sigilnest.m444.local-test.v1" \
    --arg generated_utc "$generated_utc" \
    --arg backend "$backend" \
    --arg backend_requested "$backend_req" \
    --arg backend_detail "$(linux_redact "$backend_detail")" \
    --arg arch "$arch" \
    --arg version "$version" \
    --arg commit "$commit" \
    --arg output_dir "$(rel_path "$output_dir")" \
    --argjson jobs "$jobs" \
    --argjson pass "$total_pass" \
    --argjson fail "$total_fail" \
    --argjson skip "$total_skip" \
    --argjson formats_ok "$formats_ok" \
    --argjson formats_failed "$formats_failed" \
    --argjson formats_skipped "$formats_skipped" \
    --argjson duration "$overall_duration" \
    --argjson success "$summary_success" \
    --arg baseline_status "$baseline_build_status" \
    --arg baseline_staged "$(rel_path "$stage/usr/bin/sigilnest")" \
    --arg baseline_info "$(rel_path "$build_info")" \
    --argjson baseline_rebuilt "$( [[ "$baseline_rebuilt" -eq 1 ]] && echo true || echo false )" \
    --arg disk_available "$(disk_available)" \
    --arg tools "$(tool_list "${host_tools[@]}")" \
    --argjson formats "$formats_json" \
    --argjson distro_matrix "$distro_matrix_json" \
    '{
        schema: $schema,
        generated_utc: $generated_utc,
        backend: $backend,
        backend_requested: $backend_requested,
        backend_detail: $backend_detail,
        arch: $arch,
        version: $version,
        commit: $commit,
        output_dir: $output_dir,
        jobs: $jobs,
        environment: {
            disk_available: $disk_available,
            tools: $tools
        },
        build: {
            baseline_status: $baseline_status,
            baseline_rebuilt: $baseline_rebuilt,
            staged_binary: $baseline_staged,
            build_info: $baseline_info
        },
        formats: $formats,
        distro_matrix: $distro_matrix,
        totals: {
            pass: $pass,
            fail: $fail,
            skip: $skip,
            formats_passed: $formats_ok,
            formats_failed: $formats_failed,
            formats_skipped: $formats_skipped
        },
        duration_seconds: $duration,
        success: $success
    }' > "$output_dir/summary.json"

jq -r '
    "SigilNest M4.4.4 local Linux verification",
    "Backend: \(.backend) (requested: \(.backend_requested))",
    "Backend detail: \(.backend_detail)",
    "Architecture: \(.arch)  Version: \(.version)  Commit: \(.commit)",
    "Baseline: \(.build.baseline_status) (rebuilt=\(.build.baseline_rebuilt)) staged=\(.build.staged_binary)",
    "Environment: disk=\(.environment.disk_available) \(.environment.tools)",
    "Jobs: \(.jobs)  Duration: \(.duration_seconds)s",
    "Totals: \(.totals.pass) passed, \(.totals.fail) failed, \(.totals.skip) skipped across \(.formats | length) format(s)",
    "Formats: \(.totals.formats_passed) passed, \(.totals.formats_failed) failed, \(.totals.formats_skipped) skipped",
    "",
    "Per-format results:",
    (.formats | to_entries[] | "  \(.value.name): \(.value.status) [pass=\(.value.pass) fail=\(.value.fail) skip=\(.value.skip) \(.value.duration_seconds)s] artifact=\(.value.artifact // "n/a") log=\(.value.log)" + (if .value.reason then " reason=\(.value.reason)" else "" end)),
    "",
    "Distro matrix:",
    (.distro_matrix | to_entries[] | .key as $fmt | .value | to_entries[] | "  \($fmt)/\(.key): \(.value.status) [pass=\(.value.pass) fail=\(.value.fail) skip=\(.value.skip)] mode=\(.value.backend_mode)" + (if .value.note then " note=\(.value.note)" else "" end)),
    "",
    (if (.formats | to_entries | map(select(.value.status == "failed")) | length) > 0 then
        "Failed format logs:",
        (.formats | to_entries[] | select(.value.status == "failed") | "  \(.key): \(.value.log)")
     else "Failed format logs: none" end),
    "",
    "Success: \(.success)"
' "$output_dir/summary.json" > "$output_dir/summary.txt"

linux_info "report" "$(rel_path "$output_dir")/summary.json"
linux_info "summary" "$(rel_path "$output_dir")/summary.txt"

if linux_summary; then
    exit 0
else
    exit 1
fi
