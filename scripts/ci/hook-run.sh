#!/usr/bin/env bash
# hook-run.sh TOOL CMD... — run a git hook command with the repo's own tools first on PATH.
#
# Every hook calls the tool the CI jobs use (the project venv, or .tools from mise.toml and tools/pins.tsv), so a
# version lives in one place. When TOOL is missing this says how to get it instead of a bare
# "command not found". A TOOL without a command is misuse (exit 2: a hook that runs nothing must not be green);
# a missing TOOL exits 127.
set -Eeuo pipefail

(($# >= 2)) || {
  echo "usage: hook-run.sh TOOL CMD..." >&2
  exit 2
}

top="$(git rev-parse --show-toplevel)" || exit 1 # git says why; an empty top would make cd "" succeed on bash before 5.3
cd "$top"
PATH="$PWD/.venv/bin:$PWD/.tools/bin:$PATH"
# pnpm's state file (its update check) under .tools, never under $HOME (as the Makefile runs it).
XDG_STATE_HOME="$PWD/.tools/pnpm/state"
export PATH XDG_STATE_HOME

tool="$1"
shift
if ! command -v "$tool" >/dev/null 2>&1; then
  case "$tool" in
    ruff) hint="make python-install-dev" ;;
    pnpm) hint="scripts/tools.sh install node pnpm, then pnpm --dir frontend install --frozen-lockfile" ;;
    *) hint="scripts/tools.sh install $tool" ;;
  esac
  echo "hook: $tool not found; run: $hint" >&2
  exit 127
fi
exec "$@"
