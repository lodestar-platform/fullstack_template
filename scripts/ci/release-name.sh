#!/usr/bin/env bash
# release-name.sh [TREE] — the release name of this run: the variable SERVICE_NAME when it is set (in the
# workflows: the repository variable), else the name in project.yaml. Printed, and appended as SERVICE_NAME=<name>
# to the file GITHUB_ENV names, when set. A workflow's env cannot read a file, so each job that needs the name
# runs this after its checkout.
#
# Usage: scripts/ci/release-name.sh [TREE]
#        scripts/ci/release-name.sh -h|--help
#   TREE  another checkout whose project.yaml is read instead, when it has one (the live-drift job: the
#         deployed commit; an older commit has none)
# A name from the file must contain the chart's name, the chart of the same tree (lib_release_from_project).
# The variable is what runs today, so it is refused only when it cannot work: not a DNS label, or longer than
# Helm's 53. Past 41 characters, or starting with a digit, it goes on with a ::warning::.
# Exit codes: 0 done; 2 too many arguments, a project.yaml that is refused, or a variable that cannot work.
set -Eeuo pipefail
set -o errtrace

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=/dev/null
source "${REPO_ROOT}/scripts/lib/common.sh"
trap 'lib_err_trap "release-name" "${LINENO}" "${BASH_COMMAND}" "$?"' ERR

usage() { sed -n '2,/^[^#]/{/^#/s/^# \{0,1\}//p}' "${BASH_SOURCE[0]}"; }
case "${1:-}" in -h | --help)
  usage; exit 0
  ;;
esac
[[ $# -le 1 ]] || {
  usage >&2; exit 2
}

: "${LIB_CHART_DIR?set by lib/common.sh}"
name="${SERVICE_NAME:-}"
if [[ -n "${name}" ]]; then
  # The value is never printed.
  [[ "${name}" =~ ^[a-z0-9]([-a-z0-9]{0,51}[a-z0-9])?$ ]] ||
    LIB_EXIT=2 die "the variable SERVICE_NAME is not a release name: lowercase letters, digits and -, not starting or ending with -, at most 53 characters (Helm's limit)"
  if ((${#name} > 41)); then
    echo "::warning::the variable SERVICE_NAME is longer than 41 characters: <name>-postgresql names a StatefulSet, which may have 52, so a release with the in-cluster database fails" >&2
  fi
  if [[ "${name}" == [0-9]* ]]; then
    echo "::warning::the variable SERVICE_NAME does not start with a letter: a Service named <name>-backend is refused unless fullnameOverride names the objects" >&2
  fi
else
  tree="${REPO_ROOT}"
  if [[ -n "${1:-}" && -f "$1/project.yaml" ]]; then tree="$1"; fi
  name="$(lib_release_from_project "${tree}/project.yaml" "${tree}/charts/${LIB_CHART_DIR##*/}")" || exit 2
fi
if [[ -n "${GITHUB_ENV:-}" ]]; then printf 'SERVICE_NAME=%s\n' "${name}" >>"${GITHUB_ENV}"; fi
printf '%s\n' "${name}"
