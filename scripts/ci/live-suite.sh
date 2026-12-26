#!/usr/bin/env bash
# live-suite.sh — start the stack, run the live suites against it and stop it: what `make ci-live-nextjs` and
# `make ci-live-astro` run.
#
# Usage: scripts/ci/live-suite.sh nextjs|astro
#        scripts/ci/live-suite.sh -h | --help
#
#   nextjs  builds the frontend, starts backend and frontend (infra/runtime/entrypoint.sh), checks hydration, then
#           runs the backend live suite and the Playwright suite
#   astro   builds the static frontend's image, starts the backend, that image and an edge router
#           (tests/utils/edge_router.py), then runs the backend live suite and the browser CSP suite
#
# The second suite runs when the first failed. The stack is stopped after every outcome; on a failure the logs
# (stack.log, router.log, the container's) are shown. Needs the backend's .venv, the frontend's dependencies and its
# Playwright Chromium; astro needs Docker too.
# Environment: BACKEND_PORT (8000), FRONTEND_PORT (3000, the public port), FRONTEND_UPSTREAM_PORT (3001, astro),
# METRICS_PORT (9102), API_VERSION (v1).
#
# Exit codes: 0 both suites passed and the stack stopped; 1 a build, the start or a suite failed, or a port stayed
# taken; 2 wrong arguments; 127 a missing tool.
set -Eeuo pipefail
set -o errtrace

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=/dev/null
source "${root}/scripts/lib/common.sh"
trap 'lib_err_trap "live-suite" "${LINENO}" "${BASH_COMMAND}" "$?"' ERR

usage() { sed -n '2,/^[^#]/{/^#/s/^# \{0,1\}//p}' "${BASH_SOURCE[0]}"; }
case "${1:-}" in
  -h | --help)
    usage; exit 0
    ;;
  nextjs | astro) ;;
  *)
    usage >&2; exit 2
    ;;
esac
[[ $# -eq 1 ]] || {
  usage >&2; exit 2
}
kind="$1"
cd "${root}"
export PATH="${root}/.venv/bin:${PATH}"
need_tool python make pnpm setsid
[[ "${kind}" != astro ]] || need_tool docker

backend="${BACKEND_PORT:-8000}"
public="${FRONTEND_PORT:-3000}"
upstream="${FRONTEND_UPSTREAM_PORT:-3001}"
metrics="${METRICS_PORT:-9102}"
export BACKEND_URL="http://127.0.0.1:${backend}" FRONTEND_KIND="${kind}"
health="${BACKEND_URL}/api/${API_VERSION:-v1}/health"
image="frontend-astro:live"
container="frontend-astro-live"
router_pid=""
stopped=false

# pnpm with its state inside the repository, as in the Makefile's PNPM.
pnpm() { XDG_STATE_HOME="${root}/.tools/pnpm/state" command pnpm "$@"; }
wait_for() { python tests/utils/wait_for_service.py "$1" 60 0.5 "$2" || die "$2 did not start"; }

show_logs() {
  local log
  for log in stack.log router.log; do
    [[ ! -f "${log}" ]] || {
      echo "== ${log}"
      tail -n 200 "${log}"
    }
  done
  [[ "${kind}" != astro ]] || docker logs --tail 100 "${container}" || true
}

# The router and the container first, then the entrypoint; stop-stack.sh fails when a port is still taken.
stop_stack() {
  local ports=("${backend}" "${public}")
  [[ -z "${router_pid}" ]] || kill "${router_pid}" 2>/dev/null || true
  if [[ "${kind}" == astro ]]; then
    docker rm --force "${container}" >/dev/null || true
    ports+=("${upstream}")
  fi
  scripts/ci/stop-stack.sh stack.pid "${ports[@]}" "${metrics}" || return 1
  rm -f stack.pid
}

# Runs when the script ends before its own stop: a stack that did not start, or a signal.
# shellcheck disable=SC2329 # run by the exit hook
finish() {
  [[ "${stopped}" == false ]] || return 0
  show_logs
  stop_stack
}

# Its own process group (its PID), so stop-stack.sh can signal every server the entrypoint started.
start_entrypoint() {
  setsid ./infra/runtime/entrypoint.sh --mode "$1" --no-wait >stack.log 2>&1 &
  echo $! >stack.pid
}

if [[ "${kind}" == nextjs ]]; then
  # The deployment id is read by the build and by the header test that checks it.
  export FRONTEND_ROOT=./frontend-nextjs NEXT_DEPLOYMENT_ID=live-test
  (cd frontend-nextjs && pnpm run build) || die "the frontend build failed"
else
  docker build --file Dockerfile.frontend-astro --tag "${image}" . || die "the image build failed"
fi

rm -f stack.pid stack.log router.log
exit_hook_add finish
if [[ "${kind}" == nextjs ]]; then
  start_entrypoint all
  wait_for "${health}" Backend
  wait_for "http://127.0.0.1:${public}/" Frontend
  # Fail fast when the client bundles are not served, before the browser run.
  python tests/utils/check_hydration.py "http://127.0.0.1:${public}" 30 1 Frontend || die "the frontend does not hydrate"
else
  start_entrypoint backend
  wait_for "${health}" Backend
  # Read-only and without capabilities, as in the cluster.
  docker run --detach --name "${container}" --read-only --tmpfs /tmp --cap-drop ALL --network host \
    --env PORT="${upstream}" "${image}" || die "the static server's container did not start"
  wait_for "http://127.0.0.1:${upstream}/healthz" "Static server"
  setsid python -m tests.utils.edge_router "${public}" "/api=127.0.0.1:${backend}" "/=127.0.0.1:${upstream}" \
    >router.log 2>&1 &
  router_pid=$!
  wait_for "http://127.0.0.1:${public}/healthz" "Edge router"
fi

failed=()
# The public port serves the pages and forwards /api, so test_full_stack.py targets it.
PUBLIC_PORT="${public}" make live-test || failed+=("backend live suite")
if [[ "${kind}" == nextjs ]]; then
  (cd frontend-nextjs && pnpm run test:e2e) || failed+=("frontend live suite")
else
  # The CSP spec reads the policy from the live responses, so a header the server fails to send fails it.
  (cd frontend-astro && E2E_TARGET_URL="http://127.0.0.1:${public}" pnpm run test:e2e e2e/csp.spec.ts) ||
    failed+=("browser CSP suite")
fi
((${#failed[@]} == 0)) || show_logs
stop_stack || failed+=("stopping the stack")
stopped=true
if ((${#failed[@]})); then
  joined="$(printf '%s, ' "${failed[@]}")"
  fail "failed: ${joined%, }"
  exit 1
fi
ok "the live suites passed (${kind})"
