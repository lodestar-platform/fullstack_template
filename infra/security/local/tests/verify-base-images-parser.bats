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
  printf '# escape=`\nFROM scratch\nRUN echo hi \\\nFROM %s\n' "$G" > Dockerfile.x
  run bash "$SCRIPT" Dockerfile.x
  [ "$status" -eq 1 ]
  [[ "$output" == *"Dockerfile.x:1: not read, so not checked: an escape directive"* ]]
  run --separate-stderr bash "$SCRIPT" --list Dockerfile.x
  [ "$status" -eq 1 ]
}

@test "an escape directive that names the backslash is read" {
  printf '# escape=\\\nFROM %s\n' "$G" > Dockerfile.x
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
  [[ "$output" == *"Dockerfile.x:2: not read, so not checked: <<E is read as a heredoc and no line E follows"* ]]
}

@test "a byte order mark before the first FROM is skipped" {
  printf '\xEF\xBB\xBFFROM %s\nFROM scratch\n' "$G" > Dockerfile.x
  run bash "$SCRIPT" Dockerfile.x
  [ "$status" -eq 0 ]
  stub_called "$G"
}

@test "a form feed or a vertical tab in an instruction line is refused" {
  printf 'FROM scratch\nCOPY\f--from=evil/x:1 /a /b\n' > Dockerfile.ff
  printf 'FROM scratch\nCOPY\v--from=evil/x:1 /a /b\n' > Dockerfile.vt
  run bash "$SCRIPT" Dockerfile.ff
  [ "$status" -eq 1 ]
  [[ "$output" == *"Dockerfile.ff:2: not read, so not checked: a control character"* ]]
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
    printf '# an ordinary comment\n\n'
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

# Cases found by running real BuildKit: each file below uses the image G in BuildKit.

@test "Windows line ends: a continued COPY with CRLF is read" {
  printf 'FROM scratch AS b\r\nCOPY \\\r\n  --from=%s /a /b\r\n' "$G" > Dockerfile.x
  run bash "$SCRIPT" Dockerfile.x
  [ "$status" -eq 0 ]
  stub_called "$G"
}

@test "a CR inside an instruction line is refused" {
  printf 'FROM scratch AS b\nCOPY\r--from=%s /a /b\n' "$G" > Dockerfile.x
  run bash "$SCRIPT" Dockerfile.x
  [ "$status" -eq 1 ]
  [[ "$output" == *"Dockerfile.x:2: not read, so not checked: a control character"* ]]
}

@test "a << in quotes, glued to a word or in JSON form is refused, not read as a heredoc" {
  printf 'FROM scratch AS b\nRUN echo "<<E"\nFROM %s\nRUN echo \\\nE\n' "$G" > Dockerfile.quote
  printf 'FROM scratch AS b\nRUN echo a<<E\nFROM %s\nRUN echo \\\nE\n' "$G" > Dockerfile.glued
  printf 'FROM scratch AS b\nRUN ["echo","<<E"]\nFROM %s\nRUN echo \\\nE\n' "$G" > Dockerfile.json
  local f
  for f in quote glued json; do
    run bash "$SCRIPT" "Dockerfile.$f"
    [ "$status" -eq 1 ]
    [[ "$output" == *"Dockerfile.$f:2: not read, so not checked: << here is not read as a heredoc for certain"* ]]
  done
}

@test "an escape directive with a blank or a form feed before it is refused" {
  printf ' # escape=`\nFROM scratch AS b\nRUN echo hi \\\nFROM %s\n' "$G" > Dockerfile.blank
  printf '#\fescape=`\nFROM scratch AS b\nRUN echo hi \\\nFROM %s\n' "$G" > Dockerfile.ff
  local f
  for f in blank ff; do
    run bash "$SCRIPT" "Dockerfile.$f"
    [ "$status" -eq 1 ]
    [[ "$output" == *"Dockerfile.$f:1: not read, so not checked: an escape directive"* ]]
  done
}

@test "a flag with an open quote, and a second from key in one --mount, are refused" {
  printf 'FROM scratch AS b\nRUN --mount=type=bind,target="/a b",from=%s true\n' "$G" > Dockerfile.mount
  printf 'FROM scratch AS b\nCOPY --exclude="a b" --fr"om"=%s /a /b\n' "$G" > Dockerfile.copy
  printf 'FROM scratch AS b\nRUN --mount=type=bind,from=b,from=%s,target=/m true\n' "$G" > Dockerfile.two
  local f
  for f in mount copy two; do
    run bash "$SCRIPT" "Dockerfile.$f"
    [ "$status" -eq 1 ]
    [[ "$output" == *"Dockerfile.$f:2: not read, so not checked:"* ]]
  done
}

@test "a line that does not start with a letter, a no-break space included, is refused" {
  printf 'FROM scratch\n\302\240FROM %s\nCOPY a /a\n' "$G" > Dockerfile.x
  run bash "$SCRIPT" Dockerfile.x
  [ "$status" -eq 1 ]
  [[ "$output" == *"Dockerfile.x:2: not read, so not checked: an instruction line must start with a letter"* ]]
}

@test "a syntax directive is an image: not pinned is refused, with the way out" {
  printf '# syntax=docker/dockerfile:1\nFROM %s\n' "$G" > Dockerfile.x
  run bash "$SCRIPT" Dockerfile.x
  [ "$status" -eq 1 ]
  [[ "$output" == *"Dockerfile.x:1: docker/dockerfile:1 is not pinned by digest"*"remove the line"* ]]
}

@test "a syntax directive that is pinned and on the unsigned list is accepted" {
  printf 'docker/dockerfile\tthe frontend image has no signature\n' > unsigned.tsv
  printf '# syntax=docker/dockerfile:1@%s\nFROM %s\n' "$D" "$G" > Dockerfile.x
  BASE_IMAGES_UNSIGNED="$PWD/unsigned.tsv" run bash "$SCRIPT" Dockerfile.x
  [ "$status" -eq 0 ]
  [[ "$output" == *"skipped"*"docker/dockerfile:1@$D"* ]]
  stub_called "$G"
}

@test "harmless files are read: Windows line ends with a heredoc, no final newline, two heredocs on one line" {
  printf 'FROM %s\r\nRUN <<A <<B\r\nFROM evil/one:1\r\nA\r\nFROM evil/two:1\r\nB\r\nCOPY --from=%s /a /b\r\n' "$G" "$G" > Dockerfile.crlf
  printf 'FROM %s' "$G" > Dockerfile.nonl
  run --separate-stderr bash "$SCRIPT" --list Dockerfile.crlf Dockerfile.nonl
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'Dockerfile.crlf\t%s\nDockerfile.crlf\t%s\nDockerfile.nonl\t%s' "$G" "$G" "$G")" ]
}

@test "harmless files are read: <<-\"EOF\" with tabs, a here-string, shell arithmetic" {
  {
    printf 'FROM %s\n' "$G"
    printf 'RUN cat <<-"EOF"\n\tFROM evil/one:1\n\tEOF\n'
    printf 'RUN cat <<<hi\n'
    printf 'RUN echo $((1<<2)) $(( 1 << 2 ))\n'
  } > Dockerfile.x
  run --separate-stderr bash "$SCRIPT" --list Dockerfile.x
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'Dockerfile.x\t%s' "$G")" ]
}

@test "harmless files are read: a Latin-1 byte in a comment and in a LABEL, three trailing backslashes, ONBUILD RUN echo from=1" {
  {
    printf '# caf\351\nFROM %s\nLABEL a="caf\351"\n' "$G"
    printf 'RUN echo hi \\\\\\\nFROM evil/one:1\n'
    printf 'ONBUILD RUN echo from=1\n'
  } > Dockerfile.x
  run --separate-stderr bash "$SCRIPT" --list Dockerfile.x
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'Dockerfile.x\t%s\nDockerfile.x\tevil/one:1' "$G")" ]
}
