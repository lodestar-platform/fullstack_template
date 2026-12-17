#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# check-ci-hardening-exit.bats -- characterization tests (T1c, "tests" tag) for the
# wrapper infra/security/check-ci-hardening.sh: the exit code is the RED/GREEN
# verdict ci.yml's blocking `workflows` job acts on, and report.json is written even
# when RED. The linter itself (ci_hardening_lint.py) has its own pytest suite; here a
# stub python3 stands in for it, so only the wrapper's paths are pinned.
# Bugs are tagged "# bug: fixed in T2x".
# -----------------------------------------------------------------------------

# shellcheck disable=SC2016 # stub bodies and fixtures are single-quoted on purpose
bats_require_minimum_version 1.5.0

load ../../../../tests/scripts/lib/stubs

setup() {
  SCRIPT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)/check-ci-hardening.sh"
  stubs_init
  export LIB_TS=0 NO_COLOR=1
  cd "$BATS_TEST_TMPDIR" || return 1
  OUT="$BATS_TEST_TMPDIR/out"
  ROOT="$BATS_TEST_TMPDIR/repo"
  mkdir -p "$ROOT"
  unset SEC_OUTPUT_DIR
  # The linter: the plain run exits $LINT_RC; the --json run prints $LINT_JSON and exits $LINT_JSON_RC.
  stub python3 '
if [[ "$2" == --json ]]; then
  if [[ -v LINT_JSON ]]; then printf "%s" "$LINT_JSON"; else printf "{\"verdict\":\"ok\"}"; fi
  exit "${LINT_JSON_RC:-${LINT_RC:-0}}"; fi
echo "lint: checked $2"
exit "${LINT_RC:-0}"'
}

@test "-h prints the usage on stdout and exits 0, before anything runs" {
  run bash "$SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"Usage: check-ci-hardening.sh [REPO_ROOT] [SEC_OUTPUT_DIR]"* ]]
  [ ! -s "$STUB_LOG" ]
}

@test "GREEN: exit 0, the linter is given the repo root, and report.json is written" {
  run bash "$SCRIPT" "$ROOT" "$OUT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Linting committed workflows in: $ROOT"* ]]
  [[ "$output" == *"ci-hardening report written: $OUT/ci-hardening/report.json"* ]]
  [ "$(cat "$OUT/ci-hardening/report.json")" = '{"verdict":"ok"}' ]
}

@test "RED: exit 1 with the gate message, and the report is still written" {
  LINT_RC=1 run bash "$SCRIPT" "$ROOT" "$OUT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"CI hardening gate RED"* ]]
  [ -s "$OUT/ci-hardening/report.json" ]
}

@test "SEC_OUTPUT_DIR from the environment is the default output dir" {
  SEC_OUTPUT_DIR="$OUT" run bash "$SCRIPT" "$ROOT"
  [ "$status" -eq 0 ]
  [ -s "$OUT/ci-hardening/report.json" ]
}

@test "a linter that fails writing the JSON report (exit 2) is fatal: exit 2" {
  LINT_JSON_RC=2 run bash "$SCRIPT" "$ROOT" "$OUT"
  [ "$status" -eq 2 ]
  [[ "$output" == *"failed to write report: $OUT/ci-hardening/report.json (linter exit 2)"* ]]
}

@test "an empty JSON report is fatal: exit 2" {
  LINT_JSON="" run bash "$SCRIPT" "$ROOT" "$OUT"
  [ "$status" -eq 2 ]
  [[ "$output" == *"failed to write report"* ]]
}

@test "a missing python3 exits 2 and names it" {
  rm "$STUB_BIN/python3"
  stubs_path_without python3
  run bash "$SCRIPT" "$ROOT" "$OUT"
  [ "$status" -eq 2 ]
  [[ "$output" == *"missing required command(s):"* ]]
  [[ "$output" == *"python3"* ]]
}

@test "the linter runs twice: once for the verdict and once for the JSON report" { # bug: fixed in T2i (infra B13)
  run bash "$SCRIPT" "$ROOT" "$OUT"
  [ "$status" -eq 0 ]
  [ "$(grep -c '^python3 ' "$STUB_LOG")" -eq 2 ]
  grep -q "^python3 .*ci_hardening_lint.py $ROOT\$" "$STUB_LOG"
  grep -q "^python3 .*ci_hardening_lint.py --json $ROOT\$" "$STUB_LOG"
}

@test "a verdict that differs between the two runs is printed RED but the JSON says ok" { # bug: fixed in T2i (infra B13)
  # the first run is RED, the second (--json) is clean: the script exits 1 on the first, so the report disagrees
  stub python3 '
if [[ "$2" == --json ]]; then printf "{\"verdict\":\"ok\"}"; exit 0; fi
exit 1'
  run bash "$SCRIPT" "$ROOT" "$OUT"
  [ "$status" -eq 1 ]
  [ "$(cat "$OUT/ci-hardening/report.json")" = '{"verdict":"ok"}' ]
}

@test "any first argument other than -h is the repo root, so an unknown flag is linted as a path" { # bug: fixed in T2i
  run bash "$SCRIPT" -x "$OUT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Linting committed workflows in: -x"* ]]
}
