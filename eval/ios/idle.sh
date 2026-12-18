#!/bin/sh
# Stops (exit 1) when the app on the connected iPhone or iPad is busy with a recording or an import
# in its own library: installing or launching it would end it (lib.sh, check_idle). `make
# ios-device` and `make ios-device-run` ask this first. FORCE=1 goes on anyway.
#
#   eval/ios/idle.sh
set -eu
. "$(dirname "$0")/lib.sh"
TARGET=device
pick_target
check_idle
