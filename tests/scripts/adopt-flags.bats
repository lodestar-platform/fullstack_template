#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# adopt-flags.bats — the arguments, the adopt.conf parsing and the value checks of infra/adapt/adopt.sh,
# and what an unset optional key or a backup leaves. Each case adopts a small throwaway tree through
# ADAPT_ROOT and a temp adopt.conf.
# -----------------------------------------------------------------------------

# shellcheck disable=SC2016 # fixtures are single-quoted on purpose
bats_require_minimum_version 1.5.0

setup() {
  REPO="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  R="${BATS_TEST_TMPDIR}/repo"
  mkdir -p "${R}/.github"
  printf 'name: your-service-name\n' >"${R}/project.yaml"
  printf '* @your-org\n' >"${R}/.github/CODEOWNERS"
  printf 'see https://github.com/your-org/your-repo/security\n' >"${R}/SECURITY.md"
  export ADOPT_CONF="${BATS_TEST_TMPDIR}/adopt.conf" ADAPT_ROOT="${R}"
  write_conf
  cd "${BATS_TEST_TMPDIR}" || return 1
}

# KEY=value lines; SERVICE_NAME, DOMAIN and REGISTRY have defaults that a later line replaces.
write_conf() {
  printf '%s\n' 'SERVICE_NAME="demo"' 'DOMAIN="example.test"' 'REGISTRY="registry.example.test"' "$@" >"${ADOPT_CONF}"
}

adopt() { run bash "${REPO}/infra/adapt/adopt.sh" "$@"; }

untouched() {
  [ "$(cat "${R}/project.yaml")" = "name: your-service-name" ]
  [ "$(cat "${R}/.github/CODEOWNERS")" = "* @your-org" ]
  [ ! -e "${R}/.adapt-backup" ]
}

# ---- arguments ------------------------------------------------------------

@test "a plain run writes the name and keeps a backup of what it changed" {
  adopt
  [ "${status}" -eq 0 ]
  [ "$(cat "${R}/project.yaml")" = "name: demo" ]
  [[ "${output}" == *"Adoption complete. Backups in: ${R}/.adapt-backup/"* ]]
  local dir="${output##*Backups in: }"
  dir="${dir%%$'\n'*}"
  [ "$(cat "${dir}/project.yaml")" = "name: your-service-name" ]
  [ ! -e "${dir}/SECURITY.md" ] # unchanged, so not saved
}

@test "--dry-run changes nothing and creates no backup" {
  adopt --dry-run
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"Would change: project.yaml"* ]]
  [[ "${output}" == *"Adoption preview complete."* ]]
  untouched
}

@test "-h and --help print the usage, exit 0 and change nothing" {
  for flag in -h --help; do
    adopt "${flag}"
    [ "${status}" -eq 0 ]
    [[ "${output}" == *"Usage: infra/adapt/adopt.sh [--dry-run] [-h|--help]"* ]]
    untouched
  done
}

@test "-h works without a config" {
  ADOPT_CONF="${BATS_TEST_TMPDIR}/none.conf" adopt -h
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"Usage:"* ]]
}

@test "an unknown flag or a stray word exits 2, naming it, and changes nothing" {
  for arg in --bogus extra; do
    adopt "${arg}"
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"unknown argument: ${arg}"* ]]
    [[ "${output}" == *"Usage:"* ]]
    untouched
  done
}

@test "a missing config exits 1 and names it" {
  ADOPT_CONF="${BATS_TEST_TMPDIR}/none.conf" adopt
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"adoption config not found: ${BATS_TEST_TMPDIR}/none.conf"* ]]
  untouched
}

@test "no python exits 127 before anything is written" {
  PYTHON=no-such-python run -127 bash "${REPO}/infra/adapt/adopt.sh"
  [[ "${output}" == *"python3 is required to run the adapter"* ]]
  untouched
}

# ---- the config is read as data -------------------------------------------

@test "a command line in the config does not run, and the line is named" {
  write_conf "$(printf 'touch %q' "${BATS_TEST_TMPDIR}/ran")"
  for mode in --dry-run ""; do
    adopt ${mode:+"${mode}"}
    [ "${status}" -eq 1 ]
    [ ! -e "${BATS_TEST_TMPDIR}/ran" ]
    [[ "${output}" == *"${ADOPT_CONF}:4: not a KEY=value line"* ]]
    untouched
  done
}

@test "a value with \$( ), backticks, \${ } or a backslash is refused, not expanded" {
  for v in '$(touch ran1)' '`touch ran2`' '${HOME}' 'a\\b'; do
    write_conf "DOMAIN=\"${v}\""
    adopt
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"${ADOPT_CONF}:4: DOMAIN:"* ]]
    untouched
  done
  [ ! -e "${BATS_TEST_TMPDIR}/ran1" ]
  [ ! -e "${BATS_TEST_TMPDIR}/ran2" ]
}

@test "in single quotes too, \$, a backtick or a backslash is refused" {
  for v in 'a$b' 'a\1' 'a`b`' '$(x)' '${HOME}'; do
    write_conf "DOMAIN='${v}'"
    adopt
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"${ADOPT_CONF}:4: DOMAIN:"* ]]
    untouched
  done
}

@test "a comment after a quoted value needs a space before the #, as in a shell" {
  write_conf 'DOMAIN="example.test"#c'
  adopt
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"${ADOPT_CONF}:4: DOMAIN:"* ]]
  untouched
}

@test "the five keys come from the config only, not from the caller's environment" {
  REPOSITORY="SENTINEL-org/SENTINEL-repo" CODEOWNER="@SENTINEL" SERVICE_NAME=sentinel adopt
  [ "${status}" -eq 0 ]
  [[ "${output}" != *"SENTINEL"* && "${output}" != *"sentinel"* ]]
  [ "$(cat "${R}/project.yaml")" = "name: demo" ]
  [ "$(cat "${R}/.github/CODEOWNERS")" = "* @your-org" ]
}

@test "an unknown key is refused, naming it and the known keys" {
  write_conf 'DOMIAN="example.test"'
  adopt
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"${ADOPT_CONF}:4: unknown key DOMIAN (known: SERVICE_NAME DOMAIN REGISTRY REPOSITORY CODEOWNER)"* ]]
  untouched
}

@test "single quotes, bare words, comments, trailing comments and CRLF line ends are read" {
  printf '%s\r\n' '# a comment' '' 'SERVICE_NAME=demo   # the name' "DOMAIN='example.test'" \
    '  REGISTRY="registry.example.test" # where' 'REPOSITORY=' >"${ADOPT_CONF}"
  adopt
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"[adopt] SERVICE_NAME=demo  DOMAIN=example.test  REGISTRY=registry.example.test"* ]]
  [ "$(cat "${R}/project.yaml")" = "name: demo" ]
}

@test "a last line without a newline is read" {
  printf 'SERVICE_NAME="demo"\nDOMAIN="example.test"\nREGISTRY="registry.example.test"' >"${ADOPT_CONF}"
  adopt --dry-run
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"REGISTRY=registry.example.test"* ]]
}

# ---- the values -----------------------------------------------------------

@test "an empty SERVICE_NAME, DOMAIN or REGISTRY exits 1 and changes nothing" {
  for key in SERVICE_NAME DOMAIN REGISTRY; do
    write_conf "${key}=\"\""
    adopt
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"must set SERVICE_NAME, DOMAIN and REGISTRY"* ]]
    untouched
  done
}

@test "a SERVICE_NAME that is no identifier or gives no release name exits 1 and changes nothing" {
  for name in Bad-Name acme_ "a$(printf '%041d' 0)" app; do
    write_conf "SERVICE_NAME=\"${name}\""
    adopt
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"Invalid SERVICE_NAME '${name}'"* ]]
    untouched
  done
}

@test "a REPOSITORY without exactly one slash exits 1 and changes nothing" {
  for v in shop a/b/c acme/ /shop; do
    write_conf "REPOSITORY=\"${v}\""
    adopt
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"REPOSITORY must be owner/name"* ]]
    untouched
  done
}

@test "a CODEOWNER of another shape exits 1 and changes nothing" {
  for v in octocat @ @a/b/c '@ac me' a@b; do
    write_conf "CODEOWNER=\"${v}\""
    adopt
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"@org/team"* ]]
    untouched
  done
}

@test "a user, a team or an email is a code owner" {
  for v in @octocat @acme/core-team dev@example.test; do
    write_conf "CODEOWNER=\"${v}\""
    adopt
    [ "${status}" -eq 0 ]
    [ "$(cat "${R}/.github/CODEOWNERS")" = "* ${v}" ]
    [[ "${output}" != *"CODEOWNER is unset"* ]]
  done
}

# ---- what stays -----------------------------------------------------------

@test "unset REPOSITORY and CODEOWNER keep the placeholders, with the notice" {
  adopt
  [ "${status}" -eq 0 ]
  [ "$(cat "${R}/.github/CODEOWNERS")" = "* @your-org" ]
  grep -qF 'your-org/your-repo' "${R}/SECURITY.md"
  [[ "${output}" == *"NOTE: CODEOWNER is unset"* ]]
}

@test "unset REPOSITORY and CODEOWNER keep the values an earlier run wrote" {
  write_conf 'REPOSITORY="acme/shop"' 'CODEOWNER="@acme/core"'
  adopt
  [ "${status}" -eq 0 ]
  write_conf
  adopt
  [ "${status}" -eq 0 ]
  [ "$(cat "${R}/.github/CODEOWNERS")" = "* @acme/core" ]
  grep -qF 'github.com/acme/shop/security' "${R}/SECURITY.md"
  [[ "${output}" != *"CODEOWNER is unset"* ]]
}

@test "project.yaml keeps its comments and CRLF line ends" {
  printf '# the name\r\nname: "your-service-name" # mine\r\n' >"${R}/project.yaml"
  adopt
  [ "${status}" -eq 0 ]
  cmp "${R}/project.yaml" <(printf '# the name\r\nname: demo # mine\r\n')
}
