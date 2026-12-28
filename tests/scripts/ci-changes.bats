#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# ci-changes.bats — scripts/ci/changes.sh: which jobs a pull request starts. Every output gets a path that switches it and a
# near miss that does not; then the deleted and renamed files, the empty diff, --all, every refused call, stdout kept clean,
# and the answers of the last merged changes (fixtures/ci-changes/cases.txt) as the old step in ci.yml gave them.
# Each test builds its own throwaway git repository; no history and no network are needed.
# -----------------------------------------------------------------------------

# shellcheck disable=SC2154,SC2030,SC2031 # $output, $stderr and $status are bats's, set by run
bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  SCRIPT="${REPO_ROOT}/scripts/ci/changes.sh"
  export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.org GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.org
  export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
  WORK="${BATS_TEST_TMPDIR}/work"
  mkdir -p "${WORK}"
  git -C "${WORK}" init -q -b main
  git -C "${WORK}" config commit.gpgsign false
}

# put PATH...: write each file with its own content, so no two files look like a rename of each other.
put() {
  local p
  for p in "$@"; do
    mkdir -p "${WORK}/$(dirname "${p}")"
    printf 'content of %s\n' "${p}" >"${WORK}/${p}"
  done
}

# commit_all NAME: commit the tree and set the variable NAME to the commit.
commit_all() {
  git -C "${WORK}" add .
  git -C "${WORK}" commit -q --allow-empty -m "${1}"
  printf -v "${1}" '%s' "$(git -C "${WORK}" rev-parse HEAD)"
}

# changes_for PATH...: a base with README.txt, then a head that adds the paths; runs the script on both (stdout in $output).
changes_for() {
  put README.txt
  commit_all BASE
  [[ $# -eq 0 ]] || put "$@"
  commit_all HEAD
  cd "${WORK}" || return 1
  run --separate-stderr bash "${SCRIPT}" "${BASE}" "${HEAD}"
}

# answer NAME: the value the script printed for NAME.
answer() { grep -E "^$1=" <<<"${output}" | cut -d= -f2; }

# switches OUTPUT PATH NEAR_MISS: PATH sets OUTPUT to true, NEAR_MISS leaves it false.
switches() {
  changes_for "$2"
  [ "${status}" -eq 0 ]
  [ "$(answer "$1")" = true ]
  changes_for "$3"
  [ "${status}" -eq 0 ]
  [ "$(answer "$1")" = false ]
}

@test "backend: src/a.py starts it, srcx/a.py does not" {
  switches backend src/a.py srcx/a.py
}

@test "frontend: frontend-nextjs/app/page.tsx starts it, frontendx/a.tsx does not" {
  switches frontend frontend-nextjs/app/page.tsx frontendx/a.tsx
}

@test "pins: tools/pins.tsv starts it, tools/pinsx.tsv does not" {
  switches pins tools/pins.tsv tools/pinsx.tsv
}

@test "images: Dockerfile.backend starts it, Dockerfile does not" {
  switches images Dockerfile.backend Dockerfile
}

@test "kind: tests/k8s/a.py starts it, tests/k8sx/a.py does not" {
  switches kind tests/k8s/a.py tests/k8sx/a.py
}

@test "kind: a secret store's chart starts it, in changes.sh and in .github/changes.yml" {
  switches kind deploy/external-secrets/openbao/values.yaml deploy/external-secretsx/a.yaml
  # The shared CI reads the other file; the two hold the same pattern.
  local filter
  filter="$(sed -n '/^kind:/,/^docs:/s/^ *- .\(\^.*\).$/\1/p' "${REPO_ROOT}/.github/changes.yml")"
  grep -qF "emit kind '${filter}'" "${SCRIPT}"
}

@test "docs: wiki/a.md starts it, wiki/a.mdx does not" {
  switches docs wiki/a.md wiki/a.mdx
}

@test "renovate: renovate.json5 starts it, renovate.json does not" {
  switches renovate renovate.json5 renovate.json
}

@test "loop: each listed path starts it, its near miss does not" {
  switches loop scripts/e2e.sh scriptsx/e2e.sh
  switches loop charts/x/values.yaml chartsx/values.yaml
  switches loop Makefile Makefile.old
  switches loop Dockerfile.backend Dockerfile.waf
  switches loop Dockerfile.frontend Dockerfile
  switches loop tools/kind-nodes.tsv tools/pins.tsv
  switches loop wiki/local-development-minikube.md wiki/other.md
  switches loop tests/scripts/local-loop-check.bats tests/scripts/e2e.bats
  switches loop .github/workflows/reusable-local-loop.yml .github/workflows/reusable-kind.yml
  switches loop .github/workflows/local-loop-weekly.yml .github/workflows/pins-drift.yml
}

@test "a change that matches no pattern prints nine lines, all false" {
  changes_for notes.txt
  [ "${status}" -eq 0 ]
  [ "${output}" = "$(printf '%s=false\n' backend frontend frontend_astro pins images kind docs renovate loop)" ]
}

@test "the nine lines come in the order backend frontend frontend_astro pins images kind docs renovate loop" {
  changes_for src/a.py
  [ "$(cut -d= -f1 <<<"${output}" | tr '\n' ' ')" = "backend frontend frontend_astro pins images kind docs renovate loop " ]
}

@test "a deleted file starts the docs job, and only it" {
  put gone.txt
  changes_for
  git -C "${WORK}" rm -q gone.txt
  commit_all HEAD2
  run --separate-stderr bash "${SCRIPT}" "${HEAD}" "${HEAD2}"
  [ "${status}" -eq 0 ]
  [ "$(answer docs)" = true ]
  [ "$(answer backend)" = false ]
}

@test "a renamed file starts the docs job" {
  put old.txt
  changes_for
  git -C "${WORK}" mv old.txt new.txt
  commit_all HEAD2
  run --separate-stderr bash "${SCRIPT}" "${HEAD}" "${HEAD2}"
  [ "${status}" -eq 0 ]
  [ "$(answer docs)" = true ]
  [ "$(answer backend)" = false ]
}

@test "an empty diff prints nine times false and exits 0" {
  changes_for
  [ "${status}" -eq 0 ]
  [ "${output}" = "$(printf '%s=false\n' backend frontend frontend_astro pins images kind docs renovate loop)" ]
}

@test "--all prints nine times true" {
  run --separate-stderr bash "${SCRIPT}" --all
  [ "${status}" -eq 0 ]
  [ "${output}" = "$(printf '%s=true\n' backend frontend frontend_astro pins images kind docs renovate loop)" ]
  [ -z "${stderr}" ]
}

@test "--help prints the usage on stdout and exits 0" {
  run --separate-stderr bash "${SCRIPT}" --help
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"scripts/ci/changes.sh BASE HEAD"* ]]
}

# Each refused call: exit 2, nothing on stdout, a message on stderr.
refused() {
  run --separate-stderr bash "${SCRIPT}" "$@"
  [ "${status}" -eq 2 ]
  [ -z "${output}" ]
  [ -n "${stderr}" ]
}

@test "no argument is refused with exit 2" {
  refused
}

@test "one argument is refused with exit 2" {
  refused HEAD
}

@test "a third argument is refused with exit 2" {
  changes_for src/a.py
  refused "${BASE}" "${HEAD}" extra
}

@test "an unknown option is refused with exit 2" {
  refused --nope
  refused --dry-run HEAD HEAD
}

@test "--all with other arguments is refused with exit 2" {
  refused --all HEAD
  refused HEAD --all
}

@test "a BASE that is no commit is refused with exit 2 and named" {
  changes_for src/a.py
  refused 0000000000000000000000000000000000000000 "${HEAD}"
  [[ "${stderr}" == *"BASE is not a commit here"* ]]
}

@test "a HEAD that is no commit is refused with exit 2 and named" {
  changes_for src/a.py
  refused "${BASE}" no-such-commit
  [[ "${stderr}" == *"HEAD is not a commit here"* ]]
}

@test "a failing git diff exits 1 and prints nothing on stdout" {
  changes_for src/a.py
  mkdir -p "${BATS_TEST_TMPDIR}/bin"
  printf '%s\n' '#!/usr/bin/env bash' \
    "if [[ \"\$1\" == rev-parse ]]; then exec $(command -v git) \"\$@\"; fi" 'exit 128' >"${BATS_TEST_TMPDIR}/bin/git"
  chmod +x "${BATS_TEST_TMPDIR}/bin/git"
  PATH="${BATS_TEST_TMPDIR}/bin:${PATH}" run --separate-stderr bash "${SCRIPT}" "${BASE}" "${HEAD}"
  [ "${status}" -eq 1 ]
  [ -z "${output}" ]
  [ -n "${stderr}" ]
}

@test "a failing grep is exit 1 naming the filter, never a false answer" {
  changes_for src/a.py
  mkdir -p "${BATS_TEST_TMPDIR}/bin"
  local body
  # a broken pattern (exit 2), a grep that is killed (exit 130) and one that says nothing and fails like a lost here-string (exit 1)
  for body in 'exit 2' 'exit 130' 'exit 1'; do
    printf '%s\n' '#!/usr/bin/env bash' "${body}" >"${BATS_TEST_TMPDIR}/bin/grep"
    chmod +x "${BATS_TEST_TMPDIR}/bin/grep"
    PATH="${BATS_TEST_TMPDIR}/bin:${PATH}" run --separate-stderr bash "${SCRIPT}" "${BASE}" "${HEAD}"
    [ "${status}" -eq 1 ] || {
      echo "${body}: exit ${status}"
      false
    }
    [[ "${output}" != *=false* ]]
    [[ "${stderr}" == *"backend"* ]]
  done
}

@test "under GitHub Actions the messages still stay off stdout" {
  GITHUB_ACTIONS=true refused HEAD
}

# --- the answers of the last merged changes ---------------------------------------------------

# check_case ANSWERS PATHLINES...: rebuild one change in a new repository and compare the script's answers.
check_case() {
  local answers="$1" repo line mark path old new
  shift
  repo="$(mktemp -d "${BATS_TEST_TMPDIR}/case.XXXXXX")"
  git -C "${repo}" init -q -b main
  git -C "${repo}" config commit.gpgsign false
  mkdir -p "${repo}/base"
  # The base holds every path that is changed, deleted or renamed; the head applies the change.
  for line in "$@"; do
    mark="${line%% *}" path="${line#? }"
    case "${mark}" in
    M | D) store "${repo}" "${path}" "old ${path}" ;;
    R) store "${repo}" "${path%%$'\t'*}" "moved ${path%%$'\t'*}" ;;
    esac
  done
  printf 'readme\n' >"${repo}/README.txt"
  git -C "${repo}" add .
  git -C "${repo}" commit -q -m base
  for line in "$@"; do
    mark="${line%% *}" path="${line#? }"
    case "${mark}" in
    M | A) store "${repo}" "${path}" "new ${path}" ;;
    D) rm "${repo}/${path}" ;;
    R)
      old="${path%%$'\t'*}" new="${path#*$'\t'}"
      mkdir -p "${repo}/$(dirname "${new}")"
      git -C "${repo}" mv "${old}" "${new}"
      ;;
    esac
  done
  git -C "${repo}" add .
  git -C "${repo}" commit -q --allow-empty -m head
  cd "${repo}" || return 1
  run --separate-stderr bash "${SCRIPT}" HEAD~1 HEAD
  [ "${status}" -eq 0 ] || return 1
  # The fixtures hold the old step's answers, which had no ninth (loop) line; loop has a test of its own.
  [ "$(head -n 8 <<<"${output}" | cut -d= -f2 | tr '\n' ' ')" = "${answers} " ] || {
    printf 'answers differ: want [%s], got [%s]\n' "${answers}" "$(cut -d= -f2 <<<"${output}" | tr '\n' ' ')" >&3
    printf '%s\n' "$@" >&3
    return 1
  }
}

# store REPO PATH TEXT: write TEXT to PATH inside REPO.
store() {
  mkdir -p "$1/$(dirname "$2")"
  printf '%s\n' "$3" >"$1/$2"
}

@test "the last 30 merged changes and the static site's cases give the recorded answers" {
  local fixtures="${BATS_TEST_DIRNAME}/fixtures/ci-changes/cases.txt" line answers="" n=0
  local -a paths=()
  while IFS= read -r line || [[ -n "${line}" ]]; do
    case "${line}" in
    "#"* | "") continue ;;
    "case "*)
      if [[ -n "${answers}" ]]; then
        check_case "${answers}" "${paths[@]+"${paths[@]}"}"
        n=$((n + 1))
      fi
      answers="${line#case }"
      paths=()
      ;;
    *) paths+=("${line}") ;;
    esac
  done <"${fixtures}"
  check_case "${answers}" "${paths[@]+"${paths[@]}"}"
  n=$((n + 1))
  [ "${n}" -eq 33 ]
}
