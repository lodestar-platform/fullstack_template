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

# The fixture carries the real list of identity files, as an adopted repo does.
commit_all() {
  mkdir -p "${R}/infra/adapt"
  cp "$(dirname "${BATS_TEST_DIRNAME}")/../infra/adapt/identity-files.txt" "${R}/infra/adapt/identity-files.txt"
  git -C "${R}" add -A
}

# The template: project.yaml names the placeholder and there is no .template-version.
template() {
  mkdir -p "${R}/src/app"
  echo "x = 1" >"${R}/src/app/a.py"
  echo "name: ${DASH}" >"${R}/project.yaml"
}

# An adopted copy: its name is its own.
adopted() {
  mkdir -p "${R}/charts/app"
  echo "name: acme" >"${R}/project.yaml"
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
  adopted
  echo "root: acme.example.test" >"${R}/charts/app/values.dev.yaml"
  commit_all
  cd "${R}"
  run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"none"* ]]
}

@test "adopted repo: a placeholder in an identity file fails and names the line" {
  local mark
  adopted
  commit_all
  cd "${R}"
  for mark in "${DASH}" "${OLD}" "${OLD^^}" "your-""domain.example"; do
    printf 'a: b\nx: %s\n' "${mark}" >charts/app/values.prod.yaml
    run bash "${SCRIPT}"
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"charts/app/values.prod.yaml:2"* ]]
  done
}

# The setup guides keep the committed host on the placeholder domain: the deploy composes the real one from
# EDGE_DOMAIN. Only the two keys of edge.hosts, and only with a name of the project's own.
@test "adopted repo: a host of edge.hosts may keep the placeholder domain, nothing else may" {
  adopted
  local domain="your-""domain.example"
  printf 'edge:\n  hosts:\n    root: acme-dev.%s\n    api: acme-api-dev.%s # composed at deploy\n# the domain is %s\n' \
    "${domain}" "${domain}" "${domain}" >"${R}/charts/app/values.dev.yaml"
  printf 'edge:\n  hosts:\n    root: acme.%s\n' "${domain}" >"${R}/charts/app/values.qa.yaml"
  commit_all
  cd "${R}"
  run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"none"* ]]
  local line
  for line in "    root: ${DASH}-dev.${domain}" "    registry: registry.${domain}" "  OIDC_ISSUER: https://id.${domain}"; do
    printf 'a: b\n%s\n' "${line}" >charts/app/values.dev.yaml
    run bash "${SCRIPT}"
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"charts/app/values.dev.yaml:2"* ]]
  done
  rm charts/app/values.dev.yaml
  echo "root: acme.${domain}" >SECURITY.md
  run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"SECURITY.md:1"* ]]
}

@test "adopted repo: other files are the template's own and may name the placeholder" {
  adopted
  mkdir -p "${R}/scripts"
  echo "# ${DASH}" >"${R}/scripts/a.sh"
  echo "use ${OLD}" >"${R}/README.md"
  commit_all
  cd "${R}"
  run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
}

@test "adopted repo: a placeholder in a values file the adopter added fails and names the line" {
  adopted
  commit_all
  cd "${R}"
  local f
  for f in values.mycluster.yaml values.staging.yaml; do
    printf 'a: b\nroot: app.%s # ours\n' "your-""domain.example" >"charts/app/${f}"
    run bash "${SCRIPT}"
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"charts/app/${f}:2"* ]]
    rm "charts/app/${f}"
  done
}

@test "adopted repo: comments of an added values file and values.local.yaml may name the placeholder" {
  adopted
  printf '# copy of %s\nroot: acme.example.test # was %s\n' "${DASH}" "${DASH}" >"${R}/charts/app/values.staging.yaml"
  echo "tlsSecretName: ${DASH}-local-tls" >"${R}/charts/app/values.local.yaml"
  echo "root: acme.example.test" >"${R}/charts/app/values.dev.yaml"
  commit_all
  cd "${R}"
  run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"none"* ]]
}

@test "the check reads its files from identity-files.txt: a path added there is checked" {
  adopted
  echo "${OLD}" >"${R}/notes.txt"
  commit_all
  cd "${R}"
  run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  echo "notes.txt" >>infra/adapt/identity-files.txt
  run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"notes.txt:1"* ]]
}

@test "without the list the check fails, never 'none'" {
  adopted
  cd "${R}"
  run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"cannot read infra/adapt/identity-files.txt"* ]]
}

@test "a change that is not staged or committed is still checked (working tree, not the index)" {
  template
  commit_all
  git -C "${R}" -c user.email=t@t -c user.name=t commit -qm init
  echo "name: acme" >"${R}/project.yaml"
  echo "deploy ${DASH}" >"${R}/SECURITY.md"
  cd "${R}"
  run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"SECURITY.md:1"* ]]
}

@test "outside a git tree git grep fails: ::error:: with git's message, exit 1, no 'none'" {
  adopted
  rm -rf "${R}/.git"
  mkdir -p "${R}/infra/adapt"
  cp "$(dirname "${BATS_TEST_DIRNAME}")/../infra/adapt/identity-files.txt" "${R}/infra/adapt/"
  echo "deploy ${DASH} now" >"${R}/SECURITY.md"
  cd "${R}"
  GIT_CEILING_DIRECTORIES="${BATS_TEST_TMPDIR}" run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"::error::"*"git grep failed"* ]]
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
