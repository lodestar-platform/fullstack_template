#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# live-suite.bats — scripts/ci/live-suite.sh in a throwaway tree with stand-ins for every tool it starts: what it
# runs for each frontend, that the stack is stopped after every outcome, and its exit codes.
# -----------------------------------------------------------------------------

# shellcheck disable=SC2016 # stub bodies are single-quoted on purpose
bats_require_minimum_version 1.5.0

load lib/stubs

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  stubs_init
  TREE="${BATS_TEST_TMPDIR}/tree"
  mkdir -p "${TREE}/scripts/ci" "${TREE}/scripts/lib" "${TREE}/infra/runtime" \
    "${TREE}/frontend-nextjs" "${TREE}/frontend-astro"
  cp "${REPO_ROOT}/scripts/ci/live-suite.sh" "${TREE}/scripts/ci/"
  cp "${REPO_ROOT}/scripts/lib/common.sh" "${TREE}/scripts/lib/"
  SCRIPT="${TREE}/scripts/ci/live-suite.sh"
  # Each stand-in logs its name, folder, arguments and the variables the suites read; STUB_FAIL fails a match.
  local body='call="$(basename "$PWD") ${0##*/} $*"
echo "$call | PUBLIC_PORT=${PUBLIC_PORT:-} FRONTEND_KIND=${FRONTEND_KIND:-} E2E=${E2E_TARGET_URL:-} ID=${NEXT_DEPLOYMENT_ID:-}" >>"$STUB_LOG.calls"
[[ -z "${STUB_FAIL:-}" || "$call" != *"$STUB_FAIL"* ]] || exit 1'
  local t
  for t in python make pnpm docker node; do stub "${t}" "${body}"; done
  printf '#!/usr/bin/env bash\n%s\n' "${body}" >"${TREE}/infra/runtime/entrypoint.sh"
  printf '#!/usr/bin/env bash\n%s\n' "${body}" >"${TREE}/scripts/ci/stop-stack.sh"
  chmod +x "${TREE}/infra/runtime/entrypoint.sh" "${TREE}/scripts/ci/stop-stack.sh"
  : >"${STUB_LOG}.calls"
  unset BACKEND_PORT FRONTEND_PORT FRONTEND_UPSTREAM_PORT METRICS_PORT API_VERSION FRONTEND_KIND E2E_TARGET_URL
}

# called TEXT: a logged call holds TEXT
called() { grep -qF -- "$1" "${STUB_LOG}.calls"; }

@test "no argument or another one: usage, exit 2, nothing started" {
  run bash "${SCRIPT}"
  [ "${status}" -eq 2 ]
  run bash "${SCRIPT}" vue
  [ "${status}" -eq 2 ]
  [ ! -s "${STUB_LOG}.calls" ]
}

@test "--help prints the usage and the exit codes" {
  run bash "${SCRIPT}" --help
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"Usage: scripts/ci/live-suite.sh nextjs|astro"* ]]
  [[ "${output}" == *"Exit codes:"* ]]
}

@test "nextjs: builds, starts the stack, checks hydration, runs both suites and stops the stack" {
  run bash "${SCRIPT}" nextjs
  [ "${status}" -eq 0 ]
  called "frontend-nextjs pnpm run build | PUBLIC_PORT= FRONTEND_KIND=nextjs E2E= ID=live-test"
  called "tree entrypoint.sh --mode all --no-wait"
  called "tree python tests/utils/wait_for_service.py http://127.0.0.1:8000/api/v1/health 60 0.5 Backend"
  called "tree python tests/utils/wait_for_service.py http://127.0.0.1:3000/ 60 0.5 Frontend"
  called "tree python tests/utils/check_hydration.py http://127.0.0.1:3000 30 1 Frontend"
  called "tree make live-test | PUBLIC_PORT=3000"
  called "frontend-nextjs pnpm run test:e2e | "
  called "tree stop-stack.sh stack.pid 8000 3000 9102"
  run ! called "docker"
}

@test "astro: builds the image, starts backend, server and router, runs both suites and stops them all" {
  run bash "${SCRIPT}" astro
  [ "${status}" -eq 0 ]
  called "tree docker build --file Dockerfile.frontend-astro --tag frontend-astro:live ."
  called "tree entrypoint.sh --mode backend --no-wait"
  called "tree docker run --detach --name frontend-astro-live --read-only --tmpfs /tmp --cap-drop ALL --network host --env PORT=3001 frontend-astro:live"
  called "tree python -m tests.utils.edge_router 3000 /api=127.0.0.1:8000 /=127.0.0.1:3001"
  called "tree python tests/utils/wait_for_service.py http://127.0.0.1:3000/healthz 60 0.5 Edge router"
  called "tree make live-test | PUBLIC_PORT=3000 FRONTEND_KIND=astro"
  called "frontend-astro pnpm run test:e2e e2e/csp.spec.ts | PUBLIC_PORT= FRONTEND_KIND=astro E2E=http://127.0.0.1:3000"
  called "tree docker rm --force frontend-astro-live"
  called "tree stop-stack.sh stack.pid 8000 3000 3001 9102"
}

@test "the ports and the API version come from the environment" {
  BACKEND_PORT=8100 FRONTEND_PORT=3100 FRONTEND_UPSTREAM_PORT=3101 METRICS_PORT=9100 API_VERSION=v2 \
    run bash "${SCRIPT}" astro
  [ "${status}" -eq 0 ]
  called "http://127.0.0.1:8100/api/v2/health"
  called "edge_router 3100 /api=127.0.0.1:8100 /=127.0.0.1:3101"
  called "stop-stack.sh stack.pid 8100 3100 3101 9100"
}

@test "a failed backend suite: the browser suite still runs, the stack stops, exit 1" {
  STUB_FAIL="make live-test" run bash "${SCRIPT}" nextjs
  [ "${status}" -eq 1 ]
  called "pnpm run test:e2e"
  called "stop-stack.sh"
}

@test "a failed browser suite: exit 1 and the stack stops" {
  STUB_FAIL="pnpm run test:e2e" run bash "${SCRIPT}" astro
  [ "${status}" -eq 1 ]
  called "docker rm --force"
  called "stop-stack.sh"
}

@test "a stack that does not start: no suite runs, the logs are shown, everything is stopped" {
  STUB_FAIL="Static server" run bash "${SCRIPT}" astro
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"stack.log"* ]]
  called "docker logs --tail 100 frontend-astro-live"
  called "docker rm --force frontend-astro-live"
  called "stop-stack.sh"
  run ! called "make live-test"
}

@test "a failed build stops nothing, for nothing was started" {
  STUB_FAIL="pnpm run build" run bash "${SCRIPT}" nextjs
  [ "${status}" -eq 1 ]
  run ! called "stop-stack.sh"
}

@test "a port still taken after the suites passed fails the run" {
  STUB_FAIL="stop-stack.sh" run bash "${SCRIPT}" nextjs
  [ "${status}" -eq 1 ]
}
