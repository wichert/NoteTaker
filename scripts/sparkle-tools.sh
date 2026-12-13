#!/bin/sh
# Prints the folder with Sparkle's tools (generate_keys, generate_appcast, sign_update), which
# come with the Sparkle package that Xcode resolves for the app.
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
for d in "$ROOT/build/DerivedData" "$ROOT/build/DerivedData-release"; do
  bin="$d/SourcePackages/artifacts/sparkle/Sparkle/bin"
  [ -x "$bin/generate_appcast" ] && { echo "$bin"; exit 0; }
done
xcodebuild -resolvePackageDependencies -project "$ROOT/apps/apple/NoteTaker.xcodeproj" \
  -scheme NoteTaker-macOS -derivedDataPath "$ROOT/build/DerivedData" >/dev/null
echo "$ROOT/build/DerivedData/SourcePackages/artifacts/sparkle/Sparkle/bin"
