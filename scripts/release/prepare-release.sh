#!/usr/bin/env bash
# Prepare a SigilNest release in DRY-RUN mode only.
#
# Collects artifacts from one or more input directories, verifies checksums,
# metadata, versions, and source commits, and writes a dry-run manifest,
# combined SHA256SUMS, release notes draft, license inventory, SBOM, and report.
# Never creates tags, GitHub Releases, or publishes anything.
set -euo pipefail
# Globals assigned here are consumed by the sourced release libraries.
# shellcheck disable=SC2034

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$script_dir/lib/common.sh"
# shellcheck source=lib/artifacts.sh
source "$script_dir/lib/artifacts.sh"
# shellcheck source=lib/outputs.sh
source "$script_dir/lib/outputs.sh"

usage() {
    cat <<'EOF'
Usage: scripts/release/prepare-release.sh --version <version> --commit <sha> --dry-run
       [--artifacts-dir <dir>]... [--build-info-dir <dir>]... [--output <dir>]
       [--fixture] [--reproducibility-check] [--help]

Dry-run release preparation only. This script never creates tags, GitHub
Releases, or publishes artifacts; --dry-run is mandatory and publishing is not
implemented in this milestone.

Required:
  --version <version>      Version to release; must match Cargo.toml [package] version
  --commit <sha>           Source commit (full 40-hex, or a resolvable ref)
  --dry-run                Explicit acknowledgement that this is a dry run

Optional:
  --artifacts-dir <dir>    Directory containing release artifacts (repeatable).
                           Defaults to dist/linux/out. With --fixture and no
                           --artifacts-dir, synthetic fixtures are generated.
  --build-info-dir <dir>   Directory containing build-info key=value files
                           (repeatable). Defaults to <artifacts-dir>/build-info
                           or <artifacts-dir>/../build-info when present.
  --output <dir>           Output directory for dry-run files. Must be empty or
                           non-existent. Default:
                           dist/release/<version>-<shortcommit>-dry-run
  --fixture                Use clearly labeled synthetic fixtures. If
                           --artifacts-dir is supplied, it must contain
                           synthetic fixtures; otherwise fixtures are generated
                           in a temporary directory.
  --reproducibility-check  Compare two Linux portable tar.gz rebuilds from the
                           existing staged tree with a fixed SOURCE_DATE_EPOCH.
  --help                   Show this help

Exit status:
  0  all required artifacts present and every check passed
  1  verification failed (mixed commits, version mismatch, checksum mismatch,
     unknown/duplicate artifacts, missing required artifacts, etc.)

Failures still write release-manifest.json (status failed) and
release-report.md; combined SHA256SUMS, release notes, licenses, and SBOM are
withheld on failure.
EOF
}

version=""
commit_input=""
dry_run=0
fixture=0
repro_check=0
output=""
artifacts_dirs=()
build_info_dirs=()

while [[ $# -gt 0 ]]; do
    case "$1" in
        --version) version="${2:-}"; shift 2 ;;
        --version=*) version="${1#*=}"; shift ;;
        --commit) commit_input="${2:-}"; shift 2 ;;
        --commit=*) commit_input="${1#*=}"; shift ;;
        --dry-run) dry_run=1; shift ;;
        --artifacts-dir) artifacts_dirs+=("${2:-}"); shift 2 ;;
        --artifacts-dir=*) artifacts_dirs+=("${1#*=}"); shift ;;
        --build-info-dir) build_info_dirs+=("${2:-}"); shift 2 ;;
        --build-info-dir=*) build_info_dirs+=("${1#*=}"); shift ;;
        --output) output="${2:-}"; shift 2 ;;
        --output=*) output="${1#*=}"; shift ;;
        --fixture) fixture=1; shift ;;
        --reproducibility-check) repro_check=1; shift ;;
        --help|-h) usage; exit 0 ;;
        *) release_die "unknown argument" "$1 (use --help)" ;;
    esac
done

if [[ "$dry_run" != "1" ]]; then
    release_die "dry-run required" "publishing is not implemented in this milestone; pass --dry-run"
fi
[[ -n "$version" ]] || release_die "missing argument" "--version is required"
[[ -n "$commit_input" ]] || release_die "missing argument" "--commit is required"
release_validate_version "$version" || release_die "invalid version" "expected ^[0-9][A-Za-z0-9.+-]{0,63}$, got '$version'"

repo="$(release_repo_root)"
cargo_version="$(release_cargo_version)"
if [[ "$version" != "$cargo_version" ]]; then
    release_die "version mismatch" "--version '$version' does not match Cargo.toml [package] version '$cargo_version'"
fi

pkgrel="${SIGILNEST_PKGREL:-1}"
release_validate_pkgrel "$pkgrel" || release_die "invalid SIGILNEST_PKGREL" "expected digits, got '$pkgrel'"
debversion="$(release_version_deb "$version")"
rpmversion="$(release_version_rpm "$version")"
archver="$(release_version_arch "$version")"

if [[ -n "${SOURCE_DATE_EPOCH:-}" ]]; then
    if [[ ! "$SOURCE_DATE_EPOCH" =~ ^[0-9]+$ ]]; then
        release_die "invalid SOURCE_DATE_EPOCH" "expected numeric epoch, got '$SOURCE_DATE_EPOCH'"
    fi
    sde_json="$SOURCE_DATE_EPOCH"
else
    sde_json="null"
fi
GENERATED_UTC="$(release_generated_utc)"

release_require_cmd jq
release_require_cmd sha256sum
release_require_cmd tar

work="$(release_workdir "sigilnest-release")"
release_cleanup_register "$work"
WORK_DIR="$work"
ERRORS_FILE="$work/errors.ndjson"
WARNINGS_FILE="$work/warnings.ndjson"
CHECKS_FILE="$work/checks.ndjson"
: > "$ERRORS_FILE"
: > "$WARNINGS_FILE"
: > "$CHECKS_FILE"
artifacts_init

FIXTURE_MODE=0
if [[ "$fixture" == "1" ]]; then
    FIXTURE_MODE=1
fi
EXPECTED_VERSION="$version"
DEBVERSION="$debversion"
ARCHVER="$archver"
PKGREL="$pkgrel"

# Resolve the source commit. Fixture mode may use a synthetic 40-hex commit
# that does not exist in the repository; real mode fails closed.
release_validate_commit "$commit_input" || release_die "invalid commit" "expected 7-40 hex characters, got '$commit_input'"
commit_lower="$(printf '%s' "$commit_input" | tr '[:upper:]' '[:lower:]')"
resolved_commit=""
git_ok=0
if git -C "$repo" rev-parse --git-dir >/dev/null 2>&1; then
    git_ok=1
fi
if [[ ${#commit_lower} -eq 40 ]]; then
    resolved_commit="$commit_lower"
    if [[ "$git_ok" == "1" ]] && git -C "$repo" rev-parse --verify "${resolved_commit}^{commit}" >/dev/null 2>&1; then
        resolved_commit="$(git -C "$repo" rev-parse --verify "${resolved_commit}^{commit}")"
    elif [[ "$fixture" == "1" ]]; then
        : # synthetic fixture commit
    else
        release_die "commit not found" "commit $resolved_commit does not exist in the repository"
    fi
else
    if [[ "$git_ok" == "1" ]] && git -C "$repo" rev-parse --verify "${commit_lower}^{commit}" >/dev/null 2>&1; then
        resolved_commit="$(git -C "$repo" rev-parse --verify "${commit_lower}^{commit}")"
    else
        release_die "commit not resolvable" "provide a full 40-hex commit or a ref resolvable in this repository"
    fi
fi
if [[ ! "$resolved_commit" =~ ^[0-9a-f]{40}$ ]]; then
    release_die "commit resolution failed" "resolved commit '$resolved_commit' is not 40-hex"
fi
EXPECTED_COMMIT="$resolved_commit"
if [[ "$git_ok" == "1" ]] && git -C "$repo" rev-parse --verify HEAD >/dev/null 2>&1; then
    head_commit="$(git -C "$repo" rev-parse HEAD)"
    if [[ "$head_commit" != "$resolved_commit" ]]; then
        add_warning "commit" "requested commit $resolved_commit is not current HEAD $head_commit"
    fi
fi

if [[ -z "$output" ]]; then
    output="$repo/dist/release/${version}-${resolved_commit:0:12}-dry-run"
fi
if [[ -e "$output" ]]; then
    if [[ ! -d "$output" ]]; then
        release_die "output is not a directory" "$(release_display_path "$output")"
    fi
    if [[ -n "$(find "$output" -mindepth 1 -maxdepth 1 -print -quit)" ]]; then
        release_die "output directory is not empty" "$(release_display_path "$output")"
    fi
else
    mkdir -p "$output"
fi

# Fixture mode: generate synthetic fixtures if no artifacts dir was supplied.
if [[ "$fixture" == "1" ]]; then
    if [[ ${#artifacts_dirs[@]} -eq 0 ]]; then
        fixture_dir="$work/fixtures"
        if ! bash "$script_dir/generate-fixtures.sh" \
            --version "$version" --commit "$resolved_commit" --output "$fixture_dir" \
            > "$work/fixture-gen.log" 2>&1; then
            tail -n 20 "$work/fixture-gen.log" >&2 || true
            release_die "fixture generation failed" "see generator output above"
        fi
        artifacts_dirs=("$fixture_dir")
        release_info "fixtures" "generated synthetic fixtures for all expected slots"
    fi
else
    if [[ ${#artifacts_dirs[@]} -eq 0 ]]; then
        artifacts_dirs=("$repo/dist/linux/out")
    fi
fi

for i in "${!artifacts_dirs[@]}"; do
    dir="${artifacts_dirs[i]}"
    if [[ ! -d "$dir" ]]; then
        release_die "artifacts directory not found" "$(release_display_path "$dir")"
    fi
    artifacts_dirs[i]="$(cd "$dir" && pwd -P)"
done
for i in "${!build_info_dirs[@]}"; do
    dir="${build_info_dirs[i]}"
    if [[ ! -d "$dir" ]]; then
        release_die "build-info directory not found" "$(release_display_path "$dir")"
    fi
    build_info_dirs[i]="$(cd "$dir" && pwd -P)"
done

# Auto-discover build-info directories adjacent to artifact directories.
declare -A seen_bi=()
all_build_info_dirs=()
_add_bi_dir() {
    local d="$1"
    local real
    real=""
    if [[ -d "$d" ]]; then
        real="$(cd "$d" && pwd -P)"
    fi
    if [[ -n "$real" && -z "${seen_bi[$real]:-}" ]]; then
        seen_bi[$real]=1
        all_build_info_dirs+=("$d")
    fi
}
for dir in "${build_info_dirs[@]}"; do
    _add_bi_dir "$dir"
done
for dir in "${artifacts_dirs[@]}"; do
    if [[ -d "$dir/build-info" ]]; then
        _add_bi_dir "$dir/build-info"
    fi
    if [[ -d "$dir/../build-info" ]]; then
        _add_bi_dir "$dir/../build-info"
    fi
done

matrix="$(release_matrix_path)"
if [[ ! -f "$matrix" ]]; then
    release_die "artifact matrix missing" "$matrix"
fi

artifacts_load_matrix "$matrix" "$version" "$debversion" "$rpmversion" "$archver" "$pkgrel"
artifacts_discover "${artifacts_dirs[@]}"
artifacts_scan_build_info "${all_build_info_dirs[@]}"
artifacts_validate_sidecars
artifacts_process_all

INTERNAL_CHECKS_RUN=0
for ((idx = 0; idx < SLOT_COUNT; idx++)); do
    if [[ "${ART_PRESENT[$idx]:-0}" == "1" ]]; then
        if [[ "${SLOT_FORMAT[$idx]}" == "portable" || "${SLOT_FORMAT[$idx]}" == "portable-zip" ]]; then
            INTERNAL_CHECKS_RUN=1
        fi
    fi
done

artifacts_check_linux_binaries
artifacts_verify_checksums
artifacts_validate_missing

# Reproducibility check (optional; compares two portable builds).
repro_json="$work/repro.json"
REPRO_STATUS="skipped"
REPRO_DETAIL="reproducibility check not requested"
if [[ "$repro_check" == "1" ]]; then
    if [[ "$fixture" == "1" ]]; then
        REPRO_DETAIL="fixture mode uses synthetic artifacts; no real portable build to compare"
        jq -n \
            --arg status "skipped" \
            --arg scope "linux portable tar.gz (fixture mode; no real staged tree)" \
            --arg detail "$REPRO_DETAIL" \
            --argjson source_date_epoch "$sde_json" \
            '{requested: true, status: $status, scope: $scope, arch: null, source_date_epoch: $source_date_epoch, detail: $detail, runs: [], limitations: ["Fixture artifacts are synthetic and not comparable to real builds."]}' \
            > "$repro_json"
    else
        set +e
        bash "$script_dir/check-reproducibility.sh" \
            --version "$version" --commit "$resolved_commit" --arch host \
            --output-json "$repro_json" > "$work/repro.log" 2>&1
        repro_rc=$?
        set -e
        if [[ ! -f "$repro_json" ]]; then
            REPRO_STATUS="failed"
            REPRO_DETAIL="reproducibility check failed without JSON output (exit $repro_rc)"
            jq -n \
                --arg status "$REPRO_STATUS" \
                --arg scope "linux portable tar.gz (existing staged tree; no Cargo rebuild)" \
                --arg detail "$REPRO_DETAIL" \
                --argjson source_date_epoch "$sde_json" \
                '{requested: true, status: $status, scope: $scope, arch: null, source_date_epoch: $source_date_epoch, detail: $detail, runs: [], limitations: []}' \
                > "$repro_json"
            add_error "reproducibility" "$REPRO_DETAIL"
        else
            REPRO_STATUS="$(jq -r '.status' "$repro_json")"
            REPRO_DETAIL="$(jq -r '.detail' "$repro_json")"
            if [[ "$REPRO_STATUS" == "failed" ]]; then
                add_error "reproducibility" "$REPRO_DETAIL"
            fi
        fi
    fi
else
    jq -n \
        --arg scope "linux portable tar.gz (existing staged tree; no Cargo rebuild)" \
        --argjson source_date_epoch "$sde_json" \
        '{requested: false, status: "skipped", scope: $scope, arch: null, source_date_epoch: $source_date_epoch, detail: "reproducibility check not requested", runs: [], limitations: []}' \
        > "$repro_json"
fi

artifacts_write_artifacts_ndjson "$work/artifacts.ndjson"
artifacts_write_missing_ndjson "$work/missing.ndjson"
artifacts_write_checksum_manifests_ndjson "$work/checksum_manifests.ndjson"
artifacts_write_meta_summary_ndjson "$work/meta_summary.ndjson"

# Prepare Cargo.lock-derived data for license inventory and SBOM.
crates_ndjson="$work/crates.ndjson"
direct_json="$work/direct-deps.json"
if [[ ! -f "$repo/Cargo.lock" ]]; then
    add_error "sbom" "Cargo.lock is missing; cannot generate SBOM or dependency inventory"
else
    outputs_cargo_lock_ndjson "$repo/Cargo.lock" "$crates_ndjson"
fi
{
    release_cargo_direct_deps
} | jq -R -s 'split("\n") | map(select(length > 0))' > "$direct_json"
if [[ ! -f "$repo/LICENSE" || ! -f "$repo/THIRD-PARTY.md" ]]; then
    add_error "licenses" "LICENSE or THIRD-PARTY.md is missing from the repository"
fi
if [[ ! -f "$repo/packaging/release/release-notes.template.md" ]]; then
    add_error "outputs" "release notes template is missing"
fi

fixture_json="false"
if [[ "$fixture" == "1" ]]; then
    fixture_json="true"
fi

manifest_work="$work/manifest.json"
write_manifest() {
    outputs_write_manifest \
        "$manifest_work" \
        "$work/artifacts.ndjson" \
        "$work/missing.ndjson" \
        "$work/checksum_manifests.ndjson" \
        "$work/meta_summary.ndjson" \
        "$ERRORS_FILE" \
        "$WARNINGS_FILE" \
        "$CHECKS_FILE" \
        "$repro_json" \
        "$fixture_json" \
        "$sde_json"
}

outputs_write_checks "$CHECKS_FILE"
write_manifest

emit_failure() {
    local msg
    while IFS= read -r msg; do
        [[ -n "$msg" ]] || continue
        release_fail "verification" "$msg"
    done < <(jq -r '.message' "$ERRORS_FILE")
    install -m 0644 "$manifest_work" "$output/release-manifest.json"
    outputs_write_report "$manifest_work" "$output/release-report.md"
    release_summary || exit 1
    exit 1
}

if [[ "$ERROR_COUNT" -gt 0 ]]; then
    emit_failure
fi

# Success path: write all dry-run outputs. If an output-generation step fails,
# remove partial outputs, record the error, and fail closed.
if ! outputs_write_combined_checksums "$manifest_work" "$output/SHA256SUMS"; then
    add_error "outputs" "combined SHA256SUMS generation failed"
    rm -f "$output/SHA256SUMS"
    outputs_write_checks "$CHECKS_FILE"
    write_manifest
    emit_failure
fi
if ! outputs_write_licenses "$manifest_work" "$crates_ndjson" "$direct_json" "$output"; then
    rm -f "$output/SHA256SUMS" "$output/release-notes.md" "$output/SigilNest-${version}-sbom.cdx.json"
    rm -rf "$output/licenses"
    outputs_write_checks "$CHECKS_FILE"
    write_manifest
    emit_failure
fi
sbom_file="$output/SigilNest-${version}-sbom.cdx.json"
if ! outputs_write_sbom "$manifest_work" "$crates_ndjson" "$direct_json" "$sbom_file"; then
    add_error "sbom" "SBOM generation failed"
    rm -f "$output/SHA256SUMS" "$output/release-notes.md" "$sbom_file"
    rm -rf "$output/licenses"
    outputs_write_checks "$CHECKS_FILE"
    write_manifest
    emit_failure
fi
if ! outputs_write_release_notes "$manifest_work" "$repo/packaging/release/release-notes.template.md" "$output/release-notes.md"; then
    add_error "outputs" "release notes rendering failed"
    rm -f "$output/SHA256SUMS" "$output/release-notes.md" "$sbom_file"
    rm -rf "$output/licenses"
    outputs_write_checks "$CHECKS_FILE"
    write_manifest
    emit_failure
fi
outputs_write_report "$manifest_work" "$output/release-report.md"
install -m 0644 "$manifest_work" "$output/release-manifest.json"

release_pass "release dry-run" "version=$version commit=$resolved_commit artifacts=$(jq -r '.summary.present_artifacts' "$manifest_work")"
release_summary
exit 0
