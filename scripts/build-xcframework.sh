#!/bin/bash
# Build the Rust core for Apple platforms and package it, with its generated
# Swift bindings, where the Xcode project expects to find them:
#
#   apple/CadenceKit/Frameworks/CadenceCoreFFI.xcframework    static libraries + C header
#   apple/CadenceKit/Sources/CoreBindings/cadence_core.swift  Swift bindings
#
# Run on a Mac with Xcode and rustup installed. Pass --debug for a faster,
# unoptimised build.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CORE="$ROOT/core"
OUT="$ROOT/apple/CadenceKit/Frameworks"
BINDINGS_SWIFT="$ROOT/apple/CadenceKit/Sources/CoreBindings"

PROFILE="release"
PROFILE_FLAG="--release"
if [[ "${1:-}" == "--debug" ]]; then
  PROFILE="debug"
  PROFILE_FLAG=""
fi

# Apple Silicon Mac, iPhone, and the iPhone simulator on Apple Silicon.
TARGETS=(aarch64-apple-darwin aarch64-apple-ios aarch64-apple-ios-sim)

export MACOSX_DEPLOYMENT_TARGET="26.0"
export IPHONEOS_DEPLOYMENT_TARGET="26.0"

command -v rustup >/dev/null || { echo "rustup is required: https://rustup.rs" >&2; exit 1; }
command -v xcodebuild >/dev/null || { echo "Xcode command line tools are required" >&2; exit 1; }

cd "$CORE"
for target in "${TARGETS[@]}"; do
  rustup target add "$target" >/dev/null
  echo "==> Building cadence-ffi for $target ($PROFILE)"
  cargo build -p cadence-ffi $PROFILE_FLAG --target "$target"
done

echo "==> Generating Swift bindings"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
cargo run -q -p cadence-ffi --features bindgen --bin uniffi-bindgen -- \
  generate --library "target/aarch64-apple-darwin/$PROFILE/libcadence_core.a" \
  --language swift --out-dir "$WORK/bindings"

HEADERS="$WORK/headers"
mkdir -p "$HEADERS" "$BINDINGS_SWIFT"
cp "$WORK/bindings/cadence_coreFFI.h" "$HEADERS/"
# Xcode looks for a file named exactly module.modulemap.
cp "$WORK/bindings/cadence_coreFFI.modulemap" "$HEADERS/module.modulemap"
cp "$WORK/bindings/cadence_core.swift" "$BINDINGS_SWIFT/cadence_core.swift"

echo "==> Packaging XCFramework"
rm -rf "$OUT/CadenceCoreFFI.xcframework"
mkdir -p "$OUT"
ARGS=()
for target in "${TARGETS[@]}"; do
  ARGS+=(-library "target/$target/$PROFILE/libcadence_core.a" -headers "$HEADERS")
done
xcodebuild -create-xcframework "${ARGS[@]}" -output "$OUT/CadenceCoreFFI.xcframework" >/dev/null

echo "Done: $OUT/CadenceCoreFFI.xcframework"
