#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# verify-image-digest-paths.bats -- characterization tests (T1c, "tests" tag) for the
# exit codes of infra/security/verify-image-digest.sh: 0 match, 1 mismatch or missing
# key, 2 usage. test_verify_digest.py pins the main match/mismatch paths and the
# docs; this file pins the argument and env-file edges and the known bugs
# ("# bug: fixed in T2x"). Pure string work: no registry, no docker, no network.
# -----------------------------------------------------------------------------

# shellcheck disable=SC2016 # stub bodies and fixtures are single-quoted on purpose
bats_require_minimum_version 1.5.0

setup() {
  SCRIPT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)/verify-image-digest.sh"
  export LIB_TS=0 NO_COLOR=1
  cd "$BATS_TEST_TMPDIR" || return 1
  A="sha256:$(printf 'a%.0s' {1..64})"
  B="sha256:$(printf 'b%.0s' {1..64})"
  printf 'DEMO_IMAGE_DIGEST=%s\n' "$A" > image-digests.env
}

@test "a digest in a canonical ref that matches exits 0" {
  run bash "$SCRIPT" --digest DEMO_IMAGE_DIGEST --actual "registry.example.test/demo@$A"
  [ "$status" -eq 0 ]
  [[ "$output" == *"OK: DEMO_IMAGE_DIGEST digest matches registry.example.test/demo@$A"* ]]
}

@test "a bare sha256 as --actual is accepted" {
  run bash "$SCRIPT" --digest DEMO_IMAGE_DIGEST --actual "$A"
  [ "$status" -eq 0 ]
}

@test "--env names the digest file; the default is image-digests.env in the current directory" {
  mkdir sub && printf 'DEMO_IMAGE_DIGEST=%s\n' "$B" > sub/d.env
  run bash "$SCRIPT" --digest DEMO_IMAGE_DIGEST --actual "$B" --env sub/d.env
  [ "$status" -eq 0 ]
  DIGEST_ENV=sub/d.env run bash "$SCRIPT" --digest DEMO_IMAGE_DIGEST --actual "$B"
  [ "$status" -eq 0 ]
}

@test "a mismatch exits 1 and prints both digests" {
  run bash "$SCRIPT" --digest DEMO_IMAGE_DIGEST --actual "demo@$B"
  [ "$status" -eq 1 ]
  [[ "$output" == *"MISMATCH: DEMO_IMAGE_DIGEST captured $A but --actual is $B"* ]]
}

@test "a key that is absent from the env file exits 1" {
  run bash "$SCRIPT" --digest OTHER_IMAGE_DIGEST --actual "$A"
  [ "$status" -eq 1 ]
  [[ "$output" == *"no captured digest for OTHER_IMAGE_DIGEST in image-digests.env"* ]]
}

@test "a captured value that holds no sha256 digest exits 1" {
  printf 'DEMO_IMAGE_DIGEST=not-a-digest\n' > image-digests.env
  run bash "$SCRIPT" --digest DEMO_IMAGE_DIGEST --actual "$A"
  [ "$status" -eq 1 ]
  [[ "$output" == *"no captured digest for DEMO_IMAGE_DIGEST"* ]]
}

@test "an --actual without a digest exits 2" {
  run bash "$SCRIPT" --digest DEMO_IMAGE_DIGEST --actual "registry.example.test/demo:1.0"
  [ "$status" -eq 2 ]
  [[ "$output" == *"--actual has no sha256 digest: registry.example.test/demo:1.0"* ]]
}

@test "no arguments exits 2 with the usage line" {
  run bash "$SCRIPT"
  [ "$status" -eq 2 ]
  [[ "$output" == *"usage: verify-image-digest.sh --digest <KEY> --actual <repository@sha256:...> [--env <file>]"* ]]
}

@test "an unknown argument exits 2" {
  run bash "$SCRIPT" --bogus
  [ "$status" -eq 2 ]
  [[ "$output" == *"verify-image-digest: unknown argument: --bogus"* ]]
}

@test "a missing env file exits 2" {
  run bash "$SCRIPT" --digest DEMO_IMAGE_DIGEST --actual "$A" --env nope.env
  [ "$status" -eq 2 ]
  [[ "$output" == *"digest env not found: nope.env"* ]]
}

@test "-h is not a help flag: it is an unknown argument, exit 2" { # bug: fixed in T2i (S10, no -h)
  run bash "$SCRIPT" -h
  [ "$status" -eq 2 ]
  [[ "$output" == *"unknown argument: -h"* ]]
}

@test "--digest with no value dies in shift under errexit: exit 1 and an ERROR line" { # quirk: not in the gap table; review in T2f2
  run bash "$SCRIPT" --actual "$A" --digest
  [ "$status" -eq 1 ]
  [[ "$output" == *"ERROR @"* ]]
  [[ "$output" == *"shift 2"* ]]
}

@test "the env file is sourced, so any code in it runs" { # bug: fixed in T2f2 (infra B6: a parser, exit 2 naming the line)
  MARK="$BATS_TEST_TMPDIR/ran"
  printf 'touch %q\nDEMO_IMAGE_DIGEST=%s\n' "$MARK" "$A" > image-digests.env
  run bash "$SCRIPT" --digest DEMO_IMAGE_DIGEST --actual "$A"
  [ "$status" -eq 0 ]
  [ -e "$MARK" ]
}

@test "a KEY that is not a variable name is expanded unchecked and aborts with exit 1" { # bug: fixed in T2f2 (infra B6: the key is validated)
  run bash "$SCRIPT" --digest 'BAD-KEY' --actual "$A"
  [ "$status" -eq 1 ]
  [[ "$output" == *"invalid variable name"* ]]
}
