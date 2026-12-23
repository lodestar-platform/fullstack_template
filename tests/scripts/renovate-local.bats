#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# renovate-local.bats — scripts/renovate-local.sh: the pinned Renovate image runs read-only and lookup-only,
# the token goes by name, the summary lists each update and each lookup failure, and --strict fails on a
# lookup failure or an invalid config. docker is a stub that records its arguments, one per line, and prints
# the fixture named by STUB_LOG as the Renovate log; the real image runs in the main loop and in CI.
# -----------------------------------------------------------------------------

bats_require_minimum_version 1.5.0

# The pin lives on one line of the script, which Renovate rewrites on a bump; read it, never repeat it.
IMAGE="$(sed -n 's/^RENOVATE_IMAGE_DEFAULT="\(.*\)"$/\1/p' "${BATS_TEST_DIRNAME}/../../scripts/renovate-local.sh")"

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  SCRIPT="${REPO_ROOT}/scripts/renovate-local.sh"
  FIX="${BATS_TEST_DIRNAME}/fixtures/renovate"
  STUBS="${BATS_TEST_TMPDIR}/bin"
  export ARGS="${BATS_TEST_TMPDIR}/docker.args"
  export STUB_LOG="${FIX}/ok.jsonl"
  unset RENOVATE_GITHUB_COM_TOKEN RENOVATE_IMAGE
  mkdir -p "${STUBS}"
  cat >"${STUBS}/docker" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$ARGS"
[[ "${STUB_EXIT:-0}" == 0 ]] || exit "$STUB_EXIT"
[[ "$1" == run ]] && cat "$STUB_LOG"
exit 0
SH
  chmod +x "${STUBS}/docker"
  PATH="${STUBS}:${PATH}"
  # A repository copy of the script, so tests can place it in a path of their choosing.
  OUTLOG="${BATS_TEST_TMPDIR}/dry.jsonl"
}

# A copy of the script (with its lib/common.sh) under $1, standing in for a checkout; the script finds its repo from its own path.
checkout() {
  mkdir -p "$1/scripts/lib"
  cp "${REPO_ROOT}/scripts/renovate-local.sh" "$1/scripts/"
  cp "${REPO_ROOT}/scripts/lib/common.sh" "$1/scripts/lib/"
}

@test "validate runs the pinned image with the validator" {
  [ -n "${IMAGE}" ]
  run bash "${SCRIPT}" validate
  [ "${status}" -eq 0 ]
  grep -Fxq "${IMAGE}" "${ARGS}"
  grep -Fxq renovate-config-validator "${ARGS}"
  grep -Fxq -- --strict "${ARGS}"
  grep -Eq ':/repo:ro$' "${ARGS}"
}

@test "dry run is lookup only on the local platform" {
  run bash "${SCRIPT}" dry-run --log "${OUTLOG}"
  [ "${status}" -eq 0 ]
  grep -Fxq RENOVATE_PLATFORM=local "${ARGS}"
  grep -Fxq RENOVATE_DRY_RUN=lookup "${ARGS}"
  grep -Fxq RENOVATE_ONBOARDING=false "${ARGS}"
}

@test "the dry run never probes a cloud metadata server" {
  run bash "${SCRIPT}" dry-run --log "${OUTLOG}"
  [ "${status}" -eq 0 ]
  grep -Fxq METADATA_SERVER_DETECTION=none "${ARGS}"
}

@test "include globs become a json array" {
  run bash "${SCRIPT}" dry-run --log "${OUTLOG}" --include 'Dockerfile.*' --include 'frontend-nextjs/package.json'
  [ "${status}" -eq 0 ]
  grep -Fxq 'RENOVATE_INCLUDE_PATHS=["Dockerfile.*","frontend-nextjs/package.json"]' "${ARGS}"
}

@test "the token is passed by name and never printed" {
  export RENOVATE_GITHUB_COM_TOKEN=tok-should-not-leak
  run bash "${SCRIPT}" dry-run --log "${OUTLOG}"
  [ "${status}" -eq 0 ]
  grep -Fxq RENOVATE_GITHUB_COM_TOKEN "${ARGS}"
  [[ "${output}" != *tok-should-not-leak* ]]
  run ! grep -q tok-should-not-leak "${ARGS}"
  run ! grep -q tok-should-not-leak "${OUTLOG}"
}

@test "without a token one skip hint goes to stderr" {
  run --separate-stderr bash "${SCRIPT}" dry-run --log "${OUTLOG}"
  [ "${status}" -eq 0 ]
  [ "$(grep -c 'is not set' <<<"${stderr}")" -eq 1 ]
  [[ "${stderr}" == *"Renovate skips GitHub tag and release lookups without one"* ]]
  [[ "${stderr}" == *RENOVATE_GITHUB_COM_TOKEN* ]]
  run ! grep -Fxq RENOVATE_GITHUB_COM_TOKEN "${ARGS}"
}

@test "the summary lists each update with its branch and wait" {
  run bash "${SCRIPT}" dry-run --log "${OUTLOG}"
  [ "${status}" -eq 0 ]
  grep -E 'libc6 +2\.41-12\+deb13u5 +2\.41-12\+deb13u6 +patch +debian-security-fixes-in-the-images' <<<"${output}"
  grep -E 'gcr\.io/distroless/python3-debian13 .*digest abcdef012345 +digest +gcr\.io-distroless-python3-debian13-digest +release age' <<<"${output}"
  last="$(tail -n1 <<<"${output}")"
  [[ "${last}" == "3 dependencies, 2 updates (1 waiting for the release age), 0 lookup failures; log: ${OUTLOG}" ]]
  [ -s "${OUTLOG}" ]
}

@test "strict fails on a lookup failure and names it" {
  STUB_LOG="${FIX}/lookup-failure.jsonl" run bash "${SCRIPT}" dry-run --strict --log "${OUTLOG}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *libfoo* ]]
  [[ "${output}" == *"LOOKUP FAILED"* ]]
}

@test "an empty cell is a dash, so the columns stay put" {
  STUB_LOG="${FIX}/lookup-failure.jsonl" run bash "${SCRIPT}" dry-run --log "${OUTLOG}"
  [ "${status}" -eq 0 ]
  grep -E 'libbar +- +LOOKUP FAILED +- +- +-$' <<<"${output}"
}

@test "an empty string cell is a dash too" {
  STUB_LOG="${FIX}/empty-string.jsonl" run bash "${SCRIPT}" dry-run --log "${OUTLOG}"
  [ "${status}" -eq 0 ]
  grep -E 'libbaz +- +LOOKUP FAILED +- +- +-$' <<<"${output}"
}

@test "an update row with an empty current value shows the digest" {
  STUB_LOG="${FIX}/empty-value-digest.jsonl" run bash "${SCRIPT}" dry-run --log "${OUTLOG}"
  [ "${status}" -eq 0 ]
  grep -E 'libdig +sha256:1{64} +digest abcdef012345 +digest' <<<"${output}"
}

@test "strict fails when nothing was looked up, and says so" {
  STUB_LOG="${FIX}/no-deps.jsonl" run bash "${SCRIPT}" dry-run --strict --log "${OUTLOG}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"strict: no dependency was looked up (check --include)"* ]]
}

@test "without strict an empty lookup still exits 0" {
  STUB_LOG="${FIX}/no-deps.jsonl" run bash "${SCRIPT}" dry-run --log "${OUTLOG}"
  [ "${status}" -eq 0 ]
}

@test "an invalid config fails every run, strict or not" {
  STUB_LOG="${FIX}/invalid-config.jsonl" run bash "${SCRIPT}" dry-run --log "${OUTLOG}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"Renovate refused renovate.json5 (invalid config); run: make renovate-validate"* ]]
}

@test "strict fails on an invalid config" {
  STUB_LOG="${FIX}/invalid-config.jsonl" run bash "${SCRIPT}" dry-run --strict --log "${OUTLOG}"
  [ "${status}" -eq 1 ]
}

@test "without strict a lookup failure still exits 0" {
  STUB_LOG="${FIX}/lookup-failure.jsonl" run bash "${SCRIPT}" dry-run --log "${OUTLOG}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"LOOKUP FAILED"* ]]
}

@test "docker missing exits 3 with a clear message" {
  # a PATH holding only the basics, no docker
  bare="${BATS_TEST_TMPDIR}/bare"
  mkdir -p "${bare}"
  for c in bash dirname basename cat date tput uname sed tr mkdir id rm mktemp git grep head tail cut; do
    p="$(command -v "${c}" || true)"
    [ -z "${p}" ] || ln -s "${p}" "${bare}/${c}"
  done
  PATH="${bare}" run bash "${SCRIPT}" validate
  [ "${status}" -eq 3 ]
  [[ "${output}" == *"docker is needed"* ]]
}

@test "paths with spaces are quoted in the docker arguments" {
  checkout "${BATS_TEST_TMPDIR}/a b"
  run bash "${BATS_TEST_TMPDIR}/a b/scripts/renovate-local.sh" validate
  [ "${status}" -eq 0 ]
  grep -Fxq -- "${BATS_TEST_TMPDIR}/a b:/repo:ro" "${ARGS}"
}

@test "a linked worktree also mounts its git dir at the same path" {
  main="${BATS_TEST_TMPDIR}/main"
  checkout "${main}"
  git -C "${main}" init -q
  git -C "${main}" -c user.name=t -c user.email=t@example.com add -A
  git -C "${main}" -c user.name=t -c user.email=t@example.com commit -qm init
  git -C "${main}" worktree add -q "${BATS_TEST_TMPDIR}/wt" -b wt
  run bash "${BATS_TEST_TMPDIR}/wt/scripts/renovate-local.sh" validate
  [ "${status}" -eq 0 ]
  common="$(cd "${main}/.git" && pwd -P)"
  grep -Fxq -- "${common}:${common}:ro" "${ARGS}"
  # a normal clone mounts only the repository
  run bash "${main}/scripts/renovate-local.sh" validate
  [ "${status}" -eq 0 ]
  [ "$(grep -c ':ro$' "${ARGS}")" -eq 1 ]
}

@test "a docker error exits 3" {
  export STUB_EXIT=125
  run bash "${SCRIPT}" dry-run --log "${OUTLOG}"
  [ "${status}" -eq 3 ]
  [[ "${output}" == *"docker could not run the Renovate image"* ]]
}

@test "an unknown subcommand prints usage and exits 2" {
  run bash "${SCRIPT}" frobnicate
  [ "${status}" -eq 2 ]
  [[ "${output}" == *Usage:* ]]
}

@test "a rate-limited run warns that the results are incomplete" {
  STUB_LOG="${FIX}/rate-limit.jsonl" run bash "${SCRIPT}" dry-run --log "${OUTLOG}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"GitHub refused requests as rate-limited"*"so the results are incomplete"* ]]
}

@test "strict fails when the rate limit was hit" {
  STUB_LOG="${FIX}/rate-limit.jsonl" run bash "${SCRIPT}" dry-run --strict --log "${OUTLOG}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"strict: GitHub refused requests as rate-limited, so the lookups are incomplete; set RENOVATE_GITHUB_COM_TOKEN"* ]]
}

@test "a run without rate-limit lines does not warn" {
  run bash "${SCRIPT}" dry-run --log "${OUTLOG}"
  [ "${status}" -eq 0 ]
  [[ "${output}" != *"results are incomplete"* ]]
}

@test "a run without a token says how many dependencies were not looked up" {
  STUB_LOG="${FIX}/token-required.jsonl" run bash "${SCRIPT}" dry-run --log "${OUTLOG}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"2 dependencies were not looked up"* ]]
  [[ "${output}" == *"export RENOVATE_GITHUB_COM_TOKEN and run again"* ]]
}

@test "strict fails when dependencies need a GitHub token" {
  STUB_LOG="${FIX}/token-required.jsonl" run bash "${SCRIPT}" dry-run --strict --log "${OUTLOG}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"strict: 2 dependencies were not looked up without a GitHub token; set RENOVATE_GITHUB_COM_TOKEN"* ]]
}

@test "one skipped dependency reads in the singular" {
  STUB_LOG="${FIX}/token-required-one.jsonl" run bash "${SCRIPT}" dry-run --log "${OUTLOG}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"1 dependency was not looked up"* ]]
  [[ "${output}" != *"1 dependencies"* ]]
}

@test "a token in the environment is in no docker argument of validate and dry-run, and in no output" {
  RENOVATE_GITHUB_COM_TOKEN=tok-sentinel-4711 run bash "${SCRIPT}" validate
  [ "${status}" -eq 0 ]
  [[ "${output}" != *tok-sentinel-4711* ]]
  run ! grep -q tok-sentinel-4711 "${ARGS}"
  RENOVATE_GITHUB_COM_TOKEN=tok-sentinel-4711 run bash "${SCRIPT}" dry-run --log "${OUTLOG}"
  [ "${status}" -eq 0 ]
  [[ "${output}" != *tok-sentinel-4711* ]]
  run ! grep -q tok-sentinel-4711 "${ARGS}"
}

@test "a log folder that cannot be created gives one clear message and exit 1" {
  : >"${BATS_TEST_TMPDIR}/afile"
  run bash "${SCRIPT}" dry-run --log "${BATS_TEST_TMPDIR}/afile/sub/dry.jsonl"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"cannot write the Renovate log ${BATS_TEST_TMPDIR}/afile/sub/dry.jsonl"* ]]
  [[ "${output}" != *"failed at"* ]]
}

@test "a log that cannot be written gives one clear message and exit 1, and docker does not run" {
  mkdir "${BATS_TEST_TMPDIR}/adir"
  run bash "${SCRIPT}" dry-run --log "${BATS_TEST_TMPDIR}/adir"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"cannot write the Renovate log ${BATS_TEST_TMPDIR}/adir"* ]]
  [[ "${output}" != *"failed at"* ]]
  [ ! -e "${ARGS}" ]
}

@test "a TERM during the docker run removes the work folder and exits 143" {
  # The stand-in signals its parent (the script) once, then returns.
  cat >"${STUBS}/docker" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$ARGS"
kill -TERM "$PPID"
exit 0
SH
  run bash "${SCRIPT}" validate
  [ "${status}" -eq 143 ]
  work="$(sed -n 's|^\(.*\):/tmp/renovate$|\1|p' "${ARGS}")"
  [ -n "${work}" ]
  [ ! -e "${work}" ]
}

@test "the work folder is gone after a normal run too" {
  run bash "${SCRIPT}" validate
  [ "${status}" -eq 0 ]
  work="$(sed -n 's|^\(.*\):/tmp/renovate$|\1|p' "${ARGS}")"
  [ -n "${work}" ]
  [ ! -e "${work}" ]
}

@test "an INT during the docker run removes the work folder and exits 130" {
  cat >"${STUBS}/docker" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$ARGS"
kill -INT "$PPID"
exit 0
SH
  run bash "${SCRIPT}" validate
  [ "${status}" -eq 130 ]
  work="$(sed -n 's|^\(.*\):/tmp/renovate$|\1|p' "${ARGS}")"
  [ -n "${work}" ]
  [ ! -e "${work}" ]
}
