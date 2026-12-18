#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# preview-cleanup.bats — scripts/ci/preview-cleanup.sh against stub helm and kubectl.
# tests/k8s/test_previews.py runs it on the kind cluster as the preview deployer.
# -----------------------------------------------------------------------------

bats_require_minimum_version 1.5.0

setup() {
  SCRIPT="$(dirname "$BATS_TEST_DIRNAME")/../scripts/ci/preview-cleanup.sh"
  B="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$B"
  export LOG="$BATS_TEST_TMPDIR/calls.log"
  : > "$LOG"
  cat > "$B/helm" <<'STUB'
#!/usr/bin/env bash
echo "helm $*" >> "$LOG"
case "$1" in
  list)
    if [[ " $* " == *" --filter "* ]]; then
      [[ "${STUB_RELIST_RC:-0}" == 0 ]] || { echo "Error: list failed" >&2; exit "$STUB_RELIST_RC"; }
      echo "${STUB_RELIST-${STUB_LIST-[]}}"
    else
      echo "${STUB_LIST-[]}"
    fi ;;
  status)
    [[ -z "${STUB_STATUS_ERR-}" ]] || { echo "Error: $STUB_STATUS_ERR" >&2; exit 1; }
    [[ " ${STUB_GONE-} " != *" $2 "* ]] || { echo "Error: release: not found" >&2; exit 1; }
    echo "STATUS: deployed" ;;
  uninstall) exit "${STUB_UNINSTALL_RC:-0}" ;;
esac
STUB
  cat > "$B/kubectl" <<'STUB'
#!/usr/bin/env bash
echo "kubectl $*" >> "$LOG"
STUB
  chmod +x "$B"/*
  export PATH="$B:$PATH"
  export SERVICE_NAME=svc
  unset NAMESPACE OPEN_PRS OPEN_PRS_LISTED_AT PREVIEW_TTL_DAYS
  DAY=86400
  NOW="$(date -u +%s)"
  fresh="$(date -u -d "@$((NOW - DAY / 2))" +%Y-%m-%dT%H:%M:%SZ)"
  old="$(date -u -d "@$((NOW - 8 * DAY))" +%Y-%m-%dT%H:%M:%SZ)"
  export fresh old
}

rel() { printf '{"name":"%s","updated":"%s"}' "$1" "$2"; }

@test "--pr N uninstalls <service>-pr-N in <service>-preview and deletes its kept Jobs and its volume" {
  run bash "$SCRIPT" --pr 12
  [ "$status" -eq 0 ]
  grep -qx "helm status svc-pr-12 -n svc-preview" "$LOG"
  grep -qx "helm uninstall svc-pr-12 -n svc-preview --wait --timeout 5m" "$LOG"
  grep -qx "kubectl -n svc-preview delete jobs -l app.kubernetes.io/instance=svc-pr-12 --ignore-not-found" "$LOG"
  grep -qx "kubectl -n svc-preview-db delete pvc -l app.kubernetes.io/instance=svc-pr-12 --ignore-not-found" "$LOG"
  [[ "$output" == *"Removed the preview svc-pr-12"* ]]
}

@test "--pr N of a preview already gone still deletes what Helm kept, and succeeds" {
  STUB_GONE=svc-pr-12 run bash "$SCRIPT" --pr 12
  [ "$status" -eq 0 ]
  [[ "$output" == *"svc-pr-12: no release in svc-preview"* ]]
  run grep -q "helm uninstall" "$LOG"
  [ "$status" -ne 0 ]
  grep -q "delete jobs -l app.kubernetes.io/instance=svc-pr-12" "$LOG"
}

@test "a release it cannot read (forbidden, unreachable) fails, and nothing is deleted" {
  STUB_STATUS_ERR="secrets is forbidden" run bash "$SCRIPT" --pr 12
  [ "$status" -eq 1 ]
  [[ "$output" == *"cannot read the release svc-pr-12"* ]]
  run grep -q -e uninstall -e delete "$LOG"
  [ "$status" -ne 0 ]
}

@test "a failed uninstall fails the run before anything else is deleted" {
  STUB_UNINSTALL_RC=1 run bash "$SCRIPT" --pr 12
  [ "$status" -ne 0 ]
  run grep -q "^kubectl" "$LOG"
  [ "$status" -ne 0 ]
}

@test "DEPLOY_TIMEOUT and DB_SUFFIX are taken" {
  DEPLOY_TIMEOUT=3m DB_SUFFIX=data run bash "$SCRIPT" --pr 1
  [ "$status" -eq 0 ]
  grep -q -- "--wait --timeout 3m" "$LOG"
  grep -q "kubectl -n svc-preview-data delete pvc" "$LOG"
}

@test "HELM_TIMEOUT alone still sets the timeout, with one warning" {
  HELM_TIMEOUT=4m run --separate-stderr bash "$SCRIPT" --pr 1
  [ "$status" -eq 0 ]
  grep -q -- "--wait --timeout 4m" "$LOG"
  [ "$stderr" = "⚠ HELM_TIMEOUT is deprecated and goes at the next minor release: use DEPLOY_TIMEOUT" ]
}

@test "DEPLOY_TIMEOUT wins over HELM_TIMEOUT, silently" {
  DEPLOY_TIMEOUT=3m HELM_TIMEOUT=4m run --separate-stderr bash "$SCRIPT" --pr 1
  [ "$status" -eq 0 ]
  grep -q -- "--wait --timeout 3m" "$LOG"
  [ -z "$stderr" ]
}

@test "without either timeout the default is 5m, silently" {
  run --separate-stderr bash "$SCRIPT" --pr 1
  [ "$status" -eq 0 ]
  grep -q -- "--wait --timeout 5m" "$LOG"
  [ -z "$stderr" ]
}

@test "any namespace but <service>-preview is refused before any call" {
  for ns in svc-dev svc-production kube-system svc-preview-db; do
    NAMESPACE="$ns" run bash "$SCRIPT" --pr 1
    [ "$status" -eq 1 ]
    [[ "$output" == *"refusing namespace ${ns}"* ]]
  done
  NAMESPACE=svc-preview run bash "$SCRIPT" --pr 1
  [ "$status" -eq 0 ]
  [ "$(grep -c '^helm uninstall' "$LOG")" -eq 1 ]
}

@test "--pr refuses anything but a pull request number, before any call" {
  for pr in 0 007 -1 abc "1 2" "1,2" ""; do
    run bash "$SCRIPT" --pr "$pr"
    [ "$status" -eq 1 ]
  done
  run bash "$SCRIPT" --pr
  [ "$status" -eq 1 ]
  [ ! -s "$LOG" ]
}

@test "missing SERVICE_NAME, a bad TTL and unknown arguments are refused" {
  SERVICE_NAME="" run bash "$SCRIPT" --pr 1
  [ "$status" -eq 1 ]
  PREVIEW_TTL_DAYS=1.5 OPEN_PRS=none run bash "$SCRIPT" --sweep
  [ "$status" -eq 1 ]
  run bash "$SCRIPT"
  [ "$status" -eq 2 ]
  run bash "$SCRIPT" --all
  [ "$status" -eq 2 ]
  [ ! -s "$LOG" ]
}

@test "--sweep refuses an unset or empty OPEN_PRS: none is written as the word none" {
  run bash "$SCRIPT" --sweep
  [ "$status" -eq 1 ]
  # shellcheck disable=SC2016 # the backticks are literal text of the message
  [[ "$output" == *'OPEN_PRS is empty: write `none` when no pull request is open'* ]]
  [ ! -s "$LOG" ]
  for v in "" " " $',\n\t '; do
    OPEN_PRS="$v" run bash "$SCRIPT" --sweep
    [ "$status" -eq 1 ]
    [[ "$output" == *"OPEN_PRS is empty"* ]]
  done
  [ ! -s "$LOG" ]
}

@test "--sweep removes the previews of closed pull requests and keeps the open, fresh ones" {
  STUB_LIST="[$(rel svc-pr-1 "$fresh"),$(rel svc-pr-2 "$fresh"),$(rel svc-pr-3 "$fresh")]" \
    OPEN_PRS="2,3" run bash "$SCRIPT" --sweep
  [ "$status" -eq 0 ]
  [[ "$output" == *"svc-pr-1: pull request 1 is not open"* ]]
  [[ "$output" == *"svc-pr-2: kept (pull request 2 is open, last deployed 0 days ago)"* ]]
  grep -qx "helm uninstall svc-pr-1 -n svc-preview --wait --timeout 5m" "$LOG"
  [ "$(grep -c '^helm uninstall' "$LOG")" -eq 1 ]
  grep -qx "helm list -n svc-preview --deployed --failed --pending --uninstalling --time-format 2006-01-02T15:04:05Z07:00 -o json" "$LOG"
}

@test "--sweep removes an open pull request's preview older than PREVIEW_TTL_DAYS (default 7)" {
  STUB_LIST="[$(rel svc-pr-2 "$old"),$(rel svc-pr-3 "$fresh")]" OPEN_PRS="2 3" run bash "$SCRIPT" --sweep
  [ "$status" -eq 0 ]
  [[ "$output" == *"svc-pr-2: last deployed 8 days ago (PREVIEW_TTL_DAYS 7)"* ]]
  grep -qx "helm uninstall svc-pr-2 -n svc-preview --wait --timeout 5m" "$LOG"
  [ "$(grep -c '^helm uninstall' "$LOG")" -eq 1 ]
  : > "$LOG"
  STUB_LIST="[$(rel svc-pr-2 "$old")]" OPEN_PRS="2" PREVIEW_TTL_DAYS=9 run bash "$SCRIPT" --sweep
  [ "$status" -eq 0 ]
  run grep -q "helm uninstall" "$LOG"
  [ "$status" -ne 0 ]
}

@test "--sweep with OPEN_PRS=none removes every preview" {
  STUB_LIST="[$(rel svc-pr-1 "$fresh"),$(rel svc-pr-2 "$fresh")]" OPEN_PRS=none run bash "$SCRIPT" --sweep
  [ "$status" -eq 0 ]
  [ "$(grep -c '^helm uninstall' "$LOG")" -eq 2 ]
}

@test "--sweep leaves alone every release that is not <service>-pr-<N>" {
  STUB_LIST="[$(rel svc "$old"),$(rel svc-pr-x "$old"),$(rel other-pr-1 "$old"),$(rel svc-pr-1-db "$old"),$(rel svcXpr-1 "$old")]" \
    OPEN_PRS=none run bash "$SCRIPT" --sweep
  [ "$status" -eq 0 ]
  for r in svc svc-pr-x other-pr-1 svc-pr-1-db svcXpr-1; do
    [[ "$output" == *"${r}: not a preview release, left alone"* ]]
  done
  run grep -q -e "helm uninstall" -e "^kubectl" "$LOG"
  [ "$status" -ne 0 ]
}

@test "a dot in the service name is literal in the release pattern" {
  STUB_LIST="[$(rel aXb-pr-1 "$old")]" SERVICE_NAME=a.b OPEN_PRS=none run bash "$SCRIPT" --sweep
  [ "$status" -eq 0 ]
  [[ "$output" == *"aXb-pr-1: not a preview release, left alone"* ]]
}

@test "a helm list output that is not JSON is an error, and the sweep exits 1" {
  STUB_LIST='not json' OPEN_PRS=none run bash "$SCRIPT" --sweep
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error::"* ]]
  [ "$(grep -c '^helm uninstall' "$LOG")" -eq 0 ]
}

@test "a jq failure on one preview is an ::error:: naming it, the others are still swept, and the run exits 1" {
  STUB_LIST="[$(rel svc-pr-1 "$fresh"),{\"name\":\"svc-pr-2\",\"updated\":{}},$(rel svc-pr-3 "$fresh")]" \
    OPEN_PRS=none run bash "$SCRIPT" --sweep
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error::"*"svc-pr-2"* ]]
  grep -q '^helm uninstall svc-pr-1 ' "$LOG"
  grep -q '^helm uninstall svc-pr-3 ' "$LOG"
  run grep -q 'svc-pr-2' "$LOG"
  [ "$status" -ne 0 ]
}

@test "a remove that fails does not abort the sweep: the later closed previews are removed, and the run exits 1" {
  STUB_LIST="[$(rel svc-pr-1 "$fresh"),$(rel svc-pr-2 "$fresh")]" STUB_UNINSTALL_RC=1 \
    OPEN_PRS=none run bash "$SCRIPT" --sweep
  [ "$status" -eq 1 ]
  [ "$(grep -c '^helm uninstall' "$LOG")" -eq 2 ]
  grep -q '^helm uninstall svc-pr-2 ' "$LOG"
  [[ "$output" == *"::error::"*"svc-pr-1"* ]]
  run grep -q '^kubectl' "$LOG"
  [ "$status" -ne 0 ]
}

@test "a date without -d (non-GNU) falls back to the BSD form" {
  REAL_DATE="$(command -v date)"
  export REAL_DATE
  # shellcheck disable=SC2016 # the stub body is expanded by the stub
  printf '%s\n' '#!/usr/bin/env bash' \
    'echo "date $*" >> "$LOG"' \
    'for a in "$@"; do [[ "$a" != -d ]] || exit 1; done' \
    'for a in "$@"; do [[ "$a" != -j ]] || { echo $(( $("$REAL_DATE" -u +%s) - 43200 )); exit 0; }; done' \
    'exec "$REAL_DATE" "$@"' > "$B/date"
  chmod +x "$B/date"
  STUB_LIST="[$(rel svc-pr-1 "$fresh")]" OPEN_PRS="1" run bash "$SCRIPT" --sweep
  [ "$status" -eq 0 ]
  [[ "$output" == *"svc-pr-1: kept (pull request 1 is open, last deployed 0 days ago)"* ]]
  grep -q '^date -u -j -f %Y-%m-%dT%H:%M:%S%z .*+0000 +%s$' "$LOG"
}

@test "a date that cannot be read is an ::error:: naming the preview, the sweep goes on, and the run exits 1" {
  STUB_LIST="[$(rel svc-pr-1 "garbage"),$(rel svc-pr-2 "$fresh")]" OPEN_PRS=none run bash "$SCRIPT" --sweep
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error::"*"svc-pr-1"* ]]
  grep -q '^helm uninstall svc-pr-2 ' "$LOG"
}

# --- inputs are checked before any call, and what cannot be told is kept ---------------------------

# A PATH with the stand-ins and the plain tools the script needs, minus the tools named in $@.
path_without() {
  local d="$BATS_TEST_TMPDIR/nb" t skip
  rm -rf "${d:?}"; mkdir -p "$d"
  for t in bash env grep sed tail date jq helm kubectl; do
    for skip in "$@"; do [[ "$t" != "$skip" ]] || continue 2; done
    ln -s "$(command -v "$t")" "$d/$t"
  done
  echo "$d"
}

no_delete() { if grep -q -e '^helm uninstall' -e '^kubectl' "$LOG"; then return 1; fi; }

@test "without helm the run stops with exit 127, and nothing is deleted" {
  BASH_BIN="$(command -v bash)"
  p="$(path_without helm)"
  PATH="$p" run "$BASH_BIN" "$SCRIPT" --pr 12
  no_delete
  [ "$status" -eq 127 ]
  [[ "$output" == *"::error::"*"helm"* ]]
  # the stand-ins run on this PATH (kubectl writes to the log), so a delete would show in it
  PATH="$p" run kubectl get pods
  [ "$status" -eq 0 ]
  grep -qx "kubectl get pods" "$LOG"
}

@test "every missing tool is named, jq only for --sweep" {
  BASH_BIN="$(command -v bash)"
  p="$(path_without helm kubectl jq)"
  PATH="$p" OPEN_PRS=none run -127 "$BASH_BIN" "$SCRIPT" --sweep
  [[ "$output" == *"helm"*"kubectl"*"jq"* ]]
  PATH="$p" run -127 "$BASH_BIN" "$SCRIPT" --pr 12
  [[ "$output" == *"helm"*"kubectl"* && "$output" != *"jq"* ]]
  [ ! -s "$LOG" ]
}

@test "a helm status failure that is not 'release: not found' stops that preview, nothing deleted" {
  for e in 'namespace "svc-preview" not found' 'Kubernetes cluster unreachable: connection refused' 'configmaps not found'; do
    STUB_STATUS_ERR="$e" run bash "$SCRIPT" --pr 12
    [ "$status" -eq 1 ]
    [[ "$output" == *"cannot read the release svc-pr-12"*"$e"* ]]
  done
  no_delete
}

@test "OPEN_PRS takes commas, blanks, tabs and line breaks in any mix" {
  STUB_LIST="[$(rel svc-pr-12 "$fresh"),$(rel svc-pr-13 "$fresh")]" \
    OPEN_PRS=$'12\n13' run bash "$SCRIPT" --sweep
  [ "$status" -eq 0 ]
  [[ "$output" == *"svc-pr-13: kept"* ]]
  OPEN_PRS=$'12,\t13\n\n 14,' STUB_LIST="[$(rel svc-pr-12 "$fresh"),$(rel svc-pr-13 "$fresh"),$(rel svc-pr-14 "$fresh")]" \
    run bash "$SCRIPT" --sweep
  [ "$status" -eq 0 ]
  [[ "$output" == *"svc-pr-14: kept"* ]]
  no_delete
}

@test "a word of OPEN_PRS that is not a number is refused before any call, and named" {
  for v in "[12,13]" "#12 #13" "12 abc" "012" "0" "-1" "12.5" "none 12" "12 none" "12;13" $'12\r'; do
    OPEN_PRS="$v" run bash "$SCRIPT" --sweep
    [ "$status" -eq 1 ]
    [[ "$output" == *"::error::"* ]]
  done
  OPEN_PRS="[12,13]" run bash "$SCRIPT" --sweep
  [[ "$output" == *"[12"* ]]
  OPEN_PRS="12 #13 abc" run bash "$SCRIPT" --sweep
  [[ "$output" == *"#13"* && "$output" != *"abc"* ]]
  [ ! -s "$LOG" ]
}

@test "the wrong word is cut to 40 characters and its control characters are replaced" {
  long="$(printf 'x%.0s' {1..60})"
  OPEN_PRS="$long" run bash "$SCRIPT" --sweep
  [ "$status" -eq 1 ]
  [[ "$output" == *"$(printf 'x%.0s' {1..40})"* ]]
  [[ "$output" != *"$(printf 'x%.0s' {1..41})"* ]]
  OPEN_PRS=$'a\001b\033c' run bash "$SCRIPT" --sweep
  [ "$status" -eq 1 ]
  [[ "$output" != *$'\001'* && "$output" != *$'\033'* ]]
  [[ "$output" == *"a?b?c"* ]]
  [ ! -s "$LOG" ]
}

@test "a release deployed at or after the time of the list is kept, whatever the list says" {
  recent="$(date -u -d "@$((NOW - 60))" +%Y-%m-%dT%H:%M:%SZ)"
  STUB_LIST="[$(rel svc-pr-1 "$recent")]" OPEN_PRS=none OPEN_PRS_LISTED_AT=$((NOW - 3600)) run bash "$SCRIPT" --sweep
  [ "$status" -eq 0 ]
  [[ "$output" == *"svc-pr-1: kept (deployed after the list of open pull requests was made)"* ]]
  no_delete
  STUB_LIST="[$(rel svc-pr-1 "$recent")]" OPEN_PRS=none OPEN_PRS_LISTED_AT=$((NOW - 60)) run bash "$SCRIPT" --sweep
  [[ "$output" == *"kept (deployed after"* ]]
  no_delete
  STUB_LIST="[$(rel svc-pr-1 "$recent")]" OPEN_PRS=2 PREVIEW_TTL_DAYS=0 OPEN_PRS_LISTED_AT=$((NOW - 3600)) run bash "$SCRIPT" --sweep
  [[ "$output" == *"kept (deployed after"* ]]
  no_delete
}

@test "a release deployed before the time of the list is judged by the list" {
  STUB_LIST="[$(rel svc-pr-1 "$fresh")]" OPEN_PRS=none OPEN_PRS_LISTED_AT=$((NOW - 60)) run bash "$SCRIPT" --sweep
  [ "$status" -eq 0 ]
  grep -qx "helm uninstall svc-pr-1 -n svc-preview --wait --timeout 5m" "$LOG"
}

@test "OPEN_PRS_LISTED_AT must be digits only, else exit 1 before any call" {
  for v in abc 12.5 -5 1e3 "" " 5" 0x10 "$(printf '7%.0s' {1..16})"; do
    OPEN_PRS_LISTED_AT="$v" OPEN_PRS=none run bash "$SCRIPT" --sweep
    [ "$status" -eq 1 ]
    [[ "$output" == *"OPEN_PRS_LISTED_AT"* ]]
  done
  [ ! -s "$LOG" ]
}

@test "the sweep reads the release again just before the removal, and keeps it when it was deployed again" {
  later="$(date -u -d "@$((NOW - 30))" +%Y-%m-%dT%H:%M:%SZ)"
  STUB_LIST="[$(rel svc-pr-1 "$fresh")]" STUB_RELIST="[$(rel svc-pr-1 "$later")]" OPEN_PRS=none run bash "$SCRIPT" --sweep
  [ "$status" -eq 0 ]
  [[ "$output" == *"svc-pr-1: kept (deployed again while the sweep ran)"* ]]
  grep -Fqx 'helm list -n svc-preview --deployed --failed --pending --uninstalling --time-format 2006-01-02T15:04:05Z07:00 -o json --filter ^svc-pr-1$' "$LOG"
  no_delete
}

@test "the second read of an unchanged release lets the removal go on, after the read" {
  STUB_LIST="[$(rel svc-pr-1 "$fresh")]" OPEN_PRS=none run bash "$SCRIPT" --sweep
  [ "$status" -eq 0 ]
  [ "$(grep -n -m1 -e '--filter' "$LOG" | cut -d: -f1)" -lt "$(grep -n -m1 '^helm uninstall' "$LOG" | cut -d: -f1)" ]
  [ "$(grep -c '^helm uninstall' "$LOG")" -eq 1 ]
}

@test "a second read that fails or is not JSON keeps the release and fails the run" {
  STUB_LIST="[$(rel svc-pr-1 "$fresh")]" STUB_RELIST_RC=1 OPEN_PRS=none run bash "$SCRIPT" --sweep
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error::"*"svc-pr-1"* ]]
  no_delete
  STUB_LIST="[$(rel svc-pr-1 "$fresh")]" STUB_RELIST='not json' OPEN_PRS=none run bash "$SCRIPT" --sweep
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error::"*"svc-pr-1"* ]]
  no_delete
}

@test "a release gone at the second read: the Jobs and the volume are still deleted" {
  STUB_LIST="[$(rel svc-pr-1 "$fresh")]" STUB_RELIST='[]' STUB_GONE=svc-pr-1 OPEN_PRS=none run bash "$SCRIPT" --sweep
  [ "$status" -eq 0 ]
  run grep -q '^helm uninstall' "$LOG"
  [ "$status" -ne 0 ]
  grep -q 'delete jobs -l app.kubernetes.io/instance=svc-pr-1' "$LOG"
  grep -q 'delete pvc -l app.kubernetes.io/instance=svc-pr-1' "$LOG"
}

@test "PREVIEW_TTL_DAYS is decimal: 010 is ten days, 08 is eight, 0 is valid" {
  STUB_LIST="[$(rel svc-pr-2 "$old")]" OPEN_PRS=2 PREVIEW_TTL_DAYS=010 run bash "$SCRIPT" --sweep
  [ "$status" -eq 0 ]
  [[ "$output" == *"svc-pr-2: kept"* ]]
  no_delete
  STUB_LIST="[$(rel svc-pr-2 "$old")]" OPEN_PRS=2 PREVIEW_TTL_DAYS=08 run bash "$SCRIPT" --sweep
  [ "$status" -eq 0 ]
  [[ "$output" == *"svc-pr-2: last deployed 8 days ago (PREVIEW_TTL_DAYS 8)"* ]]
  grep -q '^helm uninstall svc-pr-2 ' "$LOG"
  : > "$LOG"
  STUB_LIST="[$(rel svc-pr-2 "$fresh")]" OPEN_PRS=2 PREVIEW_TTL_DAYS=0 run bash "$SCRIPT" --sweep
  [ "$status" -eq 0 ]
  grep -q '^helm uninstall svc-pr-2 ' "$LOG"
}

@test "PREVIEW_TTL_DAYS of more than four digits or not digits is refused before any call" {
  for v in 12345 -1 1e2 " 7" 0x10 7d; do
    PREVIEW_TTL_DAYS="$v" OPEN_PRS=none run bash "$SCRIPT" --sweep
    [ "$status" -eq 1 ]
    [[ "$output" == *"PREVIEW_TTL_DAYS must be a whole number of days"* ]]
  done
  [ ! -s "$LOG" ]
}

@test "an empty or missing updated is an error like an unreadable date: that preview is kept, the run exits 1" {
  STUB_LIST='[{"name":"svc-pr-1","updated":""},{"name":"svc-pr-2"},{"name":"svc-pr-3","updated":null},'"$(rel svc-pr-4 "$fresh")]" \
    OPEN_PRS=none run bash "$SCRIPT" --sweep
  [ "$status" -eq 1 ]
  out="$output"
  for n in 1 2 3; do
    [[ "$out" == *"::error::svc-pr-${n}: cannot read its last deploy time"* ]]
    run grep -q "svc-pr-${n}" "$LOG"
    [ "$status" -ne 0 ]
  done
  grep -q '^helm uninstall svc-pr-4 ' "$LOG"
}

@test "a release that was not listed a moment ago but that helm status finds is kept, and the run fails" {
  for relist in '[]' '{}'; do
    : > "$LOG"
    STUB_LIST="[$(rel svc-pr-1 "$fresh")]" STUB_RELIST="$relist" OPEN_PRS=none run bash "$SCRIPT" --sweep
    [ "$status" -eq 1 ]
    [[ "$output" == *"::error::"*"svc-pr-1"* ]]
    no_delete
  done
}

@test "a deploy time that is not a plain date is an error, the preview is kept" {
  for t in "-" now yesterday "@0" "2026-12-18" "2026-12-18 10:00:00" "2026-12-18T10:00:00" ""; do
    : > "$LOG"
    STUB_LIST="[$(rel svc-pr-1 "$t")]" OPEN_PRS=none run bash "$SCRIPT" --sweep
    [ "$status" -eq 1 ]
    [[ "$output" == *"::error::svc-pr-1: cannot read its last deploy time"* ]]
    no_delete
  done
  STUB_LIST="[$(rel svc-pr-1 "2026-12-18T10:00:00.123456+01:00")]" OPEN_PRS=none OPEN_PRS_LISTED_AT=1 run bash "$SCRIPT" --sweep
  [ "$status" -eq 0 ]
}

@test "a second read that prints nothing is a failed read, not a new deploy" {
  for relist in "" "   "; do
    : > "$LOG"
    STUB_LIST="[$(rel svc-pr-1 "$fresh")]" STUB_RELIST="$relist" OPEN_PRS=none run bash "$SCRIPT" --sweep
    [ "$status" -eq 1 ]
    [[ "$output" == *"::error::"*"svc-pr-1"* ]]
    [[ "$output" != *"deployed again"* ]]
    no_delete
  done
}

@test "OPEN_PRS_LISTED_AT more than five minutes ahead is refused, a small skew is not" {
  OPEN_PRS_LISTED_AT=$((NOW + 600)) OPEN_PRS=none run bash "$SCRIPT" --sweep
  [ "$status" -eq 1 ]
  [[ "$output" == *"OPEN_PRS_LISTED_AT"*"future"* ]]
  [ ! -s "$LOG" ]
  STUB_LIST="[$(rel svc-pr-1 "$fresh")]" OPEN_PRS_LISTED_AT=$((NOW + 100)) OPEN_PRS=none run bash "$SCRIPT" --sweep
  [ "$status" -eq 0 ]
}
