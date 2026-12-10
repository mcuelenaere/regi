#!/usr/bin/env bash
#
# Builds the RDP core (Rust/regi-rdp, IronRDP underneath) into
# Packages/KVMKit/Binaries/RegiRDPCore.xcframework, which KVMKit's
# RDPBackendKit target links. Run it before building KVMKit or the app,
# and again after changing anything under Rust/.
#
# Needs Rust with both macOS targets, since release builds are universal:
#   rustup target add aarch64-apple-darwin x86_64-apple-darwin
#
# --locked keeps the crate versions in Cargo.lock: a new resolution could
# pick versions too fresh for supply-chain scanners, and IronRDP is pinned
# to a git revision anyway.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

CRATE=Rust/regi-rdp
OUT=Packages/KVMKit/Binaries/RegiRDPCore.xcframework
TARGET_DIR="${CARGO_TARGET_DIR:-$CRATE/target}"
# The app's minimum macOS (Package.swift, project.yml). Without it the C code
# in the crates (aws-lc) targets the SDK's macOS, and the app's link warns
# that objects were built for a newer macOS than it supports.
export MACOSX_DEPLOYMENT_TARGET=14.0

for target in aarch64-apple-darwin x86_64-apple-darwin; do
    cargo build --manifest-path "$CRATE/Cargo.toml" --release --locked --lib --target "$target"
done

LIB_DIR="$(mktemp -d)"
trap 'rm -rf "$LIB_DIR"' EXIT
lipo -create -output "$LIB_DIR/libregi_rdp.a" \
    "$TARGET_DIR/aarch64-apple-darwin/release/libregi_rdp.a" \
    "$TARGET_DIR/x86_64-apple-darwin/release/libregi_rdp.a"

rm -rf "$OUT"
xcodebuild -create-xcframework -library "$LIB_DIR/libregi_rdp.a" -headers "$CRATE/include" -output "$OUT"
