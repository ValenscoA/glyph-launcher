#!/usr/bin/env bash
# Download this workflow run's Linux distribution artifacts via the GitHub
# Actions artifacts API.
#
# Raw (archive: false) uploads are exposed by GitHub as file-backed artifacts
# named after the uploaded file; the artifact zip endpoint returns the raw
# bytes for them. The dedicated flatpak job uploads a normal zip archive named
# sigilnest-linux-x86_64-flatpak, which is also downloaded when present.
#
# Requires GH_TOKEN (read-only actions: read is sufficient) and gh.
set -euo pipefail

usage() {
    cat <<'EOF'
Usage: scripts/linux/ci/download-artifacts.sh --repository <owner/repo> --run-id <id> --dest <dir> [--manifest <file>] [--help]

Options:
  --repository <repo>   GitHub repository (GITHUB_REPOSITORY)
  --run-id <id>         Workflow run id (GITHUB_RUN_ID)
  --dest <dir>          Directory to download artifacts into
  --manifest <file>     Download manifest path (default: <dest>/download-manifest.tsv)
  --help                Show this help
EOF
}

repository=""
run_id=""
dest=""
manifest=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --repository)
            [[ $# -ge 2 ]] || { echo "--repository requires a value" >&2; exit 2; }
            repository="$2"
            shift 2
            ;;
        --repository=*)
            repository="${1#*=}"
            shift
            ;;
        --run-id)
            [[ $# -ge 2 ]] || { echo "--run-id requires a value" >&2; exit 2; }
            run_id="$2"
            shift 2
            ;;
        --run-id=*)
            run_id="${1#*=}"
            shift
            ;;
        --dest)
            [[ $# -ge 2 ]] || { echo "--dest requires a value" >&2; exit 2; }
            dest="$2"
            shift 2
            ;;
        --dest=*)
            dest="${1#*=}"
            shift
            ;;
        --manifest)
            [[ $# -ge 2 ]] || { echo "--manifest requires a value" >&2; exit 2; }
            manifest="$2"
            shift 2
            ;;
        --manifest=*)
            manifest="${1#*=}"
            shift
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            echo "unknown argument: $1 (use --help)" >&2
            exit 2
            ;;
    esac
done

[[ -n "$repository" && -n "$run_id" && -n "$dest" ]] || { echo "--repository, --run-id and --dest are required" >&2; exit 2; }
if ! command -v gh >/dev/null 2>&1; then
    echo "gh CLI is required to download artifacts" >&2
    exit 1
fi
if [[ -z "${GH_TOKEN:-}" && -z "${GITHUB_TOKEN:-}" ]]; then
    echo "GH_TOKEN or GITHUB_TOKEN must be set for the artifacts API" >&2
    exit 1
fi

mkdir -p "$dest"
if [[ -z "$manifest" ]]; then
    manifest="$dest/download-manifest.tsv"
fi
mkdir -p "$(dirname "$manifest")"

list_file="$(mktemp "${TMPDIR:-/tmp}/sigilnest-artifacts-list.XXXXXX")"
trap 'rm -f "$list_file"' EXIT

gh api "repos/${repository}/actions/runs/${run_id}/artifacts?per_page=100" --paginate \
    --jq '.artifacts[] | [.id, .name, (.expired | tostring)] | @tsv' > "$list_file"

is_linux_artifact() {
    local name="$1"
    case "$name" in
        */*|*\\*|"") return 1 ;;
        SigilNest-*-linux-x86_64.tar.gz|SigilNest-*-linux-aarch64.tar.gz) return 0 ;;
        SigilNest-*-linux-x86_64.AppImage|SigilNest-*-linux-aarch64.AppImage) return 0 ;;
        SigilNest-*-linux-x86_64-SHA256SUMS.txt|SigilNest-*-linux-aarch64-SHA256SUMS.txt) return 0 ;;
        sigilnest_*_amd64.deb|sigilnest_*_arm64.deb) return 0 ;;
        sigilnest-*.x86_64.rpm|sigilnest-*.aarch64.rpm) return 0 ;;
        sigilnest-*-x86_64.pkg.tar.zst) return 0 ;;
        com.sigilnest.launcher-*-x86_64.flatpak|com.sigilnest.launcher-*-aarch64.flatpak) return 0 ;;
        sigilnest-linux-x86_64-flatpak) return 0 ;;
        *) return 1 ;;
    esac
}

: > "$manifest"
count=0
failed=0
while IFS=$'\t' read -r artifact_id artifact_name expired; do
    [[ -n "$artifact_id" ]] || continue
    if ! is_linux_artifact "$artifact_name"; then
        continue
    fi
    if [[ "$expired" == "true" ]]; then
        echo "artifact expired: ${artifact_name} (id ${artifact_id})" >&2
        failed=1
        continue
    fi
    target="$dest/$artifact_name"
    part="$target.part"
    attempt=1
    downloaded=0
    while [[ "$attempt" -le 3 ]]; do
        rm -f "$part"
        if gh api "repos/${repository}/actions/artifacts/${artifact_id}/zip" > "$part" 2>/dev/null; then
            :
        fi
        if [[ -s "$part" ]]; then
            mv -f "$part" "$target"
            downloaded=1
            break
        fi
        rm -f "$part"
        sleep $((attempt * 2))
        attempt=$((attempt + 1))
    done
    if [[ "$downloaded" -ne 1 ]]; then
        echo "failed to download artifact ${artifact_name} (id ${artifact_id})" >&2
        failed=1
        continue
    fi
    size="$(wc -c < "$target" | tr -d '[:space:]')"
    sha="$(sha256sum "$target" | awk '{print $1}')"
    printf '%s\t%s\t%s\t%s\n' "$artifact_id" "$artifact_name" "$size" "$sha" >> "$manifest"
    printf 'downloaded %s (%s bytes, sha256 %s)\n' "$artifact_name" "$size" "$sha"
    count=$((count + 1))
done < "$list_file"

if [[ "$failed" -ne 0 ]]; then
    echo "one or more Linux artifacts failed to download" >&2
    exit 1
fi
if [[ "$count" -eq 0 ]]; then
    echo "no Linux distribution artifacts found in run ${run_id}" >&2
    cat "$list_file" >&2
    exit 1
fi
printf 'downloaded %d Linux artifact(s) into %s\n' "$count" "$(basename "$dest")"
