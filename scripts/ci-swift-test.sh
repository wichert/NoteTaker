#!/bin/bash
# `swift test` for one package, for CI.
#
#   scripts/ci-swift-test.sh PACKAGE_PATH [LIMIT_SECONDS]
#
# - The tests run through a pseudo-terminal, so their output streams into the log as it is
#   printed. Into a pipe it is buffered until the test process exits, and a test that hangs
#   leaves no trace.
# - A run still going after LIMIT_SECONDS (default 1200) is stopped and fails, after printing
#   the stacks of the test processes. Without this a hang runs until the job's time is up.
set -uo pipefail
package=$1
limit=${2:-1200}

swift build --build-tests --package-path "$package" || exit $?

script -q /dev/null swift test --skip-build --package-path "$package" < /dev/null &
tests=$!

# Every process started by `pid`, at any depth.
descendants() {
    local child
    for child in $(pgrep -P "$1"); do
        echo "$child"
        descendants "$child"
    done
}

(
    sleep "$limit"
    echo "::error::$package: the tests are still running after $limit s; stopping them"
    started=$(descendants "$tests")
    for pid in $started; do
        command=$(ps -o command= -p "$pid") || continue
        case "$command" in
        *swiftpm-testing-helper* | *xctest* | *PackageTests*)
            echo "=== stacks of $pid: $command"
            sample "$pid" 3 2>&1 | sed -n '/^Call graph:/,/^Total number in stack/p' | head -1500
            ;;
        esac
    done
    kill $started "$tests" 2>/dev/null
) &
watchdog=$!

wait "$tests"
status=$?
kill $(descendants "$watchdog") "$watchdog" 2>/dev/null
exit "$status"
