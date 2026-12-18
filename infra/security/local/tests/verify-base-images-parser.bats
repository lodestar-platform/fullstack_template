#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# verify-base-images-parser.bats -- how infra/security/local/verify-base-images.sh reads a Dockerfile
# where BuildKit and a small parser could differ. What it cannot read for certain is a policy failure
# (exit 1) with file, line and reason; it never guesses. A stand-in cosign logs every call; offline.
# -----------------------------------------------------------------------------

# shellcheck disable=SC2016,SC2030,SC2031 # fixtures are single-quoted on purpose; exports are per test
bats_require_minimum_version 1.5.0

load ../../../../tests/scripts/lib/stubs

setup() {
  SCRIPT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"/verify-base-images.sh
  stubs_init
  stub_nosleep
  export COSIGN="$STUB_BIN/cosign"
  stub cosign
  cd "$BATS_TEST_TMPDIR" || return 1
  D="sha256:$(printf 'a%.0s' {1..64})"
  G="gcr.io/distroless/static-debian13@$D"
}

@test "a line that ends in two backslashes does not continue: the FROM after it is read" {
  printf 'FROM scratch\nRUN echo hi \\\\\nFROM %s\n' "$G" > Dockerfile.x
  run bash "$SCRIPT" Dockerfile.x
  [ "$status" -eq 0 ]
  stub_called "$G"
}

@test "an escape directive other than the backslash is refused, with the line number, also with --list" {
  printf '# escape=`\nFROM scratch\nRUN echo hi `\nFROM %s\n' "$G" > Dockerfile.x
  run bash "$SCRIPT" Dockerfile.x
  [ "$status" -eq 1 ]
  [[ "$output" == *"Dockerfile.x:1: not read, so not checked: an escape directive"* ]]
  run --separate-stderr bash "$SCRIPT" --list Dockerfile.x
  [ "$status" -eq 1 ]
}

@test "an escape directive that names the backslash is read" {
  printf '# syntax=docker/dockerfile:1\n# escape=\\\nFROM %s\n' "$G" > Dockerfile.x
  run bash "$SCRIPT" Dockerfile.x
  [ "$status" -eq 0 ]
  stub_called "$G"
}

@test "a continued line is joined without a space: a digest split over two lines is one digest" {
  printf 'FROM gcr.io/distroless/static-debian13@sha256:%s\\\n%s\n' "$(printf 'a%.0s' {1..32})" "$(printf 'a%.0s' {1..32})" > Dockerfile.x
  run bash "$SCRIPT" Dockerfile.x
  [ "$status" -eq 0 ]
  stub_called "$G"
}

@test "a continued line is joined without a space: a name split over two lines is one name, and it is not pinned" {
  printf 'FROM scratch\\\nevil/x:latest\n' > Dockerfile.x
  run bash "$SCRIPT" Dockerfile.x
  [ "$status" -eq 1 ]
  [[ "$output" == *"Dockerfile.x:1: scratchevil/x:latest is not pinned by digest"* ]]
}

@test "the body of a heredoc is not read as instructions: it cannot make a later FROM look like a stage" {
  printf 'FROM %s AS base\nCOPY <<E /x\nFROM scratch AS node\nE\nFROM node\n' "$G" > Dockerfile.x
  run bash "$SCRIPT" Dockerfile.x
  [ "$status" -eq 1 ]
  [[ "$output" == *"Dockerfile.x:5: node is not pinned by digest"* ]]
}

@test "heredoc forms are skipped: <<E, <<-E with tabs, <<\"E\", several on one line, RUN, COPY and ADD" {
  {
    printf 'FROM %s\n' "$G"
    printf 'RUN <<E\nFROM evil/one:1\nE\n'
    printf 'COPY <<-EOT /x\n\tFROM evil/two:1\n\tEOT\n'
    printf 'ADD <<"Q" /y\nFROM evil/three:1\nQ\n'
    printf 'RUN cat <<A && cat <<B\nFROM evil/four:1\nA\nFROM evil/five:1\nB\n'
    printf 'COPY --from=%s /a /b\n' "$G"
  } > Dockerfile.x
  run --separate-stderr bash "$SCRIPT" --list Dockerfile.x
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'Dockerfile.x\t%s\nDockerfile.x\t%s' "$G" "$G")" ]
}

@test "a heredoc that is not closed is refused, with the line of its instruction" {
  printf 'FROM %s\nRUN <<E\necho hi\n' "$G" > Dockerfile.x
  run bash "$SCRIPT" Dockerfile.x
  [ "$status" -eq 1 ]
  [[ "$output" == *"Dockerfile.x:2: not read, so not checked: a heredoc is not closed"* ]]
}

@test "a byte order mark before the first FROM is skipped" {
  printf '\xEF\xBB\xBFFROM %s\n' "$G" > Dockerfile.x
  run bash "$SCRIPT" Dockerfile.x
  [ "$status" -eq 0 ]
  stub_called "$G"
}

@test "a form feed or a vertical tab in an instruction line is refused" {
  printf 'FROM scratch\nCOPY\f--from=evil/x:1 /a /b\n' > Dockerfile.ff
  printf 'FROM scratch\nCOPY\v--from=evil/x:1 /a /b\n' > Dockerfile.vt
  run bash "$SCRIPT" Dockerfile.ff
  [ "$status" -eq 1 ]
  [[ "$output" == *"Dockerfile.ff:2: not read, so not checked: a form feed or vertical tab"* ]]
  run bash "$SCRIPT" Dockerfile.vt
  [ "$status" -eq 1 ]
}

@test "the key of --mount is read in any letter case" {
  printf 'FROM scratch\nRUN --mount=type=bind,FROM=%s,target=/m true\n' "$G" > Dockerfile.x
  run bash "$SCRIPT" Dockerfile.x
  [ "$status" -eq 0 ]
  stub_called "$G"
}

@test "a quote or a backslash in a flag name, in --from, from= or --platform is refused" {
  printf 'FROM scratch\nCOPY --fr"om"=evil/x:1 /a /b\n' > Dockerfile.name
  printf 'FROM scratch\nCOPY --from="evil/x:1" /a /b\n' > Dockerfile.from
  printf 'FROM scratch\nRUN --mount=type=bind,from=evil\\x,target=/m true\n' > Dockerfile.mount
  printf 'FROM --platform="linux/amd64" scratch\n' > Dockerfile.platform
  local f
  for f in name from mount platform; do
    run bash "$SCRIPT" "Dockerfile.$f"
    [ "$status" -eq 1 ]
    [[ "$output" == *"Dockerfile.$f:"*"not read, so not checked: a quote or a backslash"* ]]
  done
}

@test "ONBUILD with a FROM, --from or from= is refused" {
  printf 'FROM scratch\nONBUILD COPY --from=evil/x:1 /a /b\n' > Dockerfile.copy
  printf 'FROM scratch\nONBUILD ADD --from=evil/x:1 /a /b\n' > Dockerfile.add
  printf 'FROM scratch\nONBUILD RUN --mount=type=bind,from=evil/x:1,target=/m true\n' > Dockerfile.run
  printf 'FROM scratch\nONBUILD FROM evil/x:1\n' > Dockerfile.from
  local f
  for f in copy add run from; do
    run bash "$SCRIPT" "Dockerfile.$f"
    [ "$status" -eq 1 ]
    [[ "$output" == *"Dockerfile.$f:2: not read, so not checked: ONBUILD"* ]]
  done
}

@test "an ordinary ONBUILD line is not refused" {
  printf 'FROM scratch\nONBUILD RUN echo hi\nONBUILD COPY src /app\n' > Dockerfile.x
  run bash "$SCRIPT" Dockerfile.x
  [ "$status" -eq 0 ]
}

@test "a long ordinary Dockerfile gives the right list" {
  {
    printf '# syntax=docker/dockerfile:1\n\n'
    printf 'ARG PY=3.13\nARG TARGETARCH_NOTE=none\n'
    printf 'FROM --platform=$BUILDPLATFORM %s AS build\n' "$G"
    printf 'ARG VERSION=1.0\n'
    printf 'run --mount=type=cache,target=/c \\\n  # a comment inside a continued line\n  echo one \\\n\n  && echo two\n'
    printf 'copy <<EOF /etc/conf\nFROM scratch AS build2\nEOF\n'
    printf 'from scratch as final\n'
    printf 'COPY --from=build /a /b\n'
    printf 'COPY --from=0 /a /b\n'
    printf 'COPY --from=%s \\\n  /src /dst\n' "$G"
    printf 'FROM final AS last\nRUN <<-X\n\tFROM no/such:1\n\tX\n'
  } > Dockerfile.x
  run --separate-stderr bash "$SCRIPT" --list Dockerfile.x
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'Dockerfile.x\t%s\nDockerfile.x\t%s' "$G" "$G")" ]
}
