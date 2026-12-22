#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# swagger-ui-sri.bats — scripts/swagger-ui-sri.sh against a stub curl (no network).
# -----------------------------------------------------------------------------
# shellcheck disable=SC2016  # the stub bodies are written verbatim into the stub script

bats_require_minimum_version 1.5.0

setup() {
  SCRIPT="$(dirname "${BATS_TEST_DIRNAME}")/../scripts/swagger-ui-sri.sh"
  B="${BATS_TEST_TMPDIR}/bin"
  mkdir -p "${B}"
  export PATH="${B}:${PATH}"
}

# The stub writes its body to the -o file, as curl does.
stub_curl() {
  cat >"${B}/curl" <<STUB
#!/usr/bin/env bash
all="\$*"; out=""
while [ \$# -gt 0 ]; do [ "\$1" = "-o" ] && out="\$2"; shift; done
$1
STUB
  chmod +x "${B}/curl"
}

@test "prints the version and both hashes for a good download" {
  stub_curl 'printf "body" > "$out"'
  run bash "${SCRIPT}" 5.1.2
  [ "${status}" -eq 0 ]
  [[ "${output}" == *'SWAGGER_UI_VERSION = "5.1.2"'* ]]
  [[ "${output}" == *'SWAGGER_UI_CSS_SRI = "sha384-'* ]]
  [[ "${output}" == *'SWAGGER_UI_JS_SRI  = "sha384-'* ]]
}

@test "a failed download exits non-zero and prints no hash" {
  stub_curl 'echo "curl: (22) 404" >&2; exit 22'
  run bash "${SCRIPT}" 5.9.9
  [ "${status}" -ne 0 ]
  [[ "${output}" != *"sha384-"* ]]
}

@test "a partial body with a curl failure exits non-zero and prints no hash" {
  stub_curl 'printf "half a bun" > "$out"; echo "curl: (18) transfer closed" >&2; exit 18'
  run bash "${SCRIPT}" 5.9.9
  [ "${status}" -ne 0 ]
  [[ "${output}" != *"sha384-"* ]]
  [[ "${output}" != *"SWAGGER_UI_VERSION"* ]]
}

@test "an empty download exits non-zero" {
  stub_curl ': > "$out"'
  run bash "${SCRIPT}" 5.9.9
  [ "${status}" -ne 0 ]
  [[ "${output}" != *"sha384-"* ]]
}

@test "a version that is not an exact 5.x.y is refused before any download" {
  stub_curl 'echo called > "$BATS_TEST_TMPDIR/called"'
  run bash "${SCRIPT}" 5
  [ "${status}" -eq 2 ]
  [ ! -e "${BATS_TEST_TMPDIR}/called" ]
}

@test "no version prints the usage on stderr and exits 2" {
  run --separate-stderr bash "${SCRIPT}"
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"usage: swagger-ui-sri.sh"* ]]
}

@test "an unknown flag exits 2" {
  run bash "${SCRIPT}" --bogus
  [ "${status}" -eq 2 ]
}

@test "a second argument exits 2 with the usage and downloads nothing" {
  stub_curl 'echo called > "$BATS_TEST_TMPDIR/called"'
  run --separate-stderr bash "${SCRIPT}" 5.1.2 extra
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"usage: swagger-ui-sri.sh"* ]]
  [ ! -e "${BATS_TEST_TMPDIR}/called" ]
}

@test "stdout is exactly the three lines and the messages go to stderr" {
  stub_curl 'printf "body" > "$out"'
  run --separate-stderr bash "${SCRIPT}" 5.1.2
  [ "${status}" -eq 0 ]
  [ "${#lines[@]}" -eq 3 ]
  [[ "${lines[0]}" == 'SWAGGER_UI_VERSION = "5.1.2"' ]]
}

@test "a failed download writes its message to stderr and nothing to stdout" {
  stub_curl 'echo "curl: (22) 404" >&2; exit 22'
  run --separate-stderr bash "${SCRIPT}" 5.9.9
  [ "${status}" -ne 0 ]
  [ -z "${output}" ]
}

@test "curl is called with a timeout, a total limit and retries" {
  stub_curl 'echo "$all" >> "$BATS_TEST_TMPDIR/argv"; printf "body" > "$out"'
  run bash "${SCRIPT}" 5.1.2
  [ "${status}" -eq 0 ]
  [ "$(grep -c -e '--connect-timeout 15' "${BATS_TEST_TMPDIR}/argv")" -eq 2 ]
  [ "$(grep -c -e '--max-time 120' "${BATS_TEST_TMPDIR}/argv")" -eq 2 ]
  [ "$(grep -c -e '--retry 3' "${BATS_TEST_TMPDIR}/argv")" -eq 2 ]
}

@test "an empty hash is refused and nothing is printed" {
  stub_curl 'printf "body" > "$out"'
  printf '#!/bin/sh\ncat > /dev/null\n' >"${B}/openssl"
  chmod +x "${B}/openssl"
  run --separate-stderr bash "${SCRIPT}" 5.1.2
  [ "${status}" -eq 1 ]
  [ -z "${output}" ]
  [[ "${stderr}" == *"empty hash"* ]]
}

@test "a temporary file that cannot be made stops the script before any download" {
  stub_curl 'echo called > "$BATS_TEST_TMPDIR/called"'
  run --separate-stderr env TMPDIR="${BATS_TEST_TMPDIR}/no/such/dir" bash "${SCRIPT}" 5.1.2
  [ "${status}" -ne 0 ]
  [ -z "${output}" ]
  [ ! -e "${BATS_TEST_TMPDIR}/called" ]
}

@test "the temporary file is removed after a success and after a failure" {
  mkdir "${BATS_TEST_TMPDIR}/tmp"
  stub_curl 'printf "body" > "$out"'
  run env TMPDIR="${BATS_TEST_TMPDIR}/tmp" bash "${SCRIPT}" 5.1.2
  [ "${status}" -eq 0 ]
  [ -z "$(ls -A "${BATS_TEST_TMPDIR}/tmp")" ]
  stub_curl 'printf "half" > "$out"; exit 18'
  run env TMPDIR="${BATS_TEST_TMPDIR}/tmp" bash "${SCRIPT}" 5.1.2
  [ "${status}" -ne 0 ]
  [ -z "$(ls -A "${BATS_TEST_TMPDIR}/tmp")" ]
}

@test "a TERM that reaches the download step removes the temporary file and exits 143" {
  mkdir "${BATS_TEST_TMPDIR}/tmp"
  stub_curl 'printf "half" > "$out"; kill -TERM "$PPID"; exit 1'
  run env TMPDIR="${BATS_TEST_TMPDIR}/tmp" bash "${SCRIPT}" 5.1.2
  [ "${status}" -eq 143 ]
  [ -z "$(ls -A "${BATS_TEST_TMPDIR}/tmp")" ]
}

@test "a missing curl exits 127" {
  mkdir "${BATS_TEST_TMPDIR}/min"
  for t in bash dirname mktemp rm date cat id sed tr head basename; do ln -s "$(command -v "${t}")" "${BATS_TEST_TMPDIR}/min/${t}"; done
  run -127 env PATH="${BATS_TEST_TMPDIR}/min" "$(command -v bash)" "${SCRIPT}" 5.1.2
  [ "${status}" -eq 127 ]
}

@test "--help prints the usage on stdout, exits 0 and calls no tool" {
  load lib/stubs
  help_without_tools "${SCRIPT}"
}
