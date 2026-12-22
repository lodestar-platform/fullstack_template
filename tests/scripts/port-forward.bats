#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# port-forward.bats — scripts/port-forward.sh against a stub kubectl: flags, namespace resolution, the scheme
# check, --only/--port, --list and --dry-run, and the live path with tunnels that exit at once, dead tunnels and busy ports.
# -----------------------------------------------------------------------------

# shellcheck disable=SC2016 # stub bodies and library snippets are single-quoted on purpose: the stub or the child bash expands them
bats_require_minimum_version 1.5.0

load lib/stubs

setup() {
  REAL_SLEEP="$(command -v sleep)"
  export REAL_SLEEP # before stubs: the stubs call the real one
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  SCRIPT="${REPO_ROOT}/scripts/port-forward.sh"
  stubs_init
  unset DEPLOY_REQUEST_TIMEOUT_SECONDS
  stub_id_nonroot
  export NO_COLOR=1 LIB_TS=0
  unset DRY_RUN LIB_ASSUME_YES
  export DEPLOY_RELEASE=demo
  SVC="${BATS_TEST_TMPDIR}/services.yaml"
  cat >"${SVC}" <<'YAML'
namespace: fx-app
services:
  - key: backend
    workload: fx-backend
    port: 8000
  - key: frontend
    workload: fx-frontend
    port: 3000
    scheme: https
YAML
  export LIB_SERVICES_YAML="${SVC}"
  # kubectl: a reachable cluster; a port-forward exits at once (a dead tunnel) with STUB_PF_RC (default 1).
  stub kubectl '
case " $* " in
  *" --raw /version "*) [[ -z "${STUB_NO_CLUSTER:-}" ]] && echo "{\"gitVersion\":\"v1.30.0\"}" ;;
  *" port-forward "*) exit "${STUB_PF_RC:-1}" ;;
esac'
}

# live_session ARGS... — the script runs in the background; once it has printed that the forwards are live the
# test creates STUB_TRIGGER, which a stub tunnel waits for before it dies. Then it waits for the script to end, or
# for the text LIVE_UNTIL on stderr (at most 10 s), and ends the script with TERM if it is still running. Sets status, output (stdout) and stderr.
# The waits are for an event, never a sleep that decides the result.
live_session() {
  local o="${BATS_TEST_TMPDIR}/live.out" e="${BATS_TEST_TMPDIR}/live.err" pid i
  export STUB_TRIGGER="${BATS_TEST_TMPDIR}/die.now"
  bash "${SCRIPT}" "$@" >"${o}" 2>"${e}" 3>&- &
  pid=$!
  for ((i = 0; i < 300; i++)); do
    cat "${o}" "${e}" | grep -q "forwards are live" && break
    "${REAL_SLEEP}" 0.1
  done
  : >"${STUB_TRIGGER}"
  for ((i = 0; i < 100; i++)); do
    kill -0 "${pid}" 2>/dev/null || break
    [[ -z "${LIVE_UNTIL:-}" ]] || ! grep -qF -- "${LIVE_UNTIL}" "${e}" || break
    "${REAL_SLEEP}" 0.1
  done
  kill -TERM "${pid}" 2>/dev/null || true
  status=0
  wait "${pid}" || status=$?
  output="$(cat "${o}")"
  stderr="$(cat "${e}")"
}

# A tunnel that stays up: the stub kubectl holds until the script's trap kills it.
stub_held_tunnel() {
  stub kubectl '
case " $* " in
  *" --raw /version "*) echo "{\"gitVersion\":\"v1.30.0\"}" ;;
  *" port-forward "*) exec "$REAL_SLEEP" 30 ;;
esac'
}

# The probe's sleep, shortened to 10 ms so a retry loop takes a fraction of a second.
stub_fastsleep() { stub sleep 'exec "$REAL_SLEEP" 0.01'; }

# A listener on a free 127.0.0.1 port (LISTEN_PORT), held until teardown.
start_listener() {
  local f="${BATS_TEST_TMPDIR}/listen.port" i
  python3 -I -c '
import socket, sys, time
s = socket.socket(); s.bind(("127.0.0.1", 0)); s.listen(1)
open(sys.argv[1], "w").write(str(s.getsockname()[1]))
time.sleep(30)' "${f}" 3>&- &
  LISTEN_PID=$!
  for ((i = 0; i < 50; i++)); do
    [[ -s "${f}" ]] && break
    "${REAL_SLEEP}" 0.1
  done
  LISTEN_PORT="$(cat "${f}")"
}

teardown() {
  [[ -z "${LISTEN_PID:-}" ]] || kill "${LISTEN_PID}" 2>/dev/null || true
}

# python3 that fails (exit 7) at the STUB_PY_FAIL_AT-th call, and is the real one otherwise
py_fail_at() {
  PYREAL="$(PATH="${PATH#"${STUB_BIN}":}" command -v python3)"
  export PYREAL STUB_PY_FAIL_AT="$1" PYCOUNT="${BATS_TEST_TMPDIR}/py.count"
  : >"${PYCOUNT}"
  stub python3 'echo x >> "$PYCOUNT"; [[ "$(wc -l < "$PYCOUNT")" -eq "$STUB_PY_FAIL_AT" ]] && exit 7; exec "$PYREAL" "$@"'
}

@test "--help prints the usage and exits 0 before any kubectl call" {
  run bash "${SCRIPT}" --help
  [ "${status}" -eq 0 ]
  [[ "${output}" == "Usage: port-forward.sh [options]"* ]]
  [[ "${output}" == *"--list            print the planned forwards and exit"* ]]
  [ ! -s "${STUB_LOG}" ]
}

@test "an unknown option exits 1 and names it" {
  run bash "${SCRIPT}" --bogus
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"❌ Unknown option: --bogus (try --help)"* ]]
}

@test "without kubectl on PATH it stops with the missing-command message" {
  stubs_path_without kubectl
  run -127 bash "${SCRIPT}" --dry-run
  [[ "${output}" == *"❌ missing required command(s): kubectl"* ]]
}

@test "--dry-run lists each forward with its scheme and ports, starts nothing, runs no kubectl" {
  run bash "${SCRIPT}" --env dev --dry-run
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"port-forward (preview)"* ]]
  [[ "${output}" == *"env=dev  ns=demo-dev"* ]]
  [[ "${output}" == *"ℹ  [backend] http://127.0.0.1:8000 -> deployment/fx-backend:8000"* ]]
  [[ "${output}" == *"ℹ  [frontend] https://127.0.0.1:3000 -> deployment/fx-frontend:3000"* ]]
  [[ "${output}" == *"⚠  dry-run: nothing was started"* ]]
  [ ! -s "${STUB_LOG}" ]
}

@test "--list previews like --dry-run but needs a reachable cluster first" {
  run bash "${SCRIPT}" -n ns1 --list
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"ns=ns1"* ]]
  [[ "${output}" != *"nothing was started"* ]]
  stub_called "kubectl --request-timeout=30s get --raw /version"
  STUB_NO_CLUSTER=1 run bash "${SCRIPT}" -n ns1 --list
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"❌ the Kubernetes cluster did not answer within 30 seconds"* ]]
}

@test "--only and --port shape the preview" {
  run bash "${SCRIPT}" -n ns1 --only frontend --port frontend=9443 --dry-run
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"[frontend] https://127.0.0.1:9443 -> deployment/fx-frontend:3000"* ]]
  [[ "${output}" != *"[backend]"* ]]
}

@test "the namespace comes from --namespace, --env, DEPLOY_RELEASE or services.yaml, in that order" {
  run bash "${SCRIPT}" -e dev -n explicit --dry-run
  [[ "${output}" == *"ns=explicit"* ]]
  DEPLOY_RELEASE=acme run bash "${SCRIPT}" -e qa --dry-run
  [[ "${output}" == *"ns=acme-qa"* ]]
  run bash "${SCRIPT}" --dry-run
  [[ "${output}" == *"env=<none>  ns=fx-app"* ]]
  printf 'services:\n  - key: a\n    workload: w\n    port: 1\n' >"${SVC}"
  run bash "${SCRIPT}" --dry-run
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"❌ no namespace: pass --namespace or --env"* ]]
}

@test "a scheme other than http or https stops every mode with exit 1" {
  sed -i 's/scheme: https/scheme: ftp/' "${SVC}"
  run bash "${SCRIPT}" -n ns1 --dry-run
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"❌ unknown scheme 'ftp' for [frontend] (use http | https)"* ]]
}

@test "a services.yaml without services exits 1" {
  printf 'namespace: fx-app\nservices: []\n' >"${SVC}"
  run bash "${SCRIPT}" -n ns1 --dry-run
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"❌ no services defined in ${SVC}"* ]]
}

@test "live: starts one kubectl port-forward per service with the local:container ports" {
  stub_held_tunnel
  run timeout 2 bash "${SCRIPT}" -n ns1 --no-wait --port backend=9000 # it blocks on its tunnels until a signal
  [ "${status}" -eq 124 ]
  [[ "${output}" == *"[backend] fx-backend: http://127.0.0.1:9000 -> fx-backend:8000 (ns: ns1)"* ]]
  [[ "${output}" == *"✅ [backend] forwarding (pid "* ]]
  stub_called "kubectl port-forward -n ns1 deployment/fx-backend 9000:8000"
  stub_called "kubectl port-forward -n ns1 deployment/fx-frontend 3000:3000"
}

@test "live: --only skips the other services" {
  stub_held_tunnel
  run timeout 2 bash "${SCRIPT}" -n ns1 --no-wait --only backend
  [ "${status}" -eq 124 ]
  [[ "${output}" == *"ℹ  skip frontend (not in --only)"* ]]
  run ! grep -q "fx-frontend" "${STUB_LOG}"
}

@test "live: nothing selected exits 1" {
  run bash "${SCRIPT}" -n ns1 --no-wait --only nope
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"❌ no services to forward (check --only / services.yaml)"* ]]
}

@test "live: a tunnel that never opens is a warning after the probe, not an error" {
  # Loopback port 1 is acceptable: nothing listens there, so the probe's connect is refused at once. The tunnel
  # stays alive (a held stub), so the probe ends in the warning after its 20 tries of a 10 ms sleep.
  stub_held_tunnel
  stub_fastsleep
  run timeout 3 bash "${SCRIPT}" -n ns1 --only backend --port backend=1
  [ "${status}" -eq 124 ]
  [[ "${output}" == *"⚠  [backend] tunnel on 127.0.0.1:1 not accepting connections yet"* ]]
  [[ "${output}" != *"is open"* ]]
}

@test "live: tunnels that died at once with --no-wait end the run with exit 1, naming each one" {
  run bash "${SCRIPT}" -n ns1 --no-wait --port backend=1 --port frontend=2
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"❌ [backend] fx-backend: port-forward to 127.0.0.1:1 failed"* ]]
  [[ "${output}" == *"❌ [frontend] fx-frontend: port-forward to 127.0.0.1:2 failed"* ]]
  [[ "${output}" == *"✅ all port-forwards stopped"* ]]
}

@test "live: a tunnel that dies in the middle of the session is named on stderr and the others keep running" {
  stub kubectl '
case " $* " in
  *" --raw /version "*) echo "{\"gitVersion\":\"v1.30.0\"}" ;;
  *fx-backend*) "$REAL_SLEEP" "${STUB_PF_START_SECONDS:-0}"; while [[ ! -e "$STUB_TRIGGER" ]]; do "$REAL_SLEEP" 0.05; done; exit 1 ;;
  *" port-forward "*) exec "$REAL_SLEEP" 30 ;;
esac'
  LIVE_UNTIL="[backend] fx-backend: port-forward to 127.0.0.1:1 failed" # the frontend keeps running: TERM ends the run
  live_session -n ns1 --no-wait --port backend=1 --port frontend=2
  [ "${status}" -eq 130 ]
  [[ "${stderr}" == *"❌ [backend] fx-backend: port-forward to 127.0.0.1:1 failed"* ]]
  [[ "${stderr}" != *"❌ [frontend]"* ]]
}

@test "live: when the last tunnel dies in the middle of the session the run ends with exit 1" {
  stub kubectl '
case " $* " in
  *" --raw /version "*) echo "{\"gitVersion\":\"v1.30.0\"}" ;;
  *" port-forward "*) "$REAL_SLEEP" "${STUB_PF_START_SECONDS:-0}"; while [[ ! -e "$STUB_TRIGGER" ]]; do "$REAL_SLEEP" 0.05; done; exit 1 ;;
esac'
  live_session -n ns1 --no-wait --only backend --port backend=1
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"❌ [backend] fx-backend: port-forward to 127.0.0.1:1 failed"* ]]
  [[ "${stderr}" == *"every port-forward has ended"* ]]
}

@test "live: a tunnel that died at once is an error naming the service, the port and kubectl's message, exit 1" {
  stub kubectl '
case " $* " in
  *" --raw /version "*) echo "{\"gitVersion\":\"v1.30.0\"}" ;;
  *" port-forward "*) echo "error: services \"fx-backend\" not found" >&2; exit 1 ;;
esac'
  stub_fastsleep
  run bash "${SCRIPT}" -n ns1 --only backend --port backend=1
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"❌ [backend] fx-backend: port-forward to 127.0.0.1:1 failed: error: services \"fx-backend\" not found"* ]]
  [[ "${output}" != *"forwards are live"* ]]
}

@test "live: a busy local port is an error and exit 1, and kubectl is never started for it" {
  start_listener
  run bash "${SCRIPT}" -n ns1 --only backend --port "backend=${LISTEN_PORT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"❌ [backend] fx-backend: local port 127.0.0.1:${LISTEN_PORT} is already in use"* ]]
  [[ "${output}" != *"forwards are live"* ]]
  run ! grep -q "port-forward" "${STUB_LOG}"
}

@test "live: a failure stops the tunnels already started and exits 1" {
  # backend stays up (it never opens its port 1 either, a warning), frontend dies at once.
  stub kubectl '
case " $* " in
  *" --raw /version "*) echo "{\"gitVersion\":\"v1.30.0\"}" ;;
  *fx-frontend*) echo "error: unable to forward port" >&2; exit 1 ;;
  *" port-forward "*) echo $$ > "$BATS_TEST_TMPDIR/pf.pid"; exec /usr/bin/sleep 30 ;;
esac'
  stub_fastsleep
  run bash "${SCRIPT}" -n ns1 --port backend=1 --port frontend=2
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"❌ [frontend] fx-frontend: port-forward to 127.0.0.1:2 failed: error: unable to forward port"* ]]
  [[ "${output}" == *"✅ all port-forwards stopped"* ]]
  [ -s "${BATS_TEST_TMPDIR}/pf.pid" ]
  run ! kill -0 "$(cat "${BATS_TEST_TMPDIR}/pf.pid")"
}

@test "live: a tunnel that dies after the probe window is an error, not 'forwards are live'" {
  # kubectl fails once the probe's 20th sleep has begun; that sleep lasts 0.3 s, so the tunnel dies after the
  # probe gave up and before the final check.
  stub kubectl '
case " $* " in
  *" --raw /version "*) echo "{\"gitVersion\":\"v1.30.0\"}" ;;
  *" port-forward "*)
    for ((i = 0; i < 300; i++)); do
      [[ "$(grep -c "^sleep " "$STUB_LOG")" -ge 20 ]] && break
      "$REAL_SLEEP" 0.01
    done
    "$REAL_SLEEP" 0.1; echo "error: pods \"fx-backend\" not found" >&2; exit 1 ;;
esac'
  stub sleep '[[ "$(grep -c "^sleep " "$STUB_LOG")" -ge 20 ]] && exec "$REAL_SLEEP" 0.3; exec "$REAL_SLEEP" 0.01'
  run bash "${SCRIPT}" -n ns1 --only backend --port backend=1
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"⚠  [backend] tunnel on 127.0.0.1:1 not accepting connections yet"* ]]
  [[ "${output}" == *"❌ [backend] fx-backend: port-forward to 127.0.0.1:1 failed: error: pods \"fx-backend\" not found"* ]]
  [[ "${output}" != *"forwards are live"* ]]
}

@test "live: a healthy tunnel is reported open and the run keeps the old output" {
  local port
  port="$(python3 -I -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"
  # The stub tunnel listens on its local port (arg 5 is LOCAL:REMOTE) until the script's trap kills it.
  stub kubectl '
case " $* " in
  *" --raw /version "*) echo "{\"gitVersion\":\"v1.30.0\"}" ;;
  *" port-forward "*) exec python3 -I -c "
import socket, sys, time
s = socket.socket(); s.bind((\"127.0.0.1\", int(sys.argv[1]))); s.listen(1); time.sleep(30)" "${5%%:*}" ;;
esac'
  stub_fastsleep
  # The script blocks on its tunnels until a signal: bound the run.
  run timeout 3 bash "${SCRIPT}" -n ns1 --only backend --port "backend=${port}"
  [ "${status}" -eq 124 ]
  [[ "${output}" == *"✅ [backend] forwarding (pid "* ]]
  [[ "${output}" == *"▸  [backend] http://127.0.0.1:${port} is open"* ]]
  [[ "${output}" == *"✅ forwards are live — press Ctrl-C to stop"* ]]
}

@test "--help prints the usage on stdout and exits 0 with no kubectl and no python3 on PATH" {
  stubs_path_without kubectl python3
  run --separate-stderr bash "${SCRIPT}" --help
  [ "${status}" -eq 0 ]
  [[ "${output}" == "Usage: port-forward.sh [options]"* ]]
  [ -z "${stderr}" ]
}

@test "kubectl port-forward never carries a --request-timeout" {
  run bash "${SCRIPT}" -n ns1 --no-wait
  stub_called "kubectl port-forward -n ns1 deployment/fx-backend 8000:8000"
  # the only line with a limit is the cluster check; a limit on a follow or a tunnel would end it
  [ "$(grep -c -e '--request-timeout' "${STUB_LOG}")" -ge 1 ]
  other="$(grep -e '--request-timeout' "${STUB_LOG}" | grep -vxF 'kubectl --request-timeout=30s get --raw /version' || true)"
  [ -z "${other}" ]
}

@test "the preview keeps the same lines on stderr and stdout: nothing new on stderr" {
  run --separate-stderr bash "${SCRIPT}" -n ns1 --dry-run
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"[backend] http://127.0.0.1:8000 -> deployment/fx-backend:8000"* ]]
  [[ "${stderr}" == *"dry-run: nothing was started"* ]]
  [ "$(grep -c . <<<"${stderr}")" -eq 1 ]
}

@test "a command that fails outside any check is reported by the ERR trap: file, line, command, exit code" {
  py_fail_at 1 # the first call resolves the namespace
  run bash "${SCRIPT}" --dry-run
  [ "${status}" -eq 7 ]
  [[ "${output}" =~ failed\ at\ port-forward:[0-9]+\ \(exit\ 7\):\ NAMESPACE= ]]
}

@test "a missing --only match is a die, not an ERR-trap report" {
  run bash "${SCRIPT}" -n ns1 --no-wait --only nope
  [ "${status}" -eq 1 ]
  [[ "${output}" != *"failed at port-forward"* ]]
}

@test "live: a TERM from outside ends the script and its tunnels at once, exit 130, with no sleep left behind" {
  stub kubectl '
case " $* " in
  *" --raw /version "*) echo "{\"gitVersion\":\"v1.30.0\"}" ;;
  *" port-forward "*) echo $$ > "$BATS_TEST_TMPDIR/pf.pid"; exec "$REAL_SLEEP" 30 ;;
esac'
  # the watch loop's "sleep 1" takes 30 s here, so a script that waits for it is far over the limit below
  stub sleep '[ "$1" = 1 ] || exec "$REAL_SLEEP" "$@"; echo $$ > "$BATS_TEST_TMPDIR/sleep.pid"; exec "$REAL_SLEEP" 30'
  bash "${SCRIPT}" -n ns1 --no-wait --only backend --port backend=1 >"${BATS_TEST_TMPDIR}/o" 2>&1 3>&- &
  local pid=$! i start p
  for ((i = 0; i < 100; i++)); do
    [[ -s "${BATS_TEST_TMPDIR}/sleep.pid" ]] && break
    "${REAL_SLEEP}" 0.05
  done
  [ -s "${BATS_TEST_TMPDIR}/sleep.pid" ] # the watch loop is inside its wait
  start="${EPOCHREALTIME}"
  kill -TERM "${pid}"
  status=0
  wait "${pid}" || status=$?
  [ "${status}" -eq 130 ]
  [ "$(((${EPOCHREALTIME/./} - ${start/./}) / 1000000))" -lt 10 ]
  for p in pf sleep; do # a signalled process may need a moment to be gone
    for ((i = 0; i < 100; i++)); do
      kill -0 "$(cat "${BATS_TEST_TMPDIR}/${p}.pid")" 2>/dev/null || break
      "${REAL_SLEEP}" 0.05
    done
    [ "${i}" -lt 100 ] || {
      echo "${p} is still running"; return 1
    }
  done
  grep -q "all port-forwards stopped" "${BATS_TEST_TMPDIR}/o"
}
