#!/usr/bin/env bash
# hook-run.sh TOOL CMD... — run a git hook command with the repo's own tools first on PATH.
#
# Every hook calls the tool the CI jobs use (the project venv, or .tools from mise.toml and tools/pins.tsv), so a
# version lives in one place. When TOOL is missing this says how to get it instead of a bare
# shell error. A TOOL without a command is misuse (exit 2: a hook that runs nothing must not be green);
# a missing TOOL exits 127.
#
# Usage: hook-run.sh TOOL CMD...   (-h or --help as the only argument prints this text)
# Exit codes: 0 or the command's own status (it runs by exec in the end); 1 git cannot name the repository root;
# 2 TOOL has no command; 127 TOOL is missing.
set -Eeuo pipefail

case "${1:-}" in
  -h | --help) [[ $# -eq 1 ]] && {
    sed -n '2,/^set -/p' "${BASH_SOURCE[0]}" | sed -e '/^set -/d' -e 's/^# \{0,1\}//'; exit 0
  } ;;
esac
(($# >= 2)) || {
  echo "usage: hook-run.sh TOOL CMD..." >&2
  exit 2
}

top="$(git rev-parse --show-toplevel)" || exit 1 # git says why; an empty top would make cd "" succeed on bash before 5.3
cd "${top}"
PATH="${PWD}/.venv/bin:${PWD}/.tools/bin:${PATH}"
# pnpm's state file (its update check) under .tools, never under $HOME (as the Makefile runs it).
XDG_STATE_HOME="${PWD}/.tools/pnpm/state"
export PATH XDG_STATE_HOME

tool="$1"
shift
if ! command -v "${tool}" >/dev/null 2>&1; then
  case "${tool}" in
    ruff) hint="make python-install-dev" ;;
    pnpm) hint="scripts/tools.sh install node pnpm, then pnpm --dir frontend-nextjs install --frozen-lockfile" ;;
    *) hint="scripts/tools.sh install ${tool}" ;;
  esac
  echo "hook: ${tool} not found; run: ${hint}" >&2
  exit 127
fi
exec "$@"
