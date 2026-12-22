#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# smoke-test.bats — scripts/smoke-test.sh against a stub curl: --host sets the Host header.
# -----------------------------------------------------------------------------

bats_require_minimum_version 1.5.0

load lib/stubs

setup() {
  SCRIPT="$(dirname "${BATS_TEST_DIRNAME}")/../scripts/smoke-test.sh"
  B="${BATS_TEST_TMPDIR}/bin"
  mkdir -p "${B}"
  export LOG="${BATS_TEST_TMPDIR}/curl.log"
  : >"${LOG}"
  cat >"${B}/curl" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$LOG"
printf '{}\n200'
STUB
  chmod +x "${B}/curl"
  export PATH="${B}:${PATH}"
  export NO_COLOR=1 LIB_TS=0
  unset DRY_RUN GITHUB_ACTIONS GITHUB_STEP_SUMMARY
}

@test "--host sends that Host header on every request" {
  run bash "${SCRIPT}" --base-url http://127.0.0.1:9 --host svc-backend
  calls="$(grep -c -- '%{http_code}' "${LOG}")"
  [ "${calls}" -ge 6 ]
  [ "$(grep -c -- '-H Host: svc-backend' "${LOG}")" -eq "${calls}" ]
}

@test "the smoke test asks the API only, so a release with no frontend passes against the API's own URL" {
  run bash "${SCRIPT}" --base-url http://127.0.0.1:9
  calls="$(grep -c -- '%{http_code}' "${LOG}")"
  [ "${calls}" -ge 6 ]
  [ "$(grep -c -- 'http://127.0.0.1:9/api/' "${LOG}")" -eq "${calls}" ]
  run grep -ci frontend "${LOG}"
  [ "${output}" = "0" ]
}

@test "without --host no Host header is set" {
  run bash "${SCRIPT}" --base-url http://127.0.0.1:9
  run grep -c -- 'Host:' "${LOG}"
  [ "${output}" = "0" ]
}

@test "the usage text documents --host" {
  run bash "${SCRIPT}" --help
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"--host NAME"* ]]
}

@test "--header-file sends the file's headers on every request, never their values on a command line" {
  printf 'CF-Access-Client-Id: an-id\nCF-Access-Client-Secret: a-secret\n' >"${BATS_TEST_TMPDIR}/h"
  run bash "${SCRIPT}" --base-url https://pr.example.org --header-file "${BATS_TEST_TMPDIR}/h"
  calls="$(grep -c -- '%{http_code}' "${LOG}")"
  [ "${calls}" -ge 6 ]
  [ "$(grep -c -- "-H @${BATS_TEST_TMPDIR}/h" "${LOG}")" -eq "${calls}" ]
  run grep -c -e a-secret -e an-id "${LOG}"
  [ "${output}" = "0" ]
  [[ "$(bash "${SCRIPT}" --base-url https://pr.example.org --header-file "${BATS_TEST_TMPDIR}/h" --dry-run 2>&1)" != *a-secret* ]]
}

@test "--header-file refuses a missing file before any request" {
  run bash "${SCRIPT}" --base-url https://pr.example.org --header-file "${BATS_TEST_TMPDIR}/none"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"not a readable file"* ]]
  [ ! -s "${LOG}" ]
}

@test "the usage text documents --header-file" {
  run bash "${SCRIPT}" --help
  [[ "${output}" == *"--header-file FILE"* ]]
}

# A stub whose reply depends on the request: $1 is the body+status for POST /items etc. is fixed here.
item_stub() {
  cat >"${B}/curl" <<'STUB'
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
  chmod +x "${B}/curl"
}

@test "the item cycle creates once, then reads and deletes the id the create returned" {
  item_stub
  run bash "${SCRIPT}" --base-url http://127.0.0.1:9
  [ "${status}" -eq 0 ]
  [ "$(grep -c -- '-X POST .*/api/v1/items$' "${LOG}")" -eq 1 ]
  [ "$(grep -c -- '-X DELETE .*/api/v1/items/abc-7$' "${LOG}")" -eq 1 ]
  [ "$(grep -c -- '-X DELETE' "${LOG}")" -eq 1 ]
}

@test "a body with a quote, angle brackets, an ampersand and a control character gives valid JSON and XML" {
  cat >"${B}/curl" <<'STUB'
#!/usr/bin/env bash
printf 'bad "<&>'"'"' \\ \001 end\n500'
STUB
  chmod +x "${B}/curl"
  run bash "${SCRIPT}" --base-url http://127.0.0.1:9 --format json --out "${BATS_TEST_TMPDIR}/r.json"
  [ "${status}" -eq 1 ]
  jq . "${BATS_TEST_TMPDIR}/r.json" >/dev/null
  [[ "$(jq -r '.checks[0].detail' "${BATS_TEST_TMPDIR}/r.json")" == *'bad "<&>'"'"' \ '* ]]
  run bash "${SCRIPT}" --base-url http://127.0.0.1:9 --format junit --out "${BATS_TEST_TMPDIR}/r.xml"
  [ "${status}" -eq 1 ]
  python3 -c 'import xml.dom.minidom,sys; xml.dom.minidom.parse(sys.argv[1])' "${BATS_TEST_TMPDIR}/r.xml"
}

@test "an unknown --format is refused with exit 2 before any request" {
  run bash "${SCRIPT}" --base-url http://127.0.0.1:9 --format yaml
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"unknown --format yaml"* ]]
  [ ! -s "${LOG}" ]
}

@test "--dry-run prints the plan with the URL and Host and sends nothing" {
  run bash "${SCRIPT}" --base-url http://127.0.0.1:9 --host svc-backend --dry-run
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"http://127.0.0.1:9/api/v1/items"* ]]
  [[ "${output}" == *"Host: svc-backend"* ]]
  [ ! -s "${LOG}" ]
}

@test "a curl failure fails the check with curl's exit code and message, not HTTP 000" {
  cat >"${B}/curl" <<'STUB'
#!/usr/bin/env bash
echo "curl: (7) couldn't connect" >&2
exit 7
STUB
  chmod +x "${B}/curl"
  run bash "${SCRIPT}" --base-url http://127.0.0.1:9
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"curl exit 7: couldn't connect"* ]]
  [[ "${output}" != *"got 000"* ]]
}

@test "a create response without a usable id fails the run and sends no GET or DELETE of an id" {
  for body in '{"id":null}' '{}' '{"id":"../x"}' '{"id":"a/b"}' '{"id":true}' 'not json'; do
    : >"${LOG}"
    # shellcheck disable=SC2016 # the stub's text, expanded when the stub runs
    printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "$LOG"\ncase "$*" in *"-X POST"*/echo) printf "{\\"text\\":\\"smoke\\"}\\n201";; *"-X POST"*/items) printf "%%s\\n201" %q;; *) printf "{}\\n200";; esac\n' "${body}" >"${B}/curl"
    run bash "${SCRIPT}" --base-url http://127.0.0.1:9
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"no usable id in the response"* ]]
    if grep -q -e '-X DELETE' -e 'items/[^ ]' "${LOG}"; then
      echo "unexpected request for ${body}"
      false
    fi
  done
}

@test "an integer or UUID id is used" {
  item_stub
  sed -i 's/abc-7/3f2b9c1e-0000-4000-8000-000000000001/g' "${B}/curl"
  run bash "${SCRIPT}" --base-url http://127.0.0.1:9
  [ "${status}" -eq 0 ]
  grep -q -- '-X DELETE .*/items/3f2b9c1e-0000-4000-8000-000000000001$' "${LOG}"
}

@test "--dry-run with --header-file prints the plan and never the file's contents" {
  printf 'X-Fake: fake-secret-value\n' >"${BATS_TEST_TMPDIR}/h"
  run bash "${SCRIPT}" --base-url https://pr.example.org --header-file "${BATS_TEST_TMPDIR}/h" --dry-run
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"/api/v1/items"* ]]
  [[ "${output}" != *fake-secret-value* ]]
}

@test "--help prints the usage on stdout and exits 0 with no curl and no python3 on PATH" {
  stubs_init
  stubs_path_without curl python3
  run --separate-stderr bash "${SCRIPT}" --help
  [ "${status}" -eq 0 ]
  [[ "${output}" == "Usage: smoke-test.sh [options]"* ]]
  [ -z "${stderr}" ]
}

@test "without curl it stops with the missing-command message and exit 127" {
  stubs_init
  stubs_path_without curl
  run -127 bash "${SCRIPT}" --base-url http://127.0.0.1:9
  [[ "${output}" == *"missing required command(s): curl"* ]]
}

@test "without python3 a live run stops with exit 127 before any request; a dry run still works" {
  stubs_init
  stub curl 'printf "{}\n200"'
  stubs_path_without python3
  run -127 bash "${SCRIPT}" --base-url http://127.0.0.1:9
  [[ "${output}" == *"missing required command(s): python3"* ]]
  run ! grep -q '^curl' "${STUB_LOG}"
  run bash "${SCRIPT}" --base-url http://127.0.0.1:9 --dry-run
  [ "${status}" -eq 0 ]
}

@test "every request carries --connect-timeout equal to --timeout (default 10), and --max-time" {
  run bash "${SCRIPT}" --base-url http://127.0.0.1:9
  calls="$(grep -c -- '%{http_code}' "${LOG}")"
  [ "$(grep -c -- '--max-time 10 ' "${LOG}")" -eq "${calls}" ]
  [ "$(grep -c -- '--connect-timeout 10 ' "${LOG}")" -eq "${calls}" ]
  : >"${LOG}"
  run bash "${SCRIPT}" --base-url http://127.0.0.1:9 -t 3
  calls="$(grep -c -- '%{http_code}' "${LOG}")"
  [ "$(grep -c -- '--connect-timeout 3 ' "${LOG}")" -eq "${calls}" ]
}

@test "the report and the banner stay where they were: txt on stdout with the banner, json with the banner on stderr" {
  run --separate-stderr bash "${SCRIPT}" --base-url http://127.0.0.1:9
  [[ "${output}" == *"┏━ smoke-test"* ]]
  [[ "${output}" == *"CHECK"*"STATUS"* ]]
  run --separate-stderr bash "${SCRIPT}" --base-url http://127.0.0.1:9 --format json
  [[ "${output}" == "{"* ]]
  [[ "${stderr}" == *"┏━ smoke-test"* ]]
}

@test "failing checks and an unreachable server exit 1 with no ERR-trap report" {
  run bash "${SCRIPT}" --base-url http://127.0.0.1:9
  [ "${status}" -eq 1 ]
  [[ "${output}" != *"failed at smoke-test"* ]]
  printf '#!/usr/bin/env bash\nexit 7\n' >"${B}/curl"
  run bash "${SCRIPT}" --base-url http://127.0.0.1:9
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"curl exit 7"* ]]
  [[ "${output}" != *"failed at smoke-test"* ]]
}

@test "an unwritable --out is reported by the ERR trap with file, line, command and code, and no header value" {
  printf 'CF-Access-Client-Secret: SENTINEL-header-value\n' >"${BATS_TEST_TMPDIR}/h"
  run bash "${SCRIPT}" --base-url http://127.0.0.1:9 --header-file "${BATS_TEST_TMPDIR}/h" --out "${BATS_TEST_TMPDIR}/no/dir/report"
  [ "${status}" -eq 1 ]
  [[ "${output}" =~ failed\ at\ smoke-test:[0-9]+\ \(exit\ 1\):\ printf ]]
  [[ "${output}" != *SENTINEL* ]]
}

# GET_ACTION=term sends TERM to the running smoke-test.sh (the stop between create and delete).
item_server() {
  cat >"${B}/curl" <<'STUB'
#!/usr/bin/env bash
args="$*"; printf '%s\n' "${args//$'\n'/ }" >> "$LOG.args"
method=GET; url=""
while [ $# -gt 0 ]; do
  case "$1" in -X) method="$2"; shift 2 ;; -H|-d|--connect-timeout|--max-time|-o|-w) shift 2 ;; -*) shift ;; *) url="$1"; shift ;; esac
done
path="${url#http://127.0.0.1:9}"
printf '%s %s\n' "$method" "$path" >> "$LOG"
case "$method $path" in
  "POST /api/v1/items") printf '%s\n%s' "${CREATE_BODY-{\"id\":7,\"name\":\"smoke-item\"\}}" "${CREATE_CODE:-201}" ;;
  "GET /api/v1/items/${ITEM_ID:-7}")
    if [ "${GET_ACTION:-}" = term ]; then
      # the script's own process: the topmost ancestor still running smoke-test.sh (its subshells share the command line)
      p=$PPID
      while up="$(awk '{print $4}' "/proc/$p/stat")"; tr '\0' ' ' < "/proc/$up/cmdline" | grep -q 'smoke-test.sh'; do p="$up"; done
      kill -TERM "$p"
    fi
    printf '{"id":"%s"}\n%s' "${ITEM_ID:-7}" "${GET_CODE:-200}" ;;
  "DELETE /api/v1/items/${ITEM_ID:-7}") printf '\n%s' "${DEL_CODE:-204}" ;;
  *) printf '{"text":"smoke"}\n%s' "$([ "$method" = POST ] && echo 201 || echo 200)" ;;
esac
STUB
  chmod +x "${B}/curl"
}

@test "one run sends exactly one POST to /items, and deletes the id that POST returned" {
  item_server
  run bash "${SCRIPT}" --base-url http://127.0.0.1:9
  [ "${status}" -eq 0 ]
  [ "$(grep -c '^POST /api/v1/items$' "${LOG}")" -eq 1 ]
  [ "$(grep -c '^DELETE ' "${LOG}")" -eq 1 ]
  grep -qx 'DELETE /api/v1/items/7' "${LOG}"
  [[ "${output}" == *"item delete"*"PASS"* ]]
}

@test "a failing item get: the normal delete still removes the created item, once, and the run exits 1" {
  item_server
  GET_CODE=500 run bash "${SCRIPT}" --base-url http://127.0.0.1:9
  [ "${status}" -eq 1 ]
  [ "$(grep -c '^POST /api/v1/items$' "${LOG}")" -eq 1 ]
  [ "$(grep -c '^DELETE /api/v1/items/7$' "${LOG}")" -eq 1 ]
}

@test "a TERM between the create and the delete: the cleanup sends one DELETE, for the created id, with the request limits, and the run exits 143" {
  item_server
  GET_ACTION=term run bash "${SCRIPT}" --base-url http://127.0.0.1:9 -t 3
  [ "${status}" -eq 143 ]
  [ "$(grep -e '-X DELETE' "${LOG}.args" | grep -e '--connect-timeout 3' | grep -c -e '--max-time 3 ')" -eq 1 ]
  [ "$(grep -c '^POST /api/v1/items$' "${LOG}")" -eq 1 ]
  [ "$(grep -c '^DELETE ' "${LOG}")" -eq 1 ]
  grep -qx 'DELETE /api/v1/items/7' "${LOG}"
}

@test "a failed create sends no DELETE" {
  item_server
  CREATE_CODE=500 run bash "${SCRIPT}" --base-url http://127.0.0.1:9
  [ "${status}" -eq 1 ]
  [ "$(grep -c '^POST /api/v1/items$' "${LOG}")" -eq 1 ]
  run ! grep -q '^DELETE' "${LOG}"
}

@test "a failed DELETE is a FAIL row and the cleanup tries it once more, not again" {
  item_server
  DEL_CODE=500 run bash "${SCRIPT}" --base-url http://127.0.0.1:9
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"item delete"*"FAIL"* ]]
  [ "$(grep -c '^DELETE /api/v1/items/7$' "${LOG}")" -eq 2 ]
}

@test "a DELETE answered 404 is not sent again by the cleanup" {
  item_server
  DEL_CODE=404 run bash "${SCRIPT}" --base-url http://127.0.0.1:9
  [ "${status}" -eq 1 ]
  [ "$(grep -c '^DELETE ' "${LOG}")" -eq 1 ]
}

# A stand-in curl that decides as curl does: a call goes to the proxy unless its host is in the --noproxy list
# (or the list is *). It logs "direct <list>" or "proxy <list>" and answers the stand-in page.
proxy_curl() {
  cat >"${B}/curl" <<'STUB'
#!/usr/bin/env bash
list="" url=""
while [[ $# -gt 0 ]]; do
  case "$1" in --noproxy) list="$2"; shift ;; http*) url="$1" ;; esac
  shift
done
host="${url#*://}"; host="${host%%[:/]*}"
route=proxy
[[ "$list" == "*" || ",$list," == *",$host,"* ]] && route=direct
echo "$route $list" >> "$LOG"
printf '{}\n200'
STUB
  chmod +x "${B}/curl"
}

@test "behind a proxy a local base URL goes direct, with no no_proxy the list has no trailing comma" {
  proxy_curl
  run env -u no_proxy -u NO_PROXY http_proxy=http://127.0.0.1:9 bash "${SCRIPT}" --base-url http://127.0.0.1:9
  [ "${status}" -eq 1 ]
  [ -s "${LOG}" ]
  run ! grep -v '^direct 127.0.0.1,localhost,::1$' "${LOG}"
}

@test "no_proxy is appended to the list, and NO_PROXY is read when no_proxy is unset" {
  proxy_curl
  run env -u NO_PROXY no_proxy=.corp.example http_proxy=http://127.0.0.1:9 bash "${SCRIPT}" --base-url http://127.0.0.1:9
  [ "${status}" -eq 1 ]
  run ! grep -v '^direct 127.0.0.1,localhost,::1,.corp.example$' "${LOG}"
  : >"${LOG}"
  run env -u no_proxy NO_PROXY=other.example http_proxy=http://127.0.0.1:9 bash "${SCRIPT}" --base-url http://127.0.0.1:9
  [ "${status}" -eq 1 ]
  run ! grep -v '^direct 127.0.0.1,localhost,::1,other.example$' "${LOG}"
  : >"${LOG}"
  run env no_proxy=a.example NO_PROXY=b.example http_proxy=http://127.0.0.1:9 bash "${SCRIPT}" --base-url http://127.0.0.1:9
  [ "${status}" -eq 1 ]
  run ! grep -v '^direct 127.0.0.1,localhost,::1,a.example$' "${LOG}"
}

@test "a public base URL keeps the proxy" {
  proxy_curl
  run env -u no_proxy -u NO_PROXY http_proxy=http://127.0.0.1:9 bash "${SCRIPT}" --base-url https://example.test
  [ "${status}" -eq 1 ]
  [ -s "${LOG}" ]
  run ! grep -v '^proxy ' "${LOG}"
}

@test "no_proxy='*' (or NO_PROXY='*') alone is passed as * so every host goes direct" {
  proxy_curl
  run env -u NO_PROXY no_proxy='*' http_proxy=http://127.0.0.1:9 bash "${SCRIPT}" --base-url https://example.test
  [ "${status}" -eq 1 ]
  [ -s "${LOG}" ]
  run ! grep -v '^direct [*]$' "${LOG}"
  : >"${LOG}"
  run env -u no_proxy NO_PROXY='*' http_proxy=http://127.0.0.1:9 bash "${SCRIPT}" --base-url https://example.test
  run ! grep -v '^direct [*]$' "${LOG}"
  [ -s "${LOG}" ]
}
