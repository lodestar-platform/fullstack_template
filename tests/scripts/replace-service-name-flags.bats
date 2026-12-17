#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# replace-service-name-flags.bats -- characterization tests (T1c, "tests" tag) for the
# arguments and exit codes of infra/adapt/replace_service_name.sh. adapt.bats (in
# infra/security/local/tests) pins the rewrite itself and only asserts "non-zero" for
# bad input; this file pins the codes and the messages. The placeholder is spelled in
# two pieces so the adapt tooling never rewrites this file. Bugs: "# bug: fixed in T2x".
# -----------------------------------------------------------------------------

# shellcheck disable=SC2016 # stub bodies and fixtures are single-quoted on purpose
bats_require_minimum_version 1.5.0

OLD="your_""service_name"

setup() {
  SCRIPT="$(cd "$BATS_TEST_DIRNAME/../../infra/adapt" && pwd)/replace_service_name.sh"
  R="$BATS_TEST_TMPDIR/repo"
  mkdir -p "$R"
  printf 'service %s here\n' "$OLD" > "$R/notes.md"
  unset OLD_NAME DRY_RUN ADAPT_ROOT INCLUDE_EXTS EXCLUDE_DIRS
  cd "$BATS_TEST_TMPDIR" || return 1
}

@test "-h and --help print the usage on stdout and exit 0" {
  run bash "$SCRIPT" -h
  [ "$status" -eq 0 ]
  [[ "$output" == *"Usage: infra/adapt/replace_service_name.sh [options]"* ]]
  run bash "$SCRIPT" --help
  [ "$status" -eq 0 ]
}

@test "a run without --new-name exits 1" {
  run -1 bash "$SCRIPT" --root "$R"
  [[ "$output" == *"Missing --new-name"* ]]
}

@test "an invalid name exits 1 and changes nothing" {
  run -1 bash "$SCRIPT" --root "$R" -n Bad-Name
  [[ "$output" == *"Invalid --new-name 'Bad-Name'"* ]]
  [ ! -e "$R/.adapt-backup" ]
  [ "$(cat "$R/notes.md")" = "service $OLD here" ]
}

@test "an unknown option exits 1 with the usage after the message" { # quirk: not in the gap table (infra S10 wants 2); review in T2i
  run -1 bash "$SCRIPT" --bogus
  [[ "$output" == *"Unknown option: --bogus"* ]]
  [[ "$output" == *"Usage: infra/adapt/replace_service_name.sh"* ]]
}

@test "-n with no value dies on an unbound \$2: exit 1 with bash's message" { # quirk: not in the gap table (infra S10); review in T2i
  run -1 bash "$SCRIPT" -n
  [[ "$output" == *"\$2: unbound variable"* ]]
}

@test "a real run renames the tree and backs it up under the root" {
  run bash "$SCRIPT" --root "$R" -n demo
  [ "$status" -eq 0 ]
  [ "$(cat "$R/notes.md")" = "service demo here" ]
  [[ "$output" == *"Service name adaptation completed. Backups in: $R/.adapt-backup/"* ]]
}

@test "--dry-run, and DRY_RUN=true in the environment, change nothing" {
  run bash "$SCRIPT" --root "$R" -n demo --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"dry-run: no files were modified"* ]]
  DRY_RUN=true run bash "$SCRIPT" --root "$R" -n demo
  [ "$status" -eq 0 ]
  [ "$(cat "$R/notes.md")" = "service $OLD here" ]
  [ ! -e "$R/.adapt-backup" ]
}
