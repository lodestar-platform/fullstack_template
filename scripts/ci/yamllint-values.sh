#!/usr/bin/env bash
# yamllint-values.sh — yamllint the chart's values files with the config `ct lint` uses in CI
# (.github/ct-lintconf.yaml), so prek and the chart job read one file.
#
# Usage: scripts/ci/yamllint-values.sh [-h|--help]. Works from any folder: it lints the values files
# git tracks in the repository this script is in. Needs yamllint (scripts/tools.sh install yamllint).
# Exit codes: 0 clean; 1 a finding, git failed, or no values file is tracked; 2 an argument; 127 yamllint is missing.
set -Eeuo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=scripts/lib/common.sh
source "${REPO_ROOT}/scripts/lib/common.sh"
trap 'lib_err_trap "yamllint-values" "${LINENO}" "${BASH_COMMAND}" "$?"' ERR

case "${1:-}" in
  "") ;;
  -h | --help)
    sed -n '2,/^set -/p' "${BASH_SOURCE[0]}" | sed -e '/^set -/d' -e 's/^# \{0,1\}//'; exit 0
    ;;
  *)
    fail "unknown argument: $1; run scripts/ci/yamllint-values.sh --help"; exit 2
    ;;
esac

need_tool yamllint
tracked="$(git -C "${REPO_ROOT}" ls-files 'charts/*/values*.yaml')" || die "yamllint-values: git ls-files failed in ${REPO_ROOT}"
[[ -n "${tracked}" ]] || die "yamllint-values: no chart values file is tracked (charts/*/values*.yaml)"
mapfile -t files <<<"${tracked}"
cd "${REPO_ROOT}"
yamllint -c .github/ct-lintconf.yaml "${files[@]}"
