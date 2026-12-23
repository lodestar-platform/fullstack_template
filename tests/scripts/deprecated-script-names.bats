#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# deprecated-script-names.bats -- the snake_case adopter script keeps working at its old path for
# one minor release (NAMING.md class B): run_backend.sh is a wrapper that warns once on stderr and
# execs the kebab-case script. Remove this file with the wrapper.
# -----------------------------------------------------------------------------

# shellcheck disable=SC2016 # the stub body is single-quoted on purpose
bats_require_minimum_version 1.5.0

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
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
