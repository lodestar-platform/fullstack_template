#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# shell-lint.bats — scripts/ci/shell-lint.sh in a throwaway git repo against a stub shellcheck: discovery
# through git ls-files, the order, the bats dialect, the verdict and the optional binary argument.
# -----------------------------------------------------------------------------

# shellcheck disable=SC2016 # stub bodies are single-quoted on purpose
bats_require_minimum_version 1.5.0

load lib/stubs

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  SCRIPT="$REPO_ROOT/scripts/ci/shell-lint.sh"
  stubs_init
  # exits with STUB_SC_SH_RC for a plain-script run, STUB_SC_BATS_RC for the "-s bash" run
  stub shellcheck 'if [[ "${1:-}" == -s ]]; then exit "${STUB_SC_BATS_RC:-0}"; else exit "${STUB_SC_SH_RC:-0}"; fi'
  export GIT_CEILING_DIRECTORIES="$BATS_TEST_TMPDIR"
  R="$BATS_TEST_TMPDIR/repo"
  mkdir -p "$R"
  git -C "$R" init -q
  cd "$R" || return 1
}

track() { mkdir -p "$(dirname "$1")"; echo "echo hi" > "$1"; git add "$1"; }

@test "nothing tracked: exit 1 and no shellcheck call" {
  run bash "$SCRIPT"
  [ "$status" -eq 1 ]
  [ "$output" = "no shell scripts tracked by git" ]
  [ ! -s "$STUB_LOG" ]
}

@test "scripts first in C order, then the bats files parsed as bash, after a count banner" {
  track b.sh
  track B.sh
  track dir/a.sh
  track z.bats
  track tests/a.bats
  echo "echo hi" > untracked.sh
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "shellchecking 3 *.sh and 2 *.bats (default level; .bats as bash)" ]
  [ "$(sed -n 1p "$STUB_LOG")" = "shellcheck B.sh b.sh dir/a.sh" ]
  [ "$(sed -n 2p "$STUB_LOG")" = "shellcheck -s bash tests/a.bats z.bats" ]
  [ "$(wc -l < "$STUB_LOG")" -eq 2 ]
}

@test "only bats files: one call, in the bash dialect" {
  track a.bats
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(stub_calls)" = "shellcheck -s bash a.bats" ]
}

@test "only scripts: one call, in the default dialect" {
  track a.sh
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(stub_calls)" = "shellcheck a.sh" ]
}

@test "a finding in the scripts is the verdict, and the bats files are not reached" {
  track a.sh
  track a.bats
  STUB_SC_SH_RC=1 run bash "$SCRIPT"
  [ "$status" -eq 1 ]
  [ "$(wc -l < "$STUB_LOG")" -eq 1 ]
}

@test "a finding in the bats files is the verdict, with shellcheck's own status" {
  track a.sh
  track a.bats
  STUB_SC_BATS_RC=4 run bash "$SCRIPT"
  [ "$status" -eq 4 ]
}

@test "the first argument names the shellcheck binary" {
  track a.sh
  printf '#!/usr/bin/env bash\necho "custom $*" >> "$STUB_LOG"\n' > "$BATS_TEST_TMPDIR/sc2"
  chmod +x "$BATS_TEST_TMPDIR/sc2"
  run bash "$SCRIPT" "$BATS_TEST_TMPDIR/sc2"
  [ "$status" -eq 0 ]
  [ "$(stub_calls)" = "custom a.sh" ]
}
