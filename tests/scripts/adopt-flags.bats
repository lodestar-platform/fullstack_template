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
  REPO="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  R="$BATS_TEST_TMPDIR/repo"
  mkdir -p "$R"
  printf 'service %s here\n' "$OLD" > "$R/notes.md"
  # a fixture of our own: the repo's pyproject names the adopted service in an adopted copy, and the old name is read from it
  printf '[project]\nname = "%s"\n' "$OLD" > "$R/pyproject.toml"
  printf '{\n  ".": "4.2.0"\n}\n' > "$R/.release-please-manifest.json"
  cp "$REPO/release-please-config.json" "$R/"
  # no Makefile and no charts in the tree: the helm and ruff steps stay out of the way
  export ADOPT_CONF="$BATS_TEST_TMPDIR/adopt.conf" ADAPT_ROOT="$R"
  write_conf demo
  cd "$BATS_TEST_TMPDIR" || return 1
}

write_conf() { # NAME
  printf 'SERVICE_NAME="%s"\nDOMAIN="example.test"\nREGISTRY="registry.example.test"\n' "$1" > "$ADOPT_CONF"
}

@test "a plain run rewrites the tree and keeps a backup" {
  run bash "$REPO/infra/adapt/adopt.sh"
  [ "$status" -eq 0 ]
  [ "$(cat "$R/notes.md")" = "service demo here" ]
  [ -d "$R/.adapt-backup" ]
  [[ "$output" == *"Adoption complete. Backups in: $R/.adapt-backup/"* ]]
}

@test "--dry-run changes nothing and creates no backup" {
  run bash "$REPO/infra/adapt/adopt.sh" --dry-run
  [ "$status" -eq 0 ]
  [ "$(cat "$R/notes.md")" = "service $OLD here" ]
  [ ! -e "$R/.adapt-backup" ]
  [[ "$output" == *"Adoption preview complete."* ]]
}

@test "-h is not a help flag: it applies the adoption" { # bug: fixed in T2b (-h prints usage, exit 0, tree unchanged)
  run bash "$REPO/infra/adapt/adopt.sh" -h
  [ "$status" -eq 0 ]
  [ "$(cat "$R/notes.md")" = "service demo here" ]
  [ -d "$R/.adapt-backup" ]
}

@test "an unknown flag is ignored and applies the adoption" { # bug: fixed in T2b (exit 2, tree unchanged)
  run bash "$REPO/infra/adapt/adopt.sh" --bogus
  [ "$status" -eq 0 ]
  [ "$(cat "$R/notes.md")" = "service demo here" ]
  [ -d "$R/.adapt-backup" ]
}

@test "a missing config exits 1 and names it" {
  ADOPT_CONF="$BATS_TEST_TMPDIR/none.conf" run bash "$REPO/infra/adapt/adopt.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"adoption config not found: $BATS_TEST_TMPDIR/none.conf"* ]]
  [ "$(cat "$R/notes.md")" = "service $OLD here" ]
}

@test "an empty DOMAIN exits 1 and changes nothing" {
  printf 'SERVICE_NAME="demo"\nDOMAIN=""\nREGISTRY="registry.example.test"\n' > "$ADOPT_CONF"
  run bash "$REPO/infra/adapt/adopt.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"adopt.conf must set SERVICE_NAME, DOMAIN and REGISTRY"* ]]
  [ ! -e "$R/.adapt-backup" ]
}

@test "an invalid SERVICE_NAME exits 1 and changes nothing" {
  write_conf "Bad-Name"
  run bash "$REPO/infra/adapt/adopt.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Invalid SERVICE_NAME 'Bad-Name'"* ]]
  [ ! -e "$R/.adapt-backup" ]
}

@test "no python exits 127 before anything is written" {
  PYTHON=no-such-python run -127 bash "$REPO/infra/adapt/adopt.sh"
  [ "$status" -eq 127 ]
  [[ "$output" == *"python3 is required to run the adapter"* ]]
  [ ! -e "$R/.adapt-backup" ]
}

@test "the config is sourced, so any code in it runs" { # bug: fixed in T2b
  printf 'touch %q\n' "$BATS_TEST_TMPDIR/ran" >> "$ADOPT_CONF"
  run bash "$REPO/infra/adapt/adopt.sh" --dry-run
  [ "$status" -eq 0 ]
  [ -e "$BATS_TEST_TMPDIR/ran" ]
}
