#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# adopt.bats — infra/adapt/adopt.sh records the template release in .template-version and starts the
# adopter's own version line. test_adopt.py pins what it writes into the identity files.
# -----------------------------------------------------------------------------

setup() {
  REPO="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  R="${BATS_TEST_TMPDIR}/repo"
  mkdir -p "${R}"
  printf 'name: your-service-name\n' >"${R}/project.yaml"
  printf '{\n  ".": "4.2.0"\n}\n' >"${R}/.release-please-manifest.json"
  cp "${REPO}/release-please-config.json" "${R}/"
  export ADOPT_CONF="${BATS_TEST_TMPDIR}/adopt.conf" ADAPT_ROOT="${R}"
  printf 'SERVICE_NAME="demo"\nDOMAIN="example.test"\nREGISTRY="registry.example.test"\n' >"${ADOPT_CONF}"
}

adopt() { run bash "${REPO}/infra/adapt/adopt.sh" "$@"; }

# The version file release-please writes, named once in its config.
version_file() { jq -r '."version-file"' "${R}/release-please-config.json"; }
manifest() { jq -r '."."' "${R}/.release-please-manifest.json"; }

@test "adoption writes the release tag from release-please's manifest" {
  adopt
  [ "${status}" -eq 0 ]
  [ "$(cat "${R}/.template-version")" = "v4.2.0" ]
  [[ "${output}" == *".template-version: v4.2.0"* ]]
}

@test "a dry run names the record and the reset and writes neither" {
  adopt --dry-run
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"Would change: .template-version"* ]]
  [[ "${output}" == *"Would change: .release-please-manifest.json"* ]]
  [[ "${output}" == *".template-version: v4.2.0"* ]]
  [[ "${output}" == *".release-please-manifest.json reset to 0.0.0"* ]]
  [ ! -e "${R}/.template-version" ]
  [ "$(manifest)" = "4.2.0" ]
}

@test "a re-run keeps the recorded version (the adopter moves it after an upgrade)" {
  echo "v4.0.0" >"${R}/.template-version"
  adopt
  [ "${status}" -eq 0 ]
  [ "$(cat "${R}/.template-version")" = "v4.0.0" ]
  [ "$(manifest)" = "4.2.0" ]
  [[ "${output}" == *"already records v4.0.0"* ]]
}

@test "without a manifest version nothing is written and the run still passes" {
  rm "${R}/.release-please-manifest.json"
  adopt
  [ "${status}" -eq 0 ]
  [ ! -e "${R}/.template-version" ]
  [ ! -e "${R}/.release-please-manifest.json" ]
  [[ "${output}" == *"is not written"* ]]
}

@test "running adoption twice keeps the first record" {
  adopt
  [ "${status}" -eq 0 ]
  printf '{\n  ".": "9.9.9"\n}\n' >"${R}/.release-please-manifest.json"
  adopt
  [ "${status}" -eq 0 ]
  [ "$(cat "${R}/.template-version")" = "v4.2.0" ]
  [[ "${output}" == *"already records v4.2.0"* ]]
}

@test "adoption then starts the adopter's own version line: the manifest and the version file reset" {
  echo "4.2.0" >"${R}/$(version_file)"
  adopt
  [ "${status}" -eq 0 ]
  [ "$(cat "${R}/.template-version")" = "v4.2.0" ] # recorded from the manifest before the reset
  [ "$(manifest)" = "0.0.0" ]
  [ "$(cat "${R}/$(version_file)")" = "0.0.0" ]
  [[ "${output}" == *".release-please-manifest.json reset to 0.0.0"* ]]
}

@test "without a version file the reset creates none" {
  adopt
  [ "${status}" -eq 0 ]
  [ "$(manifest)" = "0.0.0" ]
  [ ! -e "${R}/$(version_file)" ]
}

@test "a second run never resets the adopter's own releases" {
  echo "4.2.0" >"${R}/$(version_file)"
  adopt
  [ "${status}" -eq 0 ]
  printf '{\n  ".": "1.3.0"\n}\n' >"${R}/.release-please-manifest.json"
  echo "1.3.0" >"${R}/$(version_file)"
  adopt
  [ "${status}" -eq 0 ]
  [ "$(manifest)" = "1.3.0" ]
  [ "$(cat "${R}/$(version_file)")" = "1.3.0" ]
  [[ "${output}" != *"reset to 0.0.0"* ]]
}
