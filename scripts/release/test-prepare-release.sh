#!/usr/bin/env bash
# Self-tests for SigilNest release dry-run preparation.
# Uses temporary directories only; never writes to dist/ or the repository.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$script_dir/lib/common.sh"

usage() {
    cat <<'EOF'
Usage: scripts/release/test-prepare-release.sh [--help]

Runs positive and negative dry-run tests for scripts/release/prepare-release.sh:
  - fixture dry-run success and all outputs
  - SOURCE_DATE_EPOCH determinism for fixture output
  - mixed source commits rejected (sidecar and embedded metadata)
  - corrupt artifact checksum rejected
  - corrupt archive-internal checksum rejected
  - missing required artifact reported accurately
  - duplicate asset rejected
  - unknown artifact rejected
  - optional macOS Intel artifacts may be omitted
  - metadata version mismatch rejected
  - dry-run flag required / version must match Cargo.toml
  - real-artifact dry-run against dist/linux/out (fails closed on missing
    Windows/macOS/aarch64 artifacts while verifying Linux x86_64)

Set SIGILNEST_RELEASE_TEST_REPRO=1 to also run the portable reproducibility
comparison (takes ~15s and requires an existing staged Linux binary).
EOF
}

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
    usage
    exit 0
fi
if [[ $# -gt 0 ]]; then
    release_die "unknown argument" "$1 (use --help)"
fi

repo="$(release_repo_root)"
version="$(release_cargo_version)"
if [[ -d "$repo/.git" ]]; then
    head_commit="$(git -C "$repo" rev-parse HEAD)"
else
    release_die "git repository required" "cannot determine HEAD commit for tests"
fi

work="$(mktemp -d "${TMPDIR:-/tmp}/sigilnest-release-test.XXXXXX")"
release_cleanup_register "$work"
base_fixtures="$work/base-fixtures"

# bash -n syntax check for all release scripts.
syntax_ok=1
for f in "$script_dir"/*.sh "$script_dir"/lib/*.sh; do
    if ! bash -n "$f"; then
        syntax_ok=0
        release_fail "bash -n" "$(basename "$f") failed syntax check"
    fi
done
if [[ "$syntax_ok" == "1" ]]; then
    release_pass "bash -n" "all release scripts parse"
fi

if ! bash "$script_dir/generate-fixtures.sh" \
    --version "$version" --commit "$head_commit" --output "$base_fixtures" \
    > "$work/generate-fixtures.log" 2>&1; then
    tail -n 20 "$work/generate-fixtures.log" >&2 || true
    release_fail "fixture generation" "generate-fixtures.sh failed"
    release_summary || true
    exit 1
fi
release_pass "fixture generation" "generated complete synthetic fixture set"

# run_prepare <name> <output-dir> [args...]
RUN_RC=0
RUN_LOG=""
run_prepare() {
    local name="$1"
    local out_dir="$2"
    shift 2
    RUN_LOG="$work/$name.log"
    set +e
    bash "$script_dir/prepare-release.sh" "$@" > "$RUN_LOG" 2>&1
    RUN_RC=$?
    set -e
}

expect_failure() {
    local name="$1"
    local out_dir="$2"
    local needle="$3"
    if [[ "$RUN_RC" -eq 0 ]]; then
        release_fail "$name" "expected non-zero exit, got 0"
        return
    fi
    if [[ ! -f "$out_dir/release-manifest.json" || ! -f "$out_dir/release-report.md" ]]; then
        release_fail "$name" "failure outputs release-manifest.json/release-report.md missing"
        return
    fi
    if [[ -e "$out_dir/SHA256SUMS" ]]; then
        release_fail "$name" "combined SHA256SUMS must be withheld on failure"
        return
    fi
    if ! jq -e '.verification.status == "failed"' "$out_dir/release-manifest.json" >/dev/null 2>&1; then
        release_fail "$name" "manifest status is not failed"
        return
    fi
    if ! grep -q -- "$needle" "$out_dir/release-report.md"; then
        release_fail "$name" "report does not mention: $needle"
        return
    fi
    release_pass "$name" "rejected closed with report and failed manifest"
}

# ---------------------------------------------------------------------------
# (a) Fixture dry-run success and outputs
# ---------------------------------------------------------------------------
out_fixture="$work/out-fixture"
run_prepare "fixture-success" "$out_fixture" \
    --version "$version" --commit "$head_commit" --dry-run --fixture \
    --artifacts-dir "$base_fixtures" --output "$out_fixture"
if [[ "$RUN_RC" -eq 0 ]]; then
    release_pass "fixture dry-run" "exit 0"
else
    release_fail "fixture dry-run" "exit $RUN_RC"
    tail -n 20 "$RUN_LOG" >&2 || true
fi

expected_files=(
    "SHA256SUMS"
    "release-manifest.json"
    "release-notes.md"
    "release-report.md"
    "licenses/LICENSE"
    "licenses/THIRD-PARTY.md"
    "licenses/license-summary.md"
    "licenses/dependency-inventory.json"
    "SigilNest-${version}-sbom.cdx.json"
)
missing_outputs=()
for f in "${expected_files[@]}"; do
    [[ -f "$out_fixture/$f" ]] || missing_outputs+=("$f")
done
if [[ ${#missing_outputs[@]} -eq 0 ]]; then
    release_pass "fixture outputs" "all required dry-run outputs written"
else
    release_fail "fixture outputs" "missing: ${missing_outputs[*]}"
fi

manifest="$out_fixture/release-manifest.json"
if jq -e \
    --arg version "$version" --arg commit "$head_commit" '
        .dry_run == true and .fixture == true and
        .version == $version and .commit == $commit and
        .verification.status == "passed" and
        .summary.present_artifacts == 19 and
        .summary.missing_required == 0 and
        .summary.missing_optional == 0 and
        .summary.synthetic_artifacts == 19 and
        (.real_artifacts_gap | length) > 0 and
        (.errors | length) == 0 and
        (.artifacts | map(select(.required and (.present | not))) | length) == 0
    ' "$manifest" >/dev/null 2>&1; then
    release_pass "fixture manifest" "passed with 19 synthetic artifacts and explicit real-artifact gap"
else
    release_fail "fixture manifest" "manifest fields did not match expected fixture state"
fi

if jq empty "$manifest" >/dev/null 2>&1 \
    && jq empty "$out_fixture/SigilNest-${version}-sbom.cdx.json" >/dev/null 2>&1 \
    && jq empty "$out_fixture/licenses/dependency-inventory.json" >/dev/null 2>&1; then
    release_pass "JSON validity" "manifest, SBOM, and dependency inventory are valid JSON"
else
    release_fail "JSON validity" "one or more JSON outputs are invalid"
fi

if jq -e '
    .bomFormat == "CycloneDX" and .specVersion == "1.5" and
    (.components | length) >= 640 and
    (.metadata.component.licenses[0].license.id == "GPL-3.0-only")
' "$out_fixture/SigilNest-${version}-sbom.cdx.json" >/dev/null 2>&1; then
    release_pass "SBOM content" "CycloneDX 1.5 with crate and artifact components"
else
    release_fail "SBOM content" "SBOM missing expected CycloneDX fields/components"
fi

if awk '{print $2}' "$out_fixture/SHA256SUMS" | LC_ALL=C sort -c >/dev/null 2>&1; then
    release_pass "combined SHA256SUMS order" "sorted by filename"
else
    release_fail "combined SHA256SUMS order" "not sorted by filename"
fi

if (cd "$base_fixtures" && sha256sum -c "$out_fixture/SHA256SUMS" >/dev/null 2>&1); then
    release_pass "combined SHA256SUMS values" "all entries match fixture artifacts"
else
    release_fail "combined SHA256SUMS values" "checksum verification failed"
fi

if grep -q '{{' "$out_fixture/release-notes.md"; then
    release_fail "release notes rendering" "unresolved template placeholders remain"
else
    release_pass "release notes rendering" "all template placeholders replaced"
fi

if grep -r -E '/home/|/tmp/|ghp_|github_pat_|Bearer ' "$out_fixture" >/dev/null 2>&1; then
    release_fail "output redaction" "owner/temp/secret-like string found in outputs"
else
    release_pass "output redaction" "no owner paths, temp paths, or secret-like tokens in outputs"
fi

# ---------------------------------------------------------------------------
# SOURCE_DATE_EPOCH determinism
# ---------------------------------------------------------------------------
out_sde1="$work/out-sde1"
out_sde2="$work/out-sde2"
for pair in "sde1:$out_sde1" "sde2:$out_sde2"; do
    name="${pair%%:*}"
    out="${pair#*:}"
    RUN_LOG="$work/$name.log"
    set +e
    SOURCE_DATE_EPOCH=1700000000 bash "$script_dir/prepare-release.sh" \
        --version "$version" --commit "$head_commit" --dry-run --fixture \
        --output "$out" > "$RUN_LOG" 2>&1
    RUN_RC=$?
    set -e
    if [[ "$RUN_RC" -ne 0 ]]; then
        release_fail "SOURCE_DATE_EPOCH $name" "exit $RUN_RC"
    fi
done
if [[ -f "$out_sde1/SHA256SUMS" && -f "$out_sde2/SHA256SUMS" ]] \
    && cmp -s "$out_sde1/SHA256SUMS" "$out_sde2/SHA256SUMS" \
    && jq -e '.generated_utc == "2023-11-14T22:13:20Z" and .source_date_epoch == 1700000000' "$out_sde1/release-manifest.json" >/dev/null 2>&1; then
    release_pass "SOURCE_DATE_EPOCH" "generated timestamp fixed and two fixture runs produced identical SHA256SUMS"
else
    release_fail "SOURCE_DATE_EPOCH" "timestamp or deterministic fixture output mismatch"
fi

# ---------------------------------------------------------------------------
# (b) Mixed commits rejected: sidecar mismatch
# ---------------------------------------------------------------------------
fixtures_mixed="$work/fixtures-mixed"
cp -r "$base_fixtures" "$fixtures_mixed"
sed -i 's/^commit=.*/commit=1111111111111111111111111111111111111111/' "$fixtures_mixed/build-info/aarch64.txt"
out_mixed="$work/out-mixed"
run_prepare "mixed" "$out_mixed" \
    --version "$version" --commit "$head_commit" --dry-run --fixture \
    --artifacts-dir "$fixtures_mixed" --output "$out_mixed"
expect_failure "mixed commits rejected" "$out_mixed" "does not match expected"

# (b2) Embedded build-info commit disagrees with sidecar/expected
fixtures_embedded="$work/fixtures-embedded"
cp -r "$base_fixtures" "$fixtures_embedded"
mkdir -p "$work/embedded-extract"
tar -xzf "$fixtures_embedded/SigilNest-${version}-linux-x86_64.tar.gz" -C "$work/embedded-extract"
embedded_root="$work/embedded-extract/SigilNest-${version}-linux-x86_64"
sed -i 's/^commit=.*/commit=2222222222222222222222222222222222222222/' "$embedded_root/build-info.txt"
rm -f "$embedded_root/SHA256SUMS"
(
    cd "$embedded_root"
    find . -type f ! -name 'SHA256SUMS' -print | LC_ALL=C sort | sed 's|^\./||' | while IFS= read -r f; do
        printf '%s  %s\n' "$(release_sha256 "$embedded_root/$f")" "$f"
    done > SHA256SUMS
)
tar --sort=name --owner=0 --group=0 --numeric-owner --mtime='@0' --format=gnu \
    -C "$work/embedded-extract" -cf - "SigilNest-${version}-linux-x86_64" \
    | gzip -n -9 > "$fixtures_embedded/SigilNest-${version}-linux-x86_64.tar.gz"
new_sha="$(release_sha256 "$fixtures_embedded/SigilNest-${version}-linux-x86_64.tar.gz")"
sed -i "s|^[0-9a-f]\\{64\\}  SigilNest-${version}-linux-x86_64.tar.gz|${new_sha}  SigilNest-${version}-linux-x86_64.tar.gz|" \
    "$fixtures_embedded/SigilNest-${version}-linux-x86_64-SHA256SUMS.txt"
out_embedded="$work/out-embedded"
run_prepare "embedded" "$out_embedded" \
    --version "$version" --commit "$head_commit" --dry-run --fixture \
    --artifacts-dir "$fixtures_embedded" --output "$out_embedded"
expect_failure "embedded commit mismatch rejected" "$out_embedded" "embedded-build-info metadata commit"

# ---------------------------------------------------------------------------
# (c) Corrupt checksum rejected
# ---------------------------------------------------------------------------
fixtures_corrupt="$work/fixtures-corrupt"
cp -r "$base_fixtures" "$fixtures_corrupt"
printf 'x' >> "$fixtures_corrupt/SigilNest-${version}-linux-x86_64.AppImage"
out_corrupt="$work/out-corrupt"
run_prepare "corrupt" "$out_corrupt" \
    --version "$version" --commit "$head_commit" --dry-run --fixture \
    --artifacts-dir "$fixtures_corrupt" --output "$out_corrupt"
expect_failure "corrupt checksum rejected" "$out_corrupt" "checksum mismatch"

# (c2) Corrupt archive-internal checksum rejected
fixtures_internal="$work/fixtures-internal"
cp -r "$base_fixtures" "$fixtures_internal"
mkdir -p "$work/internal-extract"
tar -xzf "$fixtures_internal/SigilNest-${version}-linux-x86_64.tar.gz" -C "$work/internal-extract"
printf 'tamper' >> "$work/internal-extract/SigilNest-${version}-linux-x86_64/usr/bin/sigilnest"
(
    cd "$work/internal-extract"
    tar --sort=name --owner=0 --group=0 --numeric-owner --mtime='@0' --format=gnu \
        -cf - "SigilNest-${version}-linux-x86_64" | gzip -n -9 \
        > "$fixtures_internal/SigilNest-${version}-linux-x86_64.tar.gz"
)
new_sha="$(release_sha256 "$fixtures_internal/SigilNest-${version}-linux-x86_64.tar.gz")"
sed -i "s|^[0-9a-f]\\{64\\}  SigilNest-${version}-linux-x86_64.tar.gz|${new_sha}  SigilNest-${version}-linux-x86_64.tar.gz|" \
    "$fixtures_internal/SigilNest-${version}-linux-x86_64-SHA256SUMS.txt"
out_internal="$work/out-internal"
run_prepare "internal" "$out_internal" \
    --version "$version" --commit "$head_commit" --dry-run --fixture \
    --artifacts-dir "$fixtures_internal" --output "$out_internal"
expect_failure "corrupt internal checksum rejected" "$out_internal" "internal SHA256SUMS verification failed"

# ---------------------------------------------------------------------------
# (d) Missing artifact reported accurately
# ---------------------------------------------------------------------------
fixtures_missing="$work/fixtures-missing"
cp -r "$base_fixtures" "$fixtures_missing"
rm -f "$fixtures_missing/SigilNest-${version}-windows-arm64-setup.exe"
sed -i '/windows-arm64-setup.exe/d' "$fixtures_missing/SigilNest-${version}-windows-arm64-SHA256SUMS.txt"
out_missing="$work/out-missing"
run_prepare "missing" "$out_missing" \
    --version "$version" --commit "$head_commit" --dry-run --fixture \
    --artifacts-dir "$fixtures_missing" --output "$out_missing"
expect_failure "missing artifact reported" "$out_missing" "missing required artifact: windows arm64 setup"
if jq -e --arg f "SigilNest-${version}-windows-arm64-setup.exe" \
    '.missing | map(select(.filename == $f and .required == true and .platform == "windows" and .platform_arch == "arm64" and .format == "setup")) | length == 1' \
    "$out_missing/release-manifest.json" >/dev/null 2>&1; then
    release_pass "missing artifact manifest entry" "manifest records the missing required slot"
else
    release_fail "missing artifact manifest entry" "missing slot not recorded accurately"
fi

# ---------------------------------------------------------------------------
# (e) Real-artifact dry-run against currently built Linux artifacts
# ---------------------------------------------------------------------------
real_dir="$repo/dist/linux/out"
real_info="$repo/dist/linux/build-info/x86_64.txt"
if [[ -d "$real_dir" && -f "$real_info" ]]; then
    out_real="$work/out-real"
    real_commit="$(awk -F= '$1 == "commit" { print $2; exit }' "$real_info")"
    run_prepare "real" "$out_real" \
        --version "$version" --commit "$real_commit" --dry-run \
        --artifacts-dir "$real_dir" --output "$out_real"
    if [[ "$RUN_RC" -ne 0 ]] \
        && jq -e '
            .verification.status == "failed" and
            (.missing | map(select(.platform == "windows" and .required)) | length) > 0 and
            (.missing | map(select(.platform == "macos" and .required)) | length) > 0 and
            (.missing | map(select(.platform == "linux" and .platform_arch == "aarch64" and .required)) | length) > 0 and
            (.missing | map(select(.platform == "macos" and .platform_arch == "x86_64" and .required)) | length) == 0
        ' "$out_real/release-manifest.json" >/dev/null 2>&1; then
        release_pass "real artifact dry-run" "Linux x86_64 verified; missing Windows/macOS/aarch64 reported; exits non-zero"
    else
        release_fail "real artifact dry-run" "unexpected exit $RUN_RC or missing list"
        tail -n 20 "$RUN_LOG" >&2 || true
    fi
    if jq -e '
        (.artifacts | map(select(.present and .platform == "linux" and .platform_arch == "x86_64")) | length) >= 6 and
        (.artifacts | map(select(.present and .platform == "linux" and .platform_arch == "x86_64" and .verification_status == "verified")) | length) >= 6
    ' "$out_real/release-manifest.json" >/dev/null 2>&1; then
        release_pass "real Linux x86_64 artifacts" "all present Linux x86_64 artifacts verified"
    else
        release_fail "real Linux x86_64 artifacts" "one or more present Linux x86_64 artifacts failed verification"
    fi
else
    release_skip "real artifact dry-run" "dist/linux/out or dist/linux/build-info/x86_64.txt not present"
fi

# ---------------------------------------------------------------------------
# (f) Duplicate asset rejected
# ---------------------------------------------------------------------------
dup_extra="$work/dup-extra"
mkdir -p "$dup_extra"
cp "$base_fixtures/SigilNest-${version}-linux-x86_64.AppImage" "$dup_extra/"
out_duplicate="$work/out-duplicate"
run_prepare "duplicate" "$out_duplicate" \
    --version "$version" --commit "$head_commit" --dry-run --fixture \
    --artifacts-dir "$base_fixtures" --artifacts-dir "$dup_extra" --output "$out_duplicate"
expect_failure "duplicate asset rejected" "$out_duplicate" "duplicate asset"

# Unknown artifact rejected
fixtures_unknown="$work/fixtures-unknown"
cp -r "$base_fixtures" "$fixtures_unknown"
printf 'not an artifact\n' > "$fixtures_unknown/random-extra.bin"
out_unknown="$work/out-unknown"
run_prepare "unknown" "$out_unknown" \
    --version "$version" --commit "$head_commit" --dry-run --fixture \
    --artifacts-dir "$fixtures_unknown" --output "$out_unknown"
expect_failure "unknown artifact rejected" "$out_unknown" "unexpected/unknown artifact"

# Optional macOS Intel pair may be omitted.
fixtures_optional="$work/fixtures-optional"
cp -r "$base_fixtures" "$fixtures_optional"
rm -f "$fixtures_optional/SigilNest-${version}-macos-x86_64.dmg" \
      "$fixtures_optional/SigilNest-${version}-macos-x86_64.zip" \
      "$fixtures_optional/SigilNest-${version}-macos-x86_64-SHA256SUMS.txt"
out_optional="$work/out-optional"
run_prepare "optional" "$out_optional" \
    --version "$version" --commit "$head_commit" --dry-run --fixture \
    --artifacts-dir "$fixtures_optional" --output "$out_optional"
if [[ "$RUN_RC" -eq 0 ]] \
    && jq -e '.verification.status == "passed" and .summary.missing_optional == 2 and .summary.missing_required == 0' "$out_optional/release-manifest.json" >/dev/null 2>&1; then
    release_pass "optional Intel macOS omission" "passes with 2 optional missing slots"
else
    release_fail "optional Intel macOS omission" "exit $RUN_RC or unexpected summary"
fi

# Metadata version mismatch rejected.
fixtures_version="$work/fixtures-version"
cp -r "$base_fixtures" "$fixtures_version"
sed -i 's/^version=.*/version=9.9.9/' "$fixtures_version/build-info/macos-arm64.txt"
out_version="$work/out-version"
run_prepare "version-meta" "$out_version" \
    --version "$version" --commit "$head_commit" --dry-run --fixture \
    --artifacts-dir "$fixtures_version" --output "$out_version"
expect_failure "metadata version mismatch rejected" "$out_version" "does not match expected"

# Usage guards: --dry-run required; --version must match Cargo.toml.
out_nodry="$work/out-nodry"
run_prepare "nodry" "$out_nodry" \
    --version "$version" --commit "$head_commit" --fixture --output "$out_nodry"
if [[ "$RUN_RC" -ne 0 ]] && grep -q 'dry-run required' "$RUN_LOG"; then
    release_pass "dry-run required" "refuses to run without --dry-run"
else
    release_fail "dry-run required" "missing dry-run guard"
fi
out_verarg="$work/out-verarg"
run_prepare "verarg" "$out_verarg" \
    --version "${version}-alpha.4" --commit "$head_commit" --dry-run --fixture --output "$out_verarg"
if [[ "$RUN_RC" -ne 0 ]] && grep -q 'version mismatch' "$RUN_LOG"; then
    release_pass "version source of truth" "rejects --version that differs from Cargo.toml"
else
    release_fail "version source of truth" "version mismatch was not rejected"
fi

# Optional reproducibility check (requires existing staged tree; slow).
if [[ "${SIGILNEST_RELEASE_TEST_REPRO:-0}" == "1" ]]; then
    stage_bin="$repo/dist/linux/stage/$(uname -m | sed 's/^amd64$/x86_64/; s/^arm64$/aarch64/')/usr/bin/sigilnest"
    if [[ -x "$stage_bin" ]]; then
        repro_json="$work/repro.json"
        set +e
        bash "$script_dir/check-reproducibility.sh" \
            --version "$version" --commit "$head_commit" --arch host \
            --output-json "$repro_json" > "$work/repro.log" 2>&1
        repro_rc=$?
        set -e
        if [[ "$repro_rc" -eq 0 ]] && jq -e '.status == "passed"' "$repro_json" >/dev/null 2>&1; then
            release_pass "reproducibility check" "$(jq -r '.detail' "$repro_json")"
        else
            release_fail "reproducibility check" "exit $repro_rc or status not passed"
        fi
    else
        release_skip "reproducibility check" "staged Linux binary not present"
    fi
else
    release_skip "reproducibility check" "set SIGILNEST_RELEASE_TEST_REPRO=1 to run"
fi

release_summary
