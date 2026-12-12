#!/bin/bash
set -euo pipefail

export PATH="$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
output="${DERIVED_FILE_DIR:?Open the Cadence Xcode project to build this library}"
manifest="${SRCROOT:?}/Rust/Cargo.toml"
mkdir -p "$output"
if [[ "${ARCHS:?}" != arm64 ]]; then
    echo "error: Cadence's Rust library requires the supported arm64 macOS target." >&2
    exit 1
fi
cargo build --locked --offline --release --manifest-path "$manifest" \
    --target aarch64-apple-darwin --target-dir "$output/cadence-rust"
archive="$output/cadence-rust/aarch64-apple-darwin/release/libcadence_core.a"
if ! cmp -s "$archive" "$output/libcadence_core.a"; then
    install -m 0644 "$archive" "$output/libcadence_core.a"
fi
