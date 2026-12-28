#!/usr/bin/env bash
# kind-forward.sh — run one command against the release `make kind-deploy` leaves in fst, through
# port-forwards, the way an operator reaches it.
#
# As the bootstrap's deployer (its deploy-ops rights include port-forward; kind-deploy.sh step 6 checks
# them), `kubectl port-forward` to the backend and the frontend Services, each on a loopback port kubectl
# picks at run time. It waits until each answers its health route, exports the URLs below, runs the
# command and stops the forwards on every exit path (EXIT trap; INT and TERM stop the command too).
#
# Public on kind is the frontend Service. kind has no Gateway controller; the frontend is the edge the
# chart renders there: it serves the pages and forwards /api/v1, /api/docs and /api/openapi.json to BACKEND_URL,
# the WAF when it is on (kind-deploy.sh leaves it on). So the public forward goes frontend, WAF, backend.
#
# A release whose frontend is the static site (frontend.kind astro, read from the manifest) never proxies the
# API, so public is a test-only edge router (tests/utils/edge_router.py) with the chart's edge.routes: the
# backend routes go to the WAF forward (the backend forward without a WAF), the rest to the frontend forward.
# It exports FRONTEND_KIND=astro and E2E_TARGET_URL (= PUBLIC_URL) and no NEXT_DEPLOYMENT_ID; FRONTEND_HOST
# and FRONTEND_PORT are the router's, as the public address.
#
# A release whose manifest (`helm get manifest`, read once) has no frontend (frontend.kind none): public is the WAF forward
# when the manifest has a WAF, else the backend forward; FRONTEND_HOST/FRONTEND_PORT and NEXT_DEPLOYMENT_ID are not set.
# Exports: API_VERSION (the release's ConfigMap), BACKEND_HOST/BACKEND_PORT (the backend forward),
#   PUBLIC_HOST/PUBLIC_PORT/PUBLIC_URL and FRONTEND_HOST/FRONTEND_PORT (the frontend forward),
#   SMOKE_BASE_URL and DAST_TARGET_URL (= PUBLIC_URL), NEXT_DEPLOYMENT_ID (derived, as Dockerfile.frontend
#   does, from the version and revision labels of the image the frontend Pod runs, read on its kind node)
#   and LIVE_TARGET=deployed (the live suites skip what needs a local build).
# Logs: each run writes one log per forward, <name>-<pid>.log, to $RUNNER_TEMP/kind-forward when RUNNER_TEMP
#   is set (the kind job's failure dump prints every run's), else to a temporary directory; on a failure
#   this run's are printed here too.
# Root on the node: the deployment id is read with `docker exec` and `crictl inspecti` on the kind node,
#   outside the deployer's identity; it is read-only, kind nodes only (fst-*), and reads the image that runs.
# Env: KIND_FORWARD_TIMEOUT_SECONDS (seconds a forward has to start and answer, default 60).
#   DEPLOY_REQUEST_TIMEOUT_SECONDS (the limit on each short kubectl read and on the docker exec, default 30; a
#   positive whole number, no leading zero, else exit 2). It is never put on a port-forward or on the command.
# Exit codes: 0 ok; the command's own code if it fails; 1 a check or a forward failed; 2 usage or a bad
#   timeout; 127 a missing tool; 130 / 143 / 129 stopped by INT / TERM / HUP (the command and the forwards are
#   stopped first). On a stop or failure the order is: stop the command, stop the forwards, wait for them,
#   print this run's logs, remove the temporary folder.
#
# Usage: kind-forward.sh [--] COMMAND [ARG...]
set -Eeuo pipefail
set -o errtrace

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=/dev/null
source "${REPO_ROOT}/scripts/lib/common.sh"
trap 'lib_err_trap "kind-forward" "${LINENO}" "${BASH_COMMAND}" "$?"' ERR
# shellcheck source=/dev/null
source "${REPO_ROOT}/scripts/lib/kind.sh"
# shellcheck source=/dev/null
source "${REPO_ROOT}/scripts/lib/manifest.sh"
: "${CLUSTER?set by lib/kind.sh}" "${CONTEXT?set by lib/kind.sh}" "${KIND_DIR?set by lib/kind.sh}"
lib_default_release
: "${DEPLOY_RELEASE?set by lib_default_release}"
RELEASE="${DEPLOY_RELEASE}"
NAMESPACE="${RELEASE}-local"
GROUP=system:authenticated
usage() { sed -n '2,/^[^#]/{/^#/s/^# \{0,1\}//p}' "${BASH_SOURCE[0]}"; }
# Only the first word: a later -h belongs to the command.
case "${1:-}" in -h | --help)
  usage; exit 0
  ;;
esac
# KIND_FORWARD_TIMEOUT is the old name of KIND_FORWARD_TIMEOUT_SECONDS; it is read for one minor release.
[[ -n "${KIND_FORWARD_TIMEOUT_SECONDS:-}" || -z "${KIND_FORWARD_TIMEOUT:-}" ]] || {
  echo "⚠ KIND_FORWARD_TIMEOUT is deprecated and goes at the next minor release: use KIND_FORWARD_TIMEOUT_SECONDS" >&2
  KIND_FORWARD_TIMEOUT_SECONDS="${KIND_FORWARD_TIMEOUT}"
}
TIMEOUT="${KIND_FORWARD_TIMEOUT_SECONDS:-60}"
REQUEST_SECONDS="${DEPLOY_REQUEST_TIMEOUT_SECONDS-30}" # set but empty is refused below

[[ "${1:-}" != -- ]] || shift
[[ $# -gt 0 ]] || LIB_EXIT=2 die "kind-forward: usage: kind-forward.sh [--] COMMAND [ARG...]"
[[ "${TIMEOUT}" =~ ^[1-9][0-9]*$ ]] || LIB_EXIT=2 die "kind-forward: KIND_FORWARD_TIMEOUT_SECONDS must be a positive number of seconds"
[[ "${REQUEST_SECONDS}" =~ ^[1-9][0-9]*$ ]] || LIB_EXIT=2 die "kind-forward: DEPLOY_REQUEST_TIMEOUT_SECONDS must be a positive whole number of seconds (no leading zero); unset it for the default 30"
LIMIT="--request-timeout=${REQUEST_SECONDS}s"
need_tool kubectl helm jq yq curl docker node ps

# The temporary folder and the forwards end through one exit hook (it runs in a subshell: it reads these
# variables as they are when it runs, and it cannot wait for a child of the script, so it polls).
if [[ -n "${RUNNER_TEMP:-}" ]]; then
  LOGS="${RUNNER_TEMP}/kind-forward"
  mkdir -p "${LOGS}"
else LOGS="$(mktemp -d)"; fi
pids=()
cmd_pid=""
rc=0
succeeded=false # true only when the command ended with 0: otherwise this run's logs are printed
# shellcheck disable=SC2329 # called by cleanup, which the exit hook runs
alive() {
  local st
  st="$(ps -o stat= -p "$1" 2>/dev/null)" || return 1
  [[ -n "${st}" && "${st}" != Z* ]]
}
# A process is signalled only while it is a child of this script, so a reused PID is never hit.
# shellcheck disable=SC2329 # called by cleanup, which the exit hook runs
mine() { [[ "$(ps -o ppid= -p "$1" 2>/dev/null | tr -d ' ')" == "$$" ]]; }
# shellcheck disable=SC2329 # run by the exit hook
cleanup() {
  # A second signal must not cut the cleanup short (the hook runner restores the defaults in here).
  trap '' INT TERM HUP
  # $! is the last background process started: one that was started but not yet noted in cmd_pid or pids,
  # when a signal came between the two, is stopped too.
  local last="${!:-}" pid i stop=() known
  [[ -z "${cmd_pid}" ]] || stop+=("${cmd_pid}")
  known=" ${cmd_pid} ${pids[*]} "
  [[ -z "${last}" || "${known}" == *" ${last} "* ]] || stop+=("${last}")
  stop+=("${pids[@]}")
  for pid in "${stop[@]}"; do
    ! mine "${pid}" || kill "${pid}" 2>/dev/null || true
  done
  for pid in "${stop[@]}"; do
    for ((i = 0; i < 50; i++)); do
      { mine "${pid}" && alive "${pid}"; } || break
      sleep 0.1
    done
    ! { mine "${pid}" && alive "${pid}"; } || kill -KILL "${pid}" 2>/dev/null || true
  done
  if [[ "${succeeded}" != true ]]; then
    for log in "${LOGS}"/*-"$$".log; do [[ ! -f "${log}" ]] || {
      echo "--- ${log}" >&2
      cat "${log}" >&2
    }; done
  fi
  rm -f "${LOGS}/version-$$.err"
  [[ -n "${RUNNER_TEMP:-}" ]] || rm -rf "${LOGS}"
}
exit_hook_add cleanup

# ---- fst's kubeconfig only, its one context, the pinned kubectl for the server's minor --------
[[ -f "${KIND_DIR}/kubeconfig" ]] || die "kind-forward: no ${KIND_DIR}/kubeconfig: run make kind-up and make kind-deploy first"
export KUBECONFIG="${KIND_DIR}/kubeconfig"
[[ "$(kubectl config get-contexts -o name)" == "${CONTEXT}" ]] || die "kind-forward: refusing: ${KUBECONFIG} holds other contexts than ${CONTEXT}"
# kubectl's reason is kept: without it a server that does not answer shows only an empty minor version.
version_json="$(kubectl version -o json "${LIMIT}" 2>"${LOGS}/version-$$.err")" ||
  die "kind-forward: the server does not answer: $(tail -n 1 "${LOGS}/version-$$.err")"
server="$(jq -r '.serverVersion.minor' <<<"${version_json}" | tr -cd '0-9')"
pin="$(kind::kubectl_pin "${server}")"
[[ -n "${pin}" ]] || die "kind-forward: no pinned kubectl for a 1.${server} server (tools/kind-nodes.tsv)"
# shellcheck disable=SC2016 # yq's own variables, not the shell's
deployer="$(yq ea '. as $i ireduce ({}; . * $i) | .tenant.deployer.name' "${REPO_ROOT}/infra/k8s/bootstrap/values.yaml" \
  "${REPO_ROOT}/infra/k8s/bootstrap/values.local.yaml")"
as_deployer=(--context "${CONTEXT}" -n "${NAMESPACE}" --as "${deployer}" --as-group "${GROUP}")
kc() { "${pin}" "${as_deployer[@]}" "$@"; }
# A short read: it has the request limit. Never the port-forward, which runs as long as the command does.
kcs() { kc "$@" "${LIMIT}"; }
# The docker exec has the same limit when timeout exists.
limited() { if command -v timeout >/dev/null 2>&1; then timeout "${REQUEST_SECONDS}" "$@"; else "$@"; fi; }

forward() { # name, health path: starts the forward and sets the port variable <name>_port
  local name="$1" path="$2" svc_port log port="" end=$((SECONDS + TIMEOUT))
  svc_port="$(kcs get "service/${fullname}-${name}" -o jsonpath='{.spec.ports[?(@.name=="http")].port}')"
  [[ -n "${svc_port}" ]] || die "kind-forward: the ${fullname}-${name} Service has no http port"
  log="${LOGS}/${name}-$$.log"
  echo "== $(date -u +%FT%TZ) ${name}: $*" >>"${log}"
  # The binary itself in the background, not kc: a backgrounded function is a subshell, and killing
  # that would leave kubectl running.
  "${pin}" "${as_deployer[@]}" port-forward --address 127.0.0.1 "service/${fullname}-${name}" ":${svc_port}" >>"${log}" 2>&1 &
  pids+=($!)
  until [[ -n "${port}" ]]; do
    port="$(sed -n 's/^Forwarding from 127\.0\.0\.1:\([0-9]*\) .*/\1/p' "${log}" | tail -n 1)"
    [[ -n "${port}" ]] && break
    kill -0 "${pids[-1]}" 2>/dev/null || die "kind-forward: the ${name} port-forward exited: $(tail -n 5 "${log}")"
    ((SECONDS < end)) || die "kind-forward: the ${name} port-forward did not start in ${TIMEOUT} s"
    sleep 0.2
  done
  until curl --noproxy '*' -fsS -o /dev/null --max-time 5 "http://127.0.0.1:${port}${path}" 2>>"${log}"; do
    ((SECONDS < end)) || die "kind-forward: ${name} did not answer http://127.0.0.1:${port}${path} in ${TIMEOUT} s"
    sleep 0.5
  done
  printf -v "${name}_port" '%s' "${port}"
}

backend_port="" frontend_port="" waf_port=""
# The release's own manifest says what it has (frontend.kind none renders no frontend): a frontend the
# manifest has but the cluster lost is an error below, never an API-only run. Without a frontend the public
# forward is what serves the API (the WAF when the manifest has one, else the backend); no deployment id.
manifest="$(limited helm --kube-context "${CONTEXT}" --kube-as-user "${deployer}" --kube-as-group "${GROUP}" -n "${NAMESPACE}" get manifest "${RELEASE}")" ||
  die "kind-forward: cannot read the manifest of release ${RELEASE} in ${NAMESPACE} (helm get manifest)"
fullname="$(manifest::fullname <<<"${manifest}")" || die "kind-forward: the manifest of release ${RELEASE} has no backend Service"
API_VERSION="$(kcs get "configmap/${fullname}-config" -o jsonpath='{.data.API_VERSION}')"
[[ -n "${API_VERSION}" ]] || die "kind-forward: the ${fullname}-config ConfigMap has no API_VERSION"
forward backend "/api/${API_VERSION}/health"
if ! manifest::has_component frontend <<<"${manifest}"; then
  public_port="${backend_port}"
  if manifest::has_component waf <<<"${manifest}"; then
    forward waf "/api/${API_VERSION}/health"
    public_port="${waf_port}"
  fi
  export API_VERSION LIVE_TARGET=deployed
  export BACKEND_HOST=127.0.0.1 BACKEND_PORT="${backend_port}"
  export PUBLIC_HOST=127.0.0.1 PUBLIC_PORT="${public_port}" PUBLIC_URL="http://127.0.0.1:${public_port}"
  export SMOKE_BASE_URL="${PUBLIC_URL}" DAST_TARGET_URL="${PUBLIC_URL}"
  echo "kind-forward: backend http://127.0.0.1:${backend_port}, public ${PUBLIC_URL} (no frontend)"
elif grep -Eq '^[[:space:]]*app\.kubernetes\.io/frontend-kind:[[:space:]]*"?astro"?[[:space:]]*$' <<<"${manifest}"; then
  need_tool python3
  forward frontend /healthz
  api_port="${backend_port}"
  if manifest::has_component waf <<<"${manifest}"; then
    forward waf "/api/${API_VERSION}/health"
    api_port="${waf_port}"
  fi
  # The chart's edge.routes, as the Gateway would apply them.
  routes="$(yq '.edge.routes[] | .path + " " + .service' "${REPO_ROOT}/charts/app/values.yaml")"
  args=()
  while read -r path service; do
    case "${service}" in
      backend) args+=("${path}=127.0.0.1:${api_port}") ;;
      frontend) args+=("${path}=127.0.0.1:${frontend_port}") ;;
      *) die "kind-forward: the chart's edge.routes name a service this script does not forward: '${service}'" ;;
    esac
  done <<<"${routes}"
  log="${LOGS}/edge-$$.log"
  echo "== $(date -u +%FT%TZ) edge: $*" >>"${log}"
  # -P: the command's directory is never on the module path.
  PYTHONPATH="${REPO_ROOT}" python3 -P -m tests.utils.edge_router 0 "${args[@]}" >>"${log}" 2>&1 &
  pids+=($!)
  edge_port="" end=$((SECONDS + TIMEOUT))
  until [[ -n "${edge_port}" ]]; do
    edge_port="$(sed -n 's/^Listening on 127\.0\.0\.1:\([0-9]*\)$/\1/p' "${log}" | tail -n 1)"
    [[ -n "${edge_port}" ]] && break
    kill -0 "${pids[-1]}" 2>/dev/null || die "kind-forward: the edge router exited: $(tail -n 5 "${log}")"
    ((SECONDS < end)) || die "kind-forward: the edge router did not start in ${TIMEOUT} s"
    sleep 0.2
  done
  for path in /healthz "/api/${API_VERSION}/health"; do
    curl --noproxy '*' -fsS -o /dev/null --max-time 5 "http://127.0.0.1:${edge_port}${path}" 2>>"${log}" ||
      die "kind-forward: the edge router did not answer ${path}"
  done

  unset NEXT_DEPLOYMENT_ID # Next.js only
  export API_VERSION LIVE_TARGET=deployed FRONTEND_KIND=astro
  export BACKEND_HOST=127.0.0.1 BACKEND_PORT="${backend_port}"
  export PUBLIC_HOST=127.0.0.1 PUBLIC_PORT="${edge_port}" FRONTEND_HOST=127.0.0.1 FRONTEND_PORT="${edge_port}"
  export PUBLIC_URL="http://127.0.0.1:${edge_port}"
  export SMOKE_BASE_URL="${PUBLIC_URL}" DAST_TARGET_URL="${PUBLIC_URL}" E2E_TARGET_URL="${PUBLIC_URL}"
  echo "kind-forward: backend http://127.0.0.1:${backend_port}, public ${PUBLIC_URL} (edge router, static frontend)"
else
  forward frontend /api/healthz

  # The deployment id of the running frontend image: its labels, on the kind node the Pod runs on.
  image="$(kcs get "deployment/${fullname}-frontend" -o jsonpath='{.spec.template.spec.containers[?(@.name=="frontend")].image}')"
  node="$(kcs get pods -l app.kubernetes.io/component=frontend -o jsonpath='{.items[0].spec.nodeName}')"
  [[ "${node}" == "${CLUSTER}"-* ]] || die "kind-forward: the frontend Pod's node '${node}' is not a node of ${CLUSTER}"
  inspect="$(limited docker exec "${node}" crictl inspecti -o json "${image}")" || {
    drc=$?
    ((drc != 124)) || die "kind-forward: docker exec on ${node} took longer than ${REQUEST_SECONDS} s (DEPLOY_REQUEST_TIMEOUT_SECONDS)"
    die "kind-forward: docker exec crictl inspecti on ${node} failed (exit ${drc})"
  }
  labels="$(jq -c '.info.imageSpec.config.Labels // {}' <<<"${inspect}")"
  version="$(jq -r '."org.opencontainers.image.version" // ""' <<<"${labels}")"
  revision="$(jq -r '."org.opencontainers.image.revision" // ""' <<<"${labels}")"
  [[ -n "${version}${revision}" ]] || die "kind-forward: the image ${image} has no version or revision label"
  NEXT_DEPLOYMENT_ID="$(node "${REPO_ROOT}/frontend-nextjs/scripts/deployment-id.mjs" "${version}" "${revision}")"

  export API_VERSION NEXT_DEPLOYMENT_ID LIVE_TARGET=deployed
  export BACKEND_HOST=127.0.0.1 BACKEND_PORT="${backend_port}"
  export PUBLIC_HOST=127.0.0.1 PUBLIC_PORT="${frontend_port}" FRONTEND_HOST=127.0.0.1 FRONTEND_PORT="${frontend_port}"
  export PUBLIC_URL="http://127.0.0.1:${frontend_port}"
  export SMOKE_BASE_URL="${PUBLIC_URL}" DAST_TARGET_URL="${PUBLIC_URL}"
  echo "kind-forward: backend http://127.0.0.1:${backend_port}, public ${PUBLIC_URL}, deployment id ${NEXT_DEPLOYMENT_ID}"
fi
"$@" &
cmd_pid=$!
wait "${cmd_pid}" || rc=$?
cmd_pid=""
((rc != 0)) || succeeded=true
exit "${rc}"
