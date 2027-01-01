#!/usr/bin/env bash
# shellcheck disable=SC2016
# Manifest, release notes, licenses, SBOM, and report rendering for SigilNest
# release dry-run preparation.
# shellcheck shell=bash

if [[ -n "${SIGILNEST_RELEASE_OUTPUTS_SH:-}" ]]; then
    return 0
fi
SIGILNEST_RELEASE_OUTPUTS_SH=1

outputs_cargo_lock_ndjson() {
    local lock="$1"
    local out="$2"
    if [[ ! -f "$lock" ]]; then
        release_die "Cargo.lock missing" "cannot build SBOM without Cargo.lock"
    fi
    awk '
        function esc(s) {
            gsub(/\\/, "\\\\", s)
            gsub(/"/, "\\\"", s)
            return s
        }
        function flush_pkg() {
            printf "{\"name\":\"%s\",\"version\":\"%s\",\"source\":%s,\"checksum\":%s,\"dependencies\":[", esc(name), esc(version), (source == "" ? "null" : "\"" esc(source) "\""), (checksum == "" ? "null" : "\"" esc(checksum) "\"")
            for (i = 0; i < ndeps; i++) {
                if (i > 0) printf ","
                printf "\"%s\"", esc(deps[i])
            }
            printf "]}\n"
        }
        /^\[\[package\]\]/ {
            if (in_pkg) flush_pkg()
            in_pkg = 1
            name = ""; version = ""; source = ""; checksum = ""; ndeps = 0; in_deps = 0
            next
        }
        in_pkg && /^name = "/ {
            line = $0; sub(/^name = "/, "", line); sub(/"$/, "", line); name = line; next
        }
        in_pkg && /^version = "/ {
            line = $0; sub(/^version = "/, "", line); sub(/"$/, "", line); version = line; next
        }
        in_pkg && /^source = "/ {
            line = $0; sub(/^source = "/, "", line); sub(/"$/, "", line); source = line; next
        }
        in_pkg && /^checksum = "/ {
            line = $0; sub(/^checksum = "/, "", line); sub(/"$/, "", line); checksum = line; next
        }
        in_pkg && /^dependencies = \[/ { in_deps = 1; next }
        in_deps && /^\]/ { in_deps = 0; next }
        in_deps && /^ "/ {
            line = $0
            sub(/^ "/, "", line)
            sub(/",?$/, "", line)
            deps[ndeps++] = line
            next
        }
        END { if (in_pkg) flush_pkg() }
    ' "$lock" > "$out"
}

outputs_write_checks() {
    local out="$1"
    : > "$out"
    local version_status commit_status discovery_status metadata_status
    local binary_status checksum_status internal_status missing_status fixture_status
    local licenses_status sbom_status repro_status repro_detail
    if [[ "${ERR_CAT_COUNT[version]:-0}" -eq 0 ]]; then version_status="passed"; else version_status="failed"; fi
    if [[ "${ERR_CAT_COUNT[commit]:-0}" -eq 0 ]]; then commit_status="passed"; else commit_status="failed"; fi
    if [[ "${ERR_CAT_COUNT[discovery]:-0}" -eq 0 ]]; then discovery_status="passed"; else discovery_status="failed"; fi
    if [[ "${ERR_CAT_COUNT[metadata]:-0}" -eq 0 ]]; then metadata_status="passed"; else metadata_status="failed"; fi
    if [[ "${ERR_CAT_COUNT[binary]:-0}" -eq 0 ]]; then binary_status="passed"; else binary_status="failed"; fi
    if [[ "${ERR_CAT_COUNT[checksum]:-0}" -eq 0 ]]; then checksum_status="passed"; else checksum_status="failed"; fi
    if [[ "${ERR_CAT_COUNT[internal_checksum]:-0}" -eq 0 ]]; then internal_status="passed"; else internal_status="failed"; fi
    if [[ "${ERR_CAT_COUNT[missing]:-0}" -eq 0 ]]; then missing_status="passed"; else missing_status="failed"; fi
    if [[ "${ERR_CAT_COUNT[fixture]:-0}" -eq 0 ]]; then fixture_status="passed"; else fixture_status="failed"; fi
    if [[ "${ERR_CAT_COUNT[licenses]:-0}" -gt 0 ]]; then
        licenses_status="failed"
    elif [[ "${ERROR_COUNT:-0}" -gt 0 ]]; then
        licenses_status="skipped"
    else
        licenses_status="passed"
    fi
    if [[ "${ERR_CAT_COUNT[sbom]:-0}" -gt 0 ]]; then
        sbom_status="failed"
    elif [[ "${ERROR_COUNT:-0}" -gt 0 ]]; then
        sbom_status="skipped"
    else
        sbom_status="passed"
    fi

    _outputs_add_check "$out" "version_consistency" "$version_status" "version matches Cargo.toml and every artifact metadata source"
    _outputs_add_check "$out" "commit_consistency" "$commit_status" "all artifacts resolve to the requested clean source commit"
    _outputs_add_check "$out" "artifact_discovery" "$discovery_status" "no unknown artifacts, duplicates, or unexpected inputs"
    _outputs_add_check "$out" "metadata_consistency" "$metadata_status" "build-info and embedded metadata parse and match expected platform/arch/target"
    _outputs_add_check "$out" "binary_consistency" "$binary_status" "extracted Linux binaries match build-info hashes and ELF build IDs"
    _outputs_add_check "$out" "checksum_verification" "$checksum_status" "per-platform checksum manifests match every artifact"
    if [[ "${ERR_CAT_COUNT[internal_checksum]:-0}" -eq 0 && "${INTERNAL_CHECKS_RUN:-0}" -eq 0 ]]; then
        internal_status="skipped"
    fi
    _outputs_add_check "$out" "internal_checksum_verification" "$internal_status" "archive-internal SHA256SUMS verified where present"
    _outputs_add_check "$out" "required_artifacts" "$missing_status" "all required platform/arch/format artifacts are present"
    if [[ "${FIXTURE_MODE:-0}" == "1" ]]; then
        _outputs_add_check "$out" "fixture_labeling" "$fixture_status" "synthetic fixtures are clearly labeled and used with --fixture"
    else
        _outputs_add_check "$out" "fixture_labeling" "skipped" "real artifact mode; no synthetic fixtures expected"
    fi
    repro_status="${REPRO_STATUS:-skipped}"
    repro_detail="${REPRO_DETAIL:-reproducibility check not requested}"
    _outputs_add_check "$out" "reproducibility" "$repro_status" "$repro_detail"
    _outputs_add_check "$out" "dry_run_only" "passed" "dry-run only; no tags, GitHub Releases, or publishing performed"
    if [[ "$licenses_status" == "skipped" ]]; then
        _outputs_add_check "$out" "license_inventory" "skipped" "withheld because verification failed"
    else
        _outputs_add_check "$out" "license_inventory" "$licenses_status" "LICENSE, THIRD-PARTY.md, dependency inventory, and summary written"
    fi
    if [[ "$sbom_status" == "skipped" ]]; then
        _outputs_add_check "$out" "sbom_generation" "skipped" "withheld because verification failed"
    else
        _outputs_add_check "$out" "sbom_generation" "$sbom_status" "CycloneDX SBOM derived from Cargo.lock and artifact inventory"
    fi
}

_outputs_add_check() {
    local out="$1"
    local name="$2"
    local status="$3"
    local detail="${4:-}"
    jq -nc \
        --arg name "$name" \
        --arg status "$status" \
        --arg detail "$detail" \
        '{name: $name, status: $status, detail: (if $detail == "" then null else $detail end)}' >> "$out"
}

outputs_write_manifest() {
    local manifest="$1"
    local artifacts_ndjson="$2"
    local missing_ndjson="$3"
    local checksum_manifests_ndjson="$4"
    local meta_summary_ndjson="$5"
    local errors_ndjson="$6"
    local warnings_ndjson="$7"
    local checks_ndjson="$8"
    local repro_json="$9"
    local fixture_json="${10}"
    local sde_json="${11}"

    jq -n \
        --slurpfile artifacts "$artifacts_ndjson" \
        --slurpfile missing "$missing_ndjson" \
        --slurpfile checksum_manifests "$checksum_manifests_ndjson" \
        --slurpfile build_metadata "$meta_summary_ndjson" \
        --slurpfile errors "$errors_ndjson" \
        --slurpfile warnings "$warnings_ndjson" \
        --slurpfile checks "$checks_ndjson" \
        --slurpfile repro "$repro_json" \
        --arg version "$EXPECTED_VERSION" \
        --arg commit "$EXPECTED_COMMIT" \
        --arg short_commit "${EXPECTED_COMMIT:0:12}" \
        --arg generated_utc "$GENERATED_UTC" \
        --argjson fixture "$fixture_json" \
        --argjson source_date_epoch "$sde_json" \
        '
        ($repro[0] // {requested: false, status: "skipped", detail: "reproducibility check not requested"}) as $r
        | ($errors | length) as $ec
        | ($missing | map(select(.required)) | length) as $mr
        | {
            schema_version: "1.0",
            product: "SigilNest",
            version: $version,
            commit: $commit,
            short_commit: $short_commit,
            dry_run: true,
            fixture: $fixture,
            generated_utc: $generated_utc,
            source_date_epoch: $source_date_epoch,
            generator: {name: "scripts/release/prepare-release.sh", version: "1.0"},
            verification: {
                status: (if $ec == 0 and $mr == 0 then "passed" else "failed" end),
                checks: $checks,
                error_count: $ec,
                warning_count: ($warnings | length)
            },
            summary: {
                expected_slots: ($artifacts | length),
                present_artifacts: ($artifacts | map(select(.present)) | length),
                missing_required: $mr,
                missing_optional: ($missing | map(select(.optional)) | length),
                synthetic_artifacts: ($artifacts | map(select(.present and .synthetic)) | length)
            },
            artifacts: $artifacts,
            missing: $missing,
            checksum_manifests: $checksum_manifests,
            build_metadata_by_platform: $build_metadata,
            reproducibility: $r,
            real_artifacts_gap: (
                if $fixture then
                    [$artifacts[] | select(.required and ((.present | not) or .synthetic))
                     | {platform: .platform, arch: .arch, platform_arch: .platform_arch, format: .format, filename: .filename, reason: "synthetic fixture only; real artifact not provided"}]
                else []
                end
            ),
            errors: $errors,
            warnings: $warnings
        }
        ' > "$manifest"
}

outputs_write_combined_checksums() {
    local manifest="$1"
    local out="$2"
    jq -r '.artifacts[] | select(.present) | "\(.sha256)  \(.filename)"' "$manifest" \
        | LC_ALL=C sort -k2 > "$out"
    chmod 0644 "$out"
}

outputs_write_release_notes() {
    local manifest="$1"
    local template="$2"
    local out="$3"
    local version commit short_commit generated status fixture mode_notice fixture_notice
    local artifact_table missing_section verification_summary build_metadata repro_section
    local content

    if [[ ! -f "$template" ]]; then
        release_die "release notes template missing" "$template"
    fi
    version="$(jq -r '.version' "$manifest")"
    commit="$(jq -r '.commit' "$manifest")"
    short_commit="$(jq -r '.short_commit' "$manifest")"
    generated="$(jq -r '.generated_utc' "$manifest")"
    status="$(jq -r '.verification.status' "$manifest")"
    fixture="$(jq -r '.fixture' "$manifest")"

    if [[ "$fixture" == "true" ]]; then
        mode_notice="**Fixture mode:** synthetic fixtures were used to exercise the release preparation pipeline. This draft does not describe real release artifacts."
        fixture_notice="**Synthetic fixtures:** Every artifact listed below is clearly labeled as a synthetic fixture generated by \`scripts/release/generate-fixtures.sh\`. Real artifacts remain missing for all required platform/arch slots (see the real-artifact gap section)."
    else
        mode_notice="**Dry-run output:** this run inspected real artifacts. Nothing has been tagged, released, or published."
        fixture_notice="No synthetic fixtures were used."
    fi

    artifact_table="$(jq -r '
        ["| Platform | Arch | Format | Filename | Size (bytes) | SHA-256 | Synthetic |",
         "| --- | --- | --- | --- | --- | --- | --- |",
         (.[] | "| \(.platform) | \(.platform_arch) | \(.format) | `\(.filename)` | \(.size) | `\(.sha256)` | \(.synthetic) |")
        ] | join("\n")
    ' <(jq '.artifacts | map(select(.present))' "$manifest"))"
    if [[ "$artifact_table" == $'| Platform | Arch | Format | Filename | Size (bytes) | SHA-256 | Synthetic |\n| --- | --- | --- | --- | --- | --- | --- |' ]]; then
        artifact_table="No artifacts present."
    fi

    missing_section="$(jq -r '
        (if (.missing | length) == 0 then "No missing artifacts." else
            (.missing | map("- **\(if .required then "REQUIRED" else "optional" end)** \(.platform) \(.platform_arch) \(.format): `\(.filename)` — \(.reason)") | join("\n"))
         end)
        + (if (.real_artifacts_gap | length) > 0 then
            "\n\n**Real-artifact gap (fixture mode):**\n" + (.real_artifacts_gap | map("- \(.platform) \(.platform_arch) \(.format): `\(.filename)` — \(.reason)") | join("\n"))
          else "" end)
    ' "$manifest")"

    verification_summary="$(jq -r '
        "- Overall: `\(.verification.status)` (\(.verification.error_count) error(s), \(.verification.warning_count) warning(s))\n" +
        (.verification.checks | map("- `\(.name)`: \(.status)\(if .detail then " — " + .detail else "" end)") | join("\n"))
    ' "$manifest")"

    build_metadata="$(jq -r '
        if (.build_metadata_by_platform | length) == 0 then "No build-info metadata available."
        else
            ((["| Platform | Arch | rustc | cargo | baseline | target | built_utc | SOURCE_DATE_EPOCH | Synthetic |",
               "| --- | --- | --- | --- | --- | --- | --- | --- | --- |"] +
              (.build_metadata_by_platform | map("| \(.platform) | \(.platform_arch) | \(.build_metadata.rustc // "n/a") | \(.build_metadata.cargo // "n/a") | \(.build_metadata.baseline // "n/a") | \(.build_metadata.target // "n/a") | \(.build_metadata.built_utc // "n/a") | \(.build_metadata.source_date_epoch // "unset") | \(.build_metadata.synthetic // false) |"))) | join("\n"))
        end
    ' "$manifest")"

    repro_section="$(jq -r '
        "- Requested: \(.reproducibility.requested)\n- Status: `\(.reproducibility.status)`\n- Scope: \(.reproducibility.scope // "n/a")\n- SOURCE_DATE_EPOCH: \(.reproducibility.source_date_epoch // "unset")\n- Detail: \(.reproducibility.detail // .reproducibility.notes // "n/a")"
    ' "$manifest")"
    repro_section+=$'\n\n'"Reproducibility limitations (documented honestly):"$'\n'
    repro_section+=$'- Portable Linux tar.gz is built with deterministic tar metadata (`--sort=name`, owner/group 0, numeric-owner, fixed mtime from `SOURCE_DATE_EPOCH`/build-info) and `gzip -n`; two rebuilds from the same staged tree and build-info are expected to match, which is what the optional reproducibility check compares.\n'
    repro_section+=$'- Rust binaries can still differ across toolchains, hosts, or builds if path remapping is incomplete (rootfs builds use `--remap-path-prefix`), or because of linker/build-ID nondeterminism. Rebuilds after the pending remap change will produce different hashes from earlier artifacts.\n'
    repro_section+=$'- RPM packaging strips the ELF `.comment` section, so the packaged binary hash differs from the staged binary while its build ID stays the same.\n'
    repro_section+=$'- AppImage (SquashFS/AppImage runtime), Flatpak (OSTree/SquashFS, Flathub runtime commits), Arch packages (`.BUILDINFO`/`.MTREE`, zstd), deb/rpm package timestamps, Windows ZIP/Inno Setup installers, and macOS DMG images are not expected to be byte-for-byte reproducible.\n'
    repro_section+=$'- Synthetic fixture artifacts are not comparable to real builds.'

    content="$(cat "$template")"
    content="${content//"{{VERSION}}"/"$version"}"
    content="${content//"{{COMMIT}}"/"$commit"}"
    content="${content//"{{SHORT_COMMIT}}"/"$short_commit"}"
    content="${content//"{{GENERATED_UTC}}"/"$generated"}"
    content="${content//"{{VERIFICATION_STATUS}}"/"$status"}"
    content="${content//"{{MODE_NOTICE}}"/"$mode_notice"}"
    content="${content//"{{FIXTURE_NOTICE}}"/"$fixture_notice"}"
    content="${content//"{{ARTIFACT_TABLE}}"/"$artifact_table"}"
    content="${content//"{{MISSING_SECTION}}"/"$missing_section"}"
    content="${content//"{{VERIFICATION_SUMMARY}}"/"$verification_summary"}"
    content="${content//"{{BUILD_METADATA}}"/"$build_metadata"}"
    content="${content//"{{REPRODUCIBILITY}}"/"$repro_section"}"
    printf '%s\n' "$content" > "$out"
    chmod 0644 "$out"
}

outputs_write_licenses() {
    local manifest="$1"
    local crates_ndjson="$2"
    local direct_json="$3"
    local out_dir="$4"
    local repo license version commit fixture crate_count direct_count direct_list
    repo="$(release_repo_root)"
    if [[ ! -f "$repo/LICENSE" || ! -f "$repo/THIRD-PARTY.md" ]]; then
        add_error "licenses" "LICENSE or THIRD-PARTY.md is missing from the repository"
        return 1
    fi
    mkdir -p "$out_dir/licenses"
    install -m 0644 "$repo/LICENSE" "$out_dir/licenses/LICENSE"
    install -m 0644 "$repo/THIRD-PARTY.md" "$out_dir/licenses/THIRD-PARTY.md"
    license="$(release_cargo_license)"
    version="$(jq -r '.version' "$manifest")"
    commit="$(jq -r '.commit' "$manifest")"
    fixture="$(jq -r '.fixture' "$manifest")"
    crate_count="$(jq -s 'map(select(.source != null)) | length' "$crates_ndjson")"
    direct_count="$(jq 'length' "$direct_json")"
    direct_list="$(jq -r 'join(", ")' "$direct_json")"

    jq -s --slurpfile direct "$direct_json" '
        ($direct[0] // []) as $d
        | map(select(.source != null))
        | map({
            name: .name,
            version: .version,
            source: .source,
            checksum: .checksum,
            direct: (.name as $n | (($d | index($n)) != null)),
            dependencies: (.dependencies // [])
        })
    ' "$crates_ndjson" > "$out_dir/licenses/dependency-inventory.json"

    {
        printf '# SigilNest license and dependency summary\n\n'
        printf -- '- **Version:** `%s`\n' "$version"
        printf -- '- **Source commit:** `%s`\n' "$commit"
        printf -- '- **Project license:** `%s` (`LICENSE`)\n' "${license:-unknown}"
        printf -- '- **Attribution summary:** `THIRD-PARTY.md`\n'
        printf -- '- **Cargo.lock crates:** %s\n' "$crate_count"
        printf -- '- **Direct Cargo.toml dependencies:** %s\n' "$direct_count"
        printf -- '- **Fixture mode:** `%s`\n\n' "$fixture"
        printf '## Direct dependencies\n\n'
        printf '%s\n\n' "$direct_list"
        printf '## Notes\n\n'
        printf -- '- `licenses/dependency-inventory.json` lists every crate in `Cargo.lock` with version, registry source, checksum, and direct-dependency flag.\n'
        printf -- '- Per-crate license expressions are not stored in `Cargo.lock`. Full `cargo metadata` resolution requires the crates.io registry cache or network access, which this offline dry-run does not require; see `THIRD-PARTY.md` for the attribution summary and upstream license texts in crate sources.\n'
        printf -- '- Every release artifact is expected to ship `LICENSE` and `THIRD-PARTY.md` in its payload or alongside the portable archive.\n'
    } > "$out_dir/licenses/license-summary.md"
    chmod 0644 "$out_dir/licenses/license-summary.md" "$out_dir/licenses/dependency-inventory.json"
    return 0
}

outputs_write_sbom() {
    local manifest="$1"
    local crates_ndjson="$2"
    local direct_json="$3"
    local out_file="$4"
    local version commit generated fixture
    version="$(jq -r '.version' "$manifest")"
    commit="$(jq -r '.commit' "$manifest")"
    generated="$(jq -r '.generated_utc' "$manifest")"
    fixture="$(jq -r '.fixture' "$manifest")"

    jq -n \
        --slurpfile manifest "$manifest" \
        --slurpfile crates "$crates_ndjson" \
        --slurpfile direct "$direct_json" \
        --arg version "$version" \
        --arg commit "$commit" \
        --arg generated "$generated" \
        --argjson fixture "$fixture" \
        '
        def purl($p): "pkg:cargo/\($p.name)@\($p.version)";
        def resolve_dep($d; $byname):
            if ($d | contains(" ")) then
                ($d | split(" ") | "\(.[0])@\(.[1])")
            else
                ($byname[$d] // []) as $vs
                | (if ($vs | length) == 1 then "\($d)@\($vs[0])" else empty end)
            end;
        ($manifest[0]) as $m
        | ($crates | map(select(.source != null))) as $c
        | ($c | group_by(.name) | map({key: .[0].name, value: map(.version)}) | from_entries) as $byname
        | ($direct[0] // []) as $direct_deps
        | ($direct_deps | map(. as $n | ($byname[$n] // []) | map("pkg:cargo/\($n)@\(.)")) | flatten | unique) as $root_deps
        | {
            bomFormat: "CycloneDX",
            specVersion: "1.5",
            version: 1,
            metadata: {
                timestamp: $generated,
                tools: [{vendor: "SigilNest", name: "prepare-release.sh", version: "1.0"}],
                component: {
                    type: "application",
                    "bom-ref": "sigilnest@\($version)",
                    name: "SigilNest",
                    version: $version,
                    licenses: [{license: {id: "GPL-3.0-only"}}],
                    externalReferences: [{type: "website", url: "https://sigilnest.com"}]
                },
                properties: [
                    {name: "sigilnest:commit", value: $commit},
                    {name: "sigilnest:dry_run", value: "true"},
                    {name: "sigilnest:fixture", value: ($fixture | tostring)},
                    {name: "sigilnest:license_note", value: "Per-crate license expressions are not stored in Cargo.lock; full cargo metadata resolution requires network/registry cache. See THIRD-PARTY.md and licenses/license-summary.md."}
                ]
            },
            components: (
                ($c | map({
                    type: "library",
                    "bom-ref": purl(.),
                    name: .name,
                    version: .version,
                    purl: purl(.),
                    hashes: (if .checksum then [{alg: "SHA-256", content: .checksum}] else [] end),
                    properties: [{name: "sigilnest:source", value: (.source // "unknown")}]
                }))
                +
                ($m.artifacts | map(select(.present)) | map({
                    type: "file",
                    "bom-ref": "artifact:\(.filename)",
                    name: .filename,
                    version: $version,
                    hashes: [{alg: "SHA-256", content: .sha256}],
                    properties: [
                        {name: "sigilnest:platform", value: .platform},
                        {name: "sigilnest:arch", value: .arch},
                        {name: "sigilnest:platform_arch", value: .platform_arch},
                        {name: "sigilnest:format", value: .format},
                        {name: "sigilnest:source_commit", value: (.source_commit // "")},
                        {name: "sigilnest:synthetic", value: (.synthetic | tostring)},
                        {name: "sigilnest:required", value: (.required | tostring)}
                    ]
                }))
            ),
            dependencies: (
                [{ref: "sigilnest@\($version)", dependsOn: $root_deps}]
                +
                ($c | map({
                    ref: purl(.),
                    dependsOn: ((.dependencies // []) | map(resolve_dep(.; $byname)) | map("pkg:cargo/\(.)") | unique)
                }))
            )
        }
        ' > "$out_file"
    chmod 0644 "$out_file"
}

outputs_write_report() {
    local manifest="$1"
    local out="$2"
    {
        printf '# SigilNest Release Dry-Run Report\n\n'
        jq -r '
            "- **Status:** `\(.verification.status)`\n" +
            "- **Mode:** " + (if .fixture then "fixture (synthetic artifacts)" else "real artifacts" end) + "\n" +
            "- **Version:** `\(.version)`\n" +
            "- **Commit:** `\(.commit)`\n" +
            "- **Generated (UTC):** `\(.generated_utc)`\n" +
            "- **SOURCE_DATE_EPOCH:** " + (if .source_date_epoch == null then "unset" else (.source_date_epoch | tostring) end) + "\n" +
            "- **Dry-run only:** no tags, GitHub Releases, or publishing were performed.\n" +
            "- **Summary:** \(.summary.present_artifacts)/\(.summary.expected_slots) artifacts present, " +
            "\(.summary.missing_required) required missing, \(.summary.missing_optional) optional missing, " +
            "\(.summary.synthetic_artifacts) synthetic, \(.verification.error_count) error(s), \(.verification.warning_count) warning(s)"
        ' "$manifest"
        printf '\n## Missing artifacts and real-artifact gap\n\n'
        jq -r '
            (if (.missing | length) == 0 then "No missing artifacts." else
                (.missing | map("- **\(if .required then "REQUIRED" else "optional" end)** \(.platform) \(.platform_arch) \(.format): `\(.filename)` — \(.reason)") | join("\n"))
             end)
            + (if (.real_artifacts_gap | length) > 0 then
                "\n\nReal-artifact gap (fixture mode; required slots without real artifacts):\n" +
                (.real_artifacts_gap | map("- \(.platform) \(.platform_arch) \(.format): `\(.filename)` — \(.reason)") | join("\n"))
              else "" end)
        ' "$manifest"
        printf '\n## Artifacts\n\n'
        jq -r '
            if (.artifacts | map(select(.present)) | length) == 0 then "No artifacts present."
            else
                (.artifacts | map(select(.present)) | map(
                    "- `\(.filename)` — \(.platform)/\(.platform_arch)/\(.format), " +
                    "size=\(.size), sha256=`\(.sha256)`, commit=`\(.source_commit // "unknown")`, " +
                    "status=`\(.verification_status)`, synthetic=\(.synthetic), " +
                    "metadata=\((.metadata_sources | join(",")) | if . == "" then "none" else . end), " +
                    "checksum_verified=\(.checksum.verified), internal_checksum=\(.internal_checksum_verified), " +
                    "build_id=\(.build_id // "n/a")" +
                    (if (.notes // "") != "" then ", notes=\(.notes)" else "" end)
                ) | join("\n"))
            end
        ' "$manifest"
        printf '\n## Build metadata\n\n'
        jq -r '
            if (.build_metadata_by_platform | length) == 0 then "No sidecar build-info metadata available."
            else
                (.build_metadata_by_platform | map(
                    "- \(.platform)/\(.platform_arch) (`\(.source_file)`): version=`\(.version)`, commit=`\(.commit)`, " +
                    "rustc=`\(.build_metadata.rustc // "n/a")`, cargo=`\(.build_metadata.cargo // "n/a")`, " +
                    "baseline=`\(.build_metadata.baseline // "n/a")`, target=`\(.build_metadata.target // "n/a")`, " +
                    "built_utc=`\(.build_metadata.built_utc // "n/a")`, source_date_epoch=`\(.build_metadata.source_date_epoch // "unset")`, " +
                    "synthetic=\(.build_metadata.synthetic // false)"
                ) | join("\n"))
            end
        ' "$manifest"
        printf '\n## Verification checks\n\n'
        jq -r '.verification.checks[] | "- `\(.name)`: \(.status)\(if .detail then " — " + .detail else "" end)"' "$manifest"
        printf '\n## Errors\n\n'
        jq -r 'if (.errors | length) == 0 then "No errors." else (.errors[] | "- [\(.category)] \(.message)\(if .artifact then " (`" + .artifact + "`)" else "" end)") end' "$manifest"
        printf '\n## Warnings\n\n'
        jq -r 'if (.warnings | length) == 0 then "No warnings." else (.warnings[] | "- [\(.category)] \(.message)\(if .artifact then " (`" + .artifact + "`)" else "" end)") end' "$manifest"
        printf '\n## Checksum manifests\n\n'
        jq -r '
            if (.checksum_manifests | length) == 0 then "No checksum manifests inspected."
            else (.checksum_manifests | map("- \(.platform)/\(.platform_arch): `\(.filename)` present=\(.present), verified=\(.verified), entries=\(.entries)") | join("\n"))
            end
        ' "$manifest"
        printf '\n## Reproducibility\n\n'
        jq -r '
            "- Requested: \(.reproducibility.requested)\n" +
            "- Status: `\(.reproducibility.status)`\n" +
            "- Scope: \(.reproducibility.scope // "n/a")\n" +
            "- SOURCE_DATE_EPOCH: \(.reproducibility.source_date_epoch // "unset")\n" +
            "- Detail: \(.reproducibility.detail // .reproducibility.notes // "n/a")" +
            (if ((.reproducibility.runs // []) | length) > 0 then
                "\n" + (.reproducibility.runs | map("- run \(.run): sha256=`\(.sha256)`, size=\(.size)") | join("\n"))
             else "" end)
        ' "$manifest"
        printf '\n## Outputs (successful dry-run)\n\n'
        printf -- '- `SHA256SUMS` (combined, sorted by filename)\n'
        printf -- '- `release-manifest.json`\n'
        printf -- '- `release-notes.md`\n'
        printf -- '- `release-report.md`\n'
        printf -- '- `licenses/LICENSE`, `licenses/THIRD-PARTY.md`, `licenses/license-summary.md`, `licenses/dependency-inventory.json`\n'
        printf -- '- `SigilNest-%s-sbom.cdx.json`\n' "$(jq -r '.version' "$manifest")"
        printf '\n## Notes\n\n'
        printf -- '- This report was produced by `scripts/release/prepare-release.sh` in dry-run mode.\n'
        printf -- '- Existing tags are `v0.1.0-alpha.1`, `v0.1.0-alpha.2`, and `v0.1.0-alpha.3`; only `v0.1.0-alpha.3` is currently a published GitHub Release. No new tag or release is created or implied.\n'
        printf -- '- On failure, only `release-manifest.json` (status `failed`) and `release-report.md` are written; combined checksums, release notes, licenses, and SBOM are withheld so an incomplete/mixed set is never presented as releasable.\n'
    } > "$out"
    chmod 0644 "$out"
}
