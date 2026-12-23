#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# err-trap.bats — every script of infra/security/local names the line of a failure it did not expect.
# -----------------------------------------------------------------------------

bats_require_minimum_version 1.5.0

setup() {
  LOCAL="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  BIN="${BATS_TEST_TMPDIR}/bin"
  mkdir -p "${BIN}"
}

# fake NAME — a NAME on PATH that fails with exit 7 and says nothing.
fake() {
  printf '#!/usr/bin/env bash\nexit 7\n' >"${BIN}/$1"
  chmod +x "${BIN}/$1"
}

@test "every executable script sets an ERR trap" {
  local f seen=0 missing=""
  for f in "${LOCAL}"/*.sh; do
    [ -x "${f}" ] || continue
    seen=$((seen + 1))
    grep -qE "^trap 'trap_err' ERR$" "${f}" || missing+=" ${f##*/}"
  done
  echo "without an ERR trap:${missing}"
  [ "${seen}" -gt 0 ]
  [ -z "${missing}" ]
}

@test "report.sh: an unexpected failure names the script and the line, and keeps the exit code" {
  fake jq
  mkdir -p "${BATS_TEST_TMPDIR}/out/sbom"
  : >"${BATS_TEST_TMPDIR}/out/sbom/backend.image.sbom.cdx.json"
  PATH="${BIN}:${PATH}" SEC_OUTPUT_DIR="${BATS_TEST_TMPDIR}/out" run --separate-stderr bash "${LOCAL}/report.sh" sbom
  [ "${status}" -eq 7 ]
  [ -z "${output}" ]
  [[ "${stderr}" =~ ERROR\ @\ .*/report\.sh:[0-9]+:\ jq.*\(exit\ 7\) ]]
}

@test "verify-base-images.sh: an unexpected failure names the script and the line, and keeps the exit code" {
  fake sed
  PATH="${BIN}:${PATH}" run --separate-stderr bash "${LOCAL}/verify-base-images.sh" --help
  [ "${status}" -eq 7 ]
  [ -z "${output}" ]
  [[ "${stderr}" =~ ERROR\ @\ .*/verify-base-images\.sh:[0-9]+:\ sed.*\(exit\ 7\) ]]
}
