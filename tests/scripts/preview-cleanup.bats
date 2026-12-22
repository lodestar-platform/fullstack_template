#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# preview-cleanup.bats — scripts/ci/preview-cleanup.sh against stub helm and kubectl.
# tests/k8s/test_previews.py runs it on the kind cluster as the preview deployer.
# -----------------------------------------------------------------------------

bats_require_minimum_version 1.5.0

setup() {
  SCRIPT="$(dirname "${BATS_TEST_DIRNAME}")/../scripts/ci/preview-cleanup.sh"
  B="${BATS_TEST_TMPDIR}/bin"
  mkdir -p "${B}"
  export LOG="${BATS_TEST_TMPDIR}/calls.log"
  : >"${LOG}"
  export STUB_DIR="${BATS_TEST_TMPDIR}"
  cat >"${B}/helm" <<'STUB'
#!/usr/bin/env bash
echo "helm $*" >> "$LOG"
gone() { echo "Error: release: not found" >&2; exit 1; }
case "$1" in
  list)
    if [[ " $* " == *" --filter "* ]]; then
      [[ "${STUB_RELIST_RC:-0}" == 0 ]] || { echo "Error: list failed" >&2; exit "$STUB_RELIST_RC"; }
      echo "${STUB_RELIST-${STUB_LIST-[]}}"
    else
      [[ "${STUB_LIST_RC:-0}" == 0 ]] || { echo "Error: list failed" >&2; exit "$STUB_LIST_RC"; }
      echo "${STUB_LIST-[]}"
    fi ;;
  status)
    [[ -z "${STUB_STATUS_ERR-}" ]] || { echo "Error: $STUB_STATUS_ERR" >&2; exit 1; }
    n=0; [[ ! -f "$STUB_DIR/status-n" ]] || n="$(<"$STUB_DIR/status-n")"
    n=$((n + 1)); echo "$n" > "$STUB_DIR/status-n"
    if [[ -n "${STUB_STATUS_SEQ-}" ]]; then
      read -r -a seq <<<"$STUB_STATUS_SEQ"
      v="${seq[$((n - 1))]:-${seq[${#seq[@]} - 1]}}"
      case "$v" in
        there) echo "STATUS: deployed"; exit 0 ;;
        gone) gone ;;
        *) echo "Error: $v" >&2; exit 1 ;;
      esac
    fi
    [[ " ${STUB_GONE-} " != *" $2 "* ]] || gone
    [[ ! -e "$STUB_DIR/uninstalled-$2" ]] || gone
    echo "STATUS: deployed" ;;
  uninstall)
    [[ "${STUB_UNINSTALL_RC:-0}" == 0 ]] || exit "$STUB_UNINSTALL_RC"
    : > "$STUB_DIR/uninstalled-$2" ;;
esac
STUB
  cat >"${B}/kubectl" <<'STUB'
#!/usr/bin/env bash
echo "kubectl $*" >> "$LOG"
empty='{"items":[]}'
case " $* " in
  *" get jobs "*)
    [[ "${STUB_GET_FAIL-}" != jobs ]] || { echo "Error: get failed" >&2; exit 1; }
    [[ "${STUB_GET_RC:-0}" == 0 ]] || { echo "Error: get failed" >&2; exit 1; }
    echo "${STUB_JOBS-$empty}" ;;
  *" get pvc "*)
    [[ "${STUB_GET_FAIL-}" != pvc ]] || { echo "Error: get failed" >&2; exit 1; }
    [[ "${STUB_GET_RC:-0}" == 0 ]] || { echo "Error: get failed" >&2; exit 1; }
    echo "${STUB_PVCS-$empty}" ;;
  *" delete "*)
    [[ " $* " != *" delete ${STUB_DELETE_FAIL:-none} "* ]] || { echo "Error: delete failed" >&2; exit 1; }
    [[ -z "${STUB_DELETE_OUT-}" ]] || echo "$STUB_DELETE_OUT" ;;
esac
STUB
  chmod +x "${B}"/*
  export PATH="${B}:${PATH}"
  export SERVICE_NAME=svc
  unset NAMESPACE OPEN_PRS OPEN_PRS_LISTED_AT PREVIEW_TTL_DAYS
  DAY=86400
  NOW="$(date -u +%s)"
  fresh="$(date -u -d "@$((NOW - DAY / 2))" +%Y-%m-%dT%H:%M:%SZ)"
  old="$(date -u -d "@$((NOW - 8 * DAY))" +%Y-%m-%dT%H:%M:%SZ)"
  export fresh old
}

# Forget the calls and what the stand-in helm remembers (an uninstalled release, the status call count).
reset_stub() {
  [[ -n "${STUB_DIR}" ]] || return 1
  : >"${LOG}"
  rm -f "${STUB_DIR}"/uninstalled-* "${STUB_DIR}/status-n"
}

rel() { printf '{"name":"%s","updated":"%s"}' "$1" "$2"; }

@test "--pr N uninstalls <service>-pr-N in <service>-preview and deletes its kept Jobs and its volume" {
  run bash "${SCRIPT}" --pr 12
  [ "${status}" -eq 0 ]
  grep -qx "helm status svc-pr-12 -n svc-preview" "${LOG}"
  grep -qx "helm uninstall svc-pr-12 -n svc-preview --wait --timeout 5m" "${LOG}"
  grep -qx "kubectl -n svc-preview delete jobs -l app.kubernetes.io/instance=svc-pr-12 --ignore-not-found --timeout 5m" "${LOG}"
  grep -qx "kubectl -n svc-preview-db delete pvc -l app.kubernetes.io/instance=svc-pr-12 --ignore-not-found --timeout 5m" "${LOG}"
  [[ "${output}" == *"Removed the preview svc-pr-12"* ]]
}

@test "--pr N of a preview already gone still deletes what Helm kept, and succeeds" {
  STUB_GONE=svc-pr-12 run bash "${SCRIPT}" --pr 12
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"svc-pr-12: no release in svc-preview"* ]]
  run grep -q "helm uninstall" "${LOG}"
  [ "${status}" -ne 0 ]
  grep -q "delete jobs -l app.kubernetes.io/instance=svc-pr-12" "${LOG}"
}

@test "a release it cannot read (forbidden, unreachable) fails, and nothing is deleted" {
  STUB_STATUS_ERR="secrets is forbidden" run bash "${SCRIPT}" --pr 12
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"cannot read the release svc-pr-12"* ]]
  run grep -q -e uninstall -e delete "${LOG}"
  [ "${status}" -ne 0 ]
}

@test "a failed uninstall fails the run before anything else is deleted" {
  STUB_UNINSTALL_RC=1 run bash "${SCRIPT}" --pr 12
  [ "${status}" -ne 0 ]
  run grep -q "^kubectl" "${LOG}"
  [ "${status}" -ne 0 ]
}

@test "DEPLOY_TIMEOUT and DB_SUFFIX are taken" {
  DEPLOY_TIMEOUT=3m DB_SUFFIX=data run bash "${SCRIPT}" --pr 1
  [ "${status}" -eq 0 ]
  grep -q -- "--wait --timeout 3m" "${LOG}"
  grep -q "kubectl -n svc-preview-data delete pvc .* --timeout 3m" "${LOG}"
  grep -q "kubectl -n svc-preview delete jobs .* --timeout 3m" "${LOG}"
}

@test "HELM_TIMEOUT alone still sets the timeout, with one warning" {
  HELM_TIMEOUT=4m run --separate-stderr bash "${SCRIPT}" --pr 1
  [ "${status}" -eq 0 ]
  grep -q -- "--wait --timeout 4m" "${LOG}"
  [ "${stderr}" = "⚠ HELM_TIMEOUT is deprecated and goes at the next minor release: use DEPLOY_TIMEOUT" ]
}

@test "DEPLOY_TIMEOUT wins over HELM_TIMEOUT, silently" {
  DEPLOY_TIMEOUT=3m HELM_TIMEOUT=4m run --separate-stderr bash "${SCRIPT}" --pr 1
  [ "${status}" -eq 0 ]
  grep -q -- "--wait --timeout 3m" "${LOG}"
  [ -z "${stderr}" ]
}

@test "without either timeout the default is 5m, silently" {
  run --separate-stderr bash "${SCRIPT}" --pr 1
  [ "${status}" -eq 0 ]
  grep -q -- "--wait --timeout 5m" "${LOG}"
  [ -z "${stderr}" ]
}

@test "any namespace but <service>-preview is refused before any call" {
  for ns in svc-dev svc-production kube-system svc-preview-db; do
    NAMESPACE="${ns}" run bash "${SCRIPT}" --pr 1
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"refusing namespace ${ns}"* ]]
  done
  NAMESPACE=svc-preview run bash "${SCRIPT}" --pr 1
  [ "${status}" -eq 0 ]
  [ "$(grep -c '^helm uninstall' "${LOG}")" -eq 1 ]
}

@test "--pr refuses anything but a pull request number, before any call" {
  for pr in 0 007 -1 abc "1 2" "1,2" ""; do
    run bash "${SCRIPT}" --pr "${pr}"
    [ "${status}" -eq 2 ]
  done
  run bash "${SCRIPT}" --pr
  [ "${status}" -eq 2 ]
  [ ! -s "${LOG}" ]
}

@test "missing SERVICE_NAME, a bad TTL and unknown arguments are refused" {
  SERVICE_NAME="" run bash "${SCRIPT}" --pr 1
  [ "${status}" -eq 2 ]
  PREVIEW_TTL_DAYS=1.5 OPEN_PRS=none run bash "${SCRIPT}" --sweep
  [ "${status}" -eq 2 ]
  run bash "${SCRIPT}"
  [ "${status}" -eq 2 ]
  run bash "${SCRIPT}" --all
  [ "${status}" -eq 2 ]
  [ ! -s "${LOG}" ]
}

@test "--sweep refuses an unset or empty OPEN_PRS: none is written as the word none" {
  run bash "${SCRIPT}" --sweep
  [ "${status}" -eq 2 ]
  # shellcheck disable=SC2016 # the backticks are literal text of the message
  [[ "${output}" == *'OPEN_PRS is empty: write `none` when no pull request is open'* ]]
  [ ! -s "${LOG}" ]
  for v in "" " " $',\n\t '; do
    OPEN_PRS="${v}" run bash "${SCRIPT}" --sweep
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"OPEN_PRS is empty"* ]]
  done
  [ ! -s "${LOG}" ]
}

@test "--sweep removes the previews of closed pull requests and keeps the open, fresh ones" {
  STUB_LIST="[$(rel svc-pr-1 "${fresh}"),$(rel svc-pr-2 "${fresh}"),$(rel svc-pr-3 "${fresh}")]" \
    OPEN_PRS="2,3" run bash "${SCRIPT}" --sweep
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"svc-pr-1: pull request 1 is not open"* ]]
  [[ "${output}" == *"svc-pr-2: kept (pull request 2 is open, last deployed 0 days ago)"* ]]
  grep -qx "helm uninstall svc-pr-1 -n svc-preview --wait --timeout 5m" "${LOG}"
  [ "$(grep -c '^helm uninstall' "${LOG}")" -eq 1 ]
  grep -qx "helm list -n svc-preview --deployed --failed --pending --uninstalling --time-format 2006-01-02T15:04:05Z07:00 -o json" "${LOG}"
}

@test "--sweep removes an open pull request's preview older than PREVIEW_TTL_DAYS (default 7)" {
  STUB_LIST="[$(rel svc-pr-2 "${old}"),$(rel svc-pr-3 "${fresh}")]" OPEN_PRS="2 3" run bash "${SCRIPT}" --sweep
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"svc-pr-2: last deployed 8 days ago (PREVIEW_TTL_DAYS 7)"* ]]
  grep -qx "helm uninstall svc-pr-2 -n svc-preview --wait --timeout 5m" "${LOG}"
  [ "$(grep -c '^helm uninstall' "${LOG}")" -eq 1 ]
  : >"${LOG}"
  STUB_LIST="[$(rel svc-pr-2 "${old}")]" OPEN_PRS="2" PREVIEW_TTL_DAYS=9 run bash "${SCRIPT}" --sweep
  [ "${status}" -eq 0 ]
  run grep -q "helm uninstall" "${LOG}"
  [ "${status}" -ne 0 ]
}

@test "--sweep with OPEN_PRS=none removes every preview" {
  STUB_LIST="[$(rel svc-pr-1 "${fresh}"),$(rel svc-pr-2 "${fresh}")]" OPEN_PRS=none run bash "${SCRIPT}" --sweep
  [ "${status}" -eq 0 ]
  [ "$(grep -c '^helm uninstall' "${LOG}")" -eq 2 ]
}

@test "--sweep leaves alone every release that is not <service>-pr-<N>" {
  STUB_LIST="[$(rel svc "${old}"),$(rel svc-pr-x "${old}"),$(rel other-pr-1 "${old}"),$(rel svc-pr-1-db "${old}"),$(rel svcXpr-1 "${old}")]" \
    OPEN_PRS=none run bash "${SCRIPT}" --sweep
  [ "${status}" -eq 0 ]
  for r in svc svc-pr-x other-pr-1 svc-pr-1-db svcXpr-1; do
    [[ "${output}" == *"${r}: not a preview release, left alone"* ]]
  done
  no_delete
}

@test "a dot in the service name is literal in the release pattern" {
  STUB_LIST="[$(rel aXb-pr-1 "${old}")]" SERVICE_NAME=a.b OPEN_PRS=none run bash "${SCRIPT}" --sweep
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"aXb-pr-1: not a preview release, left alone"* ]]
}

@test "a helm list output that is not JSON is an error, and the sweep exits 1" {
  STUB_LIST='not json' OPEN_PRS=none run bash "${SCRIPT}" --sweep
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"::error::"* ]]
  [ "$(grep -c '^helm uninstall' "${LOG}")" -eq 0 ]
}

@test "a jq failure on one preview is an ::error:: naming it, the others are still swept, and the run exits 1" {
  STUB_LIST="[$(rel svc-pr-1 "${fresh}"),{\"name\":\"svc-pr-2\",\"updated\":{}},$(rel svc-pr-3 "${fresh}")]" \
    OPEN_PRS=none run bash "${SCRIPT}" --sweep
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"::error::"*"svc-pr-2"* ]]
  grep -q '^helm uninstall svc-pr-1 ' "${LOG}"
  grep -q '^helm uninstall svc-pr-3 ' "${LOG}"
  run grep -q 'svc-pr-2' "${LOG}"
  [ "${status}" -ne 0 ]
}

@test "a remove that fails does not abort the sweep: the later closed previews are removed, and the run exits 1" {
  STUB_LIST="[$(rel svc-pr-1 "${fresh}"),$(rel svc-pr-2 "${fresh}")]" STUB_UNINSTALL_RC=1 \
    OPEN_PRS=none run bash "${SCRIPT}" --sweep
  [ "${status}" -eq 1 ]
  [ "$(grep -c '^helm uninstall' "${LOG}")" -eq 2 ]
  grep -q '^helm uninstall svc-pr-2 ' "${LOG}"
  [[ "${output}" == *"::error::"*"svc-pr-1"* ]]
  run grep -q 'kubectl .* delete ' "${LOG}"
  [ "${status}" -ne 0 ]
}

@test "a date without -d (non-GNU) falls back to the BSD form" {
  REAL_DATE="$(command -v date)"
  export REAL_DATE
  # shellcheck disable=SC2016 # the stub body is expanded by the stub
  printf '%s\n' '#!/usr/bin/env bash' \
    'echo "date $*" >> "$LOG"' \
    'for a in "$@"; do [[ "$a" != -d ]] || exit 1; done' \
    'for a in "$@"; do [[ "$a" != -j ]] || { echo $(( $("$REAL_DATE" -u +%s) - 43200 )); exit 0; }; done' \
    'exec "$REAL_DATE" "$@"' >"${B}/date"
  chmod +x "${B}/date"
  STUB_LIST="[$(rel svc-pr-1 "${fresh}")]" OPEN_PRS="1" run bash "${SCRIPT}" --sweep
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"svc-pr-1: kept (pull request 1 is open, last deployed 0 days ago)"* ]]
  grep -q '^date -u -j -f %Y-%m-%dT%H:%M:%S%z .*+0000 +%s$' "${LOG}"
}

@test "a date that cannot be read is an ::error:: naming the preview, the sweep goes on, and the run exits 1" {
  STUB_LIST="[$(rel svc-pr-1 "garbage"),$(rel svc-pr-2 "${fresh}")]" OPEN_PRS=none run bash "${SCRIPT}" --sweep
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"::error::"*"svc-pr-1"* ]]
  grep -q '^helm uninstall svc-pr-2 ' "${LOG}"
}

# --- inputs are checked before any call, and what cannot be told is kept ---------------------------

# A PATH with the stand-ins and the plain tools the script needs, minus the tools named in $@.
path_without() {
  local d="${BATS_TEST_TMPDIR}/nb" t skip
  rm -rf "${d:?}"
  mkdir -p "${d}"
  for t in bash env grep sed tail date dirname jq helm kubectl; do
    for skip in "$@"; do [[ "${t}" != "${skip}" ]] || continue 2; done
    ln -s "$(command -v "${t}")" "${d}/${t}"
  done
  echo "${d}"
}

no_delete() { if grep -q -e '^helm uninstall' -e '^kubectl .* delete ' "${LOG}"; then return 1; fi; }

@test "without helm the run stops with exit 127, and nothing is deleted" {
  BASH_BIN="$(command -v bash)"
  p="$(path_without helm)"
  PATH="${p}" run -127 "${BASH_BIN}" "${SCRIPT}" --pr 12
  no_delete
  [[ "${output}" == *"::error::"*"helm"* ]]
  # the stand-ins run on this PATH (kubectl writes to the log), so a delete would show in it
  PATH="${p}" run kubectl get pods
  [ "${status}" -eq 0 ]
  grep -qx "kubectl get pods" "${LOG}"
}

@test "every missing tool is named, jq only for --sweep" {
  BASH_BIN="$(command -v bash)"
  p="$(path_without helm kubectl jq)"
  PATH="${p}" OPEN_PRS=none run -127 "${BASH_BIN}" "${SCRIPT}" --sweep
  [[ "${output}" == *"helm"*"kubectl"*"jq"* ]]
  PATH="${p}" run -127 "${BASH_BIN}" "${SCRIPT}" --pr 12
  [[ "${output}" == *"helm"*"kubectl"* && "${output}" != *"jq"* ]]
  [ ! -s "${LOG}" ]
}

@test "a helm status failure that is not 'release: not found' stops that preview, nothing deleted" {
  for e in 'namespace "svc-preview" not found' 'Kubernetes cluster unreachable: connection refused' 'configmaps not found'; do
    STUB_STATUS_ERR="${e}" run bash "${SCRIPT}" --pr 12
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"cannot read the release svc-pr-12"*"${e}"* ]]
  done
  no_delete
}

@test "OPEN_PRS takes commas, blanks, tabs and line breaks in any mix" {
  STUB_LIST="[$(rel svc-pr-12 "${fresh}"),$(rel svc-pr-13 "${fresh}")]" \
    OPEN_PRS=$'12\n13' run bash "${SCRIPT}" --sweep
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"svc-pr-13: kept"* ]]
  OPEN_PRS=$'12,\t13\n\n 14,' STUB_LIST="[$(rel svc-pr-12 "${fresh}"),$(rel svc-pr-13 "${fresh}"),$(rel svc-pr-14 "${fresh}")]" \
    run bash "${SCRIPT}" --sweep
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"svc-pr-14: kept"* ]]
  no_delete
}

@test "a word of OPEN_PRS that is not a number is refused before any call, and named" {
  for v in "[12,13]" "#12 #13" "12 abc" "012" "0" "-1" "12.5" "none 12" "12 none" "12;13" $'12\r'; do
    OPEN_PRS="${v}" run bash "${SCRIPT}" --sweep
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"::error::"* ]]
  done
  OPEN_PRS="[12,13]" run bash "${SCRIPT}" --sweep
  [[ "${output}" == *"[12"* ]]
  OPEN_PRS="12 #13 abc" run bash "${SCRIPT}" --sweep
  [[ "${output}" == *"#13"* && "${output}" != *"abc"* ]]
  [ ! -s "${LOG}" ]
}

@test "the wrong word is cut to 40 characters and its control characters are replaced" {
  long="$(printf 'x%.0s' {1..60})"
  OPEN_PRS="${long}" run bash "${SCRIPT}" --sweep
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"$(printf 'x%.0s' {1..40})"* ]]
  [[ "${output}" != *"$(printf 'x%.0s' {1..41})"* ]]
  OPEN_PRS=$'a\001b\033c' run bash "${SCRIPT}" --sweep
  [ "${status}" -eq 2 ]
  [[ "${output}" != *$'\001'* && "${output}" != *$'\033'* ]]
  [[ "${output}" == *"a?b?c"* ]]
  [ ! -s "${LOG}" ]
}

@test "a release deployed at or after the time of the list is kept, whatever the list says" {
  recent="$(date -u -d "@$((NOW - 60))" +%Y-%m-%dT%H:%M:%SZ)"
  STUB_LIST="[$(rel svc-pr-1 "${recent}")]" OPEN_PRS=none OPEN_PRS_LISTED_AT=$((NOW - 3600)) run bash "${SCRIPT}" --sweep
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"svc-pr-1: kept (deployed after the list of open pull requests was made)"* ]]
  no_delete
  STUB_LIST="[$(rel svc-pr-1 "${recent}")]" OPEN_PRS=none OPEN_PRS_LISTED_AT=$((NOW - 60)) run bash "${SCRIPT}" --sweep
  [[ "${output}" == *"kept (deployed after"* ]]
  no_delete
  STUB_LIST="[$(rel svc-pr-1 "${recent}")]" OPEN_PRS=2 PREVIEW_TTL_DAYS=0 OPEN_PRS_LISTED_AT=$((NOW - 3600)) run bash "${SCRIPT}" --sweep
  [[ "${output}" == *"kept (deployed after"* ]]
  no_delete
}

@test "a release deployed before the time of the list is judged by the list" {
  STUB_LIST="[$(rel svc-pr-1 "${fresh}")]" OPEN_PRS=none OPEN_PRS_LISTED_AT=$((NOW - 60)) run bash "${SCRIPT}" --sweep
  [ "${status}" -eq 0 ]
  grep -qx "helm uninstall svc-pr-1 -n svc-preview --wait --timeout 5m" "${LOG}"
}

@test "OPEN_PRS_LISTED_AT must be digits only, else exit 2 before any call" {
  for v in abc 12.5 -5 1e3 "" " 5" 0x10 "$(printf '7%.0s' {1..16})"; do
    OPEN_PRS_LISTED_AT="${v}" OPEN_PRS=none run bash "${SCRIPT}" --sweep
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"OPEN_PRS_LISTED_AT"* ]]
  done
  [ ! -s "${LOG}" ]
}

@test "the sweep reads the release again just before the removal, and keeps it when it was deployed again" {
  later="$(date -u -d "@$((NOW - 30))" +%Y-%m-%dT%H:%M:%SZ)"
  STUB_LIST="[$(rel svc-pr-1 "${fresh}")]" STUB_RELIST="[$(rel svc-pr-1 "${later}")]" OPEN_PRS=none run bash "${SCRIPT}" --sweep
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"svc-pr-1: kept (deployed again while the sweep ran)"* ]]
  grep -Fqx 'helm list -n svc-preview --deployed --failed --pending --uninstalling --time-format 2006-01-02T15:04:05Z07:00 -o json --filter ^svc-pr-1$' "${LOG}"
  no_delete
}

@test "the second read of an unchanged release lets the removal go on, after the read" {
  STUB_LIST="[$(rel svc-pr-1 "${fresh}")]" OPEN_PRS=none run bash "${SCRIPT}" --sweep
  [ "${status}" -eq 0 ]
  [ "$(grep -n -m1 -e '--filter' "${LOG}" | cut -d: -f1)" -lt "$(grep -n -m1 '^helm uninstall' "${LOG}" | cut -d: -f1)" ]
  [ "$(grep -c '^helm uninstall' "${LOG}")" -eq 1 ]
}

@test "a second read that fails or is not JSON keeps the release and fails the run" {
  STUB_LIST="[$(rel svc-pr-1 "${fresh}")]" STUB_RELIST_RC=1 OPEN_PRS=none run bash "${SCRIPT}" --sweep
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"::error::"*"svc-pr-1"* ]]
  no_delete
  STUB_LIST="[$(rel svc-pr-1 "${fresh}")]" STUB_RELIST='not json' OPEN_PRS=none run bash "${SCRIPT}" --sweep
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"::error::"*"svc-pr-1"* ]]
  no_delete
}

@test "a release gone at the second read: the Jobs and the volume are still deleted" {
  STUB_LIST="[$(rel svc-pr-1 "${fresh}")]" STUB_RELIST='[]' STUB_GONE=svc-pr-1 OPEN_PRS=none run bash "${SCRIPT}" --sweep
  [ "${status}" -eq 0 ]
  run grep -q '^helm uninstall' "${LOG}"
  [ "${status}" -ne 0 ]
  grep -q 'delete jobs -l app.kubernetes.io/instance=svc-pr-1' "${LOG}"
  grep -q 'delete pvc -l app.kubernetes.io/instance=svc-pr-1' "${LOG}"
}

@test "PREVIEW_TTL_DAYS is decimal: 010 is ten days, 08 is eight, 0 is valid" {
  STUB_LIST="[$(rel svc-pr-2 "${old}")]" OPEN_PRS=2 PREVIEW_TTL_DAYS=010 run bash "${SCRIPT}" --sweep
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"svc-pr-2: kept"* ]]
  no_delete
  STUB_LIST="[$(rel svc-pr-2 "${old}")]" OPEN_PRS=2 PREVIEW_TTL_DAYS=08 run bash "${SCRIPT}" --sweep
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"svc-pr-2: last deployed 8 days ago (PREVIEW_TTL_DAYS 8)"* ]]
  grep -q '^helm uninstall svc-pr-2 ' "${LOG}"
  reset_stub
  STUB_LIST="[$(rel svc-pr-2 "${fresh}")]" OPEN_PRS=2 PREVIEW_TTL_DAYS=0 run bash "${SCRIPT}" --sweep
  [ "${status}" -eq 0 ]
  grep -q '^helm uninstall svc-pr-2 ' "${LOG}"
}

@test "PREVIEW_TTL_DAYS of more than four digits or not digits is refused before any call" {
  for v in 12345 -1 1e2 " 7" 0x10 7d; do
    PREVIEW_TTL_DAYS="${v}" OPEN_PRS=none run bash "${SCRIPT}" --sweep
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"PREVIEW_TTL_DAYS must be a whole number of days"* ]]
  done
  [ ! -s "${LOG}" ]
}

@test "an empty or missing updated is an error like an unreadable date: that preview is kept, the run exits 1" {
  STUB_LIST='[{"name":"svc-pr-1","updated":""},{"name":"svc-pr-2"},{"name":"svc-pr-3","updated":null},'"$(rel svc-pr-4 "${fresh}")]" \
    OPEN_PRS=none run bash "${SCRIPT}" --sweep
  [ "${status}" -eq 1 ]
  out="${output}"
  for n in 1 2 3; do
    [[ "${out}" == *"::error::svc-pr-${n}: cannot read its last deploy time"* ]]
    run grep -q "svc-pr-${n}" "${LOG}"
    [ "${status}" -ne 0 ]
  done
  grep -q '^helm uninstall svc-pr-4 ' "${LOG}"
}

@test "a release that was not listed a moment ago but that helm status finds is kept, and the run fails" {
  for relist in '[]' '{}'; do
    : >"${LOG}"
    STUB_LIST="[$(rel svc-pr-1 "${fresh}")]" STUB_RELIST="${relist}" OPEN_PRS=none run bash "${SCRIPT}" --sweep
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"::error::"*"svc-pr-1"* ]]
    no_delete
  done
}

@test "a deploy time that is not a plain date is an error, the preview is kept" {
  for t in "-" now yesterday "@0" "2026-12-18" "2026-12-18 10:00:00" "2026-12-18T10:00:00" ""; do
    : >"${LOG}"
    STUB_LIST="[$(rel svc-pr-1 "${t}")]" OPEN_PRS=none run bash "${SCRIPT}" --sweep
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"::error::svc-pr-1: cannot read its last deploy time"* ]]
    no_delete
  done
  STUB_LIST="[$(rel svc-pr-1 "2026-12-18T10:00:00.123456+01:00")]" OPEN_PRS=none OPEN_PRS_LISTED_AT=1 run bash "${SCRIPT}" --sweep
  [ "${status}" -eq 0 ]
}

@test "a second read that prints nothing is a failed read, not a new deploy" {
  for relist in "" "   "; do
    : >"${LOG}"
    STUB_LIST="[$(rel svc-pr-1 "${fresh}")]" STUB_RELIST="${relist}" OPEN_PRS=none run bash "${SCRIPT}" --sweep
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"::error::"*"svc-pr-1"* ]]
    [[ "${output}" != *"deployed again"* ]]
    no_delete
  done
}

@test "OPEN_PRS_LISTED_AT more than five minutes ahead is refused, a small skew is not" {
  OPEN_PRS_LISTED_AT=$((NOW + 600)) OPEN_PRS=none run bash "${SCRIPT}" --sweep
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"OPEN_PRS_LISTED_AT"*"future"* ]]
  [ ! -s "${LOG}" ]
  STUB_LIST="[$(rel svc-pr-1 "${fresh}")]" OPEN_PRS_LISTED_AT=$((NOW + 100)) OPEN_PRS=none run bash "${SCRIPT}" --sweep
  [ "${status}" -eq 0 ]
}

# --- the shared library, the usage, and the exit codes ------------------------------------------

@test "-h and --help print the usage with --sweep and its variables, exit 0, and call nothing" {
  for h in -h --help; do
    SERVICE_NAME="" run --separate-stderr bash "${SCRIPT}" "${h}"
    [ "${status}" -eq 0 ]
    for word in "--pr N" "--sweep" OPEN_PRS OPEN_PRS_LISTED_AT PREVIEW_TTL_DAYS DEPLOY_TIMEOUT; do
      [[ "${output}" == *"${word}"* ]]
    done
    [ -z "${stderr}" ]
  done
  [ ! -s "${LOG}" ]
}

@test "wrong use prints the usage on stderr, exits 2, and calls nothing" {
  for args in "--all" "--sweep extra" "-x"; do
    # shellcheck disable=SC2086 # the words are the arguments
    OPEN_PRS=none run --separate-stderr bash "${SCRIPT}" ${args}
    [ "${status}" -eq 2 ]
    [ -z "${output}" ]
    [[ "${stderr}" == *"usage: preview-cleanup.sh"*"--sweep"* ]]
  done
  [ ! -s "${LOG}" ]
}

@test "a failure nobody expected is named by the library's error reporter" {
  printf '#!/bin/sh\nexit 3\n' >"${B}/date"
  chmod +x "${B}/date"
  LIB_TS=0 NO_COLOR=1 OPEN_PRS=none run bash "${SCRIPT}" --sweep
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"failed at preview-cleanup:"*"(exit 3)"* ]]
  no_delete
}

@test "every refusal exits 2 before the first call and prints no pass line" {
  cases=("SERVICE_NAME=|--pr 1" "NAMESPACE=svc-dev|--pr 1" "OPEN_PRS=none PREVIEW_TTL_DAYS=x|--sweep" "X=|--pr 0"
    "X=|--sweep" "OPEN_PRS=a|--sweep" "OPEN_PRS=none OPEN_PRS_LISTED_AT=x|--sweep"
    "OPEN_PRS=none OPEN_PRS_LISTED_AT=99999999999|--sweep")
  for c in "${cases[@]}"; do
    # shellcheck disable=SC2086 # the words are env assignments and arguments
    run env ${c%%|*} bash "${SCRIPT}" ${c#*|}
    [ "${status}" -eq 2 ]
    [[ "${output}" != *"Removed"* && "${output}" != *"kept"* ]]
  done
  [ ! -s "${LOG}" ]
}

@test "a release helm cannot read stops that preview of a sweep before any delete, with no pass line" {
  STUB_LIST="[$(rel svc-pr-1 "${fresh}")]" STUB_STATUS_ERR="connection refused" OPEN_PRS=none run bash "${SCRIPT}" --sweep
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"::error::svc-pr-1"* && "${output}" != *"Removed"* ]]
  no_delete
}

# --- a new deploy during the removal -----------------------------------------------------------------

@test "a release that is there again after the uninstall keeps the Jobs and the volume: a warning and exit 0" {
  STUB_STATUS_SEQ="there there" run --separate-stderr bash "${SCRIPT}" --pr 12
  [ "${status}" -eq 0 ]
  err="${stderr}" out="${output}"
  grep -q '^helm uninstall svc-pr-12 ' "${LOG}"
  no_kubectl_delete
  [[ "${err}" == *"::warning::svc-pr-12: the release is there again"*"its Jobs and its volume stay"* ]]
  [[ "${out}" != *"Removed the preview"* ]]
}

@test "a release that is there again before the volume goes keeps the volume, after the Jobs went" {
  STUB_STATUS_SEQ="there gone there" run --separate-stderr bash "${SCRIPT}" --pr 12
  [ "${status}" -eq 0 ]
  err="${stderr}"
  grep -q 'delete jobs -l app.kubernetes.io/instance=svc-pr-12' "${LOG}"
  run grep -q 'delete pvc' "${LOG}"
  [ "${status}" -ne 0 ]
  [[ "${err}" == *"::warning::svc-pr-12: the release is there again"*"its volume stay"* ]]
}

@test "helm is asked after the uninstall and again before the volume, in that order" {
  run bash "${SCRIPT}" --pr 12
  [ "${status}" -eq 0 ]
  mapfile -t calls < <(cut -d' ' -f1-2 "${LOG}")
  [ "${calls[*]}" = "helm status helm uninstall helm status kubectl -n helm status kubectl -n" ]
  grep -n '' "${LOG}" | grep -q ':kubectl -n svc-preview delete jobs'
  [ "$(grep -n 'delete pvc' "${LOG}" | cut -d: -f1)" -gt "$(grep -n 'delete jobs' "${LOG}" | cut -d: -f1)" ]
}

@test "when helm cannot answer after the uninstall nothing more is deleted, and the preview fails" {
  STUB_STATUS_SEQ="there connection-refused" run bash "${SCRIPT}" --pr 12
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"::error::svc-pr-12: the check after the uninstall failed"*"connection-refused"* ]]
  no_kubectl_delete
}

@test "when helm cannot answer before the volume goes the volume stays, and the preview fails" {
  STUB_STATUS_SEQ="there gone connection-refused" run bash "${SCRIPT}" --pr 12
  [ "${status}" -eq 1 ]
  out="${output}"
  grep -q 'delete jobs' "${LOG}"
  run grep -q 'delete pvc' "${LOG}"
  [ "${status}" -ne 0 ]
  [[ "${out}" == *"::error::svc-pr-12: the check before the volume failed"* ]]
}

@test "in a sweep a preview that is there again counts as done, and one that cannot be asked as failed" {
  STUB_LIST="[$(rel svc-pr-1 "${fresh}")]" STUB_STATUS_SEQ="there there" OPEN_PRS=none run bash "${SCRIPT}" --sweep
  [ "${status}" -eq 0 ]
  no_kubectl_delete
  reset_stub
  STUB_LIST="[$(rel svc-pr-1 "${fresh}")]" STUB_STATUS_SEQ="there boom" OPEN_PRS=none run bash "${SCRIPT}" --sweep
  [ "${status}" -eq 1 ]
  no_kubectl_delete
}

# --- Jobs and volumes left behind by an earlier removal ---------------------------------------------

obj() { printf '{"metadata":{"name":"%s","labels":{"app.kubernetes.io/instance":"%s"},"creationTimestamp":"%s"}}' "$1" "$2" "$3"; }
items() {
  local IFS=,
  printf '{"items":[%s]}' "$*"
}
no_kubectl_delete() { if grep -q 'kubectl .* delete ' "${LOG}"; then return 1; fi; }

@test "a sweep removes the Jobs and the volume of a closed pull request that has no release any more" {
  STUB_JOBS="$(items "$(obj j1 svc-pr-5 "${old}")")" STUB_PVCS="$(items "$(obj data-0 svc-pr-5 "${old}")")" \
    STUB_GONE=svc-pr-5 STUB_LIST='[]' OPEN_PRS=2 run bash "${SCRIPT}" --sweep
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"svc-pr-5: Jobs or volume left without a release (pull request 5 is not open)"* ]]
  grep -qx "helm status svc-pr-5 -n svc-preview" "${LOG}"
  grep -qx "kubectl -n svc-preview delete jobs -l app.kubernetes.io/instance=svc-pr-5 --ignore-not-found --timeout 5m" "${LOG}"
  grep -qx "kubectl -n svc-preview-db delete pvc -l app.kubernetes.io/instance=svc-pr-5 --ignore-not-found --timeout 5m" "${LOG}"
  run grep -q 'helm uninstall' "${LOG}"
  [ "${status}" -ne 0 ]
}

@test "the Jobs and the claims are read before the list of releases" {
  STUB_LIST='[]' OPEN_PRS=none run bash "${SCRIPT}" --sweep
  [ "${status}" -eq 0 ]
  grep -qx "kubectl -n svc-preview get jobs -l app.kubernetes.io/instance -o json" "${LOG}"
  grep -qx "kubectl -n svc-preview-db get pvc -l app.kubernetes.io/instance -o json" "${LOG}"
  [ "$(grep -n 'get pvc' "${LOG}" | cut -d: -f1)" -lt "$(grep -n '^helm list' "${LOG}" | head -1 | cut -d: -f1)" ]
}

@test "leftovers of a pull request that is open, or newer than the list, or with a release, are kept" {
  recent="$(date -u -d "@$((NOW - 60))" +%Y-%m-%dT%H:%M:%SZ)"
  STUB_JOBS="$(items "$(obj j1 svc-pr-2 "${old}")" "$(obj j3 svc-pr-3 "${recent}")" "$(obj j4 svc-pr-4 "${old}")")" \
    STUB_LIST="[$(rel svc-pr-4 "${fresh}")]" OPEN_PRS="2 4" OPEN_PRS_LISTED_AT=$((NOW - 3600)) run bash "${SCRIPT}" --sweep
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"svc-pr-2: Jobs or volume without a release, kept (pull request 2 is open)"* ]]
  [[ "${output}" == *"svc-pr-3: Jobs or volume without a release, kept (made after the list"* ]]
  no_delete
}

@test "a leftover whose release helm finds when asked again is kept" {
  STUB_JOBS="$(items "$(obj j1 svc-pr-5 "${old}")")" STUB_LIST='[]' STUB_STATUS_SEQ="there" OPEN_PRS=none run bash "${SCRIPT}" --sweep
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"svc-pr-5: kept (a release exists now)"* ]]
  no_delete
}

@test "a leftover read that fails ends that part with exit 1 and deletes nothing, the releases are still swept" {
  STUB_GET_RC=1 STUB_LIST="[$(rel svc-pr-1 "${fresh}")]" OPEN_PRS=none run bash "${SCRIPT}" --sweep
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"::error::cannot read the Jobs of svc-preview"* ]]
  grep -q '^helm uninstall svc-pr-1 ' "${LOG}"
  [[ "${output}" == *"the sweep failed for: leftovers"* ]]
  reset_stub
  STUB_JOBS='not json' STUB_LIST='[]' OPEN_PRS=none run bash "${SCRIPT}" --sweep
  [ "${status}" -eq 1 ]
  no_delete
}

@test "an object whose label is not <service>-pr-<N> is never touched" {
  STUB_JOBS="$(items "$(obj a other-pr-5 "${old}")" "$(obj b svc-pr-x "${old}")" "$(obj c svc-pr-05 "${old}")" "$(obj d svc "${old}")")" \
    STUB_PVCS="$(items "$(obj e svc-pr-1-db "${old}")")" STUB_LIST='[]' OPEN_PRS=none run bash "${SCRIPT}" --sweep
  [ "${status}" -eq 0 ]
  no_delete
  run grep -q -e other-pr -e 'pr-x' -e 'pr-05' -e 'svc-pr-1-db' -e 'status' "${LOG}"
  [ "${status}" -ne 0 ]
}

@test "a leftover whose creation time cannot be read is kept and fails the run" {
  STUB_JOBS="$(items "$(obj j1 svc-pr-5 "garbage")")" STUB_LIST='[]' OPEN_PRS=none run bash "${SCRIPT}" --sweep
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"::error::svc-pr-5: cannot read when its Jobs or volume were made"* ]]
  no_delete
}

@test "a leftover with several objects is judged by its newest one" {
  recent="$(date -u -d "@$((NOW - 60))" +%Y-%m-%dT%H:%M:%SZ)"
  STUB_JOBS="$(items "$(obj j1 svc-pr-5 "${old}")")" STUB_PVCS="$(items "$(obj data-0 svc-pr-5 "${recent}")")" \
    STUB_GONE=svc-pr-5 STUB_LIST='[]' OPEN_PRS=none OPEN_PRS_LISTED_AT=$((NOW - 3600)) run bash "${SCRIPT}" --sweep
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"svc-pr-5: Jobs or volume without a release, kept (made after"* ]]
  no_delete
  reset_stub
  STUB_JOBS="$(items "$(obj j1 svc-pr-5 "${old}")")" STUB_PVCS="$(items "$(obj data-0 svc-pr-5 "${recent}")")" \
    STUB_GONE=svc-pr-5 STUB_LIST='[]' OPEN_PRS=none OPEN_PRS_LISTED_AT=$((NOW)) run bash "${SCRIPT}" --sweep
  [ "${status}" -eq 0 ]
  grep -q 'delete jobs' "${LOG}"
}

# --- the delete steps: timeout, the by-hand commands, and what is said ----------------------------------

@test "every kubectl delete carries --timeout from DEPLOY_TIMEOUT" {
  DEPLOY_TIMEOUT=90s run bash "${SCRIPT}" --pr 12
  [ "${status}" -eq 0 ]
  [ "$(grep -c 'kubectl .* delete ' "${LOG}")" -eq 2 ]
  [ "$(grep -c 'kubectl .* delete .* --timeout 90s$' "${LOG}")" -eq 2 ]
}

@test "a failed uninstall prints one ::error:: line with the step and what is there, then the command that runs the script again" {
  STUB_UNINSTALL_RC=1 run --separate-stderr bash "${SCRIPT}" --pr 12
  [ "${status}" -eq 1 ]
  [ "$(grep -c '^::error::' <<<"${stderr}")" -eq 1 ]
  [[ "${stderr}" == *"::error::svc-pr-12: helm uninstall failed (exit 1); still there: the release, its Jobs and its volume"* ]]
  [[ "${stderr}" == *"::error::svc-pr-12: helm uninstall failed"*$'\n'"If this preview should still go, run it again: SERVICE_NAME=svc scripts/ci/preview-cleanup.sh --pr 12"* ]]
  [[ "${stderr}" != *"delete pvc"* && "${stderr}" != *"delete jobs"* && "${stderr}" != *"helm uninstall svc-pr-12 -n"* ]]
  no_kubectl_delete
}

@test "a failed delete of the Jobs says the Jobs and the volume are still there, and prints the command that runs the script again" {
  STUB_DELETE_FAIL="jobs" run --separate-stderr bash "${SCRIPT}" --pr 12
  [ "${status}" -eq 1 ]
  [ "$(grep -c '^::error::' <<<"${stderr}")" -eq 1 ]
  [[ "${stderr}" == *"::error::svc-pr-12: the delete of the Jobs failed (exit 1); still there: its Jobs and its volume"* ]]
  [[ "${stderr}" != *"helm uninstall svc-pr-12 -n"* && "${stderr}" != *"kubectl -n"* ]]
  [[ "${stderr}" == *"If this preview should still go, run it again: SERVICE_NAME=svc scripts/ci/preview-cleanup.sh --pr 12"* ]]
  run grep -q 'delete pvc' "${LOG}"
  [ "${status}" -ne 0 ]
}

@test "a failed delete of the volume says only the volume is still there" {
  STUB_DELETE_FAIL="pvc" run --separate-stderr bash "${SCRIPT}" --pr 12
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"::error::svc-pr-12: the delete of the volume failed (exit 1); still there: its volume"* ]]
  [[ "${stderr}" == *"If this preview should still go, run it again: SERVICE_NAME=svc scripts/ci/preview-cleanup.sh --pr 12"* ]]
  [[ "${stderr}" != *"delete jobs"* && "${stderr}" != *"kubectl -n"* ]]
}

@test "a helm status that fails prints the step and the command that runs the script again" {
  STUB_STATUS_ERR="connection refused" run --separate-stderr bash "${SCRIPT}" --pr 12
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"::error::svc-pr-12: helm status failed (cannot read the release svc-pr-12 in svc-preview: Error: connection refused); still there: the release, its Jobs and its volume"* ]]
  [[ "${stderr}" == *"If this preview should still go, run it again: SERVICE_NAME=svc scripts/ci/preview-cleanup.sh --pr 12"* ]]
  [[ "${stderr}" != *"helm uninstall svc-pr-12 -n"* ]]
}

@test "the error and the commands hold no value from the environment" {
  for mode in "STUB_UNINSTALL_RC=1" "STUB_DELETE_FAIL=jobs" "STUB_DELETE_FAIL=pvc" "STUB_STATUS_ERR=refused"; do
    reset_stub
    env "${mode}" GITHUB_TOKEN=SENTINEL-token-made-up KUBECONFIG=/SENTINEL/kubeconfig-made-up CF_ACCESS_CLIENT_SECRET=SENTINEL-cf-made-up \
      bash "${SCRIPT}" --pr 12 >"${BATS_TEST_TMPDIR}/out" 2>&1 || true
    [ -s "${BATS_TEST_TMPDIR}/out" ]
    if grep -q SENTINEL "${BATS_TEST_TMPDIR}/out"; then return 1; fi
  done
}

@test "'Removed the preview' is printed only when something was removed, else 'nothing to remove'" {
  STUB_GONE=svc-pr-12 run bash "${SCRIPT}" --pr 12
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"svc-pr-12: nothing to remove"* ]]
  [[ "${output}" != *"Removed the preview"* ]]
  STUB_GONE=svc-pr-12 STUB_DELETE_OUT='persistentvolumeclaim "data-svc-pr-12-0" deleted' run bash "${SCRIPT}" --pr 12
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"Removed the preview svc-pr-12"* ]]
  [[ "${output}" != *"nothing to remove"* ]]
}

# --- fix round 1 ----------------------------------------------------------------------------------

@test "the command that runs the script again carries NAMESPACE, DB_SUFFIX and DEPLOY_TIMEOUT only when given, quoted" {
  STUB_UNINSTALL_RC=1 NAMESPACE=svc-preview DB_SUFFIX=data DEPLOY_TIMEOUT="3m" run --separate-stderr bash "${SCRIPT}" --pr 12
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"run it again: SERVICE_NAME=svc NAMESPACE=svc-preview DB_SUFFIX=data DEPLOY_TIMEOUT=3m scripts/ci/preview-cleanup.sh --pr 12"* ]]
  STUB_UNINSTALL_RC=1 SERVICE_NAME="a b" NAMESPACE="a b-preview" run --separate-stderr bash "${SCRIPT}" --pr 12
  [[ "${stderr}" == *'SERVICE_NAME=a\ b NAMESPACE=a\ b-preview scripts'* ]]
}

@test "after a refused uninstall nothing is printed that deletes the Jobs or the volume of a release that is still there" {
  STUB_UNINSTALL_RC=1 run --separate-stderr bash "${SCRIPT}" --pr 12
  [ "${status}" -eq 1 ]
  [[ "${stderr}" != *"delete"* ]]
  no_kubectl_delete
}

@test "when helm cannot answer after the uninstall the volume is not offered for deletion, and the release may still be there" {
  STUB_STATUS_SEQ="there connection-refused" run --separate-stderr bash "${SCRIPT}" --pr 12
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"still there: its Jobs and its volume; the release may still be there"* ]]
  [[ "${stderr}" != *"kubectl -n"* && "${stderr}" != *"delete pvc"* ]]
  [[ "${stderr}" == *"run it again: SERVICE_NAME=svc scripts/ci/preview-cleanup.sh --pr 12"* ]]
}

@test "an uninstall that fails after helm purged the release names only the Jobs and the volume; if helm cannot answer, the release may be there" {
  STUB_UNINSTALL_RC=1 STUB_STATUS_SEQ="there gone" run --separate-stderr bash "${SCRIPT}" --pr 12
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"helm uninstall failed (exit 1); still there: its Jobs and its volume"* ]]
  [[ "${stderr}" != *"still there: the release"* && "${stderr}" != *"may still be there"* ]]
  reset_stub
  STUB_UNINSTALL_RC=1 STUB_STATUS_SEQ="there boom" run --separate-stderr bash "${SCRIPT}" --pr 12
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"still there: its Jobs and its volume; the release may still be there"* ]]
}

@test "a helm list that fails ends the sweep with one ::error:: line that says nothing was deleted" {
  STUB_LIST_RC=1 OPEN_PRS=none LIB_TS=0 NO_COLOR=1 run --separate-stderr bash "${SCRIPT}" --sweep
  [ "${status}" -eq 1 ]
  [ "$(grep -c '^::error::' <<<"${stderr}")" -eq 1 ]
  [[ "${stderr}" == *"::error::cannot read the releases of svc-preview (helm list failed): nothing was deleted"* ]]
  [[ "${stderr}" != *"failed at"* ]]
  no_delete
}

@test "a failure of one preview of a sweep is reported once: no 'failed at' line follows" {
  STUB_LIST="[$(rel svc-pr-1 "${fresh}")]" STUB_DELETE_FAIL="jobs" OPEN_PRS=none LIB_TS=0 NO_COLOR=1 run --separate-stderr bash "${SCRIPT}" --sweep
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"::error::svc-pr-1: the delete of the Jobs failed"* ]]
  [[ "${stderr}" != *"failed at"* ]]
  reset_stub
  STUB_JOBS="$(items "$(obj j1 svc-pr-5 "${old}")")" STUB_GONE=svc-pr-5 STUB_DELETE_FAIL="jobs" STUB_LIST='[]' OPEN_PRS=none LIB_TS=0 NO_COLOR=1 run --separate-stderr bash "${SCRIPT}" --sweep
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"::error::svc-pr-5: the delete of the Jobs failed"* ]]
  [[ "${stderr}" != *"failed at"* ]]
}

@test "wrong use exits 2 before a missing tool is looked for" {
  p="$(path_without helm kubectl jq)"
  BASH_BIN="$(command -v bash)"
  for args in "--nope" "--pr" "--pr x" "--sweep extra"; do
    # shellcheck disable=SC2086 # the words are the arguments
    PATH="${p}" run -2 "${BASH_BIN}" "${SCRIPT}" ${args}
  done
  [ ! -s "${LOG}" ]
}

@test "the plural and the singular: one thing left stays, two stay" {
  STUB_STATUS_SEQ="there gone there" run --separate-stderr bash "${SCRIPT}" --pr 12
  [[ "${stderr}" == *"so its volume stays"* ]]
  reset_stub
  STUB_STATUS_SEQ="there there" run --separate-stderr bash "${SCRIPT}" --pr 12
  [[ "${stderr}" == *"so its Jobs and its volume stay"* ]]
}

@test "a pull request closed whose release was deployed after the list is not reported as a leftover" {
  recent="$(date -u -d "@$((NOW - 60))" +%Y-%m-%dT%H:%M:%SZ)"
  STUB_JOBS="$(items "$(obj j4 svc-pr-4 "${old}")")" STUB_PVCS="$(items "$(obj d4 svc-pr-4 "${old}")")" \
    STUB_LIST="[$(rel svc-pr-4 "${recent}")]" OPEN_PRS=2 OPEN_PRS_LISTED_AT=$((NOW - 3600)) run bash "${SCRIPT}" --sweep
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"svc-pr-4: kept (deployed after"* ]]
  [[ "${output}" != *"svc-pr-4: Jobs or volume"* ]]
  no_delete
}

@test "the Jobs can be read and the claims cannot: a valid leftover beside them stays, the run fails" {
  STUB_JOBS="$(items "$(obj j5 svc-pr-5 "${old}")")" STUB_GET_FAIL="pvc" STUB_GONE=svc-pr-5 STUB_LIST='[]' OPEN_PRS=none run bash "${SCRIPT}" --sweep
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"::error::cannot read the Jobs of svc-preview or the volume claims of svc-preview-db"* ]]
  no_delete
}
