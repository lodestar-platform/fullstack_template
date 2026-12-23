#!/usr/bin/env bash
# stop-stack.sh: stop the stack a live job started, then check that no port of it is still taken.
# Usage: scripts/ci/stop-stack.sh PIDFILE [PORT...]
#        scripts/ci/stop-stack.sh --help
# PIDFILE holds the PID of the entrypoint, which the job started with setsid (its own process group). The script
# sends it TERM and waits for it to end; if it outlives the wait, the script kills its whole process group and
# prints a ::warning annotation. A missing PIDFILE is no error (the start step may have failed before it was written).
# It signals only a live process group leader it was given: a file that does not hold one whole number of 2 or more
# (empty, 0, 1, text, a minus sign, several words or lines), or a PID that is not the leader of its own group (a
# reused PID, a child), gets a ::warning and no signal at all. The group kill checks the leader again just before.
# Then it fails with an ::error annotation if any PORT still listens on this host.
# Environment: STOP_STACK_WAIT_SECONDS (seconds to wait for the entrypoint, default 60);
#              STOP_STACK_KILL (the command that sends signals, default the shell's kill; a test points it at a logger)
# Exit codes: 0 stopped and every port free, 1 a port is still taken, 2 wrong arguments, 127 a tool is missing
set -Eeuo pipefail
# shellcheck source=scripts/lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"

usage() {
  cat <<'EOS'
stop-stack.sh: stop the stack a live job started, then check that no port of it is still taken.

Usage: scripts/ci/stop-stack.sh PIDFILE [PORT...]
       scripts/ci/stop-stack.sh --help

  PIDFILE   file with the PID of the entrypoint (started with setsid); a missing file is no error
  PORT      a port that must not listen after the stop
  --help    this text

It refuses to signal anything but a live process group leader: a pid file that is not one whole number of 2 or more,
or a PID that leads no group of its own, gets a warning and no signal.

Environment: STOP_STACK_WAIT_SECONDS, seconds to wait for the entrypoint (default 60)
EOS
}

parse_common_flags "$@"
set -- "${LIB_ARGS[@]+"${LIB_ARGS[@]}"}"
[[ $# -ge 1 ]] || {
  usage >&2; exit 2
}
pidfile="$1"
shift
for port in "$@"; do
  [[ "${port}" =~ ^[0-9]+$ ]] || {
    usage >&2; exit 2
  }
done
wait_seconds="${STOP_STACK_WAIT_SECONDS:-60}"
[[ "${wait_seconds}" =~ ^[0-9]+$ ]] || {
  usage >&2; exit 2
}
need_tool ss ps
kill_cmd="${STOP_STACK_KILL:-kill}"

warn_stop() { echo "::warning title=Stop the stack::$1"; }

# leads_group PID: 0 when PID leads its own process group, 1 when it does not exist, 2 when it exists but leads none
leads_group() {
  local pgid
  pgid="$(ps -o pgid= -p "$1" 2>/dev/null || true)"
  pgid="${pgid//[[:space:]]/}"
  [[ -n "${pgid}" ]] || return 1
  [[ "${pgid}" == "$1" ]] || return 2
}

if [[ -f "${pidfile}" ]]; then
  pid="$(<"${pidfile}")"
  if [[ ! "${pid}" =~ ^[0-9]{1,10}$ ]]; then
    warn_stop "the pid file does not hold one whole number; no signal sent"
  elif ((10#${pid} < 2)); then
    warn_stop "the pid file holds ${pid}, which is no entrypoint; no signal sent"
  else
    pid=$((10#${pid}))
    rc=0
    leads_group "${pid}" || rc=$?
    if ((rc == 2)); then
      warn_stop "PID ${pid} is not the leader of its own process group; no signal sent"
    elif ((rc == 0)); then
      "${kill_cmd}" "${pid}" 2>/dev/null || true
      for ((i = 0; i < wait_seconds; i++)); do
        "${kill_cmd}" -0 "${pid}" 2>/dev/null || break
        sleep 1
      done
      if "${kill_cmd}" -0 "${pid}" 2>/dev/null; then
        rc=0
        leads_group "${pid}" || rc=$?
        if ((rc == 0)); then
          warn_stop "the entrypoint (PID ${pid}) outlived its stop; killing its process group"
          "${kill_cmd}" -KILL -- "-${pid}" 2>/dev/null || true
          sleep 2
        else
          warn_stop "PID ${pid} no longer leads its own process group; no group kill sent"
        fi
      fi
    fi
  fi
fi

busy=""
for port in "$@"; do
  [[ -z "$(ss -Htln "sport = :${port}")" ]] || busy+=" ${port}"
done
if [[ -n "${busy}" ]]; then
  echo "::error title=Stop the stack::still listening after the stop:${busy}"
  exit 1
fi
