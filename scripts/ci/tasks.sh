#!/usr/bin/env bash
# tasks.sh TASK — the project's task interface: what `make ci-TASK` runs (wiki/ci-cd.md#the-task-interface).
#
# Usage: scripts/ci/tasks.sh setup|lint|test-unit|test-integration|test-e2e|docs|chart-tests
#        scripts/ci/tasks.sh -h | --help
#
#   setup             install from the lockfiles: the pinned tools, the backend, the frontends, the docs site. The
#                     backend's Python is the pinned one; with CI=true it is the job's own (python on PATH)
#   lint              every linter and formatter check; changes no tracked file
#   test-unit         backend unit tests and Vitest; no network, no cluster
#   test-integration  integration tests on SQLite; on PostgreSQL too, with the contract tests, when
#                     TEST_DATABASE_URL names one (needed when CI=true)
#   test-e2e          end-to-end, live and Playwright tests against a running stack: PUBLIC_PORT (required),
#                     PUBLIC_HOST (loopback only), BACKEND_PORT, FRONTEND_PORT (default PUBLIC_PORT), FRONTEND_KIND
#                     (nextjs, the default, or astro); the in-process tests use TEST_DATABASE_URL (needed when CI=true)
#   docs              build the docs site project.yaml lists and check it
#   chart-tests       the chart tests the shared CI's chart gate does not run itself: the helm-unittest suites (golden
#                     renders included), the production guard and the checks of a chart that takes its objects
#                     from app-lib (nulls and names, the generated schema, the merged values of dev, qa and
#                     prod), and kubeconform of the bootstrap and the secret stores. CHART (default charts/app), SERVICE_NAME (the
#                     release name; default: DEPLOY_RELEASE, else project.yaml's)
#
# The frontends and the docs site are those of project.yaml. JUnit and coverage files and the site go below
# .ci-artifacts/. Every part runs and prints its name; a part that does not apply says why.
#
# Exit codes: 0 every part passed; 1 a part failed; 2 wrong arguments or variables, or a refused project.yaml.
set -Eeuo pipefail
set -o errtrace

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=/dev/null
source "${root}/scripts/lib/common.sh"
trap 'lib_err_trap "tasks" "${LINENO}" "${BASH_COMMAND}" "$?"' ERR

usage() { sed -n '2,/^[^#]/{/^#/s/^# \{0,1\}//p}' "${BASH_SOURCE[0]}"; }
failed=()
out=".ci-artifacts"

# part NAME COMMAND... — runs it and remembers a failure; the next part runs either way.
part() {
  local name="$1"
  shift
  echo "== ${name}"
  if ! "$@"; then
    failed+=("${name}")
    fail "${name} failed"
  fi
}

left_out() { echo "== $1: left out: $2"; }

# pnpm with its state inside the repository, as in the Makefile's PNPM.
pnpm() { XDG_STATE_HOME="${root}/.tools/pnpm/state" command pnpm "$@"; }

# in_dir DIR COMMAND...
in_dir() (
  cd "$1"
  shift
  "$@"
)

# reported SOURCE DEST COMMAND... — runs COMMAND, then copies the report SOURCE it writes to DEST. A report of an
# earlier run is removed first; a passing run without one fails.
reported() {
  local from="$1" to="$2" rc=0
  shift 2
  rm -rf "${from}" "${to}"
  "$@" || rc=$?
  if [[ -e "${from}" ]]; then
    mkdir -p "$(dirname "${to}")"
    cp -R "${from}" "${to}"
  elif ((rc == 0)); then
    fail "no report at ${from}"
    rc=1
  fi
  return "${rc}"
}

has_script() { grep -Eq "^[[:space:]]*\"$2\":" "$1/package.json"; }

frontend_install() {
  in_dir "$1" node ../scripts/ci/check-pnpm-version.mjs && in_dir "$1" pnpm install --frozen-lockfile
}

task_setup() {
  local tools=(uv pnpm squawk helm4 helm-unittest kubeconform yq jq node promtool k8s-openapi crd-sources)
  [[ "${CI:-}" == true ]] || tools+=(python)
  part "pinned tools" scripts/tools.sh install "${tools[@]}"
  if [[ "${CI:-}" == true ]]; then
    # The job's interpreter, as in the setup-backend action.
    part "uv.lock is current" uv lock --check --python "${job_python}"
    part "backend dependencies" env UV_PYTHON_DOWNLOADS=never uv sync --locked --python "${job_python}"
  else
    # make python-install-dev: the locked set on the pinned Python.
    part "backend dependencies" make python-install-dev
  fi
  local dir
  for dir in ${frontends} ${docs_site}; do
    part "${dir} dependencies" frontend_install "${dir}"
  done
}

task_lint() {
  part "ruff format" make ruff-format-check
  part "ruff lint" make ruff-lint
  part "mypy" make mypy-check
  part "env docs" make env-docs-check
  part "squawk (migration SQL)" bash scripts/ci/squawk.sh
  local dir
  for dir in ${frontends}; do
    part "${dir} eslint" in_dir "${dir}" pnpm run lint
    part "${dir} prettier" in_dir "${dir}" pnpm run format-check
    part "${dir} type check" in_dir "${dir}" pnpm run typecheck
  done
  [[ -n "${frontends}" ]] || left_out "frontend lint" "project.yaml lists no frontend"
}

no_coverage_script() {
  fail "$1/package.json has no test:coverage script, so its coverage gate would not run"
  return 1
}

task_test_unit() {
  part "backend unit tests" reported test-results/junit-unit.xml "${out}/junit/unit.xml" \
    reported coverage.xml "${out}/coverage/backend.xml" make unit-test
  local dir
  for dir in ${frontends}; do
    # The Next.js suite has a coverage gate, so there it may not be missing.
    if [[ "${dir}" == frontend-nextjs ]] || has_script "${dir}" test:coverage; then
      part "${dir} unit tests" reported "${dir}/test-results/junit.xml" "${out}/junit/${dir}-unit.xml" \
        in_dir "${dir}" pnpm run test:unit
      if has_script "${dir}" test:coverage; then
        part "${dir} whole suite with coverage" reported "${dir}/test-results/junit-coverage.xml" \
          "${out}/junit/${dir}-coverage.xml" reported "${dir}/coverage" "${out}/coverage/${dir}" \
          in_dir "${dir}" pnpm run test:coverage
      else
        part "${dir} coverage gate" no_coverage_script "${dir}"
      fi
    else
      left_out "${dir} coverage gate" "package.json has no test:coverage script"
      mkdir -p "${out}/junit"
      part "${dir} unit tests" in_dir "${dir}" pnpm run test:unit --reporter default --reporter junit \
        "--outputFile=${root}/${out}/junit/${dir}-unit.xml"
    fi
  done
  [[ -n "${frontends}" ]] || left_out "frontend unit tests" "project.yaml lists no frontend"
}

# The PostgreSQL half, as the integration job runs it: migrate, start the backend, test against it.
postgres_tests() (
  port="${BACKEND_PORT:-8000}"
  python -m app.backend.db.run_migrations || exit 1
  BACKEND_BIND=127.0.0.1 BACKEND_PORT="${port}" python -m app.backend.serve &
  pid=$!
  trap 'kill "${pid}" 2>/dev/null || true' EXIT
  python tests/utils/wait_for_service.py "http://127.0.0.1:${port}/api/${API_VERSION:-v1}/health" 45 0.5 Backend &&
    make integration-test "INTEGRATION_JUNIT=${out}/junit/integration-postgres.xml"
)

# database_url LEFT_OUT — refuses a TEST_DATABASE_URL that is not PostgreSQL's, and an unset one with CI=true.
# The URL holds a password, so it is never printed.
database_url() {
  local url="${TEST_DATABASE_URL:-}"
  if [[ -n "${url}" && "${url}" != postgresql* ]]; then
    LIB_EXIT=2 die "TEST_DATABASE_URL must be a postgresql+asyncpg:// URL, or unset"
  fi
  [[ -n "${url}" || "${CI:-}" != true ]] ||
    LIB_EXIT=2 die "CI=true and TEST_DATABASE_URL is unset: $1 may not be left out in CI"
}

task_test_integration() {
  local url="${TEST_DATABASE_URL:-}"
  database_url "the PostgreSQL half"
  part "integration tests (SQLite)" env TEST_DATABASE_URL= \
    make integration-test "INTEGRATION_JUNIT=${out}/junit/integration-sqlite.xml"
  if [[ -z "${url}" ]]; then
    left_out "integration tests (PostgreSQL) and contract tests" "TEST_DATABASE_URL is unset"
    return 0
  fi
  part "integration tests (PostgreSQL)" postgres_tests
  part "contract tests" reported test-results/junit-contract.xml "${out}/junit/contract.xml" make contract-test
}

# browser DIR REPORT SCRIPT [ARG...] — a Playwright script of DIR with a JUnit report beside its list.
browser() {
  local dir="$1" report="$2"
  shift 2
  PLAYWRIGHT_JUNIT_OUTPUT_FILE="${root}/${out}/junit/${report}.xml" \
    in_dir "${dir}" pnpm run "$@" --reporter=list,junit
}

task_test_e2e() {
  local host="${PUBLIC_HOST:-127.0.0.1}" port="${PUBLIC_PORT:-}" kind="${FRONTEND_KIND:-nextjs}" dir
  [[ "${port}" =~ ^[0-9]+$ ]] ||
    LIB_EXIT=2 die "give the running stack's address: PUBLIC_PORT=<its public port> (and PUBLIC_HOST, default 127.0.0.1)"
  [[ "${host}" == 127.0.0.1 || "${host}" == localhost ]] ||
    LIB_EXIT=2 die "PUBLIC_HOST must be 127.0.0.1 or localhost: the Next.js browser suite reaches no other host"
  [[ "${kind}" =~ ^(nextjs|astro|none)$ ]] || LIB_EXIT=2 die "FRONTEND_KIND is nextjs, astro or none"
  database_url "the PostgreSQL run of the end-to-end tests"
  export PUBLIC_HOST="${host}" PUBLIC_PORT="${port}" FRONTEND_KIND="${kind}"
  # The live header tests and the Next.js browser suite find the frontend by it.
  export FRONTEND_PORT="${FRONTEND_PORT:-${port}}"
  export FRONTEND_ROOT="${FRONTEND_ROOT:-./frontend-nextjs}"
  unset E2E_TARGET_URL E2E_START_SERVER
  mkdir -p "${out}/junit"
  [[ -n "${TEST_DATABASE_URL:-}" ]] ||
    left_out "end-to-end tests on PostgreSQL" "TEST_DATABASE_URL is unset, so they run on SQLite"
  part "backend end-to-end tests (in process)" reported test-results/junit-e2e.xml "${out}/junit/e2e.xml" make e2e-test
  part "backend live tests" env "PYTEST_ADDOPTS=--junitxml=${out}/junit/live.xml" make live-test
  for dir in ${frontends}; do
    case "${dir}" in
      frontend-nextjs)
        if [[ "${kind}" == nextjs ]]; then
          part "${dir} browser tests (axe included)" browser "${dir}" "${dir}-e2e" test:e2e
        else
          left_out "${dir} browser tests against the stack" "the stack serves ${kind} (FRONTEND_KIND)"
          part "${dir} build" in_dir "${dir}" pnpm run build
          part "${dir} accessibility scan (own server)" browser "${dir}" "${dir}-a11y" test:a11y
        fi
        ;;
      frontend-astro)
        part "${dir} build" in_dir "${dir}" pnpm run build
        part "${dir} browser tests (own server)" browser "${dir}" "${dir}-e2e" test:e2e
        if [[ "${kind}" == astro ]]; then
          E2E_TARGET_URL="http://${host}:${port}" part "${dir} CSP tests against the stack" \
            browser "${dir}" "${dir}-csp" test:e2e e2e/csp.spec.ts
        else
          left_out "${dir} CSP tests against the stack" "the stack serves ${kind} (FRONTEND_KIND)"
        fi
        ;;
      *)
        part "${dir} browser tests" browser "${dir}" "${dir}-e2e" test:e2e
        ;;
    esac
  done
  [[ -n "${frontends}" ]] || left_out "browser tests" "project.yaml lists no frontend"
}

task_docs() {
  if [[ -z "${docs_site}" ]]; then
    left_out "docs site" "project.yaml lists no docs site and there is no docs-site/"
    return 0
  fi
  export SITE_REPOSITORY="${SITE_REPOSITORY:-${GITHUB_REPOSITORY:-}}"
  part "docs site unit tests" in_dir "${docs_site}" pnpm test
  part "docs site build" in_dir "${docs_site}" pnpm run build
  part "docs site accessibility scan" in_dir "${docs_site}" pnpm run test:a11y
  part "docs site guards" python -m pytest -p no:cacheprovider tests/docs_site tests/test_adr_index.py
  part "docs site copy" site_copy
}

site_copy() {
  rm -rf "${out}/docs"
  mkdir -p "${out}" && cp -R "${docs_site}/dist" "${out}/docs"
}

# The negative render of reusable-chart.yml: a production release whose config.ENV is not prod runs the backend with
# its production checks off, so validate-values.yaml must refuse it, and for that reason.
production_guard() {
  local err
  if err="$(helm template "${DEPLOY_RELEASE}" "$1" -f "$1/values.prod.yaml" --set environment=prod \
    --set config.ENV=dev 2>&1 >/dev/null)"; then
    fail "the production guard did not fire: environment=prod rendered with config.ENV=dev"
    return 1
  fi
  [[ "${err}" == *"environment is prod but config.ENV"* ]] || {
    printf '%s\n' "${err}" >&2
    fail "the render failed, but not with the production guard's message"
    return 1
  }
}

# A Python with PyYAML: the shared chart gate's venv, else the one on PATH, else a venv from the hashed lock.
yaml_python() {
  local py venv="${root}/.tools/pyyaml"
  for py in ${RUNNER_TEMP:+"${RUNNER_TEMP}/pyyaml/bin/python"} python "${venv}/bin/python"; do
    if "${py}" -c 'import yaml' >/dev/null 2>&1; then
      echo "${py}"
      return 0
    fi
  done
  python3 -m venv "${venv}" &&
    "${venv}/bin/pip" install --quiet --require-hashes --no-deps -r "${root}/tools/requirements/pyyaml.txt" >&2 &&
    echo "${venv}/bin/python"
}

task_chart_tests() {
  local chart="${CHART:-charts/app}"
  DEPLOY_RELEASE="${SERVICE_NAME:-${DEPLOY_RELEASE:-}}"
  lib_default_release
  part "chart unit tests" helm unittest "${chart}"
  part "production guard" production_guard "${chart}"
  local py
  py="$(yaml_python)" || die "no Python with PyYAML for the chart's checks"
  part "thin chart" "${py}" scripts/check_thin_chart.py "${chart}"
  part "generated values schema" "${py}" scripts/chart_schema.py generate "${chart}" --check
  part "merged values" "${py}" scripts/chart_schema.py merged "${chart}"
  part "bootstrap and secret stores" bash scripts/ci/kubeconform.sh --library-charts
}

case "${1:-}" in
  -h | --help)
    usage; exit 0
    ;;
  setup | lint | test-unit | test-integration | test-e2e | docs | chart-tests) ;;
  *)
    usage >&2; exit 2
    ;;
esac
[[ $# -eq 1 ]] || {
  usage >&2; exit 2
}
cd "${root}"
# Before .venv goes on PATH: the interpreter the CI job set up.
job_python="$(command -v python || command -v python3 || true)"
export PATH="${root}/.venv/bin:${root}/.tools/bin:${PATH}"
frontends="$(lib_project_value frontends "${root}/project.yaml")" || exit 2
docs_site="$(lib_project_value docs_site "${root}/project.yaml")" || exit 2
frontends="${frontends//$'\n'/ }"
"task_${1//-/_}"
if ((${#failed[@]})); then
  joined="$(printf '%s, ' "${failed[@]}")"
  fail "failed: ${joined%, }"
  exit 1
fi
ok "every part of ${1} passed"
