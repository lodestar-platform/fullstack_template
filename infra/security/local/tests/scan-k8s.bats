#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# scan-k8s.bats — unit tests for the Kubernetes workload/posture scan
# (infra/security/local/scan-k8s.sh), the single source shared by the CI
# `kubescape` leg of `advisory` and `devsec.sh k8s`. A stub kubescape goes on PATH (via the
# KUBESCAPE_BIN seam): it records its argv, writes the SARIF + JSON records to
# `<--output base>.sarif` / `.json`, and exits ${KUBESCAPE_EXIT:-0}. Like the real Kubescape
# (v4.0.20, measured), a finding is exit 0 with results in the SARIF, and an error is exit 1 with
# 0-byte report files. A stub
# tools-install.sh drives the "tool absent AND its checksum install fails" case.
# So the scan logic — the offline `scan framework nsa,mitre` invocation, the
# SARIF merge, the exceptions file, and the verdict read from the results (not the exit code) — is tested without
# the Kubescape binary. Each case runs in its own shell, so no state bleeds.
# -----------------------------------------------------------------------------
# shellcheck disable=SC2030,SC2031  # each test is its own subshell; the helpers read what `run` set

setup() {
  SCRIPT="$(dirname "${BATS_TEST_DIRNAME}")/scan-k8s.sh"
  # Isolation: the scanner puts TOOLS_DEST on PATH; never the ambient repo .tools/bin.
  export TOOLS_DEST="${BATS_TEST_TMPDIR}/dest"
  # Preserve the real PATH (it carries yq, which the script's cfg() reads the pin
  # from) and just prepend the stub dir, so the stubs resolve first but yq/jq
  # are still found.
  BASE_PATH="${PATH}"
}

# _stub_kubescape EXIT — a stub kubescape: append its argv to $KUBESCAPE_ARGV,
# write a minimal SARIF/JSON to "<--output base>.sarif"/".json", and exit $1.
# Exit 0 is a scan that ran (a finding is results in the SARIF, see KUBESCAPE_SARIF_FIXTURE); an exit
# other than 0 is an error: 0-byte files, as the real tool leaves them. KUBESCAPE_BREAK=<sarif|json>-<missing|empty|invalid>
# damages one report after an exit 0. KUBESCAPE_JSON_FIXTURE replaces the JSON report; KUBESCAPE_COVERAGE (JSON)
# is its scanCoverage.
_stub_kubescape() {
  local bindir="${BATS_TEST_TMPDIR}/bin"
  mkdir -p "${bindir}"
  cat >"${bindir}/kubescape" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$KUBESCAPE_ARGV"
base=""; prev=""
for a in "$@"; do
  if [ "$prev" = "--output" ]; then base="$a"; fi
  prev="$a"
done
if [ "${KUBESCAPE_EXIT:-0}" != "0" ]; then
  [ -n "$base" ] && : > "${base}.sarif" && : > "${base}.json"
  echo "stub kubescape: error" >&2
elif [ -n "$base" ]; then
  if [ -n "${KUBESCAPE_SARIF_FIXTURE:-}" ]; then cp "$KUBESCAPE_SARIF_FIXTURE" "${base}.sarif"
  else printf '%s' '{"version":"2.1.0","runs":[{"results":[]}]}' > "${base}.sarif"; fi
  if [ -n "${KUBESCAPE_JSON_FIXTURE:-}" ]; then cp "$KUBESCAPE_JSON_FIXTURE" "${base}.json"
  else
    # The JSON report carries the same findings as the SARIF, in Kubescape's shape: a failed control
    # per result, and an accepted suppression is a control that passed with exceptions.
    jq '{results: [.runs[].results[]? | {resourceID: "r", controls: [{controlID: .ruleId, status:
      (if any(.suppressions[]?; .status == "accepted") then {status: "passed", subStatus: "w/exceptions"} else {status: "failed"} end)}]}]}' \
      "${base}.sarif" > "${base}.json"
  fi
  if [ -n "${KUBESCAPE_COVERAGE:-}" ]; then
    jq --argjson c "$KUBESCAPE_COVERAGE" '.scanCoverage = $c' "${base}.json" > "${base}.json.tmp" && mv "${base}.json.tmp" "${base}.json"
  fi
  case "${KUBESCAPE_BREAK:-}" in
    sarif-missing) rm -f "${base}.sarif" ;;
    sarif-empty) : > "${base}.sarif" ;;
    sarif-invalid) printf '%s' '{not json' > "${base}.sarif" ;;
    json-missing) rm -f "${base}.json" ;;
    json-empty) : > "${base}.json" ;;
    json-invalid) printf '%s' '{not json' > "${base}.json" ;;
  esac
fi
exit "${KUBESCAPE_EXIT:-0}"
EOF
  chmod +x "${bindir}/kubescape"
  export KUBESCAPE_BIN="${bindir}/kubescape"
  export KUBESCAPE_EXIT="${1:-0}" # the error path: _stub_kubescape 1 makes the scan exit 1, with empty reports
  export KUBESCAPE_ARGV="${BATS_TEST_TMPDIR}/kubescape.argv"
  : >"${KUBESCAPE_ARGV}"
  export PATH="${bindir}:${BASE_PATH}"
}

# _stub_install_fail — simulate "kubescape absent AND its checksum install fails":
# point KUBESCAPE_BIN at a path that does not exist (so `command -v` misses even if
# a real kubescape is on the host PATH) and TOOLS_INSTALLER at a stub that exits 1.
# The advisory script must then degrade to an honest SKIPPED verdict — never
# hard-die (trap_err) and never falsely report a clean pass.
_stub_install_fail() {
  local bindir="${BATS_TEST_TMPDIR}/noinstall"
  mkdir -p "${bindir}"
  cat >"${bindir}/tools-install.sh" <<'EOF'
#!/usr/bin/env bash
echo "fake: cannot install kubescape" >&2
exit 1
EOF
  chmod +x "${bindir}/tools-install.sh"
  export KUBESCAPE_BIN="${bindir}/kubescape-absent"
  export TOOLS_INSTALLER="${bindir}/tools-install.sh"
}

# _repo — a fixture repo root with a K8s/Helm surface (a Chart.yaml) so the
# "has K8s" detection passes and the offline workload scan actually runs.
_repo() {
  local root="${BATS_TEST_TMPDIR}/repo"
  mkdir -p "${root}" "${BATS_TEST_TMPDIR}/out"
  printf '%s\n' "apiVersion: v2" >"${root}/Chart.yaml"
  printf '%s\n' "name: myservice" >>"${root}/Chart.yaml"
  printf '%s' "${root}"
}

@test "k8s scans the repo workload offline (NSA + MITRE), writes a merged SARIF + JSON, exits 0" {
  SEC_OUTPUT_DIR="${BATS_TEST_TMPDIR}/out"
  _stub_kubescape 0
  root="$(_repo)"
  run bash "${SCRIPT}" "${SEC_OUTPUT_DIR}" "${root}"
  [ "${status}" -eq 0 ]
  # offline workload scan over the repo root, NSA-CISA + MITRE frameworks.
  grep -qF 'scan framework' "${KUBESCAPE_ARGV}"
  grep -qF 'nsa,mitre' "${KUBESCAPE_ARGV}"
  # both records written; the merged SARIF is a 2.1.0 SARIF doc.
  [ -s "${SEC_OUTPUT_DIR}/k8s/report.json" ]
  [ "$(yq -r '.version' "${SEC_OUTPUT_DIR}/k8s/k8s.sarif")" = "2.1.0" ]
  [ "$(yq -r '.status' "${SEC_OUTPUT_DIR}/k8s/report.json")" = "GREEN" ]
  [[ "${output}" == *"k8s-scan clean"* ]]
}

@test "a finding (kubescape exits 0 with results in the SARIF) is RED, counted in the report, and exits 0 with a warning" {
  SEC_OUTPUT_DIR="${BATS_TEST_TMPDIR}/out"
  _stub_kubescape 0
  root="$(_repo)"
  _two_results
  KUBESCAPE_SARIF_FIXTURE="${BATS_TEST_TMPDIR}/two.sarif" run bash "${SCRIPT}" "${SEC_OUTPUT_DIR}" "${root}"
  [ "${status}" -eq 0 ] # advisory: a finding never blocks
  [ "$(yq -r '.status' "${SEC_OUTPUT_DIR}/k8s/report.json")" = "RED" ]
  [ "$(jq -r '.results' "${SEC_OUTPUT_DIR}/k8s/report.json")" = "2" ]
  [ "$(jq -r '.exit_code' "${SEC_OUTPUT_DIR}/k8s/report.json")" = "0" ]
  [ "$(jq '[.runs[].results[]] | length' "${SEC_OUTPUT_DIR}/k8s/k8s.sarif")" -eq 2 ]
  [[ "${output}" == *"2 result(s)"* ]]
  [[ "${output}" != *"k8s-scan clean"* ]]
}

# _two_results — a SARIF fixture with two plain results.
_two_results() {
  cat >"${BATS_TEST_TMPDIR}/two.sarif" <<'EOF'
{"version":"2.1.0","runs":[{"tool":{"driver":{"name":"kubescape"}},
 "results":[{"ruleId":"C-0271","message":{"text":"a"}},{"ruleId":"C-0271","message":{"text":"b"}}]}]}
EOF
}

# _assert_error — the ERROR contract: exit 1, status ERROR in the report, an empty merged SARIF, a line with the cross.
_assert_error() {
  [ "${status}" -eq 1 ]
  [ "$(jq -r '.status' "${SEC_OUTPUT_DIR}/k8s/report.json")" = "ERROR" ]
  jq -e '.version == "2.1.0" and .runs == []' "${SEC_OUTPUT_DIR}/k8s/k8s.sarif"
  [[ "${output}" == *"❌"* ]]
  [[ "${output}" != *"k8s-scan clean"* ]]
}

@test "a Kubescape exit other than 0 is ERROR (exit 1): empty SARIF, the exit code in the report, a hint for .kubescapeignore" {
  SEC_OUTPUT_DIR="${BATS_TEST_TMPDIR}/out"
  _stub_kubescape 1
  root="$(_repo)"
  run bash "${SCRIPT}" "${SEC_OUTPUT_DIR}" "${root}"
  _assert_error
  [ "$(jq -r '.exit_code' "${SEC_OUTPUT_DIR}/k8s/report.json")" = "1" ]
  [[ "${output}" == *".kubescapeignore"* ]]
  [[ "${output}" == *"above"* ]]
}

@test "exit 0 but a report that is missing, empty or not valid is ERROR (exit 1)" {
  root="$(_repo)"
  for broken in sarif-missing sarif-empty sarif-invalid json-missing json-empty json-invalid; do
    SEC_OUTPUT_DIR="${BATS_TEST_TMPDIR}/out-${broken}"
    _stub_kubescape 0
    KUBESCAPE_BREAK="${broken}" run bash "${SCRIPT}" "${SEC_OUTPUT_DIR}" "${root}"
    echo "case ${broken}: status ${status}" >&2
    _assert_error
  done
}

@test "exit 0, clean reports and no result is GREEN with results 0" {
  SEC_OUTPUT_DIR="${BATS_TEST_TMPDIR}/out"
  _stub_kubescape 0
  root="$(_repo)"
  run bash "${SCRIPT}" "${SEC_OUTPUT_DIR}" "${root}"
  [ "${status}" -eq 0 ]
  [ "$(jq -r '.status' "${SEC_OUTPUT_DIR}/k8s/report.json")" = "GREEN" ]
  [ "$(jq -r '.results' "${SEC_OUTPUT_DIR}/k8s/report.json")" = "0" ]
}

@test "a result that is only an accepted exception is GREEN" {
  SEC_OUTPUT_DIR="${BATS_TEST_TMPDIR}/out"
  _stub_kubescape 0
  root="$(_repo)"
  cat >"${BATS_TEST_TMPDIR}/only.sarif" <<'EOF'
{"version":"2.1.0","runs":[{"tool":{"driver":{"name":"kubescape"}},
 "results":[{"ruleId":"C-0270","message":{"text":"excepted"},"suppressions":[{"kind":"external","status":"accepted"}]}]}]}
EOF
  KUBESCAPE_SARIF_FIXTURE="${BATS_TEST_TMPDIR}/only.sarif" run bash "${SCRIPT}" "${SEC_OUTPUT_DIR}" "${root}"
  [ "${status}" -eq 0 ]
  [ "$(jq -r '.status' "${SEC_OUTPUT_DIR}/k8s/report.json")" = "GREEN" ]
  [ "$(jq -r '.results' "${SEC_OUTPUT_DIR}/k8s/report.json")" = "0" ]
  [ "$(jq -r '.excepted_results' "${SEC_OUTPUT_DIR}/k8s/report.json")" = "1" ]
  [[ "${output}" == *"k8s-scan clean"* ]]
}

@test "an earlier GREEN report is overwritten by an ERROR run" {
  SEC_OUTPUT_DIR="${BATS_TEST_TMPDIR}/out"
  root="$(_repo)"
  _stub_kubescape 0
  run bash "${SCRIPT}" "${SEC_OUTPUT_DIR}" "${root}"
  [ "$(jq -r '.status' "${SEC_OUTPUT_DIR}/k8s/report.json")" = "GREEN" ]
  _stub_kubescape 1
  run bash "${SCRIPT}" "${SEC_OUTPUT_DIR}" "${root}"
  _assert_error
}

@test "an earlier scan's reports are not taken for this run's: a stub that writes nothing is ERROR" {
  SEC_OUTPUT_DIR="${BATS_TEST_TMPDIR}/out"
  root="$(_repo)"
  _stub_kubescape 0
  run bash "${SCRIPT}" "${SEC_OUTPUT_DIR}" "${root}"
  [ "${status}" -eq 0 ]
  printf '#!/usr/bin/env bash\nexit 0\n' >"${BATS_TEST_TMPDIR}/bin/kubescape"
  run bash "${SCRIPT}" "${SEC_OUTPUT_DIR}" "${root}"
  _assert_error
}

@test "DRY_RUN scans nothing, writes and deletes nothing, exits 0 and says so" {
  SEC_OUTPUT_DIR="${BATS_TEST_TMPDIR}/out"
  root="$(_repo)"
  _stub_kubescape 0
  run bash "${SCRIPT}" "${SEC_OUTPUT_DIR}" "${root}"
  [ "${status}" -eq 0 ]
  before="$(cat "${SEC_OUTPUT_DIR}/k8s/report.json")"
  _stub_kubescape 1
  DRY_RUN=true run bash "${SCRIPT}" "${SEC_OUTPUT_DIR}" "${root}"
  [ "${status}" -eq 0 ]
  [ ! -s "${KUBESCAPE_ARGV}" ]
  [[ "${output}" == *"dry run: nothing scanned"* ]]
  [[ "${output}" == *"scan framework nsa,mitre"* ]]
  [ "$(cat "${SEC_OUTPUT_DIR}/k8s/report.json")" = "${before}" ]
  [ -s "${SEC_OUTPUT_DIR}/k8s/kubescape.sarif" ]
  rm -rf "${BATS_TEST_TMPDIR}/fresh"
  DRY_RUN=true run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/fresh" "${root}"
  [ "${status}" -eq 0 ]
  [ ! -e "${BATS_TEST_TMPDIR}/fresh/k8s/report.json" ]
  [ ! -e "${BATS_TEST_TMPDIR}/fresh/k8s/k8s.sarif" ]
}

@test "tool unavailable (checksum install fails) degrades to an honest SKIPPED verdict — exits 0, no hard-die, no false clean" {
  SEC_OUTPUT_DIR="${BATS_TEST_TMPDIR}/out"
  _stub_install_fail
  root="$(_repo)"
  run bash "${SCRIPT}" "${SEC_OUTPUT_DIR}" "${root}"
  [ "${status}" -eq 0 ] # advisory: never gates
  [ "$(yq -r '.status' "${SEC_OUTPUT_DIR}/k8s/report.json")" = "SKIPPED" ]
  # a skip still writes the empty Merged SARIF, so the code scanning upload has a file in CI
  [ -s "${SEC_OUTPUT_DIR}/k8s/k8s.sarif" ]
  [ "$(yq -r '.version' "${SEC_OUTPUT_DIR}/k8s/k8s.sarif")" = "2.1.0" ]
  [[ "${output}" == *"SKIPPED"* ]] # the coverage gap is visible
  [[ "${output}" != *"ERROR @"* ]] # did not hard-die via trap_err
}

@test "KUBESCAPE_VERBOSE=1 appends -v (per-resource control failures) to the invocation" {
  SEC_OUTPUT_DIR="${BATS_TEST_TMPDIR}/out"
  _stub_kubescape 0
  root="$(_repo)"
  KUBESCAPE_VERBOSE=1 run bash "${SCRIPT}" "${SEC_OUTPUT_DIR}" "${root}"
  [ "${status}" -eq 0 ]
  # verbose is opt-in: with the flag set, Kubescape's -v lands on the argv (a token
  # match, so a "-v" inside a temp path can't false-positive).
  grep -qE '(^| )-v( |$)' "${KUBESCAPE_ARGV}"
}

@test "verbose is off by default: no -v on the invocation unless KUBESCAPE_VERBOSE=1" {
  SEC_OUTPUT_DIR="${BATS_TEST_TMPDIR}/out"
  _stub_kubescape 0
  root="$(_repo)"
  run bash "${SCRIPT}" "${SEC_OUTPUT_DIR}" "${root}"
  [ "${status}" -eq 0 ]
  # opt-in only: a plain run must not carry -v. Plain `grep` + `return 1` (not a bare
  # `!`, SC2314) so the negative guard can't be masked by a later passing assertion.
  if grep -qE '(^| )-v( |$)' "${KUBESCAPE_ARGV}"; then
    echo "-v present with KUBESCAPE_VERBOSE unset: verbose must be opt-in" >&2
    return 1
  fi
}

# ---- the ADR-0012 exceptions file ------------------------------------------

@test "the exceptions file is passed by default: --exceptions <next to the script>" {
  SEC_OUTPUT_DIR="${BATS_TEST_TMPDIR}/out"
  _stub_kubescape 0
  root="$(_repo)"
  run bash "${SCRIPT}" "${SEC_OUTPUT_DIR}" "${root}"
  [ "${status}" -eq 0 ]
  grep -qF -- "--exceptions $(dirname "${SCRIPT}")/kubescape-exceptions.json" "${KUBESCAPE_ARGV}"
  # the banner previews the same invocation as the run
  [[ "${output}" == *"--exceptions $(dirname "${SCRIPT}")/kubescape-exceptions.json"* ]]
}

@test "KUBESCAPE_EXCEPTIONS points the scan at another file" {
  SEC_OUTPUT_DIR="${BATS_TEST_TMPDIR}/out"
  _stub_kubescape 0
  root="$(_repo)"
  printf '[]' >"${BATS_TEST_TMPDIR}/mine.json"
  KUBESCAPE_EXCEPTIONS="${BATS_TEST_TMPDIR}/mine.json" run bash "${SCRIPT}" "${SEC_OUTPUT_DIR}" "${root}"
  [ "${status}" -eq 0 ]
  grep -qF -- "--exceptions ${BATS_TEST_TMPDIR}/mine.json" "${KUBESCAPE_ARGV}"
}

@test "an empty KUBESCAPE_EXCEPTIONS means no exceptions file: no --exceptions flag" {
  SEC_OUTPUT_DIR="${BATS_TEST_TMPDIR}/out"
  _stub_kubescape 0
  root="$(_repo)"
  KUBESCAPE_EXCEPTIONS="" run bash "${SCRIPT}" "${SEC_OUTPUT_DIR}" "${root}"
  [ "${status}" -eq 0 ]
  if grep -qF -- "--exceptions" "${KUBESCAPE_ARGV}"; then
    echo "--exceptions present with an empty KUBESCAPE_EXCEPTIONS" >&2
    return 1
  fi
}

@test "a set exceptions path that is missing is a tool error, not a clean result" {
  SEC_OUTPUT_DIR="${BATS_TEST_TMPDIR}/out"
  _stub_kubescape 0
  root="$(_repo)"
  KUBESCAPE_EXCEPTIONS="${BATS_TEST_TMPDIR}/absent.json" run bash "${SCRIPT}" "${SEC_OUTPUT_DIR}" "${root}"
  _assert_error
  [[ "${output}" == *"absent.json"* ]]
  [ ! -s "${KUBESCAPE_ARGV}" ] # kubescape never ran without them
}

@test "an exceptions file that is not valid JSON, or not a list, is ERROR before the scan" {
  root="$(_repo)"
  printf '%s' '{not json' >"${BATS_TEST_TMPDIR}/bad.json"
  printf '%s' '{"a":1}' >"${BATS_TEST_TMPDIR}/object.json"
  : >"${BATS_TEST_TMPDIR}/empty.json"
  for f in bad object empty; do
    SEC_OUTPUT_DIR="${BATS_TEST_TMPDIR}/out-${f}"
    _stub_kubescape 0
    KUBESCAPE_EXCEPTIONS="${BATS_TEST_TMPDIR}/${f}.json" run bash "${SCRIPT}" "${SEC_OUTPUT_DIR}" "${root}"
    echo "case ${f}: status ${status}" >&2
    _assert_error
    [ ! -s "${KUBESCAPE_ARGV}" ]
  done
}

@test "no manifests is SKIPPED (exit 0), not ERROR" {
  SEC_OUTPUT_DIR="${BATS_TEST_TMPDIR}/out"
  _stub_kubescape 0
  mkdir -p "${BATS_TEST_TMPDIR}/empty-repo"
  run bash "${SCRIPT}" "${SEC_OUTPUT_DIR}" "${BATS_TEST_TMPDIR}/empty-repo"
  [ "${status}" -eq 0 ]
  [ "$(jq -r '.status' "${SEC_OUTPUT_DIR}/k8s/report.json")" = "SKIPPED" ]
}

@test "policy guard: the committed exceptions are C-0270 everywhere, and three controls for the deployer's Role" {
  file="$(dirname "${SCRIPT}")/kubescape-exceptions.json"
  jq -e 'type == "array" and length == 2 and all(.[]; .actions == ["disable"])' "${file}"
  jq -e '.[0].name == "adr-0012-cpu-requests-no-cpu-limits"' "${file}"
  jq -e '.[0].posturePolicies | length == 1 and .[0].controlID == "C-0270"' "${file}"
  jq -e '.[1] | [.posturePolicies[].controlID] == ["C-0007", "C-0015", "C-0037"]' "${file}"
  jq -e '.[1] | [.resources[].attributes] == [{kind: "^Role$", name: "^bootstrap-deployer$"}]' "${file}"
}

@test "results kubescape excepted (accepted suppression) are dropped from the SARIF, counted, and kept in the scan's own report" {
  SEC_OUTPUT_DIR="${BATS_TEST_TMPDIR}/out"
  _stub_kubescape 0
  root="$(_repo)"
  cat >"${BATS_TEST_TMPDIR}/fixture.sarif" <<'EOF'
{"version":"2.1.0","runs":[{"tool":{"driver":{"name":"kubescape","rules":[{"id":"C-0270"},{"id":"C-0271"}]}},
 "results":[
  {"ruleId":"C-0270","message":{"text":"excepted"},"suppressions":[{"kind":"external","status":"accepted"}]},
  {"ruleId":"C-0271","message":{"text":"plain"}},
  {"ruleId":"C-0271","message":{"text":"under review"},"suppressions":[{"kind":"external","status":"underReview"}]}]}]}
EOF
  KUBESCAPE_SARIF_FIXTURE="${BATS_TEST_TMPDIR}/fixture.sarif" run bash "${SCRIPT}" "${SEC_OUTPUT_DIR}" "${root}"
  [ "${status}" -eq 0 ]
  merged="${SEC_OUTPUT_DIR}/k8s/k8s.sarif"
  jq -e '.version == "2.1.0" and (.runs | length) == 1' "${merged}"
  jq -e '[.runs[].results[].message.text] == ["plain", "under review"]' "${merged}"
  jq -e '.runs[0].tool.driver.rules | length == 2' "${merged}" # the rest of the run is intact
  [[ "${output}" == *"1 result(s) excepted by kubescape-exceptions.json"* ]]
  [ "$(jq -r '.excepted_results' "${SEC_OUTPUT_DIR}/k8s/report.json")" = "1" ]
  # the scan's own SARIF, beside the merged one, is left as kubescape wrote it
  [ "$(jq '.runs[0].results | length' "${SEC_OUTPUT_DIR}/k8s/kubescape.sarif")" -eq 3 ]
}

@test "with no excepted result the SARIF is merged as before and nothing is logged or added to the report" {
  SEC_OUTPUT_DIR="${BATS_TEST_TMPDIR}/out"
  _stub_kubescape 0
  root="$(_repo)"
  run bash "${SCRIPT}" "${SEC_OUTPUT_DIR}" "${root}"
  [ "${status}" -eq 0 ]
  [[ "${output}" != *"excepted by"* ]]
  jq -e 'has("excepted_results") | not' "${SEC_OUTPUT_DIR}/k8s/report.json"
}

@test "a missing kubescape is installed into TOOLS_DEST, which defaults to the repo's .tools/bin" {
  SEC_OUTPUT_DIR="${BATS_TEST_TMPDIR}/out"
  root="$(_repo)"
  mkdir -p "${BATS_TEST_TMPDIR}/rec"
  cat >"${BATS_TEST_TMPDIR}/rec/tools-install.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$BATS_TEST_TMPDIR/install.log"
exit 1
EOF
  chmod +x "${BATS_TEST_TMPDIR}/rec/tools-install.sh"
  export KUBESCAPE_BIN="${BATS_TEST_TMPDIR}/rec/kubescape-absent"
  export TOOLS_INSTALLER="${BATS_TEST_TMPDIR}/rec/tools-install.sh"
  # explicit TOOLS_DEST: the recorded destination is exactly it
  TOOLS_DEST="${BATS_TEST_TMPDIR}/dest" run bash "${SCRIPT}" "${SEC_OUTPUT_DIR}" "${root}"
  [ "${status}" -eq 0 ]
  [[ "$(cat "${BATS_TEST_TMPDIR}/install.log")" == "kubescape "*" ${BATS_TEST_TMPDIR}/dest" ]]
  # default: the repo's .tools/bin, computed from the script's own location
  : >"${BATS_TEST_TMPDIR}/install.log"
  run env -u TOOLS_DEST bash "${SCRIPT}" "${SEC_OUTPUT_DIR}" "${root}"
  [ "${status}" -eq 0 ]
  [[ "$(cat "${BATS_TEST_TMPDIR}/install.log")" == "kubescape "*" $(cd "${BATS_TEST_DIRNAME}/../../../.." && pwd)/.tools/bin" ]]
}

# ---- what the scan left out, and what the JSON report knows --------------------

# _cov JSON — run the scan with the stand-in's scanCoverage set; RED/INCOMPLETE tests share it.
_cov() {
  SEC_OUTPUT_DIR="${BATS_TEST_TMPDIR}/out"
  _stub_kubescape 0
  root="$(_repo)"
  KUBESCAPE_COVERAGE="$1" run bash "${SCRIPT}" "${SEC_OUTPUT_DIR}" "${root}" "${@:2}"
}

_skipped_cov() {
  printf '%s' '{"skippedManifests":[{"path":"'"${BATS_TEST_TMPDIR}"'/repo/k8s/pod.yaml","reason":"parse error: document 1: yaml: line 3: bad"}],"coverageScore":95,"evaluatedControls":30,"totalControls":30,"degraded":true}'
}

@test "a skipped manifest without a finding is INCOMPLETE, exit 0, an empty SARIF, the file named in a warning" {
  _cov "$(_skipped_cov)"
  [ "${status}" -eq 0 ]
  [ "$(jq -r '.status' "${SEC_OUTPUT_DIR}/k8s/report.json")" = "INCOMPLETE" ]
  [ "$(jq -r '.unscanned_count' "${SEC_OUTPUT_DIR}/k8s/report.json")" = "1" ]
  [ "$(jq -r '.unscanned[0].path' "${SEC_OUTPUT_DIR}/k8s/report.json")" = "k8s/pod.yaml" ]
  jq -e '.unscanned[0].reason | startswith("parse error")' "${SEC_OUTPUT_DIR}/k8s/report.json"
  jq -e '.runs == []' "${SEC_OUTPUT_DIR}/k8s/k8s.sarif"
  [[ "${output}" == *"k8s/pod.yaml"* ]]
  [[ "${output}" == *".kubescapeignore"* ]]
  [[ "${output}" != *"k8s-scan clean"* ]]
}

@test "a skipped manifest with a finding is RED with the same warning" {
  SEC_OUTPUT_DIR="${BATS_TEST_TMPDIR}/out"
  _stub_kubescape 0
  root="$(_repo)"
  _two_results
  KUBESCAPE_SARIF_FIXTURE="${BATS_TEST_TMPDIR}/two.sarif" KUBESCAPE_COVERAGE="$(_skipped_cov)" run bash "${SCRIPT}" "${SEC_OUTPUT_DIR}" "${root}"
  [ "${status}" -eq 0 ]
  [ "$(jq -r '.status' "${SEC_OUTPUT_DIR}/k8s/report.json")" = "RED" ]
  [ "$(jq -r '.unscanned_count' "${SEC_OUTPUT_DIR}/k8s/report.json")" = "1" ]
  [[ "${output}" == *"k8s/pod.yaml"* ]]
}

@test "fewer controls evaluated than exist, or degraded true, is INCOMPLETE" {
  _cov '{"skippedManifests":[],"evaluatedControls":20,"totalControls":30}'
  [ "$(jq -r '.status' "${SEC_OUTPUT_DIR}/k8s/report.json")" = "INCOMPLETE" ]
  _cov '{"skippedManifests":[],"evaluatedControls":30,"totalControls":30,"degraded":true}'
  [ "$(jq -r '.status' "${SEC_OUTPUT_DIR}/k8s/report.json")" = "INCOMPLETE" ]
  _cov '{"skippedManifests":[],"evaluatedControls":30,"totalControls":30,"degraded":false}'
  [ "$(jq -r '.status' "${SEC_OUTPUT_DIR}/k8s/report.json")" = "GREEN" ]
}

@test "policyDegradations (the exceptions did not load) is ERROR" {
  _cov '{"skippedManifests":[],"policyDegradations":[{"component":"exceptions","reason":"[]armotypes.PostureExceptionPolicy: bad"}],"degraded":true,"coverageScore":95,"evaluatedControls":30,"totalControls":30}'
  _assert_error
  [[ "${output}" == *"exceptions"* ]]
}

@test "a policyDegradation of controlInputs is INCOMPLETE when nothing was found, and the warning names the component" {
  _cov '{"skippedManifests":[],"policyDegradations":[{"component":"controlInputs","reason":"error opening none.json file"}],"degraded":true,"coverageScore":95,"evaluatedControls":30,"totalControls":30}'
  [ "${status}" -eq 0 ]
  r="${SEC_OUTPUT_DIR}/k8s/report.json"
  [ "$(jq -r '.status' "${r}")" = "INCOMPLETE" ]
  [ "$(jq -r '.degradations[0].component' "${r}")" = "controlInputs" ]
  jq -e '.runs == []' "${SEC_OUTPUT_DIR}/k8s/k8s.sarif"
  [[ "${output}" == *"controlInputs"* ]]
  [[ "${output}" != *"exceptions file"* ]]
  _cov '{"skippedManifests":[],"policyDegradations":[{"component":"somethingElse","reason":"x"}],"degraded":true,"evaluatedControls":30,"totalControls":30}'
  [ "$(jq -r '.status' "${SEC_OUTPUT_DIR}/k8s/report.json")" = "INCOMPLETE" ]
  [[ "${output}" == *"somethingElse"* ]]
}

@test "a policyDegradation entry of an unknown shape is ERROR" {
  _cov '{"skippedManifests":[],"policyDegradations":["a plain string"],"degraded":true,"evaluatedControls":30,"totalControls":30}'
  _assert_error
  _cov '{"skippedManifests":[],"policyDegradations":[{"reason":"no component"}],"degraded":true,"evaluatedControls":30,"totalControls":30}'
  _assert_error
  _cov '{"skippedManifests":[],"policyDegradations":[7],"degraded":true,"evaluatedControls":30,"totalControls":30}'
  _assert_error
}

@test "a scanCoverage that is not an object is ERROR" {
  _cov '"yes"'
  _assert_error
}

@test "an exceptions entry that is not an object is ERROR before the scan" {
  SEC_OUTPUT_DIR="${BATS_TEST_TMPDIR}/out"
  _stub_kubescape 0
  root="$(_repo)"
  printf '[1]' >"${BATS_TEST_TMPDIR}/one.json"
  KUBESCAPE_EXCEPTIONS="${BATS_TEST_TMPDIR}/one.json" run bash "${SCRIPT}" "${SEC_OUTPUT_DIR}" "${root}"
  _assert_error
  [ ! -s "${KUBESCAPE_ARGV}" ]
}

@test "the findings are counted in the JSON; the ones the SARIF lacks are named" {
  SEC_OUTPUT_DIR="${BATS_TEST_TMPDIR}/out"
  _stub_kubescape 0
  root="$(_repo)"
  _two_results
  cat >"${BATS_TEST_TMPDIR}/three.json" <<'EOF'
{"results":[{"resourceID":"a","controls":[{"controlID":"C-0271","status":{"status":"failed"}},{"controlID":"C-0271","status":{"status":"failed"}}]},
 {"resourceID":"b","controls":[{"controlID":"C-0035","status":{"status":"failed"}},{"controlID":"C-0270","status":{"status":"passed","subStatus":"w/exceptions"}}]}]}
EOF
  KUBESCAPE_SARIF_FIXTURE="${BATS_TEST_TMPDIR}/two.sarif" KUBESCAPE_JSON_FIXTURE="${BATS_TEST_TMPDIR}/three.json" run bash "${SCRIPT}" "${SEC_OUTPUT_DIR}" "${root}"
  [ "${status}" -eq 0 ]
  r="${SEC_OUTPUT_DIR}/k8s/report.json"
  [ "$(jq -r '.status' "${r}")" = "RED" ]
  [ "$(jq -r '.results' "${r}")" = "3" ]
  [ "$(jq -r '.excepted_results' "${r}")" = "1" ]
  [ "$(jq -r '.not_in_sarif' "${r}")" = "1" ]
  [ "$(jq -c '.not_in_sarif_controls' "${r}")" = '["C-0035"]' ]
  [[ "${output}" == *"C-0035"* ]]
}

@test "findings in the JSON with an empty SARIF are RED" {
  SEC_OUTPUT_DIR="${BATS_TEST_TMPDIR}/out"
  _stub_kubescape 0
  root="$(_repo)"
  printf '%s' '{"results":[{"resourceID":"a","controls":[{"controlID":"C-0035","status":{"status":"failed"}}]}]}' >"${BATS_TEST_TMPDIR}/one.json"
  KUBESCAPE_JSON_FIXTURE="${BATS_TEST_TMPDIR}/one.json" run bash "${SCRIPT}" "${SEC_OUTPUT_DIR}" "${root}"
  [ "${status}" -eq 0 ]
  [ "$(jq -r '.status' "${SEC_OUTPUT_DIR}/k8s/report.json")" = "RED" ]
  [ "$(jq -r '.results' "${SEC_OUTPUT_DIR}/k8s/report.json")" = "1" ]
}

@test "a SARIF with more results than the JSON has findings is ERROR: the reports do not belong together" {
  SEC_OUTPUT_DIR="${BATS_TEST_TMPDIR}/out"
  _stub_kubescape 0
  root="$(_repo)"
  _two_results
  printf '%s' '{"results":[]}' >"${BATS_TEST_TMPDIR}/none.json"
  KUBESCAPE_SARIF_FIXTURE="${BATS_TEST_TMPDIR}/two.sarif" KUBESCAPE_JSON_FIXTURE="${BATS_TEST_TMPDIR}/none.json" run bash "${SCRIPT}" "${SEC_OUTPUT_DIR}" "${root}"
  _assert_error
}

@test "a SARIF without a run, a run without a results list, or a JSON without a results list is ERROR" {
  root="$(_repo)"
  printf '%s' '{"version":"2.1.0","runs":[]}' >"${BATS_TEST_TMPDIR}/norun.sarif"
  printf '%s' '{"version":"2.1.0","runs":[{"tool":{}}]}' >"${BATS_TEST_TMPDIR}/noresults.sarif"
  printf '%s' '{"version":"2.1.0","runs":"x"}' >"${BATS_TEST_TMPDIR}/strings.sarif"
  for f in norun noresults strings; do
    SEC_OUTPUT_DIR="${BATS_TEST_TMPDIR}/out-${f}"
    _stub_kubescape 0
    KUBESCAPE_SARIF_FIXTURE="${BATS_TEST_TMPDIR}/${f}.sarif" run bash "${SCRIPT}" "${SEC_OUTPUT_DIR}" "${root}"
    echo "case ${f}: status ${status}" >&2
    _assert_error
  done
  SEC_OUTPUT_DIR="${BATS_TEST_TMPDIR}/out-json"
  _stub_kubescape 0
  printf '%s' '{"risk_score":0}' >"${BATS_TEST_TMPDIR}/nolist.json"
  KUBESCAPE_JSON_FIXTURE="${BATS_TEST_TMPDIR}/nolist.json" run bash "${SCRIPT}" "${SEC_OUTPUT_DIR}" "${root}"
  _assert_error
}

@test "a run that stops early leaves no earlier result: the report says ERROR, the raw reports are gone" {
  SEC_OUTPUT_DIR="${BATS_TEST_TMPDIR}/out"
  _stub_kubescape 0
  root="$(_repo)"
  run bash "${SCRIPT}" "${SEC_OUTPUT_DIR}" "${root}"
  [ "$(jq -r '.status' "${SEC_OUTPUT_DIR}/k8s/report.json")" = "GREEN" ]
  [ -s "${SEC_OUTPUT_DIR}/k8s/kubescape.sarif" ]
  CONFIG_FILE="${BATS_TEST_TMPDIR}/absent-config.yaml" run bash "${SCRIPT}" "${SEC_OUTPUT_DIR}" "${root}"
  [ "${status}" -ne 0 ]
  [ "$(jq -r '.status' "${SEC_OUTPUT_DIR}/k8s/report.json")" = "ERROR" ]
  [ "$(jq -r '.reason' "${SEC_OUTPUT_DIR}/k8s/report.json")" = "the run did not finish" ]
  [ ! -e "${SEC_OUTPUT_DIR}/k8s/kubescape.sarif" ]
  [ ! -e "${SEC_OUTPUT_DIR}/k8s/kubescape.json" ]
  jq -e '.runs == []' "${SEC_OUTPUT_DIR}/k8s/k8s.sarif"
}

@test "the repository's .kubescapeignore lists only paths that exist" {
  root="$(cd "${BATS_TEST_DIRNAME}/../../../.." && pwd)"
  [ -s "${root}/.kubescapeignore" ]
  n=0
  while IFS= read -r line; do
    case "${line}" in '' | '#'*) continue ;; esac
    n=$((n + 1))
    case "${line}" in *'*'* | *'?'* | *'['* | '!'*) continue ;; esac # a pattern, not a path
    [ -e "${root}/${line}" ] || {
      echo "missing: ${line}" >&2; return 1
    }
  done <"${root}/.kubescapeignore"
  [ "${n}" -ge 1 ]
}

@test "a .kubescapeignore at the scanned root is logged with its pattern count and put in the report" {
  SEC_OUTPUT_DIR="${BATS_TEST_TMPDIR}/out"
  _stub_kubescape 0
  root="$(_repo)"
  printf '# why\ncharts/\n\n# another\nfoo.yaml\n' >"${root}/.kubescapeignore"
  run bash "${SCRIPT}" "${SEC_OUTPUT_DIR}" "${root}"
  [ "${status}" -eq 0 ]
  [ "$(jq -r '.ignore_patterns' "${SEC_OUTPUT_DIR}/k8s/report.json")" = "2" ]
  [[ "${output}" == *"2 pattern(s)"* ]]
  rm -f "${root}/.kubescapeignore"
  run bash "${SCRIPT}" "${SEC_OUTPUT_DIR}" "${root}"
  jq -e 'has("ignore_patterns") | not' "${SEC_OUTPUT_DIR}/k8s/report.json"
}

@test "paths and reasons from scanned files lose control characters, :: and ##[ before the log and the report" {
  esc="$(printf '\033')"
  # the JSON carries the escape character as \u001b, as Kubescape would write it
  _cov '{"skippedManifests":[{"path":"'"${BATS_TEST_TMPDIR}"'/repo/::error::x\u001b[31m.yaml","reason":"##[error]bad\u001b[0m::warning::y"}],"evaluatedControls":30,"totalControls":30}'
  [ "${status}" -eq 0 ]
  [ "$(jq -r '.unscanned_count' "${SEC_OUTPUT_DIR}/k8s/report.json")" = "1" ]
  [[ "${output}" == *"error x"*"error]bad"*"warning y"* ]]
  for text in "${output}" "$(cat "${SEC_OUTPUT_DIR}/k8s/report.json")" "$(jq -r '.unscanned[0].reason' "${SEC_OUTPUT_DIR}/k8s/report.json")"; do
    [[ "${text}" != *"::"* ]]
    [[ "${text}" != *"##["* ]]
    [[ "${text}" != *"${esc}"* ]]
  done
}

@test "RED with something not scanned and an empty SARIF writes the SARIF without runs; with a SARIF result it keeps the run" {
  SEC_OUTPUT_DIR="${BATS_TEST_TMPDIR}/out"
  _stub_kubescape 0
  root="$(_repo)"
  printf '%s' '{"results":[{"resourceID":"a","controls":[{"controlID":"C-0035","status":{"status":"failed"}}]}]}' >"${BATS_TEST_TMPDIR}/one.json"
  KUBESCAPE_COVERAGE="$(_skipped_cov)" KUBESCAPE_JSON_FIXTURE="${BATS_TEST_TMPDIR}/one.json" run bash "${SCRIPT}" "${SEC_OUTPUT_DIR}" "${root}"
  [ "${status}" -eq 0 ]
  [ "$(jq -r '.status' "${SEC_OUTPUT_DIR}/k8s/report.json")" = "RED" ]
  jq -e '.runs == []' "${SEC_OUTPUT_DIR}/k8s/k8s.sarif"
  _two_results
  KUBESCAPE_COVERAGE="$(_skipped_cov)" KUBESCAPE_SARIF_FIXTURE="${BATS_TEST_TMPDIR}/two.sarif" run bash "${SCRIPT}" "${SEC_OUTPUT_DIR}" "${root}"
  [ "$(jq -r '.status' "${SEC_OUTPUT_DIR}/k8s/report.json")" = "RED" ]
  jq -e '.runs | length == 1' "${SEC_OUTPUT_DIR}/k8s/k8s.sarif"
  # nothing left out: the empty run stays, as before
  KUBESCAPE_JSON_FIXTURE="${BATS_TEST_TMPDIR}/one.json" run bash "${SCRIPT}" "${SEC_OUTPUT_DIR}" "${root}"
  jq -e '.runs | length == 1' "${SEC_OUTPUT_DIR}/k8s/k8s.sarif"
}

@test "without jq the run stops with the normal message and report.json is valid JSON with ERROR" {
  SEC_OUTPUT_DIR="${BATS_TEST_TMPDIR}/out"
  root="$(_repo)"
  farm="${BATS_TEST_TMPDIR}/farm"
  mkdir -p "${farm}"
  for f in /usr/bin/*; do [ "${f##*/}" = jq ] || ln -sf "${f}" "${farm}/${f##*/}"; done
  ln -sf "$(command -v yq)" "${farm}/yq"
  PATH="${farm}" run /usr/bin/bash "${SCRIPT}" "${SEC_OUTPUT_DIR}" "${root}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"missing required command"*"jq"* ]]
  # parsed with the real jq, from outside the farm
  [ "$(jq -r '.status' "${SEC_OUTPUT_DIR}/k8s/report.json")" = "ERROR" ]
}

@test "the merged SARIF is put in place last: a run that stops while the report is written leaves the empty one" {
  SEC_OUTPUT_DIR="${BATS_TEST_TMPDIR}/out"
  _stub_kubescape 0
  root="$(_repo)"
  real="$(command -v jq)"
  cat >"${BATS_TEST_TMPDIR}/bin/jq" <<EOF
#!/usr/bin/env bash
case "\$*" in *"--argjson unscanned_count"*) exit 1 ;; esac
exec "${real}" "\$@"
EOF
  chmod +x "${BATS_TEST_TMPDIR}/bin/jq"
  _two_results
  KUBESCAPE_SARIF_FIXTURE="${BATS_TEST_TMPDIR}/two.sarif" run bash "${SCRIPT}" "${SEC_OUTPUT_DIR}" "${root}"
  [ "${status}" -ne 0 ]
  jq -e '.runs == []' "${SEC_OUTPUT_DIR}/k8s/k8s.sarif"
  [ "$(jq -r '.status' "${SEC_OUTPUT_DIR}/k8s/report.json")" = "ERROR" ]
  [ "$(jq -r '.reason' "${SEC_OUTPUT_DIR}/k8s/report.json")" = "the run did not finish" ]
}

@test "removing a command sequence cannot build a new one" {
  _cov '{"skippedManifests":[{"path":"'"${BATS_TEST_TMPDIR}"'/repo/####[[add-mask]x","reason":":##[:error"}],"evaluatedControls":30,"totalControls":30}'
  [ "${status}" -eq 0 ]
  for text in "${output}" "$(cat "${SEC_OUTPUT_DIR}/k8s/report.json")"; do
    [[ "${text}" != *"::"* ]]
    [[ "${text}" != *"##["* ]]
  done
  [[ "${output}" == *"add-mask"* ]]
}

@test "a control ID from the SARIF is cleaned too" {
  SEC_OUTPUT_DIR="${BATS_TEST_TMPDIR}/out"
  _stub_kubescape 0
  root="$(_repo)"
  printf '%s' '{"version":"2.1.0","runs":[{"results":[]}]}' >"${BATS_TEST_TMPDIR}/e.sarif"
  printf '%s' '{"results":[{"resourceID":"a","controls":[{"controlID":"::error::x","status":{"status":"failed"}}]}]}' >"${BATS_TEST_TMPDIR}/j.json"
  KUBESCAPE_SARIF_FIXTURE="${BATS_TEST_TMPDIR}/e.sarif" KUBESCAPE_JSON_FIXTURE="${BATS_TEST_TMPDIR}/j.json" run bash "${SCRIPT}" "${SEC_OUTPUT_DIR}" "${root}"
  [ "${status}" -eq 0 ]
  [[ "${output}" != *"::"* ]]
  [[ "$(cat "${SEC_OUTPUT_DIR}/k8s/report.json")" != *"::"* ]]
}

@test "the .kubescapeignore pattern count is logged before the scan, so an error run shows it too" {
  SEC_OUTPUT_DIR="${BATS_TEST_TMPDIR}/out"
  _stub_kubescape 1
  root="$(_repo)"
  printf '*\n' >"${root}/.kubescapeignore"
  run bash "${SCRIPT}" "${SEC_OUTPUT_DIR}" "${root}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"1 pattern(s)"* ]]
}

@test "INCOMPLETE for fewer controls evaluated says how many, and the report has both numbers" {
  _cov '{"skippedManifests":[],"evaluatedControls":20,"totalControls":30}'
  [ "${status}" -eq 0 ]
  r="${SEC_OUTPUT_DIR}/k8s/report.json"
  [ "$(jq -r '.status' "${r}")" = "INCOMPLETE" ]
  [ "$(jq -r '.evaluated_controls' "${r}")" = "20" ]
  [ "$(jq -r '.total_controls' "${r}")" = "30" ]
  [[ "${output}" == *"20 of 30 controls evaluated"* ]]
}

@test "the controlInputs advice offers a new run" {
  _cov '{"skippedManifests":[],"policyDegradations":[{"component":"controlInputs","reason":"x"}],"degraded":true,"evaluatedControls":30,"totalControls":30}'
  [[ "${output}" == *"run it again if the download failed"* ]]
}

@test "no .tmp file stays in the output folder after an ERROR or a stop" {
  SEC_OUTPUT_DIR="${BATS_TEST_TMPDIR}/out"
  _stub_kubescape 0
  root="$(_repo)"
  # a stop while the report is written leaves temporary files; the next run removes them
  real="$(command -v jq)"
  cat >"${BATS_TEST_TMPDIR}/bin/jq" <<EOF
#!/usr/bin/env bash
case "\$*" in *"--argjson unscanned_count"*) exit 1 ;; esac
exec "${real}" "\$@"
EOF
  chmod +x "${BATS_TEST_TMPDIR}/bin/jq"
  run bash "${SCRIPT}" "${SEC_OUTPUT_DIR}" "${root}"
  [ "${status}" -ne 0 ]
  rm -f "${BATS_TEST_TMPDIR}/bin/jq"
  _stub_kubescape 1
  run bash "${SCRIPT}" "${SEC_OUTPUT_DIR}" "${root}"
  [ "${status}" -eq 1 ]
  [ -z "$(find "${SEC_OUTPUT_DIR}" -name '*.tmp' -o -name 'jq.err')" ]
  # the ERROR after the merge (the SARIF has more results than the JSON)
  _stub_kubescape 0
  _two_results
  printf '%s' '{"results":[]}' >"${BATS_TEST_TMPDIR}/none.json"
  KUBESCAPE_SARIF_FIXTURE="${BATS_TEST_TMPDIR}/two.sarif" KUBESCAPE_JSON_FIXTURE="${BATS_TEST_TMPDIR}/none.json" run bash "${SCRIPT}" "${SEC_OUTPUT_DIR}" "${root}"
  [ "${status}" -eq 1 ]
  [ -z "$(find "${SEC_OUTPUT_DIR}" -name '*.tmp' -o -name 'jq.err')" ]
}
