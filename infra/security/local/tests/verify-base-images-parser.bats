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
    printf 'RUN <<E\nFROM one\nE\n'
    printf 'COPY <<-EOT /x\n\tFROM two\n\tEOT\n'
    printf 'ADD <<"Q" /y\nFROM three\nQ\n'
    printf 'RUN cat <<A && cat <<B\nFROM four\nA\nFROM five\nB\n'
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
    [[ "$output" == *"Dockerfile.$f:"*"not read, so not checked:"* ]]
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
    printf 'FROM final AS last\nRUN <<-X\n\tFROM nosuch\n\tX\n'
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
  [[ "$output" == *"Dockerfile.x:2: not read, so not checked: a line that starts with a non-ASCII byte"* ]]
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
  printf 'FROM %s\r\nRUN <<A <<B\r\nFROM one\r\nA\r\nFROM two\r\nB\r\nCOPY --from=%s /a /b\r\n' "$G" "$G" > Dockerfile.crlf
  printf 'FROM %s' "$G" > Dockerfile.nonl
  run --separate-stderr bash "$SCRIPT" --list Dockerfile.crlf Dockerfile.nonl
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'Dockerfile.crlf\t%s\nDockerfile.crlf\t%s\nDockerfile.nonl\t%s' "$G" "$G" "$G")" ]
}

@test "harmless files are read: <<-\"EOF\" with tabs, a here-string, shell arithmetic" {
  {
    printf 'FROM %s\n' "$G"
    printf 'RUN cat <<-"EOF"\n\tFROM one\n\tEOF\n'
    printf 'RUN cat <<<hi\n'
    printf 'RUN echo $(( 1 << 2 ))\n'
  } > Dockerfile.x
  run --separate-stderr bash "$SCRIPT" --list Dockerfile.x
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'Dockerfile.x\t%s' "$G")" ]
}

@test "harmless files are read: a Latin-1 byte in a comment and in a LABEL, three trailing backslashes, ONBUILD RUN echo from=1" {
  {
    printf '# caf\351\nFROM %s\nLABEL a="caf\351"\n' "$G"
    printf 'RUN echo hi \\\\\\\nFROM one\n'
    printf 'ONBUILD RUN echo from=1\n'
  } > Dockerfile.x
  run --separate-stderr bash "$SCRIPT" --list Dockerfile.x
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'Dockerfile.x\t%s\nDockerfile.x\tone' "$G")" ]
}

# Fix round 2: more ways to hide an image from the parser (each hides the image G from the script, not from BuildKit).

@test "arithmetic is no exemption: << in \$(( )) is a heredoc word, or refused" {
  printf 'FROM scratch AS b\nRUN echo $(( 1<<2 ))\nFROM scratch AS node\nRUN echo \\\n2\nFROM node\n' > Dockerfile.a
  printf 'FROM scratch AS b\nRUN echo $((4 <<1))\nFROM scratch AS node\nRUN echo \\\n1))\nFROM node\n' > Dockerfile.b
  printf 'FROM scratch AS b\nRUN echo '"'"'$(('"'"' <<1\nFROM scratch AS node\nRUN echo \\\n1\nFROM node\n' > Dockerfile.c
  local f
  for f in a b c; do
    run bash "$SCRIPT" "Dockerfile.$f"
    [ "$status" -eq 1 ]
  done
  [[ "$(bash "$SCRIPT" Dockerfile.b 2>&1)" == *"Dockerfile.b:2: not read, so not checked: << here"* ]]
}

@test "a line with a heredoc and an open quote, or a \${ that is not plain, is refused" {
  printf 'FROM scratch AS b\nRUN cat <<E # don'"'"'t\nFROM %s\nRUN echo \\\nE\n' "$G" > Dockerfile.q
  printf 'FROM scratch AS b\nRUN echo ${x^^} <<E\nFROM %s\nRUN echo \\\nE\n' "$G" > Dockerfile.up
  printf 'FROM scratch AS b\nRUN echo "${x:-"a <<E b"}"\nFROM %s\nRUN echo \\\nE\n' "$G" > Dockerfile.nest
  local f
  for f in q up nest; do
    run bash "$SCRIPT" "Dockerfile.$f"
    [ "$status" -eq 1 ]
    [[ "$output" == *"Dockerfile.$f:2: not read, so not checked: a line with a heredoc and"* ]]
  done
}

@test "a plain \${NAME} on a heredoc line is read" {
  printf 'FROM %s\nRUN echo ${x} ${y_1} <<E\nFROM one\nE\n' "$G" > Dockerfile.x
  run --separate-stderr bash "$SCRIPT" --list Dockerfile.x
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'Dockerfile.x\t%s' "$G")" ]
}

@test "<<- alone opens no heredoc: the FROM after it is read" {
  printf 'FROM scratch AS b\nRUN cat <<-\nFROM %s\nRUN echo \\\n-\n' "$G" > Dockerfile.x
  run bash "$SCRIPT" Dockerfile.x
  [ "$status" -eq 0 ]
  stub_called "$G"
}

@test "a no-break space after the # of a directive counts as a blank" {
  printf '#\302\240escape=`\nFROM scratch AS b\nRUN echo hi \\\nFROM %s\n' "$G" > Dockerfile.esc
  printf '#\302\240syntax=%s\nFROM scratch\n' "$G" > Dockerfile.syn
  run bash "$SCRIPT" Dockerfile.esc
  [ "$status" -eq 1 ]
  [[ "$output" == *"Dockerfile.esc:1: not read, so not checked: an escape directive"* ]]
  run bash "$SCRIPT" Dockerfile.syn
  [ "$status" -eq 0 ]
  stub_called "$G"
}

@test "a non-ASCII byte in or at the start of a flag, or on a continuation line, is refused" {
  printf 'FROM scratch\nCOPY --chown=1:1\302\240--from=%s /a /b\n' "$G" > Dockerfile.chown
  printf 'FROM scratch\nRUN --mount=type=cache,target=/c\302\240--mount=from=%s,target=/m true\n' "$G" > Dockerfile.mount
  printf 'FROM scratch\nCOPY --link\240--from=%s /a /b\n' "$G" > Dockerfile.link
  printf 'FROM scratch AS b\nRUN echo \\\n\302\240\nFROM scratch AS node\nFROM node\n' > Dockerfile.cont
  local f
  for f in chown mount link cont; do
    run bash "$SCRIPT" "Dockerfile.$f"
    [ "$status" -eq 1 ]
    [[ "$output" == *"not read, so not checked:"*"non-ASCII"* ]]
  done
}

@test "a flag with quotes inside quotes is refused" {
  printf 'FROM scratch\nRUN --mount=type=bind,target=/a"'"'"'"'"'"' b'"'"',from=%s true\n' "$G" > Dockerfile.x
  run bash "$SCRIPT" Dockerfile.x
  [ "$status" -eq 1 ]
  [[ "$output" == *"Dockerfile.x:2: not read, so not checked: a flag with an open quote"* ]]
}

@test "ordinary uses of << pass: a blank after it, in quotes, a shell form with [ ]" {
  printf 'FROM scratch\nRUN python3 -c "print(1 << 3)"\nRUN echo '"'"'cout << x'"'"' > a.cc\n' > Dockerfile.x
  printf 'FROM %s\nRUN [ -d /x ] && cat <<EOF > /y\nhi\nEOF\n' "$G" > Dockerfile.y
  run bash "$SCRIPT" Dockerfile.x
  [ "$status" -eq 0 ]
  run --separate-stderr bash "$SCRIPT" --list Dockerfile.y
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'Dockerfile.y\t%s' "$G")" ]
}

@test "a heredoc that writes SQL with FROM and a short name passes" {
  printf 'FROM %s\nCOPY <<EOF /x\nSELECT a\nFROM t\nEOF\n' "$G" > Dockerfile.x
  run --separate-stderr bash "$SCRIPT" --list Dockerfile.x
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'Dockerfile.x\t%s' "$G")" ]
}

@test "a heredoc word may be <<1 or <<E.txt: the whole word ends it" {
  printf 'FROM %s\nRUN cat <<1\nFROM one\n1\nRUN cat <<E.txt\nE\nFROM two\nE.txt\n' "$G" > Dockerfile.x
  run --separate-stderr bash "$SCRIPT" --list Dockerfile.x
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'Dockerfile.x\t%s' "$G")" ]
}

@test "the safety net: a base image line in a heredoc body or on a continuation line is refused with its line" {
  printf 'FROM scratch\nRUN cat <<E\nFROM %s\nE\n' "$G" > Dockerfile.body
  printf 'FROM scratch\nRUN echo hi \\\n  from  %s\n' "$G" > Dockerfile.cont
  printf 'FROM scratch\nRUN cat <<E\n\302\240COPY --FROM=%s /a /b\nE\n' "$G" > Dockerfile.copy
  local f
  for f in body cont copy; do
    run bash "$SCRIPT" "Dockerfile.$f"
    [ "$status" -eq 1 ]
    [[ "$output" == *"Dockerfile.$f:3: not read, so not checked: this line looks like a base image inside a heredoc or a continued line"* ]]
  done
}

@test "the safety net leaves a continued flag and a short name alone" {
  printf 'FROM scratch AS b\nCOPY \\\n  --from=b /a /b\nRUN echo \\\n  FROM t\n' > Dockerfile.x
  run bash "$SCRIPT" Dockerfile.x
  [ "$status" -eq 0 ]
}

@test "a tr that dies half way is a file that could not be read: exit 3" {
  mkdir "$BATS_TEST_TMPDIR/trbin"
  printf '%s\n' '#!/usr/bin/env bash' 'printf "FROM scratch\n"' 'exit 1' > "$BATS_TEST_TMPDIR/trbin/tr"
  chmod +x "$BATS_TEST_TMPDIR/trbin/tr"
  printf 'FROM scratch\nFROM %s\n' "$G" > Dockerfile.x
  PATH="$BATS_TEST_TMPDIR/trbin:$PATH" run bash "$SCRIPT" Dockerfile.x
  [ "$status" -eq 3 ]
  [[ "$output" == *"Dockerfile.x: could not parse the Dockerfile"* ]]
}
