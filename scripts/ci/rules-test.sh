#!/usr/bin/env bash
# rules-test.sh — check the chart's alert and recording rules with the pinned promtool, offline.
#
# Renders the chart with the rules on in both monitoring flavours (prometheus-operator: the
# PrometheusRule; gmp: the Rules and the ClusterRules), extracts every spec.groups into one Prometheus
# rule file per flavour and runs `promtool check rules` on it. Then runs `promtool test rules` on each
# unit-test file in <chart>/tests/rules (*.test.yaml, whose rule_files is `rules.yaml`) once per
# flavour, against that flavour's file, and those in <chart>/tests/rules/<flavour> against that
# flavour's alone (a series layout only one flavour sees). The render is release `svc` in namespace `app`, which the
# test files' series use, with the certificate alerts (off by default) on.
#
# Usage: scripts/ci/rules-test.sh [-h|--help]. Needs helm, promtool and yq:
# scripts/tools.sh install helm4 promtool yq. Env: CHART (default charts/app).
# Exit codes: 0 both flavours pass; 1 a render failed, holds no rule group, or there is no unit test file;
# promtool's own status when it fails; 2 an argument; 127 a tool is missing.
set -Eeuo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=scripts/lib/common.sh
source "${REPO_ROOT}/scripts/lib/common.sh"
trap 'lib_err_trap "rules-test" "${LINENO}" "${BASH_COMMAND}" "$?"' ERR

case "${1:-}" in
  "") ;;
  -h | --help)
    sed -n '2,/^set -/p' "${BASH_SOURCE[0]}" | sed -e '/^set -/d' -e 's/^# \{0,1\}//'; exit 0
    ;;
  *)
    fail "unknown argument: $1; run scripts/ci/rules-test.sh --help"; exit 2
    ;;
esac

CHART="${CHART:-${REPO_ROOT}/charts/app}"
WORK="$(mktemp -d)"
exit_hook_add rm -rf "${WORK}"

need_tool helm promtool yq
shopt -s nullglob
tests=("${CHART}"/tests/rules/*.test.yaml)
((${#tests[@]})) || die "rules-test: no rule unit tests in ${CHART}/tests/rules"

# extract FLAVOUR KINDS HELM-ARGS...: render, keep the spec.groups of the KINDS (a yq condition on .kind).
extract() {
  local flavour="$1" kinds="$2" dir="${WORK}/$1"
  shift 2
  mkdir -p "${dir}"
  # ci/identity.yaml: the host and the runbook link values.yaml does not hold.
  helm template svc "${CHART}" -n app -f "${CHART}/ci/identity.yaml" --set monitoring.prometheusRule=true \
    --set monitoring.alerts.certificateExpiry.enabled=true "$@" >"${dir}/render.yaml" ||
    die "rules-test: ${flavour}: the render failed"
  yq ea "[select(${kinds}) | .spec.groups[]] | {\"groups\": .}" "${dir}/render.yaml" >"${dir}/rules.yaml"
  [[ "$(yq '.groups | length' "${dir}/rules.yaml")" -gt 0 ]] || die "rules-test: ${flavour}: the render holds no rule group"
  echo "== ${flavour}: promtool check rules"
  promtool check rules "${dir}/rules.yaml"
  local own=("${CHART}/tests/rules/${flavour}"/*.test.yaml)
  cp "${tests[@]}" "${own[@]}" "${dir}/"
  echo "== ${flavour}: promtool test rules"
  (cd "${dir}" && promtool test rules ./*.test.yaml)
  count=$((count + ${#tests[@]} + ${#own[@]}))
}

count=0
extract prometheus-operator '.kind == "PrometheusRule"'
extract gmp '.kind == "Rules" or .kind == "ClusterRules"' \
  --set monitoring.flavour=gmp --set monitoring.gmp.clusterRules.enabled=true
echo "rules-test: the rules of both flavours pass promtool check and ${count} unit-test file runs"
