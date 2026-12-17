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
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  unset OLD_NAME DRY_RUN ADAPT_ROOT INCLUDE_EXTS EXCLUDE_DIRS
  cd "$BATS_TEST_TMPDIR" || return 1
}

# A wrapper copied beside a stub new script that prints its arguments, stdin and a variable.
stubbed() { # <wrapper path in repo> <new file name>
  mkdir -p "$BATS_TEST_TMPDIR/s"
  cp "$ROOT/$1" "$BATS_TEST_TMPDIR/s/"
  printf '#!/usr/bin/env bash\nprintf "args:%%s\\n" "$*"\ncat\nprintf "env:%%s\\n" "$PASS"\nexit 7\n' \
    > "$BATS_TEST_TMPDIR/s/$2"
}

@test "run_backend.sh warns once, passes arguments, stdin, environment and the exit status" {
  stubbed run_backend.sh run-backend.sh
  PASS=yes run --separate-stderr bash -c 'echo in | bash s/run_backend.sh a "b c"'
  [ "$status" -eq 7 ]
  [[ "$output" == *"args:a b c"* && "$output" == *"in"* && "$output" == *"env:yes"* ]]
  [ "$stderr" = "⚠ run_backend.sh is deprecated and goes at the next minor release: use run-backend.sh" ]
}

@test "run_backend.sh works under sh" {
  stubbed run_backend.sh run-backend.sh
  run --separate-stderr sh s/run_backend.sh x </dev/null
  [ "$status" -eq 7 ]
  [[ "$output" == *"args:x"* ]]
  [[ "$stderr" == "⚠ run_backend.sh is deprecated"* ]]
}

@test "replace_service_name.sh warns once and --help reaches the new script" {
  run --separate-stderr bash "$ROOT/infra/adapt/replace_service_name.sh" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"Usage: infra/adapt/replace-service-name.sh [options]"* ]]
  [ "$stderr" = "⚠ infra/adapt/replace_service_name.sh is deprecated and goes at the next minor release: use infra/adapt/replace-service-name.sh" ]
}

@test "replace_service_name.sh passes the exit status of an invalid option, also under sh" {
  run --separate-stderr sh "$ROOT/infra/adapt/replace_service_name.sh" --bogus
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"Unknown option: --bogus"* ]]
  [[ "$stderr" == "⚠ infra/adapt/replace_service_name.sh is deprecated"* ]]
}

@test "an adapt run in a temp copy leaves both script names and both wrappers intact" {
  C="$BATS_TEST_TMPDIR/copy"
  mkdir -p "$C/infra/adapt"
  cp "$ROOT"/infra/adapt/* "$C/infra/adapt/" 2>/dev/null || true
  cp "$ROOT/run_backend.sh" "$ROOT/run-backend.sh" "$C/"
  before="$(cat "$C/run_backend.sh" "$C/infra/adapt/replace_service_name.sh")"
  run bash "$C/infra/adapt/replace-service-name.sh" -n acme -o "your_""service_name" -r "$C"
  [ "$status" -eq 0 ]
  for f in run_backend.sh run-backend.sh infra/adapt/replace_service_name.sh infra/adapt/replace-service-name.sh; do
    [ -x "$C/$f" ]
  done
  [ "$before" = "$(cat "$C/run_backend.sh" "$C/infra/adapt/replace_service_name.sh")" ]
  run ! grep -q "your_""service_name" "$C/run-backend.sh"
}
