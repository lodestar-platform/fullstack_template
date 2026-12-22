#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# adopt-flags.bats -- characterization tests (T1c, "tests" tag) for the arguments and
# exit codes of infra/adapt/adopt.sh. adopt.bats pins the .template-version record;
# this file pins what a flag does to the tree, the config checks and the exit codes.
# Each case adapts a throwaway tree through ADAPT_ROOT and a temp adopt.conf; the
# placeholder is spelled in two pieces so the adapt tooling never rewrites this file.
# Bugs are tagged "# bug: fixed in T2x".
# -----------------------------------------------------------------------------

# shellcheck disable=SC2016 # stub bodies and fixtures are single-quoted on purpose
bats_require_minimum_version 1.5.0

OLD="your_""service_name"

setup() {
  REPO="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  R="${BATS_TEST_TMPDIR}/repo"
  mkdir -p "${R}"
  printf 'service %s here\n' "${OLD}" >"${R}/notes.md"
  # a fixture of our own: the repo's pyproject names the adopted service in an adopted copy, and the old name is read from it
  printf '[project]\nname = "%s"\n' "${OLD}" >"${R}/pyproject.toml"
  printf '{\n  ".": "4.2.0"\n}\n' >"${R}/.release-please-manifest.json"
  cp "${REPO}/release-please-config.json" "${R}/"
  # no Makefile and no charts in the tree: the helm and ruff steps stay out of the way
  export ADOPT_CONF="${BATS_TEST_TMPDIR}/adopt.conf" ADAPT_ROOT="${R}"
  write_conf demo
  cd "${BATS_TEST_TMPDIR}" || return 1
}

write_conf() { # NAME
  printf 'SERVICE_NAME="%s"\nDOMAIN="example.test"\nREGISTRY="registry.example.test"\n' "$1" >"${ADOPT_CONF}"
}

@test "a plain run rewrites the tree and keeps a backup" {
  run bash "${REPO}/infra/adapt/adopt.sh"
  [ "${status}" -eq 0 ]
  [ "$(cat "${R}/notes.md")" = "service demo here" ]
  [ -d "${R}/.adapt-backup" ]
  [[ "${output}" == *"Adoption complete. Backups in: ${R}/.adapt-backup/"* ]]
}

@test "--dry-run changes nothing and creates no backup" {
  run bash "${REPO}/infra/adapt/adopt.sh" --dry-run
  [ "${status}" -eq 0 ]
  [ "$(cat "${R}/notes.md")" = "service ${OLD} here" ]
  [ ! -e "${R}/.adapt-backup" ]
  [[ "${output}" == *"Adoption preview complete."* ]]
}

@test "-h and --help print the usage, exit 0 and change nothing" {
  for flag in -h --help; do
    run bash "${REPO}/infra/adapt/adopt.sh" "${flag}"
    [ "${status}" -eq 0 ]
    [[ "${output}" == *"Usage: infra/adapt/adopt.sh [--dry-run] [-h|--help]"* ]]
    [ "$(cat "${R}/notes.md")" = "service ${OLD} here" ]
    [ ! -e "${R}/.adapt-backup" ]
  done
}

@test "-h works without a config" {
  ADOPT_CONF="${BATS_TEST_TMPDIR}/none.conf" run bash "${REPO}/infra/adapt/adopt.sh" -h
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"Usage:"* ]]
}

@test "an unknown flag or a stray word exits 2, naming it, and changes nothing" {
  for arg in --bogus extra; do
    run bash "${REPO}/infra/adapt/adopt.sh" "${arg}"
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"unknown argument: ${arg}"* ]]
    [[ "${output}" == *"Usage:"* ]]
    [ "$(cat "${R}/notes.md")" = "service ${OLD} here" ]
    [ ! -e "${R}/.adapt-backup" ]
  done
}

@test "a missing config exits 1 and names it" {
  ADOPT_CONF="${BATS_TEST_TMPDIR}/none.conf" run bash "${REPO}/infra/adapt/adopt.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"adoption config not found: ${BATS_TEST_TMPDIR}/none.conf"* ]]
  [ "$(cat "${R}/notes.md")" = "service ${OLD} here" ]
}

@test "an empty DOMAIN exits 1 and changes nothing" {
  printf 'SERVICE_NAME="demo"\nDOMAIN=""\nREGISTRY="registry.example.test"\n' >"${ADOPT_CONF}"
  run bash "${REPO}/infra/adapt/adopt.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"adopt.conf must set SERVICE_NAME, DOMAIN and REGISTRY"* ]]
  [ ! -e "${R}/.adapt-backup" ]
}

@test "an invalid SERVICE_NAME exits 1 and changes nothing" {
  write_conf "Bad-Name"
  run bash "${REPO}/infra/adapt/adopt.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"Invalid SERVICE_NAME 'Bad-Name'"* ]]
  [ ! -e "${R}/.adapt-backup" ]
}

@test "no python exits 127 before anything is written" {
  PYTHON=no-such-python run -127 bash "${REPO}/infra/adapt/adopt.sh"
  [[ "${output}" == *"python3 is required to run the adapter"* ]]
  [ ! -e "${R}/.adapt-backup" ]
}

@test "the config is read as data: a command in it does not run, and the line is named" {
  printf 'touch %q\n' "${BATS_TEST_TMPDIR}/ran" >>"${ADOPT_CONF}"
  for mode in --dry-run ""; do
    run bash "${REPO}/infra/adapt/adopt.sh" ${mode:+"${mode}"}
    [ "${status}" -eq 1 ]
    [ ! -e "${BATS_TEST_TMPDIR}/ran" ]
    [[ "${output}" == *"${ADOPT_CONF}:4: not a KEY=value line"* ]]
    [ "$(cat "${R}/notes.md")" = "service ${OLD} here" ]
    [ ! -e "${R}/.adapt-backup" ]
  done
}

@test "a value with \$( ), backticks, \${ } or a backslash is refused, not expanded" {
  for v in '$(touch ran1)' '`touch ran2`' '${HOME}' 'a\\b'; do
    printf 'SERVICE_NAME="demo"\nDOMAIN="%s"\nREGISTRY="registry.example.test"\n' "${v}" >"${ADOPT_CONF}"
    run bash "${REPO}/infra/adapt/adopt.sh"
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"${ADOPT_CONF}:2: DOMAIN:"* ]]
    [ "$(cat "${R}/notes.md")" = "service ${OLD} here" ]
    [ ! -e "${R}/.adapt-backup" ]
  done
  [ ! -e "${BATS_TEST_TMPDIR}/ran1" ]
  [ ! -e "${BATS_TEST_TMPDIR}/ran2" ]
}

@test "in single quotes too, \$, a backtick or a backslash is refused (later steps use the value as a regex replacement)" {
  for v in 'a$b' 'a\1' 'a`b`'; do
    printf 'SERVICE_NAME="demo"\nDOMAIN=%s\nREGISTRY="registry.example.test"\n' "'${v}'" >"${ADOPT_CONF}"
    run bash "${REPO}/infra/adapt/adopt.sh"
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"${ADOPT_CONF}:2: DOMAIN:"* ]]
    [ "$(cat "${R}/notes.md")" = "service ${OLD} here" ]
    [ ! -e "${R}/.adapt-backup" ]
  done
}

@test "a comment after a quoted value needs a space before the #, as in a shell" {
  printf 'SERVICE_NAME="demo"\nDOMAIN="example.test"#c\nREGISTRY="registry.example.test"\n' >"${ADOPT_CONF}"
  run bash "${REPO}/infra/adapt/adopt.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"${ADOPT_CONF}:2: DOMAIN:"* ]]
  [ ! -e "${R}/.adapt-backup" ]
}

@test "the five keys come from the config only, not from the caller's environment" {
  REPOSITORY="SENTINEL-org/SENTINEL-repo" CODEOWNER="@SENTINEL" run bash "${REPO}/infra/adapt/adopt.sh" --dry-run
  [ "${status}" -eq 0 ]
  [[ "${output}" != *"SENTINEL"* ]]
}

@test "an unknown key is refused, naming it and the known keys" {
  printf 'DOMIAN="example.test"\n' >>"${ADOPT_CONF}"
  run bash "${REPO}/infra/adapt/adopt.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"${ADOPT_CONF}:4: unknown key DOMIAN (known: SERVICE_NAME DOMAIN REGISTRY REPOSITORY CODEOWNER)"* ]]
  [ "$(cat "${R}/notes.md")" = "service ${OLD} here" ]
  [ ! -e "${R}/.adapt-backup" ]
}

@test "single quotes, bare words, comments, trailing comments and CRLF line ends are read" {
  printf '%s\r\n' '# a comment' '' 'SERVICE_NAME=demo   # the name' "DOMAIN='example.test'" \
    '  REGISTRY="registry.example.test" # where' 'REPOSITORY=' >"${ADOPT_CONF}"
  run bash "${REPO}/infra/adapt/adopt.sh"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"[adopt] SERVICE_NAME=demo  DOMAIN=example.test  REGISTRY=registry.example.test"* ]]
  [ "$(cat "${R}/notes.md")" = "service demo here" ]
}

@test "a last line without a newline is read" {
  printf 'SERVICE_NAME="demo"\nDOMAIN="example.test"\nREGISTRY="registry.example.test"' >"${ADOPT_CONF}"
  run bash "${REPO}/infra/adapt/adopt.sh" --dry-run
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"REGISTRY=registry.example.test"* ]]
}
