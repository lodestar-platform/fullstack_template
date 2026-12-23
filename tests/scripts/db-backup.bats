#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# db-backup.bats — scripts/db-backup.sh against a stub kubectl: flags, namespace resolution, the dry run, and
# the trigger -> wait -> fetch -> clean-up path, success and failure. Signals and exit codes included.
# -----------------------------------------------------------------------------

# shellcheck disable=SC2012 # ls is the portable way to read a mode and to list a directory
# shellcheck disable=SC2016 # stub bodies and library snippets are single-quoted on purpose: the stub or the child bash expands them
bats_require_minimum_version 1.5.0

load lib/stubs

setup() {
  export GITHUB_STEP_SUMMARY="${BATS_TEST_TMPDIR}/summary" # in CI, never the real job summary
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  SCRIPT="${REPO_ROOT}/scripts/db-backup.sh"
  stubs_init
  stub_id_nonroot
  export NO_COLOR=1 LIB_TS=0
  unset DRY_RUN LIB_ASSUME_YES STUB_FAIL_ON STUB_SIG_SCRIPT STUB_FAIL_CODE STUB_AFFINITY STUB_CP_MKDIR STUB_CP_FAIL STUB_CP_BODY STUB_CP_EMPTY STUB_DURING STUB_SIZE_FAIL STUB_REMOTE_SIZE
  export DEPLOY_RELEASE=demo
  # the defaults, from the release name
  CJ="demo-pg-backup" # the chart's names: the release's full name
  PVCD="demo-pg-backup-pvc"
  DEST="${BATS_TEST_TMPDIR}/dumps"
  SVC="${BATS_TEST_TMPDIR}/services.yaml"
  printf 'namespace: fx-app\nservices: []\n' >"${SVC}"
  export LIB_SERVICES_YAML="${SVC}"
  export STUB_MARKER="${BATS_TEST_TMPDIR}/in-cleanup"
  export STUB_OVERRIDES="${BATS_TEST_TMPDIR}/overrides.json" # the fetch pod's --overrides, as kubectl got them
  # kubectl: every call succeeds, except one whose arguments contain $STUB_FAIL_ON. A dump exists on the PVC
  # unless STUB_NO_DUMP is set; "cp" writes it to the destination file (the last argument). Like the real kubectl, it
  # refuses a directory there. "wc -c" is the size read in the pod.
  stub kubectl '
if [[ -n "${STUB_FAIL_ON:-}" && "$*" == *"$STUB_FAIL_ON"* ]]; then echo "stub: forced failure" >&2; exit "${STUB_FAIL_CODE:-1}"; fi
if [[ -n "${STUB_TERM_MATCH:-}" && "$*" == *"$STUB_TERM_MATCH"* ]]; then kill -TERM "$PPID"; exit 0; fi
# a signal (STUB_SIG_ON_DELETE=TERM or INT) to the script inside the clean-up delete of a finished run: the stub writes
# $STUB_MARKER first, so the test knows the signal came while the clean-up was running
if [[ -n "${STUB_SIG_ON_DELETE:-}" && "$*" == *"delete pod "* ]]; then : > "$STUB_MARKER"; kill -"${STUB_SIG_ON_DELETE}" "$PPID"; exit 0; fi
# STUB_SIG_SCRIPT=TERM or INT: a signal to the script itself from a call made inside $(...), where $PPID is only the subshell
if [[ -n "${STUB_SIG_SCRIPT:-}" && "$*" == *"wc -c"* ]]; then kill -"${STUB_SIG_SCRIPT}" "$(ps -o ppid= -p "$PPID" | tr -d " ")"; exit 0; fi
for a in "$@"; do case "$a" in --overrides=*) printf "%s" "${a#--overrides=}" > "$STUB_OVERRIDES" ;; esac; done
case " $* " in
  *" config current-context "*) echo ctx-fx ;;
  *" wc -c"*) [[ -z "${STUB_SIZE_FAIL:-}" ]] || exit 1; echo "${STUB_REMOTE_SIZE-10}" ;;
  *" get cronjob "*) printf "%s" "${STUB_AFFINITY:-}" ;;
  *" sh -c "*) [[ -n "${STUB_NO_DUMP:-}" ]] || echo /backup/db-1.sql.gz ;;
  *" exec "*) echo db-1.sql.gz ;;
  *" cp "*) for last; do :; done
     # the target is a file (a directory is refused, like the real kubectl); STUB_CP_BODY / STUB_CP_EMPTY choose what lands there,
     # STUB_DURING names a file that gets the directory listing and the file mode as of the end of the copy, STUB_CP_FAIL writes half
     # a file, then fails
     if [[ -d "$last" || "$last" == */ ]]; then echo "error: open ${last%/}: is a directory" >&2; exit 1; fi
     tgt="$last"
     [[ -z "${STUB_CP_MKDIR:-}" ]] || mkdir "$(dirname "$tgt")/db-1.sql.gz"
     if [[ -n "${STUB_CP_FAIL:-}" ]]; then echo half > "$tgt"; echo "error: unexpected EOF" >&2; exit 3; fi
     if [[ -z "${STUB_NO_COPY:-}" ]]; then
       if [[ -n "${STUB_CP_EMPTY:-}" ]]; then : > "$tgt"; else printf "%s\n" "${STUB_CP_BODY-full-dump}" > "$tgt"; fi
     fi
     [[ -z "${STUB_DURING:-}" ]] || { ls -A "$(dirname "$tgt")" > "$STUB_DURING"; ls -l "$tgt" >> "$STUB_DURING"; }
     # a signal (STUB_TERM_ON_CP=TERM or INT) to the script mid-copy, after a partial file is on disk (the script is the stub'"'"'s parent)
     [[ -z "${STUB_TERM_ON_CP:-}" ]] || kill -"${STUB_TERM_ON_CP}" "$PPID" ;;
esac'
}

@test "--help prints the usage and exits 0 before any kubectl call" {
  run bash "${SCRIPT}" --help
  [ "${status}" -eq 0 ]
  [[ "${output}" == "Usage: db-backup.sh [options]"* ]]
  [[ "${output}" == *"--no-cleanup      keep the one-shot Job + fetch pod for debugging"* ]]
  [ ! -s "${STUB_LOG}" ]
}

@test "an unknown option exits 1 and names it" {
  run bash "${SCRIPT}" --bogus
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"❌ Unknown option: --bogus (try --help)"* ]]
  [ ! -s "${STUB_LOG}" ]
}

@test "without kubectl on PATH it stops with the missing-command message" {
  stubs_path_without kubectl
  run -127 bash "${SCRIPT}" --env dev --dry-run
  [[ "${output}" == *"❌ missing required command(s): kubectl"* ]]
}

@test "--dry-run --env resolves the db namespace, prints each command and runs nothing" {
  run bash "${SCRIPT}" --env dev --dry-run
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"ns=demo-dev-db  cronjob=${CJ}  job=${CJ}-ondemand-"* ]]
  [[ "${output}" =~ ⇢\ kubectl\ create\ job\ -n\ demo-dev-db\ ${CJ}-ondemand-[0-9]{8}-[0-9]{6}\ --from=cronjob/${CJ} ]]
  [[ "${output}" =~ ⇢\ kubectl\ wait\ -n\ demo-dev-db\ --for=condition=complete\ job/[^\ ]+\ --timeout=300s ]]
  [[ "${output}" == *"⚠  dry-run: would mount ${PVCD} in backup-fetch-"* ]]
  [[ "${output}" == *"to ./backups, then clean up"* ]]
  [ ! -s "${STUB_LOG}" ]
}

@test "the CronJob and the PVC take the fullnameOverride of the environment's values, the CronJob cut as the chart cuts it" {
  local chart="${BATS_TEST_TMPDIR}/chart" long
  long="a$(printf '%033d' 0)-tail"
  mkdir -p "${chart}"
  : >"${chart}/values.yaml"
  printf 'fullnameOverride: %s\n' "${long}" >"${chart}/values.dev.yaml"
  LIB_CHART_DIR="${chart}" run bash "${SCRIPT}" --env dev --dry-run
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"cronjob=a$(printf '%033d' 0)-pg-backup "* ]]
  [[ "${output}" == *"would mount ${long}-pg-backup-pvc in "* ]]
}

@test "--namespace wins over --env, and the flags reach the commands" {
  run bash "${SCRIPT}" --env dev -n fx-db --cronjob cj --pvc pv --timeout 7 --dest "${DEST}" --dry-run
  [ "${status}" -eq 0 ]
  [[ "${output}" =~ create\ job\ -n\ fx-db\ cj-ondemand-.*--from=cronjob/cj ]]
  [[ "${output}" == *"--timeout=7s"* ]]
  [[ "${output}" == *"would mount pv in backup-fetch-"* ]]
  [ ! -d "${DEST}" ]
}

@test "DEPLOY_RELEASE sets the release part of the namespace" {
  DEPLOY_RELEASE=acme run bash "${SCRIPT}" --env qa --dry-run
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"ns=acme-qa-db"* ]]
}

@test "HELM_RELEASE still sets the release part of the namespace, with one warning" {
  unset DEPLOY_RELEASE
  HELM_RELEASE=acme run --separate-stderr bash "${SCRIPT}" --env qa --dry-run
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"ns=acme-qa-db"* ]]
  [ "$(grep -c 'HELM_RELEASE is deprecated and goes at the next minor release: use DEPLOY_RELEASE' <<<"${stderr}")" -eq 1 ]
}

@test "without --env or --namespace the services.yaml namespace gets the -db suffix" {
  run bash "${SCRIPT}" --dry-run
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"ns=fx-app-db "* ]]
  printf 'namespace: fx-x-db\n' >"${SVC}"
  run bash "${SCRIPT}" --dry-run
  [[ "${output}" == *"ns=fx-x-db "* ]]
}

@test "no namespace anywhere stops with the no-namespace message" {
  printf 'services: []\n' >"${SVC}"
  run bash "${SCRIPT}" --dry-run
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"❌ no namespace: pass --namespace or --env"* ]]
}

@test "success: creates the Job, waits, fetches the newest dump, then deletes the fetch pod and the Job" {
  run bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [ "${status}" -eq 0 ]
  [ -f "${DEST}/db-1.sql.gz" ]
  [[ "${output}" == *"✅ backup job complete"* ]]
  [[ "${output}" == *"✅ backup saved to ${DEST}/db-1.sql.gz"* ]]
  [[ "${output}" == *"Job + fetch pod removed (--no-cleanup to keep them)"* ]]
  stub_called "kubectl create job -n fx-db ${CJ}-ondemand-"
  stub_called "kubectl run backup-fetch-"
  stub_called "--image=busybox:1.36 --restart=Never"
  stub_called "kubectl cp -n fx-db backup-fetch-"
  [ "$(grep -c '^kubectl delete pod -n fx-db backup-fetch-' "${STUB_LOG}")" -eq 1 ]
  [ "$(grep -c "^kubectl delete job -n fx-db ${CJ}-ondemand-" "${STUB_LOG}")" -eq 1 ]
}

@test "the fetch pod gets the PVC, the mount path and the image from the flags" {
  run bash "${SCRIPT}" -n fx-db --dest "${DEST}" --pvc my-pvc --mount /data --fetch-image img:9
  [ "${status}" -eq 0 ]
  stub_called '"claimName":"my-pvc"'
  stub_called '"mountPath":"/data"'
  stub_called '--image=img:9'
  stub_called "ls -1t /data/*.sql.gz /data/*.dump"
}

@test "--no-cleanup keeps the Job and the fetch pod and exits 0 after a successful backup" {
  run bash "${SCRIPT}" -n fx-db --dest "${DEST}" --no-cleanup
  [ "${status}" -eq 0 ]
  [ -f "${DEST}/db-1.sql.gz" ]
  [[ "${output}" == *"✅ db-backup complete → ${DEST}/db-1.sql.gz"* ]]
  [[ "${output}" != *"failed"* && "${output}" != *"kept for"* ]]
  run ! grep -q "^kubectl delete" "${STUB_LOG}"
}

@test "a successful run and a dry run print no failure or kept-for-debugging text" {
  run bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [ "${status}" -eq 0 ]
  [[ "${output}" != *"failed"* && "${output}" != *"kept for"* ]]
  run bash "${SCRIPT}" -n fx-db --dry-run
  [ "${status}" -eq 0 ]
  [[ "${output}" != *"failed"* && "${output}" != *"kept for"* ]]
}

@test "a failed kubectl get cronjob (the affinity read) exits with kubectl's code in step 'fetch pod', keeps the Job and starts no fetch pod" {
  STUB_FAIL_ON="get cronjob" STUB_FAIL_CODE=4 run bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [ "${status}" -eq 4 ]
  [[ "${output}" == *"❌ db-backup failed during step 'fetch pod' (exit 4)"* ]]
  [[ "${output}" == *"⚠  kept for debugging: job/${CJ}-ondemand-"* ]]
  [[ "${output}" != *"pod/backup-fetch-"* ]]
  run ! grep -q "^kubectl run" "${STUB_LOG}"
  run ! grep -q "^kubectl delete" "${STUB_LOG}"
}

@test "a failing step exits with its code, and the EXIT trap names the step and the code" {
  STUB_FAIL_ON="run backup-fetch" run bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"❌ db-backup failed during step 'fetch pod' (exit 1)"* ]]
  [[ "${output}" == *"⚠  kept for debugging: job/${CJ}-ondemand-"* ]]
  [[ "${output}" == *"remove with: kubectl -n fx-db delete job/${CJ}-ondemand-"*" --ignore-not-found"* ]]
  [[ "${output}" != *"pod/backup-fetch-"* ]]
  run ! grep -q "^kubectl delete" "${STUB_LOG}"
}

@test "a failed create job keeps nothing and prints no delete command" {
  STUB_FAIL_ON="create job" run bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"❌ db-backup failed during step 'trigger' (exit 1)"* ]]
  [[ "${output}" != *"kept for"* && "${output}" != *"remove with"* ]]
}

@test "the delete hint shell-quotes a namespace with a space and a dollar sign" {
  STUB_FAIL_ON="wait -n" run bash "${SCRIPT}" -n 'a b$c' --dest "${DEST}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *'remove with: kubectl -n a\ b\$c delete job/'* ]]
}

@test "a TERM during the copy exits 143, removes the partial dump and runs the clean-up" {
  STUB_TERM_ON_CP=TERM run bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [ "${status}" -eq 143 ]
  [[ "${output}" == *"❌ interrupted — aborting"* ]]
  [[ "${output}" != *"failed during step"* && "${output}" != *"backup saved"* && "${output}" != *"kept for"* ]]
  [ ! -e "${DEST}/db-1.sql.gz" ]
  [ "$(grep -c '^kubectl delete pod -n fx-db backup-fetch-' "${STUB_LOG}")" -eq 1 ]
  [ "$(grep -c "^kubectl delete job -n fx-db ${CJ}-ondemand-" "${STUB_LOG}")" -eq 1 ]
}

@test "an INT during the copy exits 130, removes the partial dump and runs the clean-up" {
  STUB_TERM_ON_CP=INT run bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [ "${status}" -eq 130 ]
  [ ! -e "${DEST}/db-1.sql.gz" ]
  [ "$(grep -c '^kubectl delete pod -n fx-db backup-fetch-' "${STUB_LOG}")" -eq 1 ]
  [ "$(grep -c "^kubectl delete job -n fx-db ${CJ}-ondemand-" "${STUB_LOG}")" -eq 1 ]
}

@test "a TERM during the clean-up of a finished backup exits 143 and keeps the dump" {
  STUB_SIG_ON_DELETE=TERM run bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [ -e "${STUB_MARKER}" ]
  [ "${status}" -eq 143 ]
  [[ "${output}" == *"✅ db-backup complete → ${DEST}/db-1.sql.gz"* ]]
  [ "$(cat "${DEST}/db-1.sql.gz")" = full-dump ]
  [ "$(grep -c '^kubectl delete job ' "${STUB_LOG}")" -eq 1 ]
}

@test "an INT during the clean-up of a finished backup exits 130 and keeps the dump" {
  STUB_SIG_ON_DELETE=INT run bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [ -e "${STUB_MARKER}" ]
  [ "${status}" -eq 130 ]
  [[ "${output}" == *"✅ db-backup complete → ${DEST}/db-1.sql.gz"* ]]
  [ "$(cat "${DEST}/db-1.sql.gz")" = full-dump ]
  [ "$(grep -c '^kubectl delete job ' "${STUB_LOG}")" -eq 1 ]
}

@test "a TERM with --no-cleanup exits 143 and deletes nothing" {
  STUB_TERM_ON_CP=TERM run bash "${SCRIPT}" -n fx-db --dest "${DEST}" --no-cleanup
  [ "${status}" -eq 143 ]
  run ! grep -q "^kubectl delete" "${STUB_LOG}"
}

@test "a TERM during the Job wait deletes only the Job (no fetch pod yet) and exits 143" {
  STUB_TERM_MATCH="wait -n" run bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [ "${status}" -eq 143 ]
  [ "$(grep -c "^kubectl delete job -n fx-db ${CJ}-ondemand-" "${STUB_LOG}")" -eq 1 ]
  run ! grep -q "^kubectl delete pod" "${STUB_LOG}"
}

@test "a TERM before the copy leaves an earlier dump of the same name alone" {
  mkdir -p "${DEST}"
  echo old >"${DEST}/db-1.sql.gz"
  STUB_TERM_MATCH="exec" run bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [ "${status}" -eq 143 ]
  [ "$(cat "${DEST}/db-1.sql.gz")" = old ]
}

@test "a Job that does not complete exits 1, keeps the evidence and deletes nothing" {
  STUB_FAIL_ON="wait -n" run bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"❌ backup job"*"did not complete — inspect with:"* ]]
  [[ "${output}" == *"kubectl -n fx-db logs job/${CJ}-ondemand-"* ]]
  [[ "${output}" == *"❌ backup job failed"* ]]
  [[ "${output}" == *"⚠  kept for debugging: job/${CJ}-ondemand-"* ]]
  [[ "${output}" != *" pod/backup-fetch-"* ]]
  [[ "${output}" == *"remove with: kubectl -n fx-db delete job/${CJ}-ondemand-"*" --ignore-not-found"* ]]
  run ! grep -q "^kubectl delete" "${STUB_LOG}"
  [ ! -d "${DEST}" ]
}

@test "a PVC with no dump exits 1 and keeps the fetch pod" {
  STUB_NO_DUMP=1 run bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"❌ no backup file found in /backup (check the job ran)"* ]]
  [[ "${output}" == *"kept for debugging: job/"*" pod/backup-fetch-"* ]]
  run ! grep -q "^kubectl delete" "${STUB_LOG}"
}

@test "a copy that leaves no file exits 1 with the copy-failed message" {
  STUB_NO_COPY=1 run bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"❌ copy failed"* ]]
  run ! grep -q "^kubectl delete" "${STUB_LOG}"
}

@test "--help needs no tool: stdout, exit 0, empty stderr, even with a bad request limit and no kubectl" {
  stubs_path_without kubectl
  DEPLOY_REQUEST_TIMEOUT_SECONDS=abc run --separate-stderr bash "${SCRIPT}" --help
  [ "${status}" -eq 0 ]
  [[ "${output}" == "Usage: db-backup.sh [options]"* ]]
  [ -z "${stderr}" ]
}

@test "the banner is on stderr only: namespace, context, output directory, command, no connection string; stdout has none" {
  run --separate-stderr bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"db-backup"* ]]
  [[ "${stderr}" == *"target  ns=fx-db  cronjob=${CJ}  job=${CJ}-ondemand-"*"context=ctx-fx  out=${DEST}"* ]]
  [[ "${stderr}" == *"command "*"db-backup.sh -n fx-db --dest "* ]]
  [[ "${stderr}" == *"run id  "* ]]
  [[ "${output}" != *"context="* && "${output}" != *"run id"* ]]
  [[ "${stderr}${output}" != *"postgres"*"://"* && "${stderr}${output}" != *"password"* ]]
}

@test "a live run prints the step table on stderr; a dry run prints the banner and no table" {
  run --separate-stderr bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"step"*"result"*"time"* ]]
  [[ "${stderr}" == *"trigger "*"wait for the Job "*"fetch pod "*"copy the dump "*"4 step(s)"* ]]
  [[ "${output}" != *"step(s)"* ]]
  run --separate-stderr bash "${SCRIPT}" -n fx-db --dry-run
  [[ "${stderr}" == *"run id  "* && "${stderr}" != *"step(s)"* ]]
}

@test "a Job that does not complete leaves the step table with the failed step and exit 1" {
  STUB_FAIL_ON="wait -n" run --separate-stderr bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"wait for the Job"*"(exit "* && "${stderr}" == *"script exited 1"* ]]
}

@test "a TERM prints the step table with the open step failed, and still exits 143" {
  STUB_TERM_ON_CP=TERM run --separate-stderr bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [ "${status}" -eq 143 ]
  [[ "${stderr}" == *"copy the dump"*"(exit "* && "${stderr}" == *"script exited 143"* ]]
}

@test "a second signal during the clean-up is ignored: the pod and the Job are still deleted, exit 143 on TERM and 130 on INT" {
  STUB_TERM_ON_CP=TERM STUB_SIG_ON_DELETE=TERM run bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [ "${status}" -eq 143 ]
  [ "$(grep -c '^kubectl delete pod -n fx-db backup-fetch-' "${STUB_LOG}")" -eq 1 ]
  [ "$(grep -c "^kubectl delete job -n fx-db ${CJ}-ondemand-" "${STUB_LOG}")" -eq 1 ]
  [ ! -e "${DEST}/db-1.sql.gz" ]
  : >"${STUB_LOG}"
  STUB_TERM_ON_CP=INT STUB_SIG_ON_DELETE=INT run bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [ "${status}" -eq 130 ]
  [ "$(grep -c '^kubectl delete pod -n fx-db backup-fetch-' "${STUB_LOG}")" -eq 1 ]
  [ "$(grep -c "^kubectl delete job -n fx-db ${CJ}-ondemand-" "${STUB_LOG}")" -eq 1 ]
  [ ! -e "${DEST}/db-1.sql.gz" ]
}

@test "the Job and the fetch pod are kept after a failure and deleted after a success" {
  STUB_NO_DUMP=1 run bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [ "${status}" -eq 1 ]
  run ! grep -q "^kubectl delete" "${STUB_LOG}"
  : >"${STUB_LOG}"
  run bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [ "${status}" -eq 0 ]
  grep -q "^kubectl delete pod " "${STUB_LOG}"
  grep -q "^kubectl delete job " "${STUB_LOG}"
}

@test "create, get cronjob, run and delete carry --request-timeout (default 30s); wait, exec and cp never do; a dry run prints none" {
  run bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [ "${status}" -eq 0 ]
  grep -q "^kubectl create job -n fx-db ${CJ}-ondemand-[0-9-]* --from=cronjob/${CJ} --request-timeout=30s$" "${STUB_LOG}"
  grep -q '^kubectl run backup-fetch-.* --restart=Never --request-timeout=30s --overrides=' "${STUB_LOG}"
  grep -q "^kubectl get cronjob -n fx-db ${CJ} --request-timeout=30s -o jsonpath=" "${STUB_LOG}"
  grep -q '^kubectl delete pod -n fx-db backup-fetch-[0-9-]* --request-timeout=30s$' "${STUB_LOG}"
  grep -q "^kubectl delete job -n fx-db ${CJ}-ondemand-[0-9-]* --request-timeout=30s$" "${STUB_LOG}"
  [ "$(grep -c '^kubectl wait ' "${STUB_LOG}")" -eq 2 ]
  [ "$(grep -c '^kubectl exec ' "${STUB_LOG}")" -eq 3 ]
  # the size call is limited inside the Pod by timeout 30, not by --request-timeout (kubectl does not limit an exec)
  grep -q '^kubectl exec -n fx-db backup-fetch-[0-9-]* -- timeout 30 sh -c stat -c %s' "${STUB_LOG}"
  run ! grep -E '^kubectl (wait|cp|exec) .*request-timeout' "${STUB_LOG}"
  : >"${STUB_LOG}"
  DEPLOY_REQUEST_TIMEOUT_SECONDS=7 run bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  grep -q "^kubectl create job .* --request-timeout=7s$" "${STUB_LOG}"
  run bash "${SCRIPT}" -n fx-db --dry-run
  [[ "${output}" != *"request-timeout"* ]]
}

@test "a bad DEPLOY_REQUEST_TIMEOUT_SECONDS is refused before any kubectl call: exit 2, stdout empty, the variable named" {
  local v
  for v in abc "" -1 0 1.5 08; do
    : >"${STUB_LOG}"
    DEPLOY_REQUEST_TIMEOUT_SECONDS="${v}" run --separate-stderr bash "${SCRIPT}" -n fx-db --dest "${DEST}"
    [ "${status}" -eq 2 ]
    [ -z "${output}" ]
    [[ "${stderr}" == *"DEPLOY_REQUEST_TIMEOUT_SECONDS"*"positive whole number of seconds"* ]]
    [ ! -s "${STUB_LOG}" ]
  done
}

# ---- fix round 1 ----

@test "the step table prints exactly once: on success, on a failure, on INT and TERM, and once in the step summary file" {
  local sum="${BATS_TEST_TMPDIR}/summary.md" err="${BATS_TEST_TMPDIR}/err" n
  : >"${sum}"
  GITHUB_ACTIONS=true GITHUB_STEP_SUMMARY="${sum}" bash "${SCRIPT}" -n fx-db --dest "${DEST}" >/dev/null 2>"${err}"
  [ "$(grep -cE '^step +result +time$' "${err}")" -eq 1 ]
  [ "$(grep -c '^| step | result | time |$' "${sum}")" -eq 1 ]
  for n in STUB_NO_DUMP=1 STUB_TERM_ON_CP=TERM STUB_TERM_ON_CP=INT; do
    env "${n}" bash "${SCRIPT}" -n fx-db --dest "${DEST}" >/dev/null 2>"${err}" || true
    [ "$(grep -cE '^step +result +time$' "${err}")" -eq 1 ]
  done
}

@test "a create that did not return success says the object may exist and how to check, on stderr only; the pinned kept-for text stays absent" {
  STUB_FAIL_ON="create job" run --separate-stderr bash "${SCRIPT}" -n 'a b$c' --dest "${DEST}"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"kubectl create job did not return success; the Job ${CJ}-ondemand-"*" may exist on the server"* ]]
  [[ "${stderr}" == *'check with: kubectl -n a\ b\$c get job '*" --ignore-not-found"* ]]
  [[ "${output}" != *"check with"* && "${output}" != *"may exist"* ]]
  [[ "${output}${stderr}" != *"kept for"* && "${output}${stderr}" != *"remove with"* ]]
  STUB_FAIL_ON="run backup-fetch" run --separate-stderr bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"kubectl run did not return success; the pod backup-fetch-"*" may exist on the server"* ]]
  [[ "${stderr}" == *"check with: kubectl -n fx-db get pod backup-fetch-"*" --ignore-not-found"* ]]
  [[ "${output}" != *"check with"* && "${output}" != *"may exist"* ]]
  [[ "${output}${stderr}" == *"kept for debugging: job/"* ]]
}

@test "a successful run and an interrupted one print no may-exist warning" {
  run bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [[ "${output}" != *"may exist on the server"* ]]
  STUB_TERM_MATCH="create job" run bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [ "${status}" -eq 143 ]
  [[ "${output}" != *"may exist on the server"* ]]
}

# ---- private dump, final name only when complete ----

# mode_of PATH — the ten-character mode string, the same on Linux and macOS
mode_of() { ls -ld "$1" | cut -c1-10; }

@test "the dump is 0600 under umask 022 and 000, and a directory the script creates is 0700" {
  local u
  for u in 022 000; do
    rm -rf "${DEST}"
    umask "${u}"
    run bash "${SCRIPT}" -n fx-db --dest "${DEST}"
    [ "${status}" -eq 0 ]
    [ "$(mode_of "${DEST}/db-1.sql.gz")" = "-rw-------" ]
    [ "$(mode_of "${DEST}")" = "drwx------" ]
  done
}

@test "an existing directory keeps its mode; one that group or others can write gets a warning on stderr" {
  mkdir "${DEST}"
  chmod 755 "${DEST}"
  run --separate-stderr bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [ "${status}" -eq 0 ]
  [ "$(mode_of "${DEST}")" = "drwxr-xr-x" ]
  [[ "${stderr}" != *"writable by group or others"* ]]
  [ "$(mode_of "${DEST}/db-1.sql.gz")" = "-rw-------" ]
  chmod 775 "${DEST}"
  run --separate-stderr bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [ "${status}" -eq 0 ]
  [ "$(mode_of "${DEST}")" = "drwxrwxr-x" ]
  [[ "${stderr}" == *"writable by group or others"* ]]
  [[ "${output}" != *"writable by group or others"* ]]
  chmod 757 "${DEST}"
  run --separate-stderr bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [[ "${stderr}" == *"writable by group or others"* ]]
}

@test "the copy goes to a private temporary name in the same directory; the final name does not exist before the copy is complete" {
  local during="${BATS_TEST_TMPDIR}/during"
  STUB_DURING="${during}" run bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [ "${status}" -eq 0 ]
  [ "$(wc -l <"${during}" | tr -d ' ')" -eq 2 ]
  run ! grep -qx 'db-1.sql.gz' "${during}"
  [[ "$(sed -n 1p "${during}")" == .db-1.sql.gz.* ]]
  [[ "$(sed -n 2p "${during}")" == "-rw-------"*"${DEST}/.db-1.sql.gz."* ]]
  [ "$(ls -A "${DEST}")" = db-1.sql.gz ]
  [ "$(cat "${DEST}/db-1.sql.gz")" = full-dump ]
}

@test "a copy that fails halfway leaves nothing in the directory and keeps kubectl's exit code" {
  STUB_CP_FAIL=1 run bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [ "${status}" -eq 3 ]
  [ -z "$(ls -A "${DEST}")" ]
  run ! grep -q "^kubectl delete" "${STUB_LOG}"
}

@test "a copy that exits 0 with too few bytes is refused, leaves nothing and keeps the evidence" {
  STUB_CP_BODY=short run --separate-stderr bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"copy incomplete"*"6 of 10 bytes"* ]]
  [ -z "$(ls -A "${DEST}")" ]
  run ! grep -q "^kubectl delete" "${STUB_LOG}"
}

@test "an empty copy is refused and leaves nothing, even when the size in the Pod cannot be read" {
  STUB_CP_EMPTY=1 STUB_SIZE_FAIL=1 run bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"❌ copy failed"* ]]
  [ -z "$(ls -A "${DEST}")" ]
}

@test "a copy that leaves no file leaves nothing in the directory" {
  STUB_NO_COPY=1 run bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [ "${status}" -eq 1 ]
  [ -z "$(ls -A "${DEST}")" ]
}

@test "when the size in the Pod cannot be read the dump is kept, with a warning on stderr only" {
  STUB_SIZE_FAIL=1 run --separate-stderr bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"could not read the size"* ]]
  [[ "${output}" != *"could not read the size"* ]]
  [ "$(cat "${DEST}/db-1.sql.gz")" = full-dump ]
  run --separate-stderr bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [ "${status}" -eq 0 ]
  [ "$(cat "${DEST}/db-1.sql.gz")" = full-dump ]
  STUB_REMOTE_SIZE=abc run --separate-stderr bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"could not read the size"* ]]
}

@test "a TERM or INT during the copy leaves nothing behind (no temporary file)" {
  STUB_TERM_ON_CP=TERM run bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [ "${status}" -eq 143 ]
  [ -z "$(ls -A "${DEST}")" ]
  STUB_TERM_ON_CP=INT run bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [ "${status}" -eq 130 ]
  [ -z "$(ls -A "${DEST}")" ]
}

@test "an earlier dump with the final name survives a failed, a short and an interrupted copy, and is replaced only by a complete one" {
  mkdir -m 700 "${DEST}"
  echo old >"${DEST}/db-1.sql.gz"
  echo other >"${DEST}/db-0.sql.gz"
  chmod 600 "${DEST}"/db-*.sql.gz
  STUB_CP_FAIL=1 run bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [ "${status}" -eq 3 ]
  [ "$(cat "${DEST}/db-1.sql.gz")" = old ]
  STUB_CP_BODY=short run bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [ "${status}" -eq 1 ]
  [ "$(cat "${DEST}/db-1.sql.gz")" = old ]
  STUB_TERM_ON_CP=TERM run bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [ "${status}" -eq 143 ]
  [ "$(cat "${DEST}/db-1.sql.gz")" = old ]
  STUB_TERM_ON_CP=INT run bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [ "${status}" -eq 130 ]
  [ "$(cat "${DEST}/db-1.sql.gz")" = old ]
  STUB_NO_COPY=1 run bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [ "${status}" -eq 1 ]
  [ "$(cat "${DEST}/db-1.sql.gz")" = old ]
  [ "$(cat "${DEST}/db-0.sql.gz")" = other ]
  [ "$(ls -A "${DEST}" | wc -l | tr -d ' ')" -eq 2 ]
  run bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [ "${status}" -eq 0 ]
  [ "$(cat "${DEST}/db-1.sql.gz")" = full-dump ]
  [ "$(mode_of "${DEST}/db-1.sql.gz")" = "-rw-------" ]
  [ "$(cat "${DEST}/db-0.sql.gz")" = other ]
  [ "$(ls -A "${DEST}" | wc -l | tr -d ' ')" -eq 2 ]
}

@test "a replaced 0644 dump is 0600 afterwards" {
  mkdir "${DEST}"
  echo old >"${DEST}/db-1.sql.gz"
  chmod 644 "${DEST}/db-1.sql.gz"
  run bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [ "${status}" -eq 0 ]
  [ "$(mode_of "${DEST}/db-1.sql.gz")" = "-rw-------" ]
}

@test "the copy names the dump's file: kubectl cp refuses a directory" {
  run bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [ "${status}" -eq 0 ]
  stub_called ":/backup/db-1.sql.gz ${DEST}/.db-1.sql.gz."
  [ "$(cat "${DEST}/db-1.sql.gz")" = full-dump ]
}

@test "a copy that fails half-way leaves no file that looks like a dump, keeps the Job and the pod, and exits with kubectl's code" {
  STUB_CP_FAIL=1 run bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [ "${status}" -eq 3 ]
  [[ "${output}" == *"error: unexpected EOF"* ]]
  [[ "${output}" == *"failed at db-backup:"*"kubectl cp -n fx-db "* ]]
  [[ "${output}" == *"db-backup failed during step 'copy the dump' (exit 3)"* ]]
  [[ "${output}" == *"kept for debugging: job/${CJ}-ondemand-"*" pod/backup-fetch-"* ]]
  run ! grep -q "^kubectl delete" "${STUB_LOG}"
  [ -z "$(ls -A "${DEST}")" ]
}

@test "the size is read in the Pod before the copy, under timeout 30" {
  run bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [ "${status}" -eq 0 ]
  [ "$(grep -n 'timeout 30 sh -c' "${STUB_LOG}" | cut -d: -f1)" -lt "$(grep -n '^kubectl cp ' "${STUB_LOG}" | cut -d: -f1)" ]
}

@test "a TERM or INT to the script during the size call runs on_signal: interrupted, 143 or 130, Pod and Job deleted, earlier dump kept" {
  local sig code
  mkdir -m 700 "${DEST}"
  echo old >"${DEST}/db-1.sql.gz"
  for sig in TERM INT; do
    code=143
    [ "${sig}" = INT ] && code=130
    : >"${STUB_LOG}"
    # the size call runs inside $(...): the signal goes to the script itself (the parent of the stub's parent)
    STUB_SIG_SCRIPT="${sig}" run bash "${SCRIPT}" -n fx-db --dest "${DEST}"
    [ "${status}" -eq "${code}" ]
    [[ "${output}" == *"❌ interrupted — aborting"* ]]
    [[ "${output}" != *"failed during step"* ]]
    [ "$(grep -c '^kubectl delete pod -n fx-db backup-fetch-' "${STUB_LOG}")" -eq 1 ]
    [ "$(grep -c "^kubectl delete job -n fx-db ${CJ}-ondemand-" "${STUB_LOG}")" -eq 1 ]
    [ "$(ls -A "${DEST}")" = db-1.sql.gz ]
    [ "$(cat "${DEST}/db-1.sql.gz")" = old ]
    run ! grep -q '^kubectl cp ' "${STUB_LOG}"
  done
}

@test "a HUP during the copy leaves no temporary file and the earlier dump alone" {
  mkdir -m 700 "${DEST}"
  echo old >"${DEST}/db-1.sql.gz"
  STUB_TERM_ON_CP=HUP run bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [ "${status}" -eq 129 ]
  [ "$(ls -A "${DEST}")" = db-1.sql.gz ]
  [ "$(cat "${DEST}/db-1.sql.gz")" = old ]
}

@test "a --dest that is a symlink is judged by its target: private is quiet, group-writable warns" {
  mkdir -m 700 "${BATS_TEST_TMPDIR}/real"
  ln -s "${BATS_TEST_TMPDIR}/real" "${BATS_TEST_TMPDIR}/link"
  run --separate-stderr bash "${SCRIPT}" -n fx-db --dest "${BATS_TEST_TMPDIR}/link"
  [ "${status}" -eq 0 ]
  [[ "${stderr}" != *"writable by group or others"* ]]
  [ "$(mode_of "${BATS_TEST_TMPDIR}/real/db-1.sql.gz")" = "-rw-------" ]
  chmod 770 "${BATS_TEST_TMPDIR}/real"
  run --separate-stderr bash "${SCRIPT}" -n fx-db --dest "${BATS_TEST_TMPDIR}/link"
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"writable by group or others"* ]]
  [ "$(mode_of "${BATS_TEST_TMPDIR}/real")" = "drwxrwx---" ]
}

@test "a sticky directory gets no group-or-others warning" {
  mkdir "${DEST}"
  chmod 1777 "${DEST}"
  run --separate-stderr bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [ "${status}" -eq 0 ]
  [[ "${stderr}" != *"writable by group or others"* ]]
  chmod 1770 "${DEST}"
  run --separate-stderr bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [[ "${stderr}" != *"writable by group or others"* ]]
}

@test "a directory that appears under the final name during the copy is not renamed into: exit 1, no temporary file" {
  STUB_CP_MKDIR=1 run bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"is a directory"* ]]
  [ "$(ls -A "${DEST}")" = db-1.sql.gz ]
  [ -d "${DEST}/db-1.sql.gz" ]
  [ -z "$(ls -A "${DEST}/db-1.sql.gz")" ]
}

@test "the copy is private whatever the umask: the file kubectl cp opens is the 0600 one mktemp made" {
  umask 000
  STUB_DURING="${BATS_TEST_TMPDIR}/during" run bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [ "${status}" -eq 0 ]
  [[ "$(sed -n 2p "${BATS_TEST_TMPDIR}/during")" == "-rw-------"* ]]
}

@test "the fetch pod passes the restricted Pod Security profile, which the chart's database namespace enforces" {
  run bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [ "${status}" -eq 0 ]
  jq -e '.spec.securityContext | .runAsNonRoot == true and .seccompProfile.type == "RuntimeDefault"' "${STUB_OVERRIDES}"
  jq -e '.spec.containers | length == 1 and (.[0].securityContext | .allowPrivilegeEscalation == false and .capabilities.drop == ["ALL"])' "${STUB_OVERRIDES}"
}

@test "the fetch pod takes the CronJob's affinity, so it runs on the node that has the volume; without one it gets none" {
  STUB_AFFINITY='{"podAffinity":{"requiredDuringSchedulingIgnoredDuringExecution":[{"topologyKey":"kubernetes.io/hostname"}]}}' \
    run bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [ "${status}" -eq 0 ]
  stub_called "kubectl get cronjob -n fx-db ${CJ} --request-timeout=30s -o jsonpath={.spec.jobTemplate.spec.template.spec.affinity}"
  jq -e '.spec.affinity.podAffinity.requiredDuringSchedulingIgnoredDuringExecution[0].topologyKey == "kubernetes.io/hostname"' "${STUB_OVERRIDES}"
  run bash "${SCRIPT}" -n fx-db --dest "${DEST}"
  [ "${status}" -eq 0 ]
  jq -e '.spec | has("affinity") | not' "${STUB_OVERRIDES}"
}

@test "--verbose shows the kubectl reads as ▷ lines on stderr; stdout is the same without it (time stamps aside)" {
  export LIB_TS=0 # no clock times: the two runs may fall into different seconds
  run --separate-stderr bash "${SCRIPT}" -n fx-db --dest "${DEST}/xa"
  [ "${status}" -eq 0 ]
  plain_out="$(sed -E 's/[0-9]{8}-[0-9]{6}/STAMP/g' <<<"${output//xa/x}")"
  [[ "${stderr}" != *"▷"* ]]
  run --separate-stderr bash "${SCRIPT}" -n fx-db --dest "${DEST}/xb" -v
  [ "${status}" -eq 0 ]
  out="$(sed -E 's/[0-9]{8}-[0-9]{6}/STAMP/g' <<<"${output//xb/x}")"
  [ "${out}" = "${plain_out}" ]
  [[ "${stderr}" == *"▷ kubectl config current-context"* ]]
}

@test "a release called shop gets its own CronJob and PVC, and --help says so" {
  DEPLOY_RELEASE=shop run bash "${SCRIPT}" --env dev --dry-run
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"ns=shop-dev-db  cronjob=shop-pg-backup  "* ]]
  [[ "${output}" == *"would mount shop-pg-backup-pvc in "* ]]
  run bash "${SCRIPT}" --help
  [[ "${output}" == *"default: <fullname>-pg-backup)"* && "${output}" == *"default: <fullname>-pg-backup-pvc)"* ]]
}

@test "without --env a fullnameOverride in any values.<env>.yaml stops before any call: --env or --cronjob and --pvc" {
  local chart="${BATS_TEST_TMPDIR}/chart"
  mkdir -p "${chart}"
  : >"${chart}/values.yaml"
  printf 'fullnameOverride: kept-name\n' >"${chart}/values.production.yaml"
  LIB_CHART_DIR="${chart}" run bash "${SCRIPT}" -n fx-db --cronjob only-one
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"values.production.yaml sets fullnameOverride"*"--env"*"--cronjob and --pvc"* ]]
  [ ! -s "${STUB_LOG}" ]
  LIB_CHART_DIR="${chart}" run bash "${SCRIPT}" -n fx-db --cronjob cj --pvc pv --dest "${DEST}" --dry-run
  [ "${status}" -eq 0 ]
}
