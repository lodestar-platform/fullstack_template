#!/usr/bin/env bash
# deploy-verify.sh — read-only post-deploy sweep of one Helm release (kubectl, plus `helm get manifest` for the migration Job).
#
# Checks (the first failure exits 1):
#   1. the release is `deployed`: its newest Helm release Secret (the highest version label) has status=deployed.
#      A failed or unfinished upgrade fails here, although the revision before it is still `deployed`.
#      Only the labels of the release Secrets are read, never their data.
#   2. the migration Job named in the release manifest (one per revision), if it still exists, completed. Its helm
#      and kubectl calls get the DEPLOY_REQUEST_TIMEOUT_SECONDS limit: a silent API ends the check, naming the
#      question that got no answer.
#   3. every Pod of the release is Running and Ready, and no container is in CrashLoopBackOff (init containers
#      too: it fails at once, naming Pod, container and restart count). Which Pods count: not one being deleted, not a
#      Succeeded one, not a Failed one the cluster removed (Evicted, Terminated, NodeShutdown, NodeLost,
#      NodeAffinity, Preempting, Shutdown, UnexpectedAdmissionError and the kubelet's OutOf... refusals: one warning names it); any other Failed Pod fails at once. A Pending Pod, a
#      Pod of an unknown phase and a Running Pod that is not Ready are waited for, polled each second, for at most
#      READY_WAIT_SECONDS of real time. Then a Pod that is Pending only because no node can take it
#      (PodScheduled False) is a warning when its component has a Ready Pod; any other Pod that is not Ready fails
#      the run, with the reason its container gives (ImagePullBackOff and the like). The same for a Pod that has its
#      node but is still starting (Pending with every container waiting for nothing, ContainerCreating or
#      PodInitializing; or Running with a container that is not Ready and has started false, and no restart anywhere):
#      a warning while its component has a Ready Pod. A Running container that has started and is not Ready is a
#      sick Pod and fails.
#      A Job's Pods are left out: check 2 judges this
#      revision's migration Job, and an earlier revision's Failed Job keeps its Failed Pods (resource-
#      policy keep, until its TTL), which would otherwise fail every deploy after a failed migration
#   4. every Pod of each component that check 3 counted runs the expected image DIGEST (the Pod's imageID). The
#      Pods of checks 4 and 5 are exactly those: a Pod that shows up later (the autoscaler) is named in one
#      warning and not judged; a counted Pod that is deleted meanwhile is skipped. Each component needs at least one.
#   5. the backend and frontend health routes answer: EVERY counted Pod of the component is asked, one after the
#      other, over a port-forward with the runner's curl (no proxy is used), so no command runs inside a Pod
#      and no ingress is needed. A Pod that went away meanwhile (the API says it is gone or being deleted) is
#      skipped, but at least one Pod per component must answer. Only the components of the list that have a
#      health route (backend, frontend) are asked; the others are named on stderr, and the last line names those
#      of the list ("all checks passed; no health route asked for: worker"). A list with neither passes.
# Pods being deleted (deletionTimestamp set) are skipped in checks 3 to 5: after `helm --wait` the old
# ReplicaSet's pods can still be draining with the old image. Checks 3 to 5 select this release's Pods
# only (app.kubernetes.io/instance=RELEASE): the preview namespace holds one release per pull request,
# and another release's Pods must neither fail nor pass this one's checks.
#
# Usage: deploy-verify.sh [--release R] [--namespace N] [--name L] [--components "a b"] [-h|--help]
#
# Inputs, flags win over env (a missing or malformed one exits 2):
#   --release R        RELEASE        Helm release name
#   --namespace N      NAMESPACE      app namespace of the release
#   --name L           SERVICE_NAME   value of the app.kubernetes.io/name label (default: RELEASE)
#   --components "a b" COMPONENTS     components to check (default: "backend frontend"; "backend" when the release renders no frontend); each a lower-case DNS label,
#                                     split on blanks (no pattern is expanded)
#   FRONTEND_KIND     FRONTEND_KIND  none or nextjs: the default list without reading the release manifest
#   <COMPONENT>_IMAGE_DIGEST          expected sha256:<64 hex> per component, env only; the name is the
#                                     component uppercased with non-alphanumerics as _ (web-ui: WEB_UI_...)
#   BACKEND_PORT (8000), FRONTEND_PORT (3000)   1 to 65535
#   API_VERSION (v1)                             v and a number, with an optional lower-case suffix (v2beta1)
#   READY_WAIT_SECONDS (60)            whole seconds of real time to wait for every Pod to be Running and Ready (0: do not wait)
#   DEPLOY_REQUEST_TIMEOUT_SECONDS (30)  limit of each short kubectl call (a positive whole number); the
#                                     port-forward has none
#   PF_WAIT_SECONDS (30)               whole seconds (at least 1) to wait for each port-forward to print its local port;
#                                     PF_WAIT_TRIES (0.2 s each) still works, deprecated
#
# Exit codes: 0 all checks passed; 1 a check failed; 2 misuse (the message and this usage go to stderr);
# 127 a tool is missing; 130 on INT and 143 on TERM, after the port-forward and its folder are removed.
set -Eeuo pipefail
set -o errtrace

# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"
# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/migration-job-lib.sh"
# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/../lib/manifest.sh"
trap 'lib_err_trap "deploy-verify" "${LINENO}" "${BASH_COMMAND}" "$?"' ERR

usage() { sed -n '/^# Usage:/,/^# Exit codes:/s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"; }
die_usage() {
  echo "deploy-verify: $*" >&2
  usage >&2; exit 2
}
# The library's `fail` only reports; this ends the run with the check's message, as before.
abort() {
  echo "ERROR: $*" >&2; exit 1
}
need_value() { [[ $# -ge 2 && -n "$2" ]] || die_usage "$1 needs a value"; }

RELEASE="${RELEASE:-}" NAMESPACE="${NAMESPACE:-}" SERVICE_NAME="${SERVICE_NAME:-}"
COMPONENTS="${COMPONENTS:-}"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --release)
      need_value "$@"
      RELEASE="$2"; shift 2
      ;;
    --namespace)
      need_value "$@"
      NAMESPACE="$2"; shift 2
      ;;
    --name)
      need_value "$@"
      SERVICE_NAME="$2"; shift 2
      ;;
    --components)
      need_value "$@"
      COMPONENTS="$2"; shift 2
      ;;
    -h | --help)
      usage; exit 0
      ;;
    *) die_usage "unknown argument: $1" ;;
  esac
done
[[ -n "${RELEASE}" ]] || die_usage "RELEASE (or --release) is required"
[[ -n "${NAMESPACE}" ]] || die_usage "NAMESPACE (or --namespace) is required"
SERVICE_NAME="${SERVICE_NAME:-${RELEASE}}"

# The default list: backend and frontend, but the backend alone for a release that renders no frontend
# (frontend.kind none). The release's manifest tells; FRONTEND_KIND (none or nextjs) overrides it, and
# a manifest that cannot be read keeps the default (check 1 and 2 then report the release).
if [[ -z "${COMPONENTS}" ]]; then
  COMPONENTS="backend frontend"
  kind="${FRONTEND_KIND:-}"
  if [[ -z "${kind}" ]]; then
    # shellcheck disable=SC2033  # the real helm: the wrapper of that name lives in a later subshell
    manifest="$(timeout --kill-after=2 "${DEPLOY_REQUEST_TIMEOUT_SECONDS:-30}" helm get manifest "${RELEASE}" -n "${NAMESPACE}" 2>/dev/null)" || manifest=""
    if [[ -n "${manifest}" ]] && ! manifest::has_component frontend <<<"${manifest}"; then kind=none; fi
  fi
  [[ "${kind}" != none ]] || COMPONENTS="backend"
fi

# The list is split on blanks, tabs and newlines: read -a does no pathname expansion.
# (-d '' reads the whole text, so a list on several lines is split too; read then returns 1 at the end of input).
read -r -d '' -a COMPONENT_LIST <<<"${COMPONENTS}" || true
((${#COMPONENT_LIST[@]} > 0)) || die_usage "COMPONENTS (or --components) names no component"
declare -A EXPECT=()
for c in "${COMPONENT_LIST[@]}"; do
  [[ "${c}" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || die_usage "component '${c}' must be a lower-case DNS label (a-z, 0-9, -)"
  var="${c^^}"
  var="${var//[^A-Z0-9_]/_}_IMAGE_DIGEST"
  [[ -n "${!var:-}" ]] || die_usage "${var} is required"
  [[ "${!var}" =~ ^sha256:[0-9a-f]{64}$ ]] || die_usage "${var} must be sha256:<64 hex>"
  EXPECT[${c}]="${!var}"
done

BACKEND_PORT="${BACKEND_PORT:-8000}" FRONTEND_PORT="${FRONTEND_PORT:-3000}"
for var in BACKEND_PORT FRONTEND_PORT; do
  [[ "${!var}" =~ ^[0-9]{1,5}$ ]] || die_usage "${var} must be a port from 1 to 65535"
  ((10#${!var} >= 1 && 10#${!var} <= 65535)) || die_usage "${var} must be a port from 1 to 65535"
  printf -v "${var}" '%d' "$((10#${!var}))"
done
API_VERSION="${API_VERSION:-v1}"
[[ "${API_VERSION}" =~ ^v[0-9]+[a-z0-9]*$ ]] || die_usage "API_VERSION must look like v1 or v2beta1"

if [[ -n "${PF_WAIT_TRIES:-}" ]]; then
  echo "⚠ PF_WAIT_TRIES is deprecated and goes at the next minor release: use PF_WAIT_SECONDS" >&2
  [[ "${PF_WAIT_TRIES}" =~ ^[0-9]+$ ]] || die_usage "PF_WAIT_TRIES must be a whole number"
  [[ -n "${PF_WAIT_SECONDS:-}" ]] || PF_WAIT_SECONDS=$(((10#${PF_WAIT_TRIES} + 4) / 5)) # tries of 0.2 s, rounded up
fi
PF_WAIT_SECONDS="${PF_WAIT_SECONDS:-30}"
[[ "${PF_WAIT_SECONDS}" =~ ^[0-9]+$ ]] || die_usage "PF_WAIT_SECONDS must be a whole number of seconds"
PF_WAIT_SECONDS=$((10#${PF_WAIT_SECONDS})) # a leading zero is not octal
((PF_WAIT_SECONDS > 0)) || die_usage "PF_WAIT_SECONDS must be at least 1"

READY_WAIT_SECONDS="${READY_WAIT_SECONDS-60}" # set but empty is refused
[[ "${READY_WAIT_SECONDS}" =~ ^[0-9]{1,6}$ ]] || die_usage "READY_WAIT_SECONDS must be a whole number of seconds (0: do not wait)"
READY_WAIT_SECONDS=$((10#${READY_WAIT_SECONDS}))

DEPLOY_REQUEST_TIMEOUT_SECONDS="${DEPLOY_REQUEST_TIMEOUT_SECONDS-30}" # set but empty is refused
[[ "${DEPLOY_REQUEST_TIMEOUT_SECONDS}" =~ ^[1-9][0-9]{0,5}$ ]] ||
  die_usage "DEPLOY_REQUEST_TIMEOUT_SECONDS must be a positive whole number of seconds (no leading zero); unset it for the default 30"

need_tool kubectl helm curl awk sed mktemp timeout

# K: a short call, with a request limit. KP: the port-forward, which has none.
K=(kubectl -n "${NAMESPACE}" "--request-timeout=${DEPLOY_REQUEST_TIMEOUT_SECONDS}s")
KP=(kubectl -n "${NAMESPACE}")

# The port-forward and its folder, removed on every way out (EXIT, INT, TERM: the library runs this hook).
PF_PID="" PF_DIR=""
# shellcheck disable=SC2329  # runs through exit_hook_add
pf_stop() {
  if [[ -n "${PF_PID}" ]]; then kill "${PF_PID}" 2>/dev/null || true; fi
  if [[ -n "${PF_DIR}" ]]; then rm -rf "${PF_DIR}"; fi
}
exit_hook_add pf_stop

echo "Verifying release ${RELEASE} in ${NAMESPACE}"

echo "== Check 1: Helm release status =="
found="$("${K[@]}" get secret -l "owner=helm,name=${RELEASE},status=deployed" -o name)" || abort "could not read the release Secrets of ${RELEASE}"
[[ -n "${found}" ]] || abort "release ${RELEASE} is not deployed"
# The newest revision is the highest version label (a number: 10 is newer than 9). Labels only, never the data.
revisions="$("${K[@]}" get secret -l "owner=helm,name=${RELEASE}" \
  -o jsonpath='{range .items[*]}{.metadata.labels.version}{"|"}{.metadata.labels.status}{"\n"}{end}')" || abort "could not read the release Secrets of ${RELEASE}"
newest=-1 newest_status=""
while IFS='|' read -r version rev_status; do
  [[ -n "${version}${rev_status}" ]] || continue
  [[ "${version}" =~ ^[0-9]{1,9}$ ]] || abort "a release Secret of ${RELEASE} has the version label '${version}', which is not a number"
  if ((10#${version} > newest)); then
    newest=$((10#${version}))
    newest_status="${rev_status}"
  fi
done <<<"${revisions}"
((newest >= 0)) || abort "release ${RELEASE} is not deployed"
[[ "${newest_status}" == "deployed" ]] ||
  abort "release ${RELEASE}: its newest revision ${newest} is ${newest_status:-without a status}, not deployed (see helm history ${RELEASE} -n ${NAMESPACE})"
echo "release deployed"

echo "== Check 2: Migration Job =="
# One Job per release revision stays until its TTL; this deploy's is the one the release manifest names.
# migration-job-lib.sh calls helm and kubectl without a limit; inside this subshell they are wrapped, so a
# silent API ends the check with the question that got no answer.
mig_rc=0
migs="$(
  # shellcheck disable=SC2329  # called by the two wrappers below, which migration-job-lib.sh calls
  limited() { # QUESTION CMD... : run CMD with the request limit
    local question="$1" rc=0
    shift
    timeout --kill-after=2 "${DEPLOY_REQUEST_TIMEOUT_SECONDS}" "$@" || rc=$?
    if ((rc == 124 || rc == 137)); then echo "no answer to ${question} within ${DEPLOY_REQUEST_TIMEOUT_SECONDS}s" >&2; fi
    return "${rc}"
  }
  # shellcheck disable=SC2329,SC2032  # called by migration-job-lib.sh; the timeout above runs the real helm
  helm() { limited "helm get manifest ${RELEASE}" helm "$@"; }
  # shellcheck disable=SC2329  # called by migration-job-lib.sh
  kubectl() { limited "kubectl get job (${NAMESPACE})" kubectl "$@"; }
  migration_job_lib::status "${NAMESPACE}" "${RELEASE}"
)" || mig_rc=$?
((mig_rc == 0)) || abort "migration job lookup failed: ${migs}"
migs="${migs#*|}"
if [[ -z "${migs}" ]]; then
  echo "no migration job (cleaned up after its TTL): ok"
else
  while IFS='|' read -r ok failed cond; do
    [[ "${ok}" == "1" ]] && continue
    if [[ "${cond}" == "True" || "${failed:-0}" != "0" ]]; then abort "migration job failed"; fi
    abort "migration job did not complete"
  done <<<"${migs}"
  echo "migration job completed"
fi

echo "== Check 3: Pod status =="
# One line a Pod: name|phase|deletionTimestamp|Ready|init containers|containers|status reason|PodScheduled|component.
# A container is NAME:WAITING-REASON:RESTARTS[:READY:STARTED] (the last two for the containers, not the init containers).
POD_FORMAT='{range .items[*]}{.metadata.name}{"|"}{.status.phase}{"|"}{.metadata.deletionTimestamp}{"|"}{.status.conditions[?(@.type=="Ready")].status}{"|"}'
POD_FORMAT+='{range .status.initContainerStatuses[*]}{.name}{":"}{.state.waiting.reason}{":"}{.restartCount}{" "}{end}{"|"}'
POD_FORMAT+='{range .status.containerStatuses[*]}{.name}{":"}{.state.waiting.reason}{":"}{.restartCount}{":"}{.ready}{":"}{.started}{" "}{end}{"|"}'
POD_FORMAT+='{.status.reason}{"|"}{.status.conditions[?(@.type=="PodScheduled")].status}{"|"}{.metadata.labels.app\.kubernetes\.io/component}{"\n"}{end}'
# The Pods that count: those Running and Ready at the end of check 3 (KEPT). Checks 4 and 5 judge exactly these.
# KNOWN holds every live Pod check 3 saw; a Pod that shows up later is named once and not judged.
declare -A KEPT=() KNOWN=() READY_IN=() LATE=()
# A Failed Pod with one of these reasons was removed by the cluster (eviction, node loss, preemption): it does not count.
GONE_REASONS=" Evicted Terminated NodeShutdown NodeLost NodeAffinity Preempting Shutdown UnexpectedAdmissionError "
# gone_reason REASON: true for those, and for the kubelet's refusals OutOfcpu, OutOfmemory, OutOfpods, OutOfephemeral-storage.
gone_reason() { [[ "${GONE_REASONS}" == *" ${1:-none} "* || "${1:-}" == OutOf* ]]; }
# crash_scan POD KIND TOKEN...: sets bad (once) for a container that waits in CrashLoopBackOff.
crash_scan() {
  local pod="$1" kind="$2" tok cname reason restarts
  shift 2
  for tok in "$@"; do
    IFS=: read -r cname reason restarts _ <<<"${tok}"
    if [[ "${reason}" == "CrashLoopBackOff" ]]; then
      bad="${bad:-Pod ${pod}: ${kind} ${cname} is in CrashLoopBackOff (restart count ${restarts:-0})}"
    fi
  done
}
# first_reason TOKEN...: the first waiting reason a container gives.
first_reason() {
  local tok cname reason
  for tok in "$@"; do
    IFS=: read -r cname reason _ <<<"${tok}"
    if [[ -n "${reason}" ]]; then
      echo "${reason}"; return 0
    fi
  done
}
# still_starting PHASE: true for a Pod that is in its start (reads init_toks and state_toks of pods_state): Pending with
# every container waiting for nothing or for ContainerCreating or PodInitializing, or Running with a container that is
# not Ready and has started false, and no restart anywhere. A missing started counts as started: that Pod is sick.
still_starting() {
  local phase="$1" tok cname reason restarts rdy started found=0
  for tok in ${init_toks[@]+"${init_toks[@]}"} ${state_toks[@]+"${state_toks[@]}"}; do
    IFS=: read -r cname reason restarts _ <<<"${tok}"
    ((${restarts:-0} == 0)) || return 1
  done
  if [[ "${phase}" == "Pending" ]]; then
    for tok in ${init_toks[@]+"${init_toks[@]}"} ${state_toks[@]+"${state_toks[@]}"}; do
      IFS=: read -r cname reason _ <<<"${tok}"
      [[ -z "${reason}" || "${reason}" == ContainerCreating || "${reason}" == PodInitializing ]] || return 1
    done
    return 0
  fi
  [[ "${phase}" == "Running" ]] || return 1
  for tok in ${state_toks[@]+"${state_toks[@]}"}; do
    IFS=: read -r cname reason restarts rdy started <<<"${tok}"
    [[ "${rdy}" == "true" ]] && continue
    [[ "${started}" == "false" ]] || return 1
    found=1
  done
  ((found == 1))
}
# pods_state: reads $pods; sets live, shown (a line a counted Pod), bad (the first hard failure), evicted (names),
# unsettled (one "name|phase|reason|scheduled|component|starting" for each Pod that is not Running and Ready) and KEPT, KNOWN, READY_IN.
pods_state() {
  local name phase deleting ready inits states sreason sched comp reason starting
  local -a init_toks state_toks
  live=0 shown="" bad="" evicted="" unsettled=()
  KEPT=() KNOWN=() READY_IN=()
  while IFS='|' read -r name phase deleting ready inits states sreason sched comp; do
    [[ -n "${name}" && -z "${deleting}" ]] || continue
    KNOWN[${name}]=1
    if [[ "${phase}" == "Succeeded" ]]; then continue; fi
    if [[ "${phase}" == "Failed" ]]; then
      if gone_reason "${sreason}"; then
        evicted+="${evicted:+ }${name}"
      else
        bad="${bad:-not all pods are Running (${name} is Failed${sreason:+: ${sreason}})}"
      fi
      continue
    fi
    live=$((live + 1))
    shown+="${name} ${phase}"$'\n'
    read -r -a init_toks <<<"${inits}"
    read -r -a state_toks <<<"${states}"
    crash_scan "${name}" "init container" ${init_toks[@]+"${init_toks[@]}"}
    crash_scan "${name}" "container" ${state_toks[@]+"${state_toks[@]}"}
    if [[ "${phase}" == "Running" && "${ready}" == "True" ]]; then
      KEPT[${name}]=1
      READY_IN["c:${comp}"]=1
    else
      reason="$(first_reason ${state_toks[@]+"${state_toks[@]}"} ${init_toks[@]+"${init_toks[@]}"})"
      starting=0
      if still_starting "${phase}"; then starting=1; fi
      unsettled+=("${name}|${phase}|${reason}|${sched}|${comp}|${starting}")
    fi
  done <<<"${pods}"
  if ((live == 0)); then bad="${bad:-not all pods are Running (none found)}"; fi
}
# settle: the wait is over. A Pod that is Pending only because no node can take it is a warning when its component has
# a Ready Pod (a cluster that adds a node needs minutes; helm's own wait has judged the rollout). So is a Pod that has
# its node but is still in its start (a new node pulls the image; a startupProbe allows minutes) while its component has
# a Ready Pod; see still_starting. Any other Pod that is not Ready fails the run, with the reason its container gives.
settle() {
  local entry name phase reason sched comp starting unsched="" starts="" pending="" notready=""
  for entry in "${unsettled[@]}"; do
    IFS='|' read -r name phase reason sched comp starting <<<"${entry}"
    if [[ "${phase}" == "Pending" && "${sched}" == "False" && -n "${READY_IN["c:${comp}"]:-}" ]]; then
      unsched+="${unsched:+ }${name}"
    elif [[ "${starting}" == "1" && -n "${READY_IN["c:${comp}"]:-}" ]]; then
      starts+="${starts:+ }${name}"
    elif [[ "${phase}" == "Running" ]]; then
      notready+="${notready:+ }${name}${reason:+ (${reason})}"
    else
      pending="${pending:-${name} is ${phase}${reason:+: ${reason}}}"
    fi
  done
  if [[ -n "${unsched}" ]]; then
    warn_line "no node can take Pod(s) ${unsched} yet (Pending, not scheduled); the others of their component are Ready: not judged"
  fi
  if [[ -n "${starts}" ]]; then
    warn_line "Pod(s) ${starts} still starting after ${READY_WAIT_SECONDS}s; the others of their component are Ready: not judged"
  fi
  if [[ -n "${pending}" ]]; then abort "not all pods are Running (${pending})"; fi
  if [[ -n "${notready}" ]]; then
    abort "not all pods are Ready after ${READY_WAIT_SECONDS}s (not Ready: ${notready}; look at kubectl -n ${NAMESPACE} describe pod NAME)"
  fi
}
wait_start=${SECONDS}
while :; do
  pods="$("${K[@]}" get pods -l "app.kubernetes.io/name=${SERVICE_NAME},app.kubernetes.io/instance=${RELEASE},!batch.kubernetes.io/job-name" \
    -o jsonpath="${POD_FORMAT}")" || abort "could not list the pods of ${RELEASE}"
  pods_state
  if [[ -n "${bad}" ]]; then
    printf '%s' "${shown}"
    abort "${bad}"
  fi
  ((${#unsettled[@]} > 0)) || break
  if ((SECONDS - wait_start >= READY_WAIT_SECONDS)); then break; fi
  sleep 1
done
printf '%s' "${shown}"
if [[ -n "${evicted}" ]]; then warn_line "Pod(s) ${evicted} failed and were removed by the cluster (evicted or node lost): not counted"; fi
if ((${#unsettled[@]} > 0)); then settle; fi
echo "all pods Running"

echo "== Check 4: Image digests =="
# kept_pod COMPONENT POD: true for a Pod that check 3 counted. A Pod it did not see is remembered as late; one it
# saw but did not count (removed, or waiting for a node) is skipped without a word (check 3 said it).
kept_pod() {
  if [[ -z "${KNOWN[$2]:-}" ]]; then
    LATE[$2]=1; return 1
  fi
  [[ -n "${KEPT[$2]:-}" ]]
}
for c in "${COMPONENT_LIST[@]}"; do
  lines="$("${K[@]}" get pods -l "app.kubernetes.io/component=${c},app.kubernetes.io/instance=${RELEASE}" \
    -o jsonpath='{range .items[*]}{.metadata.name}{"|"}{.metadata.deletionTimestamp}{"|"}{range .status.containerStatuses[*]}{.imageID}{" "}{end}{"\n"}{end}')" || abort "could not list the ${c} pods"
  seen=0
  while IFS='|' read -r pod deleting ids; do
    [[ -n "${pod}" && -z "${deleting}" ]] || continue
    kept_pod "${c}" "${pod}" || continue
    seen=$((seen + 1))
    [[ "${ids}" == *"@${EXPECT[${c}]} "* ]] || abort "${c} pod ${pod} digest mismatch (expected ${EXPECT[${c}]}, running ${ids% })"
    echo "  ${c} ${pod}: ${EXPECT[${c}]}"
  done <<<"${lines}"
  ((seen > 0)) || abort "no ${c} pods found"
done
echo "all running images match the expected digests"

echo "== Check 5: Health endpoints =="
# A 2xx is healthy. A 3xx is not (curl follows no redirect without -L), and neither is anything that
# fails to answer within 5 seconds. --noproxy: a proxy that answers must never stand in for the Pod.
http_ok() {
  local code
  code="$(curl -sS -o /dev/null -w '%{http_code}' --noproxy '*' --max-time 5 "$1" 2>/dev/null)" || return 1
  [[ "${code}" =~ ^2[0-9][0-9]$ ]]
}
# ask_pod POD PORT PATH: forward a random local port to the Pod, ask it, stop the forward. 0 answered 2xx, 1 not.
ask_pod() {
  local pod="$1" port="$2" path="$3" log local_port="" ok=1 i
  PF_DIR="$(mktemp -d)" # private (mode 700); removed with the forward
  log="${PF_DIR}/port-forward.log"
  : >"${log}" # the background child opens it later than the first read can come
  "${KP[@]}" port-forward "pod/${pod}" ":${port}" >"${log}" 2>&1 &
  PF_PID=$!
  for ((i = 0; i < PF_WAIT_SECONDS * 5; i++)); do
    local_port="$(sed -n '/^Forwarding from 127\.0\.0\.1:/{s/^Forwarding from 127\.0\.0\.1:\([0-9]*\) .*/\1/p;q;}' "${log}")"
    [[ -z "${local_port}" ]] || break
    kill -0 "${PF_PID}" 2>/dev/null || break
    sleep 0.2
  done
  if [[ -n "${local_port}" ]] && http_ok "http://127.0.0.1:${local_port}${path}"; then ok=0; fi
  kill "${PF_PID}" 2>/dev/null || true
  wait "${PF_PID}" 2>/dev/null || true
  rm -rf "${PF_DIR}"
  PF_PID="" PF_DIR=""
  return "${ok}"
}
# pod_gone POD: true when the API says the Pod does not exist or is being deleted. Any other answer, or an API error, is false.
pod_gone() {
  local out
  out="$("${K[@]}" get pod "$1" --ignore-not-found -o jsonpath='{.metadata.deletionTimestamp}{"|"}{.metadata.name}')" || return 1
  [[ -z "${out}" || -n "${out%%|*}" ]]
}
# health COMPONENT PORT PATH: every live Pod of the component, one after the other.
health() {
  local comp="$1" port="$2" path="$3" listing pod deleting asked=0 answered=0 rc
  listing="$("${K[@]}" get pods -l "app.kubernetes.io/component=${comp},app.kubernetes.io/instance=${RELEASE}" \
    -o jsonpath='{range .items[*]}{.metadata.name}{"|"}{.metadata.deletionTimestamp}{"\n"}{end}')" || abort "could not list the ${comp} pods"
  while IFS='|' read -r pod deleting; do
    [[ -n "${pod}" && -z "${deleting}" ]] || continue
    kept_pod "${comp}" "${pod}" || continue
    asked=$((asked + 1))
    rc=0
    ask_pod "${pod}" "${port}" "${path}" || rc=$?
    if ((rc == 0)); then
      answered=$((answered + 1)); continue
    fi
    if pod_gone "${pod}"; then
      warn_line "${comp} pod ${pod} is gone or being deleted: skipped"; continue
    fi
    abort "${comp} health failed (pod ${pod})"
  done <<<"${listing}"
  ((asked > 0)) || abort "no ${comp} pod to check"
  ((answered > 0)) || abort "no ${comp} pod answered the health route"
  echo "${comp} health: OK"
}
not_asked=() no_route=()
for c in "${COMPONENT_LIST[@]}"; do
  case "${c}" in
    backend) health backend "${BACKEND_PORT}" "/api/${API_VERSION}/health" ;;
    frontend) health frontend "${FRONTEND_PORT}" "/" ;;
    *)
      no_route+=("${c}")
      not_asked+=("${c} (no health route known)")
      ;;
  esac
done
for c in backend frontend; do
  [[ " ${COMPONENT_LIST[*]} " == *" ${c} "* ]] || not_asked+=("${c} (not in COMPONENTS)")
done
if ((${#not_asked[@]} > 0)); then echo "health not asked: ${not_asked[*]}" >&2; fi
if ((${#LATE[@]} > 0)); then
  warn_line "Pod(s) ${!LATE[*]} appeared after check 3 and were not judged (they get no traffic before they are Ready)"
fi

if ((${#no_route[@]} > 0)); then
  echo "== Verification complete: all checks passed; no health route asked for: ${no_route[*]} =="
else
  echo "== Verification complete: all checks passed =="
fi
