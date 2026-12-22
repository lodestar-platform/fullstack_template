#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# yamllint-values.bats — scripts/ci/yamllint-values.sh in a small git repository with a stand-in yamllint: the
# files and config it passes, from any folder, and the refusals (no values file, git failing, a stray argument).
# -----------------------------------------------------------------------------

# shellcheck disable=SC2016 # stub bodies are single-quoted on purpose
bats_require_minimum_version 1.5.0

load lib/stubs

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  stubs_init
  stub yamllint 'echo "cwd $PWD" >> "$STUB_LOG"; exit "${STUB_YAMLLINT_RC:-0}"'
  P="${BATS_TEST_TMPDIR}/proj"
  mkdir -p "${P}/scripts/ci" "${P}/scripts/lib" "${P}/.github" "${P}/charts/svc/templates" "${P}/docs"
  cp "${REPO_ROOT}/scripts/ci/yamllint-values.sh" "${P}/scripts/ci/"
  cp "${REPO_ROOT}/scripts/lib/common.sh" "${P}/scripts/lib/"
  : >"${P}/.github/ct-lintconf.yaml"
  : >"${P}/charts/svc/values.yaml"
  : >"${P}/charts/svc/values.dev.yaml"
  : >"${P}/charts/svc/Chart.yaml"
  git -C "${P}" init -q
  git -C "${P}" add .
  SCRIPT="${P}/scripts/ci/yamllint-values.sh"
}

@test "yamllint gets the shared config and every tracked values file" {
  run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  stub_called "yamllint -c .github/ct-lintconf.yaml charts/svc/values.dev.yaml charts/svc/values.yaml"
  run ! stub_called "Chart.yaml"
}

@test "it works from any folder of the repository" {
  cd "${P}/docs"
  run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  stub_called "yamllint -c .github/ct-lintconf.yaml charts/svc/values.dev.yaml charts/svc/values.yaml"
  stub_called "cwd ${P}"
}

@test "it works from a folder outside the repository" {
  cd "${BATS_TEST_TMPDIR}"
  run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  stub_called "charts/svc/values.yaml"
}

@test "an untracked values file is not linted" {
  : >"${P}/charts/svc/values.local.yaml"
  run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  run ! stub_called "values.local.yaml"
}

@test "no values file at all is a message and exit 1, yamllint is not called" {
  git -C "${P}" rm -q --cached charts/svc/values.yaml charts/svc/values.dev.yaml
  run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"yamllint-values: no chart values file"* ]]
  run ! stub_called "yamllint"
}

@test "a git that fails is a message and exit 1, yamllint is not called" {
  stub git 'exit 128'
  run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"yamllint-values: git ls-files failed"* ]]
  run ! stub_called "yamllint"
}

@test "a yamllint finding is the verdict: its status" {
  STUB_YAMLLINT_RC=1 run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
}

@test "a missing yamllint exits 127 with the install hint" {
  stubs_path_without yamllint
  run -127 bash "${SCRIPT}"
  [[ "${output}" == *"missing tool(s): yamllint"* ]]
}

@test "--help prints the usage on stdout and exits 0 before any tool is needed" {
  stubs_path_without yamllint git
  run --separate-stderr bash "${SCRIPT}" --help
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"yamllint-values.sh"* ]]
  [ -z "${stderr}" ]
}

@test "a stray argument exits 2 and runs nothing" {
  run --separate-stderr bash "${SCRIPT}" extra
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"extra"* ]]
  run ! stub_called "yamllint"
}
