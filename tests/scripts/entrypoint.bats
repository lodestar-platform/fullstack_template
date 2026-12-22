#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# entrypoint.bats -- characterization tests (T1c, "tests" tag) for the argument,
# .env and exit-code paths of infra/runtime/entrypoint.sh. The pytest files next to
# it start the real backend; here a stub python stands in for the migration runner
# and the server, so no port, no server and no wait is involved (--no-wait, and every
# stub child exits at once). Bugs are tagged "# bug: fixed in T2x".
# -----------------------------------------------------------------------------

# shellcheck disable=SC2016 # stub bodies and fixtures are single-quoted on purpose
bats_require_minimum_version 1.5.0

load lib/stubs

setup() {
  SCRIPT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)/infra/runtime/entrypoint.sh"
  stubs_init
  cd "${BATS_TEST_TMPDIR}" || return 1
  unset SERVICE_MODE KUBERNETES_SERVICE_HOST TRACE EXTRA_CA_PEM
  # python: the migration run exits $MIG_RC, the server run exits $SERVE_RC, and logs what it sees of two variables.
  stub python '
case "$*" in
  *run_migrations*) exit "${MIG_RC:-0}" ;;
  *serve*) echo "serve sees A=${DEMO_A:-unset} B=${DEMO_B:-unset}" >> "$STUB_LOG"
    echo "graceful new=${BACKEND_GRACEFUL_TIMEOUT_SECONDS:-unset} old=${BACKEND_GRACEFUL_TIMEOUT:-unset}" >> "$STUB_LOG"; exit "${SERVE_RC:-0}" ;;
esac'
  stub node
}

@test "-h prints the usage and exits 0 before anything starts" {
  run bash "${SCRIPT}" --help
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"Usage: entrypoint.sh [--mode backend|frontend|all]"* ]]
  [ ! -s "${STUB_LOG}" ]
}

@test "an unknown option exits 2" {
  run -2 bash "${SCRIPT}" --bogus
  [[ "${output}" == *"Unknown option: --bogus"* ]]
}

@test "--mode with no value is a usage error: the usage on stderr, exit 2" {
  run -2 --separate-stderr bash "${SCRIPT}" --mode
  [[ "${stderr}" == *"Usage: entrypoint.sh [--mode backend|frontend|all]"* ]]
  [[ "${stderr}" != *"unbound variable"* ]]
  [ -z "${output}" ]
  run -2 --separate-stderr bash "${SCRIPT}" -m
  [[ "${stderr}" == *"Usage: entrypoint.sh"* ]]
}

@test "an unknown mode exits 1 and lists the valid ones" {
  run -1 bash "${SCRIPT}" --mode bogus
  [[ "${output}" == *"Unknown SERVICE_MODE=bogus. Valid modes: backend, frontend, all"* ]]
}

@test "SERVICE_MODE from the environment is the default mode, --mode overrides it" {
  SERVICE_MODE=bogus run -1 bash "${SCRIPT}"
  [[ "${output}" == *"Unknown SERVICE_MODE=bogus"* ]]
  SERVICE_MODE=bogus run -0 bash "${SCRIPT}" --mode backend --no-wait
  [[ "${output}" == *"[entrypoint] SERVICE_MODE=backend"* ]]
}

@test "frontend mode without a built server exits 1" {
  run -1 bash "${SCRIPT}" --mode frontend --no-wait
  [[ "${output}" == *"Next.js standalone server.js not found"* ]]
}

@test "backend mode runs the migrations, then the server, and logs both" {
  run -0 bash "${SCRIPT}" --mode backend --no-wait
  [[ "${output}" == *"Running database migrations"* ]]
  [[ "${output}" == *"Starting backend"* ]]
  stub_called "python -m "
  stub_called "serve sees"
}

@test "a failed migration only warns: the backend still starts" {
  MIG_RC=1 run -0 bash "${SCRIPT}" --mode backend --no-wait
  [[ "${output}" == *"WARNING: Migration failed"* ]]
  stub_called "serve sees"
}

@test "the graceful timeout defaults to 30 under its _SECONDS name only" {
  run -0 bash "${SCRIPT}" --mode backend --no-wait
  stub_called "graceful new=30 old=unset"
  [[ "${output}" != *"BACKEND_GRACEFUL_TIMEOUT is deprecated"* ]]
}

@test "the new graceful name wins over the old one, with no warning" {
  BACKEND_GRACEFUL_TIMEOUT_SECONDS=50 BACKEND_GRACEFUL_TIMEOUT=45 run -0 bash "${SCRIPT}" --mode backend --no-wait
  stub_called "graceful new=50 "
  [[ "${output}" != *"is deprecated"* ]]
}

@test "the old graceful name alone is copied to the new one with one warning" {
  BACKEND_GRACEFUL_TIMEOUT=45 run -0 bash "${SCRIPT}" --mode backend --no-wait
  stub_called "graceful new=45 "
  [[ "${output}" == *"BACKEND_GRACEFUL_TIMEOUT is deprecated and goes at the next minor release: use BACKEND_GRACEFUL_TIMEOUT_SECONDS"* ]]
  [ "$(grep -c 'BACKEND_GRACEFUL_TIMEOUT is deprecated' <<<"${output}")" -eq 1 ]
}

@test "an empty new graceful name counts as unset" {
  BACKEND_GRACEFUL_TIMEOUT_SECONDS="" BACKEND_GRACEFUL_TIMEOUT=45 run -0 bash "${SCRIPT}" --mode backend --no-wait
  stub_called "graceful new=45 "
}

@test ".env fills only the variables that are not set, and Kubernetes skips the file" {
  printf '# a comment\n\nDEMO_A=from-file\nDEMO_B=from-file\n' >.env
  DEMO_B=from-env run -0 bash "${SCRIPT}" --mode backend --no-wait
  [[ "${output}" == *"Loading .env file (existing env vars take precedence)."* ]]
  stub_called "serve sees A=from-file B=from-env"
  : >"${STUB_LOG}"
  KUBERNETES_SERVICE_HOST=192.0.2.1 run -0 bash "${SCRIPT}" --mode backend --no-wait
  [[ "${output}" == *"Running in Kubernetes — skipping .env file"* ]]
  stub_called "serve sees A=unset B=unset"
}

@test "a .env key that is not a variable name aborts with exit 1, naming the file and line, never the value" {
  printf '# c\nDEMO_A=ok\nBAD-KEY=hunter2-secret\n' >.env
  run -1 --separate-stderr bash "${SCRIPT}" --mode backend --no-wait
  [[ "${stderr}" == *".env:3: invalid variable name"* ]]
  [[ "${output}${stderr}" != *"hunter2-secret"* ]]
  run ! stub_called "python"
}

@test "a .env line with no = and a bad name is invalid too, and its text is not printed" {
  printf 'top-secret-line-without-equals\n' >.env
  run -1 --separate-stderr bash "${SCRIPT}" --mode backend --no-wait
  [[ "${stderr}" == *".env:1: invalid variable name"* ]]
  [[ "${output}${stderr}" != *"top-secret-line-without-equals"* ]]
}

@test "a .env key with an array subscript aborts before the command inside it runs: exit 1" {
  # ${IFS} stands for the space the key cannot hold (the key ends at the first blank)
  printf 'a[$(touch${IFS}%q)]=1\n' "${BATS_TEST_TMPDIR}/ran" >.env
  run -1 --separate-stderr bash "${SCRIPT}" --mode backend --no-wait
  [ ! -e "${BATS_TEST_TMPDIR}/ran" ]
  [[ "${stderr}" == *".env:1: invalid variable name"* ]]
}

@test "a child that exits non-zero ends the entrypoint with its code" {
  SERVE_RC=3 run -3 bash "${SCRIPT}" --mode backend --no-wait
  [[ "${output}" == *"Child process exited with code 3"* ]]
}

@test "all children exiting 0 end the entrypoint with exit 0" {
  run -0 bash "${SCRIPT}" --mode backend --no-wait
  [[ "${output}" != *"Child process exited"* ]]
}

# a minimal Next.js standalone tree, so --mode all starts the stub node as the second child
make_next_tree() {
  local d="${BATS_TEST_TMPDIR}/next" f
  mkdir -p "${d}/.next/standalone/.next" "${d}/.next/static" "${d}/.next/server" "${d}/public"
  : >"${d}/.next/standalone/server.js"
  for f in build-manifest.json BUILD_ID routes-manifest.json prerender-manifest.json images-manifest.json required-server-files.json; do
    : >"${d}/.next/${f}"
  done
  export FRONTEND_REACT_SERVER="${d}/.next/standalone/server.js"
}

# python (the backend) blocks on a FIFO and records its pid; node (the frontend) waits for that pid, then exits $NODE_RC
two_children() {
  FIFO="${BATS_TEST_TMPDIR}/fifo"
  CHILD_PID_FILE="${BATS_TEST_TMPDIR}/child.pid"
  mkfifo "${FIFO}"
  export FIFO CHILD_PID_FILE
  make_next_tree
  stub python '
case "$*" in
  *run_migrations*) exit 0 ;;
  *serve*) echo $$ > "$CHILD_PID_FILE"; read -r -t 20 <> "$FIFO"; exit "${SERVE_RC:-0}" ;;
esac'
  stub node '
for ((i = 0; i < 100; i++)); do [[ -s "$CHILD_PID_FILE" ]] && break; read -r -t 0.1 <> "$FIFO" || true; done
exit "${NODE_RC:-0}"'
}

@test "with two children, the first non-zero code is the exit code and the other child is terminated" {
  two_children
  NODE_RC=3 run -3 bash "${SCRIPT}" --mode all --no-wait 3>&-
  [[ "${output}" == *"Child process exited with code 3"* ]]
  run ! kill -0 "$(cat "${CHILD_PID_FILE}")"
}

@test "with two children, a non-zero code from the first one wins too" {
  two_children
  stub node 'read -r -t 20 <> "$FIFO"; exit 0'
  stub python '
case "$*" in
  *run_migrations*) exit 0 ;;
  *serve*) echo $$ > "$CHILD_PID_FILE"; exit 4 ;;
esac'
  run -4 bash "${SCRIPT}" --mode all --no-wait 3>&-
  [[ "${output}" == *"Child process exited with code 4"* ]]
}

@test "a child that exits 0 first does not hide a later non-zero code of the other" {
  two_children
  stub python '
case "$*" in
  *run_migrations*) exit 0 ;;
  *serve*) echo $$ > "$CHILD_PID_FILE"; exit 0 ;;
esac'
  NODE_RC=3 run -3 bash "${SCRIPT}" --mode all --no-wait 3>&-
  [[ "${output}" == *"Child process exited with code 3"* ]]
}

@test "a child that exits 127 gives exit 127 with the message, not a silent clean exit" {
  two_children
  SERVE_RC=127 NODE_RC=0 run -127 bash "${SCRIPT}" --mode all --no-wait 3>&-
  [[ "${output}" == *"Child process exited with code 127"* ]]
}

@test "--frontend-impl with no value is a usage error: the usage on stderr, exit 2" {
  run -2 --separate-stderr bash "${SCRIPT}" --frontend-impl
  [[ "${stderr}" == *"Usage: entrypoint.sh"* ]]
  [[ "${stderr}" != *"unbound variable"* ]]
}

@test "with two children both exiting 0, the exit code is 0" {
  two_children
  run -0 bash "${SCRIPT}" --mode all --no-wait 3>&-
}

@test "the EXIT trap announces the stop" {
  SERVE_RC=3 run -3 bash "${SCRIPT}" --mode backend --no-wait
  [[ "${output}" == *"Stopping..."* ]]
}

# --- signals: the child blocks on a FIFO read (no sleep, bounded by read -t), the entrypoint runs in the background ---

start_blocking_entrypoint() {
  FIFO="${BATS_TEST_TMPDIR}/fifo"
  CHILD_PID_FILE="${BATS_TEST_TMPDIR}/child.pid"
  mkfifo "${FIFO}"
  export FIFO CHILD_PID_FILE
  stub python '
case "$*" in
  *run_migrations*) exit 0 ;;
  *serve*) echo $$ > "$CHILD_PID_FILE"; read -r -t 20 <> "$FIFO"; exit 0 ;;
esac'
  # a background job ignores SIGINT from the start; env puts the default back so the entrypoint's trap can run
  env --default-signal=INT bash "${SCRIPT}" --mode backend --no-wait >"${BATS_TEST_TMPDIR}/ep.out" 2>&1 3>&- &
  EP_PID=$!
  local i
  for ((i = 0; i < 100; i++)); do
    [[ -s "${CHILD_PID_FILE}" ]] && break
    read -r -t 0.1 <>"${FIFO}" || true
  done
  [[ -s "${CHILD_PID_FILE}" ]] || {
    kill -KILL "${EP_PID}" 2>/dev/null; return 1
  }
  CHILD_PID="$(cat "${CHILD_PID_FILE}")"
}

signal_entrypoint() { # SIGNAL
  local rc=0
  kill "-$1" "${EP_PID}"
  wait "${EP_PID}" || rc=$?
  EP_RC=${rc}
}

@test "SIGTERM stops the child, prints Stopping... and exits 143" {
  start_blocking_entrypoint
  signal_entrypoint TERM
  [ "${EP_RC}" -eq 143 ]
  grep -q "Stopping..." "${BATS_TEST_TMPDIR}/ep.out"
  run ! kill -0 "${CHILD_PID}"
}

@test "SIGINT stops the child, prints Stopping... and exits 130" {
  start_blocking_entrypoint
  signal_entrypoint INT
  [ "${EP_RC}" -eq 130 ]
  grep -q "Stopping..." "${BATS_TEST_TMPDIR}/ep.out"
  run ! kill -0 "${CHILD_PID}"
}

# wait_for_200 on its own: the function is cut out of the script and run with a stub curl that logs its arguments.
# $@ sets the proxy variables for the call (the others are unset).
wait_probe() {
  stub curl 'exit 0'
  env -u no_proxy -u NO_PROXY "$@" bash -c \
    'eval "$(sed -n "/^wait_for_200() {/,/^}/p" "$1")"; wait_for_200 http://127.0.0.1:9/h backend' _ "${SCRIPT}"
}

@test "the readiness wait skips a proxy for this machine, and keeps the user's no_proxy list" {
  run -0 wait_probe http_proxy=http://127.0.0.1:9
  stub_called "curl -fsS --noproxy 127.0.0.1,localhost,::1 --max-time 3 http://127.0.0.1:9/h"
  : >"${STUB_LOG}"
  run -0 wait_probe no_proxy=.corp.example
  stub_called "curl -fsS --noproxy 127.0.0.1,localhost,::1,.corp.example --max-time 3 "
  : >"${STUB_LOG}"
  run -0 wait_probe NO_PROXY=other.example
  stub_called "curl -fsS --noproxy 127.0.0.1,localhost,::1,other.example --max-time 3 "
  : >"${STUB_LOG}"
  run -0 wait_probe no_proxy=a.example NO_PROXY=b.example
  stub_called "--noproxy 127.0.0.1,localhost,::1,a.example --max-time 3 "
}

@test "the readiness wait passes no_proxy='*' alone as *, NO_PROXY too" {
  run -0 wait_probe no_proxy='*'
  stub_called "curl -fsS --noproxy * --max-time 3 "
  : >"${STUB_LOG}"
  run -0 wait_probe NO_PROXY='*'
  stub_called "curl -fsS --noproxy * --max-time 3 "
}
