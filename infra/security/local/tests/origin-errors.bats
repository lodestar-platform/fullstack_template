#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# origin-errors.bats -- characterization tests (T1c, "tests" tag) for how
# infra/security/local/lib/origin.sh reports a Grype file it cannot read (infra B11).
# origin.bats pins the classifier; this file pins the error edge, which today is silent
# (no message, only an exit code). Read-only views over JSON: no scanner, no docker, no network.
# -----------------------------------------------------------------------------

# shellcheck disable=SC2016 # stub bodies and fixtures are single-quoted on purpose
bats_require_minimum_version 1.5.0

setup() {
  ORIGIN="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)/lib/origin.sh"
  cd "${BATS_TEST_TMPDIR}" || return 1
}

@test "a valid Grype file gives one row per match" {
  printf '%s\n' '{"matches":[{"artifact":{"name":"flask","version":"3.0","purl":"pkg:pypi/flask@3.0","locations":[{"path":"/usr/lib/python3/site-packages/flask.py"}]},"vulnerability":{"id":"CVE-2025-0001","severity":"high"}}]}' >ok.json
  run bash "${ORIGIN}" rows ok.json
  [ "${status}" -eq 0 ]
  [ "${output}" = $'app-dep\t4\tCVE-2025-0001\tflask@3.0\tHIGH\t' ]
}

@test "a malformed Grype file is an error naming the file (exit 5), not an empty result" {
  printf '{"matches": [' >bad.json
  run bash "${ORIGIN}" rows bad.json
  [ "${status}" -eq 5 ]
  [[ "${output}" == *"::error::could not parse Grype JSON"*"bad.json"* ]]
}

@test "a missing Grype file is an error naming the file (jq exit 2)" {
  run bash "${ORIGIN}" rows nope.json
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"::error::could not parse Grype JSON"*"nope.json"* ]]
}

@test "the summary of a malformed file is an error naming the file (exit 5)" {
  printf 'not json' >bad.json
  run bash "${ORIGIN}" summary bad.json
  [ "${status}" -eq 5 ]
  [[ "${output}" == *"::error::could not parse Grype JSON"*"bad.json"* ]]
}

@test "an unknown subcommand exits 2 with the usage" {
  run bash "${ORIGIN}" bogus
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"usage: origin.sh"* ]]
}
