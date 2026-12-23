#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# stop-stack.bats — scripts/ci/stop-stack.sh with a stub ss and real throwaway processes: the arguments, a stack
# that ends on TERM, one that ignores TERM (its process group is killed, with a warning), and a port still taken.
# -----------------------------------------------------------------------------

# shellcheck disable=SC2016,SC2030,SC2031 # stub bodies are single-quoted on purpose; the helper's run sets status
bats_require_minimum_version 1.5.0

load lib/stubs

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  SCRIPT="${REPO_ROOT}/scripts/ci/stop-stack.sh"
  stubs_init
  # ss -Htln "sport = :PORT": prints a line for each port in $STUB_TAKEN (space separated)
  stub ss 'for p in ${STUB_TAKEN:-}; do [[ "$*" == *":$p" ]] && echo "LISTEN 0 4096 127.0.0.1:$p"; done; exit 0'
  PIDFILE="${BATS_TEST_TMPDIR}/stack.pid"
  # Every signal the script sends goes through this logger (STOP_STACK_KILL); the shell's kill is a builtin, so a
  # stub on PATH would never be reached. It logs its arguments, then sends the signal for real.
  KILL_LOG="${BATS_TEST_TMPDIR}/kill.log"
  : >"${KILL_LOG}"
  printf '%s\n' '#!/usr/bin/env bash' 'echo "$*" >> "$KILL_LOG"' 'builtin kill "$@"' >"${BATS_TEST_TMPDIR}/killer"
  chmod +x "${BATS_TEST_TMPDIR}/killer"
  export KILL_LOG STOP_STACK_KILL="${BATS_TEST_TMPDIR}/killer"
}

teardown() {
  # a test that left a process behind must not leak it
  if [[ -f "${PIDFILE}" && "$(cat "${PIDFILE}")" =~ ^[0-9]{2,}$ ]]; then kill -KILL -- "-$(cat "${PIDFILE}")" 2>/dev/null || true; fi
  if [[ -n "${BYSTANDER:-}" ]]; then kill -KILL "${BYSTANDER}" 2>/dev/null || true; fi
}

# start_stack BODY: a process in its own session and group, as the job's setsid makes it; its PID goes to $PIDFILE
start_stack() {
  setsid bash -c "$1" >/dev/null 2>&1 </dev/null &
  echo $! >"${PIDFILE}"
  disown
}

@test "no argument: usage on stderr, exit 2" {
  run --separate-stderr bash "${SCRIPT}"
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"Usage: scripts/ci/stop-stack.sh PIDFILE [PORT...]"* ]]
}

@test "--help prints the usage and exits 0" {
  run bash "${SCRIPT}" --help
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"Usage: scripts/ci/stop-stack.sh"* ]]
}

@test "a port that is not a number is refused with exit 2" {
  run bash "${SCRIPT}" "${PIDFILE}" 80x
  [ "${status}" -eq 2 ]
}

@test "a missing pid file is no error when every port is free" {
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/none.pid" 8000 3000
  [ "${status}" -eq 0 ]
  [[ "${output}" != *"::"* ]]
}

@test "a stack that ends on TERM is stopped: exit 0, no warning" {
  start_stack 'sleep 30'
  pid="$(cat "${PIDFILE}")"
  run bash "${SCRIPT}" "${PIDFILE}" 8000
  [ "${status}" -eq 0 ]
  [[ "${output}" != *"::warning"* ]]
  run ! kill -0 "${pid}"
}

@test "a stack that ignores TERM: after the wait its process group is killed, with a warning naming the PID" {
  start_stack 'trap "" TERM; sleep 30 & wait'
  pid="$(cat "${PIDFILE}")"
  sleep 1
  STOP_STACK_WAIT_SECONDS=1 run bash "${SCRIPT}" "${PIDFILE}" 8000
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"::warning title=Stop the stack::the entrypoint (PID ${pid}) outlived its stop; killing its process group"* ]]
  run ! kill -0 "${pid}"
}

@test "a port still taken: ::error naming every taken port, exit 1" {
  STUB_TAKEN="3000 9102" run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/none.pid" 8000 3000 9102
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"::error title=Stop the stack::still listening after the stop: 3000 9102"* ]]
}

@test "a stop wait that is not a number is refused with exit 2" {
  STOP_STACK_WAIT_SECONDS=soon run bash "${SCRIPT}" "${PIDFILE}"
  [ "${status}" -eq 2 ]
}

# refuses CONTENT: the pid file holds CONTENT; one warning, no signal at all, the port check still runs
refuses() {
  printf '%b' "$1" >"${PIDFILE}"
  STUB_TAKEN="3000" run bash "${SCRIPT}" "${PIDFILE}" 8000 3000
  [ "${status}" -eq 1 ]
  [ "$(grep -c '::warning title=Stop the stack::' <<<"${output}")" -eq 1 ]
  [[ "${output}" == *"::error title=Stop the stack::still listening after the stop: 3000"* ]]
  [ ! -s "${KILL_LOG}" ]
}

@test "an empty pid file: a warning, no signal" {
  refuses ''
}

@test "a pid file holding 0 (the step's own group): a warning, no signal" {
  refuses '0\n'
}

@test "a pid file holding 1 (every process the user may signal): a warning, no signal" {
  refuses '1\n'
}

@test "a pid file holding text: a warning, no signal" {
  refuses 'abc\n'
}

@test "a pid file holding a negative number: a warning, no signal" {
  refuses '-5\n'
}

@test "a pid file holding two words: a warning, no signal" {
  refuses '12 34\n'
}

@test "a pid file holding two lines: a warning, no signal" {
  refuses '12\n34\n'
}

@test "a PID that is alive but leads no group (a child of this shell): a warning, no signal, the child lives" {
  sleep 30 &
  BYSTANDER=$!
  echo "${BYSTANDER}" >"${PIDFILE}"
  STUB_TAKEN="" run bash "${SCRIPT}" "${PIDFILE}" 8000
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"::warning title=Stop the stack::PID ${BYSTANDER} is not the leader of its own process group; no signal sent"* ]]
  [ ! -s "${KILL_LOG}" ]
  kill -0 "${BYSTANDER}"
}

@test "a PID that no longer exists: no signal, no warning" {
  sleep 0.1 &
  gone=$!
  wait "${gone}"
  echo "${gone}" >"${PIDFILE}"
  run bash "${SCRIPT}" "${PIDFILE}" 8000
  [ "${status}" -eq 0 ]
  [[ "${output}" != *"::warning"* ]]
  [ ! -s "${KILL_LOG}" ]
}

@test "the leader went away and its PID was reused during the wait: no group kill, a warning" {
  start_stack 'trap "" TERM; sleep 30 & wait'
  pid="$(cat "${PIDFILE}")"
  sleep 1
  # ps tells the truth once (the first check), then reports a group of another PID, as a reused PID would
  stub ps 'n="$BATS_TEST_TMPDIR/ps.count"; c=$(cat "$n" 2>/dev/null || echo 0); echo $((c + 1)) > "$n"; if (( c == 0 )); then echo "'"${pid}"'"; else echo 1; fi'
  export BATS_TEST_TMPDIR
  STOP_STACK_WAIT_SECONDS=1 run bash "${SCRIPT}" "${PIDFILE}" 8000
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"::warning title=Stop the stack::PID ${pid} no longer leads its own process group; no group kill sent"* ]]
  run grep -c -- '-KILL' "${KILL_LOG}"
  [ "${output}" = "0" ]
}
