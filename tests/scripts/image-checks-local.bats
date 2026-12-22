#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# image-checks-local.bats — scripts/ci/image-checks-local.sh (make image-checks) against a stub docker:
# it builds with the manifest's own build arguments (the way ci.yml does), checks strictly, removes the images.
# -----------------------------------------------------------------------------

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  SCRIPT="${REPO_ROOT}/scripts/ci/image-checks-local.sh"
  export STUB_LOG="${BATS_TEST_TMPDIR}/docker.log"
  : >"${STUB_LOG}"
  export IMAGE_CHECKS_POLL=0.05
  export IMAGE_CHECKS_MANIFEST="${BATS_TEST_TMPDIR}/images.yml"
  cat >"${IMAGE_CHECKS_MANIFEST}" <<'YML'
schema_version: 1
runners:
  linux/amd64: ubuntu-24.04
images:
  - id: slim
    repository: "ghcr.io/${OWNER}/${REPO}/slim"
    dockerfile: Dockerfile.slim
    context: ctx
    distroless: true
    build_args:
      VERSION: "${VERSION}"
      EXTRA: "from-manifest"
  - id: full
    repository: "ghcr.io/${OWNER}/${REPO}/full"
    dockerfile: Dockerfile.full
    distroless: false
YML
  mkdir -p "${BATS_TEST_TMPDIR}/bin"
  cp "${BATS_TEST_DIRNAME}/fixtures/docker-stub.sh" "${BATS_TEST_TMPDIR}/bin/docker"
  PATH="${BATS_TEST_TMPDIR}/bin:${PATH}"
}

@test "the build uses the manifest's build arguments, expanded, plus the label values" {
  run bash "${SCRIPT}" slim
  [ "${status}" -eq 0 ]
  line="$(grep '^buildx build' "${STUB_LOG}")"
  [[ "${line}" == *"--build-arg EXTRA=from-manifest"* ]]
  [[ "${line}" == *"--build-arg VERSION=0.0.0"* ]]
  [[ "${line}" == *"--build-arg SOURCE_URL="* ]]
  [[ "${line}" == *"--build-arg VCS_REF="* ]]
  [[ "${line}" == *"--build-arg BUILD_DATE="* ]]
  [[ "${line}" == *"--file Dockerfile.slim"* ]]
  [[ "${line}" == *" ctx" ]]
}

@test "every image of the manifest is built, checked strictly and removed by its exact tag" {
  run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"image-checks: slim"*"[strict]"* ]]
  [[ "${output}" == *"image-checks: full"*"[strict]"* ]]
  [ "$(grep -c '^buildx build' "${STUB_LOG}")" -eq 2 ]
  for id in slim full; do
    tag="$(grep '^buildx build' "${STUB_LOG}" | sed -n "s/.*--tag \\(image-checks-local\\/${id}:[^ ]*\\).*/\\1/p")"
    [ -n "${tag}" ]
    grep -qx "rmi ${tag}" "${STUB_LOG}"
  done
}

@test "an unknown image id fails" {
  run bash "${SCRIPT}" nope
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"::error::"*"nope"* ]]
}

@test "a failing check makes the run fail, and the image is still removed" {
  STUB_USER=0 run bash "${SCRIPT}" slim
  [ "${status}" -ne 0 ]
  grep -q '^rmi image-checks-local/slim:' "${STUB_LOG}"
}

@test "a failing build skips that image's checks, the next image is still built and checked, and the run fails" {
  STUB_BUILD_FAIL_ID=slim run bash "${SCRIPT}" slim full
  [ "${status}" -eq 1 ]
  [ "$(grep -c '^buildx build' "${STUB_LOG}")" -eq 2 ]
  [[ "${output}" == *"image-checks: full"* ]]
  [[ "${output}" == *"::error::build of 'slim' failed"* ]]
  [[ "${output}" != *"image-checks: slim"* ]]
  run grep -q '^rmi image-checks-local/slim:' "${STUB_LOG}"
  [ "${status}" -ne 0 ]
}

@test "a failed build ends the run with its own exit code, after the later images are checked" {
  STUB_BUILD_FAIL_ID=slim STUB_BUILD_FAIL_RC=3 STUB_USER=0 run bash "${SCRIPT}" slim full
  [ "${status}" -eq 3 ]
  [[ "${output}" == *"image-checks: full"* ]]
}

# ---- tools, an empty list, signals, a failed removal ----

@test "a missing tool is exit 127 and one line names all the missing ones, before anything is built" {
  mkdir -p "${BATS_TEST_TMPDIR}/tools"
  for t in bash env sed dirname cat awk grep mktemp rm id date sort head tail tr cut python3; do
    [ ! -e "/usr/bin/${t}" ] || ln -sf "/usr/bin/${t}" "${BATS_TEST_TMPDIR}/tools/${t}"
  done
  # a copy without .tools/bin: the script puts that folder first on PATH, and CI has jq in it
  mkdir -p "${BATS_TEST_TMPDIR}/copy/scripts/ci"
  cp "${SCRIPT}" "${BATS_TEST_TMPDIR}/copy/scripts/ci/"
  cp -R "${REPO_ROOT}/scripts/lib" "${BATS_TEST_TMPDIR}/copy/scripts/lib"
  PATH="${BATS_TEST_TMPDIR}/tools" run -127 bash "${BATS_TEST_TMPDIR}/copy/scripts/ci/image-checks-local.sh"
  [[ "${output}" == *"missing tool"*"docker"*"jq"*"git"* ]]
  [ ! -s "${STUB_LOG}" ]
}

@test "a manifest without images is an error (exit 1), never a quiet pass" {
  printf 'schema_version: 1\nimages: []\n' >"${IMAGE_CHECKS_MANIFEST}"
  run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"::error::"* ]]
  [ ! -s "${STUB_LOG}" ]
}

@test "an unreadable manifest is an error (exit 1)" {
  IMAGE_CHECKS_MANIFEST="${BATS_TEST_TMPDIR}/none.yml" run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"::error::"* ]]
}

@test "INT and TERM remove the images of this run by exact tag, the one being built included" {
  for pair in INT:130 TERM:143; do
    sig="${pair%%:*}" want="${pair##*:}"
    : >"${STUB_LOG}"
    rm -f "${BATS_TEST_TMPDIR}/hang" "${BATS_TEST_TMPDIR}/hang.release"
    STUB_BUILD_HANG="${BATS_TEST_TMPDIR}/hang" STUB_BUILD_HANG_ID=full env --default-signal=INT bash "${SCRIPT}" slim full >"${BATS_TEST_TMPDIR}/out" 2>&1 &
    pid=$!
    for _ in $(seq 1 100); do
      [ -e "${BATS_TEST_TMPDIR}/hang" ] && break
      sleep 0.05
    done
    [ -e "${BATS_TEST_TMPDIR}/hang" ]
    kill "-${sig}" "${pid}"
    : >"${BATS_TEST_TMPDIR}/hang.release"
    rc=0
    wait "${pid}" || rc=$?
    [ "${rc}" -eq "${want}" ]
    for id in slim full; do
      tag="$(sed -n "s/^buildx build.*--tag \\(image-checks-local\\/${id}:[^ ]*\\).*/\\1/p" "${STUB_LOG}")"
      [ -n "${tag}" ]
      [ "$(grep -cx "rmi ${tag}" "${STUB_LOG}")" -eq 1 ]
    done
  done
}

@test "a failed removal is a warning on stderr with the tag, and the run still ends well" {
  STUB_FAIL=rmi run --separate-stderr bash "${SCRIPT}" slim
  [ "${status}" -eq 0 ]
  tag="$(sed -n 's/^buildx build.*--tag \(image-checks-local\/slim:[^ ]*\).*/\1/p' "${STUB_LOG}")"
  [[ "${stderr}" == *"${tag}"* ]]
  [[ "${stderr}" == *"could not remove"* ]]
}

@test "an option-like argument is a usage error (2) with the usage; --help prints the usage and exits 0" {
  run --separate-stderr bash "${SCRIPT}" --bogus
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"Usage:"* ]]
  [ ! -s "${STUB_LOG}" ]
  run bash "${SCRIPT}" --help
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"Usage:"* ]]
}

@test "the messages about the manifest go to stderr" {
  printf 'schema_version: 1\nimages: []\n' >"${IMAGE_CHECKS_MANIFEST}"
  run --separate-stderr bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"::error::"* ]]
  [[ "${output}" != *"::error::"* ]]
}

@test "a stop before any image was built leaves nothing to remove and warns about nothing" {
  rm -f "${BATS_TEST_TMPDIR}/hang" "${BATS_TEST_TMPDIR}/hang.release"
  STUB_INSPECT_RC=1 STUB_BUILD_HANG="${BATS_TEST_TMPDIR}/hang" STUB_BUILD_HANG_ID=slim env --default-signal=INT bash "${SCRIPT}" slim >"${BATS_TEST_TMPDIR}/out" 2>&1 &
  pid=$!
  for _ in $(seq 1 100); do
    [ -e "${BATS_TEST_TMPDIR}/hang" ] && break
    sleep 0.05
  done
  [ -e "${BATS_TEST_TMPDIR}/hang" ]
  kill -INT "${pid}"
  : >"${BATS_TEST_TMPDIR}/hang.release"
  rc=0
  wait "${pid}" || rc=$?
  [ "${rc}" -eq 130 ]
  run grep -c "could not remove" "${BATS_TEST_TMPDIR}/out"
  [ "${output}" = "0" ]
  run grep -q '^rmi ' "${STUB_LOG}"
  [ "${status}" -ne 0 ]
}
