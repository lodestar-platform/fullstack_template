#!/usr/bin/env bash
# shared-ci-from-base.sh — on a pull request, .github/shared-ci.txt counts from the base, not from the change.
#
# That file names the one repository whose workflows the hardening lint and the nested-actions check take by tag. This
# puts the base's version (HEAD^1 of the merge commit, as scripts/ci/oasdiff.sh reads the base) in the checkout, as a
# plain file, before those checks run; without one there it removes the file, so nothing is accepted by tag. A notice
# says when the two differ: the change counts after its merge. On any other event nothing changes. Run it from the
# repository root; the checkout needs fetch-depth 2.
#
# Usage: scripts/ci/shared-ci-from-base.sh [-h|--help]
# Env:   EVENT_NAME   required: the workflow's event.
# Exit codes: 0 done; 1 the base cannot be read, the base's entry or .github is not what it should be, or git failed;
# 2 wrong use, no EVENT_NAME, or HEAD is not a merge commit; 127 git is missing.
set -Eeuo pipefail
set -o errtrace

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=scripts/lib/common.sh
source "${REPO_ROOT}/scripts/lib/common.sh"
trap 'lib_err_trap "shared-ci-from-base" "${LINENO}" "${BASH_COMMAND}" "$?"' ERR

usage() { sed -n '2,/^[^#]/{/^#/s/^# \{0,1\}//p}' "${BASH_SOURCE[0]}"; }
say() { echo "shared-ci-from-base: $*"; }
case "${1:-}" in
  -h | --help)
    usage; exit 0
    ;;
esac
(($# == 0)) || {
  fail "shared-ci-from-base.sh takes no argument"
  usage >&2
  exit 2
}
[[ -n "${EVENT_NAME:-}" ]] || {
  fail "shared-ci-from-base: EVENT_NAME is not set"
  exit 2
}
file=".github/shared-ci.txt"
if [[ "${EVENT_NAME}" != pull_request* ]]; then
  say "the checkout's ${file} counts (event: ${EVENT_NAME})"
  exit 0
fi
need_tool git
git rev-parse --verify --quiet 'HEAD^2' >/dev/null || {
  fail "shared-ci-from-base: HEAD is not a merge commit (expected the pull request's merge commit with fetch-depth 2)"
  exit 2
}
[[ ! -L .github ]] || {
  fail "shared-ci-from-base: .github is a link"
  exit 1
}
# ls-tree: no output means "not in the base"; a failure means the base cannot be read, and that is never "none".
entry="$(git ls-tree 'HEAD^1' -- "${file}")" || {
  fail "shared-ci-from-base: git cannot read the base tree"
  exit 1
}
differs="::notice file=${file}::${file} differs from the base's: this run uses the base's; the change counts after its merge"
if [[ -z "${entry}" ]]; then
  if [[ -e "${file}" || -L "${file}" ]]; then
    echo "${differs}"
    rm -f -- "${file}"
  fi
  say "the base has no ${file}: no shared CI is accepted"
  exit 0
fi
[[ "${entry}" == "100644 blob "* || "${entry}" == "100755 blob "* ]] || {
  fail "shared-ci-from-base: ${file} of the base is not a regular file"
  exit 1
}
tmp="$(mktemp)"
exit_hook_add rm -f "${tmp}"
git cat-file blob "HEAD^1:${file}" >"${tmp}" || {
  fail "shared-ci-from-base: git cannot read the base's ${file}"
  exit 1
}
[[ ! -L "${file}" && -f "${file}" ]] && cmp -s -- "${tmp}" "${file}" || echo "${differs}"
rm -f -- "${file}"
mkdir -p .github
cp -- "${tmp}" "${file}"
say "${file} is the base's"
