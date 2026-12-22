#!/usr/bin/env bash
# chart-predates-bootstrap.sh — does a chart still render its namespaces or the app's Role and
# RoleBinding itself (the model before the admin bootstrap)? Decided from the chart's own render
# (its values.yaml and, when present, its values.local.yaml), never from a commit id. The kind job asks
# it about a pull request's base chart: such a base is installed as cluster admin, its own model, and
# then moved with scripts/migrate-to-bootstrap.sh.
#
# Usage: chart-predates-bootstrap.sh <chart-dir> [helm template args...]
# Exit codes: 0 it predates the bootstrap; 1 it does not; 2 it cannot tell (misuse, no helm, the chart does
# not render, the render holds no `kind:` line, any other failure). kind-deploy.sh reads these three
# answers and treats everything but 0 and 1 as an error, so no other failure code leaves this script (not 127,
# not an error trap's code). The one exception is a signal: INT, TERM and HUP end it with 130, 143 and 129
# through the shared library. Needs helm.
# A `kind:` line counts with single or double quotes, a trailing comment and CRLF line ends.
set -Eeuo pipefail
# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"
# An unexpected failure is "cannot tell" (2), never 0 or 1.
trap 'lib_err_trap "chart-predates-bootstrap" "${LINENO}" "${BASH_COMMAND}" "$?"; exit 2' ERR

usage() { echo "usage: chart-predates-bootstrap.sh <chart-dir> [helm args...]"; }
case "${1:-}" in -h | --help)
  usage; exit 0
  ;;
esac
[[ $# -ge 1 && -f "$1/Chart.yaml" ]] || {
  usage >&2; exit 2
}
chart="$1"; shift
command -v helm >/dev/null 2>&1 || {
  echo "chart-predates-bootstrap: helm is not installed (run make tools)" >&2; exit 2
}

work="$(mktemp -d)"
exit_hook_add rm -rf "${work}"
args=()
[[ ! -f "${chart}/values.local.yaml" ]] || args+=(-f "${chart}/values.local.yaml")
# helm's warnings stay out of the render: only its stdout is read.
if ! helm template probe "${chart}" -n probe "${args[@]}" "$@" >"${work}/render" 2>"${work}/err"; then
  cat "${work}/err" >&2
  exit 2
fi
tr -d '\r' <"${work}/render" >"${work}/clean"
rc=0
grep -Eq '^kind:' "${work}/clean" || rc=$?
if ((rc != 0)); then
  echo "chart-predates-bootstrap: the render of ${chart} holds no kind: line; cannot tell" >&2
  exit 2
fi
rc=0
grep -Eq "^kind:[[:space:]]*[\"']?(Namespace|Role|RoleBinding)[\"']?[[:space:]]*(#.*)?\$" "${work}/clean" || rc=$?
if ((rc > 1)); then
  exit 2
elif ((rc == 0)); then
  echo "${chart} predates the bootstrap: it renders Namespace, Role or RoleBinding objects"
  exit 0
fi
echo "${chart} renders no Namespace, Role or RoleBinding"
exit 1
