#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# deprecated-script-names.bats -- the two snake_case adopter scripts keep working at their old
# paths for one minor release (NAMING.md class B): run_backend.sh and
# infra/adapt/replace_service_name.sh are wrappers that warn once on stderr and exec the
# kebab-case script. Remove this file with the wrappers.
# -----------------------------------------------------------------------------

# shellcheck disable=SC2016 # the stub body is single-quoted on purpose
bats_require_minimum_version 1.5.0

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  unset OLD_NAME DRY_RUN ADAPT_ROOT INCLUDE_EXTS EXCLUDE_DIRS
  cd "${BATS_TEST_TMPDIR}" || return 1
}

# A wrapper copied beside a stub new script that prints one argument per line, stdin and a variable.
stubbed() { # <wrapper path in repo> <new file name> [dir]
  d="${3:-${BATS_TEST_TMPDIR}/s}"
  mkdir -p "${d}"
  cp "${ROOT}/$1" "${d}/"
  printf '#!/usr/bin/env bash\nprintf "arg:%%s\\n" "$@"\ncat\nprintf "env:%%s\\n" "$PASS"\nexit 7\n' \
    >"${d}/$2"
}

WARN="⚠ run_backend.sh is deprecated and goes at the next minor release: use run-backend.sh"

@test "run_backend.sh warns once, passes arguments, stdin, environment and the exit status" {
  stubbed run_backend.sh run-backend.sh
  PASS=yes run --separate-stderr bash -c 'echo in | bash s/run_backend.sh a "b c"'
  [ "${status}" -eq 7 ]
  [ "${lines[0]}" = "arg:a" ]
  [ "${lines[1]}" = "arg:b c" ]
  [ "${lines[2]}" = "in" ]
  [ "${lines[3]}" = "env:yes" ]
  [ "${stderr}" = "${WARN}" ]
}

@test "run_backend.sh works under sh" {
  stubbed run_backend.sh run-backend.sh
  run --separate-stderr sh s/run_backend.sh x </dev/null
  [ "${status}" -eq 7 ]
  [ "${lines[0]}" = "arg:x" ]
  [ "${stderr}" = "${WARN}" ]
}

@test "run_backend.sh works from a path with a space" {
  stubbed run_backend.sh run-backend.sh "${BATS_TEST_TMPDIR}/a b"
  run --separate-stderr bash "${BATS_TEST_TMPDIR}/a b/run_backend.sh" x </dev/null
  [ "${status}" -eq 7 ]
  [ "${lines[0]}" = "arg:x" ]
  [ "${stderr}" = "${WARN}" ]
}

@test "run_backend.sh through a symlink from another directory, run from a third, under bash and sh" {
  stubbed run_backend.sh run-backend.sh "${BATS_TEST_TMPDIR}/real"
  mkdir -p "${BATS_TEST_TMPDIR}/link" "${BATS_TEST_TMPDIR}/cwd"
  ln -s "${BATS_TEST_TMPDIR}/real/run_backend.sh" "${BATS_TEST_TMPDIR}/link/abs"
  ln -s ../real/run_backend.sh "${BATS_TEST_TMPDIR}/link/rel"
  ln -s abs "${BATS_TEST_TMPDIR}/link/chain"
  cd "${BATS_TEST_TMPDIR}/cwd"
  for l in abs rel chain; do
    for sh in bash sh; do
      run --separate-stderr "${sh}" "${BATS_TEST_TMPDIR}/link/${l}" x </dev/null
      [ "${status}" -eq 7 ]
      [ "${lines[0]}" = "arg:x" ]
      [ "${stderr}" = "${WARN}" ]
    done
  done
}

@test "replace_service_name.sh warns once and --help reaches the new script" {
  run --separate-stderr bash "${ROOT}/infra/adapt/replace_service_name.sh" --help
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"Usage: infra/adapt/replace-service-name.sh [options]"* ]]
  [ "${stderr}" = "⚠ infra/adapt/replace_service_name.sh is deprecated and goes at the next minor release: use infra/adapt/replace-service-name.sh" ]
}

@test "replace_service_name.sh passes the exit status (2) of an invalid option, also under sh" {
  run --separate-stderr sh "${ROOT}/infra/adapt/replace_service_name.sh" --bogus
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"Unknown option: --bogus"* ]]
  [ "${stderr%%$'\n'*}" = "⚠ infra/adapt/replace_service_name.sh is deprecated and goes at the next minor release: use infra/adapt/replace-service-name.sh" ]
}

@test "replace_service_name.sh reaches bash before its first bash-only option" {
  run -0 grep -nE 'BASH_VERSION|^set -E' "${ROOT}/infra/adapt/replace_service_name.sh"
  [[ "${lines[0]}" == *BASH_VERSION*"exec bash"* ]]
  [[ "${lines[1]}" == *"set -Eeuo pipefail" ]]
}

@test "an adapt run in a temp copy leaves both script names and both wrappers intact" {
  C="${BATS_TEST_TMPDIR}/copy"
  mkdir -p "${C}/infra/adapt"
  cp "${ROOT}"/infra/adapt/* "${C}/infra/adapt/" 2>/dev/null || true
  cp "${ROOT}/run_backend.sh" "${ROOT}/run-backend.sh" "${C}/"
  before="$(cat "${C}/run_backend.sh" "${C}/infra/adapt/replace_service_name.sh")"
  run bash "${C}/infra/adapt/replace-service-name.sh" -n acme -o "your_""service_name" -r "${C}"
  [ "${status}" -eq 0 ]
  for f in run_backend.sh run-backend.sh infra/adapt/replace_service_name.sh infra/adapt/replace-service-name.sh; do
    [ -x "${C}/${f}" ]
  done
  [ "${before}" = "$(cat "${C}/run_backend.sh" "${C}/infra/adapt/replace_service_name.sh")" ]
  run ! grep -q "your_""service_name" "${C}/run-backend.sh"
}
