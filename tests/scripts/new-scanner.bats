#!/usr/bin/env bats
# The scanner scaffolder prints GitHub Actions wiring and refuses names the security workflow already uses.
bats_require_minimum_version 1.5.0

setup() {
  REPO="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  SCRIPT="${REPO}/agent/skills/add-supply-chain-scanner/scripts/new-scanner.sh"
  WORK="${BATS_TEST_TMPDIR}/repo"
  mkdir -p "${WORK}/.github/workflows"
  cp "${REPO}/.github/workflows/security.yml" "${WORK}/.github/workflows/"
}

# _wired [ARGS...] — generate, and append the printed job to a copy of ci.yml (its `jobs` map comes last).
_wired() {
  cp "${REPO}/.github/workflows/ci.yml" "${WORK}/.github/workflows/"
  run --separate-stderr bash "${SCRIPT}" demo --repo "${WORK}" "$@"
  [ "${status}" -eq 0 ]
  cat "${WORK}/.github/workflows/ci.yml" - <<<"${output}" >"${BATS_TEST_TMPDIR}/ci.yml"
}
_job() { yq -r ".jobs.demo$1" "${BATS_TEST_TMPDIR}/ci.yml"; }

@test "a new scanner is printed as a job of ci.yml that calls its script" {
  _wired --display-name "demo"
  [ "$(_job .name)" = "demo (advisory)" ]
  [ "$(_job .if)" = "$(yq -r '.jobs.shared.if' "${BATS_TEST_TMPDIR}/ci.yml")" ]
  [ "$(_job '.permissions | to_entries | .[] | .key + "=" + .value')" = "contents=read" ]
  [ "$(_job '.["timeout-minutes"]')" -gt 0 ]
  # shellcheck disable=SC2016  # the single quotes are deliberate: the assertion matches literal text
  [[ "$(_job '.steps[].run // ""')" == *'bash infra/security/local/scan-demo.sh "$SEC_OUTPUT_DIR" "$PWD"'* ]]
  [[ "$(_job '.steps[].run // ""')" == *"tools-install.sh demo"* ]]
  [ "$(_job .env.SEC_OUTPUT_DIR)" = "output/security" ]
  [[ "$(_job '.steps[0].uses')" =~ ^actions/checkout@[0-9a-f]{40}$ ]]
}

@test "an advisory scanner warns and stays out of CI OK; a gate goes into its needs" {
  _wired
  [[ "$(_job '.steps[].run // ""')" == *"::warning::"* ]]
  [[ "${stderr}" != *"needs"* ]]
  rm -rf "${WORK:?}/infra"
  _wired --gate
  [ "$(_job .name)" = "demo" ]
  [[ "$(_job '.steps[].run // ""')" != *"::warning::"* ]]
  [[ "${stderr}" == *"add demo to the needs of the ci-ok job"* ]]
}

@test "a pip scanner installs the OS packages and sets up Python" {
  _wired --delivery pip --gate
  [[ "$(_job '.steps[].uses // ""')" == *"actions/setup-python@"* ]]
  [[ "$(_job '.steps[].run // ""')" == *"apt-get install"* ]]
  # shellcheck disable=SC2016  # the single quotes are deliberate: the assertion matches literal text
  [[ "$(_job '.steps[].run // ""')" == *'export TOOLS_DIR="${RUNNER_TEMP}/tools"'* ]]
}

@test "names already used by the shared CI, ci.yml or security.yml are refused" {
  cp "${REPO}/.github/workflows/ci.yml" "${WORK}/.github/workflows/"
  for name in pip-audit gitleaks osv kubescape codeql advisory osv-scanner shared renovate adopted security; do
    run bash "${SCRIPT}" "${name}" --repo "${WORK}"
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"already used"* ]]
  done
  [ ! -e "${WORK}/infra/security/local/scan-pip-audit.sh" ]
}

# --- the scanner that new-scanner.sh writes -----------------------------------

# _generate [ARGS...] — write scan-demo.sh and its bats into a clean $WORK/infra, with the shared helpers and a pin beside them.
_generate() {
  rm -rf "${WORK:?}/infra"
  bash "${SCRIPT}" demo --repo "${WORK}" "$@" >/dev/null 2>&1 || return 1
  cp "${REPO}/infra/security/_helpers.sh" "${WORK}/infra/security/_helpers.sh"
  printf 'output:\n  base: output/security\ntools:\n  demo: v1.0.0\ntools_pip:\n  demo: 1.0.0\n' >"${WORK}/infra/security/config.yaml"
  export CONFIG_FILE="${WORK}/infra/security/config.yaml"
  SCAN="${WORK}/infra/security/local/scan-demo.sh"
  OUT="${BATS_TEST_TMPDIR}/out"
  mkdir -p "${WORK}/input" "${WORK}/empty"
  echo input >"${WORK}/input/input.txt"
}

# _stand_in — a stand-in tool: <stand-in> OUTPUT_FILE REPO, by STUB_MODE (each mode: its exit code and report).
_stand_in() {
  mkdir -p "${BATS_TEST_TMPDIR}/bin"
  cat >"${BATS_TEST_TMPDIR}/bin/demo" <<'EOF2'
#!/usr/bin/env bash
out=""
while [[ $# -gt 0 ]]; do case "$1" in --output-file) out="$2"; shift 2 ;; *) shift ;; esac; done
case "${STUB_MODE:-clean}" in
  clean)   echo '{"checked":3,"hits":[],"skipped":[]}' > "$out"; exit 0 ;;
  finding) echo '{"checked":3,"hits":[{"id":"x"}],"skipped":[]}' > "$out"; exit 0 ;;
  partial) echo '{"checked":2,"hits":[],"skipped":["pkg-b"]}' > "$out"; exit 0 ;;
  broken)  echo '{"checked":0,"hits":[],"skipped":["pkg-a","pkg-b"]}' > "$out"; exit 2 ;;
  offline) echo "cannot reach the network" >&2; exit 3 ;;
  jsonlines) printf '%s\n%s\n' '[]' '[{"id":"x"}]' > "$out"; exit 0 ;;
  twoscanned) echo '{"checked":"3 4","hits":[],"skipped":[]}' > "$out"; exit 0 ;;
  garbage) echo 'not json' > "$out"; exit 0 ;;
  nullhits) echo '{"checked":3,"hits":null,"skipped":[]}' > "$out"; exit 0 ;;
  big)     jq -nc '{checked:3, hits:[range(8000) | {id:"finding-\(.)-padding-padding-padding"}], skipped:[]}' > "$out"; exit 0 ;;
esac
EOF2
  chmod +x "${BATS_TEST_TMPDIR}/bin/demo"
  export DEMO_BIN="${BATS_TEST_TMPDIR}/bin/demo"
}

# _blocks FILL — rewrite scan-demo.sh: the first not-finished block becomes the text of FILL
# (or nothing), every later block becomes nothing.
_blocks() {
  awk -v fill="$1" '
    /# BEGIN-NOT-FINISHED/ { n++; if (n == 1 && fill != "") while ((getline l < fill) > 0) print l; skip=1; next }
    /# END-NOT-FINISHED/ { skip=0; next }
    !skip { print }' "${SCAN}" >"${SCAN}.new"
  mv "${SCAN}.new" "${SCAN}"
}

# _fill — the TODO parts as an author would fill them in for the stand-in tool.
_write_fill() {
  cat >"${BATS_TEST_TMPDIR}/fill.txt" <<'EOF2'
[[ -e "$REPO_ROOT/input.txt" ]] || { [[ "$DRY_RUN" == "true" ]] || _skipped_scan "$OUT_DIR" "demo" "no input found"; exit 0; }
tool_rc=0
run "$DEMO_BIN" --output-file "$raw_report" "$REPO_ROOT" || tool_rc=$?
if [[ "$DRY_RUN" != "true" ]]; then
  case "$tool_rc" in 0|2) ;; *) tool_error="demo exited ${tool_rc}, which was not seen when measuring" ;; esac
  if [[ -s "$raw_report" ]]; then
    scanned="$(jq '.checked' "$raw_report")" || tool_error="the tool's report cannot be read"
    findings_json="$(jq -c '.hits' "$raw_report")" || tool_error="the tool's report cannot be read"
    unscanned_json="$(jq -c '.skipped' "$raw_report")" || tool_error="the tool's report cannot be read"
  fi
fi
EOF2
}
_fill() {
  _write_fill
  _blocks "${BATS_TEST_TMPDIR}/fill.txt"
}

# _go MODE [REPO] — run the scanner against the stand-in in MODE (the output dir starts empty).
_go() {
  _stand_in
  run env "STUB_MODE=$1" bash "${SCAN}" "${OUT}" "${2:-${WORK}/input}"
}
_report() { jq -r "$1" "${OUT}/demo/report.json"; }
_runs() { jq '.runs | length' "${OUT}/demo/demo.sarif"; }
_results() { jq '.runs[0].results | length' "${OUT}/demo/demo.sarif"; }

@test "a scanner nobody has filled in is ERROR with an empty SARIF, exit 1, never clean" {
  _generate
  _go clean
  [ "${status}" -eq 1 ]
  [ "$(_report .status)" = "ERROR" ]
  [[ "$(_report .reason)" == *"this scanner is not finished: fill in the TODO parts of scan-demo.sh"* ]]
  [ "$(_runs)" -eq 0 ]
}

@test "a filled-in scanner has no not-finished marker left" {
  _generate
  grep -q "BEGIN-NOT-FINISHED" "${SCAN}"
  _fill
  run grep -c "NOT-FINISHED\|not finished" "${SCAN}"
  [ "${output}" = "0" ]
}

@test "the SARIF part untouched is ERROR even when the TODO parts above it are filled in" {
  _generate
  _stand_in
  _write_fill
  # the run part filled in, the SARIF block left in place
  awk -v fill="${BATS_TEST_TMPDIR}/fill.txt" '
    /# BEGIN-NOT-FINISHED/ { n++; if (n == 1) { while ((getline l < fill) > 0) print l; skip=1; next } }
    /# END-NOT-FINISHED/ { if (n == 1) { skip=0; next } }
    !skip { print }' "${SCAN}" >"${SCAN}.new"
  mv "${SCAN}.new" "${SCAN}"
  run grep -c "BEGIN-NOT-FINISHED" "${SCAN}"
  [ "${output}" = "1" ]
  for mode in clean partial finding; do
    _go "${mode}"
    [ "${status}" -eq 1 ]
    [ "$(_report .status)" = "ERROR" ]
    [[ "$(_report .reason)" == *"fill in the SARIF part"* ]]
  done
}

@test "a filled-in advisory scanner is GREEN, RED and INCOMPLETE by what the report holds" {
  _generate
  _fill
  _go clean
  [ "${status}" -eq 0 ]
  [ "$(_report .status)" = "GREEN" ]
  _go finding
  [ "${status}" -eq 0 ]
  [ "$(_report .status)" = "RED" ]
  _go partial
  [ "${status}" -eq 0 ]
  [ "$(_report .status)" = "INCOMPLETE" ]
  [ "$(_report '.unscanned | join(",")')" = "pkg-b" ]
  [[ "${output}" == *"pkg-b"* ]]
}

@test "the SARIF has results for RED, one empty run for GREEN, and no run for the other states" {
  _generate
  _fill
  _go finding
  [ "$(_results)" -gt 0 ]
  _go clean
  [ "$(_runs)" -eq 1 ]
  [ "$(_results)" -eq 0 ]
  _go partial
  [ "$(_runs)" -eq 0 ]
  _go broken
  [ "$(_runs)" -eq 0 ]
  _go clean "${WORK}/empty"
  [ "$(_report .status)" = "SKIPPED" ]
  [ "$(_runs)" -eq 0 ]
}

@test "nothing scanned, or an unmeasured exit code, is ERROR, exit 1" {
  _generate
  _fill
  _go broken
  [ "${status}" -eq 1 ]
  [ "$(_report .status)" = "ERROR" ]
  _go offline
  [ "${status}" -eq 1 ]
  [ "$(_report .status)" = "ERROR" ]
  [[ "$(_report .reason)" == *"not seen when measuring"* ]]
}

@test "an exit code that was not measured is ERROR also when the report holds no finding" {
  _generate
  _fill
  sed -i 's/0|2) ;;/0) ;;/' "${SCAN}"
  _go broken
  [ "${status}" -eq 1 ]
  [[ "$(_report .reason)" == *"exited 2"* ]]
}

@test "a findings list that is not a JSON array, null or empty, is ERROR" {
  _generate
  _fill
  _go nullhits
  [ "${status}" -eq 1 ]
  [ "$(_report .status)" = "ERROR" ]
  [[ "$(_report .reason)" == *"JSON array"* ]]
  # shellcheck disable=SC2016  # the single quotes are deliberate: the text is shell code for the generated script
  sed -i 's|findings_json="$(jq -c .\.hits. "$raw_report")"|findings_json=""|' "${SCAN}"
  _go clean
  [ "${status}" -eq 1 ]
  [ "$(_report .status)" = "ERROR" ]
}

@test "a large result goes through without the argument limit" {
  _generate
  _fill
  _go big
  [ "${status}" -eq 0 ]
  [ "$(_report .status)" = "RED" ]
  [ "$(_report '.findings | length')" -eq 8000 ]
}

@test "a dry run prints, writes nothing and removes nothing" {
  _generate
  _fill
  _stand_in
  mkdir -p "${OUT}/demo"
  echo '{"status":"GREEN"}' >"${OUT}/demo/report.json"
  echo keep >"${OUT}/demo/raw.json"
  run env DRY_RUN=true bash "${SCAN}" "${OUT}" "${WORK}/input"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"dry run: nothing scanned"* ]]
  [ "$(_report .status)" = "GREEN" ]
  [ "$(cat "${OUT}/demo/raw.json")" = "keep" ]
  [ ! -e "${OUT}/demo/demo.sarif" ]
}

@test "an early stop leaves no old result behind" {
  _generate --deps "bash jq no-such-command"
  _fill
  _stand_in
  mkdir -p "${OUT}/demo"
  echo '{"status":"GREEN"}' >"${OUT}/demo/report.json"
  echo '{"version":"2.1.0","runs":[{"results":[]}]}' >"${OUT}/demo/demo.sarif"
  echo old >"${OUT}/demo/raw.json"
  run bash "${SCAN}" "${OUT}" "${WORK}/input"
  [ "${status}" -ne 0 ]
  [ "$(_report .status)" = "ERROR" ]
  [ "$(_report .reason)" = "the scan stopped before its result" ]
  [ "$(_runs)" -eq 0 ]
  [ ! -e "${OUT}/demo/raw.json" ]
}

@test "a gate scanner exits 1 on RED only, in the other states as the advisory one" {
  _generate --gate
  _fill
  _go finding
  [ "${status}" -eq 1 ]
  [ "$(_report .status)" = "RED" ]
  _go partial
  [ "${status}" -eq 0 ]
  [ "$(_report .status)" = "INCOMPLETE" ]
  _go clean
  [ "${status}" -eq 0 ]
}

@test "a tool that cannot be installed: SKIPPED exit 0 for an advisory scanner, ERROR exit 1 for a gate" {
  for v in "" --gate; do
    _generate ${v:+"${v}"}
    _stand_in
    cat >"${BATS_TEST_TMPDIR}/bin/fail-installer" <<'EOF2'
#!/usr/bin/env bash
exit 1
EOF2
    chmod +x "${BATS_TEST_TMPDIR}/bin/fail-installer"
    run env "DEMO_BIN=${BATS_TEST_TMPDIR}/bin/absent" "TOOLS_INSTALLER=${BATS_TEST_TMPDIR}/bin/fail-installer" bash "${SCAN}" "${OUT}" "${WORK}/input"
    if [ -z "${v}" ]; then
      [ "${status}" -eq 0 ]
      [ "$(_report .status)" = "SKIPPED" ]
    else
      [ "${status}" -eq 1 ]
      [ "$(_report .status)" = "ERROR" ]
    fi
    [ "$(_runs)" -eq 0 ]
  done
}

@test "a gate scanner with no input is SKIPPED, exit 0" {
  _generate --gate
  _fill
  _go clean "${WORK}/empty"
  [ "${status}" -eq 0 ]
  [ "$(_report .status)" = "SKIPPED" ]
}

@test "all four variants: unfinished, filled in with each mode, and with only the markers deleted" {
  for v in "" "--gate" "--delivery pip" "--delivery pip --gate"; do
    read -ra args <<<"${v}"
    _generate "${args[@]}"
    gate=0
    [[ "${v}" == *--gate* ]] && gate=1
    _go clean
    [ "${status}" -eq 1 ]
    [ "$(_report .status)" = "ERROR" ]
    cp "${SCAN}" "${SCAN}.orig"
    _blocks ""
    _go clean "${WORK}/input"
    [ "${status}" -eq 1 ]
    [ "$(_report .status)" = "ERROR" ]
    [[ "$(_report .reason)" == *"nothing was scanned"* ]]
    cp "${SCAN}.orig" "${SCAN}"
    _fill
    _go clean
    [ "${status}" -eq 0 ]
    [ "$(_report .status)" = "GREEN" ]
    _go finding
    [ "${status}" -eq "${gate}" ]
    [ "$(_report .status)" = "RED" ]
    _go partial
    [ "${status}" -eq 0 ]
    [ "$(_report .status)" = "INCOMPLETE" ]
    _go broken
    [ "${status}" -eq 1 ]
    [ "$(_report .status)" = "ERROR" ]
    _go offline
    [ "${status}" -eq 1 ]
    [ "$(_report .status)" = "ERROR" ]
    _go clean "${WORK}/empty"
    [ "${status}" -eq 0 ]
    [ "$(_report .status)" = "SKIPPED" ]
  done
}

@test "an empty, broken or unknown-status report is ERROR, exit 1, with its own message" {
  _generate
  _fill
  cp "${SCAN}" "${SCAN}.orig"
  # shellcheck disable=SC2016  # the single quotes are deliberate: each is shell code for the generated script
  cases=(
    ': > "$report"|missing, empty or unreadable'
    'echo "{not json" > "$report"|missing, empty or unreadable'
    'echo "{}" > "$report"|missing, empty or unreadable'
    'echo "{\"status\":\"FINE\"}" > "$report"|unknown status .FINE.'
    'echo "{\"status\":5}" > "$report"|unknown status .5.'
    'rm -f "$report"|missing, empty or unreadable'
  )
  for c in "${cases[@]}"; do
    BAD="${c%%|*}" awk '{ print } /> "\$report"$/ { print ENVIRON["BAD"] }' "${SCAN}.orig" >"${SCAN}"
    _go clean
    [ "${status}" -eq 1 ]
    [[ "${output}" =~ ${c#*|} ]]
  done
}

@test "the finished script passes shellcheck without a file-wide exception, and the unfinished one too" {
  _generate
  run shellcheck -x -e SC1091 "${SCAN}"
  [ "${status}" -eq 0 ]
  _fill
  run shellcheck -x -e SC1091 "${SCAN}"
  [ "${status}" -eq 0 ]
  run grep -c "disable=SC2317" "${SCAN}"
  [ "${output}" = "0" ]
}

@test "--tool and --display-name are refused when they could break out of the generated code" {
  opts=(--tool --tool --tool --display-name --display-name --display-name --display-name --display-name --display-name)
  # shellcheck disable=SC2016  # the dollar sign and the backtick are the point of the test
  vals=('a/b' 'a;b' 'a b' 'a"b' "a'b" 'a\b' 'a`b' 'a$b' $'a\nb')
  for i in "${!opts[@]}"; do
    rm -rf "${WORK:?}/infra"
    run bash "${SCRIPT}" demo --repo "${WORK}" "${opts[${i}]}" "${vals[${i}]}"
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"${opts[${i}]} may"* ]]
    [ ! -e "${WORK}/infra" ]
  done
}

@test "the generated bats passes as generated, and with nothing skipped but the unfinished test once filled in" {
  for v in "" "--gate" "--delivery pip" "--delivery pip --gate"; do
    read -ra args <<<"${v}"
    _generate "${args[@]}"
    _stand_in
    # the repository's config has no pin yet (the generator does not write one)
    printf 'output:\n  base: output/security\n' >"${WORK}/infra/security/config.yaml"
    before="$(ls -A "${WORK}")"
    # the outer bats put its libexec first on PATH: call the real entry point
    run env -C "${WORK}" -i HOME="${BATS_TEST_TMPDIR}" PATH="${PATH}" "${BATS_LIBEXEC}/../../bin/bats" "${WORK}/infra/security/local/tests/scan-demo.bats"
    [ "${status}" -eq 0 ]
    [[ "${output}" == *"# skip"* ]] # the state tests wait for the fill-in
    # the nested run works in $WORK: nothing new may appear there
    [ "$(ls -A "${WORK}")" = "${before}" ]
    _fill
    run env -C "${WORK}" -i HOME="${BATS_TEST_TMPDIR}" PATH="${PATH}" "${BATS_LIBEXEC}/../../bin/bats" "${WORK}/infra/security/local/tests/scan-demo.bats"
    [ "${status}" -eq 0 ]
    [[ "${output}" != *"fill in the TODO parts"* ]]
    [ "$(ls -A "${WORK}")" = "${before}" ]
  done
}

# --- fix round 2 ---------------------------------------------------------------

@test "a dry run in a repository without input writes nothing and exits 0" {
  _generate
  _fill
  _stand_in
  mkdir -p "${OUT}/demo"
  echo '{"status":"GREEN"}' >"${OUT}/demo/report.json"
  run env DRY_RUN=true bash "${SCAN}" "${OUT}" "${WORK}/empty"
  [ "${status}" -eq 0 ]
  [ "$(_report .status)" = "GREEN" ]
}

@test "a pip scanner installs the tool and scans, or reports SKIPPED (advisory) or ERROR (gate) when pip fails" {
  for v in "" --gate; do
    _generate --delivery pip ${v:+"${v}"}
    _fill
    _stand_in
    mkdir -p "${BATS_TEST_TMPDIR}/pipbin" "${BATS_TEST_TMPDIR}/inc"
    : >"${BATS_TEST_TMPDIR}/inc/Python.h"
    # shellcheck disable=SC2016  # the dollar sign is for the stand-in pip, not for this shell
    printf '#!/usr/bin/env bash\ncp "%s" "$DEMO_BIN"\n' "${BATS_TEST_TMPDIR}/bin/demo" >"${BATS_TEST_TMPDIR}/pipbin/pip"
    chmod +x "${BATS_TEST_TMPDIR}/pipbin/pip"
    export DEMO_CC=bash DEMO_PYTHON_INCLUDE="${BATS_TEST_TMPDIR}/inc"
    rm -f "${BATS_TEST_TMPDIR}/installed-demo"
    run env "DEMO_BIN=${BATS_TEST_TMPDIR}/installed-demo" "PATH=${BATS_TEST_TMPDIR}/pipbin:${PATH}" bash "${SCAN}" "${OUT}" "${WORK}/input"
    [ "${status}" -eq 0 ]
    [ "$(_report .status)" = "GREEN" ]
    printf '#!/usr/bin/env bash\nexit 1\n' >"${BATS_TEST_TMPDIR}/pipbin/pip"
    rm -f "${BATS_TEST_TMPDIR}/installed-demo"
    run env "DEMO_BIN=${BATS_TEST_TMPDIR}/installed-demo" "PATH=${BATS_TEST_TMPDIR}/pipbin:${PATH}" bash "${SCAN}" "${OUT}" "${WORK}/input"
    if [ -z "${v}" ]; then
      [ "${status}" -eq 0 ]
      [ "$(_report .status)" = "SKIPPED" ]
    else
      [ "${status}" -eq 1 ]
      [ "$(_report .status)" = "ERROR" ]
    fi
  done
}

# _set_line REGEX TEXT — replace each line of scan-demo.sh that matches REGEX by TEXT (taken literally).
_set_line() {
  LINE="$2" awk -v re="$1" '$0 ~ re { print ENVIRON["LINE"]; next } { print }' "${SCAN}" >"${SCAN}.new"
  mv "${SCAN}.new" "${SCAN}"
}

@test "two JSON documents in one list are ERROR with the array reason, for both lists" {
  _generate
  _fill
  _go clean
  [ "$(_report .status)" = "GREEN" ]
  _set_line '^    findings_json=' '    findings_json=$'"'"'[]\n[{"id":"x"}]'"'"
  _go clean
  [ "${status}" -eq 1 ]
  [ "$(_report .status)" = "ERROR" ]
  [[ "$(_report .reason)" == *"JSON array"* ]]
  [ "$(_runs)" -eq 0 ]
  _generate
  _fill
  _set_line '^    unscanned_json=' '    unscanned_json=$'"'"'[]\n[{"id":"x"}]'"'"
  _go clean
  [ "${status}" -eq 1 ]
  [[ "$(_report .reason)" == *"JSON array"* ]]
}

@test "the generated RED test notices a SARIF result without a location" {
  _generate
  _fill
  _stand_in
  read -r -d '' nolocation <<'EOF2' || true
  if jq --arg tool "demo" '{version:"2.1.0", runs:[{tool:{driver:{name:$tool}}, results:[.findings[] | {ruleId:"demo", level:"warning", message:{text:tostring}}]}]}' \
EOF2
  _set_line 'locations:' "${nolocation}"
  run env -C "${WORK}" -i HOME="${BATS_TEST_TMPDIR}" PATH="${PATH}" "${BATS_LIBEXEC}/../../bin/bats" "${WORK}/infra/security/local/tests/scan-demo.bats"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"not ok"*"a finding: RED"* ]]
}

@test "without jq the early ERROR report is kept, not emptied" {
  _generate
  _fill
  _stand_in
  mkdir -p "${BATS_TEST_TMPDIR}/nojq"
  ln -sf /usr/bin/* "$(dirname "$(command -v yq)")"/* "${BATS_TEST_TMPDIR}/nojq/" 2>/dev/null || true
  rm -f "${BATS_TEST_TMPDIR}/nojq/jq"
  echo 'tools: {}' >"${BATS_TEST_TMPDIR}/no-pin.yaml"
  run env -i HOME="${BATS_TEST_TMPDIR}" "PATH=${BATS_TEST_TMPDIR}/nojq" "CONFIG_FILE=${BATS_TEST_TMPDIR}/no-pin.yaml" bash "${SCAN}" "${OUT}" "${WORK}/input"
  [ "${status}" -eq 1 ]
  [ -s "${OUT}/demo/report.json" ]
  [ "$(cat "${OUT}/demo/report.json" | tr -d ' \n' | head -c 1)" = "{" ]
  run grep -c "the scan stopped before its result" "${OUT}/demo/report.json"
  [ "${output}" = "1" ]
}

@test "several JSON documents, garbage, or a scanned count that is not one whole number is ERROR" {
  _generate
  _fill
  for mode in jsonlines twoscanned garbage; do
    _go "${mode}"
    [ "${status}" -eq 1 ]
    [ "$(_report .status)" = "ERROR" ]
    [ "$(_runs)" -eq 0 ]
  done
  [[ "$(_report .reason)" == *"cannot be read"* ]]
  for bad in 3.5 007 '"3"' '3 4'; do
    cp "${SCAN}" "${SCAN}.orig"
    sed -i "s|^scanned=0 .*|scanned='${bad}'|; s|^    scanned=.*|    scanned='${bad}'|" "${SCAN}"
    _go clean
    [ "${status}" -eq 1 ]
    [ "$(_report .status)" = "ERROR" ]
    cp "${SCAN}.orig" "${SCAN}"
  done
}

@test "a missing pin is ERROR, exit 1, and names the key and the file, in all four variants" {
  for v in "" "--gate" "--delivery pip" "--delivery pip --gate"; do
    read -ra args <<<"${v}"
    _generate "${args[@]}"
    _stand_in
    echo 'tools: {}' >"${BATS_TEST_TMPDIR}/no-pin.yaml"
    run env "CONFIG_FILE=${BATS_TEST_TMPDIR}/no-pin.yaml" "STUB_MODE=clean" bash "${SCAN}" "${OUT}" "${WORK}/input"
    [ "${status}" -eq 1 ]
    [ "$(_report .status)" = "ERROR" ]
    [[ "$(_report .reason)" == *"no pinned demo version (add .tools"*"demo to no-pin.yaml)"* ]]
  done
}

@test "--deps and --pin are checked, and jq is always in the dependency list" {
  rm -rf "${WORK:?}/infra"
  run bash "${SCRIPT}" demo --repo "${WORK}" --deps 'bash jq; touch x'
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"--deps"* ]]
  run bash "${SCRIPT}" demo --repo "${WORK}" --pin 'v1;x'
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"--pin"* ]]
  [ ! -e "${WORK}/infra" ]
  _generate --deps "bash curl"
  grep -q '^need_cmd bash curl jq$' "${WORK}/infra/security/local/scan-demo.sh"
}

@test "a failing SARIF mapping is ERROR, exit 1, in the report as well; a result has a location" {
  _generate
  _fill
  _go finding
  [ "$(jq -r '.runs[0].results[0].locations[0].physicalLocation.artifactLocation.uri' "${OUT}/demo/demo.sarif")" != "null" ]
  sed -i 's/\.findings\[\] |/.findings[ |/' "${SCAN}"
  _go finding
  [ "${status}" -eq 1 ]
  [ "$(_report .status)" = "ERROR" ]
  [ "$(_report .reason)" = "the SARIF could not be built" ]
  [ "$(_runs)" -eq 0 ]
}

# shellcheck disable=SC2016  # the single quotes are deliberate: the text is shell code in the generated script
@test "the texts: two blocks are named, and a gate is not told that it degrades to SKIPPED" {
  _generate --gate
  run grep -c "degrades to SKIPPED" "${SCAN}"
  [ "${output}" = "0" ]
  grep -qF '[[ "$DRY_RUN" == "true" ]] || _skipped_scan' "${SCAN}"
  run bash "${SCRIPT}" demo2 --repo "${WORK}"
  [[ "${output}" == *"two BEGIN-NOT-FINISHED blocks"* ]]
}

@test "--display is the old name of --display-name: it warns once and writes the same files" {
  run --separate-stderr bash "${SCRIPT}" demo --repo "${WORK}" --display-name "scan things"
  [ "${status}" -eq 0 ]
  [[ "${stderr}" != *deprecated* ]]
  cp -R "${WORK}/infra" "${BATS_TEST_TMPDIR}/new"
  rm -rf "${WORK:?}/infra"
  run --separate-stderr bash "${SCRIPT}" demo --repo "${WORK}" --display "scan things"
  [ "${status}" -eq 0 ]
  [ "$(grep -c deprecated <<<"${stderr}")" = "1" ]
  [ "$(head -n1 <<<"${stderr}")" = "⚠ --display is deprecated and goes at the next minor release: use --display-name" ]
  run diff -r "${BATS_TEST_TMPDIR}/new" "${WORK}/infra"
  [ "${status}" -eq 0 ]
}

@test "of --display and --display-name given together, the last one counts" {
  run bash "${SCRIPT}" demo --repo "${WORK}" --display-name "first" --display "second"
  [ "${status}" -eq 0 ]
  run grep -c 'second' "${WORK}/infra/security/local/scan-demo.sh"
  [ "${output}" != "0" ]
  rm -rf "${WORK:?}/infra"
  run bash "${SCRIPT}" demo --repo "${WORK}" --display "first" --display-name "second"
  [ "${status}" -eq 0 ]
  run grep -c 'first' "${WORK}/infra/security/local/scan-demo.sh"
  [ "${output}" = "0" ]
}

@test "every option with a value is refused when the value is missing or is an option" {
  for o in --tool --delivery --contract --deps --pin --display-name --display --repo; do
    for rest in "" "--gate"; do
      rm -rf "${WORK:?}/infra"
      run --separate-stderr bash "${SCRIPT}" demo --repo "${WORK}" "${o}" ${rest}
      [ "${status}" -eq 2 ]
      [[ "${stderr}" == *"${o} needs a value that does not start with - (the word after it is not printed)"* ]]
      [ ! -e "${WORK}/infra" ]
    done
  done
}
