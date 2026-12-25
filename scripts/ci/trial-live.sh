#!/usr/bin/env bash
# trial-live.sh — start the stack, run the live suites against it and stop it (for the shared CI's trial).
#
# Usage: scripts/ci/trial-live.sh nextjs|astro
#        scripts/ci/trial-live.sh -h|--help
#
# Exit codes: 0 the suites passed, 1 a suite or the stack failed.
set -Eeuo pipefail

case "${1:-}" in -h | --help)
  sed -n '2,/^set /{/^#/p;}' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
  exit 0
  ;;
esac
kind="${1:?nextjs or astro}"
export PATH="${PWD}/.venv/bin:${PATH}"
export BACKEND_URL="http://127.0.0.1:8000"
wait_for=(python tests/utils/wait_for_service.py)

finish() {
  local rc=$?
  trap - EXIT
  if ((rc != 0)); then tail -n 200 stack.log router.log || true; fi
  if [[ -f router.pid ]]; then kill "$(cat router.pid)" || true; fi
  if [[ "${kind}" == astro ]]; then docker rm --force frontend-astro-live >/dev/null || true; fi
  scripts/ci/stop-stack.sh stack.pid 8000 3000 3001 9102 || rc=1
  exit "${rc}"
}

if [[ "${kind}" == nextjs ]]; then
  export FRONTEND_ROOT=./frontend-nextjs NEXT_DEPLOYMENT_ID=live-test
  (cd frontend-nextjs && pnpm run build)
  trap finish EXIT
  setsid ./infra/runtime/entrypoint.sh --mode all --no-wait >stack.log 2>&1 &
  echo $! >stack.pid
  "${wait_for[@]}" "${BACKEND_URL}/api/v1/health" 60 0.5 Backend
  "${wait_for[@]}" http://127.0.0.1:3000/ 60 0.5 Frontend
  python tests/utils/check_hydration.py http://127.0.0.1:3000 30 1 Frontend
  PUBLIC_PORT=3000 make live-test
  (cd frontend-nextjs && pnpm run test:e2e)
else
  docker build --file Dockerfile.frontend-astro --tag frontend-astro:live .
  trap finish EXIT
  setsid ./infra/runtime/entrypoint.sh --mode backend --no-wait >stack.log 2>&1 &
  echo $! >stack.pid
  "${wait_for[@]}" "${BACKEND_URL}/api/v1/health" 60 0.5 Backend
  docker run --detach --name frontend-astro-live --read-only --tmpfs /tmp --cap-drop ALL --network host \
    --env PORT=3001 frontend-astro:live
  "${wait_for[@]}" http://127.0.0.1:3001/healthz 60 0.5 "Static server"
  setsid python -m tests.utils.edge_router 3000 /api=127.0.0.1:8000 /=127.0.0.1:3001 >router.log 2>&1 &
  echo $! >router.pid
  "${wait_for[@]}" http://127.0.0.1:3000/healthz 60 0.5 "Edge router"
  PUBLIC_PORT=3000 make live-test
  (cd frontend-astro && E2E_TARGET_URL=http://127.0.0.1:3000 pnpm run test:e2e e2e/csp.spec.ts)
fi
