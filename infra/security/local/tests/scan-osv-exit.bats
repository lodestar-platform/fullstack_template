#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# scan-osv-exit.bats -- characterization tests (T1c, "tests" tag) for the verdict path
# of infra/security/local/scan-osv.sh when osv-scanner exits with something other
# than 0 (findings are 1; scan-osv.bats pins 0, 1 and the SKIPPED path). Here the
# scanner crashes or is misused: any exit outside {0, 1} is a tool error, exit 1. A stub osv-scanner writes the reports and exits as told.
# -----------------------------------------------------------------------------

# shellcheck disable=SC2016 # stub bodies and fixtures are single-quoted on purpose
bats_require_minimum_version 1.5.0

load ../../../../tests/scripts/lib/stubs

setup() {
  SCRIPT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)/scan-osv.sh"
  stubs_init
  export LIB_TS=0 NO_COLOR=1
  export TOOLS_DEST="${BATS_TEST_TMPDIR}/dest"
  OUT="${BATS_TEST_TMPDIR}/out"
  REPO_ROOT="${BATS_TEST_TMPDIR}/repo"
  mkdir -p "${REPO_ROOT}"
  # The sarif pass exits $OSV_SARIF_RC, the json pass $OSV_JSON_RC; each writes its report first
  # unless OSV_NO_REPORT is set.
  stub osv-scanner '
fmt=""; out=""
while [[ $# -gt 0 ]]; do
  case "$1" in -f) fmt="$2" ;; --output-file) out="$2" ;; --help) exit 0 ;; esac
  shift
done
case "$fmt" in
  sarif) [[ -n "${OSV_NO_REPORT:-}" ]] || printf "%s" "{\"version\":\"2.1.0\",\"runs\":[{\"results\":[]}]}" > "$out"; exit "${OSV_SARIF_RC:-0}" ;;
  json)  [[ -n "${OSV_NO_REPORT:-}" ]] || printf "%s" "{\"results\":[]}" > "$out"; exit "${OSV_JSON_RC:-0}" ;;
esac'
  export OSV_BIN="${STUB_BIN}/osv-scanner"
}

@test "exit 1 from the scanner is a finding: advisory, exit 0, reports written" {
  OSV_SARIF_RC=1 run bash "${SCRIPT}" "${OUT}" "${REPO_ROOT}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"osv-scan reported findings (exit 1) — advisory, not blocking"* ]]
  [ -s "${OUT}/osv/report.json" ]
}

@test "exit 127 (a crash or a bad flag) is a tool error: ::error:: naming osv-scanner, exit 1" {
  OSV_SARIF_RC=127 run bash "${SCRIPT}" "${OUT}" "${REPO_ROOT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"::error::osv-scanner failed with a tool error (exit 127)"* ]]
  [[ "${output}" != *"advisory, not blocking"* ]]
}

@test "exit 128 is a tool error too: exit 1" {
  OSV_SARIF_RC=128 run bash "${SCRIPT}" "${OUT}" "${REPO_ROOT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"::error::osv-scanner failed with a tool error (exit 128)"* ]]
}

@test "a scanner that crashes before writing anything exits 1, with no scan report" {
  OSV_SARIF_RC=127 OSV_JSON_RC=127 OSV_NO_REPORT=1 run bash "${SCRIPT}" "${OUT}" "${REPO_ROOT}"
  [ "${status}" -eq 1 ]
  [ ! -e "${OUT}/osv/report.json" ]
  # the empty merged SARIF is still there, so the upload step has a file
  [ "$(jq -r '.runs | length' "${OUT}/osv/osv.sarif")" -eq 0 ]
}

@test "a crash in the json pass is a tool error, not clean: exit 1" {
  OSV_JSON_RC=127 run bash "${SCRIPT}" "${OUT}" "${REPO_ROOT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"::error::osv-scanner failed with a tool error (exit 127)"* ]]
  [[ "${output}" != *"osv-scan clean"* ]]
}

@test "exit 1 in the json pass alone is still a finding: exit 0" {
  OSV_JSON_RC=1 run bash "${SCRIPT}" "${OUT}" "${REPO_ROOT}"
  [ "${status}" -eq 0 ]
}
