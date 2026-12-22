#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# rescan-scan.bats — scripts/ci/rescan-scan.sh in a temp directory against stub docker and grype: the platform
# list (index, single manifest, unreadable), the grype run per platform and its exit codes, the merged findings.
# -----------------------------------------------------------------------------

# shellcheck disable=SC2016 # stub bodies are single-quoted on purpose
bats_require_minimum_version 1.5.0

load lib/stubs

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  SCRIPT="${REPO_ROOT}/scripts/ci/rescan-scan.sh"
  stubs_init
  # docker buildx imagetools inspect --raw REF: prints $STUB_RAW, or fails when STUB_INSPECT_FAIL is set
  stub docker '[[ -z "${STUB_INSPECT_FAIL:-}" ]] || exit 1; printf "%s" "$STUB_RAW"'
  # grype: writes $GRYPE_DIR/<platform with / as _>.json (or default.json) to its --file, exits STUB_GRYPE_RC
  stub grype '
out="" plat=""; prev=""
for a in "$@"; do
  [[ "$prev" == --file ]] && out="$a"
  [[ "$prev" == --platform ]] && plat="$a"
  prev="$a"
done
src="$GRYPE_DIR/${plat//\//_}.json"; [[ -f "$src" ]] || src="$GRYPE_DIR/default.json"
[[ -f "$src" && -z "${STUB_GRYPE_NOFILE:-}" ]] && cp "$src" "$out"
exit "${STUB_GRYPE_RC:-0}"'
  export GRYPE_DIR="${BATS_TEST_TMPDIR}/grype"
  mkdir -p "${GRYPE_DIR}" "${BATS_TEST_TMPDIR}/work"
  cd "${BATS_TEST_TMPDIR}/work" || return 1
  export IMAGE_REPOSITORY=ghcr.io/o/r/backend IMAGE_DIGEST=sha256:abc IMAGE_SHORT=backend
  export GITHUB_STEP_SUMMARY="${BATS_TEST_TMPDIR}/summary"
  unset GRYPE_CONFIG
  INDEX='{"manifests":[
    {"platform":{"os":"linux","architecture":"amd64"}},
    {"platform":{"os":"linux","architecture":"arm64","variant":"v8"}},
    {"platform":{"os":"unknown","architecture":"unknown"}}]}'
  M1='{"vulnerability":{"id":"CVE-1"},"artifact":{"name":"a","version":"1","type":"deb"}}'
  M2='{"vulnerability":{"id":"CVE-2"},"artifact":{"name":"b","version":"1","type":"deb"}}'
}

@test "the three coordinates are required, each named" {
  for v in IMAGE_REPOSITORY IMAGE_DIGEST IMAGE_SHORT; do
    run env -u "${v}" bash "${SCRIPT}"
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"${v}"* ]]
  done
  [ ! -s "${STUB_LOG}" ]
}

@test "a platform list that cannot be read fails, and no platform is scanned alone" {
  STUB_INSPECT_FAIL=1 run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"::error::cannot read the platforms of ghcr.io/o/r/backend@sha256:abc (docker buildx imagetools inspect failed); not scanning one platform only"* ]]
  run ! stub_called "grype"
}

@test "a manifest that is no JSON object fails with a parse error" {
  STUB_RAW='not json' run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"::error::cannot parse the manifest of ghcr.io/o/r/backend@sha256:abc to list its platforms"* ]]
  run ! stub_called "grype"
}

@test "an index with only attestation manifests lists no platform and fails" {
  STUB_RAW='{"manifests":[{"platform":{"os":"unknown","architecture":"unknown"}}]}' run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"::error::the index ghcr.io/o/r/backend@sha256:abc lists no platform to scan"* ]]
}

@test "an index is scanned per real platform (variant included), by digest, with the default config" {
  printf '{"matches":[%s],"ignoredMatches":[]}' "${M1}" >"${GRYPE_DIR}/default.json"
  STUB_RAW="${INDEX}" run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  stub_called "grype registry:ghcr.io/o/r/backend@sha256:abc --platform linux/amd64 -c infra/security/grype.yaml -o json --file parts/backend.linux_amd64.json"
  stub_called "grype registry:ghcr.io/o/r/backend@sha256:abc --platform linux/arm64/v8 -c infra/security/grype.yaml -o json --file parts/backend.linux_arm64_v8.json"
  [ "$(grep -c '^grype ' "${STUB_LOG}")" -eq 2 ]
}

@test "GRYPE_CONFIG replaces the default config" {
  printf '{"matches":[]}' >"${GRYPE_DIR}/default.json"
  GRYPE_CONFIG=my.yaml STUB_RAW="${INDEX}" run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  stub_called " -c my.yaml "
}

@test "a single-platform manifest is scanned as is, without --platform" {
  printf '{"matches":[%s]}' "${M1}" >"${GRYPE_DIR}/default.json"
  STUB_RAW='{"schemaVersion":2,"layers":[]}' run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ "$(grep -c '^grype ' "${STUB_LOG}")" -eq 1 ]
  run ! stub_called "--platform"
  # today's name for the empty platform ("backend." + "" + ".json"); pinned so a T2 rename shows up
  [ -f parts/backend..json ]
}

@test "the findings of the platforms are merged and de-duplicated by id, package, version and type" {
  printf '{"matches":[%s,%s],"ignoredMatches":[]}' "${M1}" "${M2}" >"${GRYPE_DIR}/linux_amd64.json"
  printf '{"matches":[%s]}' "${M1}" >"${GRYPE_DIR}/linux_arm64_v8.json"
  STUB_RAW="${INDEX}" run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ "$(jq '.matches | length' findings/backend.json)" -eq 2 ]
  [ "$(jq -c '[.matches[].vulnerability.id] | sort' findings/backend.json)" = '["CVE-1","CVE-2"]' ]
  [ "$(jq '.ignoredMatches | length' findings/backend.json)" -eq 0 ]
  [ "$(cat "${GITHUB_STEP_SUMMARY}")" = '- `ghcr.io/o/r/backend@sha256:abc`: 2 finding(s) over 2 platform(s)' ]
}

@test "grype exit 2 (a finding at the fail-on severity) is not an error" {
  printf '{"matches":[%s]}' "${M1}" >"${GRYPE_DIR}/default.json"
  STUB_GRYPE_RC=2 STUB_RAW="${INDEX}" run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ -f findings/backend.json ]
}

@test "any other grype exit fails the scan, naming the platform and the status" {
  printf '{"matches":[]}' >"${GRYPE_DIR}/default.json"
  STUB_GRYPE_RC=1 STUB_RAW="${INDEX}" run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"::error::grype failed on ghcr.io/o/r/backend@sha256:abc linux/amd64 (exit 1)"* ]]
  [ ! -f findings/backend.json ]
}

@test "a grype that exits 0 but leaves no report with matches fails the scan" {
  STUB_GRYPE_NOFILE=1 STUB_RAW="${INDEX}" run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"::error::grype failed on "*"(exit 0)"* ]]
}

@test "-h and --help print the header on stdout and exit 0 before any tool runs" {
  for flag in -h --help; do
    run --separate-stderr bash "${SCRIPT}" "${flag}"
    [ "${status}" -eq 0 ]
    [[ "${output}" == *"rescan-scan.sh"* && "${output}" == *"Exit codes:"* ]]
    [ -z "${stderr}" ]
  done
  [ ! -s "${STUB_LOG}" ]
}

@test "a missing grype exits 127 and names it" {
  local real_jq ln_bin
  real_jq="$(command -v jq)" ln_bin="$(command -v ln)"
  stubs_path_without grype
  "${ln_bin}" -s "${real_jq}" "${PATH}/jq"
  STUB_RAW="${INDEX}" run -127 bash "${SCRIPT}"
  [[ "${output}" == *"grype"* ]]
}

# jq_stops_the_list: a jq that prints the first platform of the list and then fails; every other call is the real jq.
jq_stops_the_list() {
  local real
  real="$(command -v jq)"
  stub jq "if [[ \"\$*\" == *'.manifests[]?'* ]]; then \"${real}\" \"\$@\" | head -n 1; exit 5; fi; exec \"${real}\" \"\$@\""
}

@test "a jq that fails half way through the platform list stops the scan, no platform is left out" {
  jq_stops_the_list
  STUB_RAW="${INDEX}" run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"::error::cannot read the platforms of ghcr.io/o/r/backend@sha256:abc (jq failed)"* ]]
  run ! grep -q '^grype ' "${STUB_LOG}"
}

@test "the report of an earlier run never stands for this one" {
  mkdir -p parts
  printf '{"matches":[%s]}' "${M1}" >parts/backend.linux_amd64.json
  printf '{"matches":[%s]}' "${M1}" >parts/backend.linux_arm64_v8.json
  STUB_GRYPE_NOFILE=1 STUB_RAW="${INDEX}" run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"::error::grype failed on "* ]]
  [ ! -f findings/backend.json ]
}

@test "the earlier report of a single-platform manifest never stands for this one" {
  mkdir -p parts
  printf '{"matches":[%s]}' "${M1}" >parts/backend..json
  STUB_GRYPE_NOFILE=1 STUB_RAW='{"schemaVersion":2,"layers":[]}' run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [ ! -f findings/backend.json ]
}

@test "findings/NAME.json is renamed into place: no half file stays when the merge fails" {
  printf '{"matches":[%s]}' "${M1}" >"${GRYPE_DIR}/default.json"
  local real
  real="$(command -v jq)"
  stub jq "if [[ \"\$*\" == *'unique_by'* ]]; then echo '{\"matches\":[' ; exit 5; fi; exec \"${real}\" \"\$@\""
  STUB_RAW="${INDEX}" run bash "${SCRIPT}"
  [ "${status}" -ne 0 ]
  [ ! -e findings/backend.json ]
  [ -z "$(ls -A findings)" ]
}

@test "a platform report whose matches is not an array fails the scan" {
  for body in '{"matches":{}}' '{"matches":"x"}' '{"matches":3}' '{}'; do
    printf '%s' "${body}" >"${GRYPE_DIR}/default.json"
    STUB_RAW="${INDEX}" run bash "${SCRIPT}"
    [ "${status}" -eq 1 ] || {
      echo "${body}: status ${status}"; return 1
    }
    [[ "${output}" == *"::error::grype failed on "* ]] || {
      echo "${body}: ${output}"; return 1
    }
    [ ! -f findings/backend.json ]
  done
}

@test "the error lines go to stderr" {
  STUB_INSPECT_FAIL=1 run --separate-stderr bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [ -z "${output}" ]
  [[ "${stderr}" == *"::error::cannot read the platforms"* ]]
}

@test "an unknown option or a stray word exits 2 and no tool is called" {
  for arg in --hepl stray -x; do
    run bash "${SCRIPT}" "${arg}"
    [ "${status}" -eq 2 ] || {
      echo "${arg}: status ${status}"; return 1
    }
    [[ "${output}" == *"${arg}"* ]]
  done
  [ ! -s "${STUB_LOG}" ]
}

@test "a jq that fails only on its first call does not turn an index into a single manifest" {
  local real
  real="$(command -v jq)"
  stub jq "n=\"${BATS_TEST_TMPDIR}/jq-calls\"; if [[ ! -e \"\$n\" ]]; then : > \"\$n\"; exit 5; fi; exec \"${real}\" \"\$@\""
  STUB_RAW="${INDEX}" run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"::error::cannot parse the manifest of ghcr.io/o/r/backend@sha256:abc"* ]]
  run ! grep -q '^grype ' "${STUB_LOG}"
}

@test "a findings file of an earlier run is removed, so a failed run leaves no result" {
  mkdir -p findings
  printf '{"matches":[]}' >findings/backend.json
  STUB_INSPECT_FAIL=1 run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [ ! -e findings/backend.json ]
}

@test "a run that stops at a missing tool leaves no findings file of an earlier run" {
  mkdir -p findings
  printf '{"matches":[]}' >findings/backend.json
  stubs_path_without grype
  run -127 bash "${SCRIPT}"
  [ ! -e findings/backend.json ]
}
