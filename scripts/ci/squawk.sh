#!/usr/bin/env bash
# squawk.sh — lint the migrations' PostgreSQL SQL with the pinned squawk (blocking; backs the backend lint job).
#
#   scripts/ci/squawk.sh            render `alembic upgrade --sql` for PostgreSQL (offline: no database), base to
#                                   0001 and 0001 to head, and lint both
#   scripts/ci/squawk.sh FILE...    lint these SQL files instead (the tests use this)
#   scripts/ci/squawk.sh -h | --help   print the usage
#
# The rules are squawk's defaults (.squawk.toml sets the PostgreSQL version); the one exception is scoped below. Install the pinned
# binary with `scripts/tools.sh install squawk`.
#
# squawk exits 0 on an empty file and on no file, so this script checks first: a FILE must exist and hold something, and
# each rendered range must hold a statement on alembic_version (Alembic writes one into every range). Both ranges are
# linted even when the first has findings; the exit code is the first one that is not 0.
#
# Exit codes: 0 clean, 1 findings or a check that could not run, 2 misuse, 127 a missing tool; squawk's own code is kept.
set -Eeuo pipefail
set -o errtrace

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=/dev/null
source "${root}/scripts/lib/common.sh"
trap 'lib_err_trap "squawk" "${LINENO}" "${BASH_COMMAND}" "$?"' ERR
export PATH="${root}/.venv/bin:${root}/.tools/bin:${PATH}"

usage() {
  cat <<'USAGE'
Usage: squawk.sh [FILE...]

With no argument: render the migrations' PostgreSQL SQL offline (base to 0001, 0001 to head) and lint both ranges.
With files: lint these SQL files. The rules are squawk's defaults (.squawk.toml).
USAGE
}

case "${1:-}" in
  -h | --help)
    usage; exit 0
    ;;
esac
for f in "$@"; do
  if [[ "${f}" == -* ]]; then
    fail "squawk.sh takes SQL files, not the option ${f}"
    usage >&2
    exit 2
  fi
done
need_tool squawk

if (($# > 0)); then
  for f in "$@"; do
    if [[ ! -f "${f}" ]]; then
      fail "squawk: ${f} does not exist"
      exit 1
    fi
    if [[ ! -s "${f}" ]]; then
      fail "squawk: ${f} is empty; squawk would pass it without checking anything"
      exit 1
    fi
  done
  status=0
  squawk --config "${root}/.squawk.toml" "$@" || status=$?
  exit "${status}"
fi

need_tool python
tmp="$(mktemp -d)"
exit_hook_add rm -rf "${tmp}"
cd "${root}"
# The two ranges are rendered offline: only the dialect matters, the PostgreSQL URL has no host and is never
# connected to. The alembic output buffer keeps Alembic's log lines out of the SQL. SQUAWK_SCRIPT_LOCATION
# points at another script directory (the tests add a revision to a copy).
python - "${tmp}" <<'PY'
import io
import os
import sys

from alembic import command
from alembic.config import Config
from alembic.script import ScriptDirectory

LEGACY = "0001"  # the revision with the documented exception (see .squawk.toml)

cfg = Config("alembic.ini")
cfg.set_main_option("sqlalchemy.url", "postgresql+asyncpg://")
if os.environ.get("SQUAWK_SCRIPT_LOCATION"):
    cfg.set_main_option("script_location", os.environ["SQUAWK_SCRIPT_LOCATION"])
head = ScriptDirectory.from_config(cfg).get_current_head()
ranges = [("legacy", f"base:{LEGACY}")]
if head != LEGACY:
    ranges.append(("current", f"{LEGACY}:head"))
for name, rng in ranges:
    cfg.output_buffer = io.StringIO()
    command.upgrade(cfg, rng, sql=True)
    with open(os.path.join(sys.argv[1], f"{name}.sql"), "w", encoding="utf-8") as out:
        out.write(cfg.output_buffer.getvalue())
PY
# Each range must hold a statement on alembic_version: an empty or wrong render would lint nothing.
has_version_row() {
  grep -Eiq '^[[:space:]]*(INSERT INTO|UPDATE|CREATE TABLE)[[:space:]]+alembic_version' "$1" 2>/dev/null
}
if ! has_version_row "${tmp}/legacy.sql"; then
  fail "squawk: the legacy range (base to 0001) has no statement on alembic_version; the render is empty or wrong"
  exit 1
fi
if [[ -f "${tmp}/current.sql" ]]; then
  if ! has_version_row "${tmp}/current.sql"; then
    fail "squawk: the current range (0001 to head) has no statement on alembic_version; the render is empty or wrong"
    exit 1
  fi
else
  echo "squawk: head is 0001, so there is one range (base to 0001)"
fi
echo "squawk: linting the offline PostgreSQL SQL (base to head)"
# prefer-text-field is excluded for revision 0001 only (.squawk.toml says why); every later revision gets the defaults.
status=0
squawk --config "${root}/.squawk.toml" --exclude prefer-text-field "${tmp}/legacy.sql" || status=$?
if [[ -f "${tmp}/current.sql" ]]; then
  rc=0
  squawk --config "${root}/.squawk.toml" "${tmp}/current.sql" || rc=$?
  if ((status == 0)); then status=${rc}; fi
fi
exit "${status}"
