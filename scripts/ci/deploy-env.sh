#!/usr/bin/env bash
# deploy-env.sh — deploy one environment by digest, verify, smoke test, and roll back on a failed check.
#
# 1. image values from the manifest plus the release digests (every digest must be sha256:<64 hex>); a
#    render first tells which images run, and only an image the release does not render may lack one
#    then every image the release runs must pull anonymously from GHCR, before any cluster call (1d)
# 2. record the last `deployed` Helm revision (none on a first install); then, on an existing release and before
#    anything changes, stop when the upgrade would delete a Namespace, Role or RoleBinding of that revision (not in
#    the new render and without resource-policy keep: a chart from before the admin bootstrap), or when the new render drops a StatefulSet, a PersistentVolumeClaim or a claim template of
#    that revision's manifest: its data would stay in the old volume and an empty one would start
# 3. helm upgrade --install --rollback-on-failure --server-side=true --force-conflicts --wait
#    --wait-for-jobs (the deploy takes ownership of every field it sets, server-side, so a hand edit
#    never blocks it; Helm rolls a failed upgrade back
#    itself; --wait-for-jobs makes a failed migration Job fail the release; a failed deploy prints the
#    migration Job's status and logs first; a first install first deletes a leftover Failed migration Job)
# 4. deploy-verify.sh (for each image the release renders a component for), then scripts/smoke-test.sh
#    through a port-forward
# 5. when verify or smoke fails: helm rollback to the recorded revision, then exit 1 (when the rollback fails
#    too, it says so, prints the last helm history entries and the Pods, and exits with helm's status)
#
# Usage: scripts/ci/deploy-env.sh [-h|--help]   (no other argument; it reads the environment below)
#
# Exit codes: 0 deployed, verified and smoke tested, or the render written (DEPLOY_RENDER_ONLY); 1 a failed check or
# deploy; 2 a malformed ALLOW_STATEFUL_REMOVAL or ALLOW_SERVICE_ACCOUNT_CHANGE; helm's own status for a failed
# upgrade or a failed rollback; 127 a
# missing tool (helm, kubectl, jq, yq, curl, python3; a render needs only helm, jq and python3); 130, 143 or 129
# after INT, TERM or HUP.
#
# Env (all required unless a default is shown): SERVICE_NAME DEPLOY_ENV (dev|qa|prod|preview) CHART_DIR
# DEPLOY_IMAGES (comma list of image ids; with frontend.kind astro it lists frontend-astro, and the script stops before
# any cluster call when it does not; with nextjs it must list frontend) DIGESTS (JSON of <ID>_IMAGE_DIGEST) IMAGE_TAG DEPLOY_TIMEOUT
# BACKEND_PORT API_VERSION; FRONTEND_PORT (3000); WORK_DIR (RUNNER_TEMP); SMOKE_WAIT_TRIES (30), SMOKE_WAIT_SLEEP (2).
# MATRIX_CMD (the matrix helper command; deploy.yml points it at a PyYAML venv) and, for tests only,
# VERIFY_SCRIPT and SMOKE_SCRIPT are overridable. DEPLOY_RENDER_ONLY=<file> writes the release render
# (the upgrade's values and flags) to the file and stops before any cluster call (step 1c).
# ALLOW_STATEFUL_REMOVAL (empty by default) names the objects this deploy may drop from the release (step 2): one
# exact object name, or several separated by commas. A name the deploy does not remove stops it, so remove the
# variable after that deploy. ALLOW_SERVICE_ACCOUNT_CHANGE (empty by default) names the new ServiceAccount this deploy
# may move workloads to (step 2): one exact name, which every changed workload must get; a name no workload changes to
# stops it, so remove this one after that deploy too.
# Test only: DEPLOY_ENV=kind deploys to the local kind cluster fst (tests/k8s/test_deploy_env.py), and
# only with DEPLOY_ENV_KIND_TEST=1 and a kubeconfig whose one context is kind-fst; it is refused
# otherwise, and no workflow sets it. It takes values.local.yaml, then each file of KIND_VALUES
# (a colon list), instead of values.<env>.yaml; the namespace is <SERVICE_NAME>-kind.
# Pull request previews (.github/workflows/preview.yml): DEPLOY_ENV=preview with PREVIEW_PR=<N> deploys
# the release <SERVICE_NAME>-pr-<N> into the one preview namespace <SERVICE_NAME>-preview, with
# values.preview.yaml and the release's one host, <release>.<PREVIEW_DOMAIN>
# (or under the never-resolving domain `invalid` when PREVIEW_DOMAIN is unset). With
# PREVIEW_DOMAIN the smoke test also runs through the public URL https://<release>.<PREVIEW_DOMAIN>,
# with the Cloudflare Access service token (CF_ACCESS_CLIENT_ID, CF_ACCESS_CLIENT_SECRET, both required
# then) as headers from a file, never on a command line; the URL goes to GITHUB_OUTPUT as `url` only with
# PREVIEW_URL_PUBLIC=true (preview.yml sets it when PREVIEW_DOMAIN is a variable: a secret domain stays out
# of the public deployments page).
# Dev, qa and prod: with EDGE_DOMAIN (a GitHub environment variable or secret; the zone of that environment's
# hostname) the one host is composed here, <SERVICE_NAME>.<EDGE_DOMAIN> for prod and
# <SERVICE_NAME>-<DEPLOY_ENV>.<EDGE_DOMAIN> for dev and qa, so the committed values keep their placeholder
# domain and no real domain is committed (the placeholder guard then has nothing to refuse). Unset, the
# committed hosts apply and the guard refuses a placeholder one.
# EDGE_API_HOST (a GitHub environment variable; empty by default) adds the optional backend-only `api` host
# under the same EDGE_DOMAIN: `true` composes <SERVICE_NAME>-api[-<DEPLOY_ENV>].<EDGE_DOMAIN> (no environment
# part for prod, as for the root host), or one lower-case DNS label gives <label>.<EDGE_DOMAIN>; it needs
# EDGE_DOMAIN and may not equal the root host (scripts/ci/edge-api-host-lib.sh). On a preview only `true` is
# accepted, and composes <SERVICE_NAME>-api-pr-<N>.<PREVIEW_DOMAIN>, one host per pull request.
# EDGE_MODE, TRUSTED_PROXY_CIDRS, TRUST_CF_CONNECTING_IP, SECRET_STORE_NAME, SECRET_STORE_KEY_TEMPLATE and
# SECRET_STORE_PROPERTY (all optional, empty by default, dev, qa and prod only) become one generated values file after values.<env>.yaml
# (scripts/ci/deploy-settings-lib.sh); empty, the committed values decide.
# PREVIEW_PR is refused with dev, qa and prod; the test-only kind seam takes it too (the same
# release and namespace names, the kind values instead of values.preview.yaml).
set -Eeuo pipefail
case "${1:-}" in
  -h | --help)
    sed -n '2,/^set -/p' "${BASH_SOURCE[0]}" | sed -e '/^set -/d' -e 's/^# \{0,1\}//'; exit 0
    ;;
esac

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# The shared library, for its cleanup registry (exit_hook_add): the temp files below are removed on an
# interrupt (INT, TERM, HUP) as well as on exit.
# shellcheck source=scripts/lib/common.sh
source "${REPO_ROOT}/scripts/lib/common.sh"
# shellcheck source=scripts/lib/yq.sh
source "${REPO_ROOT}/scripts/lib/yq.sh"
# shellcheck source=scripts/lib/stateful.sh
source "${REPO_ROOT}/scripts/lib/stateful.sh"
# shellcheck source=/dev/null
source "${REPO_ROOT}/scripts/lib/manifest.sh"
# The tools the deploy calls, named before the first call (exit 127). A render (DEPLOY_RENDER_ONLY) calls no cluster
# and no registry, so it needs neither kubectl nor curl. It runs before `fail` below is redefined.
if [[ -n "${DEPLOY_RENDER_ONLY:-}" ]]; then need_tool helm jq python3; else need_tool helm kubectl jq yq curl python3; fi
# shellcheck source=/dev/null
source "${REPO_ROOT}/scripts/ci/migration-job-lib.sh"
# shellcheck source=/dev/null
source "${REPO_ROOT}/scripts/ci/edge-api-host-lib.sh"
# shellcheck source=/dev/null
source "${REPO_ROOT}/scripts/ci/deploy-settings-lib.sh"
fail() {
  echo "::error::$*" >&2; exit 1
}
# A tool's message as one annotation line: whitespace runs collapse to a space, "::" is broken so no workflow
# command forms, 300 characters at most, cut between words: a part of a server's address would not match
# GitHub's mask of the whole.
cause() {
  local msg="$1"
  msg="${msg//$'\n'/ }"
  msg="${msg//$'\t'/ }"
  msg="${msg//::/: :}"
  while [[ "${msg}" == *"  "* ]]; do msg="${msg//  / }"; done
  if ((${#msg} > 300)); then
    msg="${msg:0:301}" # the last character says whether the one before it ends a word
    if [[ "${msg}" == *" "* ]]; then msg="${msg% *} …"; else msg="…"; fi
  fi
  printf '%s' "${msg:-no output}"
}
# The stateful guard's lines, as workflow annotations and plain notes (read by lib/stateful.sh).
# shellcheck disable=SC2034
STATEFUL_ANNOTATE=1

# HELM_TIMEOUT is the old name of DEPLOY_TIMEOUT; it is read for one minor release.
[[ -n "${DEPLOY_TIMEOUT:-}" || -z "${HELM_TIMEOUT:-}" ]] || {
  echo "⚠ HELM_TIMEOUT is deprecated and goes at the next minor release: use DEPLOY_TIMEOUT" >&2
  DEPLOY_TIMEOUT="${HELM_TIMEOUT}"
}
for v in SERVICE_NAME DEPLOY_ENV CHART_DIR DEPLOY_IMAGES DIGESTS IMAGE_TAG DEPLOY_TIMEOUT BACKEND_PORT API_VERSION; do
  [[ -n "${!v:-}" ]] || fail "${v} is required"
done
: "${SERVICE_NAME?set by the workflow}" "${DEPLOY_ENV?set by the workflow}" "${CHART_DIR?set by the workflow}" "${DEPLOY_IMAGES?set by the workflow}"
: "${DIGESTS?set by the workflow}" "${IMAGE_TAG?set by the workflow}" "${BACKEND_PORT?set by the workflow}" "${API_VERSION?set by the workflow}"
# Refused before anything reads the cluster.
stateful::allow_ok || exit 2
env_values=(-f "${CHART_DIR}/values.${DEPLOY_ENV}.yaml")
PREVIEW_PR="${PREVIEW_PR:-}"
case "${DEPLOY_ENV}" in
  dev | qa | prod) [[ -z "${PREVIEW_PR}" ]] || fail "PREVIEW_PR is for DEPLOY_ENV=preview only" ;;
  preview) [[ -n "${PREVIEW_PR}" ]] || fail "DEPLOY_ENV=preview needs PREVIEW_PR (the pull request number)" ;;
  kind)
    [[ "${DEPLOY_ENV_KIND_TEST:-}" == 1 ]] || fail "DEPLOY_ENV=kind is test-only: it needs DEPLOY_ENV_KIND_TEST=1"
    [[ -z "${HELM_KUBEAPISERVER:-}${HELM_KUBETOKEN:-}" && "${HELM_KUBECONTEXT:-kind-fst}" == kind-fst ]] ||
      fail "DEPLOY_ENV=kind refuses a HELM_KUBECONTEXT, HELM_KUBEAPISERVER or HELM_KUBETOKEN other than kind-fst's"
    [[ "$(kubectl config get-contexts -o name 2>/dev/null || true)" == kind-fst &&
      "$(kubectl config current-context 2>/dev/null || true)" == kind-fst ]] ||
      fail "DEPLOY_ENV=kind runs only with a kubeconfig whose one context is kind-fst"
    env_values=(-f "${CHART_DIR}/values.local.yaml")
    IFS=: read -ra kind_files <<<"${KIND_VALUES:-}"
    for f in "${kind_files[@]}"; do env_values+=(-f "${f}"); done
    ;;
  production) fail "DEPLOY_ENV: the environment production is now called prod: use prod (see wiki/upgrade-to-v5.md)" ;;
  *) fail "DEPLOY_ENV must be dev, qa, prod or preview" ;;
esac
WORK_DIR="${WORK_DIR:-${RUNNER_TEMP:-}}"
[[ -n "${WORK_DIR}" ]] || fail "WORK_DIR or RUNNER_TEMP is required"
MATRIX_CMD="${MATRIX_CMD:-python3 ${REPO_ROOT}/.github/scripts/container_matrix.py}"
VERIFY_SCRIPT="${VERIFY_SCRIPT:-${REPO_ROOT}/scripts/ci/deploy-verify.sh}"
SMOKE_SCRIPT="${SMOKE_SCRIPT:-${REPO_ROOT}/scripts/smoke-test.sh}"
RELEASE="${SERVICE_NAME}" NAMESPACE="${SERVICE_NAME}-${DEPLOY_ENV}" PUBLIC_URL=""
if [[ -n "${PREVIEW_PR}" ]]; then
  [[ "${PREVIEW_PR}" =~ ^[1-9][0-9]{0,9}$ ]] || fail "PREVIEW_PR must be a pull request number"
  RELEASE="${SERVICE_NAME}-pr-${PREVIEW_PR}" NAMESPACE="${SERVICE_NAME}-preview"
  domain="${PREVIEW_DOMAIN:-invalid}"
  [[ "${domain}" =~ ^([a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?\.)*[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$ ]] ||
    fail "PREVIEW_DOMAIN must be a lower-case DNS name"
  api_host="$(edge_api_host_lib::compose_host "${SERVICE_NAME}" "-pr-${PREVIEW_PR}" "${domain}" "${RELEASE}.${domain}" preview)" || exit 1
  jq -n --arg r "${RELEASE}" --arg d "${domain}" --arg a "${api_host}" \
    '{edge: {hosts: ({root: "\($r).\($d)"} + (if $a == "" then {} else {api: $a} end))}}' >"${WORK_DIR}/preview-hosts.json"
  env_values+=(-f "${WORK_DIR}/preview-hosts.json")
  if [[ -n "${PREVIEW_DOMAIN:-}" ]]; then
    [[ -n "${CF_ACCESS_CLIENT_ID:-}" && -n "${CF_ACCESS_CLIENT_SECRET:-}" ]] ||
      fail "PREVIEW_DOMAIN needs CF_ACCESS_CLIENT_ID and CF_ACCESS_CLIENT_SECRET (the Access service token)"
    PUBLIC_URL="https://${RELEASE}.${domain}"
  fi
fi
if [[ -z "${PREVIEW_PR}" && "${DEPLOY_ENV}" != kind ]]; then
  rm -f "${WORK_DIR}/deploy-settings.json"
  deploy_settings_lib::render_values "${WORK_DIR}/deploy-settings.json" || exit 1
  [[ ! -e "${WORK_DIR}/deploy-settings.json" ]] || env_values+=(-f "${WORK_DIR}/deploy-settings.json")
fi
if [[ -z "${PREVIEW_PR}" && -n "${EDGE_DOMAIN:-}" && "${DEPLOY_ENV}" != kind ]]; then
  [[ "${EDGE_DOMAIN}" =~ ^([a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?\.)*[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$ ]] ||
    fail "EDGE_DOMAIN must be a lower-case DNS name"
  suffix="-${DEPLOY_ENV}"
  [[ "${DEPLOY_ENV}" != prod ]] || suffix=""
  host="${SERVICE_NAME}${suffix}.${EDGE_DOMAIN}"
  api_host="$(edge_api_host_lib::compose_host "${SERVICE_NAME}" "${suffix}" "${EDGE_DOMAIN}" "${host}")" || exit 1
  jq -n --arg h "${host}" --arg a "${api_host}" \
    '{edge: {hosts: ({root: $h} + (if $a == "" then {} else {api: $a} end))}}' >"${WORK_DIR}/edge-hosts.json"
  env_values+=(-f "${WORK_DIR}/edge-hosts.json")
elif [[ -z "${PREVIEW_PR}" && -n "${EDGE_API_HOST:-}" && "${DEPLOY_ENV}" != kind ]]; then
  edge_api_host_lib::compose_host "${SERVICE_NAME}" "" "" "" >/dev/null || exit 1 # EDGE_API_HOST needs EDGE_DOMAIN
fi
VALUES="${WORK_DIR}/image-values.json"
# Helm keeps this many release revisions (Secrets in the namespace). 5 is enough to roll back past a
# few bad deploys, and it bounds the Secrets the namespace quota must allow (infra/k8s/bootstrap,
# quota.hard.secrets; a test checks the two together). deploy-ops.yml's rollback passes the same.
DEPLOY_HISTORY_MAX=5

# The digest variable of an image id: uppercase, non-alphanumerics to _ (as release.yml writes them).
digest_var() {
  local v="${1^^}"
  echo "${v//[^A-Z0-9_]/_}_IMAGE_DIGEST"
}

# 1. image values
# shellcheck disable=SC2086 # MATRIX_CMD is a command plus optional arguments
matrix="$(${MATRIX_CMD} --deploy-matrix --select "${DEPLOY_IMAGES}")"
jq -n --argjson m "${matrix}" --argjson d "${DIGESTS}" --arg tag "${IMAGE_TAG}" '
  {images: ($m.include | map({key: .id, value: {
    registry: (.repository | split("/")[0]),
    repository: (.repository | split("/")[1:] | join("/")),
    tag: $tag}}) | from_entries)}' >"${VALUES}"
# 1b. Which images this release runs: a render with the deploy's own values files, before anything
# changes. An optional image (the WAF, off unless waf.enabled) renders no Pod when its feature is off,
# so it needs no digest then (an older release's digest file may have none) and its Pods are not
# checked. This discovery render is not a deploy: it runs without guards.rejectPlaceholders, because
# the release digests are not set yet (values.prod.yaml holds placeholder digests until then).
# The upgrade takes the same values plus the guard, which refuses the chart's placeholder hosts,
# Gateway, digests and auth settings.
discovery_values=("${env_values[@]}" -f "${VALUES}")
release_values=("${discovery_values[@]}" --set guards.rejectPlaceholders=true)
manifest="$(helm template "${RELEASE}" "${CHART_DIR}" "${discovery_values[@]}" --namespace "${NAMESPACE}")" || fail "cannot render ${RELEASE} for ${DEPLOY_ENV}"
# A mode other than tunnel with CF-Connecting-IP still trusted: whatever sets it (a committed value or
# TRUST_CF_CONNECTING_IP), the render decides, so it is read from the render, not from the settings. Every
# spelling the backend reads as true counts (1, on, t, true, y, yes, any case), as validate-values.yaml does.
if [[ -z "${PREVIEW_PR}" && "${DEPLOY_ENV}" != kind && -n "${EDGE_MODE:-}" && "${EDGE_MODE}" != tunnel ]] &&
  grep -Eiq '^[[:space:]]*TRUST_CF_CONNECTING_IP:[[:space:]]*["'"'"']?(1|on|t|true|y|yes)["'"'"']?[[:space:]]*$' <<<"${manifest}"; then
  fail "EDGE_MODE is not tunnel but the render still has TRUST_CF_CONNECTING_IP true; set TRUST_CF_CONNECTING_IP to false"
fi
# An image is used when a rendered container runs its repository, by tag or by digest (a values file
# may already hold one, such as the placeholder), whatever the component label; its component is
# checked when a Pod carries the id as label.
used() {
  local repo images
  repo="$(jq -r --arg id "$1" '.images[$id] | "\(.registry)/\(.repository)"' "${VALUES}")"
  images="$(grep -E '^[[:space:]]*(- )?image:' <<<"${manifest}" || true)"
  grep -qF -e "image: ${repo}:" -e "image: ${repo}@" -e "image: \"${repo}:" -e "image: \"${repo}@" <<<"${images}"
}
# deploy-verify.sh finds the Pods by their app.kubernetes.io/name (the label above the release's
# app.kubernetes.io/instance): the release name, unless the values set nameOverride.
app_name="$(awk -v rel="${RELEASE}" '/^[[:space:]]*app\.kubernetes\.io\/name:/ { n = $2; next }
  /^[[:space:]]*app\.kubernetes\.io\/instance:/ && n != "" && $2 == rel { print n } { n = "" }' <<<"${manifest}" | tr -d '"' | sort -u)"
[[ -n "${app_name}" && "${app_name}" != *$'\n'* ]] || fail "cannot tell the app.kubernetes.io/name of ${RELEASE} from its render"
# The backend Service, by the name this render gives it (fullnameOverride may differ from the release). The
# port-forwarded checks send that name as Host, as the frontend does in-cluster: the backend refuses a Host that
# is not in the ALLOWED_HOSTS the chart renders.
fullname="$(manifest::fullname <<<"${manifest}")" || fail "cannot tell the backend Service of ${RELEASE} from its render"
BACKEND_SERVICE="${fullname}-backend"
renders() { grep -qE "^[[:space:]]*app\.kubernetes\.io/component: \"?${1}\"?[[:space:]]*$" <<<"${manifest}"; }
# frontend.kind astro: the chart marks the frontend Deployment, and the image to deploy is frontend-astro, not
# frontend. A list without it stops here, before any cluster call, so the release never runs a stale image.
frontend_id=frontend
grep -qE '^[[:space:]]*app\.kubernetes\.io/frontend-kind:[[:space:]]*"?astro"?[[:space:]]*$' <<<"${manifest}" && frontend_id=frontend-astro
if [[ "${frontend_id}" != frontend && " ${DEPLOY_IMAGES//,/ } " != *" ${frontend_id} "* ]]; then
  fail "this release runs frontend.kind astro, so DEPLOY_IMAGES must list ${frontend_id}; nothing deployed"
fi
# The other way round: frontend.kind nextjs with only frontend-astro listed would deploy the chart's placeholder
# image of frontend. A list that names neither frontend id keeps working as before.
if [[ "${frontend_id}" == frontend ]] && renders frontend && [[ " ${DEPLOY_IMAGES//,/ } " == *" frontend-astro "* && " ${DEPLOY_IMAGES//,/ } " != *" frontend "* ]]; then
  fail "this release runs frontend.kind nextjs, so DEPLOY_IMAGES must list frontend (it lists frontend-astro only); nothing deployed"
fi
components=() pulled=()
for id in ${DEPLOY_IMAGES//,/ }; do
  var="$(digest_var "${id}")"
  dg="$(jq -r --arg k "${var}" '.[$k] // ""' <<<"${DIGESTS}")"
  # The component label of an image: its id, except the static frontend, whose Pods are labelled frontend.
  comp="${id}"
  if [[ "${frontend_id}" == frontend-astro ]]; then
    [[ "${id}" != frontend ]] || {
      echo "frontend: not run by this release (frontend.kind astro runs frontend-astro); not deployed, not checked"; continue
    }
    [[ "${id}" != frontend-astro ]] || comp=frontend
  fi
  if [[ -z "${dg}" ]] && ! used "${id}" && ! renders "${comp}"; then
    echo "${id}: not rendered by this release (feature off) and no ${var}; deployed without it, not checked"
    continue
  fi
  [[ "${dg}" =~ ^sha256:[0-9a-f]{64}$ ]] || fail "${var} must be sha256:<64 hex>; refusing to deploy ${id} by tag"
  jq --arg id "${id}" --arg dg "${dg}" '.images[$id].digest = $dg' "${VALUES}" >"${VALUES}.tmp" && mv "${VALUES}.tmp" "${VALUES}"
  export "${var}=${dg}"
  [[ "${comp}" == "${id}" ]] || export "$(digest_var "${comp}")=${dg}" # deploy-verify reads the digest by component
  if used "${id}" || renders "${comp}"; then pulled+=("${id}"); fi
  if renders "${comp}"; then
    components+=("${comp}")
  else
    echo "${id}: not rendered by this release (feature off); its digest is set, its Pods are not checked"
  fi
  echo "- \`${id}\`: ${dg}" >>"${GITHUB_STEP_SUMMARY:-/dev/null}"
done

# 1c. DEPLOY_RENDER_ONLY=<file>: the release's render, with exactly the upgrade's values and flags, into
# the file, then stop before any cluster call (the live-drift check, scripts/ci/drift-render.sh).
if [[ -n "${DEPLOY_RENDER_ONLY:-}" ]]; then
  helm template "${RELEASE}" "${CHART_DIR}" "${release_values[@]}" --namespace "${NAMESPACE}" >"${DEPLOY_RENDER_ONLY}" ||
    fail "cannot render ${RELEASE} for ${DEPLOY_ENV}"
  echo "Rendered ${RELEASE} for ${DEPLOY_ENV} into ${DEPLOY_RENDER_ONLY}; nothing deployed"
  exit 0
fi

# 1d. Image-pull preflight, before any cluster call: each image the release runs, by its digest, must be
# pullable the way the cluster pulls it, so a missing or private image fails here in seconds, naming the
# image and the HTTP status, instead of after the migration Job's deadline. The template builds its images
# into GHCR, and a cluster pulls a public package there anonymously, so the check is GHCR's anonymous
# pull: a token from ghcr.io/token, then a HEAD of the manifest. An image on another registry (the kind
# test's loopback one) is not checked. With global.imagePullSecrets in the render, the cluster pulls with
# credentials this job does not hold (a private package, wiki/gke-cluster-setup.md), so a failed anonymous
# pull is a warning only.
pull_mode=fail
grep -qE '^[[:space:]]*imagePullSecrets:' <<<"${manifest}" && pull_mode=warn
for id in "${pulled[@]}"; do
  pull_ref="$(jq -r --arg id "${id}" '.images[$id] | "\(.registry // "") \(.repository // "") \(.digest // "")"' "${VALUES}")" || fail "cannot read the image values of ${id} from ${VALUES}"
  read -r reg repo dg <<<"${pull_ref}"
  [[ -n "${dg}" ]] || fail "the image values of ${id} in ${VALUES} lack a registry, a repository or a digest"
  if [[ "${reg}" != ghcr.io ]]; then
    echo "${reg}/${repo}: not on ghcr.io, its pull is not checked"; continue
  fi
  token="$(curl -sS --retry 2 --max-time 10 "https://ghcr.io/token?scope=repository:${repo}:pull" | jq -r '.token // empty' 2>/dev/null)" || token=""
  code="$(curl -sS -o /dev/null -w '%{http_code}' -I --retry 2 --max-time 10 -H "Authorization: Bearer ${token}" \
    -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.docker.distribution.manifest.v2+json' \
    "https://ghcr.io/v2/${repo}/manifests/${dg}")" || true
  if [[ "${code}" == 200 ]]; then
    echo "pullable: ${reg}/${repo}@${dg}"; continue
  fi
  msg="cannot pull ${reg}/${repo}@${dg} anonymously: HTTP ${code:-000}"
  [[ "${pull_mode}" == fail ]] || {
    echo "::warning::${msg} (the release pulls with imagePullSecrets, so it may still pull)"; continue
  }
  fail "${msg}; nothing deployed"
done

# 2. the revision to return to
# Only helm's "release: not found" is a first install; any other failure (an unreachable cluster, a
# denied request) stops here, before an install or upgrade runs on a wrong guess. Its stdout (the JSON)
# and stderr (warnings, errors) are kept apart, in the work dir, and removed after.
hist_out="$(mktemp "${WORK_DIR}/helm-history-out.XXXXXX")"
hist_err="$(mktemp "${WORK_DIR}/helm-history-err.XXXXXX")"
exit_hook_add rm -f -- "${hist_out}" "${hist_err}"
hist_rc=0
helm history "${RELEASE}" -n "${NAMESPACE}" -o json >"${hist_out}" 2>"${hist_err}" || hist_rc=$?
history="$(<"${hist_out}")"
hist_msg="$(<"${hist_err}")"
rm -f "${hist_out}" "${hist_err}"
release_exists=1 owns=0
if ((hist_rc != 0)); then
  [[ "${hist_msg}" == *"release: not found"* ]] ||
    fail "helm history ${RELEASE} -n ${NAMESPACE} failed (exit ${hist_rc}): $(cause "${hist_msg}"); nothing deployed"
  history='[]' release_exists=""
fi
recorded="$(jq -r '[.[] | select(.status == "deployed")] | last | .revision // empty' <<<"${history}")"
echo "last deployed revision before this deploy: ${recorded:-none (first install)}"

# 2a. The stateful guard, before anything changes the cluster: what the release holds now (the last deployed
# revision; without one, the latest) against what this upgrade would apply. Only a release that does not exist has
# nothing to lose; a manifest that cannot be read or rendered stops the deploy. Both manifests can hold Secrets:
# they stay in a private folder, removed here and on an interrupt.
guard_dir="$(umask 077 && mktemp -d "${WORK_DIR}/stateful-guard.XXXXXX")" || fail "cannot create a private folder in ${WORK_DIR}"
exit_hook_add rm -rf -- "${guard_dir}"
: >"${guard_dir}/old.yaml"
: >"${guard_dir}/new.yaml"
if [[ -n "${release_exists}" ]]; then
  yq::require_pinned "${REPO_ROOT}" || fail "the stateful guard needs the pinned yq; nothing deployed"
  get_args=(get manifest "${RELEASE}" -n "${NAMESPACE}")
  [[ -z "${recorded}" ]] || get_args+=(--revision "${recorded}")
  rc=0
  helm "${get_args[@]}" >"${guard_dir}/old.yaml" 2>"${guard_dir}/err" || rc=$?
  ((rc == 0)) || fail "helm get manifest ${RELEASE} -n ${NAMESPACE} failed (exit ${rc}): $(cause "$(<"${guard_dir}/err")"); nothing deployed"
  render_args=("${release_values[@]}" --namespace "${NAMESPACE}" --is-upgrade)
  helm template "${RELEASE}" "${CHART_DIR}" "${render_args[@]}" \
    >"${guard_dir}/new.yaml" 2>"${guard_dir}/err" || rc=$?
  # helm's message is not shown: a template or schema error can quote a value, a Secret's included.
  ((rc == 0)) || fail "cannot render ${RELEASE} for ${DEPLOY_ENV} (exit ${rc}); run this script by hand with the same environment and DEPLOY_RENDER_ONLY=<file> to see why; nothing deployed"
  # A release from a chart older than the admin bootstrap: the upgrade would delete its Namespaces or RBAC.
  why="$(manifest::require_bootstrap "${guard_dir}/old.yaml" "${guard_dir}/new.yaml" "${NAMESPACE}" "${RELEASE}")" || owns=$?
  ((owns != 1)) || fail "${why}"
fi
stateful::check "${guard_dir}/old.yaml" "${guard_dir}/new.yaml" "${NAMESPACE}" "${RELEASE}" || exit 1
((owns == 0)) || fail "${why}" # cannot tell: after the guard, which names its own causes (a List)
rm -rf -- "${guard_dir}"

# 2b. A failed FIRST install is uninstalled and the retry is revision 1 again, with the same Job name;
# Helm would adopt the kept, Failed Job and fail at once. Remove this release's Failed migration Jobs.
if [[ -z "${recorded}" ]]; then
  migration_job_lib::purge_failed "${NAMESPACE}" "${RELEASE}" || echo "warning: could not clear old migration Jobs" >&2
fi

# 3. deploy. The migration Job carries helm.sh/resource-policy keep, so Helm's own rollback leaves
# a failed Job (and its Pods) in place: print its status and logs before failing.
helm_rc=0
helm upgrade --install "${RELEASE}" "${CHART_DIR}" "${release_values[@]}" \
  --namespace "${NAMESPACE}" \
  --rollback-on-failure --server-side=true --force-conflicts --wait --wait-for-jobs --timeout "${DEPLOY_TIMEOUT}" \
  --history-max "${DEPLOY_HISTORY_MAX}" || helm_rc=$?
if ((helm_rc != 0)); then
  echo "::group::migration Job of ${RELEASE} in ${DEPLOY_ENV} (the deploy failed)"
  migration_job_lib::report_newest "${NAMESPACE}" "${RELEASE}" || true
  echo "::endgroup::"
  exit "${helm_rc}"
fi
helm history "${RELEASE}" -n "${NAMESPACE}" --max 5
# A preview's public URL, for the deployment record (preview.yml's environment url).
[[ -z "${PUBLIC_URL}" || "${PREVIEW_URL_PUBLIC:-}" != true ]] || echo "url=${PUBLIC_URL}" >>"${GITHUB_OUTPUT:-/dev/null}"

# 4. verify and smoke
# The checks run in a subshell with errexit on (step 5). Called as `if ! checks`, bash turns errexit off for
# the whole function, so a failing command inside it (the header file's write, say) did not stop it, and a
# smoke could pass that never had its token. Any failure in the subshell, expected or not, is a failed check.
# The subshell runs in the background and this script waits for it, so an interrupt (INT, TERM, HUP) is
# handled at once rather than after the checks: the cleanup registry stops the subshell and removes the
# header file. The workflows start this script with `exec`, so a cancelled job's signal reaches it.
checks() {
  RELEASE="${RELEASE}" NAMESPACE="${NAMESPACE}" COMPONENTS="${components[*]}" bash "${VERIFY_SCRIPT}" --name "${app_name}" || return 1
  local rc=0 misses=0
  kubectl -n "${NAMESPACE}" port-forward "svc/${BACKEND_SERVICE}" "${BACKEND_PORT}:${BACKEND_PORT}" >"${WORK_DIR}/pf.log" 2>&1 &
  # shellcheck disable=SC2128  # $! is a PID; shellcheck takes it for an array once it follows common.sh
  checks_pf=$!
  # standard S51: the checks' subshell does not run this script's cleanup registry, so it stops its own
  # port-forward; the trap is removed again below, once the port-forward is stopped.
  trap 'kill "$checks_pf" 2>/dev/null || true' EXIT
  for _ in $(seq 1 "${SMOKE_WAIT_TRIES:-30}"); do
    curl -fsS --noproxy '*' --max-time 3 "http://127.0.0.1:${BACKEND_PORT}/api/${API_VERSION}/health" >/dev/null 2>&1 && break
    sleep "${SMOKE_WAIT_SLEEP:-2}"
    misses=$((misses + 1))
  done
  ((misses < ${SMOKE_WAIT_TRIES:-30})) || echo "::warning::the backend did not answer on 127.0.0.1:${BACKEND_PORT} after ${misses} tries; the smoke test starts anyway" >&2
  bash "${SMOKE_SCRIPT}" --base-url "http://127.0.0.1:${BACKEND_PORT}" --host "${BACKEND_SERVICE}" --path "/api/${API_VERSION}" \
    --format junit --out "${WORK_DIR}/smoke-${DEPLOY_ENV}.xml" || rc=1
  kill "${checks_pf}" 2>/dev/null || true
  trap - EXIT
  ((rc == 0)) || return 1
  [[ -z "${PUBLIC_URL}" ]] || public_smoke
}

# A preview with PREVIEW_DOMAIN: the smoke test again, through Cloudflare (the tunnel, Access and the
# Gateway) to the release's own hostname. The Access service token goes in a header file that only
# this user can read (ACCESS_HDR, created and registered for removal in step 5, before the checks start);
# it is never on a command line or in the output.
public_smoke() {
  local rc=1 misses=0
  # The file exists (step 5 made it); once the cleanup has removed it, it is not made again.
  [[ -f "${ACCESS_HDR}" ]] || return 1
  (umask 077 && printf 'CF-Access-Client-Id: %s\nCF-Access-Client-Secret: %s\n' "${CF_ACCESS_CLIENT_ID}" "${CF_ACCESS_CLIENT_SECRET}" >"${ACCESS_HDR}")
  for _ in $(seq 1 "${SMOKE_WAIT_TRIES:-30}"); do
    curl -fsS --max-time 5 -H "@${ACCESS_HDR}" "${PUBLIC_URL}/api/${API_VERSION}/health" >/dev/null 2>&1 && break
    sleep "${SMOKE_WAIT_SLEEP:-2}"
    misses=$((misses + 1))
  done
  ((misses < ${SMOKE_WAIT_TRIES:-30})) || echo "::warning::${PUBLIC_URL} did not answer after ${misses} tries; the smoke test starts anyway" >&2
  bash "${SMOKE_SCRIPT}" --base-url "${PUBLIC_URL}" --header-file "${ACCESS_HDR}" --path "/api/${API_VERSION}" \
    --format junit --out "${WORK_DIR}/smoke-${DEPLOY_ENV}-public.xml" && rc=0
  return "${rc}"
}

# 5. run the checks; roll back to the revision recorded in step 2, only when a check failed
# The Access header file is created here, in this shell, so the cleanup registry removes it on an
# interrupt as well as on exit; one that cannot be created is a failed check.
ACCESS_HDR=""
checks_rc=0
if [[ -n "${PUBLIC_URL}" ]]; then
  if ACCESS_HDR="$(umask 077 && mktemp "${WORK_DIR}/access-headers.XXXXXX")"; then
    exit_hook_add rm -f -- "${ACCESS_HDR}"
  else
    echo "::error::cannot create the private header file for the public smoke in ${WORK_DIR}" >&2
    ACCESS_HDR=""
    checks_rc=1
  fi
fi
if ((checks_rc == 0)); then
  # The hook is registered before the subshell starts, so no signal falls between the two.
  checks_pid=""
  # shellcheck disable=SC2034  # read by the cleanup hook below, which the registry evaluates at exit
  checks_running=1
  # shellcheck disable=SC2016  # expanded when the hook runs; once the checks are over it kills nothing
  exit_hook_add '[[ -z "${checks_running:-}" || -z "${checks_pid:-}" ]] || kill -- "$checks_pid" 2>/dev/null'
  (
    set -e
    checks
  ) &
  # shellcheck disable=SC2128  # $! is a PID; shellcheck takes it for an array once it follows common.sh
  checks_pid=$!
  wait "${checks_pid}" || checks_rc=$?
  # shellcheck disable=SC2034  # read by the cleanup hook
  checks_running=""
fi
[[ -z "${ACCESS_HDR}" ]] || rm -f -- "${ACCESS_HDR}"
if ((checks_rc != 0)); then
  if [[ -z "${recorded}" ]]; then
    fail "verify or smoke failed in ${DEPLOY_ENV}, and there is no earlier deployed revision to roll back to"
  fi
  echo "::warning::verify or smoke failed in ${DEPLOY_ENV}; rolling ${RELEASE} back to revision ${recorded}" >&2
  rollback_rc=0
  helm rollback "${RELEASE}" "${recorded}" -n "${NAMESPACE}" --server-side=true --force-conflicts --wait --timeout "${DEPLOY_TIMEOUT}" \
    --history-max "${DEPLOY_HISTORY_MAX}" || rollback_rc=$?
  if ((rollback_rc != 0)); then
    echo "- Verify or smoke failed in ${DEPLOY_ENV} AND the rollback of ${RELEASE} to revision ${recorded} failed too (helm exit ${rollback_rc}): the release is in between" >>"${GITHUB_STEP_SUMMARY:-/dev/null}"
    echo "::error::verify or smoke failed in ${DEPLOY_ENV} AND the rollback of ${RELEASE} to revision ${recorded} failed too (helm exit ${rollback_rc}). The release is in between: the new revision may still be running, so check it with helm history and kubectl, and see wiki/operations-runbook.md#rolling-back-a-deployment" >&2
    # What runs now: the last revisions and the Pods (no -o wide: no node names or addresses in the log). Neither call
    # changes the exit status or waits for long.
    echo "helm history ${RELEASE} (last 5):" >&2
    timeout 30 helm history "${RELEASE}" -n "${NAMESPACE}" --max 5 >&2 || echo "(helm history failed)" >&2
    echo "Pods in ${NAMESPACE}:" >&2
    timeout 30 kubectl -n "${NAMESPACE}" get pods --request-timeout=20s >&2 || echo "(kubectl get pods failed)" >&2
    exit "${rollback_rc}"
  fi
  echo "- Rolled ${RELEASE} back to revision ${recorded} in ${DEPLOY_ENV} after a failed verify or smoke" >>"${GITHUB_STEP_SUMMARY:-/dev/null}"
  fail "verify or smoke failed; rolled ${RELEASE} back to revision ${recorded} in ${DEPLOY_ENV}"
fi
echo "Deployed, verified and smoke tested: ${RELEASE} in ${DEPLOY_ENV}"
