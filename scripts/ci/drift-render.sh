#!/usr/bin/env bash
# drift-render.sh — render what an environment's latest deployment applied, for the live-drift check.
#
# The deployed commit's own deploy path, with that deploy's inputs, so the render is the upgrade's:
#   - its scripts/ci/deploy-env.sh with DEPLOY_RENDER_ONLY (the upgrade's values files and flags);
#   - its deploy.yml's job constants (CHART_DIR, DEPLOY_IMAGES, the ports and API_VERSION);
#   - the deployment's ref and commit as the GitHub ref the release ran on, so its image matrix and
#     image tag (.github/scripts/container_matrix.py) come out as the release computed them;
#   - the digests the release deployed (scripts/drift_collect.py) and the release name SERVICE_NAME.
# Nothing here reads the cluster; run it before the cluster login.
#
# Env: DRIFT_ENV (dev|qa|prod) DEPLOYED_DIR (a checkout of the deployed commit) DEPLOYED_REF
# (main or the v* tag) DEPLOYED_SHA DIGESTS (JSON of <ID>_IMAGE_DIGEST) SERVICE_NAME PYTHON (with
# PyYAML) DRIFT_RENDER_FILE (the render file; OUT, its old name, works until the next minor release);
# WORK_DIR (RUNNER_TEMP). EDGE_DOMAIN and EDGE_API_HOST (hosts,
# scripts/ci/edge-api-host-lib.sh) and EDGE_MODE, TRUSTED_PROXY_CIDRS, TRUST_CF_CONNECTING_IP, SECRET_STORE_NAME,
# SECRET_STORE_KEY_TEMPLATE and SECRET_STORE_PROPERTY (scripts/ci/deploy-settings-lib.sh), all optional, go through to the deployed commit's deploy-env.sh.
# A deployed commit whose deploy-env.sh predates DEPLOY_RENDER_ONLY is not rendered: the script says so
# and writes `rendered=false` to GITHUB_OUTPUT (`rendered=true` otherwise, once, and only when the render
# file exists and holds a `kind:` line; after a failure `rendered=` is not written at all).
# A deploy.yml constant the deployed deploy-env.sh mentions but deploy.yml lacks fails the render; one
# the deploy-env.sh does not mention (an older commit) goes through empty. A deploy-env.sh that does not
# mention DEPLOY_TIMEOUT (the last release) also gets its old name, HELM_TIMEOUT, with the same value.
# Usage: drift-render.sh [-h|--help]   (no other argument; everything is set through the environment)
# Exit codes: 0 rendered or not comparable; 1 the render failed; 2 a missing or wrong input or argument;
#   127 a missing tool (PYTHON, git).
set -Eeuo pipefail
set -o errtrace

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=/dev/null
source "${REPO_ROOT}/scripts/lib/common.sh"
trap 'lib_err_trap "drift-render" "${LINENO}" "${BASH_COMMAND}" "$?"' ERR

# The library's fail only reports: every use below is followed by its own exit.
usage() { sed -n '2,/^[^#]/{/^#/s/^# \{0,1\}//p}' "${BASH_SOURCE[0]}"; }
case "${1:-}" in -h | --help)
  usage; exit 0
  ;;
esac
if [[ $# -gt 0 ]]; then
  fail "unexpected argument '$1'; this script takes none (try --help)"
  exit 2
fi
# OUT is the old name of DRIFT_RENDER_FILE; it is read for one minor release.
[[ -n "${DRIFT_RENDER_FILE:-}" || -z "${OUT:-}" ]] || {
  echo "⚠ OUT is deprecated and goes at the next minor release: use DRIFT_RENDER_FILE" >&2
  DRIFT_RENDER_FILE="${OUT}"
}
for v in DRIFT_ENV DEPLOYED_DIR DEPLOYED_REF DEPLOYED_SHA DIGESTS SERVICE_NAME PYTHON DRIFT_RENDER_FILE; do
  [[ -n "${!v:-}" ]] || {
    fail "${v} is required"; exit 2
  }
done
: "${DRIFT_ENV?set by the workflow}" "${DEPLOYED_DIR?set by the workflow}" "${DEPLOYED_REF?set by the workflow}" "${DEPLOYED_SHA?set by the workflow}" "${PYTHON?set by the workflow}"
[[ "${DRIFT_ENV}" != production ]] || {
  fail "DRIFT_ENV: the environment production is now called prod: use prod (see wiki/upgrade-to-v5.md)"; exit 2
}
[[ "${DRIFT_ENV}" =~ ^(dev|qa|prod)$ ]] || {
  fail "DRIFT_ENV must be dev, qa or prod"; exit 2
}
[[ "${DEPLOYED_SHA}" =~ ^[0-9a-f]{40}$ ]] || {
  fail "DEPLOYED_SHA must be a full commit id"; exit 2
}
case "${DEPLOYED_REF}" in
  main) ref_type=branch ;;
  v[0-9]*) ref_type=tag ;;
  *)
    fail "DEPLOYED_REF must be main or a v* tag"; exit 2
    ;;
esac
WORK_DIR="${WORK_DIR:-${RUNNER_TEMP:-}}"
[[ -n "${WORK_DIR}" ]] || {
  fail "WORK_DIR or RUNNER_TEMP is required"; exit 2
}
need_tool "${PYTHON}" git
deployed="$(cd "${DEPLOYED_DIR}" && pwd)"
[[ "$(git -C "${deployed}" rev-parse HEAD)" == "${DEPLOYED_SHA}" ]] || {
  fail "DEPLOYED_DIR is not a checkout of ${DEPLOYED_SHA}"; exit 1
}

# mentions NAME: 0 if the deployed commit's deploy-env.sh holds NAME, 1 if not. grep's exit 2 (a file that
# is missing or cannot be read) is a failure, not "an older commit". With a second argument, comment
# lines and what follows a # do not count: `mentions DEPLOY_TIMEOUT code` asks whether the code reads it.
deploy_env="${deployed}/scripts/ci/deploy-env.sh"
mentions() {
  local rc=0
  if [[ -n "${2:-}" ]]; then grep -Eq -- "^[^#]*$1" "${deploy_env}" || rc=$?; else grep -q -- "$1" "${deploy_env}" || rc=$?; fi
  case "${rc}" in
    0) return 0 ;;
    1) return 1 ;;
    *)
      fail "cannot read the deployed commit's scripts/ci/deploy-env.sh"; exit 1
      ;;
  esac
}

if ! mentions DEPLOY_RENDER_ONLY; then
  msg="${DRIFT_ENV}: not compared: the deployed commit's deploy script predates the drift render; the next deploy makes it comparable"
  echo "::notice::${msg}"
  echo "- ${msg}" >>"${GITHUB_STEP_SUMMARY:-/dev/null}"
  echo "rendered=false" >>"${GITHUB_OUTPUT:-/dev/null}"
  exit 0
fi

# The deploy job's constants, from the deployed commit's deploy.yml, each read on a line of its own so a
# failure is seen. Exit 3 of the reader: the name is not in the file's env.
declare -A consts=()
for name in CHART_DIR DEPLOY_IMAGES BACKEND_PORT FRONTEND_PORT API_VERSION; do
  rc=0
  value="$("${PYTHON}" -c '
import sys, yaml
env = yaml.safe_load(open(sys.argv[1]))
env = env.get("env") if isinstance(env, dict) else None
if not isinstance(env, dict):
    sys.exit(4)
if sys.argv[2] not in env:
    sys.exit(3)
print(env[sys.argv[2]])' "${deployed}/.github/workflows/deploy.yml" "${name}")" || rc=$?
  case "${rc}" in
    0) ;;
    3)
      if mentions "${name}"; then
        fail "deploy.yml of the deployed commit has no env.${name}, which its deploy-env.sh uses"; exit 1
      fi
      value=""
      ;;
    *)
      fail "cannot read env.${name} from the deployed commit's .github/workflows/deploy.yml"; exit 1
      ;;
  esac
  consts[${name}]="${value}"
done
# The last release's deploy-env.sh asks for HELM_TIMEOUT; a current one reads it as the old name of DEPLOY_TIMEOUT.
old_timeout=""
mentions DEPLOY_TIMEOUT code || old_timeout=5m
# The ref the release ran on: the matrix helper reads it for the repositories and the image tag.
export GITHUB_REF_NAME="${DEPLOYED_REF}" GITHUB_REF_TYPE="${ref_type}" GITHUB_SHA="${DEPLOYED_SHA}"
plan="$(mktemp "${WORK_DIR}/drift-plan-${DRIFT_ENV}.XXXXXX")"
exit_hook_add rm -f -- "${plan}"
# TERM and HUP: the library traps them, and bash runs a trap only after the foreground child (deploy-env.sh)
# ends. The default action ends this script at once, still runs the exit hook, and the caller sees 143 or 129.
trap - TERM HUP
(cd "${deployed}" && GITHUB_OUTPUT="${plan}" "${PYTHON}" .github/scripts/container_matrix.py --matrix >/dev/null)
image_tag="$(sed -n 's/^image_tag=//p' "${plan}")"
[[ -n "${image_tag}" ]] || {
  fail "cannot compute the image tag of ${DEPLOYED_REF}"; exit 1
}

run="${WORK_DIR}/drift-${DRIFT_ENV}"
mkdir -p "${run}"
# An older render must never be taken for this one.
rm -f -- "${DRIFT_RENDER_FILE}"
(
  cd "${deployed}"
  [[ -z "${old_timeout}" ]] || export HELM_TIMEOUT="${old_timeout}"
  DEPLOY_ENV="${DRIFT_ENV}" CHART_DIR="${consts[CHART_DIR]}" DEPLOY_IMAGES="${consts[DEPLOY_IMAGES]}" \
    BACKEND_PORT="${consts[BACKEND_PORT]}" FRONTEND_PORT="${consts[FRONTEND_PORT]}" \
    API_VERSION="${consts[API_VERSION]}" IMAGE_TAG="${image_tag}" DEPLOY_TIMEOUT=5m WORK_DIR="${run}" \
    MATRIX_CMD="${PYTHON} ${deployed}/.github/scripts/container_matrix.py" DEPLOY_RENDER_ONLY="${DRIFT_RENDER_FILE}" \
    bash scripts/ci/deploy-env.sh
)
if ! grep -q '^kind:' -- "${DRIFT_RENDER_FILE}" 2>/dev/null; then
  rm -f -- "${DRIFT_RENDER_FILE}"
  fail "the render file ${DRIFT_RENDER_FILE} is missing or holds no object (no line starting with kind:)"
  exit 1
fi
echo "rendered=true" >>"${GITHUB_OUTPUT:-/dev/null}"
