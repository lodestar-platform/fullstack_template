#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# smoke-test.bats — scripts/smoke-test.sh against a stub curl: --host sets the Host header.
# -----------------------------------------------------------------------------

bats_require_minimum_version 1.5.0

load lib/stubs

setup() {
  SCRIPT="$(dirname "$BATS_TEST_DIRNAME")/../scripts/smoke-test.sh"
  B="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$B"
  export LOG="$BATS_TEST_TMPDIR/curl.log"
  : > "$LOG"
  cat > "$B/curl" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$LOG"
printf '{}\n200'
STUB
  chmod +x "$B/curl"
  export PATH="$B:$PATH"
  export NO_COLOR=1 LIB_TS=0
  unset DRY_RUN GITHUB_ACTIONS GITHUB_STEP_SUMMARY
}

@test "--host sends that Host header on every request" {
  run bash "$SCRIPT" --base-url http://127.0.0.1:9 --host svc-backend
  calls="$(grep -c -- '%{http_code}' "$LOG")"
  [ "$calls" -ge 6 ]
  [ "$(grep -c -- '-H Host: svc-backend' "$LOG")" -eq "$calls" ]
}

@test "without --host no Host header is set" {
  run bash "$SCRIPT" --base-url http://127.0.0.1:9
  run grep -c -- 'Host:' "$LOG"
  [ "$output" = "0" ]
}

@test "the usage text documents --host" {
  run bash "$SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"--host NAME"* ]]
}

@test "--header-file sends the file's headers on every request, never their values on a command line" {
  printf 'CF-Access-Client-Id: an-id\nCF-Access-Client-Secret: a-secret\n' > "$BATS_TEST_TMPDIR/h"
  run bash "$SCRIPT" --base-url https://pr.example.org --header-file "$BATS_TEST_TMPDIR/h"
  calls="$(grep -c -- '%{http_code}' "$LOG")"
  [ "$calls" -ge 6 ]
  [ "$(grep -c -- "-H @$BATS_TEST_TMPDIR/h" "$LOG")" -eq "$calls" ]
  run grep -c -e a-secret -e an-id "$LOG"
  [ "$output" = "0" ]
  [[ "$(bash "$SCRIPT" --base-url https://pr.example.org --header-file "$BATS_TEST_TMPDIR/h" --dry-run 2>&1)" != *a-secret* ]]
}

@test "--header-file refuses a missing file before any request" {
  run bash "$SCRIPT" --base-url https://pr.example.org --header-file "$BATS_TEST_TMPDIR/none"
  [ "$status" -ne 0 ]
  [[ "$output" == *"not a readable file"* ]]
  [ ! -s "$LOG" ]
}

@test "the usage text documents --header-file" {
  run bash "$SCRIPT" --help
  [[ "$output" == *"--header-file FILE"* ]]
}

@test "--help prints the usage on stdout and exits 0 with no curl and no python3 on PATH" {
  stubs_init
  stubs_path_without curl python3
  run --separate-stderr bash "$SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ "$output" == "Usage: smoke-test.sh [options]"* ]]
  [ -z "$stderr" ]
}

@test "without curl it stops with the missing-command message and exit 127" {
  stubs_init
  stubs_path_without curl
  run bash "$SCRIPT" --base-url http://127.0.0.1:9
  [ "$status" -eq 127 ]
  [[ "$output" == *"missing required command(s): curl"* ]]
}

@test "without python3 a live run stops with exit 127 before any request; a dry run still works" {
  stubs_init
  stub curl 'printf "{}\n200"'
  stubs_path_without python3
  run bash "$SCRIPT" --base-url http://127.0.0.1:9
  [ "$status" -eq 127 ]
  [[ "$output" == *"missing required command(s): python3"* ]]
  run ! grep -q '^curl' "$STUB_LOG"
  run bash "$SCRIPT" --base-url http://127.0.0.1:9 --dry-run
  [ "$status" -eq 0 ]
}

@test "every request carries --connect-timeout equal to --timeout (default 10), and --max-time" {
  run bash "$SCRIPT" --base-url http://127.0.0.1:9
  calls="$(grep -c -- '%{http_code}' "$LOG")"
  [ "$(grep -c -- '--max-time 10 ' "$LOG")" -eq "$calls" ]
  [ "$(grep -c -- '--connect-timeout 10 ' "$LOG")" -eq "$calls" ]
  : > "$LOG"
  run bash "$SCRIPT" --base-url http://127.0.0.1:9 -t 3
  calls="$(grep -c -- '%{http_code}' "$LOG")"
  [ "$(grep -c -- '--connect-timeout 3 ' "$LOG")" -eq "$calls" ]
}

@test "a dry run lists the plan on stdout and sends nothing" {
  run --separate-stderr bash "$SCRIPT" --base-url http://127.0.0.1:9 --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"planned requests (dry-run"* ]]
  [[ "$output" != *"CHECK"* ]]
  [ ! -s "$LOG" ]
}

@test "the report and the banner stay where they were: txt on stdout with the banner, json with the banner on stderr" {
  run --separate-stderr bash "$SCRIPT" --base-url http://127.0.0.1:9
  [[ "$output" == *"┏━ smoke-test"* ]]
  [[ "$output" == *"CHECK"*"STATUS"* ]]
  run --separate-stderr bash "$SCRIPT" --base-url http://127.0.0.1:9 --format json
  [[ "$output" == "{"* ]]
  [[ "$stderr" == *"┏━ smoke-test"* ]]
}

@test "failing checks and an unreachable server exit 1 with no ERR-trap report" {
  run bash "$SCRIPT" --base-url http://127.0.0.1:9
  [ "$status" -eq 1 ]
  [[ "$output" != *"failed at smoke-test"* ]]
  printf '#!/usr/bin/env bash\nexit 7\n' > "$B/curl"
  run bash "$SCRIPT" --base-url http://127.0.0.1:9
  [ "$status" -eq 1 ]
  [[ "$output" == *"0 passed, 6 failed"* ]]
  [[ "$output" != *"failed at smoke-test"* ]]
}

@test "an unwritable --out is reported by the ERR trap with file, line, command and code, and no header value" {
  printf 'CF-Access-Client-Secret: SENTINEL-header-value\n' > "$BATS_TEST_TMPDIR/h"
  run bash "$SCRIPT" --base-url http://127.0.0.1:9 --header-file "$BATS_TEST_TMPDIR/h" --out "$BATS_TEST_TMPDIR/no/dir/report"
  [ "$status" -eq 1 ]
  [[ "$output" =~ failed\ at\ smoke-test:[0-9]+\ \(exit\ 1\):\ printf ]]
  [[ "$output" != *SENTINEL* ]]
}
