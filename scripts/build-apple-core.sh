#!/bin/sh
# Builds stt-core for Apple platforms and produces what SttKit links against:
#   stt/apple/SttKit/SttCoreFFI.xcframework                 (static library + C header)
#   stt/apple/SttKit/Sources/SttCoreBindings/stt_core.swift (generated Swift bindings)
# Both are build outputs (git-ignored). iOS slices are added when the Rust targets are installed:
#   rustup target add aarch64-apple-ios aarch64-apple-ios-sim
# With REQUIRE_IOS=1 (make apple-core, CI) their absence is an error, so a build without the iOS
# slices can't go unnoticed (ADR 0011).
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CORE="$ROOT/stt/core"
KIT="$ROOT/stt/apple/SttKit"
GEN="$CORE/target/uniffi-swift"
PROFILE="${PROFILE:-release}"

cd "$CORE"
# The generator only writes the Swift bindings: optimizing it takes longer than running it.
cargo build -p uniffi-bindgen
targets="aarch64-apple-darwin"
for t in aarch64-apple-ios aarch64-apple-ios-sim; do
  if rustup target list --installed 2>/dev/null | grep -qx "$t"; then
    targets="$targets $t"
  elif [ "${REQUIRE_IOS:-0}" = 1 ]; then
    echo "error: the Rust target $t is missing: rustup target add aarch64-apple-ios aarch64-apple-ios-sim" >&2
    exit 1
  fi
done
# One cargo run for all targets: it builds them side by side.
target_args=""
for t in $targets; do target_args="$target_args --target $t"; done
# shellcheck disable=SC2086
cargo build --profile "$PROFILE" -p stt-ffi $target_args

rm -rf "$GEN" && mkdir -p "$GEN/include"
./target/debug/uniffi-bindgen generate --library "target/aarch64-apple-darwin/$PROFILE/libstt_ffi.dylib" \
  --language swift --out-dir "$GEN" --no-format
cp "$GEN/stt_coreFFI.h" "$GEN/include/"
cp "$GEN/stt_coreFFI.modulemap" "$GEN/include/module.modulemap"

# Prelink each slice into one object whose only global symbols are the UniFFI entry points.
# Other Rust static libraries in the app (FluidAudio ships one) carry their own copy of the Rust
# standard library; without this the final link fails on duplicate symbols (rust_eh_personality).
printf '_uniffi_*\n_ffi_stt_core_*\n' > "$GEN/exports.txt"
args=""
for t in $targets; do
  case "$t" in
    aarch64-apple-darwin) platform="macos 14.0 14.0" ;;
    aarch64-apple-ios) platform="ios 17.0 17.0" ;;
    aarch64-apple-ios-sim) platform="ios-simulator 17.0 17.0" ;;
  esac
  out="$GEN/$t" && mkdir -p "$out"
  # shellcheck disable=SC2086
  xcrun ld -r -arch arm64 -platform_version $platform -all_load "target/$t/$PROFILE/libstt_ffi.a" \
    -exported_symbols_list "$GEN/exports.txt" -o "$out/stt_ffi.o"
  xcrun libtool -static -o "$out/libstt_ffi.a" "$out/stt_ffi.o"
  args="$args -library $out/libstt_ffi.a -headers $GEN/include"
done
rm -rf "$KIT/SttCoreFFI.xcframework"
# shellcheck disable=SC2086
xcodebuild -create-xcframework $args -output "$KIT/SttCoreFFI.xcframework" >/dev/null
mkdir -p "$KIT/Sources/SttCoreBindings"
cp "$GEN/stt_core.swift" "$KIT/Sources/SttCoreBindings/stt_core.swift"
echo "SttCoreFFI.xcframework built for: $targets"
