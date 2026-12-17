#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# hadolint-script.bats — scripts/ci/hadolint.sh in a throwaway git repo against a stub hadolint: which tracked
# files it lints, their order, the empty case and the verdict.
# -----------------------------------------------------------------------------

# shellcheck disable=SC2016 # stub bodies are single-quoted on purpose
bats_require_minimum_version 1.5.0

load lib/stubs

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  SCRIPT="$ROOT/scripts/ci/hadolint.sh"
  stubs_init
  stub hadolint 'exit "${STUB_HADOLINT_RC:-0}"'
  export GIT_CEILING_DIRECTORIES="$BATS_TEST_TMPDIR"
  R="$BATS_TEST_TMPDIR/repo"
  mkdir -p "$R"
  git -C "$R" init -q
  cd "$R" || return 1
}

track() { mkdir -p "$(dirname "$1")"; echo "FROM scratch" > "$1"; git add "$1"; }

@test "no tracked Dockerfile fails with exit 1 and no hadolint call" {
  run bash "$SCRIPT"
  [ "$status" -eq 1 ]
  [ "$output" = "hadolint: no tracked Dockerfiles" ]
  [ ! -s "$STUB_LOG" ]
}

@test "every tracked Dockerfile form is linted once, in C order" {
  track Dockerfile.frontend
  track Dockerfile
  track sub/dir/Dockerfile.dev
  track tools/app.Dockerfile
  track Aardvark/Dockerfile
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "hadolint: 5 Dockerfile(s)" ]
  [ "$(stub_calls)" = "hadolint Aardvark/Dockerfile Dockerfile Dockerfile.frontend sub/dir/Dockerfile.dev tools/app.Dockerfile" ]
}

# quirk: glob matches Dockerfile-*.md; review in T2 (the gap table does not list it)
@test "an untracked Dockerfile is not linted, but a tracked docs file named Dockerfile-*.md is (quirk of the */Dockerfile* glob)" {
  track Dockerfile
  echo "FROM scratch" > Dockerfile.untracked
  track docs/Dockerfile-notes.md
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(stub_calls)" = "hadolint Dockerfile docs/Dockerfile-notes.md" ]
}

@test "the exit status of hadolint is the gate's verdict" {
  track Dockerfile
  STUB_HADOLINT_RC=3 run bash "$SCRIPT"
  [ "$status" -eq 3 ]
}
