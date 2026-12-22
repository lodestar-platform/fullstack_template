#!/usr/bin/env bash
# migration-job-lib.sh — source me. Look up and wait for a release's migration Job (helm + kubectl).
#
# The chart creates one Job per release revision (<fullname>-migrate-r<N>, kept up to 24 hours), so
# "the" migration Job is the one NAMED IN THE RELEASE'S CURRENT MANIFEST (`helm get manifest`, the Job
# labelled component=migration), never "the newest one in the namespace": after a manual rollback the
# newest kept Job can be a Failed one from the revision that was rolled back.
#
# Convention: on success stdout holds the result; on failure stdout holds a one-line message and the
# status is non-zero, so a caller under `set -e` writes `out="$(f ...)" || rc=$?` and is never aborted.
# Status: 0 ok, 3 no such release, 4 helm or kubectl failed, 5 the manifest has no migration Job;
# migration_job_lib::wait adds 1 (Job Failed) and 2 (not finished, or no Job object).
#
#   migration_job_lib::name   NAMESPACE RELEASE            the manifest's migration Job name
#   migration_job_lib::status NAMESPACE RELEASE            "name|succeeded|failed|FailedCondition" (empty: Job gone, e.g. TTL)
#   migration_job_lib::wait   NAMESPACE RELEASE SECONDS    waits for Complete or Failed
#   migration_job_lib::logs   NAMESPACE RELEASE [LINES]    bounded log tail of its Pods (default 50)
#   migration_job_lib::report NAMESPACE RELEASE            status line and logs of the manifest's Job; always returns 0
#   migration_job_lib::report_newest NAMESPACE RELEASE     the same for the NEWEST Job of the release (after a failed deploy was rolled back)
#   migration_job_lib::purge_failed NAMESPACE RELEASE      delete Failed migration Jobs of THIS release (first install)
#   migration_job_lib::events NAMESPACE JOB                the Job's conditions and the events of the Job and of each Pod
#                                                     it created (events outlast the Pods); both reports print it
# MIGRATION_POLL_SLEEP (3) is the seconds between polls in migration_job_lib::wait: a whole number (0.5 is an
# arithmetic error there, which a caller reads as "the Job failed").

# The reads go through run_read (S95, --verbose). A caller that sourced only this file gets a plain read.
declare -F run_read >/dev/null || run_read() { "$@"; }

migration_job_lib::name() {
  local ns="$1" release="$2" out rc=0
  out="$(run_read helm get manifest "${release}" -n "${ns}" 2>&1)" || rc=$?
  if ((rc != 0)); then
    if grep -qi "not found" <<<"${out}"; then
      echo "no release ${release} in ${ns}"; return 3
    fi
    echo "helm get manifest failed: $(tail -n 1 <<<"${out}")"; return 4
  fi
  local name
  name="$(awk '
    function flush() { if (kind == "Job" && mig && name != "") found = name; kind = ""; mig = 0; name = "" }
    /^---/ { flush(); next }
    /^kind: / { kind = $2 }
    /^  name: / && name == "" { name = $2 }
    /^    app.kubernetes.io\/component: migration/ { mig = 1 }
    END { flush(); if (found != "") print found }' <<<"${out}")"
  if [[ -z "${name}" ]]; then
    echo "the manifest of release ${release} has no migration Job"; return 5
  fi
  echo "${name}"
}

migration_job_lib::status() {
  local ns="$1" release="$2" name out rc=0
  name="$(migration_job_lib::name "${ns}" "${release}")" || {
    rc=$?
    echo "${name}"; return "${rc}"
  }
  out="$(run_read kubectl -n "${ns}" get job "${name}" -o jsonpath='{.metadata.name}{"|"}{.status.succeeded}{"|"}{.status.failed}{"|"}{.status.conditions[?(@.type=="Failed")].status}' 2>&1)" || rc=$?
  if ((rc != 0)); then
    if grep -qi "notfound\|not found" <<<"${out}"; then return 0; fi
    echo "kubectl get job ${name} failed: $(tail -n 1 <<<"${out}")"; return 4
  fi
  echo "${out}"
}

migration_job_lib::wait() {
  local ns="$1" release="$2" seconds="$3" row name ok failed cond waited rc start=${SECONDS} slept=0
  while :; do
    rc=0
    row="$(migration_job_lib::status "${ns}" "${release}")" || rc=$?
    if ((rc != 0)); then
      echo "${row}"; return "${rc}"
    fi
    if [[ -n "${row}" ]]; then
      IFS='|' read -r name ok failed cond <<<"${row}"
      if [[ "${ok}" == "1" ]]; then
        echo "migration job ${name} completed"; return 0
      fi
      if [[ "${cond}" == "True" ]]; then
        echo "migration job ${name} failed (failed pods: ${failed:-0})"; return 1
      fi
    fi
    # The longer of the real time and the sleeps asked for: a poll sleep of 0 must not keep the wait from ending,
    # and a sleep that returns at once (a test's stand-in) still counts for what it was asked.
    waited=$((SECONDS - start))
    ((waited >= slept)) || waited=${slept}
    if ((waited >= seconds)); then
      if [[ -z "${row}" ]]; then
        echo "no migration job found for release ${release} in ${ns}"
      else echo "migration job ${name:-?} did not finish within ${seconds}s"; fi
      return 2
    fi
    # shellcheck disable=SC2034  # read by run_read in the calls below
    local LIB_VERBOSE=false # --verbose shows the reads of the first round only
    sleep "${MIGRATION_POLL_SLEEP:-3}"
    slept=$((slept + ${MIGRATION_POLL_SLEEP:-3}))
  done
}

migration_job_lib::logs() {
  local name
  name="$(migration_job_lib::name "$1" "$2")" || {
    echo "${name}"; return 0
  }
  run_read kubectl -n "$1" logs -l "job-name=${name}" --tail "${3:-50}" --all-containers=true --ignore-errors=true 2>&1 || true
}

migration_job_lib::report() {
  local row rc=0 name
  row="$(migration_job_lib::status "$1" "$2")" || rc=$?
  if ((rc != 0)); then
    echo "migration job: ${row}"; return 0
  fi
  if [[ -z "${row}" ]]; then
    echo "migration job: none found for release $2 in $1 (removed after its TTL?)"; return 0
  fi
  name="${row%%|*}"
  echo "migration job: ${row}  (name|succeeded|failed|FailedCondition)"
  run_read kubectl -n "$1" get job "${name}" -o wide 2>&1 || true
  echo "migration job logs (last 50 lines per Pod):"
  migration_job_lib::logs "$1" "$2" 50
  migration_job_lib::events "$1" "${name}"
}

# The Pods are found by the Job's "Created pod: <name>" events, so a Pod already removed (the Job's deadline
# or backoff deletes them) still has its events (an image pull error, a failed probe) printed.
migration_job_lib::events() {
  local ns="$1" job="$2" job_events pods pod
  echo "migration job ${job} conditions:"
  run_read kubectl -n "${ns}" get job "${job}" -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.reason}: {.message}{"\n"}{end}' 2>&1 || true
  # A cluster bootstrapped before the deployer's Role listed events: one line, no forbidden errors.
  if [[ "$(run_read kubectl auth can-i list events -n "${ns}" 2>/dev/null)" != yes ]]; then
    echo "events: not readable by the deployer (its Role needs list on events: re-run scripts/k8s-bootstrap.sh)"
    return 0
  fi
  echo "migration job ${job} events:"
  job_events="$(run_read kubectl -n "${ns}" get events --field-selector "involvedObject.name=${job},involvedObject.kind=Job" 2>&1)" || true
  echo "${job_events}"
  pods="$({
    grep -o 'Created pod: [^ ]*' <<<"${job_events}" | cut -d' ' -f3
    run_read kubectl -n "${ns}" get pods -l "job-name=${job}" -o 'jsonpath={range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null
  } | sort -u)" || true
  for pod in ${pods}; do
    echo "events of Pod ${pod}:"
    run_read kubectl -n "${ns}" get events --field-selector "involvedObject.name=${pod},involvedObject.kind=Pod" 2>&1 || true
  done
}

# For the report after a FAILED deploy only. `--rollback-on-failure` has already acted, so the release
# is gone (failed first install) or back on the previous revision, and its manifest no longer names the
# Job that failed. The failed Job is still there (helm.sh/resource-policy keep), so take the NEWEST
# migration Job of this release by creationTimestamp. Always returns 0.
migration_job_lib::report_newest() {
  local ns="$1" release="$2" out rc=0 row name
  out="$(run_read kubectl -n "${ns}" get job -l "app.kubernetes.io/component=migration,app.kubernetes.io/instance=${release}" \
    --sort-by=.metadata.creationTimestamp \
    -o jsonpath='{range .items[*]}{.metadata.name}{"|"}{.status.succeeded}{"|"}{.status.failed}{"|"}{.status.conditions[?(@.type=="Failed")].status}{"\n"}{end}' 2>&1)" || rc=$?
  if ((rc != 0)); then
    echo "migration job: kubectl get job failed: $(tail -n 1 <<<"${out}")"; return 0
  fi
  row="$(tail -n 1 <<<"${out}")"
  if [[ -z "${row}" ]]; then
    echo "migration job: none found for release ${release} in ${ns}"; return 0
  fi
  name="${row%%|*}"
  echo "migration job: ${row}  (name|succeeded|failed|FailedCondition)"
  run_read kubectl -n "${ns}" get job "${name}" -o wide 2>&1 || true
  echo "migration job logs (last 50 lines per Pod):"
  run_read kubectl -n "${ns}" logs -l "job-name=${name}" --tail 50 --all-containers=true --ignore-errors=true 2>&1 || true
  migration_job_lib::events "${ns}" "${name}"
}

# A failed FIRST install is uninstalled, so the retry is revision 1 again and renders the same Job name;
# Helm would adopt the kept, Failed Job and the retry would fail at once. Delete this release's Failed Jobs.
migration_job_lib::purge_failed() {
  local ns="$1" release="$2" out rc=0 name cond
  out="$(run_read kubectl -n "${ns}" get job -l "app.kubernetes.io/component=migration,app.kubernetes.io/instance=${release}" \
    -o jsonpath='{range .items[*]}{.metadata.name}{"|"}{.status.conditions[?(@.type=="Failed")].status}{"\n"}{end}' 2>&1)" || rc=$?
  if ((rc != 0)); then
    echo "could not list migration Jobs of ${release}: $(tail -n 1 <<<"${out}")"; return 4
  fi
  while IFS='|' read -r name cond; do
    [[ "${cond}" == "True" && -n "${name}" ]] || continue
    echo "deleting the Failed migration Job ${name} of ${release} (first install; a retry would adopt it)"
    kubectl delete job "${name}" -n "${ns}" 2>&1 || true
  done <<<"${out}"
}
