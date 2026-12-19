#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# retry.bats — scripts/ci/retry.sh with a stub timeout (logs its argv, then runs the command) and no real sleep:
# the argument checks, the attempt loop, the delays, the messages and the exit status. Known bugs are pinned
# with "# bug: fixed in T2x".
# -----------------------------------------------------------------------------

# shellcheck disable=SC2016 # stub bodies are single-quoted on purpose
bats_require_minimum_version 1.5.0

load lib/stubs

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  SCRIPT="$REPO_ROOT/scripts/ci/retry.sh"
  stubs_init
  stub_nosleep
  # timeout -k 10 LIMIT CMD...: logs its argv, then runs CMD (no real wait)
  stub timeout 'shift 3; "$@"'
  COUNT="$BATS_TEST_TMPDIR/count"
  : > "$COUNT"
  # flaky N: fails with status 3 for the first N runs, then succeeds
  cat > "$BATS_TEST_TMPDIR/flaky" <<'FLAKY'
#!/usr/bin/env bash
echo run >> "$COUNT"
(( $(wc -l < "$COUNT") > $1 )) || exit 3
FLAKY
  chmod +x "$BATS_TEST_TMPDIR/flaky"
  export COUNT
}

@test "fewer than four arguments: the usage text, exit 2, nothing run" {
  run bash "$SCRIPT" 3 1 60
  [ "$status" -eq 2 ]
  [[ "$output" == *"usage: retry.sh ATTEMPTS DELAY TIMEOUT COMMAND [ARG...]"* ]]
  [ ! -s "$STUB_LOG" ]
}

@test "a non-numeric ATTEMPTS, DELAY or TIMEOUT is refused with exit 2, naming the value" {
  run bash "$SCRIPT" x 1 60 true
  [ "$status" -eq 2 ]
  [[ "$output" == *"must be whole numbers, got 'x'"* ]]
  run bash "$SCRIPT" 3 -1 60 true
  [ "$status" -eq 2 ]
  [[ "$output" == *"got '-1'"* ]]
  run bash "$SCRIPT" 3 1 1.5 true
  [ "$status" -eq 2 ]
}

@test "ATTEMPTS 0 is refused with exit 2" {
  run bash "$SCRIPT" 0 1 60 true
  [ "$status" -eq 2 ]
  [[ "$output" == *"ATTEMPTS must be at least 1"* ]]
}

@test "a command that succeeds runs once, under timeout -k 10 LIMIT, with no warning and no sleep" {
  run bash "$SCRIPT" 3 7 90 bash -c 'echo ok'
  [ "$status" -eq 0 ]
  [ "$output" = "ok" ]
  [ "$(grep -c '^timeout ' "$STUB_LOG")" -eq 1 ]
  stub_called "timeout -k 10 90 bash -c echo ok"
  run ! stub_called "sleep"
}

@test "a command that fails then succeeds: a numbered warning with its status, the delay between, exit 0" {
  run bash "$SCRIPT" 3 7 60 "$BATS_TEST_TMPDIR/flaky" 2
  [ "$status" -eq 0 ]
  [[ "$output" == *"::warning::attempt 1/3 of '$BATS_TEST_TMPDIR/flaky' failed with status 3"* ]]
  [[ "$output" == *"::warning::attempt 2/3 of "* ]]
  [ "$(wc -l < "$COUNT")" -eq 3 ]
  [ "$(grep -c '^sleep 7$' "$STUB_LOG")" -eq 2 ]
}

@test "a command that always fails: every attempt, the error line, the last status, no sleep after the last" {
  run bash "$SCRIPT" 3 7 60 "$BATS_TEST_TMPDIR/flaky" 99
  [ "$status" -eq 3 ]
  [[ "$output" == *"::error::'$BATS_TEST_TMPDIR/flaky' failed after 3 attempts"* ]]
  [ "$(wc -l < "$COUNT")" -eq 3 ]
  [ "$(grep -c '^sleep ' "$STUB_LOG")" -eq 2 ]
}

@test "the status of the last failure is the script's (a timeout's 124 included)" {
  stub timeout 'exit 124'
  run bash "$SCRIPT" 2 1 5 anything
  [ "$status" -eq 124 ]
  [[ "$output" == *"failed with status 124"* ]]
}

@test "ATTEMPTS 1 runs once and does not sleep" {
  run bash "$SCRIPT" 1 7 60 "$BATS_TEST_TMPDIR/flaky" 99
  [ "$status" -eq 3 ]
  [ "$(wc -l < "$COUNT")" -eq 1 ]
  run ! stub_called "sleep"
}

@test "arguments with spaces reach the command intact" {
  run bash "$SCRIPT" 1 0 60 bash -c 'echo "$1"' _ "two words"
  [ "$status" -eq 0 ]
  [ "$output" = "two words" ]
}

@test "the warning and the error name the command only, never its arguments" {
  run bash "$SCRIPT" 2 1 60 bash -c 'exit 3' _ SENTINEL-ARG-VALUE
  [ "$status" -eq 3 ]
  [[ "$output" == *"::warning::attempt 1/2 of 'bash' failed with status 3"* ]]
  [[ "$output" == *"::error::'bash' failed after 2 attempts"* ]]
  [[ "$output" != *SENTINEL-ARG-VALUE* ]]
}

@test "a secret-looking argument that fails once is retried and never printed" {
  run bash "$SCRIPT" 3 1 60 "$BATS_TEST_TMPDIR/flaky" 1 "https://user:hunter2@host.example/x"
  [ "$status" -eq 0 ]
  [[ "$output" == *"::warning::attempt 1/3 of '$BATS_TEST_TMPDIR/flaky' failed with status 3"* ]]
  [[ "$output" != *hunter2* ]]
}
