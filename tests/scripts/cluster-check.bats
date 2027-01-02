#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# cluster-check.bats: scripts/cluster-check.sh against a stub kubectl and gh. Every row in its three answers
# (ok, missing, not tested), the exit codes, no permission, no cluster, and the probe with an interrupt.
# -----------------------------------------------------------------------------

# shellcheck disable=SC2016 # stub bodies are single-quoted on purpose: the stub expands them
bats_require_minimum_version 1.5.0

load lib/stubs

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  SCRIPT="${REPO_ROOT}/scripts/cluster-check.sh"
  stubs_init
  stub_id_nonroot
  stub_nosleep
  unset DEPLOY_REQUEST_TIMEOUT_SECONDS DRY_RUN LIB_ASSUME_YES
  export NO_COLOR=1 LIB_TS=0 GITHUB_REPOSITORY=acme/shop
  export FX="${BATS_TEST_TMPDIR}/fx"
  mkdir -p "${FX}"

  # A cluster that has everything.
  answer version '{"gitVersion": "v1.35.2"}'
  answer metrics 'apiserver_admission_controller_admission_duration_seconds_count{name="PodSecurity",operation="CREATE",rejected="false",type="validate"} 3'
  answer sc $'standard \nstandard-rwo '
  answer gwc 'gatewayclass.gateway.networking.k8s.io/cilium'
  answer gw $'HTTPS\nHTTP'
  answer ic 'ingressclass.networking.k8s.io/nginx'
  answer tunnel '2'
  answer issuers 'clusterissuer.cert-manager.io/ca'
  answer metricsapi 'True'
  answer eso 'customresourcedefinition.apiextensions.k8s.io/externalsecrets.external-secrets.io'
  answer prom 'customresourcedefinition.apiextensions.k8s.io/servicemonitors.monitoring.coreos.com'
  answer dns 'pod/coredns-1'
  answer visibility 'PUBLIC'

  stub gh '
case "$*" in
  "repo view"*) key=visibility ;;
  "variable get ATTESTATIONS_ENABLED"*) key=attest ;;
  *) echo "unexpected gh $*" >&2; exit 97 ;;
esac
if [[ -e "$FX/$key.err" ]]; then cat "$FX/$key.err" >&2; exit 1; fi
cat "$FX/$key"'

  stub kubectl '
ans() { if [[ -e "$FX/$1.err" ]]; then cat "$FX/$1.err" >&2; exit 1; fi; cat "$FX/$1"; exit 0; }
all="$*"
if [[ -n "${STUB_TERM_MATCH:-}" && "$all" == *"$STUB_TERM_MATCH"* ]]; then kill -TERM "$PPID"; exit 0; fi
case "$all" in
  *"config current-context"*)
    if [[ -e "$FX/context" ]]; then cat "$FX/context"; echo kind-other >"$FX/context"; else echo kind-demo; fi ;;
  *"config view"*) echo "https://someone@cluster.example:6443/path" ;;
  *"--raw /version"*) ans version ;;
  *"--raw /metrics"*) ans metrics ;;
  *"create -f"* | *"create -n "*)
    body="$(cat)"
    if [[ "$body" == *"kind: Namespace"* ]]; then
      if [[ -e "$FX/create.err" ]]; then cat "$FX/create.err" >&2; exit 1; fi
      if grep -Eq "cluster-probe-run: [0-9]+(e[0-9]+)?\$" <<<"$body"; then
        echo "error: unable to decode: cannot unmarshal number into a label of type string" >&2; exit 1
      fi
      sed -n "s/.*cluster-probe-run: \"*\([0-9a-f]*\)\"*/\1/p" <<<"$body" >"$FX/token"
    elif [[ "$body" == *"kind: NetworkPolicy"* ]]; then
      : >"$FX/denied"
    fi ;;
  *"get namespace "*)
    if [[ -e "$FX/getns.err" ]]; then cat "$FX/getns.err" >&2; exit 1; fi
    if [[ -n "${STUB_OTHER_OWNER:-}" ]]; then echo someone-else; else cat "$FX/token" 2>/dev/null; fi ;;
  *"delete namespace "*) : ;;
  *" wait "*) : ;;
  *"get pod probe-server"*) echo 10.1.2.3 ;;
  *" exec probe-server "*) echo open ;;
  *" exec probe-client "*)
    if [[ -n "${STUB_NEVER_OPEN:-}" ]]; then echo closed
    elif [[ -e "$FX/denied" && -z "${STUB_NOT_ENFORCED:-}" ]]; then echo closed
    else echo open; fi ;;
  *"get storageclass"*) ans sc ;;
  *"get gatewayclasses"*) ans gwc ;;
  *"get gateway"*) ans gw ;;
  *"get ingressclass"*) ans ic ;;
  *"get deployment cloudflared"*) ans tunnel ;;
  *"get clusterissuers"*) ans issuers ;;
  *"get apiservices"*) ans metricsapi ;;
  *"get crd externalsecrets"*) ans eso ;;
  *"get crd "*monitoring*) ans prom ;;
  *"get pods"*) ans dns ;;
  *) echo "unexpected kubectl $all" >&2; exit 97 ;;
esac'

  ALL="${BATS_TEST_TMPDIR}/all.yaml"
  cat >"${ALL}" <<'YAML'
secrets: {externalSecret: {enabled: true}}
monitoring: {serviceMonitor: true, prometheusRule: true}
YAML
}

# answer KEY TEXT, absent KEY, forbidden KEY: what the stubs say for one read.
answer() {
  rm -f "${FX}/$1.err"
  printf '%s\n' "$2" >"${FX}/$1"
}
absent() { echo 'Error from server (NotFound): the server could not find the requested resource' >"${FX}/$1.err"; }
forbidden() { echo 'Error from server (Forbidden): User "u" cannot list resource at https://10.9.8.7:6443' >"${FX}/$1.err"; }

check() { run bash "${SCRIPT}" --values "${ALL}" "$@"; }
probe() { run bash "${SCRIPT}" probe --values "${ALL}" --yes; }

# row STATUS NAME: the table has this line.
row() { grep -Eq "^$1 +$2 " <<<"${output}" || { echo "no row '$1 $2' in:"; echo "${output}"; return 1; }; }

# three KEY NAME MISSING-TEXT: KEY answers as set up, then with MISSING-TEXT, then forbidden.
three() {
  check
  row ok "$2"
  if [[ "$3" == absent ]]; then absent "$1"; else answer "$1" "$3"; fi
  check
  row missing "$2"
  [ "${status}" -eq 1 ]
  forbidden "$1"
  check
  row 'not tested' "$2"
  [[ "${output}" == *"may not read"* ]]
  [[ "${output}" != *"10.9.8.7"* ]]
  [ "${status}" -eq 1 ]
}

@test "--help prints the usage before any call" {
  run bash "${SCRIPT}" --help
  [ "${status}" -eq 0 ]
  [[ "${output}" == "Usage: cluster-check.sh"* ]]
  [ ! -s "${STUB_LOG}" ]
}

@test "an unknown option or a missing values file exits 2" {
  run bash "${SCRIPT}" --bogus
  [ "${status}" -eq 2 ]
  run bash "${SCRIPT}" --values /nonexistent
  [ "${status}" -eq 2 ]
}

@test "the first line names the context and the server's host only, and the check only reads" {
  check
  [ "${lines[0]}" = "context: kind-demo  server: cluster.example" ]
  [[ "${output}" != *"someone@"* ]]
  run grep -E '^kubectl .*(create|delete|apply|patch|exec|label|replace|edit) ' "${STUB_LOG}"
  [ "${status}" -eq 1 ]
}

@test "everything readable is ok, but network rules are not: exit 1 names them" {
  check
  [ "${status}" -eq 1 ]
  for name in 'Kubernetes version' 'storage class' 'way in' certificates 'metrics server' 'External Secrets' \
    'Prometheus operator' 'Pod Security admission' 'DNS labels' repository; do
    row ok "${name}"
  done
  row 'not tested' 'network rules'
  [[ "${output}" == *"needed and not ok: network rules (not tested)"* ]]
}

@test "after a probe that shows the rules, everything is ok and the exit code is 0" {
  probe
  [ "${status}" -eq 0 ]
  row ok 'network rules'
  [[ "${output}" == *"all needed rows are ok"* ]]
}

@test "no values file: the assumption is said, and what the defaults do not use is optional" {
  run bash "${SCRIPT}"
  [[ "${output}" == *"assumed: the chart's defaults"* ]]
  [[ "${output}" == *"External Secrets"*"optional"* ]]
}

@test "no cluster: exit 1 and no table" {
  absent version
  check
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"did not answer"* ]]
  [[ "${output}" != *"storage class"* ]]
}

@test "Kubernetes version: ok in the range, missing below, not tested above" {
  check
  row ok 'Kubernetes version'
  answer version '{"gitVersion": "v1.33.9"}'
  check
  row missing 'Kubernetes version'
  answer version '{"gitVersion": "v1.99.0"}'
  check
  row 'not tested' 'Kubernetes version'
}

@test "storage class: three answers" { three sc 'storage class' 'other '; }

@test "storage class: an empty name needs a default class" {
  printf '%s\n' 'postgresql: {storage: {className: ""}, backup: {storage: {className: ""}}}' >"${BATS_TEST_TMPDIR}/d.yaml"
  check --values "${BATS_TEST_TMPDIR}/d.yaml"
  row missing 'storage class'
  answer sc 'other true'
  check --values "${BATS_TEST_TMPDIR}/d.yaml"
  row ok 'storage class'
}

@test "way in, gateway: three answers" { three gwc 'way in' absent; }

@test "way in, ingress: three answers" {
  echo 'edge: {mode: ingress, ingress: {tlsSecretName: t}}' >>"${ALL}"
  three ic 'way in' ''
}

@test "way in, tunnel: three answers, and certificates are not needed" {
  echo 'edge: {mode: tunnel}' >>"${ALL}"
  three tunnel 'way in' '0'
  [[ "${output}" == *"certificates"*"optional"* ]]
}

@test "way in, tunnel: no cloudflared is not tested, another tunnel may carry" {
  echo 'edge: {mode: tunnel}' >>"${ALL}"
  absent tunnel
  check
  row 'not tested' 'way in'
}

@test "certificates, gateway: three answers" { three gw certificates 'HTTP'; }

@test "certificates, ingress: an issuer is ok, no secret name is missing, else not tested" {
  echo 'edge: {mode: ingress, ingress: {tlsSecretName: t}}' >>"${ALL}"
  check
  row ok certificates
  absent issuers
  check
  row 'not tested' certificates
  sed -i 's/tlsSecretName: t/tlsSecretName: ""/' "${ALL}"
  check
  row missing certificates
}

@test "metrics server: three answers" { three metricsapi 'metrics server' 'False'; }
@test "External Secrets: three answers" { three eso 'External Secrets' absent; }
@test "Prometheus operator: three answers" { three prom 'Prometheus operator' absent; }
@test "Pod Security admission: three answers" {
  three metrics 'Pod Security admission' 'apiserver_admission_controller_admission_duration_seconds_count{name="LimitRanger",type="validate"} 1'
}
@test "DNS labels: three answers" { three dns 'DNS labels' ''; }

@test "repository: public is ok; private needs ATTESTATIONS_ENABLED; unreadable is not tested" {
  check
  row ok repository
  answer visibility PRIVATE
  echo "variable ATTESTATIONS_ENABLED was not found" >"${FX}/attest.err"
  check
  row missing repository
  answer attest true
  check
  row ok repository
  echo "HTTP 403: Resource not accessible" >"${FX}/visibility.err"
  check
  row 'not tested' repository
}

@test "probe: rules that do not block are missing" {
  STUB_NOT_ENFORCED=1 probe
  [ "${status}" -eq 1 ]
  row missing 'network rules'
  stub_called "delete namespace cluster-probe-"
}

@test "probe: a connection that never worked is not tested" {
  STUB_NEVER_OPEN=1 probe
  [ "${status}" -eq 1 ]
  row 'not tested' 'network rules'
  stub_called "delete namespace cluster-probe-"
}

@test "probe: no permission to make a namespace is not tested" {
  echo 'Error from server (Forbidden): cannot create' >"${FX}/create.err"
  probe
  [ "${status}" -eq 1 ]
  row 'not tested' 'network rules'
  run ! stub_called "delete namespace"
}

@test "probe: an interrupt removes the namespace" {
  STUB_TERM_MATCH=" wait " probe
  [ "${status}" -eq 143 ]
  stub_called "delete namespace cluster-probe-"
}

@test "probe: a namespace this run did not make is not deleted" {
  STUB_OTHER_OWNER=1 probe
  run ! stub_called "delete namespace"
}

@test "probe: without a terminal and without --yes it stops and makes nothing" {
  LIB_TEST_ONLY_TTY_DEVICE=/nonexistent run bash "${SCRIPT}" probe --values "${ALL}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"context: kind-demo"* ]]
  run ! stub_called "create"
}

@test "probe: it names the cluster in its question, and a no makes nothing" {
  printf 'n\n' >"${BATS_TEST_TMPDIR}/tty"
  LIB_TEST_ONLY_TTY_DEVICE="${BATS_TEST_TMPDIR}/tty" run bash "${SCRIPT}" probe --values "${ALL}"
  [ "${status}" -eq 1 ]
  grep -q 'kind-demo (cluster.example)' "${BATS_TEST_TMPDIR}/tty"
  run ! stub_called "create"
}

@test "probe: every call carries the context of the first line, also when the current one changes" {
  echo kind-demo >"${FX}/context"
  printf 'y\n' >"${BATS_TEST_TMPDIR}/tty"
  LIB_TEST_ONLY_TTY_DEVICE="${BATS_TEST_TMPDIR}/tty" run bash "${SCRIPT}" probe --values "${ALL}"
  [ "${status}" -eq 0 ]
  [ "$(cat "${FX}/context")" = kind-other ]
  stub_called "delete namespace"
  run grep -E '^kubectl ' "${STUB_LOG}"
  run grep -vE -- '--context=kind-demo |config current-context' <<<"${output}"
  [ -z "${output}" ] || { echo "${output}"; return 1; }
}

@test "no current context: it stops before any call to a cluster" {
  : >"${FX}/context"
  probe
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"no current kube context"* ]]
  [ "$(grep -c '^kubectl ' "${STUB_LOG}")" -eq 1 ]
}

# kubectl's words with a user, a port and a resolved address in them.
LEAKY='Post "https://someone:pw@cluster.example:6443/api/v1/namespaces": dial tcp 10.9.8.7:6443: connection refused (cluster.example:6443)'
no_address() {
  [[ "${output}" == *"<server>"* && "${output}" == *"connection refused"* ]]
  [[ "${output}" != *6443* && "${output}" != *someone* && "${output}" != *10.9.8.7* ]]
}

@test "probe: a namespace that cannot be made shows kubectl's error without the address" {
  echo "${LEAKY}" >"${FX}/create.err"
  probe
  [ "${status}" -eq 1 ]
  row 'not tested' 'network rules'
  no_address
}

@test "probe: a namespace that cannot be read at removal shows kubectl's error without the address" {
  echo "${LEAKY}" >"${FX}/getns.err"
  probe
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"kubectl --context=kind-demo delete namespace cluster-probe-"* ]]
  no_address
}

@test "probe: a token of digits only is still a text in the namespace's label" {
  stub od 'echo " 12345678"'
  probe
  [ "${status}" -eq 0 ]
  stub_called "delete namespace cluster-probe-12345678"
}
