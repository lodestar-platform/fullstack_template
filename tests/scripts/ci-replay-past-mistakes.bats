#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# ci-replay-past-mistakes.bats — one test for each way that our earlier home-made replays gave a wrong answer. The name of a test
# is the mistake; the body shows the protection. The stand-ins are the ones of ci-replay.bats (lib/ci-replay.bash).
# -----------------------------------------------------------------------------

# shellcheck disable=SC2154,SC2030,SC2031,SC2016,SC2034 # $output, $stderr and $status are bats's, set by run
bats_require_minimum_version 1.5.0
load lib/ci-replay

# add_job NAME BODY: a job of ci.yml that needs `changes`, committed as HEAD; the plan fixture gets a success for it.
add_job() {
  printf '\n  %s:\n    needs: [changes]\n    runs-on: ubuntu-24.04\n%s\n' "$1" "$2" >>"${WORK}/.github/workflows/ci.yml"
  git -C "${WORK}" commit -q -am "add ${1}"
  HEAD_SHA="$(git -C "${WORK}" rev-parse HEAD)"
  cp "${FIX}/plan-all.json" "${BATS_TEST_TMPDIR}/plan.json"
  printf '{"job":"CI/%s","jobID":"%s","matrix":{},"jobResult":"success"}\n' "$1" "$1" >>"${BATS_TEST_TMPDIR}/plan.json"
  make_run_act "${BATS_TEST_TMPDIR}/plan.json"
}

@test "an unset variable became an empty string, and nobody noticed: the report names every vars.X that the job reads and the file lacks" {
  make_docker
  add_job zzz-vars '    steps:
      - run: echo "${{ vars.CODE_SECURITY }} ${{ vars.OTHER }}"'
  runj zzz-vars
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"vars.CODE_SECURITY"* ]]
  [[ "${stderr}" == *"vars.OTHER"* ]]
  jq -r '.[0].reason' "${BATS_TEST_TMPDIR}/out/results.json" | grep -q 'vars.CODE_SECURITY.*vars.OTHER'
  printf 'CODE_SECURITY=off\nOTHER=x\n' >"${BATS_TEST_TMPDIR}/my.vars"
  runj zzz-vars --var-file "${BATS_TEST_TMPDIR}/my.vars"
  [ "${status}" -eq 0 ]
  [[ "${stderr}" != *"vars."* ]]
  [[ "$(jq -r '.[0].reason' "${BATS_TEST_TMPDIR}/out/results.json")" != *vars.* ]]
  printf 'OTHER=x\n' >"${BATS_TEST_TMPDIR}/my.vars"
  runj zzz-vars --var-file "${BATS_TEST_TMPDIR}/my.vars"
  [[ "${stderr}" == *"vars.CODE_SECURITY"* ]]
  [[ "${stderr}" != *"vars.OTHER"* ]]
}

@test "an unset variable read as vars['X'] or vars[\"X\"] was not named either, and a failing yq is no empty list" {
  make_docker
  add_job zzz-brackets '    steps:
      - run: echo "${{ vars['"'"'BRACKET_ONE'"'"'] }} ${{ vars["BRACKET_TWO"] }} ${{ vars.DOT_THREE }}"'
  runj zzz-brackets
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"vars.BRACKET_ONE"* ]]
  [[ "${stderr}" == *"vars.BRACKET_TWO"* ]]
  [[ "${stderr}" == *"vars.DOT_THREE"* ]]
  {
    printf '#!/bin/bash\n'
    printf 'if [[ "$*" == "-o=json . "*/wf/ci.yml ]]; then exit 1; fi\n'
    printf 'exec %q "$@"\n' "${TOOLS}/yq"
  } >"${BATS_TEST_TMPDIR}/bin/yq"
  chmod +x "${BATS_TEST_TMPDIR}/bin/yq"
  runj zzz-brackets
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"could not read the variables"* ]]
}

@test "a tool on our PATH was missing on the runner: a missing program is image-gap, by its exit code or by its words, never failed and never passed" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  as_job missing hadolint
  runj hadolint
  [ "${status}" -eq 1 ]
  grep -qE '^hadolint +image-gap .*gcloud' <<<"${output}"
  # act's exit code is lost (it says 1): the shell's own words still say it
  sed -i "s/exitcode '127'/exitcode '1'/" "${REC}/fixture.hadolint"
  runj hadolint
  [ "${status}" -eq 1 ]
  grep -qE '^hadolint +image-gap .*gcloud' <<<"${output}"
  [ "$(jq -r '.[0].result' "${BATS_TEST_TMPDIR}/out/results.json")" = image-gap ]
}

@test "a shallow clone made the secret scan report a false leak: the job starts on a clone with the whole history, the base and the head" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  # a long history before the base, so that a clone with --depth would still merge, and still be shallow
  rm -rf "${WORK}"
  EARLIER=6 make_source src/app.py
  cat >"${REC}/hook" <<HOOK
git -C "\${clone}" rev-parse --is-shallow-repository >"\${d}/shallow"
git -C "\${clone}" rev-list --count HEAD >"\${d}/count"
git -C "\${clone}" cat-file -e '${BASE}^{commit}' && git -C "\${clone}" cat-file -e '${HEAD_SHA}^{commit}' && echo yes >"\${d}/both"
HOOK
  runj hadolint
  [ "${status}" -eq 0 ]
  [ "$(cat "${REC}/run.1/shallow")" = false ]
  # all of the history of the head, and the merge commit
  [ "$(cat "${REC}/run.1/count")" = "$(($(git -C "${WORK}" rev-list --count "${HEAD_SHA}") + 1))" ]
  [ "$(cat "${REC}/run.1/both")" = yes ]
}

@test "a scanner ran and scanned nothing: gitleaks with 0 commits scanned after a run with more is zero-count" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  counted hadolint "9:52AM INF 14 commits scanned."
  runj hadolint
  [ "${status}" -eq 0 ]
  counted hadolint "9:52AM INF 0 commits scanned."
  runj hadolint
  [ "${status}" -eq 1 ]
  grep -qE '^hadolint +zero-count .*gitleaks was 14 last time and is 0 now' <<<"${output}"
  counted hadolint "9:52AM INF no history found"
  runj hadolint
  [ "${status}" -eq 1 ]
  grep -qE '^hadolint +zero-count .*gitleaks was 14 last time and is missing now' <<<"${output}"
}

@test "word splitting in the launcher mixed up job names: spaces, a star and a quote in matrix values stay one word" {
  make_docker
  add_job zzz-odd '    strategy:
      matrix:
        v: ["a b", "*", "it'"'"'s"]
    steps:
      - run: "true"'
  {
    grep -v '"jobID":"zzz-odd"' "${BATS_TEST_TMPDIR}/plan.json"
    printf '{"job":"CI/zzz-odd-1","jobID":"zzz-odd","matrix":{"v":"a b"},"jobResult":"success"}\n'
    printf '{"job":"CI/zzz-odd-2","jobID":"zzz-odd","matrix":{"v":"*"},"jobResult":"success"}\n'
    printf '{"job":"CI/zzz-odd-3","jobID":"zzz-odd","matrix":{"v":"it'"'"'s"},"jobResult":"success"}\n'
  } >"${BATS_TEST_TMPDIR}/odd.json"
  make_run_act "${BATS_TEST_TMPDIR}/odd.json"
  runj --all
  grep -qE "^zzz-odd \(a b\) +passed" <<<"${output}"
  grep -qE "^zzz-odd \(\*\) +passed" <<<"${output}"
  grep -qE "^zzz-odd \(it's\) +passed" <<<"${output}"
  # an option value with a star, a space and a quote reaches act as one unchanged argument, for one job and for --all
  local f n=0
  rm -rf "${REC}"/run.*
  runj hadolint --matrix "v:it's a * b"
  [ "${status}" -eq 0 ]
  [ "$(grep -xF -A1 -- --matrix "${REC}/run.1/args" | tail -n 1)" = "v:it's a * b" ]
  [ "$(grep -cxF -- --matrix "${REC}/run.1/args")" = 1 ]
  rm -rf "${REC}"/run.*
  runj --all --matrix "v:it's a * b"
  for f in "${REC}"/run.*/args; do
    n=$((n + 1))
    [ "$(grep -xF -A1 -- --matrix "${f}" | tail -n 1)" = "v:it's a * b" ]
    [ "$(grep -cxF -- --matrix "${f}")" = 1 ]
  done
  [ "${n}" -gt 1 ]
}

@test "tests passed as uid 1000 and failed on GitHub as 1001: the image has the user runner with uid 1001, and act's arguments do not change the user" {
  local f="${REPO_ROOT}/scripts/ci/ci-replay.Dockerfile"
  grep -q 'groupadd --gid 1001 runner' "${f}"
  grep -q 'useradd --uid 1001 --gid 1001 --create-home' "${f}"
  [ "$(tail -n 1 "${f}")" = "USER runner" ]
  make_docker
  make_run_act "${FIX}/plan-all.json"
  runj hadolint --matrix "v:1"
  [ "${status}" -eq 0 ]
  [ -z "$(grep -xE -- '(--user|-u|--userns|--privileged|--container-options|--container-cap-add)(=.*)?' "${REC}/run.1/args" || true)" ]
}

@test "a run: step without shell: has no pipefail on GitHub: the generated workflow has exactly the shell: lines of the original" {
  make_docker
  add_job zzz-shell '    steps:
      - run: echo no shell here
      - shell: bash
        run: echo bash here
      - shell: sh
        run: echo sh here'
  runj zzz-shell
  [ "${status}" -eq 0 ]
  local want got
  want="$(yq -o=json -I=0 '[.jobs.zzz-shell.steps[] | .shell // "none"]' "${WORK}/.github/workflows/ci.yml")"
  got="$(yq -o=json -I=0 '[.jobs.zzz-shell.steps[] | .shell // "none"]' "${REC}/run.1/wf/ci.yml")"
  [ "${want}" = '["none","bash","sh"]' ]
  [ "${got}" = "${want}" ]
  [ "$(yq '.defaults' "${REC}/run.1/wf/ci.yml")" = "$(yq '.defaults' "${WORK}/.github/workflows/ci.yml")" ]
  # a group runs the file of its reusable workflow as it is
  runj backend
  cmp <(yq -o=json -I=0 '[.jobs[].steps[] | .shell // "none"]' "${WORK}/.github/workflows/reusable-backend.yml") \
    <(yq -o=json -I=0 '[.jobs[].steps[] | .shell // "none"]' "${REC}/run.2/wf/lib/.github/workflows/reusable-backend.yml")
}

@test "every tool was on our PATH, so a missing install step was not seen: nothing of the computer is mounted into the job" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  runj hadolint
  [ "${status}" -eq 0 ]
  make_act "${FIX}/plan-none.json"
  plan
  [ "${status}" -eq 0 ]
  local args
  for args in "${REC}/run.1/args" "${REC}/args"; do
    [ -z "$(grep -xE -- '(--bind|-b|--volume|-v|--container-options|--bind-workdir)(=.*)?' "${args}" || true)" ]
    [ -z "$(grep -E -- '(^|[ =])-v |type=bind|docker.sock|--mount' "${args}" || true)" ]
    [ "$(grep -xF -A1 -- --container-daemon-socket "${args}" | tail -n 1)" = "-" ]
  done
}
