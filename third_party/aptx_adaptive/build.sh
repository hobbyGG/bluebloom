#!/bin/bash
set -euo pipefail
# Build the upstream crate separately to preserve its forbid(unsafe_code) boundary.
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export OUT_DIR="$(cd "$(dirname "$3")" && pwd)"
export MACOSX_DEPLOYMENT_TARGET=14.2
export HOME=~
export PATH="$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
flags=(--edition 2024 --target aarch64-apple-darwin -C opt-level=3 -C codegen-units=1)
rustc "${flags[@]}" --crate-type rlib --crate-name aptx_adaptive "$1" -o "$work/libaptx_adaptive.rlib"
rustc "${flags[@]}" --crate-type staticlib --crate-name bb_aptx_adaptive "$2" \
    --extern aptx_adaptive="$work/libaptx_adaptive.rlib" -o "$4"
