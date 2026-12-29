#!/usr/bin/env bash
# changes.sh — which jobs a pull request starts: what ci.yml's `changes` job decides, as a script you can run here too.
#
# Prints nine lines on stdout, always in this order: backend=, frontend=, frontend_astro=, pins=, images=, kind=, docs=, renovate=,
# loop=, each true or false. A job runs when a path in `git diff --name-only BASE HEAD` matches its pattern below. The docs job also
# runs when any file was deleted or renamed. An empty diff gives nine times false. Messages go to stderr.
# The script does not fetch: both commits must be in the repository (the workflow fetches them first).
#
# Usage: scripts/ci/changes.sh BASE HEAD
#        scripts/ci/changes.sh --all        (every line true, for pushes, tags and manual runs)
#        scripts/ci/changes.sh -h|--help
# Exit codes: 0 done; 1 git diff or a filter's grep failed; 2 wrong arguments, or BASE or HEAD is no commit here; 127 git is missing.
set -Eeuo pipefail
set -o errtrace

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=scripts/lib/common.sh
source "${REPO_ROOT}/scripts/lib/common.sh"
trap 'lib_err_trap "changes" "${LINENO}" "${BASH_COMMAND}" "$?"' ERR

usage() { sed -n '2,/^[^#]/{/^#/s/^# \{0,1\}//p}' "${BASH_SOURCE[0]}"; }

# Only --all and the help flags start with a dash; the library's other common flags are not accepted here.
for arg in "$@"; do
  case "${arg}" in
    -h | --help | --all) ;;
    -*)
      fail "unknown option '${arg}' (try --help)"
      exit 2
      ;;
  esac
done
parse_common_flags "$@"
set -- "${LIB_ARGS[@]+"${LIB_ARGS[@]}"}"

if [[ "${1:-}" == "--all" ]]; then
  [[ $# -eq 1 ]] || {
    fail "--all takes no other argument (try --help)"
    exit 2
  }
  printf '%s=true\n' backend frontend frontend_astro pins images kind docs renovate loop
  exit 0
fi
[[ $# -eq 2 ]] || {
  fail "needs BASE and HEAD, or --all (try --help)"
  exit 2
}
need_tool git
base="$1"
head="$2"
for name in base head; do
  git rev-parse --verify --quiet "${!name}^{commit}" >/dev/null || {
    fail "${name^^} is not a commit here: ${!name}"
    exit 2
  }
done

changed="$(git diff --name-only "${base}" "${head}")" || {
  fail "git diff ${base} ${head} failed"
  exit 1
}
gone="$(git diff --name-only --diff-filter=DR "${base}" "${head}")" || {
  fail "git diff ${base} ${head} failed"
  exit 1
}

# emit NAME PATTERN [FORCE]: NAME=true when FORCE is true or a changed path matches PATTERN, else NAME=false. The matches are
# counted: grep's exit must be 0 or 1 and it must print a number, or the filter is exit 1 (a failing grep is no "no match").
emit() {
  local hit="${3:-false}" n rc=0
  if [[ "${hit}" != "true" ]]; then
    n="$(grep -Ec "$2" <<<"${changed}")" || rc=$?
    if [[ "${rc}" -gt 1 || ! "${n}" =~ ^[0-9]+$ ]]; then
      fail "the filter ${1} failed (grep exit ${rc}, answer '${n}')"
      exit 1
    fi
    [[ "${n}" -eq 0 ]] || hit=true
  fi
  echo "$1=${hit}"
}

emit backend '^(project\.yaml$|src/|tests/|alembic|pyproject\.toml|uv\.lock|Makefile|frontend-nextjs/lib/api/|frontend-astro/src/lib/api/|frontend-astro/scripts/server-config\.mjs$|frontend-astro/server/|(frontend-nextjs|frontend-astro|docs-site)/(package\.json|pnpm-lock\.yaml|pnpm-workspace\.yaml)$|\.github/|scripts/|infra/|tools/|deploy/|wiki/|\.devcontainer/|mise\.(toml|lock)$|renovate\.json5$|\.pr_agent\.toml$|lychee\.toml$|release-please-config\.json$|\.release-please-manifest\.json$|docker-compose\.yml$|run[-_]backend\.sh$|Dockerfile\.|\.dockerignore$|\.gitignore$|\.gitleaksignore$|\.env\.example$|\.pre-commit-config\.yaml$|(README|CHANGELOG|CONTRIBUTING|CONVENTIONS|SECURITY|CODE_OF_CONDUCT)\.md$|LICENSE$|charts/|agent/skills/|docs-site/(site\.json$|src/content/)|frontend-nextjs/(\.node-version$|\.nvmrc$|static-paths\.ts$|lighthouserc\.json$|playwright\.config\.ts$|vitest(\.[a-z]+)?\.config\.ts$|e2e/a11y\.spec\.ts$))'
emit frontend '^(frontend-nextjs/|Makefile|mise\.(toml|lock)$|\.github/|scripts/|tools/)'
emit frontend_astro '^(frontend-astro/|Dockerfile\.frontend-astro$|tests/contracts/frontend\.yaml$|tests/utils/wait_for_service\.py$|Makefile|mise\.(toml|lock)$|\.github/|scripts/|tools/)'
emit pins '^(tools/pins\.tsv|mise\.(toml|lock)$|tools/requirements/|infra/security/config\.yaml|charts/[^/]+/ci/crds/sources\.tsv|scripts/pins[-_]refresh\.|Dockerfile\.frontend(-astro)?$|\.github/(workflows|actions)/|scripts/github-settings\.sh$|scripts/ci/nested-actions-check\.sh$|scripts/ci/shared-ci-from-base\.sh$|\.github/(shared-ci|allowed-actions)\.txt$)'
# What the two Dockerfiles copy in, the Dockerfiles themselves and the check script.
emit images '^(Dockerfile\.|\.dockerignore|src/|pyproject\.toml|uv\.lock|alembic\.ini|README\.md|LICENSE|VERSION|frontend-nextjs/|frontend-astro/|tests/contracts/frontend\.yaml$|mise\.(toml|lock)$|\.github/|scripts/|tools/)'
# What the kind job deploys and runs: the images' inputs, the chart, the bootstrap, the admission policies, its tests and the scripts and pins it runs.
emit kind '^(project\.yaml$|Dockerfile\.|\.dockerignore|src/|pyproject\.toml|uv\.lock|alembic\.ini|README\.md|LICENSE|VERSION|frontend-nextjs/|frontend-astro/|tests/contracts/frontend\.yaml$|charts/|infra/k8s/|deploy/policies/|deploy/external-secrets/|tests/(k8s|live|utils)/|tests/conftest\.py$|\.github/|scripts/|tools/|mise\.(toml|lock)$|Makefile)'
# The docs site: its own inputs and every Markdown file (a loaded page links into any of them, #anchors
# included), plus any deleted or renamed file, since a page may link a tracked file anywhere.
emit docs '^(docs-site/|tools/pins\.tsv|mise\.(toml|lock)$|\.github/|scripts/)|\.md$' "$([[ -n "${gone}" ]] && echo true || echo false)"
# The Renovate config and the script and test that check it.
emit renovate '^(renovate\.json5|scripts/renovate-local\.sh|tests/scripts/renovate-local\.bats)$'
# The local loop check (reusable-local-loop.yml): the script, what it deploys and runs, and the guide it follows.
emit loop '^(project\.yaml$|scripts/|charts/|Makefile$|Dockerfile\.(backend|frontend)$|tools/kind-nodes|wiki/local-development-minikube\.md$|tests/scripts/local-loop-check\.bats$|\.github/workflows/(reusable-local-loop|local-loop-weekly)\.yml$)'
