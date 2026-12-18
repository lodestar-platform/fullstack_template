#!/usr/bin/env bats
# The scanner scaffolder prints GitHub Actions wiring and refuses names the security workflow already uses.

setup() {
  REPO="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  SCRIPT="$REPO/agent/skills/add-supply-chain-scanner/scripts/new-scanner.sh"
  WORK="$BATS_TEST_TMPDIR/repo"
  mkdir -p "$WORK/.github/workflows"
  cp "$REPO/.github/workflows/security.yml" "$WORK/.github/workflows/"
}

@test "a new advisory scanner prints its matrix leg and a case line ending in ;;" {
  run bash "$SCRIPT" demo --repo "$WORK" --display "demo"
  [ "$status" -eq 0 ]
  [[ "$output" == *"- id: demo"* ]]
  [[ "$output" == *'demo) bash infra/security/tools-install.sh demo'*' ;;'* ]]
}

@test "a pip scanner keeps the REPLACE note off the case line" {
  run bash "$SCRIPT" demo --repo "$WORK" --delivery pip
  [ "$status" -eq 0 ]
  line="$(grep -E '^ +demo\) ' <<<"$output")"
  [[ "$line" == *' ;;' ]]
  [[ "$line" != *'#'* ]]
}

@test "a pip gate job installs yq outside the workspace" {
  run bash "$SCRIPT" demo --repo "$WORK" --delivery pip --gate
  [ "$status" -eq 0 ]
  # shellcheck disable=SC2016  # the single quotes are deliberate: the assertion matches literal text
  [[ "$output" == *'export TOOLS_DIR="${RUNNER_TEMP}/tools"'* ]]
}

@test "names already used in security.yml are refused" {
  for name in pip-audit gitleaks osv kubescape codeql advisory osv-scanner; do
    run bash "$SCRIPT" "$name" --repo "$WORK"
    [ "$status" -eq 2 ]
    [[ "$output" == *"already used"* ]]
  done
  [ ! -e "$WORK/infra/security/local/scan-pip-audit.sh" ]
}

# --- the scanner that new-scanner.sh writes -----------------------------------

# _generate [ARGS...] — write scan-demo.sh and its bats into a clean $WORK/infra, with the shared helpers and a pin beside them.
_generate() {
  rm -rf "${WORK:?}/infra"
  bash "$SCRIPT" demo --repo "$WORK" "$@" >/dev/null 2>&1
  cp "$REPO/infra/security/_helpers.sh" "$WORK/infra/security/_helpers.sh"
  printf 'output:\n  base: output/security\ntools:\n  demo: v1.0.0\n' > "$WORK/infra/security/config.yaml"
  export CONFIG_FILE="$WORK/infra/security/config.yaml"
  SCAN="$WORK/infra/security/local/scan-demo.sh"
  OUT="$BATS_TEST_TMPDIR/out"
  mkdir -p "$WORK/input" "$WORK/empty"
  echo input > "$WORK/input/input.txt"
}

# _stand_in — a stand-in tool: <stand-in> OUTPUT_FILE REPO, by STUB_MODE (each mode: its exit code and report).
_stand_in() {
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  cat > "$BATS_TEST_TMPDIR/bin/demo" <<'EOF2'
#!/usr/bin/env bash
out="$1"
case "${STUB_MODE:-clean}" in
  clean)   echo '{"checked":3,"hits":[],"skipped":[]}' > "$out"; exit 0 ;;
  finding) echo '{"checked":3,"hits":[{"id":"x"}],"skipped":[]}' > "$out"; exit 0 ;;
  partial) echo '{"checked":2,"hits":[],"skipped":["pkg-b"]}' > "$out"; exit 0 ;;
  broken)  echo '{"checked":0,"hits":[],"skipped":["pkg-a","pkg-b"]}' > "$out"; exit 2 ;;
  offline) echo "cannot reach the network" >&2; exit 3 ;;
  nullhits) echo '{"checked":3,"hits":null,"skipped":[]}' > "$out"; exit 0 ;;
  big)     jq -nc '{checked:3, hits:[range(8000) | {id:"finding-\(.)-padding-padding-padding"}], skipped:[]}' > "$out"; exit 0 ;;
esac
EOF2
  chmod +x "$BATS_TEST_TMPDIR/bin/demo"
  export DEMO_BIN="$BATS_TEST_TMPDIR/bin/demo"
}

# _blocks FILL — rewrite scan-demo.sh: the first not-finished block becomes the text of FILL
# (or nothing), every later block becomes nothing.
_blocks() {
  awk -v fill="$1" '
    /# BEGIN-NOT-FINISHED/ { n++; if (n == 1 && fill != "") while ((getline l < fill) > 0) print l; skip=1; next }
    /# END-NOT-FINISHED/ { skip=0; next }
    !skip { print }' "$SCAN" > "$SCAN.new"
  mv "$SCAN.new" "$SCAN"
}

# _fill — the TODO parts as an author would fill them in for the stand-in tool.
_fill() {
  cat > "$BATS_TEST_TMPDIR/fill.txt" <<'EOF2'
[[ -e "$REPO_ROOT/input.txt" ]] || { _skipped_scan "$OUT_DIR" "demo" "no input found"; exit 0; }
tool_rc=0
run "$DEMO_BIN" "$raw_report" "$REPO_ROOT" || tool_rc=$?
if [[ "$DRY_RUN" != "true" ]]; then
  case "$tool_rc" in 0|2) ;; *) tool_error="demo exited ${tool_rc}, which was not seen when measuring" ;; esac
  if [[ -s "$raw_report" ]]; then
    scanned="$(jq '.checked' "$raw_report")"
    findings_json="$(jq -c '.hits' "$raw_report")"
    unscanned_json="$(jq -c '.skipped' "$raw_report")"
  fi
fi
EOF2
  _blocks "$BATS_TEST_TMPDIR/fill.txt"
}

# _go MODE [REPO] — run the scanner against the stand-in in MODE (the output dir starts empty).
_go() {
  _stand_in
  run env "STUB_MODE=$1" bash "$SCAN" "$OUT" "${2:-$WORK/input}"
}
_report() { jq -r "$1" "$OUT/demo/report.json"; }
_runs() { jq '.runs | length' "$OUT/demo/demo.sarif"; }
_results() { jq '.runs[0].results | length' "$OUT/demo/demo.sarif"; }

@test "a scanner nobody has filled in is ERROR with an empty SARIF, exit 1, never clean" {
  _generate
  _go clean
  [ "$status" -eq 1 ]
  [ "$(_report .status)" = "ERROR" ]
  [[ "$(_report .reason)" == *"this scanner is not finished: fill in the TODO parts of scan-demo.sh"* ]]
  [ "$(_runs)" -eq 0 ]
}

@test "a filled-in scanner has no not-finished marker left" {
  _generate
  grep -q "BEGIN-NOT-FINISHED" "$SCAN"
  _fill
  run grep -c "NOT-FINISHED\|not finished" "$SCAN"
  [ "$output" = "0" ]
}

@test "the SARIF part untouched is ERROR even when the TODO parts above it are filled in" {
  _generate
  _stand_in
  # delete only the first block: the SARIF block stays
  awk -v fill="$BATS_TEST_TMPDIR/none" '
    /# BEGIN-NOT-FINISHED/ { n++; if (n == 1) skip=1 }
    !skip { print }
    /# END-NOT-FINISHED/ { if (n == 1) skip=0 }' "$SCAN" > "$SCAN.new"
  mv "$SCAN.new" "$SCAN"
  run grep -c "BEGIN-NOT-FINISHED" "$SCAN"
  [ "$output" = "1" ]
  sed -i 's|^scanned=0 .*|scanned=3|' "$SCAN"
  _go clean
  [ "$status" -eq 1 ]
  [[ "$(_report .reason)" == *"fill in the SARIF part"* ]]
}

@test "a filled-in advisory scanner is GREEN, RED and INCOMPLETE by what the report holds" {
  _generate
  _fill
  _go clean;   [ "$status" -eq 0 ]; [ "$(_report .status)" = "GREEN" ]
  _go finding; [ "$status" -eq 0 ]; [ "$(_report .status)" = "RED" ]
  _go partial; [ "$status" -eq 0 ]; [ "$(_report .status)" = "INCOMPLETE" ]
  [ "$(_report '.unscanned | join(",")')" = "pkg-b" ]
  [[ "$output" == *"pkg-b"* ]]
}

@test "the SARIF has results for RED, one empty run for GREEN, and no run for the other states" {
  _generate
  _fill
  _go finding; [ "$(_results)" -gt 0 ]
  _go clean;   [ "$(_runs)" -eq 1 ]; [ "$(_results)" -eq 0 ]
  _go partial; [ "$(_runs)" -eq 0 ]
  _go broken;  [ "$(_runs)" -eq 0 ]
  _go clean "$WORK/empty"; [ "$(_report .status)" = "SKIPPED" ]; [ "$(_runs)" -eq 0 ]
}

@test "nothing scanned, or an unmeasured exit code, is ERROR, exit 1" {
  _generate
  _fill
  _go broken;  [ "$status" -eq 1 ]; [ "$(_report .status)" = "ERROR" ]
  _go offline; [ "$status" -eq 1 ]; [ "$(_report .status)" = "ERROR" ]
  [[ "$(_report .reason)" == *"not seen when measuring"* ]]
}

@test "an exit code that was not measured is ERROR also when the report holds no finding" {
  _generate
  _fill
  sed -i 's/0|2) ;;/0) ;;/' "$SCAN"
  _go broken
  [ "$status" -eq 1 ]
  [[ "$(_report .reason)" == *"exited 2"* ]]
}

@test "a findings list that is not a JSON array, null or empty, is ERROR" {
  _generate
  _fill
  _go nullhits; [ "$status" -eq 1 ]; [ "$(_report .status)" = "ERROR" ]
  [[ "$(_report .reason)" == *"JSON array"* ]]
  # shellcheck disable=SC2016  # the single quotes are deliberate: the text is shell code for the generated script
  sed -i 's|findings_json="$(jq -c .\.hits. "$raw_report")"|findings_json=""|' "$SCAN"
  _go clean; [ "$status" -eq 1 ]; [ "$(_report .status)" = "ERROR" ]
}

@test "a large result goes through without the argument limit" {
  _generate
  _fill
  _go big
  [ "$status" -eq 0 ]
  [ "$(_report .status)" = "RED" ]
  [ "$(_report '.findings | length')" -eq 8000 ]
}

@test "a dry run prints, writes nothing and removes nothing" {
  _generate
  _fill
  _stand_in
  mkdir -p "$OUT/demo"
  echo '{"status":"GREEN"}' > "$OUT/demo/report.json"
  echo keep > "$OUT/demo/raw.json"
  run env DRY_RUN=true bash "$SCAN" "$OUT" "$WORK/input"
  [ "$status" -eq 0 ]
  [[ "$output" == *"dry run: nothing scanned"* ]]
  [ "$(_report .status)" = "GREEN" ]
  [ "$(cat "$OUT/demo/raw.json")" = "keep" ]
  [ ! -e "$OUT/demo/demo.sarif" ]
}

@test "an early stop leaves no old result behind" {
  _generate
  _fill
  _stand_in
  mkdir -p "$OUT/demo"
  echo '{"status":"GREEN"}' > "$OUT/demo/report.json"
  echo '{"version":"2.1.0","runs":[{"results":[]}]}' > "$OUT/demo/demo.sarif"
  echo old > "$OUT/demo/raw.json"
  run env CONFIG_FILE="$BATS_TEST_TMPDIR/absent.yaml" bash "$SCAN" "$OUT" "$WORK/input"
  [ "$status" -ne 0 ]
  [ "$(_report .status)" = "ERROR" ]
  [ "$(_report .reason)" = "the scan stopped before its result" ]
  [ "$(_runs)" -eq 0 ]
  [ ! -e "$OUT/demo/raw.json" ]
}

@test "a gate scanner exits 1 on RED only, in the other states as the advisory one" {
  _generate --gate
  _fill
  _go finding; [ "$status" -eq 1 ]; [ "$(_report .status)" = "RED" ]
  _go partial; [ "$status" -eq 0 ]; [ "$(_report .status)" = "INCOMPLETE" ]
  _go clean;   [ "$status" -eq 0 ]
}

@test "a tool that cannot be installed: SKIPPED exit 0 for an advisory scanner, ERROR exit 1 for a gate" {
  for v in "" --gate; do
    _generate ${v:+"$v"}
    _stand_in
    cat > "$BATS_TEST_TMPDIR/bin/fail-installer" <<'EOF2'
#!/usr/bin/env bash
exit 1
EOF2
    chmod +x "$BATS_TEST_TMPDIR/bin/fail-installer"
    run env "DEMO_BIN=$BATS_TEST_TMPDIR/bin/absent" "TOOLS_INSTALLER=$BATS_TEST_TMPDIR/bin/fail-installer" bash "$SCAN" "$OUT" "$WORK/input"
    if [ -z "$v" ]; then [ "$status" -eq 0 ]; [ "$(_report .status)" = "SKIPPED" ]
    else [ "$status" -eq 1 ]; [ "$(_report .status)" = "ERROR" ]; fi
    [ "$(_runs)" -eq 0 ]
  done
}

@test "a gate scanner with no input is SKIPPED, exit 0" {
  _generate --gate
  _fill
  _go clean "$WORK/empty"
  [ "$status" -eq 0 ]
  [ "$(_report .status)" = "SKIPPED" ]
}

@test "all four variants: unfinished, filled in with each mode, and with only the markers deleted" {
  for v in "" "--gate" "--delivery pip" "--delivery pip --gate"; do
    read -ra args <<<"$v"
    _generate "${args[@]}"
    gate=0; [[ "$v" == *--gate* ]] && gate=1
    _go clean; [ "$status" -eq 1 ]; [ "$(_report .status)" = "ERROR" ]
    cp "$SCAN" "$SCAN.orig"
    _blocks ""
    _go clean "$WORK/input"; [ "$status" -eq 1 ]; [ "$(_report .status)" = "ERROR" ]
    [[ "$(_report .reason)" == *"nothing was scanned"* ]]
    cp "$SCAN.orig" "$SCAN"
    _fill
    _go clean;   [ "$status" -eq 0 ]; [ "$(_report .status)" = "GREEN" ]
    _go finding; [ "$status" -eq "$gate" ]; [ "$(_report .status)" = "RED" ]
    _go partial; [ "$status" -eq 0 ]; [ "$(_report .status)" = "INCOMPLETE" ]
    _go broken;  [ "$status" -eq 1 ]; [ "$(_report .status)" = "ERROR" ]
    _go offline; [ "$status" -eq 1 ]; [ "$(_report .status)" = "ERROR" ]
    _go clean "$WORK/empty"; [ "$status" -eq 0 ]; [ "$(_report .status)" = "SKIPPED" ]
  done
}

@test "an empty, broken or unknown-status report is ERROR, exit 1, with its own message" {
  _generate
  _fill
  cp "$SCAN" "$SCAN.orig"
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
    BAD="${c%%|*}" awk '{ print } /> "\$report"$/ { print ENVIRON["BAD"] }' "$SCAN.orig" > "$SCAN"
    _go clean
    [ "$status" -eq 1 ]
    [[ "$output" =~ ${c#*|} ]]
  done
}

@test "the finished script passes shellcheck without a file-wide exception, and the unfinished one too" {
  _generate
  run shellcheck -x -e SC1091 "$SCAN"
  [ "$status" -eq 0 ]
  _fill
  run shellcheck -x -e SC1091 "$SCAN"
  [ "$status" -eq 0 ]
  run grep -c "disable=SC2317" "$SCAN"
  [ "$output" = "0" ]
}

@test "--tool and --display are refused when they could break out of the generated code" {
  opts=(--tool --tool --tool --display --display --display --display --display --display)
  # shellcheck disable=SC2016  # the dollar sign and the backtick are the point of the test
  vals=('a/b' 'a;b' 'a b' 'a"b' "a'b" 'a\b' 'a`b' 'a$b' $'a\nb')
  for i in "${!opts[@]}"; do
    rm -rf "${WORK:?}/infra"
    run bash "$SCRIPT" demo --repo "$WORK" "${opts[$i]}" "${vals[$i]}"
    [ "$status" -eq 2 ]
    [[ "$output" == *"${opts[$i]}"* ]]
    [ ! -e "$WORK/infra" ]
  done
}

@test "the generated bats passes as generated, and with nothing skipped but the unfinished test once filled in" {
  for v in "" "--gate" "--delivery pip" "--delivery pip --gate"; do
    read -ra args <<<"$v"
    _generate "${args[@]}"
    _stand_in
    # the outer bats put its libexec first on PATH: call the real entry point
    run env -i HOME="$BATS_TEST_TMPDIR" PATH="$PATH" CONFIG_FILE="$CONFIG_FILE" "$BATS_LIBEXEC/../../bin/bats" "$WORK/infra/security/local/tests/scan-demo.bats"
    [ "$status" -eq 0 ]
    [[ "$output" == *"# skip"* ]]   # the state tests wait for the fill-in
    _fill
    run env -i HOME="$BATS_TEST_TMPDIR" PATH="$PATH" CONFIG_FILE="$CONFIG_FILE" "$BATS_LIBEXEC/../../bin/bats" "$WORK/infra/security/local/tests/scan-demo.bats"
    [ "$status" -eq 0 ]
    [[ "$output" != *"fill in the TODO parts"* ]]
  done
}
