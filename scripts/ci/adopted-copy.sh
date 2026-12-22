#!/usr/bin/env bash
# adopted-copy.sh DEST — copy this working tree to DEST (an empty or missing directory) and adopt it the way an
# adopter does: infra/adapt/adopt.sh with a test identity and every optional value set. The copy is a git
# repository with two commits, the template and the adoption, so a test can diff the two.
#
# Usage: scripts/ci/adopted-copy.sh [-h|--help] DEST
#
# Run from the repo root. Used by tests/scripts/adopt-e2e.bats and the CI job that runs the copy's own suites.
# The two commits and the git init do not read the user's git settings: no signing, no hooks, no init
# template, and the author and committer are adopted-copy <adopted-copy@example.test>.
# The git calls on the copy ignore the caller's git setup too: GIT_DIR and the like (a git hook sets them), the
# user's and the system's config, and the user's ignore file. The source repository is only read.
# Stdout: the last line is `adopted-copy: DEST` (CI reads it). Everything else, adopt.sh's output too,
# goes to stderr.
# After a failure the half-made copy stays at DEST for reading; the next run needs an empty folder.
# Exit codes: 0 done; 1 the copy or the adoption failed, or DEST cannot be read; 2 no or a wrong
# argument, no ruff or helm, or DEST not empty; 127 a missing tool. A failed copy or git call is 1 with its
# reason (not tar's 2 or git's 128); a failed adopt.sh keeps its own code.
set -Eeuo pipefail
set -o errtrace

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=/dev/null
source "${REPO_ROOT}/scripts/lib/common.sh"
trap 'lib_err_trap "adopted-copy" "${LINENO}" "${BASH_COMMAND}" "$?"' ERR

# The library's fail only reports: every use below is followed by its own exit.
usage() { sed -n '2,/^[^#]/{/^#/s/^# \{0,1\}//p}' "${BASH_SOURCE[0]}"; }
case "${1:-}" in -h | --help)
  usage; exit 0
  ;;
esac
if [[ $# -ne 1 || -z "$1" ]]; then
  usage >&2
  fail "usage: scripts/ci/adopted-copy.sh DEST (one destination)"
  exit 2
fi
dest="$1"
need_tool git tar
# The adoption must leave a copy that passes its own lint and chart tests, so it needs the tools that
# sort and format the Python and render the chart's snapshots; without them adopt.sh only prints a note.
ruff="${RUFF:-${PWD}/.venv/bin/ruff}"
[[ -x "${ruff}" ]] || {
  echo "adopted-copy: no ruff at ${ruff} (install this tree's backend: .tools/bin/uv sync --locked)" >&2; exit 2
}
[[ -x .tools/bin/helm && -d .tools/helm-plugins ]] ||
  {
    echo "adopted-copy: no pinned helm and plugin (scripts/tools.sh install helm4 helm-unittest)" >&2; exit 2
  }

if [[ -e "${dest}" ]]; then
  # A folder that cannot be listed must not read as an empty one.
  listing="$(ls -A "${dest}")" || {
    fail "adopted-copy: cannot read ${dest}"; exit 1
  }
  [[ -z "${listing}" ]] || {
    echo "adopted-copy: ${dest} is not empty" >&2; exit 2
  }
fi
mkdir -p "${dest}"
dest="$(cd "${dest}" && pwd)"
# From here a failure leaves a half-made copy; say so (the hook runs on every exit, in a subshell).
finished=false
# shellcheck disable=SC2329 # run by the exit hook
half_made() {
  [[ "${finished}" == true ]] ||
    echo "adopted-copy: the copy is unfinished and stays at ${dest} for reading; the next run needs an empty folder" >&2
}
exit_hook_add half_made
# TERM and HUP: the library traps them, and bash runs a trap only after the foreground child (adopt.sh) ends.
# The default action ends this script at once, still runs the exit hook, and the caller sees 143 or 129.
trap - TERM HUP

# Git on the copy: no variable of a calling git, no user or system config, no ignore file, no hooks, no
# signing. The source repository is read with the same variables unset, never written.
GIT_UNSET=(-u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE -u GIT_COMMON_DIR -u GIT_OBJECT_DIRECTORY)
src_git() { env "${GIT_UNSET[@]}" git "$@"; }
copy_git() {
  env "${GIT_UNSET[@]}" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 git -C "${dest}" \
    -c core.excludesFile=/dev/null -c commit.gpgsign=false -c core.hooksPath=/dev/null "$@"
}
copy_git_step() { copy_git "$@" || {
  fail "adopted-copy: git $1 failed in ${dest}"; exit 1
}; }

# The working tree as a fresh clone would see it: tracked plus untracked-not-ignored files that exist
# (a tracked file deleted here is left out). tar keeps modes and links, and runs on GNU and BSD alike.
{
  src_git ls-files -z --cached --others --exclude-standard |
    while IFS= read -r -d '' f; do if [[ -f "${f}" || -L "${f}" ]]; then printf '%s\0' "${f}"; fi; done |
    tar -cf - --null -T - | tar -xpf - -C "${dest}"
} || {
  fail "adopted-copy: copying the tree into ${dest} failed (is the folder writable?)"; exit 1
}

# --allow-empty: adopting a copy that is already adopted changes nothing.
# The identity is in the environment, so a user's GIT_AUTHOR_* variables change nothing.
commit() {
  GIT_AUTHOR_NAME=adopted-copy GIT_AUTHOR_EMAIL=adopted-copy@example.test \
    GIT_COMMITTER_NAME=adopted-copy GIT_COMMITTER_EMAIL=adopted-copy@example.test \
    copy_git_step commit -q --no-verify --allow-empty -m "$1"
}
copy_git_step init -q -b main --template=
copy_git_step add -A
commit template

# The pinned tools: the adoption renders the chart's snapshots with them. A link is not a directory, so
# .gitignore's /.tools/ misses it; the copy's own exclude file keeps it out.
ln -sfn "${PWD}/.tools" "${dest}/.tools"
mkdir -p "${dest}/.git/info" # git init ran without a template, so it made no info/
echo /.tools >>"${dest}/.git/info/exclude"
# The test identity, defined here only. The config stays in the copy's .adapt-backup/ (ignored), so a test
# can read the name from it and run the adoption again.
conf="${dest}/.adapt-backup/adopt.conf"
mkdir -p "${dest}/.adapt-backup"
printf '%s\n' 'SERVICE_NAME="acme_orders"' 'DOMAIN="acme.example.test"' 'REGISTRY="ghcr.io/acme/orders"' \
  'REPOSITORY="acme/orders"' 'CODEOWNER="@acme/core"' >"${conf}"
# This tree's ruff formats the copy, which has no backend installed yet.
(cd "${dest}" && RUFF="${ruff}" ADOPT_CONF="${conf}" ADAPT_ROOT="${dest}" bash infra/adapt/adopt.sh) >&2
copy_git_step add -A
commit adopted
finished=true
echo "adopted-copy: ${dest}"
