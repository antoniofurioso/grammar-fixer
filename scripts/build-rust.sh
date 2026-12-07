#!/bin/bash
# Builds the Rust static library harper-ffi/target/release/libharper_ffi.a.
# Run before `swift build` (scripts/test.sh does it for you).
set -euo pipefail
cd "$(dirname "$0")/../harper-ffi"
export MACOSX_DEPLOYMENT_TARGET=13.0
cargo build --release --target aarch64-apple-darwin
mkdir -p target/release
cp target/aarch64-apple-darwin/release/libharper_ffi.a target/release/libharper_ffi.a
echo "Built $(pwd)/target/release/libharper_ffi.a"
