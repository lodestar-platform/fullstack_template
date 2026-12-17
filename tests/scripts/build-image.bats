#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# build-image.bats — scripts/ci/build-image.sh in a throwaway git repo against a stub docker: the argument check,
# the required labels, the buildx argv (build args, BUILD_DATE from the commit, PLATFORM), no push or login.
# -----------------------------------------------------------------------------

# shellcheck disable=SC2016 # stub bodies are single-quoted on purpose
bats_require_minimum_version 1.5.0

load lib/stubs

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  SCRIPT="$REPO_ROOT/scripts/ci/build-image.sh"
  stubs_init
  stub docker '[[ -z "${STUB_DOCKER_FAIL:-}" ]] || exit 9'
  export GIT_CEILING_DIRECTORIES="$BATS_TEST_TMPDIR"
  R="$BATS_TEST_TMPDIR/repo"
  mkdir -p "$R"
  git -C "$R" init -q
  GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.org GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.org \
    GIT_AUTHOR_DATE="2024-01-02T03:04:05Z" GIT_COMMITTER_DATE="2024-01-02T03:04:05Z" \
    git -C "$R" commit -q --allow-empty -m init
  REF="$(git -C "$R" rev-parse HEAD)"
  cd "$R" || return 1
  export SOURCE_URL=https://example.org/o/r VCS_REF="$REF" VCS_BRANCH=main
  unset PLATFORM
  ENTRY='{"id":"backend","dockerfile":"Dockerfile.backend","context":".","build_args":{"A":"1","B":"two words"}}'
}

@test "anything but two arguments is refused with the usage text and exit 2" {
  run bash "$SCRIPT"
  [ "$status" -eq 2 ]
  [[ "$output" == *"usage: build-image.sh <matrix-entry-json> <tag>"* ]]
  run bash "$SCRIPT" "$ENTRY" tag extra
  [ "$status" -eq 2 ]
  [ ! -s "$STUB_LOG" ]
}

@test "SOURCE_URL, VCS_REF and VCS_BRANCH are required, each named" {
  for v in SOURCE_URL VCS_REF VCS_BRANCH; do
    run env -u "$v" bash "$SCRIPT" "$ENTRY" img:t
    [ "$status" -eq 1 ]
    [[ "$output" == *"$v is required"* ]]
  done
  [ ! -s "$STUB_LOG" ]
}

@test "buildx loads into the local daemon with the file, tag, entry build args, the labels and the commit date" {
  run bash "$SCRIPT" "$ENTRY" img:t
  [ "$status" -eq 0 ]
  [ "$(stub_calls)" = "docker buildx build --load --file Dockerfile.backend --tag img:t --build-arg A=1 --build-arg B=two words --build-arg SOURCE_URL=https://example.org/o/r --build-arg VCS_REF=$REF --build-arg VCS_BRANCH=main --build-arg BUILD_DATE=2024-01-02T03:04:05Z ." ]
}

@test "an entry without build_args gets only the four label args" {
  run bash "$SCRIPT" '{"dockerfile":"Dockerfile.x","context":"ctx"}' img:t
  [ "$status" -eq 0 ]
  [ "$(stub_calls)" = "docker buildx build --load --file Dockerfile.x --tag img:t --build-arg SOURCE_URL=https://example.org/o/r --build-arg VCS_REF=$REF --build-arg VCS_BRANCH=main --build-arg BUILD_DATE=2024-01-02T03:04:05Z ctx" ]
}

@test "PLATFORM adds --platform before the context" {
  PLATFORM=linux/arm64 run bash "$SCRIPT" '{"dockerfile":"Dockerfile.x","context":"ctx"}' img:t
  [ "$status" -eq 0 ]
  [[ "$(stub_calls)" == *"--build-arg BUILD_DATE=2024-01-02T03:04:05Z --platform linux/arm64 ctx" ]]
}

@test "the build never pushes, logs in or caches" {
  run bash "$SCRIPT" "$ENTRY" img:t
  [ "$status" -eq 0 ]
  run ! stub_called "--push"
  run ! stub_called "login"
  run ! stub_called "cache"
}

@test "a VCS_REF that is no commit fails before docker runs" {
  VCS_REF=0000000000000000000000000000000000000000 run bash "$SCRIPT" "$ENTRY" img:t
  [ "$status" -ne 0 ]
  [ ! -s "$STUB_LOG" ]
}

@test "the exit status of docker is the script's" {
  STUB_DOCKER_FAIL=1 run bash "$SCRIPT" "$ENTRY" img:t
  [ "$status" -eq 9 ]
}
