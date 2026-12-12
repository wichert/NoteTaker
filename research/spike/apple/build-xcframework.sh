#!/bin/sh
# Build stt-core with UniFFI, generate Swift bindings, and package an xcframework (macOS arm64).
# iOS slices need: rustup target add aarch64-apple-ios aarch64-apple-ios-sim
set -eu
HERE="$(cd "$(dirname "$0")" && pwd)"
CORE="$HERE/../core"
cd "$CORE"
cargo build --release -p stt-core --features uniffi
cargo build --release -p uniffi-bindgen
rm -rf "$HERE/generated" && mkdir -p "$HERE/generated"
./target/release/uniffi-bindgen generate --library target/release/libstt_core.dylib --language swift \
  --out-dir "$HERE/generated" --no-format --metadata-no-deps
HDR="$HERE/generated/include" && mkdir -p "$HDR"
cp "$HERE/generated/stt_coreFFI.h" "$HDR/"
cp "$HERE/generated/stt_coreFFI.modulemap" "$HDR/module.modulemap"
rm -rf "$HERE/AppleBench/SttCoreFFI.xcframework"
xcodebuild -create-xcframework -library target/release/libstt_core.a -headers "$HDR" \
  -output "$HERE/AppleBench/SttCoreFFI.xcframework" >/dev/null
mkdir -p "$HERE/AppleBench/Sources/SttKit"
cp "$HERE/generated/stt_core.swift" "$HERE/AppleBench/Sources/SttKit/stt_core.swift"
echo "xcframework ready"
