#!/usr/bin/env bash
# kubeconform.sh — validate every render of the chart and of the admin bootstrap, strictly and offline.
#
# The render matrix: each environment's values file (values.<env>.yaml) x each edge mode
# (ci/<mode>-values.yaml) x each monitoring flavour, with the monitors and the rules on (the gmp
# column also renders the cluster-scoped ClusterRules); then each environment with every optional
# object on (the WAF, the GKE Gateway policies, the ExternalSecret, the Namespaces, the RBAC, the
# external database stub, the Grafana dashboards), with the Cloud SQL Auth Proxy, and the bootstrap
# (scripts/k8s-bootstrap.sh <env>, and once with its GMP ClusterRules); then the External Secrets
# store charts the docs apply (deploy/external-secrets/*/, each with its values) and the Cloudflare Tunnel connector's
# manifests (deploy/cloudflared/*.yaml).
#
# kubeconform -strict reads local schemas only, never the network: the Kubernetes kinds from
# .tools/k8s-schemas (generated once from the pinned OpenAPI spec, tools/pins.tsv row k8s-openapi,
# by scripts/ci/kube_schemas.py core), the CRDs from charts/app/ci/crds (committed;
# `make crd-schemas` regenerates them). A kind with no schema fails (no -ignore-missing-schemas).
#
# --library-charts: only the renders of the charts that take their templates from a library chart beside
# the app, the bootstrap and the secret stores (make ci-chart-tests: the shared chart gate validates no
# store). Where the project has no spec, it then takes the tools folder of the kubeconform on PATH.
#
# Usage: scripts/ci/kubeconform.sh [-h|--help|--library-charts]. Needs helm, kubeconform, yq (the bootstrap) and
# python3 >= 3.10: scripts/tools.sh install helm4 kubeconform yq k8s-openapi.
# Env: TOOLS_DIR (default ./.tools).
# Exit codes: 0 every render valid; 1 a render or a validation failed, a canary validated, the render is below
# its floor, or the pin row or the spec is missing or wrong; 2 an argument; 127 a tool is missing.
set -Eeuo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=scripts/lib/common.sh
source "${REPO_ROOT}/scripts/lib/common.sh"
# shellcheck source=scripts/lib/sha256.sh
source "${REPO_ROOT}/scripts/lib/sha256.sh"
trap 'lib_err_trap "kubeconform" "${LINENO}" "${BASH_COMMAND}" "$?"' ERR

library_only=""
case "${1:-}" in
  "") ;;
  --library-charts) library_only=true ;;
  -h | --help)
    sed -n '2,/^set -/p' "${BASH_SOURCE[0]}" | sed -e '/^set -/d' -e 's/^# \{0,1\}//'; exit 0
    ;;
  *)
    fail "unknown argument: $1; run scripts/ci/kubeconform.sh --help"; exit 2
    ;;
esac

CHART="${REPO_ROOT}/charts/app"
TOOLS_DIR="${TOOLS_DIR:-${REPO_ROOT}/.tools}"
lib_default_release
: "${DEPLOY_RELEASE?set by lib_default_release}"
RELEASE="${DEPLOY_RELEASE}"
WORK="$(mktemp -d)"
exit_hook_add rm -rf "${WORK}"

# The pinned Kubernetes OpenAPI spec (the chart's kubeVersion floor), checked against its pin.
# No row: read fails at once, so `|| true` lets the next line say why.
read -r KUBERNETES_VERSION SPEC_SHA < <(awk -F'\t' '$1 == "k8s-openapi" {print $2, $5}' "${REPO_ROOT}/tools/pins.tsv") || true
[[ -n "${KUBERNETES_VERSION:-}" ]] || die "kubeconform: tools/pins.tsv has no k8s-openapi row"
SPEC="${TOOLS_DIR}/opt/k8s-openapi-${KUBERNETES_VERSION}/k8s-openapi"
# The shared chart gate has its own pinned tools first on PATH and installs none in the project.
if [[ -n "${library_only}" && ! -f "${SPEC}" ]] && on_path="$(command -v kubeconform)"; then
  TOOLS_DIR="${on_path%/bin/kubeconform}"
  SPEC="${TOOLS_DIR}/opt/k8s-openapi-${KUBERNETES_VERSION}/k8s-openapi"
fi
[[ -f "${SPEC}" ]] || die "kubeconform: ${SPEC} is missing: run scripts/tools.sh install k8s-openapi"
[[ "$(sha256::hash "${SPEC}")" == "${SPEC_SHA:-}" ]] || die "kubeconform: ${SPEC} does not match its pin; reinstall it"
for tool in helm kubeconform yq python3; do
  command -v "${tool}" >/dev/null || LIB_EXIT=127 die "kubeconform: ${tool} is required (scripts/tools.sh install helm4 kubeconform yq)"
done

# The Kubernetes schemas, generated once per spec and generator (the stamp holds both hashes).
SCHEMAS="${TOOLS_DIR}/k8s-schemas"
CORE="${SCHEMAS}/v${KUBERNETES_VERSION}-standalone-strict"
stamp="$(cat "${SPEC}" "${REPO_ROOT}/scripts/ci/kube_schemas.py" | sha256::hash)"
if [[ "$(cat "${CORE}/.stamp" 2>/dev/null || true)" != "${stamp}" ]]; then
  rm -rf "${CORE}" "${CORE}.part"
  python3 -I "${REPO_ROOT}/scripts/ci/kube_schemas.py" core "${SPEC}" "${CORE}.part"
  echo "${stamp}" >"${CORE}.part/.stamp"
  mv "${CORE}.part" "${CORE}"
fi

# The only schema locations: two local path templates. Never `default` or a URL.
KUBECONFORM_ARGS=(
  -strict -summary -output text -kubernetes-version "${KUBERNETES_VERSION}"
  -schema-location "${SCHEMAS}/{{ .NormalizedKubernetesVersion }}-standalone{{ .StrictSuffix }}/{{ .ResourceKind }}{{ .KindSuffix }}.json"
  -schema-location "${CHART}/ci/crds/{{ .Group }}/{{ .ResourceKind }}_{{ .ResourceAPIVersion }}.json"
)

renders=0 failed=()
# check NAME COMMAND...: render with COMMAND, then validate the output.
check() {
  local name="$1" out="${WORK}/render.yaml" summary
  shift
  renders=$((renders + 1))
  if ! "$@" >"${out}" 2>"${WORK}/render.err"; then
    echo "FAIL ${name}: the render failed"
    cat "${WORK}/render.err"
    failed+=("${name}"); return 0
  fi
  if summary="$(kubeconform "${KUBECONFORM_ARGS[@]}" "${out}" 2>&1)"; then
    echo "ok   ${name}: ${summary##*- }"
  else
    echo "FAIL ${name}"
    echo "${summary}"
    failed+=("${name}")
  fi
}

# The schemas must catch a mistake: an unknown field in a core kind and in a CRD, and a kind
# without a schema, each fail. Otherwise every pass below would mean nothing.
canary() {
  printf '%s\n' "$2" >"${WORK}/canary.yaml"
  if kubeconform "${KUBECONFORM_ARGS[@]}" "${WORK}/canary.yaml" >/dev/null 2>&1; then
    die "kubeconform: the $1 canary validated; the schemas are not strict"
  fi
}
canary "core kind" $'apiVersion: v1\nkind: ConfigMap\nmetadata: {name: c}\ndata: {a: b}\nunknownField: 1'
canary "CRD" $'apiVersion: gateway.networking.k8s.io/v1\nkind: HTTPRoute\nmetadata: {name: r}\nspec: {unknownField: 1}'
canary "missing schema" $'apiVersion: example.test/v1\nkind: Widget\nmetadata: {name: w}'

# A floor on the default render's resource count: a render that produced nothing validates clean.
# When the default render gains or loses objects on purpose, set the floor to the new count:
#   helm template myservice charts/app -f charts/app/ci/identity.yaml | grep -c '^kind:'
DEFAULT_RENDER_FLOOR=27
# values.yaml and the ci/ files hold no host or repository: ci/identity.yaml gives the placeholder ones.
# It goes first, so an environment's own values win over it.
identity=(-f "${CHART}/ci/identity.yaml")
[[ -n "${library_only}" ]] ||
  helm template "${RELEASE}" "${CHART}" "${identity[@]}" | "${REPO_ROOT}/scripts/ci/render-floor.sh" "${DEFAULT_RENDER_FLOOR}" "the default render" ||
  die "kubeconform: the default render is below its resource floor"

monitors=(--set monitoring.serviceMonitor=true --set monitoring.prometheusRule=true)
# The secret sources are exclusive: the ExternalSecret replaces the preview's existingSecret, and the
# in-cluster database takes its password from a named Secret here (the environments' own renders
# above sync it through a second ExternalSecret instead).
features=(
  --set waf.enabled=true --set edge.gateway.gke.enabled=true --set rbac.create=true
  --set namespaces.create=true --set externalDatabase.manageSecret=true
  --set secrets.externalSecret.enabled=true --set secrets.existingSecret=
  --set postgresql.existingSecret=pg-credentials --set observability.tracing.enabled=true
  --set observability.tracing.endpoint=http://collector.monitoring.svc:4318
  --set monitoring.dashboards.enabled=true --set monitoring.dashboards.folder=Services "${monitors[@]}"
)
proxy=(
  --set postgresql.enabled=false --set config.DB_SSLMODE=disable --set cloudSqlProxy.enabled=true
  --set "cloudSqlProxy.egressCIDRs[0]=199.36.153.8/30" "${monitors[@]}"
)
envs=()
for f in "${CHART}"/values.*.yaml; do
  env="${f##*/values.}"
  envs+=("${env%.yaml}")
done
modes=()
for f in "${CHART}"/ci/*-values.yaml; do
  mode="${f##*/}"
  modes+=("${mode%-values.yaml}")
done

for env in "${envs[@]}"; do
  check "${env} bootstrap" "${REPO_ROOT}/scripts/k8s-bootstrap.sh" "${env}"
  [[ -z "${library_only}" ]] || continue
  t=(helm template "${RELEASE}" "${CHART}" -n "${RELEASE}-${env}" "${identity[@]}" -f "${CHART}/values.${env}.yaml")
  for mode in "${modes[@]}"; do
    check "${env} ${mode} prometheus-operator" "${t[@]}" -f "${CHART}/ci/${mode}-values.yaml" "${monitors[@]}"
    check "${env} ${mode} gmp" "${t[@]}" -f "${CHART}/ci/${mode}-values.yaml" "${monitors[@]}" \
      --set monitoring.flavour=gmp --set monitoring.gmp.clusterRules.enabled=true
  done
  check "${env} every optional object" "${t[@]}" -f "${CHART}/ci/gateway-values.yaml" "${features[@]}"
  check "${env} cloud sql proxy" "${t[@]}" "${proxy[@]}"
done
printf 'gmpClusterRules: true\n' >"${WORK}/bootstrap-gmp.yaml"
# A stand-in runbook URL (no scheme: this script names no URL): the production bootstrap refuses
# ClusterRules with the placeholder one.
printf 'monitoring: {flavour: gmp, runbookUrl: "git.svc.test/ops/runbook.md"}\n' \
  >"${WORK}/chart-gmp.yaml"
check "prod bootstrap with the gmp ClusterRules" "${REPO_ROOT}/scripts/k8s-bootstrap.sh" prod \
  --values "${WORK}/bootstrap-gmp.yaml" --chart-values "${WORK}/chart-gmp.yaml"
for f in "${REPO_ROOT}"/deploy/external-secrets/*/Chart.yaml; do
  store="${f%/Chart.yaml}"
  check "secret store ${store##*/}" helm template "${store}"
done
for f in "${REPO_ROOT}"/deploy/cloudflared/*.yaml; do
  [[ -z "${library_only}" ]] || break
  check "manifest ${f#"${REPO_ROOT}"/}" cat "${f}"
done

if ((${#failed[@]})); then
  die "kubeconform: ${#failed[@]} of ${renders} renders failed: ${failed[*]}"
fi
echo "kubeconform: all ${renders} renders valid (strict, offline, Kubernetes ${KUBERNETES_VERSION})"
