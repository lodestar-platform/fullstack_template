#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# verify-base-images-errors.bats -- characterization tests (T1c, "tests" tag) for what
# infra/security/local/verify-base-images.sh does when it cannot read a Dockerfile it
# was given (infra B8). tests/scripts/verify-base-images.bats pins the parser and the
# signature checks. A fake cosign logs its calls; offline, no registry.
# -----------------------------------------------------------------------------

# shellcheck disable=SC2016 # stub bodies and fixtures are single-quoted on purpose
bats_require_minimum_version 1.5.0

load ../../../../tests/scripts/lib/stubs

setup() {
  SCRIPT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)/verify-base-images.sh"
  stubs_init
  stub_nosleep
  export COSIGN="$STUB_BIN/cosign"
  stub cosign
  cd "$BATS_TEST_TMPDIR" || return 1
  D="sha256:$(printf 'a%.0s' {1..64})"
}

@test "a Dockerfile that parses is verified and the run exits 0" {
  echo "FROM gcr.io/distroless/static-debian13@$D" > Dockerfile.ok
  run bash "$SCRIPT" Dockerfile.ok
  [ "$status" -eq 0 ]
  [[ "$output" == *"verified: gcr.io/distroless/static-debian13@$D"* ]]
}

@test "a missing Dockerfile is a failure: exit 1" {
  run bash "$SCRIPT" Dockerfile.none
  [ "$status" -eq 1 ]
  [[ "$output" == *"Dockerfile.none: no such Dockerfile"* ]]
}

@test "a Dockerfile that exists but cannot be read is an error naming it: exit 1, nothing verified" {
  [ "$(id -u)" -ne 0 ] || skip "root reads any file"
  echo "FROM gcr.io/distroless/static-debian13@$D" > Dockerfile.locked
  chmod 000 Dockerfile.locked
  run bash "$SCRIPT" Dockerfile.locked
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error::Dockerfile.locked: could not parse the Dockerfile"* ]]
  [[ "$output" != *"verified:"* ]]
  run ! stub_called "cosign verify"
}
