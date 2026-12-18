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
  SCRIPT="$(dirname "$BATS_TEST_DIRNAME")/scan-k8s.sh"
  # Isolation: the scanner puts TOOLS_DEST on PATH; never the ambient repo .tools/bin.
  export TOOLS_DEST="$BATS_TEST_TMPDIR/dest"
  # Preserve the real PATH (it carries yq, which the script's cfg() reads the pin
  # from) and just prepend the stub dir, so the stubs resolve first but yq/jq
  # are still found.
  BASE_PATH="$PATH"
}

# _stub_kubescape EXIT — a stub kubescape: append its argv to $KUBESCAPE_ARGV,
# write a minimal SARIF/JSON to "<--output base>.sarif"/".json", and exit $1.
# Exit 0 is a scan that ran (a finding is results in the SARIF, see KUBESCAPE_SARIF_FIXTURE); an exit
# other than 0 is an error: 0-byte files, as the real tool leaves them. KUBESCAPE_BREAK=<sarif|json>-<missing|empty|invalid>
# damages one report after an exit 0.
_stub_kubescape() {
  local bindir="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$bindir"
  cat > "$bindir/kubescape" <<'EOF'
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
  printf '%s' '{"risk_score":0,"results":[]}' > "${base}.json"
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
  chmod +x "$bindir/kubescape"
  export KUBESCAPE_BIN="$bindir/kubescape"
  export KUBESCAPE_EXIT="${1:-0}"          # the finding path: _stub_kubescape 1 makes the scan exit 1
  export KUBESCAPE_ARGV="$BATS_TEST_TMPDIR/kubescape.argv"; : > "$KUBESCAPE_ARGV"
  export PATH="$bindir:$BASE_PATH"
}

# _stub_install_fail — simulate "kubescape absent AND its checksum install fails":
# point KUBESCAPE_BIN at a path that does not exist (so `command -v` misses even if
# a real kubescape is on the host PATH) and TOOLS_INSTALLER at a stub that exits 1.
# The advisory script must then degrade to an honest SKIPPED verdict — never
# hard-die (trap_err) and never falsely report a clean pass.
_stub_install_fail() {
  local bindir="$BATS_TEST_TMPDIR/noinstall"
  mkdir -p "$bindir"
  cat > "$bindir/tools-install.sh" <<'EOF'
#!/usr/bin/env bash
echo "fake: cannot install kubescape" >&2
exit 1
EOF
  chmod +x "$bindir/tools-install.sh"
  export KUBESCAPE_BIN="$bindir/kubescape-absent"
  export TOOLS_INSTALLER="$bindir/tools-install.sh"
}

# _repo — a fixture repo root with a K8s/Helm surface (a Chart.yaml) so the
# "has K8s" detection passes and the offline workload scan actually runs.
_repo() {
  local root="$BATS_TEST_TMPDIR/repo"
  mkdir -p "$root" "$BATS_TEST_TMPDIR/out"
  printf '%s\n' "apiVersion: v2" > "$root/Chart.yaml"
  printf '%s\n' "name: your-service-name" >> "$root/Chart.yaml"
  printf '%s' "$root"
}

@test "k8s scans the repo workload offline (NSA + MITRE), writes a merged SARIF + JSON, exits 0" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  _stub_kubescape 0
  root="$(_repo)"
  run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  [ "$status" -eq 0 ]
  # offline workload scan over the repo root, NSA-CISA + MITRE frameworks.
  grep -qF 'scan framework' "$KUBESCAPE_ARGV"
  grep -qF 'nsa,mitre' "$KUBESCAPE_ARGV"
  # both records written; the merged SARIF is a 2.1.0 SARIF doc.
  [ -s "$SEC_OUTPUT_DIR/k8s/report.json" ]
  [ "$(yq -r '.version' "$SEC_OUTPUT_DIR/k8s/k8s.sarif")" = "2.1.0" ]
  [ "$(yq -r '.status' "$SEC_OUTPUT_DIR/k8s/report.json")" = "GREEN" ]
  [[ "$output" == *"k8s-scan clean"* ]]
}

@test "a finding (kubescape exits 0 with results in the SARIF) is RED, counted in the report, and exits 0 with a warning" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  _stub_kubescape 0
  root="$(_repo)"
  _two_results
  KUBESCAPE_SARIF_FIXTURE="$BATS_TEST_TMPDIR/two.sarif" run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  [ "$status" -eq 0 ]                       # advisory: a finding never blocks
  [ "$(yq -r '.status' "$SEC_OUTPUT_DIR/k8s/report.json")" = "RED" ]
  [ "$(jq -r '.results' "$SEC_OUTPUT_DIR/k8s/report.json")" = "2" ]
  [ "$(jq -r '.exit_code' "$SEC_OUTPUT_DIR/k8s/report.json")" = "0" ]
  [ "$(jq '[.runs[].results[]] | length' "$SEC_OUTPUT_DIR/k8s/k8s.sarif")" -eq 2 ]
  [[ "$output" == *"2 result(s)"* ]]
  [[ "$output" != *"k8s-scan clean"* ]]
}

# _two_results — a SARIF fixture with two plain results.
_two_results() {
  cat > "$BATS_TEST_TMPDIR/two.sarif" <<'EOF'
{"version":"2.1.0","runs":[{"tool":{"driver":{"name":"kubescape"}},
 "results":[{"ruleId":"C-0271","message":{"text":"a"}},{"ruleId":"C-0271","message":{"text":"b"}}]}]}
EOF
}

# _assert_error — the ERROR contract: exit 1, status ERROR in the report, an empty merged SARIF, a line with the cross.
_assert_error() {
  [ "$status" -eq 1 ]
  [ "$(jq -r '.status' "$SEC_OUTPUT_DIR/k8s/report.json")" = "ERROR" ]
  jq -e '.version == "2.1.0" and .runs == []' "$SEC_OUTPUT_DIR/k8s/k8s.sarif"
  [[ "$output" == *"❌"* ]]
  [[ "$output" != *"k8s-scan clean"* ]]
}

@test "a Kubescape exit other than 0 is ERROR (exit 1): empty SARIF, the exit code in the report, a hint for .kubescapeignore" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  _stub_kubescape 1
  root="$(_repo)"
  run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  _assert_error
  [ "$(jq -r '.exit_code' "$SEC_OUTPUT_DIR/k8s/report.json")" = "1" ]
  [[ "$output" == *".kubescapeignore"* ]]
  [[ "$output" == *"above"* ]]
}

@test "exit 0 but a report that is missing, empty or not valid is ERROR (exit 1)" {
  root="$(_repo)"
  for broken in sarif-missing sarif-empty sarif-invalid json-missing json-empty json-invalid; do
    SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out-$broken"
    _stub_kubescape 0
    KUBESCAPE_BREAK="$broken" run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
    echo "case $broken: status $status" >&2
    _assert_error
  done
}

@test "exit 0, clean reports and no result is GREEN with results 0" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  _stub_kubescape 0
  root="$(_repo)"
  run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.status' "$SEC_OUTPUT_DIR/k8s/report.json")" = "GREEN" ]
  [ "$(jq -r '.results' "$SEC_OUTPUT_DIR/k8s/report.json")" = "0" ]
}

@test "a result that is only an accepted exception is GREEN" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  _stub_kubescape 0
  root="$(_repo)"
  cat > "$BATS_TEST_TMPDIR/only.sarif" <<'EOF'
{"version":"2.1.0","runs":[{"tool":{"driver":{"name":"kubescape"}},
 "results":[{"ruleId":"C-0270","message":{"text":"excepted"},"suppressions":[{"kind":"external","status":"accepted"}]}]}]}
EOF
  KUBESCAPE_SARIF_FIXTURE="$BATS_TEST_TMPDIR/only.sarif" run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.status' "$SEC_OUTPUT_DIR/k8s/report.json")" = "GREEN" ]
  [ "$(jq -r '.results' "$SEC_OUTPUT_DIR/k8s/report.json")" = "0" ]
  [ "$(jq -r '.excepted_results' "$SEC_OUTPUT_DIR/k8s/report.json")" = "1" ]
  [[ "$output" == *"k8s-scan clean"* ]]
}

@test "an earlier GREEN report is overwritten by an ERROR run" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  root="$(_repo)"
  _stub_kubescape 0
  run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  [ "$(jq -r '.status' "$SEC_OUTPUT_DIR/k8s/report.json")" = "GREEN" ]
  _stub_kubescape 1
  run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  _assert_error
}

@test "an earlier scan's reports are not taken for this run's: a stub that writes nothing is ERROR" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  root="$(_repo)"
  _stub_kubescape 0
  run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  [ "$status" -eq 0 ]
  printf '#!/usr/bin/env bash\nexit 0\n' > "$BATS_TEST_TMPDIR/bin/kubescape"
  run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  _assert_error
}

@test "DRY_RUN runs nothing, is no ERROR, and still writes the report" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  _stub_kubescape 1
  root="$(_repo)"
  DRY_RUN=true run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  [ "$status" -eq 0 ]
  [ ! -s "$KUBESCAPE_ARGV" ]
  [ -s "$SEC_OUTPUT_DIR/k8s/report.json" ]
  [ "$(jq -r '.status' "$SEC_OUTPUT_DIR/k8s/report.json")" != "ERROR" ]
}

@test "tool unavailable (checksum install fails) degrades to an honest SKIPPED verdict — exits 0, no hard-die, no false clean" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  _stub_install_fail
  root="$(_repo)"
  run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  [ "$status" -eq 0 ]                                            # advisory: never gates
  [ "$(yq -r '.status' "$SEC_OUTPUT_DIR/k8s/report.json")" = "SKIPPED" ]
  # a skip still writes the empty Merged SARIF, so the code scanning upload has a file in CI
  [ -s "$SEC_OUTPUT_DIR/k8s/k8s.sarif" ]
  [ "$(yq -r '.version' "$SEC_OUTPUT_DIR/k8s/k8s.sarif")" = "2.1.0" ]
  [[ "$output" == *"SKIPPED"* ]]                                 # the coverage gap is visible
  [[ "$output" != *"ERROR @"* ]]                                 # did not hard-die via trap_err
}

@test "KUBESCAPE_VERBOSE=1 appends -v (per-resource control failures) to the invocation" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  _stub_kubescape 0
  root="$(_repo)"
  KUBESCAPE_VERBOSE=1 run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  [ "$status" -eq 0 ]
  # verbose is opt-in: with the flag set, Kubescape's -v lands on the argv (a token
  # match, so a "-v" inside a temp path can't false-positive).
  grep -qE '(^| )-v( |$)' "$KUBESCAPE_ARGV"
}

@test "verbose is off by default: no -v on the invocation unless KUBESCAPE_VERBOSE=1" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  _stub_kubescape 0
  root="$(_repo)"
  run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  [ "$status" -eq 0 ]
  # opt-in only: a plain run must not carry -v. Plain `grep` + `return 1` (not a bare
  # `!`, SC2314) so the negative guard can't be masked by a later passing assertion.
  if grep -qE '(^| )-v( |$)' "$KUBESCAPE_ARGV"; then
    echo "-v present with KUBESCAPE_VERBOSE unset: verbose must be opt-in" >&2
    return 1
  fi
}

# ---- the ADR-0012 exceptions file ------------------------------------------

@test "the exceptions file is passed by default: --exceptions <next to the script>" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  _stub_kubescape 0
  root="$(_repo)"
  run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  [ "$status" -eq 0 ]
  grep -qF -- "--exceptions $(dirname "$SCRIPT")/kubescape-exceptions.json" "$KUBESCAPE_ARGV"
  # the banner previews the same invocation as the run
  [[ "$output" == *"--exceptions $(dirname "$SCRIPT")/kubescape-exceptions.json"* ]]
}

@test "KUBESCAPE_EXCEPTIONS points the scan at another file" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  _stub_kubescape 0
  root="$(_repo)"
  printf '[]' > "$BATS_TEST_TMPDIR/mine.json"
  KUBESCAPE_EXCEPTIONS="$BATS_TEST_TMPDIR/mine.json" run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  [ "$status" -eq 0 ]
  grep -qF -- "--exceptions $BATS_TEST_TMPDIR/mine.json" "$KUBESCAPE_ARGV"
}

@test "an empty KUBESCAPE_EXCEPTIONS means no exceptions file: no --exceptions flag" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  _stub_kubescape 0
  root="$(_repo)"
  KUBESCAPE_EXCEPTIONS="" run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  [ "$status" -eq 0 ]
  if grep -qF -- "--exceptions" "$KUBESCAPE_ARGV"; then
    echo "--exceptions present with an empty KUBESCAPE_EXCEPTIONS" >&2
    return 1
  fi
}

@test "a set exceptions path that is missing is a tool error, not a clean result" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  _stub_kubescape 0
  root="$(_repo)"
  KUBESCAPE_EXCEPTIONS="$BATS_TEST_TMPDIR/absent.json" run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  _assert_error
  [[ "$output" == *"absent.json"* ]]
  [ ! -s "$KUBESCAPE_ARGV" ]                                  # kubescape never ran without them
}

@test "an exceptions file that is not valid JSON, or not a list, is ERROR before the scan" {
  root="$(_repo)"
  printf '%s' '{not json' > "$BATS_TEST_TMPDIR/bad.json"
  printf '%s' '{"a":1}' > "$BATS_TEST_TMPDIR/object.json"
  : > "$BATS_TEST_TMPDIR/empty.json"
  for f in bad object empty; do
    SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out-$f"
    _stub_kubescape 0
    KUBESCAPE_EXCEPTIONS="$BATS_TEST_TMPDIR/$f.json" run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
    echo "case $f: status $status" >&2
    _assert_error
    [ ! -s "$KUBESCAPE_ARGV" ]
  done
}

@test "no manifests is SKIPPED (exit 0), not ERROR" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  _stub_kubescape 0
  mkdir -p "$BATS_TEST_TMPDIR/empty-repo"
  run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$BATS_TEST_TMPDIR/empty-repo"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.status' "$SEC_OUTPUT_DIR/k8s/report.json")" = "SKIPPED" ]
}

@test "policy guard: the committed exceptions are one disable policy for C-0270 only" {
  file="$(dirname "$SCRIPT")/kubescape-exceptions.json"
  jq -e 'type == "array" and length == 1' "$file"
  jq -e '.[0].name == "adr-0012-cpu-requests-no-cpu-limits"' "$file"
  jq -e '.[0].actions == ["disable"]' "$file"
  jq -e '.[0].posturePolicies | length == 1 and .[0].controlID == "C-0270"' "$file"
}

@test "results kubescape excepted (accepted suppression) are dropped from the SARIF, counted, and kept in the scan's own report" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  _stub_kubescape 0
  root="$(_repo)"
  cat > "$BATS_TEST_TMPDIR/fixture.sarif" <<'EOF'
{"version":"2.1.0","runs":[{"tool":{"driver":{"name":"kubescape","rules":[{"id":"C-0270"},{"id":"C-0271"}]}},
 "results":[
  {"ruleId":"C-0270","message":{"text":"excepted"},"suppressions":[{"kind":"external","status":"accepted"}]},
  {"ruleId":"C-0271","message":{"text":"plain"}},
  {"ruleId":"C-0271","message":{"text":"under review"},"suppressions":[{"kind":"external","status":"underReview"}]}]}]}
EOF
  KUBESCAPE_SARIF_FIXTURE="$BATS_TEST_TMPDIR/fixture.sarif" run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  [ "$status" -eq 0 ]
  merged="$SEC_OUTPUT_DIR/k8s/k8s.sarif"
  jq -e '.version == "2.1.0" and (.runs | length) == 1' "$merged"
  jq -e '[.runs[].results[].message.text] == ["plain", "under review"]' "$merged"
  jq -e '.runs[0].tool.driver.rules | length == 2' "$merged"            # the rest of the run is intact
  [[ "$output" == *"1 result(s) excepted by kubescape-exceptions.json"* ]]
  [ "$(jq -r '.excepted_results' "$SEC_OUTPUT_DIR/k8s/report.json")" = "1" ]
  # the scan's own SARIF, beside the merged one, is left as kubescape wrote it
  [ "$(jq '.runs[0].results | length' "$SEC_OUTPUT_DIR/k8s/kubescape.sarif")" -eq 3 ]
}

@test "with no excepted result the SARIF is merged as before and nothing is logged or added to the report" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  _stub_kubescape 0
  root="$(_repo)"
  run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  [ "$status" -eq 0 ]
  [[ "$output" != *"excepted by"* ]]
  jq -e 'has("excepted_results") | not' "$SEC_OUTPUT_DIR/k8s/report.json"
}

@test "a missing kubescape is installed into TOOLS_DEST, which defaults to the repo's .tools/bin" {
  SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  root="$(_repo)"
  mkdir -p "$BATS_TEST_TMPDIR/rec"
  cat > "$BATS_TEST_TMPDIR/rec/tools-install.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$BATS_TEST_TMPDIR/install.log"
exit 1
EOF
  chmod +x "$BATS_TEST_TMPDIR/rec/tools-install.sh"
  export KUBESCAPE_BIN="$BATS_TEST_TMPDIR/rec/kubescape-absent"
  export TOOLS_INSTALLER="$BATS_TEST_TMPDIR/rec/tools-install.sh"
  # explicit TOOLS_DEST: the recorded destination is exactly it
  TOOLS_DEST="$BATS_TEST_TMPDIR/dest" run bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  [ "$status" -eq 0 ]
  [[ "$(cat "$BATS_TEST_TMPDIR/install.log")" == "kubescape "*" $BATS_TEST_TMPDIR/dest" ]]
  # default: the repo's .tools/bin, computed from the script's own location
  : > "$BATS_TEST_TMPDIR/install.log"
  run env -u TOOLS_DEST bash "$SCRIPT" "$SEC_OUTPUT_DIR" "$root"
  [ "$status" -eq 0 ]
  [[ "$(cat "$BATS_TEST_TMPDIR/install.log")" == "kubescape "*" $(cd "$BATS_TEST_DIRNAME/../../../.." && pwd)/.tools/bin" ]]
}
