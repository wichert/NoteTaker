#!/bin/bash
# A Swift package's tests on an iOS simulator (ADR 0011).
#
#   scripts/ios-test.sh PACKAGE_PATH SCHEME
#
# SCHEME must have the tests: a package with one library has them in the library's scheme
# (SttKit), one with more only in PACKAGE-Package (NoteTakerUI-Package, with RecordingActivity).
# The simulator is scripts/ios-simulator.sh's (IOS_SIMULATOR, or the newest iPhone). A test that
# hangs is stopped by xcodebuild's own time allowance instead of running until CI's job limit.
set -euo pipefail
package=$1
scheme=$2

simulator=$("$(dirname "$0")/ios-simulator.sh")

cd "$package"
xcodebuild test -scheme "$scheme" -destination "platform=iOS Simulator,id=$simulator" \
    -derivedDataPath "$(git rev-parse --show-toplevel)/build/DerivedData-ios" \
    -test-timeouts-enabled YES -default-test-execution-time-allowance 300 \
    -maximum-test-execution-time-allowance 1200
