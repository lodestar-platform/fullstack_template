#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# smoke-test.bats — scripts/smoke-test.sh against a stub curl: --host sets the Host header.
# -----------------------------------------------------------------------------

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

# A stub whose reply depends on the request: $1 is the body+status for POST /items etc. is fixed here.
item_stub() {
  cat > "$B/curl" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$LOG"
url="${!#}"
case "$*" in
  *"-X POST"*/echo)   printf '{"text":"smoke"}\n201' ;;
  *"-X POST"*/items)  printf '{"id":"abc-7"}\n201' ;;
  *"-X DELETE"*)      printf '\n204' ;;
  *"/items/abc-7")    printf '{"id":"abc-7"}\n200' ;;
  *)                  printf '{}\n200' ;;
esac
STUB
  chmod +x "$B/curl"
}

@test "the item cycle creates once, then reads and deletes the id the create returned" {
  item_stub
  run bash "$SCRIPT" --base-url http://127.0.0.1:9
  [ "$status" -eq 0 ]
  [ "$(grep -c -- '-X POST .*/api/v1/items$' "$LOG")" -eq 1 ]
  [ "$(grep -c -- '-X DELETE .*/api/v1/items/abc-7$' "$LOG")" -eq 1 ]
  [ "$(grep -c -- '-X DELETE' "$LOG")" -eq 1 ]
}

@test "a body with a quote, angle brackets, an ampersand and a control character gives valid JSON and XML" {
  cat > "$B/curl" <<'STUB'
#!/usr/bin/env bash
printf 'bad "<&>'"'"' \\ \001 end\n500'
STUB
  chmod +x "$B/curl"
  run bash "$SCRIPT" --base-url http://127.0.0.1:9 --format json --out "$BATS_TEST_TMPDIR/r.json"
  [ "$status" -eq 1 ]
  jq . "$BATS_TEST_TMPDIR/r.json" > /dev/null
  [[ "$(jq -r '.checks[0].detail' "$BATS_TEST_TMPDIR/r.json")" == *'bad "<&>'"'"' \ '* ]]
  run bash "$SCRIPT" --base-url http://127.0.0.1:9 --format junit --out "$BATS_TEST_TMPDIR/r.xml"
  [ "$status" -eq 1 ]
  python3 -c 'import xml.dom.minidom,sys; xml.dom.minidom.parse(sys.argv[1])' "$BATS_TEST_TMPDIR/r.xml"
}

@test "an unknown --format is refused with exit 2 before any request" {
  run bash "$SCRIPT" --base-url http://127.0.0.1:9 --format yaml
  [ "$status" -eq 2 ]
  [[ "$output" == *"unknown --format yaml"* ]]
  [ ! -s "$LOG" ]
}

@test "--dry-run prints the plan with the URL and Host and sends nothing" {
  run bash "$SCRIPT" --base-url http://127.0.0.1:9 --host svc-backend --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"http://127.0.0.1:9/api/v1/items"* ]]
  [[ "$output" == *"Host: svc-backend"* ]]
  [ ! -s "$LOG" ]
}

@test "a curl failure fails the check with curl's exit code and message, not HTTP 000" {
  cat > "$B/curl" <<'STUB'
#!/usr/bin/env bash
echo "curl: (7) couldn't connect" >&2
exit 7
STUB
  chmod +x "$B/curl"
  run bash "$SCRIPT" --base-url http://127.0.0.1:9
  [ "$status" -eq 1 ]
  [[ "$output" == *"curl exit 7: couldn't connect"* ]]
  [[ "$output" != *"got 000"* ]]
}

@test "a create response without a usable id fails the run and sends no GET or DELETE of an id" {
  for body in '{"id":null}' '{}' '{"id":"../x"}' '{"id":"a/b"}' '{"id":true}' 'not json'; do
    : > "$LOG"
    # shellcheck disable=SC2016 # the stub's text, expanded when the stub runs
    printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "$LOG"\ncase "$*" in *"-X POST"*/echo) printf "{\\"text\\":\\"smoke\\"}\\n201";; *"-X POST"*/items) printf "%%s\\n201" %q;; *) printf "{}\\n200";; esac\n' "$body" > "$B/curl"
    run bash "$SCRIPT" --base-url http://127.0.0.1:9
    [ "$status" -eq 1 ]
    [[ "$output" == *"no usable id in the response"* ]]
    if grep -q -e '-X DELETE' -e 'items/[^ ]' "$LOG"; then echo "unexpected request for $body"; false; fi
  done
}

@test "an integer or UUID id is used" {
  item_stub
  sed -i 's/abc-7/3f2b9c1e-0000-4000-8000-000000000001/g' "$B/curl"
  run bash "$SCRIPT" --base-url http://127.0.0.1:9
  [ "$status" -eq 0 ]
  grep -q -- '-X DELETE .*/items/3f2b9c1e-0000-4000-8000-000000000001$' "$LOG"
}

@test "--dry-run with --header-file prints the plan and never the file's contents" {
  printf 'X-Fake: fake-secret-value\n' > "$BATS_TEST_TMPDIR/h"
  run bash "$SCRIPT" --base-url https://pr.example.org --header-file "$BATS_TEST_TMPDIR/h" --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"/api/v1/items"* ]]
  [[ "$output" != *fake-secret-value* ]]
}
