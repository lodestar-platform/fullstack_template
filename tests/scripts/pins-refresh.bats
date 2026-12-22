#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154 # BATS_* are bats's
# -----------------------------------------------------------------------------
# pins-refresh.bats — pins-refresh.sh: its --help needs no python3.
# -----------------------------------------------------------------------------

bats_require_minimum_version 1.5.0

load lib/stubs

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
}

@test "--help prints the usage on stdout, exits 0 and calls no tool" {
  help_without_tools "${ROOT}/scripts/pins-refresh.sh"
}
