#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154 # BATS_* are bats's
# -----------------------------------------------------------------------------
# report.bats — report.sh: its --help needs no jq.
# -----------------------------------------------------------------------------

bats_require_minimum_version 1.5.0

load lib/stubs

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
}

@test "--help prints the usage on stdout, exits 0 and calls no tool" {
  help_without_tools "${ROOT}/infra/security/local/report.sh"
}
