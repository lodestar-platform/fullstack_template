#!/usr/bin/env bash
# remove-astro-check.sh TREE — run the commands under `<!-- remove-astro -->` in wiki/frontend-choice.md on a clone of
# the adopted copy TREE, then the workflow, doc-link, chart, image-matrix and script checks on what is left, side by side.
# Every environment of the clone also gets frontend.kind none, so the same checks show that a project without a
# frontend passes them.
#
# Usage: scripts/ci/remove-astro-check.sh [-h|--help] TREE
#
# TREE is a git repository with its changes committed (scripts/ci/adopted-copy.sh makes one), holding .tools and .venv.
# It is only read: the removal runs in a temporary clone, deleted on exit.
# Exit codes: 0 every check passed; 1 a command or a check failed; 2 wrong arguments or no commands on the page.
set -Eeuo pipefail

usage() { sed -n '2,/^[^#]/{/^#/s/^# \{0,1\}//p}' "${BASH_SOURCE[0]}"; }
case "${1:-}" in -h | --help)
  usage; exit 0
  ;;
esac
if [[ $# -ne 1 || ! -d "$1/.git" ]]; then
  usage >&2; exit 2
fi
tree="$(cd "$1" && pwd)"

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT
copy="${work}/copy"
git clone -q "${tree}" "${copy}"
for d in .tools .venv; do
  [[ ! -e "${tree}/${d}" ]] || {
    ln -s "${tree}/${d}" "${copy}/${d}"
    echo "/${d}" >>"${copy}/.git/info/exclude"
  }
done
cd "${copy}"

# The page's own commands, so the page cannot drift from what works.
commands="$(awk '/^<!-- remove-astro -->$/ {m=1; next} m && /^```bash$/ {f=1; next} f && /^```$/ {exit} f' wiki/frontend-choice.md)"
[[ -n "${commands}" ]] || {
  echo "remove-astro-check: no commands under <!-- remove-astro --> in wiki/frontend-choice.md" >&2; exit 2
}
bash -euo pipefail -c "${commands}"
[[ ! -e frontend-astro && ! -e Dockerfile.frontend-astro ]]

# A project without a frontend (the API alone), in the same clone: no second run of the checks.
for f in charts/app/values.{dev,qa,prod,preview,local}.yaml; do printf '\nfrontend:\n  kind: none\n' >>"${f}"; done

# The copy's own package, not the one its .venv was installed from.
export PYTHONPATH="${copy}/src"
export PATH="${copy}/.tools/bin:${copy}/.venv/bin:${PATH}"

# The checks, in four parts side by side. In a part, set -e stops at the first failing command.
part_workflows() {
  actionlint
  make docs-links
}
# The workflow and image-matrix tests; then the bats files, after them: no bats file runs beside test_names.py.
part_supply_chain() {
  # Left out: a slow module that reads neither frontend (alert rules).
  python -m pytest -p no:cacheprovider -q tests/supply_chain --ignore=tests/supply_chain/test_rules_test.py
  # No shell-lint: the copy's own run covers it.
  bats tests/scripts/ci-changes.bats tests/scripts/deploy-env.bats tests/scripts/verify-base-images.bats
  # The replay tests that read this tree's workflows (the whole file takes minutes).
  bats --filter 'three fixtures|no table|that needs others' tests/scripts/ci-replay.bats
}
part_scripts() {
  # Left out: a slow module that reads neither frontend (the shutdown load's own client).
  python -m pytest -p no:cacheprovider -q tests/scripts tests/test_*.py --ignore=tests/scripts/test_shutdown_load.py
}
part_chart() {
  make chart-unittest
  python -m pytest -p no:cacheprovider -q tests/backend/test_chart_*.py
}
export -f part_workflows part_supply_chain part_scripts part_chart
parts=(workflows supply_chain scripts chart)
# Each part writes its log, and its exit code when it failed. xargs's own status is not needed.
# shellcheck disable=SC2016 # expanded by the inner bash
printf '%s\n' "${parts[@]}" | xargs -P 4 -I '{}' bash -c \
  'bash -c "set -euo pipefail; part_$1" >"$2/$1.log" 2>&1 || echo "$?" >"$2/$1.failed"' _ '{}' "${work}"
failed=()
for p in "${parts[@]}"; do
  if [[ -e "${work}/${p}.failed" ]]; then
    failed+=("${p}")
    echo "== ${p}: FAILED, exit $(<"${work}/${p}.failed")"
    cat "${work}/${p}.log"
  else
    echo "== ${p}: passed"
    grep -E '[0-9]+ (passed|failed)|^Tests:|Total' "${work}/${p}.log" || true
  fi
done
[[ ${#failed[@]} -eq 0 ]] || {
  echo "remove-astro-check: failed: ${failed[*]}" >&2; exit 1
}
echo "remove-astro-check: passed"
