#!/usr/bin/env bash
set -uo pipefail
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SMOKE_PLATFORM="linux"
# shellcheck source=scripts/lib/native-smoke-common.sh
source "$script_dir/lib/native-smoke-common.sh"
native_smoke_main "$@"
