#!/usr/bin/env bash
# your-service-name — adaptable service template (see wiki/getting-started.md)
# ===========================================================================
# kind-deploy.sh — deploy and test the chart in the local kind cluster `fst`
# ===========================================================================
# The kind job's one sequence: CI (.github/workflows/reusable-kind.yml) and `make kind-deploy` run
# this script. It targets fst only, through .local/kind/kubeconfig (an inherited KUBECONFIG is
# ignored, and any other context is refused), with a pinned kubectl within one minor of the server.
#
#   1. Build the three images through the images job's build path (scripts/ci/build-image.sh), load
#      them into fst and remove the local tags. No registry, no push.
#   2. As cluster admin: the bootstrap for `local` (scripts/k8s-bootstrap.sh) in the namespace for
#      ct, and the Gateway API CRDs from their pinned source.
#   3. ct lint, then ct install (each ci/ values file, with values.local.yaml) in the ct namespace;
#      ct's own helm calls carry the deployer's identity, which the run checks.
#   4. The release: with --base REF, the chart of REF first (with its own values files, and only the
#      overrides its values.yaml knows; its own backend image when REF has the Python package under
#      another name), a row written to the database, then the upgrade to this
#      checkout's chart; else this checkout's chart. A base that still renders its namespaces or the
#      app's Role (scripts/ci/chart-predates-bootstrap.sh) is installed as cluster admin, its own
#      model, and moved with scripts/migrate-to-bootstrap.sh before the deployer's upgrade; any other
#      gets the release namespace's bootstrap first. Then helm test, a backup and its verification, and
#      scripts/db-backup.sh run through (its fetch Pod and copy) with the dump checked.
#   5. The WAF on (an upgrade), its Pod checked against the restricted profile, helm test again.
#   6. The deploy-ops checks of the deployer identity.
# Every install, upgrade, test and status runs as the bootstrap's deployer (helm --kube-as-user /
# --kube-as-group), except a base chart's that predates the bootstrap: that install and its move
# onto the bootstrap run as cluster admin, as such a release was deployed then. Secrets are generated once into .local/kind (gitignored).
#
# Usage: kind-deploy.sh [--base REF] [--frontend KIND] [-v|--verbose]
#   --base REF     install the chart at REF first, then upgrade to this checkout's (the upgrade test)
#   --frontend KIND  nextjs (default) or astro: the frontend.kind of every chart that knows it; a base chart
#                  that does not is installed with its own frontend, so the upgrade switches it
#   -v, --verbose  show each kubectl and helm read as a "▷ ..." line on stderr
# Env: PYTHON (a Python with PyYAML for the image matrix). Files: .local/kind (scripts/lib/kind.sh).
#      DEPLOY_REQUEST_TIMEOUT_SECONDS: the limit on each short kubectl call (default 30; a positive whole
#      number of seconds, no leading zero, else exit 2 before any kubectl call). It is never put on an
#      apply, an exec or the port-forward, nor on helm, ct and the Job waits, which have their own limits.
# Writes: images into fst, the cluster's namespaces, RBAC, release and Jobs, and .local/kind/values.yaml.
#      The run banner and the step table go to stderr; stdout is the "==> step" and "ok" lines, as before.
# Exit codes: 0 ok; 1 a check or a step failed; 2 usage or a bad DEPLOY_REQUEST_TIMEOUT_SECONDS;
#      130 / 143 / 129 stopped by INT / TERM / HUP (the cleanup runs first); else the failing command's own.
# ===========================================================================
set -Eeuo pipefail
set -o errtrace

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=/dev/null
source "${REPO_ROOT}/scripts/lib/common.sh"
trap 'lib_err_trap "kind-deploy" "${LINENO}" "${BASH_COMMAND}" "$?"' ERR
# shellcheck source=/dev/null
source "${REPO_ROOT}/scripts/lib/kind.sh"
# shellcheck source=/dev/null
source "${REPO_ROOT}/scripts/ci/migration-job-lib.sh"
# shellcheck source=/dev/null
source "${REPO_ROOT}/scripts/lib/sha256.sh"
# shellcheck source=/dev/null
source "${REPO_ROOT}/scripts/lib/manifest.sh"
: "${CLUSTER?set by lib/kind.sh}" "${CONTEXT?set by lib/kind.sh}" "${KIND_DIR?set by lib/kind.sh}"
CHART="${REPO_ROOT}/charts/app"
DEPLOY_ENV=local
GROUP=system:authenticated

# The step table's rows are named by the caller, never by the title, which can hold the deployer's identity.
step_open=false
step() { # title, table name
  if [[ "${step_open}" == true ]]; then step_end; fi
  step_begin "$2"
  step_open=true
  printf '\n==> %s\n' "$1"
}
# Local on purpose: the library's ok prints a check mark on stderr, and these "ok" lines are stdout.
ok() { echo "ok   $*"; }
usage() { sed -n '/^# Usage:/,/^# Env:/s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"; }

ORIG_ARGS=("$@") # the run banner shows the command as typed
base="" frontend=nextjs
while [[ $# -gt 0 ]]; do
  case "$1" in
    --base)
      # A value is a word that is present, not empty and does not start with "-"; the text is never printed.
      [[ $# -ge 2 && -n "$2" && "$2" != -* ]] || LIB_EXIT=2 die "--base needs a value (the word after it is not printed)"
      [[ "$2" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ ]] || LIB_EXIT=2 die "--base needs a commit or ref (the text given is not printed)"
      base="$2"; shift 2
      ;;
    --frontend)
      [[ $# -ge 2 && -n "$2" && "$2" != -* ]] || LIB_EXIT=2 die "--frontend needs a value (the word after it is not printed)"
      [[ "$2" == nextjs || "$2" == astro ]] || LIB_EXIT=2 die "--frontend needs nextjs or astro (the text given is not printed)"
      frontend="$2"; shift 2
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

lib_default_release
: "${DEPLOY_RELEASE?set by lib_default_release}"
RELEASE="${DEPLOY_RELEASE}"
need_label DEPLOY_RELEASE "${RELEASE}"
NAMESPACE="${RELEASE}-${DEPLOY_ENV}"
CT_NS="${RELEASE}-ct"

# ---- Check the request limit ----
need_request_limit --no-text
: "${DEPLOY_REQUEST_TIMEOUT_SECONDS?set by need_request_limit in lib/common.sh}"
LIMIT="--request-timeout=${DEPLOY_REQUEST_TIMEOUT_SECONDS}s"

# ---- The guards: fst's kubeconfig only, its one context, a kubectl within one minor ----------
[[ -f "${KIND_DIR}/kubeconfig" ]] || die "no ${KIND_DIR}/kubeconfig: run make kind-up first"
export KUBECONFIG="${KIND_DIR}/kubeconfig"
unset HELM_KUBECONTEXT HELM_KUBEAPISERVER HELM_KUBETOKEN HELM_KUBEASUSER HELM_KUBEASGROUPS
current="$(run_read kubectl config current-context)"
[[ "${current}" == "${CONTEXT}" ]] || die "refusing: the current context is '${current}', not ${CONTEXT}"
contexts="$(run_read kubectl config get-contexts -o name)"
[[ "${contexts}" == "${CONTEXT}" ]] || die "refusing: ${KUBECONFIG} holds other contexts than ${CONTEXT}"

minor() { jq -r ".$1.minor" <<<"$2" | tr -cd '0-9'; }
# Any kubectl reads the server's version (its skew warning is moot here: the leg's own is picked next).
server="$(minor serverVersion "$(run_read kubectl version -o json "${LIMIT}" 2>/dev/null)")"
pin="$(kind::kubectl_pin "${server}")"
[[ -n "${pin}" ]] || die "no pinned kubectl for a 1.${server} server (tools/kind-nodes.tsv)"
WORK="$(mktemp -d)"
pf_pid=""
built=()
cleanup() {
  [[ -z "${pf_pid}" ]] || kill "${pf_pid}" 2>/dev/null || true
  local ref
  for ref in "${built[@]}"; do docker image rm "${ref}" >/dev/null 2>&1 || true; done
  rm -rf "${WORK}"
}
exit_hook_add cleanup
# TERM and HUP: the library traps them, and bash runs a trap only after the foreground child (kind, helm) ends,
# which can be minutes. The default action ends this script at once, still runs the EXIT hooks, and the caller
# sees 143 or 129. INT keeps the library's trap.
trap - TERM HUP
mkdir -p "${WORK}/bin"
ln -s "$(command -v "${pin}")" "${WORK}/bin/kubectl"
export PATH="${WORK}/bin:${PATH}"
client="$(minor clientVersion "$(run_read kubectl version -o json "${LIMIT}")")"
((client - server <= 1 && server - client <= 1)) ||
  die "version skew: ${pin} is 1.${client}, the server 1.${server} (more than one minor apart)"
echo "kind-deploy: using ${pin} (1.${client} client, 1.${server} server)"
run_banner "kind-deploy" "cluster=${CLUSTER} env=${DEPLOY_ENV}" -- ${ORIG_ARGS[@]+"${ORIG_ARGS[@]}"}

# ---- The identities ---------------------------------------------------------------------------
cd "${REPO_ROOT}"
kc() { kubectl --context "${CONTEXT}" "$@"; }
# A short read: get, can-i, logs (not -f), shown under --verbose. Never an apply, an exec, a port-forward, or a create (a client
# that gave up could not tell whether the server went on to create the object). A delete is kc ... "$LIMIT".
kcs() { run_read kubectl --context "${CONTEXT}" "$@" "${LIMIT}"; }
# kcs_quiet: the same read, not shown (a polling round after the first).
kcs_quiet() { kc "$@" "${LIMIT}"; }
# shellcheck disable=SC2016 # yq's own variables, not the shell's
deployer="$(yq ea '. as $i ireduce ({}; . * $i) | .deployer.name' infra/k8s/bootstrap/values.yaml "infra/k8s/bootstrap/values.${DEPLOY_ENV}.yaml")"
as_deployer=(--as "${deployer}" --as-group "${GROUP}")
helm_as() { helm --kube-context "${CONTEXT}" --kube-as-user "${deployer}" --kube-as-group "${GROUP}" "$@"; }
helm_r() { run_read helm --kube-context "${CONTEXT}" --kube-as-user "${deployer}" --kube-as-group "${GROUP}" "$@"; }
# What the installed chart called the release's objects (a fullnameOverride in a values file renames them).
fullname=""
read_fullname() {
  fullname="$(run_read helm --kube-context "${CONTEXT}" get manifest "${RELEASE}" -n "${NAMESPACE}" | manifest::fullname)" ||
    die "cannot tell the object names of release ${RELEASE} from its manifest (helm get manifest)"
}
backend_port="$(yq '.config.BACKEND_PORT' "${CHART}/values.yaml")"
api_version="$(yq '.config.API_VERSION' "${CHART}/values.yaml")"

# The database password, generated once and kept with the cluster (the data outlives a run).
values="${KIND_DIR}/values.yaml"
if [[ ! -f "${values}" ]]; then
  (
    umask 077
    printf 'secrets:\n  dbPassword: "%s"\n  statsPass: "%s"\n' \
      "$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')" "$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')" >"${values}"
  )
fi
# The values every install gets on top of the chart's own values.local.yaml, one argument per line: the
# images built here and the scrape peers (a Pod of the release namespace, so helm test's collector Job
# proves them). Only what that chart's values.yaml knows, so the base commit's chart is installed with
# its own values and this run's overrides it understands.
kind_args() { # chart dir, namespace
  local chart="$1" ns="$2" id
  for id in "${image_ids[@]}"; do
    if yq -e ".images | has(\"${id}\")" "${chart}/values.yaml" >/dev/null 2>&1; then
      printf '%s\n' --set-string "images.${id}.registry=" --set-string "images.${id}.repository=kind-${CLUSTER}/${id}" \
        --set-string "images.${id}.tag=${tag}"
    fi
  done
  # nextjs is the chart's default: nothing is set for it.
  if [[ "${frontend}" == astro ]] && yq -e '.frontend | has("kind")' "${chart}/values.yaml" >/dev/null 2>&1; then
    printf '%s\n' --set-string frontend.kind=astro
  fi
  if yq -e '.networkPolicy | (has("monitoringNamespaceSelector") and has("monitoringPodSelector"))' "${chart}/values.yaml" >/dev/null 2>&1; then
    printf '%s\n' --set-string "networkPolicy.monitoringNamespaceSelector.kubernetes\\.io/metadata\\.name=${ns}" \
      --set-string "networkPolicy.monitoringPodSelector.metrics-collector=true"
  fi
}

# ---- 1. Images ------------------------------------------------------------------------------------
step "build the images (scripts/ci/build-image.sh) and load them into ${CLUSTER}" "images"
python="${PYTHON:-}"
[[ -n "${python}" ]] || { if [[ -x .venv/bin/python ]]; then python=.venv/bin/python; else python=python3; fi; }
head_sha="$(git rev-parse HEAD)"
matrix="$(GITHUB_REF_NAME="${GITHUB_REF_NAME:-local}" GITHUB_REF_TYPE="${GITHUB_REF_TYPE:-branch}" \
  GITHUB_SHA="${GITHUB_SHA:-${head_sha}}" GITHUB_REPOSITORY_OWNER="${GITHUB_REPOSITORY_OWNER:-local}" \
  GITHUB_REPOSITORY="${GITHUB_REPOSITORY:-local/local}" BUILD_ARM64=false \
  "${python}" .github/scripts/container_matrix.py --matrix | sed -n 1p)"
tag="kind-$(date +%s)"
image_ids=()
while read -r id; do
  entry="$(ID="${id}" jq -c '.include[] | select(.id == env.ID)' <<<"${matrix}")"
  ref="kind-${CLUSTER}/${id}:${tag}"
  built+=("${ref}")
  SOURCE_URL="${SOURCE_URL:-https://example.invalid/local/kind}" VCS_REF="${VCS_REF:-${head_sha}}" \
    VCS_BRANCH="${VCS_BRANCH:-local}" bash scripts/ci/build-image.sh "${entry}" "${ref}"
  kind load docker-image --name "${CLUSTER}" "${ref}"
  docker image rm "${ref}" >/dev/null
  image_ids+=("${id}")
done < <(jq -r '.include[].id' <<<"${matrix}")
ok "images built and loaded: $(jq -r '[.include[].id] | join(", ")' <<<"${matrix}") (${tag})"

# ---- 2. The admin bootstrap -------------------------------------------------------------------
step "the admin bootstrap (${DEPLOY_ENV}) for ${CT_NS}, and the Gateway API CRDs" "admin bootstrap"
# The release namespace's bootstrap comes with the release (step 4): a base chart from before the
# bootstrap creates its namespaces itself, and the migration applies the bootstrap over them.
bootstrap() { scripts/k8s-bootstrap.sh "${DEPLOY_ENV}" --release "${RELEASE}" --namespace "$1" | kc apply -f -; }
bootstrap "${CT_NS}"
# The pinned source and sha256 of charts/app/ci/crds/sources.tsv, from the crd-sources cache.
crd_sha="$(awk -F'\t' '$1 == "gateway-api" {print $4}' "${CHART}/ci/crds/sources.tsv")"
crd="${REPO_ROOT}/.tools/crd-sources/${crd_sha}"
[[ -f "${crd}" ]] || die "${crd} is missing: run scripts/tools.sh install crd-sources"
[[ "$(sha256::hash "${crd}")" == "${crd_sha}" ]] || die "${crd} does not match its pinned sha256"
kc apply --server-side -f "${crd}" >/dev/null
ok "bootstrap applied; Gateway API CRDs applied"

# ---- 3. ct lint, ct install ---------------------------------------------------------------------
step "ct lint and ct install (the deployer, in ${CT_NS})" "ct lint and install"
ct lint --config .github/ct.yaml --charts "${CHART}"
# A release an earlier, interrupted run left behind would clash with ct's (the fixed ServiceAccount name).
leftovers="$(helm_r list -n "${CT_NS}" -q --deployed --failed --pending)"
for leftover in ${leftovers}; do helm_as uninstall "${leftover}" -n "${CT_NS}" --wait; done
mapfile -t ct_set < <(kind_args "${CHART}" "${CT_NS}")
# --debug prints each helm call ct makes, so the run checks that ct's own helm install, test and
# uninstall carry the deployer's identity (--helm-extra-args reaches every one of them).
ct install --config .github/ct.yaml --charts "${CHART}" --namespace "${CT_NS}" --debug \
  --helm-extra-args "--timeout 540s --kube-as-user ${deployer} --kube-as-group ${GROUP}" \
  --helm-extra-set-args "--values=${CHART}/values.local.yaml --values=${values} ${ct_set[*]}" 2>&1 | tee "${WORK}/ct.log"
ct_tests="$(grep -E "^(>>> )?helm test " "${WORK}/ct.log" || true)"
[[ "$(wc -l <<<"${ct_tests}")" -ge 3 && -n "${ct_tests}" ]] || die "ct ran fewer helm tests than its three ci/ values files"
if grep -v -- "--kube-as-user ${deployer} --kube-as-group ${GROUP}" <<<"${ct_tests}"; then
  die "ct ran a helm test without the deployer's identity (above)"
fi
ok "ct install passed for every ci/ values file; its $(wc -l <<<"${ct_tests}") helm tests ran as ${deployer}"

# ---- 4. The release, and the upgrade test --------------------------------------------------------
# A failed deploy prints the newest migration Job's status and logs (helm prints neither), as
# scripts/ci/deploy-env.sh does.
deploy() { # chart dir, extra helm args...
  local chart="$1"; shift
  local -a args
  local rc=0
  mapfile -t args < <(kind_args "${chart}" "${NAMESPACE}")
  helm_as upgrade --install "${RELEASE}" "${chart}" -n "${NAMESPACE}" -f "${chart}/values.local.yaml" -f "${values}" \
    "${args[@]}" --history-max 5 --server-side=true --force-conflicts --wait --wait-for-jobs --timeout 9m "$@" \
    2>&1 | tee "${WORK}/helm.log" || rc=$?
  ! grep -qi forbidden "${WORK}/helm.log" || die "the deployer was refused: $(grep -i forbidden "${WORK}/helm.log")"
  if ((rc != 0)); then
    migration_job_lib::report_newest "${NAMESPACE}" "${RELEASE}" >&2
    die "helm upgrade --install failed (${rc}); the migration Job's status and logs are above"
  fi
}
package_moved() { # commit: 0 when it has a Python package under src/ that this checkout does not have
  local init
  while read -r init; do
    [[ -e "${init}" ]] || return 0
  done < <(git ls-tree -r --name-only "$1" -- src | grep -E '^src/[^/]+/__init__\.py$' || true)
  return 1
}
migrated() { # the migration Job of the current revision succeeded; --admin: read it as cluster admin
  local rev job
  local -a h=(helm_r)
  [[ "${1-}" != --admin ]] || h=(run_read helm --kube-context "${CONTEXT}")
  rev="$("${h[@]}" history "${RELEASE}" -n "${NAMESPACE}" --max 1 -o json | jq -r '.[0].revision')"
  job="$(kcs -n "${NAMESPACE}" get jobs -l app.kubernetes.io/component=migration -o json |
    jq -r --arg r "-r${rev}" '.items[] | select(.metadata.name | endswith($r)) | select(.status.succeeded == 1) | .metadata.name')"
  [[ -n "${job}" ]] || die "no succeeded migration Job for revision ${rev}"
  ok "migration Job ${job} (revision ${rev}) succeeded"
}
psql_db() {
  kc -n "${NAMESPACE}-db" exec "${fullname}-postgresql-0" -- psql -X -q -t -A -v ON_ERROR_STOP=1 \
    -U "$(yq '.postgresql.auth.user' "${CHART}/values.yaml")" -d "$(yq '.postgresql.auth.database' "${CHART}/values.yaml")" -c "$1"
}
uids() { # the namespaces and the database's volumes, by uid
  kcs get namespace "${NAMESPACE}" "${NAMESPACE}-db" -o jsonpath='{range .items[*]}{.metadata.name}={.metadata.uid}{"\n"}{end}'
  local pv
  for pv in $(kcs -n "${NAMESPACE}-db" get pvc -o jsonpath='{.items[*].spec.volumeName}'); do
    kcs get pv "${pv}" -o jsonpath='{.metadata.name}={.metadata.uid}{"\n"}'
  done
}

if [[ -n "${base}" ]]; then
  commit="$(git rev-parse --verify --quiet "${base}^{commit}")" || die "--base ${base} is not a commit here"
  mkdir -p "${WORK}/base"
  base_chart="$(lib_chart_of_commit "${commit}" "${WORK}/base")" || die "no chart at ${base} (above)"
  # A base chart from before the PostgreSQL Pod mounted the backup PVC cannot bind that PVC before
  # the first backup on a WaitForFirstConsumer class, so its --wait would time out: install it
  # without backups (the upgrade below turns them on).
  base_extra=()
  base_db="$(run_read helm template "${RELEASE}" "${base_chart}" -n "${NAMESPACE}" -f "${base_chart}/values.local.yaml" -f "${values}" \
    --show-only templates/postgresql-statefulset.yaml 2>/dev/null || true)"
  if ! grep -q 'claimName: .*-pg-backup-pvc' <<<"${base_db}"; then
    echo "kind-deploy: the base chart does not bind its backup PVC at install: installing it without backups"
    base_extra=(--set postgresql.backup.enabled=false)
  fi
  # A base chart that still renders its namespaces or the app's Role (decided from its own render)
  # predates the deployer model: it is installed as cluster admin, its own model, then migrated.
  predates=false rc=0
  scripts/ci/chart-predates-bootstrap.sh "${base_chart}" -f "${values}" || rc=$?
  case "${rc}" in
    0) predates=true ;;
    1) ;;
    *) die "the base chart at ${base} does not render (above)" ;;
  esac
  # The images the base chart cannot take from this checkout, from the base commit's own sources: the backend's when
  # that commit has the package under another name (its chart starts it by that name) and, for a base from before the
  # deployer model, those it names that this checkout does not build.
  own_backend=false
  ! package_moved "${commit}" || own_backend=true
  if [[ "${predates}" == true || "${own_backend}" == true ]]; then
    mkdir -p "${WORK}/src"
    git archive "${commit}" | tar -x -C "${WORK}/src"
    base_matrix="$(GITHUB_REF_NAME=base GITHUB_REF_TYPE=branch GITHUB_SHA="${commit}" GITHUB_REPOSITORY_OWNER=local \
      GITHUB_REPOSITORY=local/local BUILD_ARM64=false "${python}" .github/scripts/container_matrix.py --matrix \
      --config "${WORK}/src/.github/container-images.yml" --root "${WORK}/src" | sed -n 1p)"
    while read -r id; do
      if [[ "${id}" == backend && "${own_backend}" == true ]]; then
        why="its package has another name"
      elif [[ "${predates}" == true && " ${image_ids[*]} " != *" ${id} "* ]]; then
        why="this checkout has none"
      else
        continue
      fi
      yq -e ".images | has(\"${id}\")" "${base_chart}/values.yaml" >/dev/null 2>&1 || continue
      entry="$(ID="${id}" jq -c '.include[] | select(.id == env.ID)' <<<"${base_matrix}")"
      ref="kind-${CLUSTER}/${id}:${tag}-base"
      built+=("${ref}")
      (cd "${WORK}/src" && GIT_DIR="${REPO_ROOT}/.git" SOURCE_URL="${SOURCE_URL:-https://example.invalid/local/kind}" \
        VCS_REF="${commit}" VCS_BRANCH=base bash "${REPO_ROOT}/scripts/ci/build-image.sh" "${entry}" "${ref}")
      kind load docker-image --name "${CLUSTER}" "${ref}"
      docker image rm "${ref}" >/dev/null
      base_extra+=(--set-string "images.${id}.registry=" --set-string "images.${id}.repository=kind-${CLUSTER}/${id}"
        --set-string "images.${id}.tag=${tag}-base")
      echo "kind-deploy: built the base commit's ${id} image (${why})"
    done < <(jq -r '.include[].id' <<<"${base_matrix}")
  fi
  if [[ "${predates}" == true ]]; then
    step "install the chart of the base commit ${base} as cluster admin (it predates the deployer model)" "base chart (admin)"
    mapfile -t base_args < <(kind_args "${base_chart}" "${NAMESPACE}")
    helm --kube-context "${CONTEXT}" upgrade --install "${RELEASE}" "${base_chart}" -n "${NAMESPACE}" --create-namespace \
      -f "${base_chart}/values.local.yaml" -f "${values}" "${base_args[@]}" "${base_extra[@]}" \
      --server-side=true --force-conflicts --wait --wait-for-jobs --timeout 9m
  else
    step "install the chart of the base commit ${base}, as the deployer" "base chart"
    bootstrap "${NAMESPACE}"
    deploy "${base_chart}" "${base_extra[@]}"
  fi
  if [[ "${predates}" == true ]]; then migrated --admin; else migrated; fi
  read_fullname
  marker="kind-${tag}"
  psql_db "CREATE TABLE IF NOT EXISTS kind_upgrade_check (marker text); INSERT INTO kind_upgrade_check VALUES ('${marker}')"
  uids >"${WORK}/before"
  ok "row written; namespaces and volumes recorded: $(paste -sd' ' "${WORK}/before")"
  if [[ "${predates}" == true ]]; then
    step "move the release onto the bootstrap (scripts/migrate-to-bootstrap.sh, as cluster admin)" "migrate to bootstrap"
    mapfile -t head_args < <(kind_args "${CHART}" "${NAMESPACE}")
    scripts/migrate-to-bootstrap.sh "${DEPLOY_ENV}" --context "${CONTEXT}" --release "${RELEASE}" --namespace "${NAMESPACE}" \
      --values "${values}" "${head_args[@]}" --yes
    ok "migrated onto the bootstrap"
  fi
  step "upgrade to this checkout's chart, as the deployer" "upgrade"
  deploy "${CHART}"
  migrated
  uids >"${WORK}/after"
  # Every namespace and volume of before is still there, by uid (the upgrade may add the backup PVC).
  ! grep -vxFf "${WORK}/after" "${WORK}/before" || die "a namespace or volume (above) was replaced by the upgrade"
  ok "no namespace or volume was deleted ($(wc -l <"${WORK}/before") kept, $(wc -l <"${WORK}/after") after)"
  [[ "$(psql_db "SELECT count(*) FROM kind_upgrade_check WHERE marker = '${marker}'")" == 1 ]] ||
    die "the row written before the upgrade is gone"
  ok "the database row survived the upgrade"
else
  step "install this checkout's chart, as the deployer" "install"
  bootstrap "${NAMESPACE}"
  deploy "${CHART}"
  migrated
fi
read_fullname
step "helm test, as the deployer" "helm test"
helm_as test "${RELEASE}" -n "${NAMESPACE}" --timeout 5m
ok "helm test passed"

step "a backup, then its verification (Jobs from the two CronJobs, as admin)" "backup and verify"
# The backup PVC was bound at install (the PostgreSQL Pod mounts it read-only); the backup Job
# writes a dump on that node and the verify Job restores the newest one into a scratch database.
db_ns="${NAMESPACE}-db"
run_job() { # name, cronjob, the log line it must print
  kc -n "${db_ns}" delete job "$1" --ignore-not-found "${LIMIT}" >/dev/null
  kc -n "${db_ns}" create job "$1" --from="cronjob/$2" >/dev/null
  # Until Complete or Failed (at most 300 s). The Job controller deletes a failed Job's Pod, so
  # each poll keeps the newest log: the running or last attempt's, or the one before it
  # (--previous) while a restarted container has printed nothing yet.
  local end=$((SECONDS + 300)) state="" rd=kcs # S95: the first round shows its reads, a later one runs them bare
  while ((SECONDS < end)); do
    state="$(${rd} -n "${db_ns}" get "job/$1" -o jsonpath='{range .status.conditions[?(@.status=="True")]}{.type} {end}')"
    ${rd} -n "${db_ns}" logs "job/$1" >"${WORK}/$1.log.new" 2>/dev/null || true
    [[ -s "${WORK}/$1.log.new" ]] ||
      ${rd} -n "${db_ns}" logs "job/$1" --previous >"${WORK}/$1.log.new" 2>/dev/null || true
    [[ ! -s "${WORK}/$1.log.new" ]] || mv "${WORK}/$1.log.new" "${WORK}/$1.failed.log"
    rd=kcs_quiet
    [[ " ${state}" != *" Complete "* && " ${state}" != *" Failed "* ]] || break
    sleep 0.5
  done
  if [[ " ${state}" != *" Complete "* ]]; then
    cat "${WORK}/$1.failed.log" >&2 2>/dev/null || echo "(no log of the Job's Pod was captured)" >&2
    die "the Job $1 (from $2) did not complete (${state:-no condition after 300 s})"
  fi
  kcs -n "${db_ns}" logs "job/$1" >"${WORK}/$1.log"
  grep -q "$3" "${WORK}/$1.log" || die "the Job $1 did not print '$3': $(cat "${WORK}/$1.log")"
}
run_job kind-backup "${fullname}-pg-backup" "Backup created: /backup/"
dump="$(sed -n 's/^Backup created: //p' "${WORK}/kind-backup.log")"
run_job kind-backup-verify "${fullname}-pg-backup-verify" "Backup verification completed successfully."
grep -qx "Latest backup: ${dump}" "${WORK}/kind-backup-verify.log" || die "the verify Job did not read ${dump}"
kc -n "${db_ns}" delete job kind-backup kind-backup-verify "${LIMIT}" >/dev/null
ok "backup Job wrote ${dump}; the verify Job restored it"

step "db-backup.sh against the chart's database (its fetch Pod and copy, as admin)" "db-backup.sh"
# The chart's own client image (on the node already, pinned by digest) is the fetch Pod's image. The
# script's output goes to a file, printed only when the script fails. DRY_RUN is pinned: the script reads it from
# the environment, and with DRY_RUN=true it exits before it makes the directory, so the step would fail with
# "left 0 files" instead of checking a dump.
fetch_image="$(yq '.postgresql.clientImage | .repository + "@" + .digest' "${CHART}/values.yaml")"
DRY_RUN=false scripts/db-backup.sh -n "${db_ns}" --cronjob "${fullname}-pg-backup" --pvc "${fullname}-pg-backup-pvc" \
  --dest "${WORK}/dumps" --fetch-image "${fetch_image}" >"${WORK}/db-backup.log" 2>&1 ||
  {
    cat "${WORK}/db-backup.log" >&2
    die "scripts/db-backup.sh failed (its output is above)"
  }
mapfile -t saved < <(find "${WORK}/dumps" -mindepth 1 -maxdepth 1 2>/dev/null)
[[ ${#saved[@]} -eq 1 ]] || die "db-backup.sh left ${#saved[@]} files in ${WORK}/dumps, not one: ${saved[*]}"
[[ "${saved[0]}" == *.sql.gz ]] || die "the dump ${saved[0]##*/} does not end in .sql.gz"
gzip -t "${saved[0]}" 2>/dev/null || die "the dump ${saved[0]##*/} is not valid gzip"
gzip -dc "${saved[0]}" >"${WORK}/dump.sql"
grep -qxF -- '-- PostgreSQL database dump complete' "${WORK}/dump.sql" ||
  die "the dump ${saved[0]##*/} lacks the line '-- PostgreSQL database dump complete'"
listed="$(kcs -n "${db_ns}" get pods -o name)"
left="$(grep '^pod/backup-fetch-' <<<"${listed}" || true)"
[[ -z "${left}" ]] || die "a fetch Pod was left in ${db_ns}: ${left}"
listed="$(kcs -n "${db_ns}" get jobs -o name)"
left="$(grep '[-]ondemand[-]' <<<"${listed}" || true)"
[[ -z "${left}" ]] || die "an on-demand Job was left in ${db_ns}: ${left}"
ok "db-backup.sh saved ${saved[0]##*/} (valid gzip, complete dump); no fetch Pod or on-demand Job left"

# ---- 5. The WAF ---------------------------------------------------------------------------------
step "the WAF on (an upgrade, as the deployer)" "WAF"
deploy "${CHART}" --set waf.enabled=true
[[ "$(kcs get namespace "${NAMESPACE}" -o jsonpath='{.metadata.labels.pod-security\.kubernetes\.io/enforce}')" == restricted ]] ||
  die "${NAMESPACE} does not enforce the restricted profile"
waf="$(kcs -n "${NAMESPACE}" get pods -l app.kubernetes.io/component=waf -o json | jq '.items[0]')"
[[ "$(jq -r '.spec.securityContext.runAsUser' <<<"${waf}")" == 65532 ]] || die "the WAF Pod spec does not run as 65532"
running_uid="$(jq -r '.status.containerStatuses[0].user.linux.uid // empty' <<<"${waf}")"
[[ "${running_uid}" == 65532 ]] || die "the running WAF container reports uid '${running_uid}', not 65532"
[[ "$(jq -r '.status.conditions[] | select(.type == "Ready") | .status' <<<"${waf}")" == True ]] || die "the WAF Pod is not Ready"
[[ "$(jq -r '.status.containerStatuses[0].restartCount' <<<"${waf}")" == 0 ]] || die "the WAF container restarted"
ok "the WAF Pod was admitted under enforce=restricted, runs as uid 65532 (spec and running container), probes pass"
helm_as test "${RELEASE}" -n "${NAMESPACE}" --timeout 5m
ok "helm test passed with the WAF: a benign request 200, an XSS probe 403"

# ---- 6. The deploy-ops checks of the deployer ----------------------------------------------------
step "the deployer's deploy-ops rights (${deployer})" "deploy-ops rights"
helm_r status "${RELEASE}" -n "${NAMESPACE}" >/dev/null
ok "helm status"
kcs -n "${NAMESPACE}" logs "deployment/${fullname}-backend" --tail 1 "${as_deployer[@]}" >/dev/null
ok "pods/log"
: >"${WORK}/pf.log" # the background child opens it later than the first read can come
kc -n "${NAMESPACE}" port-forward "svc/${fullname}-backend" ":${backend_port}" "${as_deployer[@]}" >"${WORK}/pf.log" 2>&1 &
pf_pid=$!
port=""
for _ in $(seq 50); do
  port="$(sed -n 's/^Forwarding from 127\.0\.0\.1:\([0-9]*\) .*/\1/p' "${WORK}/pf.log")"
  [[ -z "${port}" ]] || break
  sleep 0.2
done
[[ -n "${port}" ]] || die "the port-forward did not start: $(cat "${WORK}/pf.log")"
code="$(curl -sS --noproxy '*' -o /dev/null -w '%{http_code}' --max-time 10 "http://127.0.0.1:${port}/api/${api_version}/health")"
kill "${pf_pid}"
wait "${pf_pid}" 2>/dev/null || true
pf_pid=""
[[ "${code}" == 200 ]] || die "the health check over the port-forward answered ${code}"
ok "port-forward (health 200)"
if kc -n "${NAMESPACE}" exec "deployment/${fullname}-backend" "${as_deployer[@]}" -- true >"${WORK}/exec.log" 2>&1; then
  die "the deployer could exec into a Pod"
fi
grep -qi forbidden "${WORK}/exec.log" || die "exec failed, but not as Forbidden: $(cat "${WORK}/exec.log")"
ok "exec refused (forbidden)"
# Secrets: readable only in the namespaces the bootstrap bound the deployer in, refused everywhere else.
bound="$(kcs get rolebindings -A -o json | jq -r '.items[] | select(.metadata.name == "bootstrap-deployer") | .metadata.namespace')"
for ns in $(kcs get namespaces -o jsonpath='{.items[*].metadata.name}'); do
  for verb in get list; do
    answer="$(kcs auth can-i "${verb}" secrets -n "${ns}" "${as_deployer[@]}" || true)"
    if grep -qx "${ns}" <<<"${bound}"; then want=yes; else want=no; fi
    [[ "${answer}" == "${want}" ]] || die "${verb} secrets in ${ns}: ${answer}, want ${want}"
  done
done
ok "secrets get/list: yes only in $(paste -sd' ' <<<"${bound}"); no in every other namespace"
if kcs get secrets --all-namespaces "${as_deployer[@]}" >"${WORK}/secrets.log" 2>&1; then
  die "the deployer could list secrets cluster-wide"
fi
grep -qi forbidden "${WORK}/secrets.log" || die "the cluster-wide list failed, but not as Forbidden"
for ns in kube-system default; do
  if kcs -n "${ns}" get secrets "${as_deployer[@]}" >"${WORK}/secrets.log" 2>&1; then die "the deployer read secrets in ${ns}"; fi
  grep -qi forbidden "${WORK}/secrets.log" || die "reading secrets in ${ns} failed, but not as Forbidden"
done
ok "secrets refused cluster-wide, in kube-system and in default"
step_end
printf '\n==> %s\n' "done: ${RELEASE} in ${NAMESPACE} on ${CLUSTER} (KUBECONFIG=${KUBECONFIG})"
