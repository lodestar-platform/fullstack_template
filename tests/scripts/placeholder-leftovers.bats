#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# placeholder-leftovers.bats — scripts/ci/check-placeholder-leftovers.sh in throwaway git repos.
# The placeholders are spelled in two pieces so the adapt tooling never rewrites them.
# -----------------------------------------------------------------------------

bats_require_minimum_version 1.5.0

OLD="your_""service_name"
DASH="your-""service-name"

setup() {
  SCRIPT="$(dirname "${BATS_TEST_DIRNAME}")/../scripts/ci/check-placeholder-leftovers.sh"
  R="${BATS_TEST_TMPDIR}/repo"
  mkdir -p "${R}"
  git -C "${R}" init -q
}

# The fixture carries the real exclude list, as an adopted repo does.
commit_all() {
  mkdir -p "${R}/infra/adapt"
  cp "$(dirname "${BATS_TEST_DIRNAME}")/../infra/adapt/excludes.txt" "${R}/infra/adapt/excludes.txt"
  git -C "${R}" add -A
}

# The template: project.yaml names the placeholder and there is no .template-version.
template() {
  mkdir -p "${R}/src/app"
  echo "x = 1" >"${R}/src/app/a.py"
  echo "name: ${DASH}" >"${R}/project.yaml"
}

@test "template repo (project.yaml names the placeholder): passes even with placeholder text" {
  template
  echo "name: ${OLD}" >"${R}/README.md"
  commit_all
  cd "${R}"
  run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"template repo"* ]]
}

@test "an adopted repo that kept the placeholder name is checked: .template-version says it was adopted" {
  template
  echo "v4.7.3" >"${R}/.template-version"
  commit_all
  cd "${R}"
  run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"project.yaml:1"* ]]
}

@test "adopted repo with no placeholder: passes" {
  mkdir -p "${R}/src/acme"
  echo "x = 1" >"${R}/src/acme/a.py"
  echo "name: acme" >"${R}/README.md"
  commit_all
  cd "${R}"
  run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
}

@test "adopted repo: a leftover in text fails and names the file" {
  mkdir -p "${R}/src/acme"
  echo "x = 1" >"${R}/src/acme/a.py"
  echo "deploy ${DASH} now" >"${R}/docs.md"
  commit_all
  cd "${R}"
  run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"docs.md:1"* ]]
}

@test "adopted repo: a leftover in a path fails" {
  mkdir -p "${R}/src/acme" "${R}/charts/${DASH}"
  echo "x = 1" >"${R}/src/acme/a.py"
  echo "a: b" >"${R}/charts/${DASH}/values.yaml"
  commit_all
  cd "${R}"
  run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"path: charts/${DASH}/values.yaml"* ]]
}

@test "adopted repo: paths in infra/adapt/excludes.txt may keep the placeholder" {
  mkdir -p "${R}/src/acme" "${R}/infra/adapt" "${R}/infra/security/local/tests" "${R}/wiki"
  echo "x = 1" >"${R}/src/acme/a.py"
  echo "OLD=${OLD}" >"${R}/infra/adapt/adopt.conf"
  echo "# ${OLD}" >"${R}/infra/security/local/tests/adapt.bats"
  echo "use ${OLD}" >"${R}/README.md"
  echo "renamed from ${OLD}" >"${R}/CHANGELOG.md"
  commit_all
  cd "${R}"
  run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
}

@test "the check reads its allowlist from excludes.txt: a path added there is allowed" {
  mkdir -p "${R}/src/acme" "${R}/notes"
  echo "x = 1" >"${R}/src/acme/a.py"
  echo "${OLD}" >"${R}/notes/n.txt"
  commit_all
  cd "${R}"
  run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  echo "notes" >>"${R}/infra/adapt/excludes.txt"
  git add -A
  run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
}

@test "a rename that is not staged or committed is still checked (working tree, not the index)" {
  template
  commit_all
  git -C "${R}" -c user.email=t@t -c user.name=t commit -qm init
  echo "name: acme" >"${R}/project.yaml"
  echo "deploy ${DASH}" >"${R}/notes.txt"
  cd "${R}"
  run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"notes.txt:1"* ]]
}

@test "an unstaged rename with no leftover passes" {
  template
  commit_all
  git -C "${R}" -c user.email=t@t -c user.name=t commit -qm init
  echo "name: acme" >"${R}/project.yaml"
  cd "${R}"
  run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"none"* ]]
}

@test "outside a git tree git grep fails: ::error:: with git's message, exit 1, no 'none'" {
  P="${BATS_TEST_TMPDIR}/plain"
  mkdir -p "${P}/infra/adapt" "${P}/src/acme"
  cp "$(dirname "${BATS_TEST_DIRNAME}")/../infra/adapt/excludes.txt" "${P}/infra/adapt/excludes.txt"
  echo "deploy ${DASH} now" >"${P}/docs.md"
  cd "${P}"
  GIT_CEILING_DIRECTORIES="${BATS_TEST_TMPDIR}" run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"::error::"*"fatal: not a git repository"* ]]
  [[ "${output}" != *"placeholder-leftovers: none"* ]]
}

@test "no git on PATH is exit 127 with the missing-tool line, not exit 1" {
  adopted
  commit_all
  mkdir -p "${BATS_TEST_TMPDIR}/tools"
  for t in bash env dirname find grep mktemp rm tr sed cat id date head tail sort; do
    [ ! -e "/usr/bin/${t}" ] || ln -sf "/usr/bin/${t}" "${BATS_TEST_TMPDIR}/tools/${t}"
  done
  cd "${R}"
  PATH="${BATS_TEST_TMPDIR}/tools" run -127 bash "${SCRIPT}"
  [[ "${output}" == *"missing tool(s): git"* ]]
}

# --- paths read NUL-separated, binary files, capitals, a failing git ls-files, one-line output ---

adopted() {
  mkdir -p "${R}/src/acme"
  echo "x = 1" >"${R}/src/acme/a.py"
}

@test "-h and --help print the usage and exit 0; any other argument is exit 2" {
  cd "${BATS_TEST_TMPDIR}"
  run bash "${SCRIPT}" -h
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"usage: check-placeholder-leftovers.sh"* ]]
  run bash "${SCRIPT}" --help
  [ "${status}" -eq 0 ]
  run bash "${SCRIPT}" extra
  [ "${status}" -eq 2 ]
}

@test "a path with a non-ASCII letter that holds the placeholder is found" {
  adopted
  echo x >"${R}/é-${OLD}.txt"
  commit_all
  cd "${R}"
  run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"path: é-${OLD}.txt"* ]]
}

@test "a dangling link with the placeholder in its name is found" {
  adopted
  ln -s nowhere "${R}/${OLD}-link"
  commit_all
  cd "${R}"
  run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"path: ${OLD}-link"* ]]
}

@test "a path with a newline stays on one line" {
  adopted
  echo x >"${R}/$(printf 'a\nb')-${OLD}.txt"
  commit_all
  cd "${R}"
  run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *'path: $'* ]]
  [[ "${output}" == *"\\n"* ]]
  [[ "${output}" != *$'path: a\n'* ]]
}

@test "the placeholder inside a binary file is a hit, printed as its path only" {
  adopted
  printf 'x\0%s\n' "${OLD}" >"${R}/data.bin"
  commit_all
  cd "${R}"
  run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"data.bin"* ]]
  [[ "${output}" != *"${OLD}"* ]]
}

@test "the placeholder in capitals (the adapter rewrites that form) is a hit" {
  adopted
  printf 'ENV X_%s=1\n' "${OLD^^}" >"${R}/Dockerfile"
  commit_all
  cd "${R}"
  run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"Dockerfile:1"* ]]
}

@test "a failing git ls-files is exit 1 with git's message, never 'none'" {
  adopted
  commit_all
  mkdir -p "${BATS_TEST_TMPDIR}/bin"
  real_git="$(command -v git)"
  # shellcheck disable=SC2016 # the stand-in body is single-quoted on purpose
  printf '#!/bin/bash\n[ "$1" != ls-files ] || { echo "fatal: stand-in ls-files failure" >&2; exit 128; }\nexec %s "$@"\n' "${real_git}" >"${BATS_TEST_TMPDIR}/bin/git"
  chmod +x "${BATS_TEST_TMPDIR}/bin/git"
  cd "${R}"
  PATH="${BATS_TEST_TMPDIR}/bin:${PATH}" run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"::error::"*"git ls-files failed (exit 128)"*"stand-in ls-files failure"* ]]
  [[ "${output}" != *"placeholder-leftovers: none"* ]]
}

@test "the temporary file of the git error is removed" {
  adopted
  commit_all
  cd "${R}"
  mkdir -p "${BATS_TEST_TMPDIR}/tmp"
  TMPDIR="${BATS_TEST_TMPDIR}/tmp" run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ -z "$(ls -A "${BATS_TEST_TMPDIR}/tmp")" ]
}
