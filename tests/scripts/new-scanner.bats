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

# _generate [--gate] — write scan-demo.sh and its bats into $WORK, with the shared helpers and a pin beside them.
_generate() {
  bash "$SCRIPT" demo --repo "$WORK" "$@" >/dev/null 2>&1
  cp "$REPO/infra/security/_helpers.sh" "$WORK/infra/security/_helpers.sh"
  printf 'output:\n  base: output/security\ntools:\n  demo: v1.0.0\n' > "$WORK/infra/security/config.yaml"
  export CONFIG_FILE="$WORK/infra/security/config.yaml"
  SCAN="$WORK/infra/security/local/scan-demo.sh"
  OUT="$BATS_TEST_TMPDIR/out"
}

# _stand_in — a stand-in tool that prints what the real one was measured to print, by STUB_MODE.
_stand_in() {
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  cat > "$BATS_TEST_TMPDIR/bin/demo" <<'EOF2'
#!/usr/bin/env bash
case "${STUB_MODE:-clean}" in
  clean)   echo '{"checked":3,"hits":[],"skipped":[]}' ;;
  finding) echo '{"checked":3,"hits":[{"id":"x"}],"skipped":[]}' ;;
  partial) echo '{"checked":2,"hits":[],"skipped":["pkg-b"]}' ;;
  none)    echo '{"checked":0,"hits":[],"skipped":["pkg-a","pkg-b"]}' ;;
esac
exit 0
EOF2
  chmod +x "$BATS_TEST_TMPDIR/bin/demo"
  export DEMO_BIN="$BATS_TEST_TMPDIR/bin/demo"
}

# _fill — replace the not-finished block of scan-demo.sh with code that runs the stand-in.
_fill() {
  cat > "$BATS_TEST_TMPDIR/fill.txt" <<'EOF2'
out="$("$DEMO_BIN" "$REPO_ROOT")"
scanned="$(jq -r '.checked' <<<"$out")"
findings_json="$(jq -c '.hits' <<<"$out")"
mapfile -t unscanned < <(jq -r '.skipped[]' <<<"$out")
EOF2
  awk -v fill="$BATS_TEST_TMPDIR/fill.txt" '
    /^# BEGIN-NOT-FINISHED/ { while ((getline l < fill) > 0) print l; skip=1; next }
    /^# END-NOT-FINISHED/ { skip=0; next }
    !skip { print }' "$SCAN" > "$SCAN.new"
  mv "$SCAN.new" "$SCAN"
}

_run() { run env "STUB_MODE=$1" bash "$SCAN" "$OUT" "$WORK"; }
_report() { jq -r "$1" "$OUT/demo/report.json"; }

@test "a scanner nobody has filled in is ERROR with an empty SARIF, exit 1, never clean" {
  _generate
  _stand_in
  _run clean
  [ "$status" -eq 1 ]
  [ "$(_report .status)" = "ERROR" ]
  [[ "$(_report .reason)" == *"this scanner is not finished: fill in the TODO parts of scan-demo.sh"* ]]
  [ "$(jq -c .runs "$OUT/demo/demo.sarif")" = "[]" ]
}

@test "a filled-in scanner has no not-finished marker left" {
  _generate
  grep -q "BEGIN-NOT-FINISHED" "$SCAN"
  _fill
  run grep -c "NOT-FINISHED\|not finished" "$SCAN"
  [ "$output" = "0" ]
}

@test "a filled-in advisory scanner is GREEN, RED and INCOMPLETE by what the report holds" {
  _generate
  _stand_in
  _fill
  _run clean;   [ "$status" -eq 0 ]; [ "$(_report .status)" = "GREEN" ]
  _run finding; [ "$status" -eq 0 ]; [ "$(_report .status)" = "RED" ]
  _run partial; [ "$status" -eq 0 ]; [ "$(_report .status)" = "INCOMPLETE" ]
  [ "$(_report '.unscanned | join(",")')" = "pkg-b" ]
  [[ "$output" == *"pkg-b"* ]]
}

@test "a filled-in scanner that scanned nothing is ERROR, exit 1" {
  _generate
  _stand_in
  _fill
  _run none
  [ "$status" -eq 1 ]
  [ "$(_report .status)" = "ERROR" ]
}

@test "a filled-in gate scanner exits 1 on RED only" {
  _generate --gate
  _stand_in
  _fill
  _run finding; [ "$status" -eq 1 ]; [ "$(_report .status)" = "RED" ]
  _run partial; [ "$status" -eq 0 ]; [ "$(_report .status)" = "INCOMPLETE" ]
  _run clean;   [ "$status" -eq 0 ]
}

@test "an empty, broken or unknown-status report is ERROR, exit 1, with no fallback" {
  _generate
  _stand_in
  _fill
  cp "$SCAN" "$SCAN.orig"
  # shellcheck disable=SC2016  # the single quotes are deliberate: each is shell text for the generated script
  for bad in ': > "$report"' 'echo "{not json" > "$report"' 'echo "{\"status\":\"FINE\"}" > "$report"' 'rm -f "$report"'; do
    cp "$SCAN.orig" "$SCAN"
    awk -v bad="$bad" '{ print } /> "\$report"$/ { print bad }' "$SCAN.orig" > "$SCAN"
    _run clean
    [ "$status" -eq 1 ]
  done
}

@test "the generated bats passes as generated, for an advisory and a gate scanner" {
  for flag in --contract=advisory --gate; do
    rm -rf "$WORK/infra"
    if [ "$flag" = --gate ]; then _generate --gate; else _generate; fi
    _stand_in
    # the outer bats put its libexec first on PATH: call the real entry point
    run env -i HOME="$BATS_TEST_TMPDIR" PATH="$PATH" CONFIG_FILE="$CONFIG_FILE" "$BATS_LIBEXEC/../../bin/bats" "$WORK/infra/security/local/tests/scan-demo.bats"
    [ "$status" -eq 0 ]
    [[ "$output" == *"# skip"* ]]   # the state tests wait for the fill-in
    # the same file passes with nothing skipped once the script is filled in
    _fill
    run env -i HOME="$BATS_TEST_TMPDIR" PATH="$PATH" CONFIG_FILE="$CONFIG_FILE" "$BATS_LIBEXEC/../../bin/bats" "$WORK/infra/security/local/tests/scan-demo.bats"
    [ "$status" -eq 0 ]
    [[ "$output" != *"fill in the TODO parts"* ]]
  done
}
