#!/usr/bin/env bash
# Adaptable service template (see wiki/getting-started.md)
# ===========================================================================
# cluster-check.sh — does this cluster offer what the chart needs?
# ===========================================================================
# Purpose
#   One line for each row of wiki/cluster-requirements.md, for the current kube context: ok, missing or
#   not tested. The check only reads. Whether network rules are enforced cannot be read, so `probe` tries it
#   and then prints the same table.
#
# Actions
#   (none)   check: kubectl get and config reads, and `gh repo view` for the repository
#   probe    ask, then make one namespace cluster-probe-<random> with two Pods, connect, add a deny rule,
#            see the connection stop, and remove the namespace (also after a failure or an interrupt)
#
# Inputs (flags)
#       --values FILE   a values file of the project, repeatable, layered over the chart's defaults and
#                       charts/app/values.yaml. It decides which rows are needed
#   -y, --yes           probe only: do not ask
#   -v, --verbose       show each read (▷ lines on stderr)
#   -h, --help
#
# Environment
#   GITHUB_REPOSITORY                OWNER/NAME for the repository row (default: what gh finds here)
#   DEPLOY_REQUEST_TIMEOUT_SECONDS   limit on each kubectl read (default: 30); a positive whole number, else exit 2
#
# Exit status
#   0 every needed row is ok; 1 one is missing or not tested, the question was answered no, or the cluster
#   does not answer; 2 a bad argument, or probe with no terminal and no --yes; 127 a tool is missing;
#   130 / 143 / 129 stopped by INT / TERM / HUP.
# ===========================================================================
if [ -z "${BASH_VERSION:-}" ]; then exec bash "$0" "$@"; fi
set -Eeuo pipefail
set -o errtrace

# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/lib/yq.sh"
: "${LIB_REPO_ROOT?set by lib/common.sh}"
trap 'lib_err_trap "cluster-check" "${LINENO}" "${BASH_COMMAND}" "$?"' ERR

print_usage() {
  cat <<'USAGE'
Usage: cluster-check.sh [probe] [--values FILE]... [--yes] [--verbose]

Says whether the cluster of the current kube context offers what the chart needs
(wiki/cluster-requirements.md). It only reads; `probe` tries the network rules in a namespace of its own.

  --values FILE   a values file of your project, repeatable (else the chart's defaults are assumed)
  -y, --yes       probe: do not ask
  -v, --verbose   show each read

Exit codes: 0 every needed row is ok; 1 one is not; 2 a bad argument, or no terminal and no --yes.

Examples:
  ./scripts/cluster-check.sh --values charts/app/values.prod.yaml
  ./scripts/cluster-check.sh probe --values charts/app/values.prod.yaml
USAGE
}

# ---- Flags ------------------------------------------------------------------
ACTION=check
VALUES=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    probe)
      ACTION=probe; shift
      ;;
    --values)
      [[ $# -ge 2 && -f "$2" ]] || LIB_EXIT=2 die "--values needs an existing file"
      VALUES+=("$2"); shift 2
      ;;
    -y | --yes)
      # shellcheck disable=SC2034 # read by confirm in lib/common.sh
      LIB_ASSUME_YES=true; shift
      ;;
    -v | --verbose)
      lib_verbose_on; shift
      ;;
    -h | --help)
      print_usage; exit 0
      ;;
    *) refuse_arg "$1" ;;
  esac
done

need_tool kubectl yq tar gh
yq::require_pinned "${LIB_REPO_ROOT}" || exit 2
need_request_limit --no-text
: "${DEPLOY_REQUEST_TIMEOUT_SECONDS?set by need_request_limit in lib/common.sh}"
LIMIT="--request-timeout=${DEPLOY_REQUEST_TIMEOUT_SECONDS}s"
WORK="$(mktemp -d)"
exit_hook_add rm -rf -- "${WORK}"

# ---- What the project uses -------------------------------------------------
tar -xzOf "${LIB_REPO_ROOT}"/charts/app/charts/app-lib-*.tgz app-lib/values.yaml >"${WORK}/lib.yaml"
# shellcheck disable=SC2016 # $i is yq's
yq ea '. as $i ireduce ({}; . * $i)' "${WORK}/lib.yaml" "${LIB_REPO_ROOT}/charts/app/values.yaml" "${VALUES[@]}" >"${WORK}/values.yaml"
val() { yq "($1) // \"\"" "${WORK}/values.yaml"; }

# ---- The cluster -------------------------------------------------------------
CONTEXT="$(run_read kubectl config current-context 2>/dev/null)" || CONTEXT=""
[[ -n "${CONTEXT}" ]] || die "no current kube context: choose one with kubectl config use-context NAME"
# Every call from here on goes to that context, also when someone switches the current one meanwhile.
kubectl() { command kubectl "--context=${CONTEXT}" "$@"; }
# The server's host only: no user, port or path, and nothing else of the kubeconfig.
SERVER="$(run_read kubectl config view --minify -o 'jsonpath={.clusters[0].cluster.server}' 2>/dev/null)" || SERVER=""
SERVER_URL="${SERVER}"
SERVER="${SERVER#*://}"
SERVER="${SERVER%%/*}"
AUTHORITY="${SERVER}"
SERVER="${SERVER##*@}"
HOSTPORT="${SERVER}"
if [[ "${SERVER}" == \[* ]]; then SERVER="${SERVER%%]*}]"; else SERVER="${SERVER%%:*}"; fi
SERVER="${SERVER:-unknown}"
printf 'context: %s  server: %s\n' "${CONTEXT}" "${SERVER}"
require_kube "--context=${CONTEXT}" # it runs kubectl itself, past the function above

# kube_error — kubectl's error from the last call that kept it, on stderr, without the server's address or the user.
kube_error() {
  local text part
  text="$(cat -- "${WORK}/err")"
  for part in "${SERVER_URL}" "${AUTHORITY}" "${HOSTPORT}" "${SERVER}"; do
    [[ -z "${part}" || "${part}" == unknown ]] || text="${text//"${part}"/<server>}"
  done
  # Also what the name resolved to, any other URL, and a port left beside a replaced host.
  sed -E 's#[a-zA-Z][a-zA-Z0-9+.-]*://[^/" ]+#<server>#g; s#([0-9]{1,3}\.){3}[0-9]{1,3}:[0-9]+#<server>#g
    s#\[[0-9a-fA-F:.%]+\]:[0-9]+#<server>#g; s#<server>:[0-9]+#<server>#g; s#User "[^"]*"#User "<user>"#g' <<<"${text}" >&2
}

# get ARGS... — one kubectl get. Sets OUT and STATE: ok, absent (it does not exist), denied (may not read it)
# or failed. kubectl's own error is never printed: it can hold the server's address.
get() {
  STATE=ok
  OUT="$(run_read kubectl "${LIMIT}" get "$@" 2>"${WORK}/err" </dev/null)" && return 0
  if grep -qi 'forbidden' "${WORK}/err"; then
    STATE=denied
  elif grep -Eqi 'notfound|not found|have a resource type|could not find the requested resource' "${WORK}/err"; then
    STATE=absent
  else
    STATE=failed
  fi
  OUT=""
}

# ---- The table ---------------------------------------------------------------
BAD=()
# row NEEDED(yes|no) NAME STATUS REASON
row() {
  local why="$4"
  [[ "$1" == yes ]] || why="optional here: ${why}"
  printf '%-10s  %-22s %s\n' "$3" "$2" "${why}"
  [[ "$1" != yes || "$3" == ok ]] || BAD+=("$2 ($3)")
}
# unread NEEDED NAME WHAT — the row of a read that neither worked nor found nothing.
unread() {
  if [[ "${STATE}" == denied ]]; then
    row "$1" "$2" "not tested" "you may not read $3"
  else
    row "$1" "$2" "not tested" "reading $3 failed"
  fi
}
# exists NEEDED NAME WHAT GET-ARGS... — ok when the get finds something, missing when there is nothing.
exists() {
  local needed="$1" name="$2" what="$3"; shift 3
  get "$@" -o name
  case "${STATE}" in
    ok) if [[ -n "${OUT}" ]]; then row "${needed}" "${name}" ok "${what} found"; else row "${needed}" "${name}" missing "no ${what}"; fi ;;
    absent) row "${needed}" "${name}" missing "no ${what}" ;;
    *) unread "${needed}" "${name}" "${what}" ;;
  esac
}

check_version() {
  local floor newest minor
  floor="$(yq '.kubeVersion' "${LIB_REPO_ROOT}/charts/app/Chart.yaml")"
  floor="${floor#*1.}"
  floor="${floor%%.*}"
  newest="$(awk -F'\t' '$1 == "newest" {print $3}' "${LIB_REPO_ROOT}/tools/kind-nodes.tsv")"
  newest="${newest#*:v1.}"
  newest="${newest%%.*}"
  get --raw /version
  minor="$(sed -n 's/.*"gitVersion": *"v1\.\([0-9]*\).*/\1/p' <<<"${OUT}")"
  if [[ -z "${minor}" ]]; then
    row yes "Kubernetes version" "not tested" "the server gave no version"
  elif ((minor < floor)); then
    row yes "Kubernetes version" missing "1.${minor} is older than 1.${floor}"
  elif ((minor > newest)); then
    row yes "Kubernetes version" "not tested" "1.${minor} is newer than 1.${newest}, the newest our checks render for"
  else
    row yes "Kubernetes version" ok "1.${minor} (our checks: 1.${floor} to 1.${newest})"
  fi
}

check_storage() {
  local needed=no classes=() c missing=""
  if [[ "$(val .postgresql.enabled)" == true ]]; then
    needed=yes
    classes+=("$(val .postgresql.storage.className)")
    [[ "$(val .postgresql.backup.enabled)" != true ]] || classes+=("$(val .postgresql.backup.storage.className)")
  fi
  get storageclass -o 'jsonpath={range .items[*]}{.metadata.name}{" "}{.metadata.annotations.storageclass\.kubernetes\.io/is-default-class}{"\n"}{end}'
  [[ "${STATE}" == ok || "${STATE}" == absent ]] || {
    unread "${needed}" "storage class" "the storage classes"; return 0
  }
  [[ "${needed}" == yes ]] || classes=("")
  for c in "${classes[@]}"; do
    if [[ -z "${c}" ]]; then
      grep -q ' true$' <<<"${OUT}" || missing="a default class"
    else
      grep -q "^${c} " <<<"${OUT}" || missing="the class ${c}"
    fi
  done
  if [[ -n "${missing}" ]]; then
    row "${needed}" "storage class" missing "not found: ${missing}"
  else
    row "${needed}" "storage class" ok "the classes the values name exist"
  fi
}

# gateway_protocols — the listener protocols of the Gateways the values name (of all, when they are the placeholder).
gateway_protocols() {
  local name ns jp='jsonpath={range .spec.listeners[*]}{.protocol}{"\n"}{end}'
  name="$(val '.edge.gateway.parentRefs[0].name')"
  ns="$(val '.edge.gateway.parentRefs[0].namespace')"
  if [[ "${name}" == your-gateway || -z "${ns}" ]]; then
    get gateways.gateway.networking.k8s.io -A -o "${jp/range .spec/range .items[*].spec}"
  else
    get gateway.gateway.networking.k8s.io "${name}" -n "${ns}" -o "${jp}"
  fi
}

check_way_in() {
  local mode="$1" class
  case "${mode}" in
    gateway)
      get gatewayclasses.gateway.networking.k8s.io -o name
      if [[ "${STATE}" == denied || "${STATE}" == failed ]]; then
        unread yes "way in" "the GatewayClasses"
      elif [[ -z "${OUT}" ]]; then
        row yes "way in" missing "no GatewayClass (Gateway API)"
      else
        gateway_protocols
        case "${STATE}" in
          ok) if [[ -n "${OUT}" ]]; then row yes "way in" ok "GatewayClass and Gateway found"; else row yes "way in" missing "no Gateway"; fi ;;
          absent) row yes "way in" missing "the Gateway the values name does not exist" ;;
          *) unread yes "way in" "the Gateways" ;;
        esac
      fi
      ;;
    ingress)
      class="$(val .edge.ingress.className)"
      exists yes "way in" "IngressClass ${class}" ingressclass ${class:+"${class}"}
      ;;
    *)
      get deployment cloudflared -n cloudflared -o 'jsonpath={.status.availableReplicas}'
      case "${STATE}" in
        ok) if [[ "${OUT:-0}" -gt 0 ]]; then row yes "way in" ok "the tunnel connector cloudflared runs"; else row yes "way in" missing "the tunnel connector cloudflared has no ready Pod"; fi ;;
        absent) row yes "way in" "not tested" "no cloudflared deployment; another tunnel cannot be seen" ;;
        *) unread yes "way in" "the cloudflared deployment" ;;
      esac
      ;;
  esac
}

check_certificates() {
  case "$1" in
    gateway)
      gateway_protocols
      case "${STATE}" in
        ok | absent)
          if grep -Eq '^(HTTPS|TLS)$' <<<"${OUT}"; then
            row yes certificates ok "a Gateway listener serves TLS"
          else
            row yes certificates missing "no Gateway listener serves TLS"
          fi
          ;;
        *) unread yes certificates "the Gateways" ;;
      esac
      ;;
    ingress)
      if [[ -z "$(val .edge.ingress.tlsSecretName)" ]]; then
        row yes certificates missing "edge.ingress.tlsSecretName is empty: no TLS"
        return 0
      fi
      get clusterissuers.cert-manager.io -o name
      if [[ -n "${OUT}" ]]; then
        row yes certificates ok "cert-manager has an issuer"
      else
        row yes certificates "not tested" "no cert-manager issuer seen; who fills the TLS Secret cannot be told"
      fi
      ;;
    *) row no certificates "not tested" "the tunnel's provider holds the certificate" ;;
  esac
}

check_metrics() {
  local needed=no
  [[ "$(val '.hpa.backend.enabled or .hpa.frontend.enabled')" != true ]] || needed=yes
  get apiservices.apiregistration.k8s.io v1beta1.metrics.k8s.io -o 'jsonpath={.status.conditions[?(@.type=="Available")].status}'
  case "${STATE}" in
    ok) if [[ "${OUT}" == True ]]; then row "${needed}" "metrics server" ok "the metrics API is available"; else row "${needed}" "metrics server" missing "the metrics API is not available"; fi ;;
    absent) row "${needed}" "metrics server" missing "no metrics API" ;;
    *) unread "${needed}" "metrics server" "the metrics API" ;;
  esac
}

check_eso() {
  local needed=no
  [[ "$(val .secrets.externalSecret.enabled)" != true ]] || needed=yes
  exists "${needed}" "External Secrets" "ExternalSecret CRD" crd externalsecrets.external-secrets.io
}

check_prometheus() {
  local needed=no crds=(servicemonitors.monitoring.coreos.com prometheusrules.monitoring.coreos.com)
  [[ "$(val '.monitoring.serviceMonitor or .monitoring.prometheusRule')" != true ]] || needed=yes
  [[ "$(val .monitoring.flavour)" != gmp ]] || crds=(podmonitorings.monitoring.googleapis.com rules.monitoring.googleapis.com)
  exists "${needed}" "Prometheus operator" "monitoring CRDs" crd "${crds[@]}"
}

# Admission plugins cannot be listed. The API server's metrics name every plugin that has run.
check_pod_security() {
  get --raw /metrics
  if [[ "${STATE}" != ok ]]; then
    unread yes "Pod Security admission" "the API server's metrics"
    return 0
  fi
  local ran
  ran="$(grep '^apiserver_admission_controller_admission_duration_seconds_count{' <<<"${OUT}" || true)"
  if [[ "${ran}" == *'name="PodSecurity"'* ]]; then
    row yes "Pod Security admission" ok "the PodSecurity plugin has run"
  elif [[ -n "${ran}" ]]; then
    row yes "Pod Security admission" missing "other admission plugins have run, PodSecurity has not"
  else
    row yes "Pod Security admission" "not tested" "the metrics name no admission plugin"
  fi
}

check_dns() {
  local ns selector found=""
  ns="$(val '.networkPolicy.dns.namespaceSelector."kubernetes.io/metadata.name"')"
  selector="$(val '.networkPolicy.dns.podSelector | select(length > 0) | to_entries | map(.key + "=" + .value) | join(",")')"
  selector="${selector:-k8s-app in (kube-dns,node-local-dns)}"
  get pods -n "${ns:-kube-system}" -l "${selector}" -o name
  found="${OUT}"
  case "${STATE}" in
    ok | absent)
      if [[ -n "${found}" ]]; then
        row yes "DNS labels" ok "DNS Pods match: ${selector}"
      else
        row yes "DNS labels" missing "no Pod in ${ns:-kube-system} matches: ${selector}"
      fi
      ;;
    *) unread yes "DNS labels" "the Pods of ${ns:-kube-system}" ;;
  esac
}

# The shared build's own rule: a public repository, or ATTESTATIONS_ENABLED=true (GitHub Enterprise Cloud).
check_repository() {
  local repo="${GITHUB_REPOSITORY:-}" visibility var
  visibility="$(cd "${LIB_REPO_ROOT}" && GH_PROMPT_DISABLED=1 run_read gh repo view ${repo:+"${repo}"} --json visibility --jq .visibility 2>/dev/null </dev/null)" || visibility=""
  case "${visibility,,}" in
    public) row yes repository ok "public" ;;
    private | internal)
      if var="$(cd "${LIB_REPO_ROOT}" && GH_PROMPT_DISABLED=1 run_read gh variable get ATTESTATIONS_ENABLED ${repo:+--repo "${repo}"} 2>"${WORK}/err" </dev/null)"; then
        :
      elif ! grep -qi 'not found' "${WORK}/err"; then
        row yes repository "not tested" "you may not read the repository's variables"
        return 0
      fi
      if [[ "${var}" == true ]]; then
        row yes repository ok "${visibility,,}, ATTESTATIONS_ENABLED is true (the release fails if the plan has no attestations)"
      else
        row yes repository missing "${visibility,,} and ATTESTATIONS_ENABLED is not true: the build refuses it"
      fi
      ;;
    *) row yes repository "not tested" "gh could not read the repository (signed in? GITHUB_REPOSITORY right?)" ;;
  esac
}

# table NETWORK-STATUS NETWORK-REASON — prints every row and the summary; returns 1 when a needed row is not ok.
table() {
  local mode
  mode="$(val .edge.mode)"
  if [[ ${#VALUES[@]} -eq 0 ]]; then
    printf "assumed: the chart's defaults (way in %s); give --values for your own\n" "${mode}"
  else
    printf 'from: the chart and %s\n' "${VALUES[*]}"
  fi
  check_version
  row yes "network rules" "$1" "$2"
  check_storage
  check_way_in "${mode}"
  check_certificates "${mode}"
  check_metrics
  check_eso
  check_prometheus
  check_pod_security
  check_dns
  check_repository
  if [[ ${#BAD[@]} -eq 0 ]]; then
    echo "all needed rows are ok"
    return 0
  fi
  local list
  printf -v list '%s, ' "${BAD[@]}"
  echo "needed and not ok: ${list%, }"
  return 1
}

# ---- The probe ---------------------------------------------------------------
# Removes the namespace only when it carries the mark this run gave it.
remove_probe() {
  local owner
  owner="$(run_read kubectl "${LIMIT}" get namespace "${PROBE_NS}" --ignore-not-found -o 'jsonpath={.metadata.labels.cluster-probe-run}' </dev/null 2>"${WORK}/err")" || {
    kube_error
    log_warn "cannot read the namespace ${PROBE_NS}; if it exists: kubectl --context=${CONTEXT} delete namespace ${PROBE_NS}"
    return 1
  }
  [[ "${owner}" == "${TOKEN}" ]] || return 0
  kubectl delete namespace "${PROBE_NS}" --wait=true --timeout=180s >&2 2>"${WORK}/err" || {
    kube_error
    log_warn "could not remove the namespace: kubectl --context=${CONTEXT} delete namespace ${PROBE_NS}"
    return 1
  }
}

probe_pod() { # probe_pod NAME COMMAND-JSON
  cat <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: $1
  labels: {app: $1}
spec:
  automountServiceAccountToken: false
  terminationGracePeriodSeconds: 0
  securityContext:
    runAsNonRoot: true
    runAsUser: 65534
    seccompProfile: {type: RuntimeDefault}
  containers:
    - name: probe
      image: ${IMAGE}
      command: $2
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: {drop: [ALL]}
      resources:
        requests: {cpu: 10m, memory: 16Mi}
        limits: {memory: 16Mi}
YAML
}

# connects POD ADDRESS — prints open or closed; anything else means the command did not run.
connects() {
  run_read kubectl "${LIMIT}" -n "${PROBE_NS}" exec "$1" -- sh -c "if nc -w 3 -z $2 8080; then echo open; else echo closed; fi" 2>/dev/null </dev/null || true
}

# try_rules — sets NET and WHY from the two Pods.
try_rules() {
  local ip i got=""
  NET="not tested"
  {
    probe_pod probe-server '["nc", "-lk", "-p", "8080", "-e", "true"]'
    echo ---
    probe_pod probe-client '["sleep", "600"]'
  } | kubectl create -n "${PROBE_NS}" -f - >&2 || {
    WHY="the two Pods could not be made"; return 0
  }
  # S95: a wait for the two Pods, not a read
  kubectl -n "${PROBE_NS}" wait --for=condition=Ready pod --all --timeout=120s >&2 || {
    WHY="the two Pods did not become ready"; return 0
  }
  ip="$(run_read kubectl "${LIMIT}" -n "${PROBE_NS}" get pod probe-server -o 'jsonpath={.status.podIP}' </dev/null)" || ip=""
  [[ "${ip}" =~ ^[0-9a-fA-F.:]+$ ]] || {
    WHY="the server Pod has no address"; return 0
  }
  for ((i = 0; i < 5; i++)); do
    got="$(connects probe-client "${ip}")"
    [[ "${got}" != open ]] || break
    sleep 2
  done
  [[ "${got}" == open ]] || {
    WHY="the connection never worked, so a deny rule shows nothing"; return 0
  }
  kubectl create -n "${PROBE_NS}" -f - >&2 <<YAML || {
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: deny-server}
spec:
  podSelector: {matchLabels: {app: probe-server}}
  policyTypes: [Ingress]
YAML
    WHY="the deny rule could not be made"
    return 0
  }
  for ((i = 0; i < 15; i++)); do
    got="$(connects probe-client "${ip}")"
    [[ "${got}" != closed ]] || break
    sleep 2
  done
  if [[ "${got}" == open ]]; then
    NET=missing WHY="a deny rule did not stop the connection: the network plugin does not enforce rules"
  elif [[ "${got}" != closed ]]; then
    WHY="the connection could not be tried after the deny rule"
  elif [[ "$(connects probe-server 127.0.0.1)" != open ]]; then
    WHY="the server stopped answering, so the closed connection shows nothing"
  else
    NET=ok WHY="a deny rule stopped a connection that worked before"
  fi
}

if [[ "${ACTION}" == check ]]; then
  rc=0
  table "not tested" "reading cannot show it: make cluster-probe tries it" || rc=1
  exit "${rc}"
fi

TOKEN="$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"
PROBE_NS="cluster-probe-${TOKEN}"
confirm "make the namespace ${PROBE_NS} with two Pods on ${CONTEXT} (${SERVER}), and remove it again?" || exit $?
# The image the chart already pins by digest for its database clients.
IMAGE="$(val '.postgresql.clientImage | .repository + "@" + .digest')"
NET="not tested" WHY="" removed=0
exit_hook_add remove_probe
if kubectl create -f - >&2 2>"${WORK}/err" <<YAML
apiVersion: v1
kind: Namespace
metadata:
  name: ${PROBE_NS}
  labels:
    pod-security.kubernetes.io/enforce: restricted
    cluster-probe-run: "${TOKEN}"
YAML
then
  try_rules
  remove_probe || removed=1
else
  WHY="the namespace could not be made"
  ! grep -qi forbidden "${WORK}/err" || WHY="you may not make a namespace"
  kube_error
fi
rc=0
table "${NET}" "${WHY}" || rc=1
[[ "${removed}" -eq 0 ]] || rc=1
exit "${rc}"
