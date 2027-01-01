#!/usr/bin/env bash
# shellcheck disable=SC2004,SC2034,SC2153
# Artifact matrix loading, discovery, metadata extraction, and verification for
# SigilNest release dry-run preparation.
# shellcheck shell=bash

if [[ -n "${SIGILNEST_RELEASE_ARTIFACTS_SH:-}" ]]; then
    return 0
fi
SIGILNEST_RELEASE_ARTIFACTS_SH=1

# ---------------------------------------------------------------------------
# State
# ---------------------------------------------------------------------------
SLOT_COUNT=0
SLOT_PLATFORM=()
SLOT_CANON=()
SLOT_NATIVE=()
SLOT_TARGET=()
SLOT_ARCH_REQUIRED=()
SLOT_ARCH_OPTIONAL_REASON=()
SLOT_FORMAT=()
SLOT_FILENAME=()
SLOT_REQUIRED=()
SLOT_CHECKSUM_FILE=()
KEYS_ORDER=()

declare -A SLOT_BY_FILENAME=()
declare -A CHECKSUM_SLOT_BY_FILENAME=()
declare -A META_ALIAS_TO_KEY=()
declare -A KEY_PLATFORM=()
declare -A KEY_CANON=()
declare -A KEY_NATIVE=()
declare -A KEY_TARGET=()
declare -A KEY_CHECKSUM_FILE=()
declare -A KEY_SLOTS=()

declare -A ART_PATH=()
declare -A ART_PRESENT=()
declare -A ART_SHA=()
declare -A ART_SIZE=()
declare -A ART_SYNTHETIC=()
declare -A ART_COMMIT=()
declare -A ART_META_JSON=()
declare -A ART_META_SOURCES=()
declare -A ART_CHECKSUM_OK=()
declare -A ART_INTERNAL_OK=()
declare -A ART_ERRORS=()
declare -A ART_FAIL=()
declare -A ART_BIN_SHA=()
declare -A ART_BUILD_ID=()
declare -A ART_NOTES=()
declare -A ART_SIDECAR_INVALID=()

declare -A META_SIDECAR_PATH=()
declare -A META_SIDECAR_JSON=()
declare -A SIDECAR_INVALID=()
declare -A SIDECAR_SYNTHETIC=()
declare -A SIDECAR_COMMIT=()

declare -A CHECKSUM_MANIFEST_PATH=()
declare -A CHECKSUM_MANIFEST_PRESENT=()
declare -A CHECKSUM_MANIFEST_VERIFIED=()
declare -A CHECKSUM_MANIFEST_ENTRIES=()

declare -A ERR_CAT_COUNT=()
ERROR_COUNT=0
WARNING_COUNT=0
ERRORS_FILE=""
WARNINGS_FILE=""

artifacts_init() {
    SLOT_COUNT=0
    SLOT_PLATFORM=()
    SLOT_CANON=()
    SLOT_NATIVE=()
    SLOT_TARGET=()
    SLOT_ARCH_REQUIRED=()
    SLOT_ARCH_OPTIONAL_REASON=()
    SLOT_FORMAT=()
    SLOT_FILENAME=()
    SLOT_REQUIRED=()
    SLOT_CHECKSUM_FILE=()
    KEYS_ORDER=()
    SLOT_BY_FILENAME=()
    CHECKSUM_SLOT_BY_FILENAME=()
    META_ALIAS_TO_KEY=()
    KEY_PLATFORM=()
    KEY_CANON=()
    KEY_NATIVE=()
    KEY_TARGET=()
    KEY_CHECKSUM_FILE=()
    KEY_SLOTS=()
    ART_PATH=()
    ART_PRESENT=()
    ART_SHA=()
    ART_SIZE=()
    ART_SYNTHETIC=()
    ART_COMMIT=()
    ART_META_JSON=()
    ART_META_SOURCES=()
    ART_CHECKSUM_OK=()
    ART_INTERNAL_OK=()
    ART_ERRORS=()
    ART_FAIL=()
    ART_BIN_SHA=()
    ART_BUILD_ID=()
    ART_NOTES=()
    ART_SIDECAR_INVALID=()
    META_SIDECAR_PATH=()
    META_SIDECAR_JSON=()
    SIDECAR_INVALID=()
    SIDECAR_SYNTHETIC=()
    SIDECAR_COMMIT=()
    CHECKSUM_MANIFEST_PATH=()
    CHECKSUM_MANIFEST_PRESENT=()
    CHECKSUM_MANIFEST_VERIFIED=()
    CHECKSUM_MANIFEST_ENTRIES=()
    ERR_CAT_COUNT=()
    ERROR_COUNT=0
    WARNING_COUNT=0
}

# ---------------------------------------------------------------------------
# Error/warning recording
# ---------------------------------------------------------------------------
add_error() {
    local category="$1"
    local message="$2"
    local artifact="${3:-}"
    local slot_idx="${4:-}"
    local platform=""
    local arch=""
    local format=""
    local msg
    ERROR_COUNT=$((ERROR_COUNT + 1))
    ERR_CAT_COUNT["$category"]=$(( ${ERR_CAT_COUNT["$category"]:-0} + 1 ))
    if [[ -n "$slot_idx" ]]; then
        platform="${SLOT_PLATFORM[$slot_idx]:-}"
        arch="${SLOT_CANON[$slot_idx]:-}"
        format="${SLOT_FORMAT[$slot_idx]:-}"
        ART_ERRORS[$slot_idx]=$(( ${ART_ERRORS[$slot_idx]:-0} + 1 ))
    fi
    msg="$(release_redact "$message")"
    jq -nc \
        --arg category "$category" \
        --arg message "$msg" \
        --arg artifact "$artifact" \
        --arg platform "$platform" \
        --arg arch "$arch" \
        --arg format "$format" \
        '{category: $category, message: $message}
         + (if $artifact != "" then {artifact: $artifact} else {} end)
         + (if $platform != "" then {platform: $platform} else {} end)
         + (if $arch != "" then {arch: $arch} else {} end)
         + (if $format != "" then {format: $format} else {} end)' >> "$ERRORS_FILE"
}

add_warning() {
    local category="$1"
    local message="$2"
    local artifact="${3:-}"
    local msg
    WARNING_COUNT=$((WARNING_COUNT + 1))
    msg="$(release_redact "$message")"
    jq -nc \
        --arg category "$category" \
        --arg message "$msg" \
        --arg artifact "$artifact" \
        '{category: $category, message: $message}
         + (if $artifact != "" then {artifact: $artifact} else {} end)' >> "$WARNINGS_FILE"
}

add_artifact_note() {
    local slot_idx="$1"
    local note="$2"
    local current="${ART_NOTES[$slot_idx]:-}"
    if [[ -n "$current" ]]; then
        ART_NOTES[$slot_idx]="${current}; ${note}"
    else
        ART_NOTES[$slot_idx]="$note"
    fi
}

# ---------------------------------------------------------------------------
# Matrix loading
# ---------------------------------------------------------------------------
artifacts_load_matrix() {
    local matrix="$1"
    local version="$2"
    local debversion="$3"
    local rpmversion="$4"
    local archver="$5"
    local pkgrel="$6"
    local platform_json platform
    local arch_json canon native target deb_arch rpm_arch arch_required arch_reason
    local checksum_tpl checksum_file alias_tpl alias key
    local art_json fmt req tpl filename idx

    if [[ ! -f "$matrix" ]]; then
        release_die "artifact matrix missing" "$matrix"
    fi

    while IFS= read -r platform_json; do
        platform="$(jq -r '.platform' <<<"$platform_json")"
        while IFS= read -r arch_json; do
            canon="$(jq -r '.canonical_arch' <<<"$arch_json")"
            native="$(jq -r '.native_arch' <<<"$arch_json")"
            target="$(jq -r '.target' <<<"$arch_json")"
            deb_arch="$(jq -r '.deb_arch // ""' <<<"$arch_json")"
            rpm_arch="$(jq -r '.rpm_arch // ""' <<<"$arch_json")"
            arch_required="$(jq -r '.required' <<<"$arch_json")"
            arch_reason="$(jq -r '.optional_reason // ""' <<<"$arch_json")"
            checksum_tpl="$(jq -r '.checksum_file' <<<"$arch_json")"
            checksum_file="$(release_expand_template "$checksum_tpl" "$version" "$debversion" "$rpmversion" "$archver" "$pkgrel" "$native" "$canon" "$deb_arch" "$rpm_arch" "$target")"
            key="$platform:$native"
            if [[ -z "${KEY_PLATFORM[$key]:-}" ]]; then
                KEYS_ORDER+=("$key")
                KEY_PLATFORM[$key]="$platform"
                KEY_CANON[$key]="$canon"
                KEY_NATIVE[$key]="$native"
                KEY_TARGET[$key]="$target"
                KEY_CHECKSUM_FILE[$key]="$checksum_file"
                KEY_SLOTS[$key]=""
            fi
            CHECKSUM_SLOT_BY_FILENAME["$checksum_file"]="$key"
            while IFS= read -r alias_tpl; do
                [[ -n "$alias_tpl" ]] || continue
                alias="$(release_expand_template "$alias_tpl" "$version" "$debversion" "$rpmversion" "$archver" "$pkgrel" "$native" "$canon" "$deb_arch" "$rpm_arch" "$target")"
                META_ALIAS_TO_KEY["$alias"]="$key"
            done < <(jq -r '.build_info_files[]' <<<"$arch_json")
            while IFS= read -r art_json; do
                fmt="$(jq -r '.format' <<<"$art_json")"
                req="$(jq -r '.required' <<<"$art_json")"
                tpl="$(jq -r '.filename' <<<"$art_json")"
                filename="$(release_expand_template "$tpl" "$version" "$debversion" "$rpmversion" "$archver" "$pkgrel" "$native" "$canon" "$deb_arch" "$rpm_arch" "$target")"
                idx="$SLOT_COUNT"
                SLOT_COUNT=$((SLOT_COUNT + 1))
                SLOT_PLATFORM[$idx]="$platform"
                SLOT_CANON[$idx]="$canon"
                SLOT_NATIVE[$idx]="$native"
                SLOT_TARGET[$idx]="$target"
                SLOT_ARCH_REQUIRED[$idx]="$arch_required"
                SLOT_ARCH_OPTIONAL_REASON[$idx]="$arch_reason"
                SLOT_FORMAT[$idx]="$fmt"
                SLOT_FILENAME[$idx]="$filename"
                SLOT_REQUIRED[$idx]="$req"
                SLOT_CHECKSUM_FILE[$idx]="$checksum_file"
                SLOT_BY_FILENAME["$filename"]="$idx"
                if [[ -z "${KEY_SLOTS[$key]:-}" ]]; then
                    KEY_SLOTS[$key]="$idx"
                else
                    KEY_SLOTS[$key]="${KEY_SLOTS[$key]},$idx"
                fi
            done < <(jq -c '.artifacts[]' <<<"$arch_json")
        done < <(jq -c '.arches[]' <<<"$platform_json")
    done < <(jq -c '.platforms[]' "$matrix")
}

# ---------------------------------------------------------------------------
# Discovery
# ---------------------------------------------------------------------------
artifacts_discover() {
    local dir
    local entry base idx key
    for dir in "$@"; do
        if [[ ! -d "$dir" ]]; then
            add_error "discovery" "artifacts directory does not exist: $(release_display_path "$dir")"
            continue
        fi
        while IFS= read -r -d '' entry; do
            base="$(basename "$entry")"
            if [[ -L "$entry" ]]; then
                add_error "discovery" "symlink is not allowed as release input: $base"
                continue
            fi
            if [[ -d "$entry" ]]; then
                if [[ "$base" == "build-info" ]]; then
                    continue
                fi
                add_error "discovery" "unexpected directory in artifacts input: $base"
                continue
            fi
            if [[ ! -f "$entry" ]]; then
                add_error "discovery" "unsupported file type in artifacts input: $base"
                continue
            fi
            if [[ -n "${SLOT_BY_FILENAME[$base]:-}" ]]; then
                idx="${SLOT_BY_FILENAME[$base]}"
                if [[ "${ART_PRESENT[$idx]:-0}" == "1" ]]; then
                    add_error "discovery" "duplicate asset: $base appears in more than one input location" "$base" "$idx"
                    continue
                fi
                ART_PRESENT[$idx]=1
                ART_PATH[$idx]="$entry"
                continue
            fi
            if [[ -n "${CHECKSUM_SLOT_BY_FILENAME[$base]:-}" ]]; then
                key="${CHECKSUM_SLOT_BY_FILENAME[$base]}"
                if [[ "${CHECKSUM_MANIFEST_PRESENT[$key]:-0}" == "1" ]]; then
                    add_error "discovery" "duplicate checksum manifest: $base"
                    continue
                fi
                CHECKSUM_MANIFEST_PRESENT[$key]=1
                CHECKSUM_MANIFEST_PATH[$key]="$entry"
                continue
            fi
            if [[ "$base" == ".sigilnest-sha256sums.lock" ]]; then
                continue
            fi
            add_error "discovery" "unexpected/unknown artifact: $base"
        done < <(find "$dir" -mindepth 1 -maxdepth 1 -print0)
    done
}

artifacts_scan_build_info() {
    local dir entry base key json
    for dir in "$@"; do
        if [[ ! -d "$dir" ]]; then
            add_error "metadata" "build-info directory does not exist: $(release_display_path "$dir")"
            continue
        fi
        while IFS= read -r -d '' entry; do
            base="$(basename "$entry")"
            if [[ -L "$entry" || ! -f "$entry" ]]; then
                add_error "metadata" "unsupported entry in build-info directory: $base"
                continue
            fi
            key="${META_ALIAS_TO_KEY[$base]:-}"
            if [[ -z "$key" ]]; then
                add_error "metadata" "unexpected build-info file: $base"
                continue
            fi
            if [[ -n "${META_SIDECAR_PATH[$key]:-}" ]]; then
                add_error "metadata" "duplicate build-info for $key (file $base)"
                continue
            fi
            json="$(release_kv_json "$entry")"
            META_SIDECAR_PATH[$key]="$entry"
            META_SIDECAR_JSON[$key]="$json"
        done < <(find "$dir" -mindepth 1 -maxdepth 1 -print0)
    done
}

artifacts_validate_metadata_source() {
    local source="$1"
    local json="$2"
    local platform="$3"
    local native="$4"
    local canon="$5"
    local target="$6"
    local slot_idx="${7:-}"
    local require_commit="${8:-1}"
    local version commit arch target_val synthetic_raw synthetic_norm
    local artifact_name=""

    _META_VERSION=""
    _META_COMMIT=""
    _META_SYNTHETIC=0
    if [[ -n "$slot_idx" ]]; then
        artifact_name="${SLOT_FILENAME[$slot_idx]}"
    fi

    version="$(release_json_get "$json" '.version')"
    commit="$(release_json_get "$json" '.commit')"
    arch="$(release_json_get "$json" '.arch // .architecture')"
    target_val="$(release_json_get "$json" '.target')"
    synthetic_raw="$(release_json_get "$json" '.synthetic // .fixture')"

    if [[ -z "$version" ]]; then
        add_error "version" "$source metadata is missing version" "$artifact_name" "$slot_idx"
    elif [[ "$version" != "$EXPECTED_VERSION" ]]; then
        add_error "version" "$source metadata version '$version' does not match expected '$EXPECTED_VERSION'" "$artifact_name" "$slot_idx"
    fi
    _META_VERSION="$version"

    if [[ -n "$commit" ]]; then
        commit="$(printf '%s' "$commit" | tr '[:upper:]' '[:lower:]')"
        if [[ "$commit" == *-dirty ]]; then
            add_error "commit" "$source metadata commit '$commit' is dirty; release artifacts must come from a clean commit" "$artifact_name" "$slot_idx"
        elif [[ "$commit" != "$EXPECTED_COMMIT" ]]; then
            add_error "commit" "$source metadata commit '$commit' does not match expected '$EXPECTED_COMMIT'" "$artifact_name" "$slot_idx"
        fi
        _META_COMMIT="$commit"
    elif [[ "$require_commit" == "1" ]]; then
        add_error "metadata" "$source metadata is missing source commit" "$artifact_name" "$slot_idx"
    fi

    if [[ -n "$arch" && "$arch" != "$native" && "$arch" != "$canon" ]]; then
        add_error "metadata" "$source metadata arch '$arch' does not match expected '$native' ($canon)" "$artifact_name" "$slot_idx"
    elif [[ -z "$arch" && "$source" != "embedded-plist" ]]; then
        add_warning "metadata" "$source metadata does not record arch for $platform/$native" "$artifact_name"
    fi

    if [[ -n "$target_val" && "$target_val" != "$target" ]]; then
        add_error "metadata" "$source metadata target '$target_val' does not match expected '$target'" "$artifact_name" "$slot_idx"
    fi

    synthetic_norm="$(printf '%s' "$synthetic_raw" | tr '[:upper:]' '[:lower:]')"
    if release_bool_truthy "$synthetic_norm"; then
        _META_SYNTHETIC=1
    fi
    if [[ "$_META_SYNTHETIC" == "1" && "${FIXTURE_MODE:-0}" != "1" ]]; then
        add_error "fixture" "$source metadata marks artifact as synthetic fixture, but --fixture was not supplied" "$artifact_name" "$slot_idx"
    fi
    if [[ "${FIXTURE_MODE:-0}" == "1" && "$_META_SYNTHETIC" != "1" && "$source" != "embedded-plist" ]]; then
        add_error "fixture" "$source metadata is not labeled synthetic in fixture mode" "$artifact_name" "$slot_idx"
    fi
}

artifacts_validate_sidecars() {
    local key json path before
    for key in "${!META_SIDECAR_PATH[@]}"; do
        json="${META_SIDECAR_JSON[$key]}"
        path="${META_SIDECAR_PATH[$key]}"
        before="$ERROR_COUNT"
        artifacts_validate_metadata_source "sidecar" "$json" \
            "${KEY_PLATFORM[$key]}" "${KEY_NATIVE[$key]}" "${KEY_CANON[$key]}" "${KEY_TARGET[$key]}" "" 1
        SIDECAR_SYNTHETIC[$key]="${_META_SYNTHETIC:-0}"
        SIDECAR_COMMIT[$key]="${_META_COMMIT:-}"
        if [[ "$ERROR_COUNT" -gt "$before" ]]; then
            SIDECAR_INVALID[$key]=1
            add_warning "metadata" "sidecar build-info for $key is invalid: $(basename "$path")"
        else
            SIDECAR_INVALID[$key]=0
        fi
    done
}

# ---------------------------------------------------------------------------
# Format inspection helpers
# ---------------------------------------------------------------------------
artifacts_marker_synthetic() {
    local path="$1"
    head -c 512 "$path" 2>/dev/null | grep -q 'SYNTHETIC FIXTURE'
}

artifacts_build_id() {
    local file="$1"
    if release_have readelf; then
        readelf -n "$file" 2>/dev/null | awk '/Build ID:/ { print $3; exit }' || true
    fi
}

artifacts_extract_member() {
    local archive="$1"
    local member="$2"
    local out="$3"
    if release_have bsdtar; then
        if bsdtar -xOf "$archive" "$member" > "$out" 2>/dev/null; then
            return 0
        fi
    fi
    if release_have tar; then
        if tar -xOf "$archive" "$member" > "$out" 2>/dev/null; then
            return 0
        fi
        if tar --zstd -xOf "$archive" "$member" > "$out" 2>/dev/null; then
            return 0
        fi
        if [[ "$archive" == *.zst ]] && release_have zstd; then
            if zstd -dc "$archive" 2>/dev/null | tar -xOf - "$member" > "$out" 2>/dev/null; then
                return 0
            fi
        fi
    fi
    return 1
}

artifacts_tar_cat() {
    local archive="$1"
    local member="$2"
    local out="$3"
    if release_have tar; then
        if tar -xOf "$archive" "$member" > "$out" 2>/dev/null; then
            return 0
        fi
        if tar --zstd -xOf "$archive" "$member" > "$out" 2>/dev/null; then
            return 0
        fi
        if release_have zstd; then
            if zstd -dc "$archive" 2>/dev/null | tar -xOf - "$member" > "$out" 2>/dev/null; then
                return 0
            fi
        fi
    fi
    return 1
}

artifacts_zip_extract() {
    local archive="$1"
    local dest="$2"
    mkdir -p "$dest"
    if release_have unzip; then
        unzip -q "$archive" -d "$dest"
        return $?
    fi
    if release_have bsdtar; then
        bsdtar -xf "$archive" -C "$dest"
        return $?
    fi
    return 1
}

artifacts_zip_cat() {
    local archive="$1"
    local member="$2"
    local out="$3"
    if release_have unzip; then
        if unzip -p "$archive" "$member" > "$out" 2>/dev/null; then
            return 0
        fi
    fi
    if release_have bsdtar; then
        if bsdtar -xOf "$archive" "$member" > "$out" 2>/dev/null; then
            return 0
        fi
    fi
    return 1
}

artifacts_zip_has() {
    local archive="$1"
    local pattern="$2"
    if release_have unzip; then
        unzip -l "$archive" 2>/dev/null | grep -q "$pattern"
        return $?
    fi
    if release_have bsdtar; then
        bsdtar -tf "$archive" 2>/dev/null | grep -q "$pattern"
        return $?
    fi
    return 1
}

artifacts_verify_internal_sums() {
    local dir="$1"
    if [[ ! -f "$dir/SHA256SUMS" ]]; then
        return 1
    fi
    (cd "$dir" && sha256sum -c SHA256SUMS >/dev/null 2>&1)
}

artifacts_parse_plist_value() {
    local plist="$1"
    local key="$2"
    awk -v key="$key" '
        index($0, "<key>" key "</key>") > 0 {
            getline
            line = $0
            sub(/^[[:space:]]*<string>/, "", line)
            sub(/<\/string>[[:space:]]*$/, "", line)
            print line
            exit
        }
    ' "$plist"
}

# Inspect embedded metadata and internal checksums for one artifact.
# Sets globals used by artifacts_process_slot: _EMBED_JSON, _EMBED_SOURCE,
# _EMBED_COMMIT_REQUIRED, _EMBED_SYNTHETIC, _INTERNAL_STATUS, _BIN_SHA,
# _BUILD_ID, _MARKER_SYNTHETIC.
artifacts_inspect_embedded() {
    local idx="$1"
    local path="$2"
    local platform="$3"
    local native="$4"
    local format="$5"
    local filename="$6"
    local version="$7"
    local tmp="$WORK_DIR/inspect-$idx"
    local marker=0

    _EMBED_JSON="{}"
    _EMBED_SOURCE=""
    _EMBED_COMMIT_REQUIRED=0
    _EMBED_SYNTHETIC=0
    _INTERNAL_STATUS="skipped"
    _BIN_SHA=""
    _BUILD_ID=""
    _MARKER_SYNTHETIC=0

    if artifacts_marker_synthetic "$path"; then
        marker=1
        _MARKER_SYNTHETIC=1
    fi

    mkdir -p "$tmp"

    case "$platform:$format" in
        linux:portable)
            local root archive_root
            archive_root="SigilNest-${version}-linux-${native}"
            if ! tar -xzf "$path" -C "$tmp" 2>/dev/null; then
                add_error "metadata" "portable archive could not be extracted: $filename" "$filename" "$idx"
                return 0
            fi
            root="$tmp/$archive_root"
            if [[ ! -d "$root" ]]; then
                add_error "metadata" "portable archive has unexpected top-level layout: $filename" "$filename" "$idx"
                return 0
            fi
            if [[ -f "$root/build-info.txt" ]]; then
                _EMBED_JSON="$(release_kv_json "$root/build-info.txt")"
                _EMBED_SOURCE="embedded-build-info"
                _EMBED_COMMIT_REQUIRED=1
            else
                add_error "metadata" "portable archive is missing build-info.txt: $filename" "$filename" "$idx"
            fi
            if [[ -f "$root/SYNTHETIC-FIXTURE.txt" ]]; then
                _EMBED_SYNTHETIC=1
            fi
            if artifacts_verify_internal_sums "$root"; then
                _INTERNAL_STATUS="verified"
            else
                _INTERNAL_STATUS="failed"
                add_error "internal_checksum" "portable archive internal SHA256SUMS verification failed: $filename" "$filename" "$idx"
            fi
            if [[ -f "$root/usr/bin/sigilnest" ]]; then
                _BIN_SHA="$(release_sha256 "$root/usr/bin/sigilnest")"
                _BUILD_ID="$(artifacts_build_id "$root/usr/bin/sigilnest")"
            else
                add_error "binary" "portable archive is missing usr/bin/sigilnest: $filename" "$filename" "$idx"
            fi
            if [[ -f "$root/usr/bin/sigilnest-gui" ]]; then
                local gui_sha
                gui_sha="$(release_sha256 "$root/usr/bin/sigilnest-gui")"
                if [[ -n "$_EMBED_JSON" ]]; then
                    local expected_gui
                    expected_gui="$(release_json_get "$_EMBED_JSON" '.gui_binary_sha256')"
                    if [[ -n "$expected_gui" && "$gui_sha" != "$expected_gui" ]]; then
                        add_error "binary" "portable archive gui binary hash does not match build-info: $filename" "$filename" "$idx"
                    fi
                fi
            fi
            ;;
        linux:deb)
            if [[ "$marker" == "1" ]]; then
                _EMBED_SOURCE="synthetic-marker"
                add_artifact_note "$idx" "synthetic fixture marker; deb extraction skipped"
                return 0
            fi
            local ctrl data
            if ! release_have ar; then
                add_error "metadata" "ar is required to inspect deb metadata: $filename" "$filename" "$idx"
                return 0
            fi
            if ! (cd "$tmp" && ar x "$path") 2>/dev/null; then
                add_error "metadata" "deb archive could not be extracted: $filename" "$filename" "$idx"
                return 0
            fi
            ctrl="$(find "$tmp" -maxdepth 1 -name 'control.tar*' -print -quit)"
            data="$(find "$tmp" -maxdepth 1 -name 'data.tar*' -print -quit)"
            if [[ -z "$ctrl" || -z "$data" ]]; then
                add_error "metadata" "deb archive is missing control/data members: $filename" "$filename" "$idx"
                return 0
            fi
            if ! artifacts_tar_cat "$ctrl" ./control "$tmp/control"; then
                add_error "metadata" "deb control member could not be read: $filename" "$filename" "$idx"
                return 0
            fi
            local deb_version deb_arch expected_deb_arch
            deb_version="$(awk -F': *' '$1 == "Version" { print $2; exit }' "$tmp/control")"
            deb_arch="$(awk -F': *' '$1 == "Architecture" { print $2; exit }' "$tmp/control")"
            expected_deb_arch="$(jq -r --arg p "$platform" --arg n "$native" '.platforms[] | select(.platform == $p) | .arches[] | select(.native_arch == $n) | .deb_arch' "$(release_matrix_path)")"
            if [[ -z "$deb_version" ]]; then
                add_error "version" "deb control is missing Version: $filename" "$filename" "$idx"
            elif [[ "$deb_version" != "$DEBVERSION" ]]; then
                add_error "version" "deb Version '$deb_version' does not match expected '$DEBVERSION'" "$filename" "$idx"
            fi
            if [[ -n "$expected_deb_arch" && "$deb_arch" != "$expected_deb_arch" ]]; then
                add_error "metadata" "deb Architecture '$deb_arch' does not match expected '$expected_deb_arch'" "$filename" "$idx"
            fi
            if artifacts_tar_cat "$data" ./usr/bin/sigilnest "$tmp/bin"; then
                _BIN_SHA="$(release_sha256 "$tmp/bin")"
                _BUILD_ID="$(artifacts_build_id "$tmp/bin")"
            else
                add_error "binary" "deb payload is missing usr/bin/sigilnest: $filename" "$filename" "$idx"
            fi
            ;;
        linux:arch)
            if [[ "$marker" == "1" ]]; then
                _EMBED_SOURCE="synthetic-marker"
                add_artifact_note "$idx" "synthetic fixture marker; arch package extraction skipped"
                return 0
            fi
            if ! artifacts_extract_member "$path" ".PKGINFO" "$tmp/PKGINFO"; then
                add_error "metadata" "Arch .PKGINFO could not be read: $filename" "$filename" "$idx"
                return 0
            fi
            local pkgname pkgver pkgarch expected_archver
            pkgname="$(awk -F' = ' '$1 == "pkgname" { print $2; exit }' "$tmp/PKGINFO")"
            pkgver="$(awk -F' = ' '$1 == "pkgver" { print $2; exit }' "$tmp/PKGINFO")"
            pkgarch="$(awk -F' = ' '$1 == "arch" { print $2; exit }' "$tmp/PKGINFO")"
            expected_archver="${ARCHVER}-${PKGREL}"
            if [[ "$pkgname" != "sigilnest-bin" ]]; then
                add_error "metadata" "Arch package pkgname '$pkgname' is not sigilnest-bin: $filename" "$filename" "$idx"
            fi
            if [[ "$pkgver" != "$expected_archver" ]]; then
                add_error "version" "Arch pkgver '$pkgver' does not match expected '$expected_archver'" "$filename" "$idx"
            fi
            if [[ "$pkgarch" != "$native" ]]; then
                add_error "metadata" "Arch package arch '$pkgarch' does not match expected '$native'" "$filename" "$idx"
            fi
            if artifacts_extract_member "$path" "usr/bin/sigilnest" "$tmp/bin"; then
                _BIN_SHA="$(release_sha256 "$tmp/bin")"
                _BUILD_ID="$(artifacts_build_id "$tmp/bin")"
            else
                add_error "binary" "Arch package is missing usr/bin/sigilnest: $filename" "$filename" "$idx"
            fi
            ;;
        linux:rpm)
            if [[ "$marker" == "1" ]]; then
                _EMBED_SOURCE="synthetic-marker"
                add_artifact_note "$idx" "synthetic fixture marker; rpm extraction skipped"
                return 0
            fi
            if release_have bsdtar; then
                if artifacts_extract_member "$path" "./usr/bin/sigilnest" "$tmp/bin"; then
                    _BIN_SHA="$(release_sha256 "$tmp/bin")"
                    _BUILD_ID="$(artifacts_build_id "$tmp/bin")"
                    add_artifact_note "$idx" "rpm payload inspected for ELF build ID"
                else
                    add_error "binary" "rpm payload usr/bin/sigilnest could not be extracted: $filename" "$filename" "$idx"
                fi
            else
                add_warning "metadata" "bsdtar unavailable; rpm embedded inspection skipped: $filename" "$filename"
                add_artifact_note "$idx" "rpm payload inspection skipped (bsdtar unavailable); sidecar build-info used"
            fi
            ;;
        linux:appimage|linux:flatpak)
            if [[ "$marker" == "1" ]]; then
                _EMBED_SOURCE="synthetic-marker"
                add_artifact_note "$idx" "synthetic fixture marker; format extraction skipped"
            else
                add_artifact_note "$idx" "embedded metadata inspection not performed without native unpack tooling; sidecar build-info used"
            fi
            ;;
        windows:setup)
            if [[ "$marker" == "1" ]]; then
                _EMBED_SOURCE="synthetic-marker"
                add_artifact_note "$idx" "synthetic fixture marker; installer extraction skipped"
            else
                add_artifact_note "$idx" "installer payload is not unpacked on Linux; sidecar build-info used"
            fi
            ;;
        windows:portable-zip)
            local zip_root
            if ! artifacts_zip_extract "$path" "$tmp"; then
                add_error "metadata" "Windows portable ZIP could not be extracted: $filename" "$filename" "$idx"
                return 0
            fi
            zip_root="$tmp/SigilNest"
            if [[ ! -d "$zip_root" ]]; then
                add_error "metadata" "Windows portable ZIP has unexpected layout: $filename" "$filename" "$idx"
                return 0
            fi
            if [[ -f "$zip_root/build-info.txt" ]]; then
                _EMBED_JSON="$(release_kv_json "$zip_root/build-info.txt")"
                _EMBED_SOURCE="embedded-build-info"
                _EMBED_COMMIT_REQUIRED=1
            else
                add_error "metadata" "Windows portable ZIP is missing SigilNest/build-info.txt: $filename" "$filename" "$idx"
            fi
            if [[ -f "$zip_root/SYNTHETIC-FIXTURE.txt" ]]; then
                _EMBED_SYNTHETIC=1
            fi
            if artifacts_verify_internal_sums "$zip_root"; then
                _INTERNAL_STATUS="verified"
            else
                _INTERNAL_STATUS="failed"
                add_error "internal_checksum" "Windows portable ZIP internal SHA256SUMS verification failed: $filename" "$filename" "$idx"
            fi
            ;;
        macos:dmg)
            if [[ "$marker" == "1" ]]; then
                _EMBED_SOURCE="synthetic-marker"
                add_artifact_note "$idx" "synthetic fixture marker; dmg extraction skipped"
            else
                add_artifact_note "$idx" "dmg payload is not unpacked on Linux; sidecar build-info used"
            fi
            ;;
        macos:zip)
            if ! artifacts_zip_cat "$path" "SigilNest.app/Contents/Info.plist" "$tmp/Info.plist"; then
                add_error "metadata" "macOS ZIP is missing SigilNest.app/Contents/Info.plist: $filename" "$filename" "$idx"
                return 0
            fi
            local plist_version plist_commit plist_json
            plist_version="$(artifacts_parse_plist_value "$tmp/Info.plist" "SigilNestPackageVersion")"
            plist_commit="$(artifacts_parse_plist_value "$tmp/Info.plist" "SigilNestCommit")"
            if [[ -z "$plist_version" ]]; then
                add_error "version" "macOS Info.plist is missing SigilNestPackageVersion: $filename" "$filename" "$idx"
                return 0
            fi
            plist_json="$(jq -nc --arg version "$plist_version" --arg commit "$plist_commit" '{version: $version} + (if $commit != "" then {commit: $commit} else {} end)')"
            _EMBED_JSON="$plist_json"
            _EMBED_SOURCE="embedded-plist"
            _EMBED_COMMIT_REQUIRED=0
            if artifacts_zip_has "$path" "SYNTHETIC-FIXTURE.txt"; then
                _EMBED_SYNTHETIC=1
            fi
            ;;
        *)
            add_error "metadata" "no inspection rule for $platform/$format: $filename" "$filename" "$idx"
            ;;
    esac
}

# ---------------------------------------------------------------------------
# Per-artifact processing
# ---------------------------------------------------------------------------
artifacts_process_slot() {
    local idx="$1"
    local path filename platform native canon format target key
    local sha size sidecar_json embedded_json merged_json sources
    local embedded_commit sidecar_commit effective_commit synthetic
    local expected_bin expected_gui

    path="${ART_PATH[$idx]}"
    filename="${SLOT_FILENAME[$idx]}"
    platform="${SLOT_PLATFORM[$idx]}"
    native="${SLOT_NATIVE[$idx]}"
    canon="${SLOT_CANON[$idx]}"
    format="${SLOT_FORMAT[$idx]}"
    target="${SLOT_TARGET[$idx]}"
    key="$platform:$native"

    ART_ERRORS[$idx]=0
    ART_FAIL[$idx]=0
    ART_INTERNAL_OK[$idx]="skipped"
    ART_CHECKSUM_OK[$idx]="failed"
    ART_SYNTHETIC[$idx]=false
    ART_COMMIT[$idx]=""
    ART_META_JSON[$idx]="{}"
    ART_META_SOURCES[$idx]=""
    ART_BIN_SHA[$idx]=""
    ART_BUILD_ID[$idx]=""
    ART_NOTES[$idx]=""

    sha="$(release_sha256 "$path")"
    size="$(release_file_size "$path")"
    ART_SHA[$idx]="$sha"
    ART_SIZE[$idx]="$size"

    if [[ -n "${META_SIDECAR_JSON[$key]:-}" ]]; then
        sidecar_json="${META_SIDECAR_JSON[$key]}"
    else
        sidecar_json="{}"
    fi
    sources=()
    if [[ -n "${META_SIDECAR_PATH[$key]:-}" ]]; then
        sources+=("sidecar")
    fi
    if [[ "${SIDECAR_INVALID[$key]:-0}" == "1" ]]; then
        ART_SIDECAR_INVALID[$idx]=1
        ART_FAIL[$idx]=1
    else
        ART_SIDECAR_INVALID[$idx]=0
    fi

    artifacts_inspect_embedded "$idx" "$path" "$platform" "$native" "$format" "$filename" "$EXPECTED_VERSION"
    embedded_json="${_EMBED_JSON:-}"
    if [[ -z "$embedded_json" ]]; then
        embedded_json="{}"
    fi
    ART_INTERNAL_OK[$idx]="${_INTERNAL_STATUS:-skipped}"
    ART_BIN_SHA[$idx]="${_BIN_SHA:-}"
    ART_BUILD_ID[$idx]="${_BUILD_ID:-}"

    if [[ -n "${_EMBED_SOURCE:-}" && "${_EMBED_SOURCE}" != "synthetic-marker" ]]; then
        sources+=("${_EMBED_SOURCE}")
        artifacts_validate_metadata_source "${_EMBED_SOURCE}" "$embedded_json" \
            "$platform" "$native" "$canon" "$target" "$idx" "${_EMBED_COMMIT_REQUIRED:-0}"
    fi

    # Synthetic label consistency.
    synthetic=0
    if [[ "${_MARKER_SYNTHETIC:-0}" == "1" || "${_EMBED_SYNTHETIC:-0}" == "1" ]]; then
        synthetic=1
    fi
    if [[ "${SIDECAR_SYNTHETIC[$key]:-0}" == "1" ]]; then
        synthetic=1
    fi
    if [[ -n "$embedded_json" && "$embedded_json" != "{}" ]]; then
        local emb_syn
        emb_syn="$(release_json_get "$embedded_json" '.synthetic // .fixture')"
        if release_bool_truthy "$emb_syn"; then
            synthetic=1
        elif [[ "${_EMBED_SOURCE:-}" == "embedded-build-info" ]]; then
            # A build-info fixture in fixture mode must be labeled.
            if [[ "${FIXTURE_MODE:-0}" == "1" ]]; then
                add_error "fixture" "embedded build-info is not labeled synthetic in fixture mode: $filename" "$filename" "$idx"
            fi
        fi
    fi
    if [[ "$synthetic" == "1" && "${FIXTURE_MODE:-0}" != "1" ]]; then
        add_error "fixture" "artifact is marked synthetic fixture, but --fixture was not supplied: $filename" "$filename" "$idx"
    fi
    if [[ "${FIXTURE_MODE:-0}" == "1" && "$synthetic" != "1" ]]; then
        add_error "fixture" "artifact is not clearly labeled as a synthetic fixture: $filename" "$filename" "$idx"
    fi
    if [[ "$synthetic" == "1" ]]; then
        ART_SYNTHETIC[$idx]=true
    fi

    # Merge metadata and resolve source commit.
    merged_json="$(jq -n --argjson a "$sidecar_json" --argjson b "$embedded_json" '$a * $b')"
    ART_META_JSON[$idx]="$merged_json"
    ART_META_SOURCES[$idx]="$(IFS=,; printf '%s' "${sources[*]:-}")"

    embedded_commit="$(release_json_get "$embedded_json" '.commit')"
    if [[ -n "$embedded_commit" ]]; then
        embedded_commit="$(printf '%s' "$embedded_commit" | tr '[:upper:]' '[:lower:]')"
    fi
    sidecar_commit="${SIDECAR_COMMIT[$key]:-}"
    if [[ -n "$embedded_commit" && -n "$sidecar_commit" && "$embedded_commit" != "$sidecar_commit" ]]; then
        add_error "commit" "embedded metadata commit '$embedded_commit' disagrees with sidecar commit '$sidecar_commit': $filename" "$filename" "$idx"
    fi
    effective_commit="${sidecar_commit:-$embedded_commit}"
    if [[ -z "$effective_commit" ]]; then
        add_error "metadata" "no source commit metadata found for $filename (provide build-info sidecar or embedded build-info)" "$filename" "$idx"
    elif [[ "$effective_commit" == *-dirty ]]; then
        add_error "commit" "source commit '$effective_commit' is dirty: $filename" "$filename" "$idx"
    elif [[ "$effective_commit" != "$EXPECTED_COMMIT" ]]; then
        add_error "commit" "artifact source commit '$effective_commit' does not match expected '$EXPECTED_COMMIT': $filename" "$filename" "$idx"
    fi
    ART_COMMIT[$idx]="$effective_commit"

    # Binary hash checks against merged build-info.
    if [[ -n "${ART_BIN_SHA[$idx]}" ]]; then
        expected_bin="$(release_json_get "$merged_json" '.binary_sha256')"
        if [[ -n "$expected_bin" ]]; then
            if [[ "$format" == "rpm" ]]; then
                if [[ "${ART_BIN_SHA[$idx]}" != "$expected_bin" ]]; then
                    add_artifact_note "$idx" "rpm payload binary hash differs from staged binary (expected strip transform); verifying build ID"
                fi
            elif [[ "${ART_BIN_SHA[$idx]}" != "$expected_bin" ]]; then
                add_error "binary" "observed binary hash does not match build-info binary_sha256: $filename" "$filename" "$idx"
            fi
        fi
    fi
    if [[ "$format" == "portable" && -n "${ART_BIN_SHA[$idx]}" ]]; then
        expected_gui="$(release_json_get "$merged_json" '.gui_binary_sha256')"
        if [[ -n "$expected_gui" ]]; then
            local gui_extracted
            gui_extracted="$WORK_DIR/inspect-$idx/SigilNest-${EXPECTED_VERSION}-linux-${native}/usr/bin/sigilnest-gui"
            if [[ -f "$gui_extracted" ]]; then
                if [[ "$(release_sha256 "$gui_extracted")" != "$expected_gui" ]]; then
                    add_error "binary" "portable gui binary hash does not match build-info gui_binary_sha256: $filename" "$filename" "$idx"
                fi
            fi
        fi
    fi
}

artifacts_process_all() {
    local idx
    for ((idx = 0; idx < SLOT_COUNT; idx++)); do
        if [[ "${ART_PRESENT[$idx]:-0}" == "1" ]]; then
            artifacts_process_slot "$idx"
        fi
    done
}

# ---------------------------------------------------------------------------
# Cross-artifact Linux binary consistency
# ---------------------------------------------------------------------------
artifacts_check_linux_binaries() {
    local key idx ids id unique_id mismatch
    local expected_bin observed_bin build_id
    for key in "${KEYS_ORDER[@]}"; do
        if [[ "${KEY_PLATFORM[$key]}" != "linux" ]]; then
            continue
        fi
        ids=()
        mismatch=0
        for idx in ${KEY_SLOTS[$key]//,/ }; do
            [[ "${ART_PRESENT[$idx]:-0}" == "1" ]] || continue
            build_id="${ART_BUILD_ID[$idx]:-}"
            if [[ -n "$build_id" ]]; then
                ids+=("$build_id")
            fi
        done
        unique_id=""
        if [[ ${#ids[@]} -gt 0 ]]; then
            unique_id="${ids[0]}"
            for id in "${ids[@]}"; do
                if [[ "$id" != "$unique_id" ]]; then
                    mismatch=1
                fi
            done
        fi
        if [[ "$mismatch" == "1" ]]; then
            add_error "binary" "Linux $key artifacts have inconsistent ELF build IDs (mixed builds/commits)"
            for idx in ${KEY_SLOTS[$key]//,/ }; do
                if [[ "${ART_PRESENT[$idx]:-0}" == "1" ]]; then
                    ART_FAIL[$idx]=1
                fi
            done
            continue
        fi
        if [[ -z "$unique_id" ]]; then
            continue
        fi
        for idx in ${KEY_SLOTS[$key]//,/ }; do
            [[ "${ART_PRESENT[$idx]:-0}" == "1" ]] || continue
            if [[ "${SLOT_FORMAT[$idx]}" != "rpm" ]]; then
                continue
            fi
            observed_bin="${ART_BIN_SHA[$idx]:-}"
            local meta_for_bin
            meta_for_bin="${ART_META_JSON[$idx]:-}"
            if [[ -z "$meta_for_bin" ]]; then
                meta_for_bin="{}"
            fi
            expected_bin="$(release_json_get "$meta_for_bin" '.binary_sha256')"
            build_id="${ART_BUILD_ID[$idx]:-}"
            if [[ -n "$observed_bin" && -n "$expected_bin" && "$observed_bin" != "$expected_bin" ]]; then
                if [[ -n "$build_id" && "$build_id" == "$unique_id" ]]; then
                    add_artifact_note "$idx" "rpm strip removed ELF .comment; build ID matches staged binary"
                elif [[ -z "$build_id" ]]; then
                    add_warning "binary" "rpm binary hash differs and build ID is unavailable; transform could not be verified: ${SLOT_FILENAME[$idx]}" "${SLOT_FILENAME[$idx]}"
                else
                    add_error "binary" "rpm payload build ID does not match other Linux artifacts: ${SLOT_FILENAME[$idx]}" "${SLOT_FILENAME[$idx]}" "$idx"
                fi
            fi
        done
    done
}

# ---------------------------------------------------------------------------
# Checksum manifest verification
# ---------------------------------------------------------------------------
artifacts_verify_checksums() {
    local key manifest line lineno expected filename actual idx platform native
    local entries key_failed
    local -A seen_files=()
    local -A covered_slots=()
    for key in "${KEYS_ORDER[@]}"; do
        platform="${KEY_PLATFORM[$key]}"
        native="${KEY_NATIVE[$key]}"
        manifest="${CHECKSUM_MANIFEST_PATH[$key]:-}"
        entries=0
        key_failed=0
        seen_files=()
        covered_slots=()
        if [[ -z "$manifest" ]]; then
            for idx in ${KEY_SLOTS[$key]//,/ }; do
                if [[ "${ART_PRESENT[$idx]:-0}" == "1" ]]; then
                    add_error "checksum" "missing checksum manifest ${KEY_CHECKSUM_FILE[$key]} for present artifact ${SLOT_FILENAME[$idx]}" "${SLOT_FILENAME[$idx]}" "$idx"
                    key_failed=1
                fi
            done
            CHECKSUM_MANIFEST_VERIFIED[$key]="false"
            CHECKSUM_MANIFEST_ENTRIES[$key]=0
            continue
        fi
        lineno=0
        while IFS= read -r line || [[ -n "$line" ]]; do
            lineno=$((lineno + 1))
            line="${line%$'\r'}"
            if [[ -z "$line" ]]; then
                add_error "checksum" "malformed blank line in checksum manifest ${KEY_CHECKSUM_FILE[$key]} (line $lineno)"
                key_failed=1
                continue
            fi
            if [[ ! "$line" =~ ^([0-9a-f]{64})\ \ ([^/]+)$ ]]; then
                add_error "checksum" "malformed checksum line in ${KEY_CHECKSUM_FILE[$key]} (line $lineno)"
                key_failed=1
                continue
            fi
            expected="${BASH_REMATCH[1]}"
            filename="${BASH_REMATCH[2]}"
            if [[ -n "${seen_files[$filename]:-}" ]]; then
                add_error "checksum" "duplicate checksum entry for $filename in ${KEY_CHECKSUM_FILE[$key]}"
                key_failed=1
                continue
            fi
            seen_files[$filename]=1
            entries=$((entries + 1))
            if [[ -z "${SLOT_BY_FILENAME[$filename]:-}" ]]; then
                add_error "checksum" "checksum manifest ${KEY_CHECKSUM_FILE[$key]} references unknown artifact: $filename"
                key_failed=1
                continue
            fi
            idx="${SLOT_BY_FILENAME[$filename]}"
            if [[ "${SLOT_PLATFORM[$idx]}" != "$platform" || "${SLOT_NATIVE[$idx]}" != "$native" ]]; then
                add_error "checksum" "checksum manifest ${KEY_CHECKSUM_FILE[$key]} references artifact from another platform/arch: $filename" "$filename" "$idx"
                key_failed=1
                continue
            fi
            if [[ "${ART_PRESENT[$idx]:-0}" != "1" ]]; then
                add_error "checksum" "checksum manifest ${KEY_CHECKSUM_FILE[$key]} references missing artifact: $filename" "$filename" "$idx"
                key_failed=1
                continue
            fi
            covered_slots[$idx]=1
            actual="${ART_SHA[$idx]}"
            if [[ "$actual" != "$expected" ]]; then
                add_error "checksum" "checksum mismatch for $filename: expected $expected, got $actual" "$filename" "$idx"
                ART_CHECKSUM_OK[$idx]="failed"
                key_failed=1
            else
                ART_CHECKSUM_OK[$idx]="verified"
            fi
        done < "$manifest"
        for idx in ${KEY_SLOTS[$key]//,/ }; do
            if [[ "${ART_PRESENT[$idx]:-0}" == "1" && -z "${covered_slots[$idx]:-}" ]]; then
                add_error "checksum" "artifact is not listed in ${KEY_CHECKSUM_FILE[$key]}: ${SLOT_FILENAME[$idx]}" "${SLOT_FILENAME[$idx]}" "$idx"
                ART_CHECKSUM_OK[$idx]="failed"
                key_failed=1
            fi
        done
        if [[ "$key_failed" == "0" ]]; then
            CHECKSUM_MANIFEST_VERIFIED[$key]="true"
        else
            CHECKSUM_MANIFEST_VERIFIED[$key]="false"
        fi
        CHECKSUM_MANIFEST_ENTRIES[$key]="$entries"
        local mode
        mode="$(stat -c '%a' "$manifest" 2>/dev/null || true)"
        if [[ -n "$mode" && "$mode" != "644" && "$mode" != "444" ]]; then
            add_warning "checksum" "checksum manifest is not world-readable (mode $mode): ${KEY_CHECKSUM_FILE[$key]}"
        fi
    done
}

# ---------------------------------------------------------------------------
# Missing artifacts and final records
# ---------------------------------------------------------------------------
artifacts_validate_missing() {
    local idx arch_required slot_required is_required key sibling_present reason
    for ((idx = 0; idx < SLOT_COUNT; idx++)); do
        [[ "${ART_PRESENT[$idx]:-0}" == "1" ]] && continue
        arch_required="${SLOT_ARCH_REQUIRED[$idx]}"
        slot_required="${SLOT_REQUIRED[$idx]}"
        is_required=0
        if [[ "$arch_required" == "true" && "$slot_required" == "true" ]]; then
            is_required=1
        fi
        key="${SLOT_PLATFORM[$idx]}:${SLOT_NATIVE[$idx]}"
        sibling_present=0
        for sibling in ${KEY_SLOTS[$key]//,/ }; do
            if [[ "${ART_PRESENT[$sibling]:-0}" == "1" ]]; then
                sibling_present=1
            fi
        done
        if [[ "$is_required" == "1" ]]; then
            add_error "missing" "missing required artifact: ${SLOT_PLATFORM[$idx]} ${SLOT_NATIVE[$idx]} ${SLOT_FORMAT[$idx]} (${SLOT_FILENAME[$idx]})" "${SLOT_FILENAME[$idx]}" "$idx"
        elif [[ "$sibling_present" == "1" ]]; then
            add_error "missing" "incomplete optional artifact set: ${SLOT_PLATFORM[$idx]} ${SLOT_NATIVE[$idx]} is missing ${SLOT_FILENAME[$idx]}" "${SLOT_FILENAME[$idx]}" "$idx"
        fi
    done
}

artifacts_write_artifacts_ndjson() {
    local out="$1"
    local idx key filename platform canon native format required optional present synthetic status
    local size sha commit sources meta_json checksum_ok internal_ok notes bin_sha build_id reason meta_norm
    : > "$out"
    for ((idx = 0; idx < SLOT_COUNT; idx++)); do
        filename="${SLOT_FILENAME[$idx]}"
        platform="${SLOT_PLATFORM[$idx]}"
        canon="${SLOT_CANON[$idx]}"
        native="${SLOT_NATIVE[$idx]}"
        format="${SLOT_FORMAT[$idx]}"
        if [[ "${SLOT_ARCH_REQUIRED[$idx]}" == "true" && "${SLOT_REQUIRED[$idx]}" == "true" ]]; then
            required=true
            optional=false
        else
            required=false
            optional=true
        fi
        if [[ "${ART_PRESENT[$idx]:-0}" == "1" ]]; then
            present=true
            synthetic=false
            if [[ "${ART_SYNTHETIC[$idx]:-false}" == "true" ]]; then
                synthetic=true
            fi
            size="${ART_SIZE[$idx]}"
            sha="${ART_SHA[$idx]}"
            commit="${ART_COMMIT[$idx]:-}"
            sources="${ART_META_SOURCES[$idx]:-}"
            meta_json="${ART_META_JSON[$idx]:-}"
            if [[ -z "$meta_json" ]]; then
                meta_json="{}"
            fi
            meta_norm="$(release_normalize_build_metadata "$meta_json")"
            checksum_ok=false
            if [[ "${ART_CHECKSUM_OK[$idx]:-}" == "verified" ]]; then
                checksum_ok=true
            fi
            internal_ok=null
            case "${ART_INTERNAL_OK[$idx]:-skipped}" in
                verified) internal_ok=true ;;
                failed) internal_ok=false ;;
                *) internal_ok=null ;;
            esac
            notes="${ART_NOTES[$idx]:-}"
            bin_sha="${ART_BIN_SHA[$idx]:-}"
            build_id="${ART_BUILD_ID[$idx]:-}"
            if [[ "${ART_ERRORS[$idx]:-0}" -gt 0 || "${ART_FAIL[$idx]:-0}" -gt 0 || "${ART_SIDECAR_INVALID[$idx]:-0}" == "1" ]]; then
                status="failed"
            else
                status="verified"
            fi
            jq -nc \
                --arg filename "$filename" \
                --arg platform "$platform" \
                --arg arch "$canon" \
                --arg platform_arch "$native" \
                --arg format "$format" \
                --argjson required "$required" \
                --argjson optional "$optional" \
                --argjson present "$present" \
                --argjson synthetic "$synthetic" \
                --argjson size "$size" \
                --arg sha256 "$sha" \
                --arg source_commit "$commit" \
                --arg sources "$sources" \
                --argjson build_metadata "$meta_norm" \
                --arg status "$status" \
                --arg checksum_manifest "${SLOT_CHECKSUM_FILE[$idx]}" \
                --argjson checksum_verified "$checksum_ok" \
                --argjson internal_ok "$internal_ok" \
                --arg bin_sha "$bin_sha" \
                --arg build_id "$build_id" \
                --arg notes "$notes" \
                '{
                    filename: $filename,
                    platform: $platform,
                    arch: $arch,
                    platform_arch: $platform_arch,
                    format: $format,
                    required: $required,
                    optional: $optional,
                    present: $present,
                    synthetic: $synthetic,
                    size: $size,
                    sha256: $sha256,
                    source_commit: (if $source_commit != "" then $source_commit else null end),
                    metadata_sources: (if $sources == "" then [] else ($sources | split(",")) end),
                    build_metadata: $build_metadata,
                    verification_status: $status,
                    checksum: {manifest: $checksum_manifest, verified: $checksum_verified},
                    internal_checksum_verified: $internal_ok,
                    binary_sha256_observed: (if $bin_sha != "" then $bin_sha else null end),
                    build_id: (if $build_id != "" then $build_id else null end),
                    notes: $notes
                }' >> "$out"
        else
            present=false
            synthetic=false
            key="${platform}:${native}"
            reason="missing required artifact"
            if [[ "$required" == "false" ]]; then
                reason="optional artifact not provided"
                if [[ "${SLOT_ARCH_REQUIRED[$idx]}" == "false" && -n "${SLOT_ARCH_OPTIONAL_REASON[$idx]:-}" ]]; then
                    reason="${SLOT_ARCH_OPTIONAL_REASON[$idx]}"
                fi
            fi
            jq -nc \
                --arg filename "$filename" \
                --arg platform "$platform" \
                --arg arch "$canon" \
                --arg platform_arch "$native" \
                --arg format "$format" \
                --argjson required "$required" \
                --argjson optional "$optional" \
                --arg reason "$reason" \
                '{
                    filename: $filename,
                    platform: $platform,
                    arch: $arch,
                    platform_arch: $platform_arch,
                    format: $format,
                    required: $required,
                    optional: $optional,
                    present: false,
                    synthetic: false,
                    size: null,
                    sha256: null,
                    source_commit: null,
                    metadata_sources: [],
                    build_metadata: null,
                    verification_status: "missing",
                    checksum: null,
                    internal_checksum_verified: null,
                    binary_sha256_observed: null,
                    build_id: null,
                    notes: "",
                    reason: $reason
                }' >> "$out"
        fi
    done
}

artifacts_write_missing_ndjson() {
    local out="$1"
    local idx key arch_required slot_required required optional reason
    : > "$out"
    for ((idx = 0; idx < SLOT_COUNT; idx++)); do
        [[ "${ART_PRESENT[$idx]:-0}" == "1" ]] && continue
        arch_required="${SLOT_ARCH_REQUIRED[$idx]}"
        slot_required="${SLOT_REQUIRED[$idx]}"
        if [[ "$arch_required" == "true" && "$slot_required" == "true" ]]; then
            required=true
            optional=false
            reason="missing required artifact"
        else
            required=false
            optional=true
            reason="optional artifact not provided"
            if [[ "$arch_required" == "false" && -n "${SLOT_ARCH_OPTIONAL_REASON[$idx]:-}" ]]; then
                reason="${SLOT_ARCH_OPTIONAL_REASON[$idx]}"
            fi
        fi
        jq -nc \
            --arg platform "${SLOT_PLATFORM[$idx]}" \
            --arg arch "${SLOT_CANON[$idx]}" \
            --arg platform_arch "${SLOT_NATIVE[$idx]}" \
            --arg format "${SLOT_FORMAT[$idx]}" \
            --arg filename "${SLOT_FILENAME[$idx]}" \
            --argjson required "$required" \
            --argjson optional "$optional" \
            --arg reason "$reason" \
            '{platform: $platform, arch: $arch, platform_arch: $platform_arch, format: $format, filename: $filename, required: $required, optional: $optional, reason: $reason}' >> "$out"
    done
}

artifacts_write_checksum_manifests_ndjson() {
    local out="$1"
    local key present verified entries
    : > "$out"
    for key in "${KEYS_ORDER[@]}"; do
        if [[ "${CHECKSUM_MANIFEST_PRESENT[$key]:-0}" != "1" ]]; then
            # Include a record only when at least one artifact in the slot is present.
            local any=0 idx
            for idx in ${KEY_SLOTS[$key]//,/ }; do
                if [[ "${ART_PRESENT[$idx]:-0}" == "1" ]]; then
                    any=1
                fi
            done
            [[ "$any" == "1" ]] || continue
        fi
        present=false
        if [[ "${CHECKSUM_MANIFEST_PRESENT[$key]:-0}" == "1" ]]; then
            present=true
        fi
        verified=false
        if [[ "${CHECKSUM_MANIFEST_VERIFIED[$key]:-false}" == "true" ]]; then
            verified=true
        fi
        entries="${CHECKSUM_MANIFEST_ENTRIES[$key]:-0}"
        jq -nc \
            --arg platform "${KEY_PLATFORM[$key]}" \
            --arg arch "${KEY_CANON[$key]}" \
            --arg platform_arch "${KEY_NATIVE[$key]}" \
            --arg filename "${KEY_CHECKSUM_FILE[$key]}" \
            --argjson present "$present" \
            --argjson verified "$verified" \
            --argjson entries "$entries" \
            '{platform: $platform, arch: $arch, platform_arch: $platform_arch, filename: $filename, present: $present, verified: $verified, entries: $entries}' >> "$out"
    done
}

artifacts_write_meta_summary_ndjson() {
    local out="$1"
    local key json norm
    : > "$out"
    for key in "${KEYS_ORDER[@]}"; do
        if [[ -z "${META_SIDECAR_PATH[$key]:-}" ]]; then
            continue
        fi
        json="${META_SIDECAR_JSON[$key]}"
        norm="$(release_normalize_build_metadata "$json")"
        jq -nc \
            --arg platform "${KEY_PLATFORM[$key]}" \
            --arg arch "${KEY_CANON[$key]}" \
            --arg platform_arch "${KEY_NATIVE[$key]}" \
            --arg source_file "$(basename "${META_SIDECAR_PATH[$key]}")" \
            --arg version "$(release_json_get "$json" '.version')" \
            --arg commit "$(release_json_get "$json" '.commit')" \
            --argjson build_metadata "$norm" \
            '{platform: $platform, arch: $arch, platform_arch: $platform_arch, source_file: $source_file, version: $version, commit: $commit, build_metadata: $build_metadata}' >> "$out"
    done
}
