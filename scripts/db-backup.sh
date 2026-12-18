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
#   Success: the objects are deleted. Ctrl-C / TERM: the same clean-up runs (it honours
#   --no-cleanup), a half-copied dump is removed, exit 130 / 143. Failure: the objects are
#   kept for debugging and the exact `kubectl delete` to remove them is printed.
#
# Why the fetch pod?
#   The backup Job writes to a PVC, then exits — and `kubectl cp` cannot reach a
#   completed pod. So we attach a tiny running pod to the SAME PVC (on the same node, and within the
#   "restricted" Pod Security profile that the chart's database namespace enforces), copy the file,
#   and throw the pod away. The PVC name and mount path are configurable.
#
# Inputs (flags)
#   -e, --env ENV          dev|qa|production — DB namespace from the chart convention
#   -n, --namespace NS     target namespace (default: <release>-<env>-db / services.yaml)
#       --cronjob NAME     CronJob to trigger (default: your-service-name-pg-backup)
#       --pvc NAME         backup PVC (default: your-service-name-pg-backup-pvc)
#       --mount PATH        PVC mount path inside the fetch pod (default: /backup)
#       --dest DIR          where to write the dump (default: ./backups)
#       --fetch-image IMG   image for the fetch pod (default: busybox:1.36)
#       --no-cleanup        keep the one-shot Job + fetch pod for debugging
#       --timeout SECS      wait timeout (default: 300)
#       --dry-run          print each command, execute nothing
#   -h, --help
# ===========================================================================
if [ -z "${BASH_VERSION:-}" ]; then exec bash "$0" "$@"; fi
set -Eeuo pipefail
set -o errtrace

# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
trap 'lib_err_trap "db-backup" "${LINENO}" "${BASH_COMMAND}" "$?"' ERR
# A signal exits 128+N (INT 130, TERM 143) after the normal clean-up and removing a dump this run was copying.
on_signal() {
  trap '' INT TERM   # a second signal must not cut the clean-up short
  INTERRUPTED="true"
  echo; log_err "interrupted — aborting"
  if [ "${COPY_STARTED}" = "true" ]; then rm -f "${DEST_FILE}" || true; fi
  cleanup_backup || true
  exit "$1"
}
trap 'on_signal 130' INT
trap 'on_signal 143' TERM

# ---- Defaults ---------------------------------------------------------------
DEPLOY_ENV=""
NAMESPACE=""
CRONJOB="your-service-name-pg-backup"
PVC="your-service-name-pg-backup-pvc"
MOUNT="/backup"
DEST="./backups"
FETCH_IMAGE="busybox:1.36"
CLEANUP="true"
TIMEOUT_SECONDS="300"
DRY_RUN="${DRY_RUN:-false}"
JOB_NAME=""
FETCH_POD=""
DEST_FILE=""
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
  -e, --env ENV         dev|qa|production — DB namespace from the chart convention
  -n, --namespace NS    target namespace (default: <release>-<env>-db / services.yaml)
      --cronjob NAME    CronJob to trigger (default: your-service-name-pg-backup)
      --pvc NAME        backup PVC (default: your-service-name-pg-backup-pvc)
      --mount PATH      PVC mount path in the fetch pod (default: /backup)
      --dest DIR        where to write the dump (default: ./backups)
      --fetch-image IMG image for the fetch pod (default: busybox:1.36)
      --no-cleanup      keep the one-shot Job + fetch pod for debugging
      --timeout SECS    wait timeout (default: 300)
      --dry-run         print each command, execute nothing
  -h, --help            show this help
EOF
}

# ---- Flags ------------------------------------------------------------------
while [[ $# -gt 0 ]]; do
  case "$1" in
    -e|--env)        DEPLOY_ENV="$2"; shift 2 ;;
    -n|--namespace)  NAMESPACE="$2"; shift 2 ;;
    --cronjob)       CRONJOB="$2"; shift 2 ;;
    --pvc)           PVC="$2"; shift 2 ;;
    --mount)         MOUNT="$2"; shift 2 ;;
    --dest)          DEST="$2"; shift 2 ;;
    --fetch-image)   FETCH_IMAGE="$2"; shift 2 ;;
    --no-cleanup)    CLEANUP="false"; shift ;;
    --timeout)       TIMEOUT_SECONDS="$2"; shift 2 ;;
    --dry-run)       DRY_RUN="true"; shift ;;
    -h|--help)       print_usage; exit 0 ;;
    *) die "Unknown option: $1 (try --help)" ;;
  esac
done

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
  base="$(python3 - "${LIB_SERVICES_YAML}" <<'PY'
import sys, yaml
print((yaml.safe_load(open(sys.argv[1])) or {}).get("namespace", "") or "")
PY
)"
  [ -n "${base}" ] || die "no namespace: pass --namespace or --env"
  [[ "${base}" == *-db ]] || base="${base}-db"
  NAMESPACE="${base}"
}

# ---- Cleanup of whatever we created (best-effort, on any exit) ----------------
cleanup_backup() {
  [ "${CLEANUP}" = "true" ] || return 0
  if [ "${POD_MADE}" = "true" ]; then
    run kubectl delete pod -n "${NAMESPACE}" "${FETCH_POD}" >/dev/null 2>&1 || true
  fi
  if [ "${JOB_MADE}" = "true" ]; then
    run kubectl delete job -n "${NAMESPACE}" "${JOB_NAME}" >/dev/null 2>&1 || true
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
  # A copy that did not finish must not leave half a dump under the final name.
  if [ "${COPY_STARTED}" = "true" ]; then rm -f "${DEST_FILE}" || true; fi
  if [ "${BACKUP_OK}" = "true" ]; then
    cleanup_backup || true
  elif [ "${rc}" -ne 0 ]; then
    [ "${INTERRUPTED}" = "true" ] || log_err "db-backup failed during step '${STEP}' (exit ${rc})"
    # Only objects whose create/run succeeded exist; the names are free text, so print them shell-quoted.
    local objs=""
    [ "${JOB_EXISTS}" != "true" ] || objs="job/$(printf '%q' "${JOB_NAME}")"
    [ "${POD_EXISTS}" != "true" ] || objs="${objs:+${objs} }pod/$(printf '%q' "${FETCH_POD}")"
    if [ -n "${objs}" ] && [ "${INTERRUPTED}" != "true" ]; then
      log_warn "kept for debugging: ${objs}"
      log_meta "  remove with: kubectl -n $(printf '%q' "${NAMESPACE}") delete ${objs} --ignore-not-found"
    fi
  fi
  exit "${rc}"
}
trap on_exit EXIT

# ---- Preflight --------------------------------------------------------------
need_cmd kubectl
resolve_namespace
# A unique, timestamped name for the one-shot Job + fetch pod.
STAMP="$(date +%Y%m%d-%H%M%S)"
JOB_NAME="${CRONJOB}-ondemand-${STAMP}"
FETCH_POD="backup-fetch-${STAMP}"

STEP="trigger"
# ---- 1. trigger -------------------------------------------------------------
lib_banner "db-backup" "ns=${NAMESPACE}  cronjob=${CRONJOB}  job=${JOB_NAME}"
log_step "kubectl create job -n ${NAMESPACE} ${JOB_NAME} --from=cronjob/${CRONJOB}"
JOB_MADE="true"
run kubectl create job -n "${NAMESPACE}" "${JOB_NAME}" --from="cronjob/${CRONJOB}"
JOB_EXISTS="true"

# ---- 2. wait for completion -------------------------------------------------
STEP="wait for the Job"
log_step "waiting up to ${TIMEOUT_SECONDS}s for ${JOB_NAME} to complete"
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
STEP="fetch pod"
mkdir -p "${DEST}"
lib_sep "fetch from PVC ${PVC} @ ${MOUNT}"
# The backup volume is ReadWriteOnce, so the pod must run on the node that has it. The CronJob's own affinity says which
# one (the chart puts it next to PostgreSQL): copy it. A CronJob without an affinity gives an empty answer.
affinity="$(run kubectl get cronjob -n "${NAMESPACE}" "${CRONJOB}" -o jsonpath='{.spec.jobTemplate.spec.template.spec.affinity}')"
affinity_field=""
[ -z "${affinity}" ] || affinity_field="\"affinity\":${affinity},"
POD_MADE="true"
log_step "starting fetch pod ${FETCH_POD} (image ${FETCH_IMAGE})"
run kubectl run "${FETCH_POD}" -n "${NAMESPACE}" --image="${FETCH_IMAGE}" \
    --restart=Never --overrides="{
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
run kubectl wait -n "${NAMESPACE}" --for=condition=ready "pod/${FETCH_POD}" --timeout="${TIMEOUT_SECONDS}s"

log_step "listing backups in ${MOUNT}"
run kubectl exec -n "${NAMESPACE}" "${FETCH_POD}" -- ls -1 "${MOUNT}" || true

# Copy the newest .sql.gz (or .dump) out of the volume.
dump="$(run kubectl exec -n "${NAMESPACE}" "${FETCH_POD}" -- \
          sh -c 'ls -1t '"${MOUNT}"'/*.sql.gz '"${MOUNT}"'/*.dump 2>/dev/null | head -n1' || true)"
[ -n "${dump}" ] || die "no backup file found in ${MOUNT} (check the job ran)"
log_info "fetching ${dump}"
STEP="copy the dump"
DEST_FILE="${DEST}/$(basename "${dump}")"
COPY_STARTED="true"
# The target is the file's name: kubectl cp opens it for writing, and fails on a directory ("is a directory").
run kubectl cp -n "${NAMESPACE}" "${FETCH_POD}:${dump}" "${DEST_FILE}"
if [ -f "${DEST_FILE}" ]; then
  COPY_STARTED="false"   # the dump is finished: no signal removes it from here on
  log_ok "backup saved to ${DEST_FILE}"
else
  die "copy failed"
fi

# ---- 4. done ---------------------------------------------------------------
BACKUP_OK="true"   # arms the EXIT trap to clean up the Job + fetch pod
log_ok "db-backup complete → ${DEST_FILE}"
if [ "${CLEANUP}" = "true" ]; then log_meta "Job + fetch pod removed (--no-cleanup to keep them)"; fi
