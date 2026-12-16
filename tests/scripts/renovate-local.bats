#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# renovate-local.bats — scripts/renovate-local.sh: the pinned Renovate image runs read-only and lookup-only,
# the token goes by name, the summary lists each update and each lookup failure, and --strict fails on a
# lookup failure or an invalid config. docker is a stub that records its arguments, one per line, and prints
# the fixture named by STUB_LOG as the Renovate log; the real image runs in the main loop and in CI.
# -----------------------------------------------------------------------------

bats_require_minimum_version 1.5.0

IMAGE="ghcr.io/renovatebot/renovate:45.24.1@sha256:e7c8403548eb8ca00d2612014a21ef0bf661dd1742bbc0aedf7ddc7c17a1142b"

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  SCRIPT="$ROOT/scripts/renovate-local.sh"
  FIX="$BATS_TEST_DIRNAME/fixtures/renovate"
  STUBS="$BATS_TEST_TMPDIR/bin"
  export ARGS="$BATS_TEST_TMPDIR/docker.args"
  export STUB_LOG="$FIX/ok.jsonl"
  unset RENOVATE_GITHUB_COM_TOKEN RENOVATE_IMAGE
  mkdir -p "$STUBS"
  cat > "$STUBS/docker" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$ARGS"
[[ "${STUB_EXIT:-0}" == 0 ]] || exit "$STUB_EXIT"
[[ "$1" == run ]] && cat "$STUB_LOG"
exit 0
SH
  chmod +x "$STUBS/docker"
  PATH="$STUBS:$PATH"
  # A repository copy of the script, so tests can place it in a path of their choosing.
  OUTLOG="$BATS_TEST_TMPDIR/dry.jsonl"
}

# A copy of the script (with its _lib.sh) under $1, standing in for a checkout; the script finds its repo from its own path.
checkout() {
  mkdir -p "$1/scripts"
  cp "$ROOT/scripts/renovate-local.sh" "$ROOT/scripts/_lib.sh" "$1/scripts/"
}

@test "validate runs the pinned image with the validator" {
  run bash "$SCRIPT" validate
  [ "$status" -eq 0 ]
  grep -Fxq "$IMAGE" "$ARGS"
  grep -Fxq renovate-config-validator "$ARGS"
  grep -Fxq -- --strict "$ARGS"
  grep -Eq ':/repo:ro$' "$ARGS"
}

@test "dry run is lookup only on the local platform" {
  run bash "$SCRIPT" dry-run --log "$OUTLOG"
  [ "$status" -eq 0 ]
  grep -Fxq RENOVATE_PLATFORM=local "$ARGS"
  grep -Fxq RENOVATE_DRY_RUN=lookup "$ARGS"
  grep -Fxq RENOVATE_ONBOARDING=false "$ARGS"
}

@test "include globs become a json array" {
  run bash "$SCRIPT" dry-run --log "$OUTLOG" --include 'Dockerfile.*' --include 'frontend/package.json'
  [ "$status" -eq 0 ]
  grep -Fxq 'RENOVATE_INCLUDE_PATHS=["Dockerfile.*","frontend/package.json"]' "$ARGS"
}

@test "the token is passed by name and never printed" {
  export RENOVATE_GITHUB_COM_TOKEN=tok-should-not-leak
  run bash "$SCRIPT" dry-run --log "$OUTLOG"
  [ "$status" -eq 0 ]
  grep -Fxq RENOVATE_GITHUB_COM_TOKEN "$ARGS"
  [[ "$output" != *tok-should-not-leak* ]]
  run ! grep -q tok-should-not-leak "$ARGS"
  run ! grep -q tok-should-not-leak "$OUTLOG"
}

@test "without a token one rate limit hint goes to stderr" {
  run --separate-stderr bash "$SCRIPT" dry-run --log "$OUTLOG"
  [ "$status" -eq 0 ]
  [ "$(grep -c 'rate limit' <<<"$stderr")" -eq 1 ]
  [[ "$stderr" == *RENOVATE_GITHUB_COM_TOKEN* ]]
  run ! grep -Fxq RENOVATE_GITHUB_COM_TOKEN "$ARGS"
}

@test "the summary lists each update with its branch and wait" {
  run bash "$SCRIPT" dry-run --log "$OUTLOG"
  [ "$status" -eq 0 ]
  grep -E 'libc6 +2\.41-12\+deb13u5 +2\.41-12\+deb13u6 +patch +debian-security-fixes-in-the-images' <<<"$output"
  grep -E 'gcr\.io/distroless/python3-debian13 .*digest abcdef012345 +digest +gcr\.io-distroless-python3-debian13-digest +release age' <<<"$output"
  last="$(tail -n1 <<<"$output")"
  [[ "$last" == "3 dependencies, 2 updates (1 waiting for the release age), 0 lookup failures; log: $OUTLOG" ]]
  [ -s "$OUTLOG" ]
}

@test "strict fails on a lookup failure and names it" {
  export STUB_LOG="$FIX/lookup-failure.jsonl"
  run bash "$SCRIPT" dry-run --strict --log "$OUTLOG"
  [ "$status" -eq 1 ]
  [[ "$output" == *libfoo* ]]
  [[ "$output" == *"LOOKUP FAILED"* ]]
}

@test "strict fails on an invalid config" {
  export STUB_LOG="$FIX/invalid-config.jsonl"
  run bash "$SCRIPT" dry-run --strict --log "$OUTLOG"
  [ "$status" -eq 1 ]
}

@test "without strict a lookup failure still exits 0" {
  export STUB_LOG="$FIX/lookup-failure.jsonl"
  run bash "$SCRIPT" dry-run --log "$OUTLOG"
  [ "$status" -eq 0 ]
  [[ "$output" == *"LOOKUP FAILED"* ]]
}

@test "docker missing exits 3 with a clear message" {
  # a PATH holding only the basics, no docker
  bare="$BATS_TEST_TMPDIR/bare"
  mkdir -p "$bare"
  for c in bash dirname basename cat date tput uname sed tr mkdir id rm mktemp git grep head tail cut; do
    p="$(command -v "$c" || true)"
    [ -z "$p" ] || ln -s "$p" "$bare/$c"
  done
  PATH="$bare" run bash "$SCRIPT" validate
  [ "$status" -eq 3 ]
  [[ "$output" == *"docker is needed"* ]]
}

@test "paths with spaces are quoted in the docker arguments" {
  checkout "$BATS_TEST_TMPDIR/a b"
  run bash "$BATS_TEST_TMPDIR/a b/scripts/renovate-local.sh" validate
  [ "$status" -eq 0 ]
  grep -Fxq -- "$BATS_TEST_TMPDIR/a b:/repo:ro" "$ARGS"
}

@test "a linked worktree also mounts its git dir at the same path" {
  main="$BATS_TEST_TMPDIR/main"
  checkout "$main"
  git -C "$main" init -q
  git -C "$main" -c user.name=t -c user.email=t@example.com add -A
  git -C "$main" -c user.name=t -c user.email=t@example.com commit -qm init
  git -C "$main" worktree add -q "$BATS_TEST_TMPDIR/wt" -b wt
  run bash "$BATS_TEST_TMPDIR/wt/scripts/renovate-local.sh" validate
  [ "$status" -eq 0 ]
  common="$(cd "$main/.git" && pwd -P)"
  grep -Fxq -- "$common:$common:ro" "$ARGS"
  # a normal clone mounts only the repository
  run bash "$main/scripts/renovate-local.sh" validate
  [ "$status" -eq 0 ]
  [ "$(grep -c ':ro$' "$ARGS")" -eq 1 ]
}

@test "a docker error exits 3" {
  export STUB_EXIT=125
  run bash "$SCRIPT" dry-run --log "$OUTLOG"
  [ "$status" -eq 3 ]
  [[ "$output" == *"docker could not run the Renovate image"* ]]
}

@test "an unknown subcommand prints usage and exits 2" {
  run bash "$SCRIPT" frobnicate
  [ "$status" -eq 2 ]
  [[ "$output" == *Usage:* ]]
}
