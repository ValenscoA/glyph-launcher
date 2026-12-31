#!/usr/bin/env bash
# Install the pinned Rust toolchain into the current user's RUSTUP_HOME/CARGO_HOME.
#
# The rustup installer binary is pinned to rustup 1.29.4 and verified by
# SHA-256 before execution; there is no `curl | sh` pipeline. Checksum source
# (fetched 2027-01-01 from static.rust-lang.org):
#   https://static.rust-lang.org/rustup/archive/1.29.4/x86_64-unknown-linux-gnu/rustup-init.sha256
#   https://static.rust-lang.org/rustup/archive/1.29.4/aarch64-unknown-linux-gnu/rustup-init.sha256
# The Rust toolchain itself is pinned to 1.101.0 via --default-toolchain.
set -euo pipefail

rustup_version="1.29.4"
toolchain="${1:-1.101.0}"

case "$(uname -m)" in
    x86_64)
        triple="x86_64-unknown-linux-gnu"
        sha256="dd881cd289f588cae10e098b675fe77e2dc66cba7246a2ef2381f33a0f363c13"
        ;;
    aarch64|arm64)
        triple="aarch64-unknown-linux-gnu"
        sha256="62688ed6e38d7331725d3d7d6029811188350be85d74f07f6edf22929a8a9125"
        ;;
    *)
        printf 'unsupported architecture: %s\n' "$(uname -m)" >&2
        exit 1
        ;;
esac

url="https://static.rust-lang.org/rustup/archive/${rustup_version}/${triple}/rustup-init"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

curl --proto '=https' --tlsv1.2 --fail --silent --show-error --location \
    --output "$tmp/rustup-init" "$url"
printf '%s  %s\n' "$sha256" "$tmp/rustup-init" | sha256sum -c -
chmod 0755 "$tmp/rustup-init"
"$tmp/rustup-init" -y --no-modify-path --profile minimal --default-toolchain "$toolchain"
rustc --version | grep -q "^rustc ${toolchain} "
cargo --version | grep -q "^cargo ${toolchain} "
