#!/bin/sh
# Builds stt-core for Apple platforms and produces what SttKit links against:
#   stt/apple/SttKit/SttCoreFFI.xcframework                 (static library + C header)
#   stt/apple/SttKit/Sources/SttCoreBindings/stt_core.swift (generated Swift bindings)
# Both are build outputs (git-ignored). iOS slices are added when the Rust targets are installed:
#   rustup target add aarch64-apple-ios aarch64-apple-ios-sim
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CORE="$ROOT/stt/core"
KIT="$ROOT/stt/apple/SttKit"
GEN="$CORE/target/uniffi-swift"
PROFILE="${PROFILE:-release}"

cd "$CORE"
cargo build --profile "$PROFILE" -p uniffi-bindgen
targets="aarch64-apple-darwin"
for t in aarch64-apple-ios aarch64-apple-ios-sim; do
  rustup target list --installed 2>/dev/null | grep -qx "$t" && targets="$targets $t"
done
for t in $targets; do
  cargo build --profile "$PROFILE" -p stt-ffi --target "$t"
done

rm -rf "$GEN" && mkdir -p "$GEN/include"
./target/$PROFILE/uniffi-bindgen generate --library "target/aarch64-apple-darwin/$PROFILE/libstt_ffi.dylib" \
  --language swift --out-dir "$GEN" --no-format
cp "$GEN/stt_coreFFI.h" "$GEN/include/"
cp "$GEN/stt_coreFFI.modulemap" "$GEN/include/module.modulemap"

args=""
for t in $targets; do args="$args -library target/$t/$PROFILE/libstt_ffi.a -headers $GEN/include"; done
rm -rf "$KIT/SttCoreFFI.xcframework"
# shellcheck disable=SC2086
xcodebuild -create-xcframework $args -output "$KIT/SttCoreFFI.xcframework" >/dev/null
mkdir -p "$KIT/Sources/SttCoreBindings"
cp "$GEN/stt_core.swift" "$KIT/Sources/SttCoreBindings/stt_core.swift"
echo "SttCoreFFI.xcframework built for: $targets"
