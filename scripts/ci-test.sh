#!/bin/bash
# All Swift tests of one platform in one build, for CI: SttKit's, NoteTakerUI's and the app's.
# (make test-apple, test-apple-ios, app-test and ios-test run them apart, each with its own build.)
#
#   scripts/ci-test.sh mac|ios
#
# The Rust core must be built (scripts/build-apple-core.sh). COMPILATION_CACHE=FOLDER takes compiled
# files from Xcode's compilation cache in FOLDER. On iOS the simulator is scripts/ios-simulator.sh's.
# A test that hangs is stopped by xcodebuild's time allowance; the results, with the stacks of a
# stopped test, are in build/TestResults-<platform>.xcresult. The allowance is far more than a suite
# takes: all its tests start at once, so waiting for the others counts too.
set -euo pipefail
cd "$(dirname "$0")/.."

settings=()
case "${1:-}" in
mac)
    scheme=NoteTaker-macOS-CI
    build_for="platform=macOS"
    derived=build/DerivedData
    ;;
ios)
    scheme=NoteTaker-iOS-CI
    # Any simulator, so the build doesn't wait for one to start. The core is arm64 only.
    build_for="generic/platform=iOS Simulator"
    settings+=(ARCHS=arm64)
    derived=build/DerivedData-iosapp
    ;;
*)
    echo "usage: scripts/ci-test.sh mac|ios" >&2
    exit 1
    ;;
esac
if [ -n "${COMPILATION_CACHE:-}" ]; then
    settings+=(COMPILATION_CACHE_ENABLE_CACHING=YES "COMPILATION_CACHE_CAS_PATH=$COMPILATION_CACHE")
fi
results="build/TestResults-$1.xcresult"
rm -rf "$results"

step() { printf '\n== %s (%s)\n' "$*" "$(date +%H:%M:%S)"; }

step "Build"
xcodebuild build-for-testing -project apps/apple/NoteTaker.xcodeproj -scheme "$scheme" \
    -destination "$build_for" -derivedDataPath "$derived" -quiet ${settings[@]+"${settings[@]}"}

if [ "$1" = ios ]; then
    # A cold simulator takes minutes to start on CI. Left to xcodebuild, that sometimes takes longer
    # than it waits ("The test runner hung before establishing connection"). Not earlier, next to
    # the build: the two together are far slower there than one after the other.
    step "Simulator"
    simulator=$(./scripts/ios-simulator.sh)
    xcrun simctl bootstatus "$simulator" -b
    test_on="platform=iOS Simulator,id=$simulator"
else
    test_on=$build_for
fi

step "Tests"
xcodebuild test-without-building -project apps/apple/NoteTaker.xcodeproj -scheme "$scheme" \
    -destination "$test_on" -derivedDataPath "$derived" -resultBundlePath "$results" \
    -test-timeouts-enabled YES -default-test-execution-time-allowance 600 \
    -maximum-test-execution-time-allowance 1200
step "Done"
