#!/usr/bin/env bash
# prod-environment-gate.sh — may deploy-prod start? GitHub creates a missing environment when a job names it,
# with no reviewer and no tag rule, and a repository set up before 5.0 has its protection on the environment
# production. So a job that names no environment runs this first, and the deploy needs it.
#
# Usage: scripts/ci/prod-environment-gate.sh
#        scripts/ci/prod-environment-gate.sh -h|--help
# Env: GITHUB_REPOSITORY (owner/name, set by the runner) GH_TOKEN (read by gh; the job's token with actions: read)
# Reads the environments prod and production of GITHUB_REPOSITORY; changes nothing. It stops when prod is missing, when
# production has required reviewers and prod has none, when production has a branch or tag policy and prod has
# none, and on every answer it cannot read. A prod without reviewers, with no production that has them, is a
# warning (a private repository on a plan without reviewers).
# Exit codes: 0 the deploy may start; 1 it may not; 2 an argument or a missing variable.
set -Eeuo pipefail
set -o errtrace

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=/dev/null
source "${REPO_ROOT}/scripts/lib/common.sh"
trap 'lib_err_trap "prod-environment-gate" "${LINENO}" "${BASH_COMMAND}" "$?"' ERR

usage() { sed -n '2,/^[^#]/{/^#/s/^# \{0,1\}//p}' "${BASH_SOURCE[0]}"; }
case "${1:-}" in -h | --help)
  usage; exit 0
  ;;
esac
[[ $# -eq 0 ]] || {
  usage >&2; exit 2
}
[[ "${GITHUB_REPOSITORY:-}" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || LIB_EXIT=2 die "GITHUB_REPOSITORY must be owner/name"
need_cmd gh
need_cmd jq

GUIDE="wiki/upgrade-to-v5.md"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

# environment NAME — prints "missing", or "<reviewers> <policy>" (each yes or no); stops on any other answer.
environment() {
  local body rc=0
  body="$(gh api "repos/${GITHUB_REPOSITORY}/environments/$1" 2>"${WORK}/err")" || rc=$?
  if ((rc != 0)); then
    if grep -q 'HTTP 404' "${WORK}/err"; then
      echo missing
      return 0
    fi
    cat "${WORK}/err" >&2
    die "cannot read the environment $1 (gh exit ${rc}), so it is not known to be protected. The job's token needs actions: read."
  fi
  jq -er 'if type == "object" and (.protection_rules | type) == "array" then
      (if any(.protection_rules[]; .type == "required_reviewers") then "yes" else "no" end) + " " +
      (if .deployment_branch_policy == null then "no" else "yes" end)
    else empty end' <<<"${body}" 2>/dev/null ||
    die "cannot read the answer about the environment $1, so it is not known to be protected"
}

prod="$(environment prod)" || exit 1
old="$(environment production)" || exit 1
[[ "${prod}" != missing ]] ||
  die "the GitHub environment prod does not exist. Create it first with scripts/github-settings.sh: see ${GUIDE}"
read -r reviewers policy <<<"${prod}"
old_reviewers=no old_policy=no
[[ "${old}" == missing ]] || read -r old_reviewers old_policy <<<"${old}"
[[ "${reviewers}" == yes || "${old_reviewers}" == no ]] ||
  die "production had reviewers, prod has none. Set them with scripts/github-settings.sh: see ${GUIDE}"
[[ "${policy}" == yes || "${old_policy}" == no ]] ||
  die "production had a branch or tag policy, prod has none. Set it with scripts/github-settings.sh: see ${GUIDE}"
[[ "${reviewers}" == yes ]] ||
  echo "::warning::the environment prod has no required reviewers: nobody approves this deploy (see ${GUIDE})"
echo "The environment prod may be deployed to."
