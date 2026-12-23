#!/usr/bin/env bash
# your-service-name — adaptable service template (see wiki/getting-started.md)
# ===========================================================================
# db-backup.sh — trigger the pg-backup CronJob and fetch the dump
# ===========================================================================
# Purpose
#   Take an on-demand PostgreSQL backup the same way the scheduled one does, then
#   copy the resulting dump off the backup PersistentVolume to your laptop:
#     1. create a one-shot Job from the pg-backup CronJob
#     2. wait for that Job to finish (condition=complete)
#     3. mount the backup PVC in a short-lived "fetch" pod and copy the dump out
#     4. delete the fetch pod and the one-shot Job (unless --no-cleanup)
#   The dump is written private (mode 0600, a --dest directory made here is 0700) to a hidden temporary name in
#   --dest, and gets its final name with one rename, only after `kubectl cp` exited 0, the file is not empty and its
#   size equals the size in the Pod (read before the copy, under `timeout 30` in the Pod; not readable: a warning,
#   the backup is kept). An earlier dump with the final
#   name is replaced only by that rename. An existing --dest keeps its mode; a warning if group or others can write.
#   Success: the objects are deleted. Ctrl-C / TERM: the same clean-up runs (it honours
#   --no-cleanup), the temporary copy is removed (a finished or earlier dump never), exit 130 / 143. Failure: the objects are
#   kept for debugging and the exact `kubectl delete` to remove them is printed.
#
# Why the fetch pod?
#   The backup Job writes to a PVC, then exits — and `kubectl cp` cannot reach a
#   completed pod. So we attach a tiny running pod to the SAME PVC (on the same node, and within the
#   "restricted" Pod Security profile that the chart's database namespace enforces), copy the file,
#   and throw the pod away. The PVC name and mount path are configurable.
#
# Inputs (flags)
#   -e, --env ENV          dev|qa|prod — DB namespace from the chart convention
#   -n, --namespace NS     target namespace (default: <release>-<env>-db / services.yaml)
#       --cronjob NAME     CronJob to trigger (default: <fullname>-pg-backup)
#       --pvc NAME         backup PVC (default: <fullname>-pg-backup-pvc)
#       --mount PATH        PVC mount path inside the fetch pod (default: /backup)
#       --dest DIR          where to write the dump (default: ./backups)
#       --fetch-image IMG   image for the fetch pod (default: busybox:1.36)
#       --no-cleanup        keep the one-shot Job + fetch pod for debugging
#       --timeout SECS      wait timeout (default: 300)
#       --dry-run          print each command, execute nothing
#   -h, --help
#
# Writes (a real run)
#   a one-shot Job and a fetch pod in the DB namespace (both deleted at the end unless
#   --no-cleanup), and the dump file under --dest (the directory is created, 0700). The banner
#   and the step table go to stderr; the banner names the namespace, context and output
#   directory, never a connection string.
#
# Environment
#   DEPLOY_RELEASE                   release name, for the default namespace
#   DEPLOY_REQUEST_TIMEOUT_SECONDS   limit on the short kubectl calls that create or delete the Job and the pod
#                                    and read the CronJob's affinity (default: 30); a positive whole number of seconds, no leading zero,
#                                    else exit 2. The waits have --timeout; the kubectl exec calls and the copy of the
#                                    dump have no kubectl limit (a large database may take hours; kubectl does not
#                                    limit an exec at all; the size read in the Pod runs under `timeout 30` there).
#
# Exit codes: 0 ok; 1 failure (a Job that does not complete, no dump, a size mismatch); a failed kubectl
# call (the copy included) returns kubectl's own code;
# 2 bad DEPLOY_REQUEST_TIMEOUT_SECONDS; 127 kubectl missing; 130 on INT; 143 on TERM.
# ===========================================================================
if [ -z "${BASH_VERSION:-}" ]; then exec bash "$0" "$@"; fi
set -Eeuo pipefail
set -o errtrace

# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
: "${LIB_SERVICES_YAML?set by lib/common.sh}"
trap 'lib_err_trap "db-backup" "${LINENO}" "${BASH_COMMAND}" "$?"' ERR
# The step table (step_begin) registers `summary` with the library's cleanup registry, and that registry
# refuses to start when EXIT, INT or TERM already hold a trap. So start it now with a no-op hook, before
# the traps below, which then replace the library's. on_exit calls `summary` itself.
exit_hook_add true
trap - HUP # the library's HUP trap would skip the clean-up below; HUP keeps its default, as before
# standard S51: INT, TERM and EXIT keep their own traps instead of exit_hook_add's. The library runs a hook
# in a subshell after the fact, which cannot (1) name the failing STEP and print the `kubectl delete` that
# removes the kept objects, (2) remove the half-copied dump before the clean-up, (3) keep the "interrupted"
# line and the INT 130 / TERM 143 codes together with a second signal ignored for the whole clean-up.
# Each of those is pinned by a test; the step table is the only library part used.
# A signal exits 128+N (INT 130, TERM 143) after the normal clean-up and removing a dump this run was copying.
# drop_partial — remove the temporary copy. Only that name: the final name is never removed here, so a finished dump
# and an earlier dump survive any signal; a partial copy has the temporary name until the final rename.
drop_partial() {
  if [ "${COPY_STARTED}" = "true" ] && [ -n "${TMP_FILE}" ]; then rm -f "${TMP_FILE}" || true; fi
}
on_signal() {
  trap '' INT TERM # a second signal must not cut the clean-up short
  INTERRUPTED="true"
  echo
  log_err "interrupted — aborting"
  drop_partial
  cleanup_backup || true
  exit "$1"
}
trap 'on_signal 130' INT
trap 'on_signal 143' TERM

# ---- Defaults ---------------------------------------------------------------
DEPLOY_ENV=""
NAMESPACE=""
CRONJOB="" # empty: from the chart's name, after the flags
PVC=""
MOUNT="/backup"
DEST="./backups"
FETCH_IMAGE="busybox:1.36"
CLEANUP="true"
TIMEOUT_SECONDS="300"
DRY_RUN="${DRY_RUN:-false}"
KC_LIMIT=""
STEP_OPEN="false"
JOB_NAME=""
FETCH_POD=""
DEST_FILE=""
TMP_FILE=""
COPY_STARTED="false"
JOB_MADE="false"
POD_MADE="false"
JOB_EXISTS="false"
POD_EXISTS="false"
STEP="preflight"
INTERRUPTED="false"

print_usage() {
  cat <<'EOF'
Usage: db-backup.sh [options]

Options:
  -e, --env ENV         dev|qa|prod — DB namespace from the chart convention
  -n, --namespace NS    target namespace (default: <release>-<env>-db / services.yaml)
      --cronjob NAME    CronJob to trigger (default: <fullname>-pg-backup)
      --pvc NAME        backup PVC (default: <fullname>-pg-backup-pvc)
      --mount PATH      PVC mount path in the fetch pod (default: /backup)
      --dest DIR        where to write the dump (default: ./backups)
      --fetch-image IMG image for the fetch pod (default: busybox:1.36)
      --no-cleanup      keep the one-shot Job + fetch pod for debugging
      --timeout SECS    wait timeout (default: 300)
      --dry-run         print each command, execute nothing
  -v, --verbose         show each kubectl read (▷ lines on stderr)
  -h, --help            show this help
EOF
}

# ---- Flags ------------------------------------------------------------------
ORIG_ARGS=("$@") # the run banner shows the command as typed
while [[ $# -gt 0 ]]; do
  case "$1" in
    -e | --env)
      lib_refuse_old_env "$2"
      DEPLOY_ENV="$2"; shift 2
      ;;
    -n | --namespace)
      NAMESPACE="$2"; shift 2
      ;;
    --cronjob)
      CRONJOB="$2"; shift 2
      ;;
    --pvc)
      PVC="$2"; shift 2
      ;;
    --mount)
      MOUNT="$2"; shift 2
      ;;
    --dest)
      DEST="$2"; shift 2
      ;;
    --fetch-image)
      FETCH_IMAGE="$2"; shift 2
      ;;
    --no-cleanup)
      CLEANUP="false"; shift
      ;;
    --timeout)
      TIMEOUT_SECONDS="$2"; shift 2
      ;;
    --dry-run)
      DRY_RUN="true"; shift
      ;;
    -v | --verbose)
      lib_verbose_on; shift
      ;;
    -h | --help)
      print_usage; exit 0
      ;;
    *) die "Unknown option: $1 (try --help)" ;;
  esac
done

if [ -z "${CRONJOB}" ] || [ -z "${PVC}" ]; then
  lib_need_env_for_names "${DEPLOY_ENV}" "--cronjob and --pvc"
  fullname="$(lib_release_fullname "${DEPLOY_ENV}")" || exit 2
  # The CronJob's name cuts the full name at 35 and drops a trailing - (chart.backupCronJobName); the PVC's does not.
  short="${fullname:0:35}"
  [ -n "${CRONJOB}" ] || CRONJOB="${short%-}-pg-backup"
  [ -n "${PVC}" ] || PVC="${fullname}-pg-backup-pvc"
fi

# ---- Check the request limit ----
need_request_limit
: "${DEPLOY_REQUEST_TIMEOUT_SECONDS?set by need_request_limit in lib/common.sh}"

# next_step NAME — name the step for the failure message (STEP) and, on a real run, in the step table.
next_step() {
  STEP="$1"
  [ "${DRY_RUN}" != "true" ] || return 0
  if [ "${STEP_OPEN}" = "true" ]; then step_end; fi
  step_begin "$1"
  STEP_OPEN="true"
}

# ---- Resolve namespace (override > chart convention > services.yaml) ---------
# The pg-backup CronJob lives in the DB namespace (chart.dbNamespace =
# <release>-<env>-db), so resolve THAT — not the app namespace.
resolve_namespace() {
  [ -n "${NAMESPACE}" ] && return 0
  if [ -n "${DEPLOY_ENV}" ]; then
    NAMESPACE="$(lib_helm_ns db "${DEPLOY_ENV}")"
    [ -n "${NAMESPACE}" ] || die "could not resolve db namespace for env '${DEPLOY_ENV}'"
    return 0
  fi
  # No --env: derive the db namespace from services.yaml (append -db if missing).
  need_cmd python3
  local base
  lib_services "${LIB_SERVICES_YAML}" "${DEPLOY_ENV}"
  : "${LIB_SERVICES_OUT?set by lib_services in lib/common.sh}"
  base="${LIB_SERVICES_OUT%%$'\n'*}"
  [ -n "${base}" ] || die "no namespace: pass --namespace or --env"
  [[ "${base}" == *-db ]] || base="${base}-db"
  NAMESPACE="${base}"
}

# ---- Cleanup of whatever we created (best-effort, on any exit) ----------------
cleanup_backup() {
  [ "${CLEANUP}" = "true" ] || return 0
  if [ "${POD_MADE}" = "true" ]; then
    run kubectl delete pod -n "${NAMESPACE}" "${FETCH_POD}" ${KC_LIMIT:+"${KC_LIMIT}"} >/dev/null 2>&1 || true
  fi
  if [ "${JOB_MADE}" = "true" ]; then
    run kubectl delete job -n "${NAMESPACE}" "${JOB_NAME}" ${KC_LIMIT:+"${KC_LIMIT}"} >/dev/null 2>&1 || true
  fi
}
# Only auto-cleanup on success; on error we keep things for debugging unless the
# trap path calls this. We gate with BACKUP_OK so a failure retains evidence.
BACKUP_OK="false"
# EXIT: success cleans up and says nothing more; a failure names the step and the exit code, and keeps the
# evidence; the original exit code is always the one the script returns.
on_exit() {
  local rc=$?
  trap - ERR
  drop_partial
  if [ "${BACKUP_OK}" = "true" ]; then
    cleanup_backup || true
  elif [ "${rc}" -ne 0 ]; then
    [ "${INTERRUPTED}" = "true" ] || log_err "db-backup failed during step '${STEP}' (exit ${rc})"
    # Only objects whose create/run succeeded exist; the names are free text, so print them shell-quoted.
    local objs=""
    [ "${JOB_EXISTS}" != "true" ] || objs="job/$(printf '%q' "${JOB_NAME}")"
    [ "${POD_EXISTS}" != "true" ] || objs="${objs:+${objs} }pod/$(printf '%q' "${FETCH_POD}")"
    # A create that was sent and did not return success (a request that hit the limit can still succeed on the
    # server) may have left an object behind that is not in the list above: say so, and how to look.
    if [ "${INTERRUPTED}" != "true" ]; then
      if [ "${JOB_MADE}" = "true" ] && [ "${JOB_EXISTS}" != "true" ]; then
        log_warn "kubectl create job did not return success; the Job $(printf '%q' "${JOB_NAME}") may exist on the server"
        log_meta "  check with: kubectl -n $(printf '%q' "${NAMESPACE}") get job $(printf '%q' "${JOB_NAME}") --ignore-not-found" >&2
      fi
      if [ "${POD_MADE}" = "true" ] && [ "${POD_EXISTS}" != "true" ]; then
        log_warn "kubectl run did not return success; the pod $(printf '%q' "${FETCH_POD}") may exist on the server"
        log_meta "  check with: kubectl -n $(printf '%q' "${NAMESPACE}") get pod $(printf '%q' "${FETCH_POD}") --ignore-not-found" >&2
      fi
    fi
    if [ -n "${objs}" ] && [ "${INTERRUPTED}" != "true" ]; then
      log_warn "kept for debugging: ${objs}"
      log_meta "  remove with: kubectl -n $(printf '%q' "${NAMESPACE}") delete ${objs} --ignore-not-found"
    fi
  fi
  # The step table: a step still open counts as failed; a non-zero exit fails the table.
  summary "${rc}" || true
  exit "${rc}"
}
trap on_exit EXIT

# ---- Preflight --------------------------------------------------------------
need_cmd kubectl
resolve_namespace
# A short kubectl call gets a limit; a wait never does (it has --timeout), nor do the exec calls and the copy
# of the dump (they touch the volume). A dry run prints the commands without it, as it always did.
if [ "${DRY_RUN}" != "true" ]; then KC_LIMIT="--request-timeout=${DEPLOY_REQUEST_TIMEOUT_SECONDS}s"; fi
# A unique, timestamped name for the one-shot Job + fetch pod.
STAMP="$(date +%Y%m%d-%H%M%S)"
JOB_NAME="${CRONJOB}-ondemand-${STAMP}"
FETCH_POD="backup-fetch-${STAMP}"

# ---- 1. trigger -------------------------------------------------------------
# The context is read on a live run only (a dry run calls no kubectl). Never a user or a connection string.
CONTEXT="(dry run)"
if [ "${DRY_RUN}" != "true" ]; then
  CONTEXT="$(run_read kubectl config current-context 2>/dev/null || true)"
  CONTEXT="${CONTEXT:-unknown}"
fi
run_banner "db-backup" "ns=${NAMESPACE}  cronjob=${CRONJOB}  job=${JOB_NAME}  context=${CONTEXT}  out=${DEST}" -- ${ORIG_ARGS[@]+"${ORIG_ARGS[@]}"}
next_step "trigger"
log_step "kubectl create job -n ${NAMESPACE} ${JOB_NAME} --from=cronjob/${CRONJOB}"
JOB_MADE="true"
run kubectl create job -n "${NAMESPACE}" "${JOB_NAME}" --from="cronjob/${CRONJOB}" ${KC_LIMIT:+"${KC_LIMIT}"}
JOB_EXISTS="true"

# ---- 2. wait for completion -------------------------------------------------
next_step "wait for the Job"
log_step "waiting up to ${TIMEOUT_SECONDS}s for ${JOB_NAME} to complete"
# S95: a wait must not run in a dry run, so it stays on run
if ! run kubectl wait -n "${NAMESPACE}" --for=condition=complete \
  "job/${JOB_NAME}" --timeout="${TIMEOUT_SECONDS}s"; then
  log_err "backup job ${JOB_NAME} did not complete — inspect with:"
  log_meta "  kubectl -n ${NAMESPACE} logs job/${JOB_NAME}"
  die "backup job failed"
fi
log_ok "backup job complete"

# Under --dry-run the commands above were only printed; stop before the fetch
# (which needs real cluster output to locate the dump).
if [ "${DRY_RUN}" = "true" ]; then
  log_warn "dry-run: would mount ${PVC} in ${FETCH_POD}, copy the newest dump to ${DEST}, then clean up"
  exit 0
fi

# ---- 3. fetch the dump off the PVC via a short-lived pod ----------------------
next_step "fetch pod"
# A dump holds the whole database: a directory made here is 0700 (mode set, not the caller's umask); an existing one
# keeps its mode, with a warning when group or others can write to it (ls -l fields 6 and 9; the same on Linux and macOS).
if [ -d "${DEST}" ]; then
  dest_mode="$(ls -ldL -- "${DEST}")" # -L: a symlinked --dest is judged by its target; a sticky directory (t, T) is not warned about
  if { [ "${dest_mode:5:1}" = "w" ] || [ "${dest_mode:8:1}" = "w" ]; } && [ "${dest_mode:9:1}" != "t" ] && [ "${dest_mode:9:1}" != "T" ]; then
    log_warn "${DEST} is writable by group or others: they can replace or delete the dump (chmod go-w it)"
  fi
else
  # shellcheck disable=SC2174 # -m on the deepest directory only is wanted: parents keep the caller's umask
  mkdir -p -m 700 "${DEST}"
fi
lib_sep "fetch from PVC ${PVC} @ ${MOUNT}"
# The backup volume is ReadWriteOnce, so the pod must run on the node that has it. The CronJob's own affinity says which
# one (the chart puts it next to PostgreSQL): copy it. A CronJob without an affinity gives an empty answer.
# S95: a dry run must not call the cluster, so this read stays on run
affinity="$(run kubectl get cronjob -n "${NAMESPACE}" "${CRONJOB}" ${KC_LIMIT:+"${KC_LIMIT}"} -o jsonpath='{.spec.jobTemplate.spec.template.spec.affinity}')"
affinity_field=""
[ -z "${affinity}" ] || affinity_field="\"affinity\":${affinity},"
POD_MADE="true"
log_step "starting fetch pod ${FETCH_POD} (image ${FETCH_IMAGE})"
run kubectl run "${FETCH_POD}" -n "${NAMESPACE}" --image="${FETCH_IMAGE}" \
  --restart=Never ${KC_LIMIT:+"${KC_LIMIT}"} --overrides="{
      \"spec\":{${affinity_field}
        \"securityContext\":{\"runAsNonRoot\":true,\"runAsUser\":10001,\"runAsGroup\":999,\"fsGroup\":999,
          \"seccompProfile\":{\"type\":\"RuntimeDefault\"}},
        \"containers\":[{\"name\":\"fetch\",\"image\":\"${FETCH_IMAGE}\",
          \"command\":[\"sleep\",\"3600\"],
          \"securityContext\":{\"allowPrivilegeEscalation\":false,\"capabilities\":{\"drop\":[\"ALL\"]}},
          \"volumeMounts\":[{\"name\":\"backup\",\"mountPath\":\"${MOUNT}\"}]}],
        \"volumes\":[{\"name\":\"backup\",\"persistentVolumeClaim\":{\"claimName\":\"${PVC}\"}}]
      }}" >/dev/null
POD_EXISTS="true"
log_step "waiting for fetch pod to be Ready"
# S95: a wait must not run in a dry run, so it stays on run
run kubectl wait -n "${NAMESPACE}" --for=condition=ready "pod/${FETCH_POD}" --timeout="${TIMEOUT_SECONDS}s"

log_step "listing backups in ${MOUNT}"
run kubectl exec -n "${NAMESPACE}" "${FETCH_POD}" -- ls -1 "${MOUNT}" || true

# Copy the newest .sql.gz (or .dump) out of the volume.
dump="$(run kubectl exec -n "${NAMESPACE}" "${FETCH_POD}" -- \
  sh -c 'ls -1t '"${MOUNT}"'/*.sql.gz '"${MOUNT}"'/*.dump 2>/dev/null | head -n1' || true)"
[ -n "${dump}" ] || die "no backup file found in ${MOUNT} (check the job ran)"
log_info "fetching ${dump}"
next_step "copy the dump"
DEST_FILE="${DEST}/$(basename "${dump}")"
[ ! -d "${DEST_FILE}" ] || die "${DEST_FILE} is a directory"
# The size in the Pod, read before the copy, with a limit inside the Pod (kubectl does not limit an exec): stat when the
# image has it, else wc -c (busybox reads the whole file). Not readable: warn, do not fail. A dump that is still growing
# when its size is read (tar has read the length) passes the check although it is incomplete: the chart's job renames a
# finished .partial file, so only a custom CronJob that writes under the final name is exposed.
# shellcheck disable=SC2016 # the Pod's shell expands $1, not this one
remote_size="$(run kubectl exec -n "${NAMESPACE}" "${FETCH_POD}" -- timeout 30 sh -c 'stat -c %s "$1" 2>/dev/null || wc -c < "$1"' sh "${dump}" 2>/dev/null || true)"
remote_size="${remote_size//[[:space:]]/}"
# The copy goes to a temporary name in the same directory (mktemp: 0600, unguessable, made by this run; kubectl cp opens
# that file and keeps its mode, so no umask is needed), and the final name appears with one rename, after the copy exited
# 0 and the size matches. An earlier dump with the final name is replaced only by that rename. The subshell ignores
# INT and TERM so Ctrl-C cannot land between the file being made and TMP_FILE being set.
COPY_STARTED="true"
TMP_FILE="$(
  trap '' INT TERM
  mktemp "${DEST}/.$(basename "${dump}").XXXXXX"
)"
run kubectl cp -n "${NAMESPACE}" "${FETCH_POD}:${dump}" "${TMP_FILE}"
[ -s "${TMP_FILE}" ] || die "copy failed"
if [[ "${remote_size}" =~ ^[0-9]+$ ]]; then
  local_size="$(wc -c <"${TMP_FILE}")"
  local_size="$((local_size))" # BSD wc pads with spaces
  [ "${local_size}" -eq "$((10#${remote_size}))" ] || die "copy incomplete: ${local_size} of ${remote_size} bytes"
else
  log_warn "could not read the size of ${dump} in the Pod: the copy is not checked against it"
fi
[ ! -d "${DEST_FILE}" ] || die "${DEST_FILE} is a directory" # again: one may have appeared during the copy
mv -f -- "${TMP_FILE}" "${DEST_FILE}"
COPY_STARTED="false" # the dump is finished: no signal removes anything from here on
log_ok "backup saved to ${DEST_FILE}"

# ---- 4. done ---------------------------------------------------------------
if [ "${STEP_OPEN}" = "true" ]; then
  step_end
  STEP_OPEN="false"
fi
BACKUP_OK="true" # arms the EXIT trap to clean up the Job + fetch pod
log_ok "db-backup complete → ${DEST_FILE}"
if [ "${CLEANUP}" = "true" ]; then log_meta "Job + fetch pod removed (--no-cleanup to keep them)"; fi
