#!/usr/bin/env bash
# your-service-name — adaptable service template (see wiki/getting-started.md)
# ===========================================================================
# smoke-test.sh — synthetic end-to-end checks against the running stack
# ===========================================================================
# Purpose
#   Exercise the live HTTP surface the way a real client would and report a
#   pass/fail per check — the "did it actually deploy and is it serving?" gate.
#   Runs against any base URL: a port-forward (default http://localhost:8000),
#   the ingress host, or wherever you point --base-url.
#
# Checks (backend API)
#   GET  /health            → 200, live
#   GET  /healthz           → 200, ok
#   POST /echo              → 201, echoes the text back
#   GET  /echo/history      → 200, JSON array
#   GET  /items             → 200, JSON array
#   POST /items → GET /items/{id} → DELETE /items/{id}   (full round-trip)
#                           creates ONE item (named "smoke-item") and removes it, even when a
#                           later check fails or the run is stopped
#
# Exit codes: 0 every check passed; 1 a check failed or a bad option; 2 unknown --format;
#   127 curl (or python3) missing; 130 / 143 / 129 stopped by INT / TERM / HUP once the item
#   exists (the cleanup hook deletes it first)
#
# Output
#   text (default), --format json, or --format junit (for CI test reports).
#   --out FILE writes the report there; exit code is non-zero on any failure.
#
# Inputs (flags)
#   -b, --base-url URL      base URL to test (default: http://localhost:8000)
#       --host NAME         send "Host: NAME" on every request (a port-forward reaches the backend
#                           as 127.0.0.1, which its ALLOWED_HOSTS refuses; send the Service name)
#       --header-file FILE  send each "Name: value" line of FILE as a header (curl -H @FILE), for
#                           secrets such as a Cloudflare Access service token: they stay off the
#                           command line and out of the output, --dry-run's included
#       --format txt|json|junit   report format (default: txt)
#       --out FILE          write the report to FILE (in addition to stdout)
#   -k, --insecure          allow insecure TLS (self-signed local certs)
#   -t, --timeout SECS      per-request limit, for the connect and for the whole request (default: 10)
#   -p, --path prefix       base path prefix (e.g. /api/v1)   (default: /api/v1)
#       --dry-run           print the checks, hit nothing
#   -h, --help
# ===========================================================================
if [ -z "${BASH_VERSION:-}" ]; then exec bash "$0" "$@"; fi
set -Eeuo pipefail
set -o errtrace

# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
: "${C_RED?set by lib/common.sh}" "${C_GREEN?set by lib/common.sh}" "${C_BLD?set by lib/common.sh}" "${C_RST?set by lib/common.sh}"
trap 'lib_err_trap "smoke-test" "${LINENO}" "${BASH_COMMAND}" "$?"' ERR

# ---- Defaults ---------------------------------------------------------------
BASE_URL="http://localhost:8000"
FORMAT="txt"
OUT_FILE=""
INSECURE="false"
TIMEOUT_SECONDS="10"
PREFIX="/api/v1"
HOST_HEADER=""
HEADER_FILE=""
DRY_RUN="${DRY_RUN:-false}"

# Results accumulators
declare -a R_NAME=() R_STATUS=() R_OK=() R_DETAIL=()
PASS=0; FAIL=0
CREATED_ID=""     # the item this run created, until a DELETE for it has answered 204 or 404

print_usage() {
  cat <<'EOF'
Usage: smoke-test.sh [options]

Options:
  -b, --base-url URL      base URL to test (default: http://localhost:8000)
      --host NAME         send "Host: NAME" on every request (a port-forward reaches the backend
                          as 127.0.0.1, which its ALLOWED_HOSTS refuses; send the Service name)
      --header-file FILE  send each "Name: value" line of FILE as a header (curl -H @FILE);
                          for secrets, which then stay off the command line and out of the output
      --format txt|json|junit   report format (default: txt)
      --out FILE          write the report to FILE (in addition to stdout)
  -k, --insecure          allow insecure TLS (self-signed local certs)
  -t, --timeout SECS      per-request limit, for the connect and for the whole request (default: 10)
  -p, --path prefix       base path prefix (default: /api/v1)
      --dry-run           print the checks, hit nothing
  -h, --help            show this help

Examples:
  ./scripts/port-forward.sh --only backend &    # in one terminal
  ./scripts/smoke-test.sh --base-url http://localhost:8000

  # through a port-forward to a cluster whose backend checks the Host header
  ./scripts/smoke-test.sh --base-url http://127.0.0.1:8000 --host <release>-backend

  # CI: emit a JUnit report
  ./scripts/smoke-test.sh --format junit --out smoke.xml http://my-ingress
EOF
}

# ---- Flags ------------------------------------------------------------------
while [[ $# -gt 0 ]]; do
  case "$1" in
    -b|--base-url)   BASE_URL="$2"; shift 2 ;;
    --host)          HOST_HEADER="$2"; shift 2 ;;
    --header-file)   HEADER_FILE="$2"; shift 2 ;;
    --format)        FORMAT="$2"; shift 2 ;;
    --out)           OUT_FILE="$2"; shift 2 ;;
    -k|--insecure)   INSECURE="true"; shift ;;
    -t|--timeout)    TIMEOUT_SECONDS="$2"; shift 2 ;;
    -p|--path)       PREFIX="$2"; shift 2 ;;
    --dry-run)       DRY_RUN="true"; shift ;;
    -h|--help)       print_usage; exit 0 ;;
    *) die "Unknown option: $1 (try --help)" ;;
  esac
done

case "${FORMAT}" in txt|json|junit) ;; *) LIB_EXIT=2 die "unknown --format ${FORMAT} (use txt|json|junit)" ;; esac

BASE_URL="${BASE_URL%/}"   # strip trailing slash
# No -f: we inspect status codes ourselves, so a 4xx/5xx must not abort curl.
# --noproxy replaces no_proxy, so this machine's names come first and the user's list follows.
user="${no_proxy:-${NO_PROXY:-}}"
np="127.0.0.1,localhost,::1${user:+,${user}}"; [[ "${user}" != '*' ]] || np='*'
CURL_OPTS=(-sS --noproxy "${np}" --max-time "${TIMEOUT_SECONDS}" -o - -w $'\n%{http_code}')
# A dry run prints CURL_OPTS and sends nothing, so it shows no connect limit.
[ "${DRY_RUN}" = "true" ] || CURL_OPTS+=(--connect-timeout "${TIMEOUT_SECONDS}")
[ "${INSECURE}" = "true" ] && CURL_OPTS+=(-k)
[ -n "${HOST_HEADER}" ] && CURL_OPTS+=(-H "Host: ${HOST_HEADER}")
if [ -n "${HEADER_FILE}" ]; then
  [ -r "${HEADER_FILE}" ] || die "--header-file ${HEADER_FILE} is not a readable file"
  CURL_OPTS+=(-H "@${HEADER_FILE}")
fi

# One request. Sets API_BODY and API_STATUS (no subshell, so the caller can read them). A curl
# failure gives API_STATUS "-" and API_ERR "curl exit N: <curl's message>", never a fake HTTP code.
api() {                           # $1 method  $2 path  [$3 data]
  local method="$1" path="$2" data="${3:-}" out rc=0 err_file msg
  API_BODY=""; API_STATUS=""; API_ERR=""
  if [ "${DRY_RUN}" = "true" ]; then
    printf '    ⇢ curl %s -X %s %s%s\n' "${CURL_OPTS[*]}" "${method}" "${BASE_URL}${path}" \
      "${data:+ -d ${data}}"
    return 0
  fi
  err_file="$(mktemp)"
  if [ -n "${data}" ]; then
    out="$(curl "${CURL_OPTS[@]}" -X "${method}" \
            -H 'Content-Type: application/json' -d "${data}" "${BASE_URL}${path}" 2>"${err_file}")" || rc=$?
  else
    out="$(curl "${CURL_OPTS[@]}" -X "${method}" "${BASE_URL}${path}" 2>"${err_file}")" || rc=$?
  fi
  msg="$(head -c 300 "${err_file}" | tr '\n' ' ')"; rm -f "${err_file}"
  if [ "${rc}" -ne 0 ]; then
    msg="${msg#curl: ("${rc}") }"
    API_STATUS="-"; API_ERR="curl exit ${rc}: ${msg%% }"
    return 0
  fi
  API_STATUS="$(printf '%s' "${out}" | tail -n1)"
  API_BODY="$(printf '%s' "${out}" | sed '$d')"
}

# ---- Escaping for the reports -------------------------------------------------
json_esc() {                      # JSON string content: \ " and every control character
  local s="$1" i ch esc
  s="${s//\\/\\\\}"; s="${s//\"/\\\"}"
  s="${s//$'\n'/\\n}"; s="${s//$'\r'/\\r}"; s="${s//$'\t'/\\t}"
  for i in {1..31}; do
    case "${i}" in 9|10|13) continue ;; esac
    printf -v ch '%b' "\\0$(printf '%03o' "${i}")"; printf -v esc '\\u%04x' "${i}"
    s="${s//"${ch}"/${esc}}"
  done
  printf '%s' "${s}"
}
xml_esc() {                       # XML text/attribute content; XML 1.0 has no control characters
  local s
  s="$(printf '%s' "$1" | tr -d '\000-\010\013\014\016-\037')"
  s="${s//&/"&amp;"}"; s="${s//</"&lt;"}"; s="${s//>/"&gt;"}"; s="${s//\"/"&quot;"}"; s="${s//\'/"&apos;"}"
  printf '%s' "${s}"
}

# ---- Record one check -------------------------------------------------------
# $1 name  $2 method  $3 path  $4 data  $5 expected_status  $6 expected_substr
# Leaves the response body in LAST_BODY.
record() {
  R_NAME+=("$1")
  api "$2" "$3" "$4"
  LAST_BODY="${API_BODY}"
  local status="${API_STATUS}" body="${API_BODY}"
  local ok="PASS" detail="status ${status}"
  if [ -n "${API_ERR}" ]; then
    ok="FAIL"; detail="${API_ERR}"
  elif [ "${status}" != "$5" ]; then
    ok="FAIL"; detail="expected ${5}, got ${status}; ${body:0:120}"
  elif [ -n "$6" ] && [[ "${body}" != *"$6"* ]]; then
    ok="FAIL"; detail="status ${status}, body missing '${6}'; ${body:0:120}"
  fi
  R_STATUS+=("${status}")
  R_OK+=("${ok}")
  R_DETAIL+=("${detail}")
  [[ "${ok}" == "PASS" ]] && PASS=$((PASS+1)) || FAIL=$((FAIL+1))
}

# Cleanup hook: the created item is removed whatever happens after the create. It runs once
# (exit_hook_add), in a subshell, with the CURL_OPTS limits, and never changes the exit status.
# shellcheck disable=SC2329  # runs through exit_hook_add
smoke_cleanup() {
  [ -n "${CREATED_ID}" ] || return 0
  api DELETE "${PREFIX}/items/${CREATED_ID}" "" || true
}

# ---- The checks -------------------------------------------------------------
run_checks() {
  # Dry-run: preview the requests we *would* send, then stop (no pass/fail).
  if [ "${DRY_RUN}" = "true" ]; then
    log_info "planned requests against ${BASE_URL}${PREFIX}${HOST_HEADER:+ (Host: ${HOST_HEADER})} (dry-run — nothing will be sent):"
    api GET  "${PREFIX}/health"      ""
    api GET  "${PREFIX}/healthz"     ""
    api POST "${PREFIX}/echo"        '{"text":"smoke"}'
    api GET  "${PREFIX}/echo/history" ""
    api GET  "${PREFIX}/items"       ""
    api POST "${PREFIX}/items"       '{"name":"smoke-item","description":"ci smoke","is_active":true}'
    exit 0
  fi
  local p="${PREFIX}"
  record "health (live)"      GET  "${p}/health"     "" 200 ""
  record "healthz (always ok)" GET "${p}/healthz"    "" 200 ""
  record "echo roundtrip"     POST "${p}/echo"       '{"text":"smoke"}' 201 "smoke"
  record "echo history"       GET  "${p}/echo/history" "" 200 ""
  record "items list"         GET  "${p}/items"      "" 200 ""
  # items round-trip: create → read back → delete
  record "item create"        POST "${p}/items" \
    '{"name":"smoke-item","description":"ci smoke","is_active":true}' 201 ""
  # If create succeeded, walk the returned id; otherwise skip the follow-ups.
  if [ "${R_OK[-1]}" = "PASS" ]; then
    local id
    # Only a string or integer id of [A-Za-z0-9_-] is used in a path (the backend's id is a UUID).
    id="$(printf '%s' "${LAST_BODY}" | python3 -c 'import sys,json,re
try:
    i=json.load(sys.stdin)["id"]
    if type(i) in (str,int) and re.fullmatch(r"[A-Za-z0-9_-]+", str(i)): print(i)
except Exception: pass' 2>/dev/null)"
    if [ -n "${id}" ]; then
      CREATED_ID="${id}"; exit_hook_add smoke_cleanup
      record "item get"        GET  "${p}/items/${id}" "" 200 "${id}"
      record "item delete"     DELETE "${p}/items/${id}" "" 204 ""
      case "${R_STATUS[-1]}" in 204|404) CREATED_ID="" ;; esac
    else
      R_NAME+=("item create id"); R_STATUS+=("-"); R_OK+=("FAIL")
      R_DETAIL+=("item create: no usable id in the response"); FAIL=$((FAIL+1))
    fi
  fi
}

# ---- Reports ----------------------------------------------------------------
report_txt() {
  printf '%s%-30s %-8s %-8s %s%s\n' "${C_BLD}" "CHECK" "STATUS" "RESULT" "DETAIL" "${C_RST}"
  local i
  for i in "${!R_NAME[@]}"; do
    local color="${C_GREEN}"; [[ "${R_OK[$i]}" == "FAIL" ]] && color="${C_RED}"
    printf '  %-28s %-8s %s%-8s%s %s\n' "${R_NAME[$i]}" "${R_STATUS[$i]}" \
      "${color}" "${R_OK[$i]}" "${C_RST}" "${R_DETAIL[$i]}"
  done
  echo
  log_info "summary: ${PASS} passed, ${FAIL} failed (base: ${BASE_URL}${PREFIX})"
}

report_json() {
  local i first="true"
  printf '{\n  "base_url": "%s",\n  "prefix": "%s",\n  "passed": %d, "failed": %d,\n  "checks": [\n' \
    "$(json_esc "${BASE_URL}")" "$(json_esc "${PREFIX}")" "${PASS}" "${FAIL}"
  for i in "${!R_NAME[@]}"; do
    [[ "${first}" == "true" ]] || printf ',\n'; first="false"
    printf '    {"name": "%s", "status": "%s", "result": "%s", "detail": "%s"}' \
      "$(json_esc "${R_NAME[$i]}")" "$(json_esc "${R_STATUS[$i]}")" "${R_OK[$i]}" "$(json_esc "${R_DETAIL[$i]}")"
  done
  printf '\n  ]\n}\n'
}

report_junit() {
  local i total="${#R_NAME[@]}"
  printf '<?xml version="1.0" encoding="UTF-8"?>\n'
  printf '<testsuite name="smoke-test" tests="%d" failures="%d" errors="0">\n' "${total}" "${FAIL}"
  for i in "${!R_NAME[@]}"; do
    printf '  <testcase name="%s" time="0">\n' "$(xml_esc "${R_NAME[$i]}")"
    if [ "${R_OK[$i]}" = "FAIL" ]; then
      printf '    <failure message="%s">expected status %s</failure>\n' \
        "$(xml_esc "${R_DETAIL[$i]}")" "$(xml_esc "${R_STATUS[$i]}")"
    fi
    printf '  </testcase>\n'
  done
  printf '</testsuite>\n'
}

emit_report() {
  case "${FORMAT}" in
    json)  report_json ;;
    junit) report_junit ;;
    txt)   report_txt ;;
    *)     die "unknown --format ${FORMAT} (use txt|json|junit)" ;;
  esac
}

# ---- Run --------------------------------------------------------------------
# For machine-readable reports, keep stdout pure: banner/logs go to stderr so
# `smoke-test --format junit > report.xml` yields parseable XML/JSON.
if [[ "${FORMAT}" == "json" || "${FORMAT}" == "junit" ]]; then
  lib_banner "smoke-test" "base=${BASE_URL}  prefix=${PREFIX}  format=${FORMAT}" 1>&2
else
  lib_banner "smoke-test" "base=${BASE_URL}  prefix=${PREFIX}  format=${FORMAT}"
fi
need_cmd curl
[ "${DRY_RUN}" = "true" ] || need_cmd python3   # the item round-trip reads the created id with it
run_checks

report="$(emit_report)"
echo "${report}"
[ -n "${OUT_FILE}" ] && { printf '%s\n' "${report}" > "${OUT_FILE}"; log_ok "report written to ${OUT_FILE}"; }

[ "${FAIL}" -eq 0 ] || exit 1
exit 0
