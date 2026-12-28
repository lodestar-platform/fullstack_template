#!/usr/bin/env bash
# Adaptable service template (see wiki/getting-started.md)
# ===========================================================================
# k8s-bootstrap.sh — render the one-time admin bootstrap of one environment
# ===========================================================================
# Prints YAML to stdout and never contacts a cluster. A cluster admin applies it once per
# environment, before the first deploy:
#
#   scripts/k8s-bootstrap.sh dev | kubectl apply -f -
#
# The one exception, preview only: --create-secrets prints nothing and, with the admin's kubectl
# (its current context), creates the previews' database Secrets once (below).
#
# It holds (infra/k8s/bootstrap, the chart tenant from its committed package; values.<env>.yaml over values.yaml,
# their keys below `tenant:`):
#   - the app namespace and, with the in-cluster database, the database namespace, both on the
#     restricted Pod Security profile;
#   - the app namespace's ResourceQuota and LimitRange;
#   - with defaultDeny: true, per namespace a NetworkPolicy that denies all traffic; the chart's policies allow
#     what the app needs;
#   - per namespace, the deployer's Role and RoleBinding (least privilege, namespace-scoped, no RBAC);
#   - the app's own Role and RoleBinding, picked from the chart's render (one source);
#   - with sharedServiceAccount: true (preview), the app's ServiceAccount, picked from the chart's
#     render: the preview namespace's releases share it;
#   - with gmpClusterRules: true, the chart's ClusterRules (Google Managed Prometheus; cluster-scoped).
# The app chart then runs with namespaces.create=false and rbac.create=false (its defaults).
# See wiki/infrastructure.md.
#
# Usage: k8s-bootstrap.sh <dev|qa|prod|local|preview> [--release NAME] [--namespace NS] [--db|--no-db]
#                         [--values FILE]... [--chart-values FILE]...
#                         [--chart-set K=V]... [--chart-set-string K=V]...
#        k8s-bootstrap.sh preview [--release NAME] [--namespace NS] --create-secrets
#   --release NAME   the Helm release name (SERVICE_NAME; default: the config's release, else DEPLOY_RELEASE,
#                    else the name in project.yaml)
#   --namespace NS   the app namespace (default <release>-<env>)
#   --db / --no-db   create the database namespace or not (default: the env config)
#   --values FILE    an extra bootstrap config file, layered last (repeatable); its keys at the top level or all
#                    below `tenant:`, not both
#   --chart-values FILE  an extra chart values file the deploy layers over values.<env>.yaml
#                    (repeatable); read for the chart's monitoring.flavour and the app's names
#   --chart-set K=V, --chart-set-string K=V  a --set / --set-string the deploy passes to the chart,
#                    rendered after the chart values files, as helm applies them (repeatable);
#                    with gmpClusterRules, monitoring.flavour is refused here: use --chart-values
#   -v, --verbose    show each kubectl and helm read as a "▷ ..." line on stderr (the chart --set reads are not shown: a value may be a secret)
#   --create-secrets (preview only, after the apply) create the Secrets the chart's values.preview.yaml
#                    names (secrets.existingSecret in the app namespace, postgresql.existingSecret in
#                    the database namespace) with one random password, never printed; both kept when
#                    they exist, so a re-run changes nothing; refused when only one exists; when the
#                    second cannot be created, the first is removed again
# Needs helm and yq (scripts/tools.sh install helm4 yq), used only to render and read the config;
# --create-secrets needs yq and kubectl.
# Env: DEPLOY_REQUEST_TIMEOUT_SECONDS (--create-secrets only): the limit on each kubectl get and delete (never on a create; default 30; a
#      positive whole number of seconds, no leading zero, else exit 2 before any kubectl call).
# stdout is the YAML (or the "k8s-bootstrap: ..." line of --create-secrets), nothing else. Only --create-secrets
#      changes anything, so only it prints the run banner and the step table (on stderr); a render prints neither.
# Exit codes: 0 ok; 2 a bad argument, a missing helm, yq or kubectl, a failed check, a failed `kubectl get`,
#      a failed second create (its first is removed again) or a bash older than 4 (every mode stops); else
#      the exit code of a failing helm or yq, and kubectl's own when the FIRST create fails; 130 / 143 / 129
#      stopped by INT / TERM / HUP in --create-secrets (its temporary directory is removed first).
# ===========================================================================
set -Eeuo pipefail
set -o errtrace

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=/dev/null
source "${REPO_ROOT}/scripts/lib/common.sh"
trap 'lib_err_trap "k8s-bootstrap" "${LINENO}" "${BASH_COMMAND}" "$?"' ERR
# shellcheck disable=SC2034 # read by the library's die
LIB_EXIT=2 # every refusal of this script has always exited 2, so the library's die does too
DIR="${REPO_ROOT}/infra/k8s/bootstrap"
CHART="${REPO_ROOT}/charts/app"

usage() { sed -n '/^# Usage:/,/^# Needs/s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"; }
# need_value OPTION COUNT WORD: an option's value is a word that is present, not empty and does not start with "-".
# A forgotten value would otherwise take the next option (perhaps a --chart-set KEY=PASSWORD) and print it later;
# the text is never printed.
need_value() { [[ "$2" -ge 2 && -n "${3-}" && "$3" != -* ]] || die "$1 needs a value (the word after it is not printed)"; }
# values_file OPTION WORD: an existing file. KEY=PASSWORD typed for --chart-set is not one, so a word with an = is
# not printed; any other is, so that a mistyped path can be seen.
values_file() {
  [[ ! -f "$2" ]] || return 0
  [[ "$2" != *=* ]] || die "$1 needs an existing file: a values file is meant here, a single chart value is given with --chart-set KEY=VALUE (the text given is not printed)"
  die "$1 needs an existing file, not: $2"
}

# The run banner shows the command as typed, except the value of a --chart-set (it may be a secret): KEY=***.
ORIG_ARGS=() prev=""
for a in "$@"; do
  case "${prev}" in --chart-set | --chart-set-string) a="${a%%=*}=***" ;; esac
  ORIG_ARGS+=("${a}") prev="${a}"
done

[[ $# -ge 1 ]] || {
  usage >&2; exit 2
}
case "$1" in
  -h | --help)
    usage; exit 0
    ;;
  dev | qa | prod | local | preview)
    DEPLOY_ENV="$1"; shift
    ;;
  production) die "the environment production is now called prod: use prod (see wiki/upgrade-to-v5.md)" ;;
  *) die "unknown environment (dev, qa, prod, local or preview; the text given is not printed)" ;;
esac

args=() extra=() files=("${DIR}/values.yaml" "${DIR}/values.${DEPLOY_ENV}.yaml") release="" namespace="" create_secrets=""
chart_files=("${CHART}/values.yaml" "${CHART}/values.${DEPLOY_ENV}.yaml") chart_sets=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --release | --namespace)
      need_value "$1" $# "${2-}"
      need_label "$1" "$2"
      if [[ "$1" == --release ]]; then release="$2"; else namespace="$2"; fi
      shift 2
      ;;
    --chart-values)
      need_value "$1" $# "${2-}"
      values_file "$1" "$2"
      chart_files+=("$2"); shift 2
      ;;
    --chart-set | --chart-set-string)
      need_value "$1" $# "${2-}"
      [[ "$2" == *=* ]] || die "$1 needs KEY=VALUE"
      chart_sets+=("--${1#--chart-}" "$2"); shift 2
      ;;
    --db)
      args+=(--set tenant.database.inCluster=true); shift
      ;;
    --no-db)
      args+=(--set tenant.database.inCluster=false); shift
      ;;
    --values)
      need_value "$1" $# "${2-}"
      values_file "$1" "$2"
      extra+=("$2")
      args+=(-f "$2"); shift 2
      ;;
    --create-secrets)
      create_secrets=1; shift
      ;;
    -v | --verbose)
      lib_verbose_on; shift
      ;;
    -h | --help)
      usage; exit 0
      ;;
    *) refuse_arg "$1" ;;
  esac
done

[[ -z "${create_secrets}" || "${DEPLOY_ENV}" == preview ]] || die "--create-secrets is for preview only"
[[ -n "${create_secrets}" ]] || command -v helm >/dev/null 2>&1 || die "helm is required to render (scripts/tools.sh install helm4)"
command -v yq >/dev/null 2>&1 || die "yq is required to read the config (scripts/tools.sh install yq)"
# A --values file with its keys at the top level (as operators keep them) is nested below tenant:, in a copy that
# takes its place for yq and helm. A file that has tenant: is taken as it is.
if ((${#extra[@]})); then
  values_dir="$(umask 077 && mktemp -d)"
  # shellcheck disable=SC2016 # the hook expands it when it runs
  exit_hook_add 'rm -rf "$values_dir"'
  for ((i = 0; i < ${#args[@]}; i++)); do
    [[ "${args[i]}" == -f ]] || continue
    file="${args[i + 1]}"
    # A null tenant: would take the place of the environment's whole tenant and render the package's defaults.
    tags="$(yq ea 'select(tag == "!!map") | select(has("tenant")) | .tenant | tag' "${file}")"
    ! grep -Evqx -- '---|!!map|' <<<"${tags}" || die "--values ${file}: tenant: is not a map: give it keys, or remove the line"
    keys="$(yq ea '[select(tag == "!!map") | keys | .[]] | unique | (contains(["tenant"]) | tostring) + " " + (length | tostring)' "${file}")"
    case "${keys}" in
      "true 1") ;;
      true*) die "--values ${file}: it has tenant: and other keys beside it: put every key below tenant:, or none" ;;
      *)
        yq '{"tenant": (. // {})}' "${file}" >"${values_dir}/${i}.yaml"
        file="${values_dir}/${i}.yaml" args[i + 1]="${values_dir}/${i}.yaml"
        ;;
    esac
    files+=("${file}")
  done
fi
# One config value: the bootstrap files merged in order (values.yaml, values.<env>.yaml, --values).
conf() { yq ea ". as \$i ireduce ({}; . * \$i) | .tenant.$1 // \"\"" "${files[@]}"; }

release="${release:-$(conf release)}"
if [[ -z "${release}" ]]; then
  lib_default_release
  : "${DEPLOY_RELEASE?set by lib_default_release}"
  release="${DEPLOY_RELEASE}"
fi
need_label release "${release}"
namespace="${namespace:-$(conf namespace)}"
namespace="${namespace:-${release}-$(conf environment)}"
need_label namespace "${namespace}"

# --create-secrets: the previews' database password, generated here once and shared by every preview
# (the preview deployer can read every Secret of the namespace, so a password per preview would
# separate nothing). Values go to kubectl in files only this user can read, never on a command line.
if [[ -n "${create_secrets}" ]]; then
  # The limit on each short kubectl call (same pattern as retry in lib/common.sh: no zero, no leading zero).
  need_request_limit --no-text
  : "${DEPLOY_REQUEST_TIMEOUT_SECONDS?set by need_request_limit in lib/common.sh}"
  # On the reads and the delete only. A create is left without a limit: a client that gave up could not tell
  # whether the server went on to create the Secret, and the "only one exists" refusal would then trip a re-run.
  limit="--request-timeout=${DEPLOY_REQUEST_TIMEOUT_SECONDS}s"
  command -v kubectl >/dev/null 2>&1 || die "kubectl is required for --create-secrets"
  chart_value() { yq ea ". as \$i ireduce ({}; . * \$i) | .$1 // \"\"" "${chart_files[@]}"; }
  app_secret="$(chart_value secrets.existingSecret)"
  db_secret="$(chart_value postgresql.existingSecret)"
  db_key="$(chart_value postgresql.existingSecretKey)"
  db_user="$(chart_value secrets.dbUser)"
  db_namespace="${namespace}-$(conf dbSuffix)"
  for v in app_secret db_secret db_key db_user; do
    [[ "${!v}" =~ ^[A-Za-z0-9]([-._A-Za-z0-9]{0,251}[A-Za-z0-9])?$ ]] ||
      die "values.preview.yaml must name secrets.existingSecret, postgresql.existingSecret, its key and secrets.dbUser (${v} is '${!v}')"
  done
  # The name if the Secret exists, nothing if not; any other kubectl error stops here.
  have() { run_read kubectl -n "$1" get secret "$2" --ignore-not-found -o name "${limit}" || die "cannot read secret $2 in $1"; }
  found_app="$(have "${namespace}" "${app_secret}")"
  found_db="$(have "${db_namespace}" "${db_secret}")"
  if [[ -n "${found_app}" && -n "${found_db}" ]]; then
    echo "k8s-bootstrap: kept ${namespace}/${app_secret} and ${db_namespace}/${db_secret}"
    exit 0
  fi
  [[ -z "${found_app}${found_db}" ]] ||
    die "only one of ${namespace}/${app_secret} and ${db_namespace}/${db_secret} exists; delete it (the preview databases then need recreating) and re-run"
  run_banner "k8s-bootstrap" "context=$(run_read kubectl config current-context 2>/dev/null || echo unknown) env=${DEPLOY_ENV}" -- ${ORIG_ARGS[@]+"${ORIG_ARGS[@]}"}
  secret_dir="$(umask 077 && mktemp -d)"
  # shellcheck disable=SC2016 # the hook expands it when it runs
  exit_hook_add 'rm -rf "$secret_dir"'
  # TERM and HUP: the library traps them, and bash runs a trap only after the foreground child (kind, helm) ends,
  # which can be minutes. The default action ends this script at once, still runs the EXIT hooks, and the caller
  # sees 143 or 129. INT keeps the library's trap.
  trap - TERM HUP
  (
    umask 077
    printf '%s' "${db_user}" >"${secret_dir}/user"
    od -An -N24 -tx1 /dev/urandom | tr -d ' \n' >"${secret_dir}/password"
    od -An -N24 -tx1 /dev/urandom | tr -d ' \n' >"${secret_dir}/stats"
  )
  step_begin "create the app Secret"
  kubectl -n "${namespace}" create secret generic "${app_secret}" --from-file="DB_USER=${secret_dir}/user" \
    --from-file="DB_PASSWORD=${secret_dir}/password" --from-file="STATS_PASS=${secret_dir}/stats" >/dev/null
  step_end
  # Both or neither: a failed second create (its namespace not applied yet, say) removes the first again.
  step_begin "create the database Secret"
  if ! kubectl -n "${db_namespace}" create secret generic "${db_secret}" --from-file="${db_key}=${secret_dir}/password" >/dev/null; then
    step_end 1
    step_begin "remove the app Secret again"
    kubectl -n "${namespace}" delete secret "${app_secret}" "${limit}" >/dev/null ||
      die "cannot create ${db_namespace}/${db_secret}, nor remove ${namespace}/${app_secret} again: delete it, then re-run"
    step_end
    die "cannot create ${db_namespace}/${db_secret} (is the bootstrap applied?); removed ${namespace}/${app_secret} again, so nothing was kept"
  fi
  step_end
  echo "k8s-bootstrap: created ${namespace}/${app_secret} and ${db_namespace}/${db_secret}"
  exit 0
fi
chart_args=(-f "${CHART}/values.${DEPLOY_ENV}.yaml" -n "${namespace}")
for f in "${chart_files[@]:2}"; do chart_args+=(-f "${f}"); done
for key in fullname:fullnameOverride nameOverride:nameOverride serviceAccountName:serviceAccount.name; do
  value="$(conf "${key%%:*}")"
  [[ -z "${value}" ]] || {
    need_label "${key%%:*}" "${value}"
    chart_args+=(--set-string "${key##*:}=${value}")
  }
done
# The bootstrap's own sets come last: helm applies the last --set of a key, so a forwarded
# rbac.create=false cannot drop the app's Role.
chart_args+=("${chart_sets[@]}" --set rbac.create=true)
gmp_rules="$(conf gmpClusterRules)"
# The flavour is read from the chart values files below; a --set of it is not, so refuse one.
if [[ "${gmp_rules}" == "true" ]]; then
  for ((i = 1; i < ${#chart_sets[@]}; i += 2)); do
    [[ ! "${chart_sets[i]}" =~ (^|,)monitoring\.flavour= ]] ||
      die "monitoring.flavour cannot be a --chart-set: the bootstrap reads it from the chart values files, so pass it in one with --chart-values"
  done
fi

# Render both before printing either, so a failure prints nothing.
boot="$(run_read helm template bootstrap "${DIR}" -f "${DIR}/values.${DEPLOY_ENV}.yaml" "${args[@]}" \
  --set-string "tenant.release=${release}" --set-string "tenant.namespace=${namespace}")"
# The objects come from the chart tenant below charts/; the line that names each one's file stays as it was.
packaged="# Source: k8s-bootstrap/charts/tenant/" own="# Source: k8s-bootstrap/"
boot="${boot//"${packaged}"/"${own}"}"
# app.yaml holds every object of the app, so they are picked from its part of the whole render, by kind and name.
# A template of the project's own may hold a name that ends the same; its part is left out. An object without a
# "# Source:" line belongs to the one above it.
app_part() { awk 'BEGIN { app = 1 } /^# Source: / { app = ($0 ~ /^# Source: [^\/]+\/templates\/app\.yaml$/) } app || $0 == "---"' <<<"${render}"; }
render="$(run_read helm template "${release}" "${CHART}" "${chart_args[@]}")"
app_rbac="$(app_part | lib_pick_objects app/templates/rbac.yaml Role '*-role' RoleBinding '*-binding')" ||
  die "the chart's render has no Role and RoleBinding for the app"
# sharedServiceAccount (preview): the ServiceAccount the namespace's releases share; the app's
# RoleBinding above binds it. The chart there runs with serviceAccount.create false.
if [[ "$(conf sharedServiceAccount)" == "true" ]]; then
  render="$(run_read helm template "${release}" "${CHART}" "${chart_args[@]}" --set serviceAccount.create=true)"
  account="$(yq 'select(.kind == "RoleBinding") | .subjects[0].name' <<<"${app_rbac}")"
  account="$(app_part | lib_pick_objects app/templates/serviceaccount.yaml ServiceAccount "${account}")" ||
    die "the chart's render has no ServiceAccount that the app's RoleBinding binds"
  app_rbac+=$'\n'"${account}"
fi
# gmpClusterRules: the chart's cluster-scoped ClusterRules (Google Managed Prometheus), which the
# deployer cannot apply. Same pattern as the app's Role: rendered from the chart, applied here.
cluster_rules=""
if [[ "${gmp_rules}" == "true" ]]; then
  # Only for an environment whose chart flavour is gmp: with the operator flavour the PrometheusRule
  # already holds these alerts, and forcing gmp here would run them twice.
  flavour="$(yq ea ". as \$i ireduce ({}; . * \$i) | .monitoring.flavour // \"prometheus-operator\"" "${chart_files[@]}")"
  [[ "${flavour}" == "gmp" ]] ||
    die "gmpClusterRules is true but the chart's monitoring.flavour for ${DEPLOY_ENV} is '${flavour}', not gmp: set monitoring.flavour: gmp in values.${DEPLOY_ENV}.yaml (or --chart-values), or turn gmpClusterRules off"
  render="$(run_read helm template "${release}" "${CHART}" "${chart_args[@]}" \
    --set monitoring.gmp.clusterRules.enabled=true)"
  cluster_rules="$(app_part | lib_pick_objects app/templates/gmp-cluster-rules.yaml ClusterRules '*-alerts')" ||
    die "the chart's render has no ClusterRules"
  # The chart's deploy guard refuses the placeholder runbook link in production, but this render is
  # not the deploy (and runs without guards.rejectPlaceholders), so refuse it here too. Like the
  # guard, the placeholder is built in pieces (infra/adapt/adopt.sh stamps every whole copy) and
  # matched in any case.
  placeholder_repo="your-org/""your-repo"
  if [[ "${DEPLOY_ENV}" == prod ]] && grep -Eiq "runbook_url: \"[^\"]*github\\.com/${placeholder_repo}/" <<<"${cluster_rules}"; then
    die "the ClusterRules' runbook links still use the placeholder monitoring.runbookUrl (github.com/${placeholder_repo}/...): set it in values.prod.yaml (or --chart-values / --chart-set)"
  fi
fi
printf '%s\n%s\n' "${boot}" "${app_rbac}"
[[ -z "${cluster_rules}" ]] || printf '%s\n' "${cluster_rules}"
