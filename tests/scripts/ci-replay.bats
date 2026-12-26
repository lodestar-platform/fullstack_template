#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# ci-replay.bats — scripts/ci-replay.sh: plan (which jobs a pull request would start) and run (one job, and how it ended). A
# stand-in `act` on the PATH records its
# arguments, environment and working directory and prints a fixture log (fixtures/ci-replay/plan-*.json, the result lines of
# real act dry runs). The real act and Docker are never called. Each test builds its own throwaway repository from this tree's
# workflows and changes.sh; the fixtures' golden tables are in fixtures/ci-replay/table-*.txt.
# -----------------------------------------------------------------------------

# shellcheck disable=SC2154,SC2030,SC2031,SC2016,SC2034 # $output, $stderr and $status are bats's, set by run
bats_require_minimum_version 1.5.0
load lib/ci-replay

# ---- 1. the fixed flags -------------------------------------------------------------------------------------------------

@test "act_args: every fixed flag is there for plan and for run, and the container socket pair stays" {
  local mode args
  for mode in plan run; do
    args="$(bash -c 'source "$1"; shift; act_args "$@"' _ "${SCRIPT}" "${mode}" "" /s/event.json /s/clone /s)"
    for want in pull_request '-C' '/s/clone' '-W' '/s/wf/ci.yml' '-e' '/s/event.json' --json --verbose --no-cache-server --rm \
      --network bridge --remote-name replay-github --local-repository 'replay/local@v0=/s/wf/lib' \
      -P "ubuntu-24.04=${IMAGE}" -P ubuntu-latest= -P ubuntu-22.04= -P ubuntu-20.04= -P ubuntu-18.04= --pull=false --env-file /s/env --var-file /s/vars --secret-file /s/secrets --input-file /s/input; do
      grep -qxF -- "${want}" <<<"${args}" || {
        echo "${mode}: missing ${want}"
        false
      }
    done
    # act would map these labels to its own old images; an empty image makes it say "unsupported platform"
    for want in ubuntu-latest ubuntu-22.04 ubuntu-20.04 ubuntu-18.04; do
      [ "$(grep -xF -B1 -- "${want}=" <<<"${args}" | head -n 1)" = "-P" ]
    done
    [ "$(grep -xF -A1 -- --container-daemon-socket <<<"${args}" | tail -n 1)" = "-" ]
    [ "$(grep -xF -A1 -- --network <<<"${args}" | tail -n 1)" = "bridge" ]
    # the image is built here and never pulled; only the dry run is -n
    grep -qxF -- --pull=false <<<"${args}"
    if [ "${mode}" = plan ]; then
      grep -qxF -- -n <<<"${args}"
    else
      ! grep -qxF -- -n <<<"${args}"
    fi
  done
  args="$(bash -c 'source "$1"; shift; act_args "$@"' _ "${SCRIPT}" run backend /s/event.json /s/clone /s)"
  [ "$(grep -xF -A1 -- -j <<<"${args}" | tail -n 1)" = "backend" ]
}

@test "plan hands act every fixed flag, and no option or variable turns one off" {
  make_act "${FIX}/plan-none.json"
  plan
  [ "${status}" -eq 0 ]
  local s
  s="$(dirname "$(sed -n 3p "${REC}/args")")"
  printf '%s\n' pull_request -C "${s}/clone" -W "${s}/wf/ci.yml" -e "${s}/event.json" --json --verbose \
    --container-daemon-socket - --no-cache-server --rm --network bridge --remote-name replay-github \
    --local-repository "replay/local@v0=${s}/wf/lib" -P "ubuntu-24.04=${IMAGE}" --pull=false \
    -P ubuntu-latest= -P ubuntu-22.04= -P ubuntu-20.04= -P ubuntu-18.04= \
    --env-file "${s}/env" --var-file "${s}/vars" --secret-file "${s}/secrets" --input-file "${s}/input" -n \
    >"${BATS_TEST_TMPDIR}/expected-args"
  diff "${BATS_TEST_TMPDIR}/expected-args" "${REC}/args"
  rm -f "${REC}/args"
  plan --container-daemon-socket=x
  [ "${status}" -eq 2 ]
  [ ! -e "${REC}/args" ]
}

# ---- 2. credentials in the environment ----------------------------------------------------------------------------------

@test "every credential variable stops the script with exit 2, naming the variable and not the value" {
  make_act "${FIX}/plan-none.json"
  local v
  for v in GITHUB_TOKEN GH_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN \
    GOOGLE_APPLICATION_CREDENTIALS CLOUDSDK_AUTH_ACCESS_TOKEN AZURE_CLIENT_SECRET ARM_CLIENT_SECRET CLOUDFLARE_API_TOKEN \
    CLOUDFLARE_API_KEY DOCKER_AUTH_CONFIG DOCKER_PASSWORD NPM_TOKEN NODE_AUTH_TOKEN UV_PUBLISH_TOKEN VAULT_TOKEN BAO_TOKEN; do
    run --separate-stderr env "${v}=sekret-value-1" bash -c 'cd "$1" && bash "$2" plan' _ "${WORK}" "${SCRIPT}"
    [ "${status}" -eq 2 ] || {
      echo "${v}: exit ${status}"
      false
    }
    [[ "${stderr}${output}" == *"${v}"* ]]
    [[ "${stderr}${output}" != *sekret-value-1* ]]
    [ ! -e "${REC}/args" ]
  done
}

@test "an empty credential variable does not stop it" {
  make_act "${FIX}/plan-none.json"
  run --separate-stderr env GITHUB_TOKEN= bash -c 'cd "$1" && bash "$2" plan' _ "${WORK}" "${SCRIPT}"
  [ "${status}" -eq 0 ]
}

# ---- 3. what act gets ---------------------------------------------------------------------------------------------------

@test "the secret file is exactly GITHUB_TOKEN=, gh is the stand-in and act sees nothing else of the environment" {
  make_act "${FIX}/plan-none.json"
  run --separate-stderr env FOO_SECRET=hunter2 DOCKER_HOST=unix:///run/x.sock bash -c 'cd "$1" && bash "$2" plan' _ "${WORK}" "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ "$(cat "${REC}/secrets")" = "GITHUB_TOKEN=" ]
  [ "$(wc -c <"${REC}/secrets")" -eq 14 ]
  [ "$(cat "${REC}/gh.rc")" = 1 ]
  [[ "$(cat "${REC}/gh")" == */bin/gh ]]
  [[ "$(cat "${REC}/gh")" != "${BATS_TEST_TMPDIR}/bin/gh" ]]
  [ -z "$(grep hunter2 "${REC}/env" || true)" ]
  grep -qx 'DOCKER_HOST=unix:///run/x.sock' "${REC}/env"
  grep -q '^HOME=.*/home$' "${REC}/env"
  grep -q '^PATH=.*/bin:/usr/bin:/bin$' "${REC}/env"
  local names
  names="$(cut -d= -f1 "${REC}/env" | grep -vxE 'HOME|PATH|DOCKER_HOST|PWD|OLDPWD|SHLVL|_' || true)"
  [ -z "${names}" ] || {
    echo "unexpected: ${names}"
    false
  }
  [ ! -s "${REC}/envfile" ]
  [ ! -s "${REC}/input" ]
  [ ! -s "${REC}/vars" ]
}

@test "--var-file is copied for act" {
  make_act "${FIX}/plan-none.json"
  printf 'CODE_SECURITY=off\n' >"${BATS_TEST_TMPDIR}/my.vars"
  plan --var-file "${BATS_TEST_TMPDIR}/my.vars"
  [ "${status}" -eq 0 ]
  [ "$(cat "${REC}/vars")" = "CODE_SECURITY=off" ]
}

# ---- 4. files that would change act's behaviour -------------------------------------------------------------------------

@test "an .actrc, .env, .secrets in the repository, the working directory and HOME are not read" {
  make_act "${FIX}/plan-none.json"
  local d f
  for d in "${WORK}" "${HOME}"; do
    for f in .actrc .env .secrets .vars .input; do printf -- '--bind\n' >"${d}/${f}"; done
  done
  git -C "${WORK}" add .actrc .env .secrets .vars .input
  git -C "${WORK}" commit -q -m "act files"
  HEAD_SHA="$(git -C "${WORK}" rev-parse HEAD)"
  make_act "${FIX}/plan-none.json"
  plan
  [ "${status}" -eq 0 ]
  # they reached the clone, and act still got only its own files
  for f in .actrc .env .secrets .vars .input; do grep -qxF -- "${f}" "${REC}/clone-files"; done
  [ -z "$(grep -l -e '--bind' "${REC}/envfile" "${REC}/input" "${REC}/vars" "${REC}/secrets" || true)" ]
  [ ! -s "${REC}/cwd-files" ]
  [ ! -s "${REC}/home-files" ]
  [ "$(cat "${REC}/pwd")" != "${WORK}" ]
}

# ---- 5. what is planned: HEAD, not the working tree ---------------------------------------------------------------------

@test "uncommitted changes are announced and ci.yml comes from HEAD" {
  make_act "${FIX}/plan-none.json"
  printf '  zzz-working-tree:\n    runs-on: ubuntu-24.04\n    steps:\n      - run: "true"\n' >>"${WORK}/.github/workflows/ci.yml"
  plan
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"uncommitted changes"* ]]
  [ -z "$(grep zzz-working-tree "${REC}/ci.yml" || true)" ]
}

@test "a clean tree gives no warning; a workflow changed by HEAD itself is used as HEAD has it" {
  cp "${FIX}/plan-none.json" "${BATS_TEST_TMPDIR}/with-new-job.json"
  printf '{"job":"CI/zzz-in-head","jobID":"zzz-in-head","matrix":{},"jobResult":"success"}\n' >>"${BATS_TEST_TMPDIR}/with-new-job.json"
  make_act "${BATS_TEST_TMPDIR}/with-new-job.json"
  printf '\n  zzz-in-head:\n    runs-on: ubuntu-24.04\n    steps:\n      - run: "true"\n' >>"${WORK}/.github/workflows/ci.yml"
  git -C "${WORK}" commit -q -am "head changes ci.yml"
  plan
  [ "${status}" -eq 0 ]
  [[ "${stderr}" != *"uncommitted"* ]]
  grep -q zzz-in-head "${REC}/ci.yml"
  [[ "${stderr}" == *"HEAD $(git -C "${WORK}" rev-parse HEAD | cut -c1-12)"* ]]
}

# ---- 6. the clone -------------------------------------------------------------------------------------------------------

@test "the clone: origin is itself, git fetch --depth=1 origin BASE HEAD works with the source moved away, HEAD is the merge commit" {
  make_act "${FIX}/plan-none.json" 0 "${WORK}"
  git -C "${WORK}" remote add origin "https://someone:secretpw@github.com/example-org/example.git"
  plan
  [ "${status}" -eq 0 ]
  [ "$(cat "${REC}/fetch.rc")" = 0 ]
  # GitHub's merge commit of base and head: parents BASE then HEAD, a made-up author
  [ "$(cat "${REC}/clone-head")" != "${HEAD_SHA}" ]
  [ "$(cat "${REC}/clone-parents")" = "${BASE} ${HEAD_SHA}" ]
  [ "$(cat "${REC}/clone-author")" = "ci-replay ci-replay@example.org" ]
  grep -qx "main ${BASE}" "${REC}/clone-branches"
  grep -q 'origin.*ci-replay\.' "${REC}/remotes"
  grep -q 'replay-github.*https://github.com/example-org/example.git' "${REC}/remotes"
  [ ! -s "${REC}/leaks" ]
  [[ "${stderr}${output}" != *secretpw* ]]
  grep -q '"full_name": "example-org/example"' "${REC}/event.json"
  [ ! -d "${WORK}" ]
}

@test "a repository without origin gets the example address, and says so" {
  make_act "${FIX}/plan-none.json"
  plan
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"example-org/example"* ]]
  grep -q 'replay-github.*example-org/example.git' "${REC}/remotes"
}

@test "the event is a pull request from HEAD to BASE" {
  make_act "${FIX}/plan-none.json"
  plan
  [ "${status}" -eq 0 ]
  run jq -r '[.number, .action, .pull_request.number, .pull_request.merged, .pull_request.draft, .pull_request.base.ref, .pull_request.base.sha, .pull_request.head.sha, .repository.default_branch] | join(" ")' "${REC}/event.json"
  [ "${output}" = "1 synchronize 1 false false main ${BASE} ${HEAD_SHA} main" ]
}

# ---- 7. the generated workflow ------------------------------------------------------------------------------------------

@test "the generated ci.yml has ci.yml's jobs, no steps but true, the eight answers and the same conditions" {
  make_act "${FIX}/plan-none.json"
  plan
  [ "${status}" -eq 0 ]
  local real="${WORK}/.github/workflows/ci.yml"
  [ "$(yq '.jobs | keys | .[]' "${REC}/ci.yml")" = "$(yq '.jobs | keys | .[]' "${real}")" ]
  # no step but `run: "true"`
  [ "$(yq '[.jobs.[].steps.[] | .run] | unique | .[]' "${REC}/ci.yml")" = "true" ]
  [ "$(yq '[.jobs.[].steps.[] | keys | length] | unique | .[]' "${REC}/ci.yml")" = "1" ]
  # the eight answers: src/app.py is backend, and the filters answer for the rest
  [ "$(yq -o=json -I=0 '.jobs.changes.outputs' "${REC}/ci.yml")" = '{"backend":"true","frontend":"false","frontend_astro":"false","pins":"false","images":"true","kind":"true","docs":"false","renovate":"false","loop":"false"}' ]
  [ "$(yq '.jobs.changes | has("if")' "${REC}/ci.yml")" = false ]
  local j
  for j in $(yq '.jobs | keys | .[]' "${real}"); do
    [ "${j}" = changes ] && continue
    [ "$(yq ".jobs.\"${j}\".if" "${REC}/ci.yml")" = "$(yq ".jobs.\"${j}\".if" "${real}")" ] || {
      echo "the condition of ${j} changed"
      false
    }
  done
  # booleans stay booleans and the nested workflows are local
  grep -q 'uses: replay/local/.github/workflows/reusable-backend.yml@v0' "${REC}/ci.yml"
  [ "$(yq '.name' "${REC}/wf/lib/.github/workflows/reusable-backend.yml")" = CI ]
  [ ! -e "${REC}/wf/lib/.github/workflows/ci.yml" ]
}

@test "jobs that cannot be replayed keep their condition and lose strategy, with and uses" {
  make_act "${FIX}/plan-none.json"
  plan
  [ "${status}" -eq 0 ]
  local j
  for j in images kind local-loop ci-ok renovate; do
    [ "$(yq ".jobs.\"${j}\" | has(\"uses\") or has(\"strategy\") or has(\"with\")" "${REC}/ci.yml")" = false ]
    [ "$(yq ".jobs.\"${j}\".steps[0].run" "${REC}/ci.yml")" = true ]
  done
  for j in changes renovate images kind local-loop ci-ok; do
    [ "$(yq ".jobs.\"${j}\".\"runs-on\"" "${REC}/ci.yml")" = ubuntu-24.04 ] || {
      echo "${j} has no runs-on"
      false
    }
  done
}

# ---- 8. the tables ------------------------------------------------------------------------------------------------------

# golden FILE: the recorded table. Once frontend-astro/ is removed (wiki/frontend-choice.md), without that
# frontend's jobs and filter, and with the summary counted again.
golden() {
  if [[ -d "${REPO_ROOT}/frontend-astro" ]]; then
    cat "$1"
    return
  fi
  grep -vE '^(frontend-astro|live/live-astro)|^[0-9]+ jobs:' "$1" | sed 's/, frontend_astro$//' |
    awk '{ print } NR > 1 && NF { n++; if (match($0, /  (yes|partly|no|skipped) /)) c[substr($0, RSTART + 2, RLENGTH - 3)]++ }
      END { printf "%d jobs: %d yes, %d partly, %d no, %d skipped\n", n, c["yes"], c["partly"], c["no"], c["skipped"] }'
}

@test "the three fixtures give the three tables" {
  local f
  declare -A paths=(
    [all]="src/app.py frontend-nextjs/a.ts tools/pins.tsv Dockerfile.x docs-site/a.mdx renovate.json5 charts/x/a.yaml"
    [backend]="src/app.py"
    [none]="notes.txt"
  )
  for f in all backend none; do
    WORK="${BATS_TEST_TMPDIR}/work-${f}"
    # shellcheck disable=SC2086 # the paths hold no blanks
    make_source ${paths[${f}]}
    make_act "${FIX}/plan-${f}.json"
    plan
    [ "${status}" -eq 0 ]
    diff <(printf '%s\n' "${output}") <(golden "${FIX}/table-${f}.txt") || {
      echo "table for ${f} differs"
      false
    }
  done
}

@test "the table names the kinds: yes with its filters, partly with what it reads, no with the reason, skipped with the condition" {
  make_act "${FIX}/plan-backend.json"
  plan
  grep -qE '^backend/lint +yes +backend$' <<<"${output}"
  grep -qE '^frontend/openapi-drift +yes +backend$' <<<"${output}"
  grep -qE '^hadolint +yes +always$' <<<"${output}"
  grep -qE '^workflows +partly +reads github.token$' <<<"${output}"
  grep -qE '^security/dependency-review +partly +uses actions/dependency-review-action$' <<<"${output}"
  grep -qE '^ci-ok +no +only sums up' <<<"${output}"
  grep -qE "^pins +skipped +needs.changes.outputs.pins == 'true'$" <<<"${output}"
  grep -qE '^backend/unit \(3.12\) +yes' <<<"${output}"
  [[ "${stderr}" == *"cannot show"* ]]
}

@test "a job without a result is an error that names it" {
  grep -v '"jobID":"hadolint"' "${FIX}/plan-all.json" >"${BATS_TEST_TMPDIR}/missing.json"
  make_act "${BATS_TEST_TMPDIR}/missing.json"
  plan
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *hadolint* ]]
}

@test "a nested job without a result is an error too" {
  grep -v '"job":"backend/CI/e2e' "${FIX}/plan-all.json" >"${BATS_TEST_TMPDIR}/missing.json"
  make_act "${BATS_TEST_TMPDIR}/missing.json"
  plan
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *backend/e2e* ]]
}

@test "when act fails its error messages are shown and the exit is 1" {
  printf '%s\n' '{"level":"error","msg":"the runner image is gone"}' 'plain line' >"${BATS_TEST_TMPDIR}/err.json"
  make_act "${BATS_TEST_TMPDIR}/err.json" 3
  plan
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"the runner image is gone"* ]]
}

# ---- 9. refused calls and cleanup ---------------------------------------------------------------------------------------

@test "--help exits 0 and names usage and exit codes" {
  run --separate-stderr bash "${SCRIPT}" --help
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"ci-replay.sh plan"* ]]
  [[ "${output}" == *"Exit codes"* ]]
}

@test "wrong use exits 2: no command, an unknown command, an unknown option, a lone --base, a missing var file" {
  make_act "${FIX}/plan-none.json"
  cd "${WORK}"
  run --separate-stderr bash "${SCRIPT}"
  [ "${status}" -eq 2 ]
  run --separate-stderr bash "${SCRIPT}" frobnicate
  [ "${status}" -eq 2 ]
  plan --frobnicate
  [ "${status}" -eq 2 ]
  plan --base
  [ "${status}" -eq 2 ]
  plan --var-file "${BATS_TEST_TMPDIR}/nope"
  [ "${status}" -eq 2 ]
  [ ! -e "${REC}/args" ]
}

@test "REF that is no commit, no difference with HEAD, and no repository exit 2 before act starts" {
  make_act "${FIX}/plan-none.json"
  plan --base no-such-ref
  [ "${status}" -eq 2 ]
  plan --base HEAD
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"no difference"* ]]
  run --separate-stderr bash -c 'cd "$1" && bash "$2" plan' _ "${BATS_TEST_TMPDIR}/home" "${SCRIPT}"
  [ "${status}" -eq 2 ]
  [ ! -e "${REC}/args" ]
}

@test "the default REF is origin's default branch; --base names another" {
  make_act "${FIX}/plan-none.json"
  plan
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"base refs/remotes/origin/main ${BASE:0:12}"* ]]
  git -C "${WORK}" branch other "${BASE}"
  plan --base other
  [ "${status}" -eq 0 ]
  [ "$(jq -r .pull_request.base.ref "${REC}/event.json")" = other ]
}

@test "a missing tool exits 127 and names it" {
  mkdir "${BATS_TEST_TMPDIR}/only"
  local t
  for t in git jq yq bash env sed awk mktemp cat rm mkdir cp chmod printf dirname basename sort wc cut grep head tail date; do
    ln -s "$(command -v "${t}")" "${BATS_TEST_TMPDIR}/only/${t}" 2>/dev/null || true
  done
  run -127 --separate-stderr env PATH="${BATS_TEST_TMPDIR}/only" bash -c 'cd "$1" && bash "$2" plan' _ "${WORK}" "${SCRIPT}"
  [ "${status}" -eq 127 ]
  [[ "${stderr}" == *act* ]]
}

@test "the scratch folder is gone after success, after a failure and after Ctrl-C" {
  make_act "${FIX}/plan-none.json"
  plan
  [ "${status}" -eq 0 ]
  [ -z "$(ls -A "${TMPDIR}")" ]
  make_act "${BATS_TEST_TMPDIR}/err.json" 3
  printf '%s\n' '{"level":"error","msg":"boom"}' >"${BATS_TEST_TMPDIR}/err.json"
  plan
  [ "${status}" -eq 1 ]
  [ -z "$(ls -A "${TMPDIR}")" ]
  make_act "${FIX}/plan-none.json" 0 "" "${BATS_TEST_TMPDIR}/pid"
  run --separate-stderr bash -c 'cd "$1" && echo $$ >"$3" && exec bash "$2" plan' _ "${WORK}" "${SCRIPT}" "${BATS_TEST_TMPDIR}/pid"
  [ "${status}" -eq 130 ]
  [ -z "$(ls -A "${TMPDIR}")" ]
}

# ---- 10. the "no" table -------------------------------------------------------------------------------------------------

@test "every name in the no table is a job of ci.yml" {
  local names n
  names="$(sed -n '/^NO_TABLE=(/,/^)/p' "${SCRIPT}" | grep -oE '^ +"[a-z/-]+\|' | tr -d ' "|')"
  [ -n "${names}" ]
  for n in ${names}; do
    local file="${REPO_ROOT}/.github/workflows/ci.yml" job="${n}"
    if [[ "${n}" == */* ]]; then
      job="${n#*/}"
      file="${REPO_ROOT}/$(yq ".jobs.\"${n%%/*}\".uses" "${file}")"
    fi
    [ "$(yq ".jobs | has(\"${job}\")" "${file}")" = true ] || {
      echo "${n} is no job of ci.yml or of the workflow it calls"
      false
    }
  done
}

# ---- 11. no job disappears from the plan --------------------------------------------------------------------------------

@test "a ci.yml without a changes job gets none, changes.sh is not run, and stderr says so" {
  yq -i 'del(.jobs.changes) | del(.jobs.[].needs)' "${WORK}/.github/workflows/ci.yml"
  rm "${WORK}/scripts/ci/changes.sh"
  git -C "${WORK}" commit -q -am "no changes job"
  make_act "${FIX}/plan-none.json"
  plan
  [ "${status}" -eq 0 ]
  [ "$(yq '.jobs | has("changes")' "${REC}/ci.yml")" = false ]
  [[ "${stderr}" == *"no job 'changes'"* ]]
}

@test "a gap in the numbering of the matrix legs is a missing leg, by name" {
  grep -v '"job":"backend/CI/unit-2' "${FIX}/plan-all.json" >"${BATS_TEST_TMPDIR}/missing.json"
  make_act "${BATS_TEST_TMPDIR}/missing.json"
  plan
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"backend/unit, leg 2"* ]]
}

# new_label_plan: hadolint and the nested backend/lint run on ubuntu-26.04, which the tool does not map, so act's dry run gives
# no result for them.
new_label_plan() {
  local label="${1:-ubuntu-26.04}"
  sed -i "/^  hadolint:/,/^  [a-z-]*:/s/runs-on: ubuntu-24.04/runs-on: ${label}/" "${WORK}/.github/workflows/ci.yml"
  sed -i "/^  lint:/,/^  [a-z-]*:/s/runs-on: ubuntu-24.04/runs-on: ${label}/" "${WORK}/.github/workflows/reusable-backend.yml"
  git -C "${WORK}" commit -q -am "a runner label that is new"
  HEAD_SHA="$(git -C "${WORK}" rev-parse HEAD)"
  grep -v '"jobID":"hadolint"\|"job":"backend/CI/lint' "${FIX}/plan-all.json" >"${BATS_TEST_TMPDIR}/nolabel.json"
}

@test "plan: a runs-on label that the tool does not map is named with the jobs that use it" {
  new_label_plan
  make_act "${BATS_TEST_TMPDIR}/nolabel.json"
  plan
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"ubuntu-26.04"* ]]
  [[ "${stderr}" == *"hadolint"* ]]
  [[ "${stderr}" == *"backend/lint"* ]]
  [[ "${stderr}" == *"ubuntu-24.04"* ]]
}

@test "run: a runs-on label that the tool does not map is named with the jobs that use it, and no act run starts" {
  new_label_plan
  make_docker
  make_run_act "${BATS_TEST_TMPDIR}/nolabel.json"
  runj hadolint
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"ubuntu-26.04"* ]]
  [[ "${stderr}" == *"hadolint"* ]]
  [ ! -e "${REC}/run.1" ]
}

@test "plan: ubuntu-latest, which act would map to its own old image, is named like any label that is not mapped" {
  new_label_plan ubuntu-latest
  make_act "${BATS_TEST_TMPDIR}/nolabel.json"
  plan
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"runs-on ubuntu-latest is not mapped"* ]]
  [[ "${stderr}" == *"hadolint"* ]]
}

@test "run: act's own answer for ubuntu-latest (skipped, unsupported platform) names the label and is never passed" {
  new_label_plan ubuntu-latest
  make_docker
  make_run_act "${FIX}/plan-all.json"
  as_job platform hadolint
  sed -i 's/macos-15/ubuntu-latest/' "${REC}/fixture.hadolint"
  runj hadolint
  [ "${status}" -eq 1 ]
  grep -qE '^hadolint +no-result .*ubuntu-latest' <<<"${output}"
  [[ "${output}" != *passed* ]]
}

@test "a caller with a result of its own that is not skipped, and no results for its jobs, is an error naming them" {
  grep -v '"job":"backend/CI/' "${FIX}/plan-all.json" >"${BATS_TEST_TMPDIR}/missing.json"
  printf '{"job":"CI/backend","jobID":"backend","matrix":{},"jobResult":"success"}\n' >>"${BATS_TEST_TMPDIR}/missing.json"
  make_act "${BATS_TEST_TMPDIR}/missing.json"
  plan
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *backend/lint* ]]
  [[ "${stderr}" == *backend/e2e* ]]
}

@test "the WHY of partly says reads for secrets and the token, uses for an action, and both with a semicolon" {
  printf '\n  zzz-both:\n    runs-on: ubuntu-24.04\n    steps:\n      - uses: github/codeql-action/upload-sarif@v3\n        with:\n          token: ${{ github.token }}\n' >>"${WORK}/.github/workflows/ci.yml"
  git -C "${WORK}" commit -q -am "a job that reads and uses"
  cp "${FIX}/plan-none.json" "${BATS_TEST_TMPDIR}/both.json"
  printf '{"job":"CI/zzz-both","jobID":"zzz-both","matrix":{},"jobResult":"success"}\n' >>"${BATS_TEST_TMPDIR}/both.json"
  make_act "${BATS_TEST_TMPDIR}/both.json"
  plan
  [ "${status}" -eq 0 ]
  grep -qE '^zzz-both +partly +reads github.token; uses github/codeql-action/upload-sarif$' <<<"${output}"
}

@test "when jq cannot build the table the script says so" {
  printf '#!/bin/bash\nfor a in "$@"; do [[ "$a" == --slurpfile ]] && exit 5; done\nexec %s "$@"\n' "$(command -v jq)" >"${BATS_TEST_TMPDIR}/bin/jq"
  chmod +x "${BATS_TEST_TMPDIR}/bin/jq"
  make_act "${FIX}/plan-none.json"
  plan
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"table"* ]]
}

@test "the address of origin gives the address for act, the repository name, and leaves no user name or password behind" {
  local url want name
  local -a cases=(
    "https://uzr9x:pw9x@github.com/org/repo.git|https://github.com/org/repo.git"
    "git@github.com:org/repo.git|github.com:org/repo.git"
    "ssh://git@github.com/org/repo|ssh://github.com/org/repo"
    "https://github.com/org/repo|https://github.com/org/repo"
  )
  LEAK_RE='uzr9x|pw9x'
  make_act "${FIX}/plan-none.json"
  for c in "${cases[@]}"; do
    url="${c%%|*}"
    want="${c#*|}"
    git -C "${WORK}" remote add origin "${url}" 2>/dev/null || git -C "${WORK}" remote set-url origin "${url}"
    plan
    [ "${status}" -eq 0 ] || {
      echo "${url}: exit ${status}: ${stderr}"
      false
    }
    grep -qxF "$(printf 'replay-github\t%s (fetch)' "${want}")" "${REC}/remotes" || {
      echo "${url}: wrong address"
      cat "${REC}/remotes"
      false
    }
    name="$(jq -r .repository.full_name "${REC}/event.json")"
    [ "${name}" = org/repo ] || {
      echo "${url}: full_name ${name}"
      false
    }
    [ ! -s "${REC}/leaks" ] || {
      echo "${url}: a user name or password is left in $(cat "${REC}/leaks")"
      false
    }
    [[ "${stderr}${output}" != *uzr9x* && "${stderr}${output}" != *pw9x* ]]
  done
}

@test "is_no is gone: nothing called it" {
  run ! grep -q '^is_no()' "${SCRIPT}"
}

# ---- 11. plan: the merge commit, the sort of the legs, the note ----------------------------------------------------------

@test "plan sorts the matrix legs of a top-level job as it sorts those of a nested job" {
  printf '\n  zzz-mat:\n    runs-on: ubuntu-24.04\n    strategy:\n      matrix:\n        n: [1, 2]\n    steps:\n      - run: "true"\n' >>"${WORK}/.github/workflows/ci.yml"
  git -C "${WORK}" commit -q -am "a matrix job"
  cp "${FIX}/plan-none.json" "${BATS_TEST_TMPDIR}/mat.json"
  printf '{"job":"CI/zzz-mat-2","jobID":"zzz-mat","matrix":{"n":2},"jobResult":"success"}\n{"job":"CI/zzz-mat-1","jobID":"zzz-mat","matrix":{"n":1},"jobResult":"success"}\n' >>"${BATS_TEST_TMPDIR}/mat.json"
  make_act "${BATS_TEST_TMPDIR}/mat.json"
  plan
  [ "${status}" -eq 0 ]
  [ "$(grep -n '^zzz-mat' <<<"${output}" | cut -d: -f2 | cut -d' ' -f1-2 | paste -sd,)" = "zzz-mat (1),zzz-mat (2)" ]
}

@test "plan's clone is the merge commit, and the note no longer lists github.sha as lost" {
  make_act "${FIX}/plan-none.json"
  plan
  [ "${status}" -eq 0 ]
  [[ "${stderr}" != *github.sha* ]]
  [[ "${stderr}" == *"cannot show"* ]]
  [ "$(cat "${REC}/clone-parents")" = "${BASE} ${HEAD_SHA}" ]
}

@test "a conflict between base and HEAD stops with exit 2 and the names of the files, before act starts" {
  make_act "${FIX}/plan-none.json"
  git -C "${WORK}" checkout -q -b other "${BASE}"
  printf 'two\n' >"${WORK}/README.txt"
  git -C "${WORK}" commit -q -am "other"
  git -C "${WORK}" checkout -q main
  printf 'three\n' >"${WORK}/README.txt"
  git -C "${WORK}" commit -q -am "head"
  plan --base other
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"conflict in README.txt"* ]]
  [ ! -e "${REC}/args" ]
  [ -z "$(ls -A "${TMPDIR}")" ]
}

# ---- 12. run: the stand-ins ---------------------------------------------------------------------------------------------

@test "run of a top job: the job keeps its steps, act gets the fixed flags, the image by name, and the table says passed" {
  make_docker
  make_run_act "${FIX}/plan-backend.json"
  runj hadolint
  [ "${status}" -eq 0 ]
  grep -qE '^hadolint +passed' <<<"${output}"
  [ "$(yq '.jobs | keys | .[]' "${REC}/run.1/wf/ci.yml")" = "hadolint" ]
  [ "$(yq '.jobs.hadolint.steps | length' "${REC}/run.1/wf/ci.yml")" = "$(yq '.jobs.hadolint.steps | length' "${WORK}/.github/workflows/ci.yml")" ]
  [ "$(yq '.on[0]' "${REC}/run.1/wf/ci.yml")" = pull_request ]
  [ "$(grep -xF -A1 -- -j "${REC}/run.1/args" | tail -n 1)" = hadolint ]
  [ "$(grep -xF -B1 -- "ubuntu-24.04=${IMAGE}" "${REC}/run.1/args" | head -n 1)" = "-P" ]
  grep -qxF -- --pull=false "${REC}/run.1/args"
  if grep -qxF -- -n "${REC}/run.1/args"; then false; fi
  [ "$(grep -xF -A1 -- --network "${REC}/run.1/args" | tail -n 1)" = bridge ]
  [ "$(grep -xF -A1 -- --container-daemon-socket "${REC}/run.1/args" | tail -n 1)" = "-" ]
  [ -s "${BATS_TEST_TMPDIR}/out/results.json" ]
  [ "$(jq -r '.[0].result' "${BATS_TEST_TMPDIR}/out/results.json")" = passed ]
  [ -s "${BATS_TEST_TMPDIR}/out/logs/hadolint.log" ] || [ -e "${BATS_TEST_TMPDIR}/out/logs/hadolint.log" ]
  [[ "${stderr}" == *"${BATS_TEST_TMPDIR}/out"* ]]
}

@test "run of a top job that needs others: they are one-step stand-ins without needs, and changes carries the answers" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  runj live
  local ci="${REC}/run.1/wf/ci.yml"
  local astro=""
  [[ ! -d "${REPO_ROOT}/frontend-astro" ]] || astro=frontend-astro
  [ "$(yq '.jobs | keys | .[]' "${ci}" | sort | paste -sd,)" = "backend,changes,frontend,${astro:+${astro},}live" ]
  [ "$(yq '.jobs.live | has("needs")' "${ci}")" = true ]
  local j
  for j in backend frontend ${astro} changes; do
    [ "$(yq -o=json -I=0 ".jobs.${j} | del(.outputs)" "${ci}")" = '{"runs-on":"ubuntu-24.04","steps":[{"run":"true"}]}' ]
  done
  [ "$(yq -o=json -I=0 '.jobs.changes.outputs' "${ci}")" = '{"backend":"true","frontend":"false","frontend_astro":"false","pins":"false","images":"true","kind":"true","docs":"false","renovate":"false","loop":"false"}' ]
}

@test "run of a nested job: only that job stays in the reusable workflow, what it needs is a stand-in, and the caller keeps its condition" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  runj frontend/unit
  [ "${status}" -eq 1 ] || [ "${status}" -eq 0 ]
  local lib="${REC}/run.1/wf/lib/.github/workflows/reusable-frontend.yml" ci="${REC}/run.1/wf/ci.yml"
  [ "$(yq '.jobs | keys | .[]' "${lib}" | sort | paste -sd,)" = "build,unit" ]
  [ "$(yq -o=json -I=0 '.jobs.build' "${lib}")" = '{"runs-on":"ubuntu-24.04","steps":[{"run":"true"}]}' ]
  [ "$(yq '.jobs.unit.needs' "${lib}")" = build ]
  [ "$(yq '.jobs.unit.steps | length' "${lib}")" -gt 1 ]
  [ "$(yq '.jobs.frontend.uses' "${ci}")" = "replay/local/.github/workflows/reusable-frontend.yml@v0" ]
  [ "$(yq '.jobs.frontend.if' "${ci}")" = "$(yq '.jobs.frontend.if' "${WORK}/.github/workflows/ci.yml")" ]
  [ "$(yq '.jobs | keys | .[]' "${ci}" | sort | paste -sd,)" = "changes,frontend" ]
  [ "$(grep -xF -A1 -- -j "${REC}/run.1/args" | tail -n 1)" = frontend ]
  grep -qE '^frontend/unit +passed' <<<"${output}"
}

@test "run of a group leaves out its nested jobs in the no table, and runs none of them by name" {
  [[ -d "${REPO_ROOT}/frontend-astro" ]] || skip "frontend-astro/ is removed (wiki/frontend-choice.md)"
  make_docker
  make_run_act "${FIX}/plan-all.json"
  runj live
  local lib="${REC}/run.1/wf/lib/.github/workflows/reusable-live.yml"
  [ "$(yq '.jobs | keys | .[]' "${lib}" | paste -sd,)" = live ]
  grep -qE '^live/live-astro +not-replayable' <<<"${output}"
  rm -rf "${REC}"/run.*
  runj live/live-astro
  [ ! -e "${REC}/run.1" ]
}

@test "run of a whole group keeps every nested job with its own needs" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  runj frontend
  local lib="${REC}/run.1/wf/lib/.github/workflows/reusable-frontend.yml"
  [ "$(yq '.jobs | keys | .[]' "${lib}" | sort | paste -sd,)" = "$(yq '.jobs | keys | .[]' "${WORK}/.github/workflows/reusable-frontend.yml" | sort | paste -sd,)" ]
  [ "$(yq -o=json -I=0 '.jobs.unit.needs' "${lib}")" = '"build"' ]
  [ "$(yq '.jobs.build.needs | length' "${lib}")" = 3 ]
  [ "$(yq '.jobs.build.steps | length' "${lib}")" -gt 1 ]
  [ "$(yq '.jobs | keys | .[]' "${REC}/run.1/wf/ci.yml" | sort | paste -sd,)" = "changes,frontend" ]
  grep -qE '^frontend/unit +passed' <<<"${output}"
  grep -qE '^frontend/lighthouse +passed' <<<"${output}"
}

@test "a job that reads the outputs of another job than changes is refused with exit 2, and no job runs" {
  make_docker
  printf '\n  zzz-reads:\n    needs: [changes, image-plan]\n    runs-on: ubuntu-24.04\n    steps:\n      - run: echo ${{ needs.image-plan.outputs.platform_matrix }}\n' >>"${WORK}/.github/workflows/ci.yml"
  git -C "${WORK}" commit -q -am "reads outputs"
  cp "${FIX}/plan-all.json" "${BATS_TEST_TMPDIR}/reads.json"
  printf '{"job":"CI/zzz-reads","jobID":"zzz-reads","matrix":{},"jobResult":"success"}\n' >>"${BATS_TEST_TMPDIR}/reads.json"
  make_run_act "${BATS_TEST_TMPDIR}/reads.json"
  runj zzz-reads
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"needs.image-plan.outputs"* ]]
  [ ! -e "${REC}/run.1" ]
  [ -z "$(find "${TMPDIR}" -mindepth 1)" ]
}

# reads_refused EXPR: a job zzz-reads that needs changes and image-plan and reads EXPR is refused with exit 2
reads_refused() {
  make_docker
  printf '\n  zzz-reads:\n    needs: [changes, image-plan]\n    runs-on: ubuntu-24.04\n    steps:\n      - run: echo %s\n' "$1" >>"${WORK}/.github/workflows/ci.yml"
  git -C "${WORK}" commit -q -am "reads outputs"
  cp "${FIX}/plan-all.json" "${BATS_TEST_TMPDIR}/reads.json"
  printf '{"job":"CI/zzz-reads","jobID":"zzz-reads","matrix":{},"jobResult":"success"}\n' >>"${BATS_TEST_TMPDIR}/reads.json"
  make_run_act "${BATS_TEST_TMPDIR}/reads.json"
  runj zzz-reads
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"needs.image-plan.outputs"* ]]
  [ ! -e "${REC}/run.1" ]
}

@test "a job that reads toJSON(needs) is refused" {
  reads_refused '${{ toJSON(needs) }}'
}

@test "a job that reads needs['x'].outputs is refused" {
  reads_refused "\${{ needs['image-plan'].outputs.platform_matrix }}"
}

@test "a job that reads needs.*.outputs is refused" {
  reads_refused '${{ needs.*.outputs }}'
}

@test "a failing yq or jq in the refusal check stops the run with exit 1 and starts no act" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  {
    printf '#!/bin/bash\n'
    printf 'if [[ "$*" == "-o=json .jobs[strenv(JOB)] "* && ! -e %q ]]; then : >%q; exit 1; fi\n' "${REC}/yq.failed" "${REC}/yq.failed"
    printf 'exec %q "$@"\n' "${TOOLS}/yq"
  } >"${BATS_TEST_TMPDIR}/bin/yq"
  chmod +x "${BATS_TEST_TMPDIR}/bin/yq"
  runj hadolint
  [ -e "${REC}/yq.failed" ]
  [ "${status}" -eq 1 ]
  [ ! -e "${REC}/run.1" ]
  [ -z "$(find "${TMPDIR}" -mindepth 1)" ]
}

@test "a job that downloads an artifact is refused with exit 2" {
  make_docker
  printf '\n  zzz-dl:\n    needs: [changes]\n    runs-on: ubuntu-24.04\n    steps:\n      - uses: actions/download-artifact@v4\n' >>"${WORK}/.github/workflows/ci.yml"
  git -C "${WORK}" commit -q -am "downloads"
  cp "${FIX}/plan-all.json" "${BATS_TEST_TMPDIR}/dl.json"
  printf '{"job":"CI/zzz-dl","jobID":"zzz-dl","matrix":{},"jobResult":"success"}\n' >>"${BATS_TEST_TMPDIR}/dl.json"
  make_run_act "${BATS_TEST_TMPDIR}/dl.json"
  runj zzz-dl
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"artifact"* ]]
  [ ! -e "${REC}/run.1" ]
}

@test "a job with services gets --network host, the others bridge" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  runj backend/integration
  [ "$(grep -xF -A1 -- --network "${REC}/run.1/args" | tail -n 1)" = host ]
  runj backend/lint
  [ "$(grep -xF -A1 -- --network "${REC}/run.2/args" | tail -n 1)" = bridge ]
}

# ---- 12b. run: the ports of service containers -------------------------------------------------------------------------

@test "a port of a service that is taken stops the job before act starts: port-taken, with the job, the service, the port and the hint" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  hold_port "${PGPORT}" tcp
  runj backend/integration
  [ "${status}" -eq 1 ]
  [ ! -e "${REC}/run.1" ]
  grep -qE '^backend/integration +port-taken ' <<<"${output}"
  [[ "${output}" == *"service postgres"* ]]
  [[ "${output}" == *"port ${PGPORT}"* ]]
  grep -qE -- "--port ${PGPORT}=[0-9]+" <<<"${output}"
  [ "$(jq -r '.[0].result' "${BATS_TEST_TMPDIR}/out/results.json")" = port-taken ]
}

@test "a port held on all addresses is taken too" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  hold_port "${PGPORT}" tcp 0.0.0.0
  runj backend/integration
  [ "${status}" -eq 1 ]
  [ ! -e "${REC}/run.1" ]
  grep -qE '^backend/integration +port-taken ' <<<"${output}"
}

@test "every service is checked, with the forms 'PORT', 'IP:PORT:PORT' and the /udp suffix" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  local second udp third
  second="$(free_port)"
  udp="$(free_port)"
  third="$(free_port)"
  commit_workflow ".jobs.integration.services.cache = {\"image\": \"redis\", \"ports\": [\"127.0.0.1:${second}:6379\"]}
    | .jobs.integration.services.dns = {\"image\": \"dns\", \"ports\": [\"${udp}:53/udp\"]}
    | .jobs.integration.services.bare = {\"image\": \"bare\", \"ports\": [${third}]}"
  hold_port "${second}" tcp
  runj backend/integration
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"service cache"* ]]
  [[ "${output}" == *"port ${second}"* ]]
  release_ports
  hold_port "${udp}" udp
  runj backend/integration
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"service dns"* ]]
  [[ "${output}" == *"port ${udp}"* ]]
  [ ! -e "${REC}/run.1" ]
  release_ports
  hold_port "${third}" tcp
  runj backend/integration
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"service bare"* ]]
  [ ! -e "${REC}/run.1" ]
}

@test "a port that only another unit uses does not stop a job" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  hold_port "${PGPORT}" tcp
  runj hadolint
  [ "${status}" -eq 0 ]
  [ -e "${REC}/run.1" ]
}

@test "run --all: the job with a taken port is port-taken and the other jobs go on" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  hold_port "${PGPORT}" tcp
  runj --all
  [ "${status}" -eq 1 ]
  grep -qE '^backend/integration +port-taken ' <<<"${output}"
  grep -qE '^hadolint +passed ' <<<"${output}"
  [ "$(grep -xF -A1 -- -j "${REC}/run.1/args" | tail -n 1)" != integration ]
}

@test "--port OLD=NEW changes the host side and the address in env of the generated workflow, never the clone, and a taken port is then free" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  printf 'cp "${clone}/.github/workflows/reusable-backend.yml" %q\n' "${REC}/clone-wf.yml" >"${REC}/hook"
  local new
  new="$(free_port)"
  hold_port "${PGPORT}" tcp
  runj backend/integration --port "${PGPORT}=${new}"
  [ "${status}" -eq 0 ]
  local lib="${REC}/run.1/wf/lib/.github/workflows/reusable-backend.yml"
  [ "$(yq '.jobs.integration.services.postgres.ports[0]' "${lib}")" = "${new}:${PGPORT}" ]
  [ "$(yq '.jobs.integration.env.TEST_DATABASE_URL' "${lib}" | grep -c "@127.0.0.1:${new}/")" = 1 ]
  [ "$(grep -c "127.0.0.1:${PGPORT}" "${lib}")" = 0 ]
  [ "$(yq '.jobs.integration.services.postgres.ports[0]' "${REC}/clone-wf.yml")" = "${PGPORT}:${PGPORT}" ]
  [[ "${stderr}" == *"port ${PGPORT} changed to ${new}"* ]]
  grep -qE '^backend/integration +passed' <<<"${output}"
}

@test "--port is checked after the change: a NEW that is taken is port-taken" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  local new
  new="$(free_port)"
  hold_port "${new}" tcp
  runj backend/integration --port "${PGPORT}=${new}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"port ${new}"* ]]
  [ ! -e "${REC}/run.1" ]
}

@test "--port: a run or with text that names the old port stops with exit 2 and the step's name" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  commit_workflow ".jobs.integration.steps += [{\"name\": \"Wait for the database\", \"run\": \"wait-for localhost:${PGPORT}\"}]"
  runj backend/integration --port "${PGPORT}=$(free_port)"
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"Wait for the database"* ]]
  [ ! -e "${REC}/run.1" ]
  commit_workflow ".jobs.integration.steps[-1] = {\"name\": \"Use with\", \"uses\": \"./x\", \"with\": {\"url\": \"db:${PGPORT}\"}}"
  runj backend/integration --port "${PGPORT}=$(free_port)"
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"Use with"* ]]
  [ ! -e "${REC}/run.1" ]
}

@test "--port: an OLD that no service uses is exit 2, and a wrong form is exit 2" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  runj backend/integration --port 4999=4998
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"4999"* ]]
  [ ! -e "${REC}/run.1" ]
  local bad
  for bad in 5432 a=b 5432= =5432 0=5 5432=70000; do
    runj hadolint --port "${bad}"
    [ "${status}" -eq 2 ] || {
      echo "${bad}: exit ${status}"
      false
    }
  done
  [ ! -e "${REC}/run.1" ]
}

@test "the upload of an artifact is redirected to a stand-in for every pinned version that the workflows name" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  runj backend/lint
  local want ref
  want="$(grep -rhoE 'actions/upload-artifact@[A-Za-z0-9._-]+' "${WORK}/.github" | sort -u)"
  [ -n "${want}" ]
  for ref in ${want}; do
    grep -qE "^${ref}=.*/upload$" "${REC}/run.1/args"
  done
}

@test "the upload stand-in prints each path with its count, and fails on no file only with if-no-files-found error" {
  local scratch="${BATS_TEST_TMPDIR}/sc"
  mkdir -p "${scratch}/clone/.github" "${scratch}/up"
  cp -R "${WORK}/.github/workflows" "${scratch}/clone/.github/"
  run bash -c 'source "$1"; SCRATCH="$2"; upload_stand_in "$3"; printf "%s\n" "${UPLOAD_REFS[@]}"' _ "${SCRIPT}" "${scratch}" "${scratch}/up"
  [ "${status}" -eq 0 ]
  [ "${output}" = "$(grep -rhoE 'actions/upload-artifact@[A-Za-z0-9._-]+' "${WORK}/.github" | sort -u)" ]
  [ "$(yq '.runs.using' "${scratch}/up/action.yml")" = composite ]
  local k
  for k in name path if-no-files-found retention-days overwrite include-hidden-files compression-level; do
    [ "$(yq ".inputs | has(\"${k}\")" "${scratch}/up/action.yml")" = true ]
  done
  yq '.runs.steps[0].run' "${scratch}/up/action.yml" >"${scratch}/step.sh"
  mkdir -p "${scratch}/ws/d"
  printf 'x\n' >"${scratch}/ws/d/a"
  run bash -c 'cd "$1" && PATTERNS="$(printf "d\nnone/*")" MISSING=error bash "$2"' _ "${scratch}/ws" "${scratch}/step.sh"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"not uploaded: d (1 file(s))"* ]]
  [[ "${output}" == *"not uploaded: none/* (0 file(s))"* ]]
  run bash -c 'cd "$1" && PATTERNS="none/*" MISSING=error bash "$2"' _ "${scratch}/ws" "${scratch}/step.sh"
  [ "${status}" -eq 1 ]
  run bash -c 'cd "$1" && PATTERNS="none/*" MISSING=warn bash "$2"' _ "${scratch}/ws" "${scratch}/step.sh"
  [ "${status}" -eq 0 ]
}

@test "a replay runs on the merge commit with its parents BASE and HEAD; the event's head stays HEAD" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  runj hadolint
  [ "$(cat "${REC}/run.1/clone-parents")" = "${BASE} ${HEAD_SHA}" ]
  [ "$(cat "${REC}/run.1/clone-author")" = "ci-replay ci-replay@example.org" ]
  [ "$(jq -r '.pull_request.head.sha' "${REC}/run.1/event.json")" = "${HEAD_SHA}" ]
}

@test "--event push runs on HEAD itself, with every answer true and a push event" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  runj frontend/unit --event push
  [ "$(cat "${REC}/run.1/clone-head")" = "${HEAD_SHA}" ]
  [ "$(sed -n 1p "${REC}/run.1/args")" = push ]
  [ "$(yq '.on[0]' "${REC}/run.1/wf/ci.yml")" = push ]
  [ "$(yq -o=json -I=0 '.jobs.changes.outputs' "${REC}/run.1/wf/ci.yml")" = '{"backend":"true","frontend":"true","frontend_astro":"true","pins":"true","images":"true","kind":"true","docs":"true","renovate":"true","loop":"true"}' ]
  [ "$(jq -r '.after' "${REC}/run.1/event.json")" = "${HEAD_SHA}" ]
  [ "$(jq -r '.ref' "${REC}/run.1/event.json")" = refs/heads/main ]
}

@test "--matrix goes to act as it is, and a value without a colon is exit 2" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  runj backend/unit --matrix python-version:3.13
  [ "$(grep -xF -A1 -- --matrix "${REC}/run.1/args" | tail -n 1)" = "python-version:3.13" ]
  runj backend/unit --matrix nocolon
  [ "${status}" -eq 2 ]
}

# ---- 13. run: the image, the lock, the timeout, Ctrl-C ---------------------------------------------------------------------

@test "the image is built once, by the name of its content, from an empty context" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  runj hadolint
  [ "${status}" -eq 0 ]
  grep -qx "image inspect ${IMAGE}" "${REC}/docker.calls"
  [ "$(grep -c '^build ' "${REC}/docker.calls")" = 1 ]
  grep -qE "^build -f ${REPO_ROOT}/scripts/ci/ci-replay.Dockerfile -t ${IMAGE} /" "${REC}/docker.calls"
  [ ! -s "${REC}/build-context" ]
  [ "$(grep -c '^build ' "${REC}/docker.calls")" = 1 ]
  runj hadolint
  [ "$(grep -c '^build ' "${REC}/docker.calls")" = 1 ]
  [ "$(grep -c '^image inspect' "${REC}/docker.calls")" = 2 ]
}

@test "the runner image's Dockerfile starts from the pinned act image, has the user runner with uid 1001, and jq 1.7" {
  local f="${REPO_ROOT}/scripts/ci/ci-replay.Dockerfile"
  grep -qE '^FROM ghcr.io/catthehacker/ubuntu:act-24.04-[0-9]{8}@sha256:[0-9a-f]{64}$' "${f}"
  grep -q 'groupadd --gid 1001 runner' "${f}"
  grep -q 'useradd --uid 1001 --gid 1001 --create-home' "${f}"
  grep -q '/etc/sudoers.d/runner' "${f}"
  grep -q 'chmod 0440 /etc/sudoers.d/runner' "${f}"
  grep -q 'jq-1.7' "${f}"
  grep -q -- '--reinstall' "${f}"
  grep -q 'locale-gen en_US.UTF-8' "${f}"
  grep -q 'bsdextrautils' "${f}"
  grep -q 'python3-yaml' "${f}"
  grep -q '^ENV HOME=/home/runner USER=runner RUNNER_USER=runner LANG=C.UTF-8$' "${f}"
  [ "$(tail -n 1 "${f}")" = "USER runner" ]
}

@test "a second run while one is active is exit 2 and starts nothing, also with another TMPDIR" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  mkdir -p "${BATS_TEST_TMPDIR}/tmp2"
  {
    printf 'cd %q || exit 1\n' "${WORK}"
    printf 'env TMPDIR=%q XDG_RUNTIME_DIR=%q bash %q run hadolint --out %q >%q 2>%q\n' "${BATS_TEST_TMPDIR}/tmp2" "${XDG_RUNTIME_DIR}" "${SCRIPT}" "${BATS_TEST_TMPDIR}/out2" "${REC}/inner.out" "${REC}/inner.err"
    printf 'echo $? >%q\n' "${REC}/inner.rc"
  } >"${REC}/hook"
  runj hadolint
  [ "${status}" -eq 0 ]
  [ "$(cat "${REC}/inner.rc")" = 2 ]
  grep -q 'another run holds lock' "${REC}/inner.err"
  [ "$(find "${REC}" -maxdepth 1 -name 'run.*' | wc -l)" -eq 1 ]
  [ -z "$(find "${BATS_TEST_TMPDIR}/tmp2" -mindepth 1)" ]
  [ -z "$(find "${TMPDIR}" -mindepth 1)" ]
  rm -f "${REC}/hook"
  runj hadolint
  [ "${status}" -eq 0 ]
}

@test "the lock does not depend on TMPDIR, and a symbolic link in its place is refused" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  project="$(sed -n 's/^name: //p' "${REPO_ROOT}/project.yaml")"
  mkdir -m 700 "${XDG_RUNTIME_DIR}/${project}-locks"
  : >"${BATS_TEST_TMPDIR}/victim"
  ln -s "${BATS_TEST_TMPDIR}/victim" "${XDG_RUNTIME_DIR}/${project}-locks/ci-replay.lock"
  runj hadolint
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"symlink"* ]]
  [ ! -s "${BATS_TEST_TMPDIR}/victim" ]
  [ ! -e "${REC}/run.1" ]
  rm -f "${XDG_RUNTIME_DIR}/${project}-locks/ci-replay.lock"
  mkdir "${BATS_TEST_TMPDIR}/elsewhere"
  TMPDIR="${BATS_TEST_TMPDIR}/elsewhere" runj hadolint
  [ "${status}" -eq 0 ]
  [ -e "${XDG_RUNTIME_DIR}/${project}-locks/ci-replay.lock" ]
  [ ! -e "${BATS_TEST_TMPDIR}/elsewhere/ci-replay.lock" ]
}

@test "--timeout runs act under timeout, a stopped job has no result, and the exit is 1" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  printf '#!/bin/bash\necho "$*" >>%q/timeout.calls\nexit 124\n' "${REC}" >"${BATS_TEST_TMPDIR}/bin/timeout"
  chmod +x "${BATS_TEST_TMPDIR}/bin/timeout"
  runj hadolint --timeout 5
  [ "${status}" -eq 1 ]
  [ "$(wc -l <"${REC}/timeout.calls")" = 1 ]
  grep -qE '^--foreground --signal=INT --kill-after=120 300 env -i ' "${REC}/timeout.calls"
  grep -qE '^hadolint +no-result .*timeout' <<<"${output}"
}

@test "Ctrl-C: the exit is 130, the note says act removes its container and where to look, and the script never touches a container" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  printf 'kill -INT "$(cat %q)"\n' "${BATS_TEST_TMPDIR}/pid" >"${REC}/hook"
  cd "${WORK}"
  run --separate-stderr bash -c 'echo $$ >"$3" && exec bash "$1" run hadolint --out "$2"' _ "${SCRIPT}" "${BATS_TEST_TMPDIR}/out" "${BATS_TEST_TMPDIR}/pid"
  [ "${status}" -eq 130 ]
  [[ "${stderr}" == *"names begins with act-"* ]] || [[ "${stderr}" == *"begins with act-"* ]]
  [[ "${stderr}" == *"docker ps -a --filter 'name=^/act-'"* ]]
  [[ "${stderr}" == *"act-frontend-CI-ESLint-<hash>"*"ci-replay-runner"* ]]
  [ -z "$(find "${TMPDIR}" -mindepth 1)" ]
  [ -z "$(grep -vE '^(image inspect|build|info) ' "${REC}/docker.calls" || true)" ]
}

@test "TERM, HUP and INT reach act at once: the script ends in seconds with 143, 129, 130 and leaves nothing" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  local sig rc start
  for row in TERM:143 HUP:129 INT:130; do
    IFS=: read -r sig rc <<<"${row}"
    rm -f "${REC}/got" "${REC}/hook"
    {
      printf 'sleep 30 &\ns=$!\n'
      printf 'awk '"'"'/^SigIgn/ { print $2 }'"'"' /proc/$$/status >%q\n' "${REC}/sigign"
      printf 'trap '"'"'kill "${s}"; echo got >%q; exit 0'"'"' INT TERM\n' "${REC}/got"
      printf 'kill -%s "$(cat %q)"\nwait "${s}"\n' "${sig}" "${BATS_TEST_TMPDIR}/pid"
    } >"${REC}/hook"
    cd "${WORK}"
    start="${SECONDS}"
    run --separate-stderr bash -c 'echo $$ >"$3" && exec bash "$1" run hadolint --out "$2"' _ "${SCRIPT}" "${BATS_TEST_TMPDIR}/out" "${BATS_TEST_TMPDIR}/pid"
    [ "${status}" -eq "${rc}" ] || {
      echo "${sig}: exit ${status}"
      false
    }
    [ "$((SECONDS - start))" -lt 5 ] || {
      echo "${sig}: took $((SECONDS - start)) s"
      false
    }
    [ -e "${REC}/got" ]
    # act is started with HUP ignored (it handles INT and TERM only); the script ends it with TERM
    [ "$((0x$(cat "${REC}/sigign") & 1))" -eq 1 ]
    [ -z "$(find "${TMPDIR}" -mindepth 1)" ]
    rm -rf "${BATS_TEST_TMPDIR}/out" "${REC}"/run.*
  done
}

@test "after a timeout the note says what may be left and where to look" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  printf '#!/bin/bash\nexit 124\n' >"${BATS_TEST_TMPDIR}/bin/timeout"
  chmod +x "${BATS_TEST_TMPDIR}/bin/timeout"
  runj hadolint --timeout 5
  [[ "${stderr}" == *"begins with act-"* ]]
  [[ "${stderr}" == *"docker ps -a --filter 'name=^/act-'"* ]]
  [[ "${stderr}" == *"act-frontend-CI-ESLint-<hash>"*"ci-replay-runner"* ]]
}

# ---- 13b. run: free disk space ----------------------------------------------------------------------------------------

@test "too little room in Docker's data folder: exit 2 with the place, what is free and what is needed, before an image is built or act starts" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  echo $((5 * 1048576)) >"${REC}/free.docker"
  runj hadolint
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"${REC}/dockerroot"* ]]
  [[ "${stderr}" == *"5.0 GB free"* ]]
  [[ "${stderr}" == *"needs 10 GB"* ]]
  [ ! -e "${REC}/run.1" ]
  [ -z "$(grep '^build ' "${REC}/docker.calls" || true)" ]
  runj hadolint --min-free 3
  [ "${status}" -eq 0 ]
  runj hadolint --min-free 6
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"needs 6 GB"* ]]
}

@test "too little room in the scratch folder: exit 2 names the place, 2 GB is the minimum, --min-free does not change it" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  echo $((1 * 1048576)) >"${REC}/free.scratch"
  runj hadolint --min-free 1
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"${TMPDIR}/ci-replay."* ]]
  [[ "${stderr}" == *"1.0 GB free"* ]]
  [[ "${stderr}" == *"needs 2 GB"* ]]
  [ ! -e "${REC}/run.1" ]
}

@test "--min-free needs a whole number of GB; docker info that fails is exit 1" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  runj hadolint --min-free lots
  [ "${status}" -eq 2 ]
  runj hadolint --min-free 0
  [ "${status}" -eq 2 ]
  touch "${REC}/info.fail"
  runj hadolint
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"docker info"* ]]
  [ ! -e "${REC}/run.1" ]
}

@test "enough room: the job runs and the helper that watches the disk is gone after a normal end" {
  make_docker
  make_fast_sleep
  make_run_act "${FIX}/plan-all.json"
  echo 3 >"${REC}/sleep.secs"
  printf '/usr/bin/sleep 1\n' >"${REC}/hook"
  runj hadolint
  [ "${status}" -eq 0 ]
  grep -qE '^hadolint +passed' <<<"${output}"
  no_helper_left
}

@test "room that falls below 1 GB while act runs: act gets SIGINT, the result is no-result with the place, and no helper is left" {
  make_docker
  make_fast_sleep
  make_run_act "${FIX}/plan-all.json"
  {
    printf 'echo 524288 >%q\n' "${REC}/free.docker"
    printf 'trap '"'"'echo got >%q; kill "${s}"; exit 130'"'"' INT\n' "${REC}/got-int"
    printf '/usr/bin/sleep 30 &\ns=$!\nwait "${s}"\n'
  } >"${REC}/hook"
  runj hadolint
  [ "${status}" -eq 1 ]
  [ "$(cat "${REC}/got-int")" = got ]
  grep -qE '^hadolint +no-result .*Docker.s data folder' <<<"${output}"
  [[ "${output}" == *"0.5 GB free"* ]]
  [ "$(jq -r '.[0].result' "${BATS_TEST_TMPDIR}/out/results.json")" = no-result ]
  [ -z "$(grep -F 'act ended with exit' <<<"${output}${stderr}" || true)" ]
  no_helper_left
  [ -z "$(find "${TMPDIR}" -mindepth 1)" ]
}

@test "the scratch folder falling below 1 GB stops act too" {
  make_docker
  make_fast_sleep
  make_run_act "${FIX}/plan-all.json"
  {
    printf 'echo 100 >%q\n' "${REC}/free.scratch"
    printf 'trap '"'"'echo got >%q; kill "${s}"; exit 130'"'"' INT\n' "${REC}/got-int"
    printf '/usr/bin/sleep 30 &\ns=$!\nwait "${s}"\n'
  } >"${REC}/hook"
  runj hadolint
  [ "${status}" -eq 1 ]
  [ -e "${REC}/got-int" ]
  grep -qE '^hadolint +no-result .*scratch folder' <<<"${output}"
}

@test "no helper is left after Ctrl-C, TERM, HUP and a timeout" {
  make_docker
  make_fast_sleep
  make_run_act "${FIX}/plan-all.json"
  echo 3 >"${REC}/sleep.secs"
  local sig rc
  for row in INT:130 TERM:143 HUP:129; do
    IFS=: read -r sig rc <<<"${row}"
    rm -f "${REC}/sleep.pids" "${REC}/hook"
    {
      printf 'trap '"'"'kill "${s}"; exit 0'"'"' INT TERM\n'
      printf '/usr/bin/sleep 30 &\ns=$!\n'
      printf '/usr/bin/sleep 0.6\nkill -%s "$(cat %q)"\nwait "${s}"\n' "${sig}" "${BATS_TEST_TMPDIR}/pid"
    } >"${REC}/hook"
    cd "${WORK}"
    run --separate-stderr bash -c 'echo $$ >"$3" && exec bash "$1" run hadolint --out "$2"' _ "${SCRIPT}" "${BATS_TEST_TMPDIR}/out" "${BATS_TEST_TMPDIR}/pid"
    [ "${status}" -eq "${rc}" ] || {
      echo "${sig}: exit ${status}"
      false
    }
    no_helper_left || {
      echo "${sig}: a helper is left"
      false
    }
    rm -rf "${BATS_TEST_TMPDIR}/out" "${REC}"/run.*
  done
  rm -f "${REC}/sleep.pids" "${REC}/hook"
  printf '/usr/bin/sleep 1\n' >"${REC}/hook"
  printf '#!/bin/bash\n/usr/bin/sleep 1\nexit 124\n' >"${BATS_TEST_TMPDIR}/bin/timeout"
  chmod +x "${BATS_TEST_TMPDIR}/bin/timeout"
  runj hadolint --timeout 5
  [ "${status}" -eq 1 ]
  # the stand-in timeout started no helper-visible act, but the helper watched its process
  [ ! -s "${REC}/sleep.pids" ] || no_helper_left
}

# ---- 14. run: what each result does to the exit code --------------------------------------------------------------------

@test "the exit code and the table for each result" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  local fx want rc
  for row in "pass:passed:0" "fail:failed:1" "missing:image-gap:1" "disk:no-result:1" "platform:no-result:1" "soft:partial:1" "cond-verbose:no-result:1" "interrupted:no-result:1"; do
    IFS=: read -r fx want rc <<<"${row}"
    as_job "${fx}" hadolint
    runj hadolint
    [ "${status}" -eq "${rc}" ] || {
      echo "${fx}: exit ${status}"
      false
    }
    grep -qE "^hadolint +${want} " <<<"${output}" || {
      echo "${fx}: ${output}"
      false
    }
  done
}

@test "a skip is green only when the plan says skipped; a job that the plan says runs and act skipped is no-result" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  printf '%s\n' '{"job":"security/CI/code-security-off","jobID":"code-security-off","matrix":{},"jobResult":"skipped","msg":"Skipping job due to false"}' >"${REC}/fixture.security"
  runj security/code-security-off
  [ "${status}" -eq 0 ]
  grep -qE '^security/code-security-off +skipped ' <<<"${output}"
  as_job cond-verbose hadolint
  runj hadolint
  [ "${status}" -eq 1 ]
  grep -qE '^hadolint +no-result +[0-9]+ +act skipped the job although the plan says it runs' <<<"${output}"
}

@test "a suite was skipped and nobody saw it, counts: the first run records its numbers, a counter that is gone is zero-count with both numbers, --accept-counts takes it" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  local key file="${HOME}/.local/state/ci-replay/counts.json"
  key="$(git -C "${WORK}" rev-parse --show-toplevel)"
  counted hadolint "=== 5 passed in 1.0s ==="
  runj hadolint
  [ "${status}" -eq 0 ]
  grep -qE '^hadolint +passed' <<<"${output}"
  [ "$(jq -c '.' "${file}")" = "$(jq -nc --arg k "${key}" '{($k): {hadolint: {pytest: 5}}}')" ]
  [ "$(find "${HOME}/.local/state/ci-replay" -name '*counts*' | wc -l)" = 1 ]
  counted hadolint "all quiet"
  runj hadolint
  [ "${status}" -eq 1 ]
  grep -qE '^hadolint +zero-count .*pytest was 5 last time and is missing now' <<<"${output}"
  [ "$(jq -r --arg k "${key}" '.[$k].hadolint.pytest' "${file}")" = 5 ]
  runj hadolint --accept-counts
  [ "${status}" -eq 0 ]
  grep -qE '^hadolint +passed' <<<"${output}"
  [ "$(jq -c --arg k "${key}" '.[$k].hadolint' "${file}")" = '{}' ]
}

@test "counts: zero is zero-count too, a job without a counter says so, and a damaged file is a warning" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  local file="${HOME}/.local/state/ci-replay/counts.json"
  counted hadolint
  runj hadolint
  [ "${status}" -eq 0 ]
  grep -qE '^hadolint +passed +[0-9]+ +no counter' <<<"${output}"
  counted hadolint "Tests  3 passed (3)"
  runj hadolint
  [ "${status}" -eq 0 ]
  counted hadolint "Tests  0 passed (0)"
  runj hadolint
  [ "${status}" -eq 1 ]
  grep -qE '^hadolint +zero-count .*vitest was 3 last time and is 0 now' <<<"${output}"
  printf '{broken' >"${file}"
  runj hadolint
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"damaged"* ]]
  grep -qE 'warning: counter vitest is 0 in the first run' <<<"${output}"
  jq -e . "${file}" >/dev/null
}

@test "counts: the file is below XDG_STATE_HOME when it is set" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  counted hadolint "1 commits scanned."
  XDG_STATE_HOME="${BATS_TEST_TMPDIR}/state" runj hadolint
  [ "${status}" -eq 0 ]
  [ -s "${BATS_TEST_TMPDIR}/state/ci-replay/counts.json" ]
  [ ! -e "${HOME}/.local/state/ci-replay/counts.json" ]
}

@test "act's exit code: success events with another code is no-result with the code, never passed" {
  make_docker
  make_run_act "${FIX}/plan-all.json" 3
  runj hadolint
  [ "${status}" -eq 1 ]
  grep -qE '^hadolint +no-result .*exit 3' <<<"${output}"
  if grep -qE '^hadolint +passed' <<<"${output}"; then false; fi
}

@test "exit 137 before the limit is killed (often: out of memory), not the timeout" {
  make_docker
  make_run_act "${FIX}/plan-all.json" 137
  runj hadolint
  [ "${status}" -eq 1 ]
  grep -qE '^hadolint +no-result .*killed \(often: out of memory\)' <<<"${output}"
  if grep -q 'timeout' <<<"${output}"; then false; fi
}

@test "a failed job shows its failed step and the last lines of its output" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  as_job missing hadolint
  runj hadolint
  [[ "${output}" == *"gcloud: command not found"* ]]
  [[ "${output}" == *'`gcloud`'* ]]
}

@test "a job that plan calls partly is partial even when it succeeds, and the exit is 1" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  runj workflows
  [ "${status}" -eq 1 ]
  grep -qE '^workflows +partial .*partly' <<<"${output}"
  [[ "${stderr}" == *"not every job passed"* ]]
}

@test "a failed step that reads github.token or a secret makes the job partial, with the reason, and the exit is 1" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  cp "${FIX}/run-token.json" "${REC}/fixture.workflows"
  runj workflows
  [ "${status}" -eq 1 ]
  grep -qE '^workflows +partial +[0-9]+ +step "zizmor" needs a GitHub token \(or secret\), which a replay never has' <<<"${output}"
  jq -e '.[0].token_steps == null' "${BATS_TEST_TMPDIR}/out/results.json" >/dev/null
  # a failed step that reads no token stays failed
  cp "${FIX}/run-token.json" "${REC}/fixture.hadolint"
  sed -i 's/"jobID": "workflows"/"jobID": "hadolint"/' "${REC}/fixture.hadolint"
  runj hadolint
  grep -qE '^hadolint +failed' <<<"${output}"
}

@test "a job that plan says cannot be replayed is not-replayable, runs nothing, and the exit is 1" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  runj kind
  [ "${status}" -eq 1 ]
  grep -qE '^kind +not-replayable +0 +runs a kind cluster' <<<"${output}"
  [ ! -e "${REC}/run.1" ]
  [ ! -e "${REC}/docker.calls" ]
}

@test "a job that is not in the plan is exit 2 and the jobs are named" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  runj nosuchjob
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"no job 'nosuchjob'"* ]]
  [[ "${stderr}" == *"backend/lint"* ]]
  [ ! -e "${REC}/run.1" ]
}

@test "run --all runs every yes and partly job one after the other, goes on after a failure and ends with 1" {
  make_docker
  make_run_act "${FIX}/plan-backend.json"
  printf 'lint\n' >"${REC}/fail-ids"
  runj --all
  [ "${status}" -eq 1 ]
  local runnable
  runnable="$(grep -E ' +(yes|partly) +' "${FIX}/table-backend.txt" | sed -E 's/ +(yes|partly) +.*//; s/ \(.*\)$//' | sort -u | wc -l)"
  [ "$(find "${REC}" -maxdepth 1 -name 'run.*' | wc -l)" -eq "${runnable}" ]
  grep -qE '^backend/lint +failed' <<<"${output}"
  grep -qE '^backend/integration +passed' <<<"${output}"
  grep -qE '^repo +passed' <<<"${output}"
  if grep -qE '^kind ' <<<"${output}"; then false; fi
  [ "$(jq 'length' "${BATS_TEST_TMPDIR}/out/results.json")" -ge "${runnable}" ]
}

@test "run --all: a job that ended without a result is no-result, whatever a later job's stand-in of the same name says" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  printf 'build\n' >"${REC}/noresult-ids"
  runj --all
  [ "${status}" -eq 1 ]
  grep -qE '^frontend/build +no-result' <<<"${output}"
  grep -qE '^frontend/lighthouse +passed' <<<"${output}"
  grep -qE '^frontend/unit +passed' <<<"${output}"
}

@test "a matrix leg that act gave no result for is no-result with its name; beside a failed leg the job is failed" {
  make_docker
  make_run_act "${FIX}/plan-backend.json"
  printf '3.13\n' >"${REC}/drop-legs"
  runj backend/unit
  [ "${status}" -eq 1 ]
  grep -qE '^backend/unit \(3.12\) +passed' <<<"${output}"
  grep -qE '^backend/unit \(3.14\) +passed' <<<"${output}"
  grep -qE '^backend/unit \(3.13\) +no-result' <<<"${output}"
  printf 'unit\n' >"${REC}/fail-ids"
  runj backend/unit
  grep -qE '^backend/unit \(3.13\) +failed .*no result' <<<"${output}"
  grep -qE '^backend/unit \(3.12\) +failed' <<<"${output}"
}

@test "with --matrix only the legs with that value are expected" {
  make_docker
  make_run_act "${FIX}/plan-backend.json"
  printf '3.13\n' >"${REC}/drop-legs"
  runj backend/unit --matrix python-version:3.12
  [ "${status}" -eq 0 ]
  grep -qE '^backend/unit \(3.12\) +passed' <<<"${output}"
  if grep -q '3.13' <<<"${output}"; then false; fi
  printf '3.12\n' >"${REC}/drop-legs"
  runj backend/unit --matrix python-version:3.12
  [ "${status}" -eq 1 ]
  grep -qE '^backend/unit \(3.12\) +no-result' <<<"${output}"
}

@test "--out: a folder that is not empty is refused with exit 2 before anything runs" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  mkdir -p "${BATS_TEST_TMPDIR}/out"
  : >"${BATS_TEST_TMPDIR}/out/old.log"
  cd "${WORK}"
  run --separate-stderr bash "${SCRIPT}" run hadolint --out "${BATS_TEST_TMPDIR}/out"
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"not empty"* ]]
  [ ! -e "${REC}/run.1" ]
  [ ! -e "${REC}/docker.calls" ]
  rm -f "${BATS_TEST_TMPDIR}/out/old.log"
  run --separate-stderr bash "${SCRIPT}" run hadolint --out "${BATS_TEST_TMPDIR}/out"
  [ "${status}" -eq 0 ]
}

@test "a job ran although its condition was false: a job that is skipped for this change is said to be skipped, with its condition, and --event push is named" {
  make_docker
  make_run_act "${FIX}/plan-none.json"
  runj backend/lint
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"backend is skipped for this change"* ]]
  [[ "${stderr}" == *"needs.changes.outputs.backend == 'true'"* ]]
  [[ "${stderr}" == *"--event push"* ]]
  if [[ "${stderr}" == *"no job"* ]]; then false; fi
  [ ! -e "${REC}/run.1" ]
  runj nosuchjob
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"no job 'nosuchjob' in the plan"* ]]
  make_run_act "${FIX}/plan-backend.json"
  runj backend/nosuch
  [[ "${stderr}" == *"no job 'backend/nosuch' in the plan"* ]]
}

@test "a failed step of an unnamed multi-line run that reads github.token is partial, found by its step id" {
  make_docker
  printf '\n  zzz-tok:\n    needs: [changes]\n    runs-on: ubuntu-24.04\n    steps:\n      - run: echo first\n      - run: |\n          echo "$GH"\n          false\n        env:\n          GH: ${{ github.token }}\n' >>"${WORK}/.github/workflows/ci.yml"
  git -C "${WORK}" commit -q -am "token step"
  cp "${FIX}/plan-all.json" "${BATS_TEST_TMPDIR}/tok.json"
  printf '{"job":"CI/zzz-tok","jobID":"zzz-tok","matrix":{},"jobResult":"success"}\n' >>"${BATS_TEST_TMPDIR}/tok.json"
  make_run_act "${BATS_TEST_TMPDIR}/tok.json"
  {
    printf '{"job":"CI/zzz-tok","jobID":"zzz-tok","matrix":{},"step":"echo first","stepResult":"success","msg":"x"}\n'
    printf '{"job":"CI/zzz-tok","jobID":"zzz-tok","matrix":{},"step":"echo \\"$GH\\"\\nfalse","stepID":["1"],"stepResult":"failure","msg":"x"}\n'
    printf '{"job":"CI/zzz-tok","jobID":"zzz-tok","matrix":{},"jobResult":"failure","msg":"x"}\n'
  } >"${REC}/fixture.zzz-tok"
  runj zzz-tok
  [ "${status}" -eq 1 ]
  grep -qE '^zzz-tok +partial .*needs a GitHub token' <<<"${output}"
}

@test "the default report folder is below the state folder, and the script says where" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  cd "${WORK}"
  run --separate-stderr bash "${SCRIPT}" run hadolint
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"${HOME}/.local/state/ci-replay/run."* ]]
  [ -s "$(ls -d "${HOME}"/.local/state/ci-replay/run.*)/results.json" ]
}

@test "run: wrong use exits 2, and a credential variable stops it" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  local args
  for args in "" "--all hadolint" "hadolint repo" "hadolint --event pull_request_target" "hadolint --timeout 0" "hadolint --timeout x" \
    "hadolint --bogus" "hadolint --base" "hadolint --var-file /nonexistent"; do
    cd "${WORK}"
    # shellcheck disable=SC2086 # the words are split on purpose
    run --separate-stderr bash "${SCRIPT}" run ${args}
    [ "${status}" -eq 2 ] || {
      echo "'${args}': exit ${status}"
      false
    }
  done
  run --separate-stderr env GITHUB_TOKEN=sekret-value-1 bash -c 'cd "$1" && bash "$2" run hadolint' _ "${WORK}" "${SCRIPT}"
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *GITHUB_TOKEN* ]]
  [[ "${stderr}" != *sekret-value-1* ]]
  [ ! -e "${REC}/run.1" ]
}

@test "run needs docker, flock, timeout and python3 on the PATH: a missing one is exit 127 and named" {
  make_run_act "${FIX}/plan-all.json"
  local t
  for t in docker flock timeout python3; do
    mkdir -p "${BATS_TEST_TMPDIR}/only"
    run -127 --separate-stderr env PATH="${BATS_TEST_TMPDIR}/only" bash -c 'cd "$1" && bash "$2" run hadolint' _ "${WORK}" "${SCRIPT}"
    [ "${status}" -eq 127 ]
  done
}

@test "no password of the remote's address is in any output of run" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  git -C "${WORK}" remote add origin "https://someone:secretpw@github.com/example-org/example.git"
  runj hadolint
  [[ "${stderr}${output}" != *secretpw* ]]
  [ -z "$(grep -rl secretpw "${BATS_TEST_TMPDIR}/out" || true)" ]
}

# ---- 15. run: ports that cannot be tried, damaged counts, the disk watcher, more counters ---------------------------------

# port_py ARGS...: the port checker of the script, with every bind failing with EACCES (as port 80 does for a normal user).
port_py() {
  local code
  code="$(bash -c 'source "$1"; printf %s "${PORT_PY}"' _ "${SCRIPT}")"
  STUB_PORT_PY="${code}" python3 -I -c '
import errno, os, socket, sys
def denied(self, address):
    raise OSError(errno.EACCES, "denied")
socket.socket.bind = denied
sys.argv = ["port_py", *sys.argv[1:]]
exec(os.environ["STUB_PORT_PY"])' "$@"
}

@test "a port that cannot be tried is not free: an answer of the port says taken, otherwise (and for udp) it is not checked" {
  local p
  p="$(free_port)"
  run port_py "${p}" tcp
  [ "${status}" -eq 3 ]
  run port_py "${p}" udp
  [ "${status}" -eq 3 ]
  hold_port "${p}" tcp
  run port_py "${p}" tcp
  [ "${status}" -eq 1 ]
  run port_py "${p}" udp
  [ "${status}" -eq 3 ]
}

@test "the port checker reads a range, and names the port that is taken" {
  local p code
  code="$(bash -c 'source "$1"; printf %s "${PORT_PY}"' _ "${SCRIPT}")"
  p="$(free_port)"
  run python3 -I -c "${code}" "${p}-$((p + 1))" tcp
  [ "${status}" -eq 0 ]
  hold_port "$((p + 1))" tcp
  run python3 -I -c "${code}" "${p}-$((p + 1))" tcp
  [ "${status}" -eq 1 ]
  [ "${output}" = "$((p + 1))" ]
}

@test "ports: a range, an IPv6 address and a random host port are read; what cannot be read is named as not checked, and the job runs" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  local p held
  p="$(free_port)"
  held=$((p + 1))
  commit_workflow ".jobs.integration.services.cache = {\"image\": \"redis\", \"ports\": [\"${p}-${held}:${p}-${held}\"]}"
  hold_port "${held}" tcp
  runj backend/integration
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"service cache"* ]]
  [[ "${output}" == *"port ${held}"* ]]
  [ ! -e "${REC}/run.1" ]
  release_ports
  commit_workflow ".jobs.integration.services.cache = {\"image\": \"redis\", \"ports\": [\"[::1]:${held}:6379\"]}"
  hold_port "${held}" tcp
  runj backend/integration
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"service cache"* ]]
  [[ "${output}" == *"port ${held}"* ]]
  release_ports
  commit_workflow ".jobs.integration.services.cache = {\"image\": \"redis\", \"ports\": [\"127.0.0.1::6379\"]}"
  runj backend/integration
  [ "${status}" -eq 0 ]
  [ -e "${REC}/run.1" ]
  [[ "${output}${stderr}" != *"not checked"* ]]
  commit_workflow '.jobs.integration.services.cache = {"image": "redis", "ports": ["${{ matrix.port }}:6379"]}'
  runj backend/integration
  [ "${status}" -eq 0 ]
  [ -e "${REC}/run.1" ]
  grep -qE '^backend/integration +passed .*port \$\{\{ matrix.port \}\} of service cache not checked' <<<"${output}"
  [[ "$(jq -r '.[0].reason' "${BATS_TEST_TMPDIR}/out/results.json")" == *"port \${{ matrix.port }} of service cache not checked"* ]]
}

@test "--port also moves a service published on an IPv6 address" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  local new
  new="$(free_port)"
  commit_workflow ".jobs.integration.services.postgres.ports = [\"[::1]:${PGPORT}:${PGPORT}\"]"
  runj backend/integration --port "${PGPORT}=${new}"
  [ "${status}" -eq 0 ]
  [ "$(yq '.jobs.integration.services.postgres.ports[0]' "${REC}/run.1/wf/lib/.github/workflows/reusable-backend.yml")" = "[::1]:${new}:${PGPORT}" ]
}

@test "counts: a damaged file of any shape is a warning and starts anew, never a traceback" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  local file="${HOME}/.local/state/ci-replay/counts.json" bad
  mkdir -p "${HOME}/.local/state/ci-replay"
  for bad in '{"repo":{"job":1}}' '{"repo":{"job":{"pytest":"x"}}}' '{"repo":{"job":{"pytest":true}}}' '{"repo":{"job":{"pytest":-1}}}' '{"repo":{"job":{"pytest":1.5}}}' '[1]'; do
    printf '%s\n' "${bad}" >"${file}"
    runj hadolint
    [ "${status}" -eq 0 ] || {
      echo "${bad}: exit ${status}: ${stderr}"
      false
    }
    [[ "${stderr}" == *damaged* ]] || {
      echo "${bad}: no warning"
      false
    }
    [[ "${stderr}" != *Traceback* ]]
    grep -qE '^hadolint +passed' <<<"${output}"
    jq -e . "${file}" >/dev/null
  done
}

@test "counts: a file that cannot be written is a warning after the report, and the exit stays what the results say" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  local dir="${HOME}/.local/state/ci-replay"
  mkdir -p "${dir}/counts.json"
  runj hadolint
  [ "${status}" -eq 0 ]
  grep -qE '^hadolint +passed' <<<"${output}"
  [[ "${stderr}" == *"counters could not be saved"* ]]
  [[ "${stderr}" != *Traceback* ]]
  [ "$(jq -r '.[0].result' "${BATS_TEST_TMPDIR}/out/results.json")" = passed ]
  [ -z "$(find "${dir}" -maxdepth 1 -name '*.tmp')" ]
  if [[ "$(id -u)" != 0 ]]; then
    rmdir "${dir}/counts.json"
    chmod 500 "${dir}"
    runj hadolint
    chmod 700 "${dir}"
    [ "${status}" -eq 0 ]
    [[ "${stderr}" == *"counters could not be saved"* ]]
    [ -s "${BATS_TEST_TMPDIR}/out/results.json" ]
  fi
  printf 'hadolint\n' >"${REC}/fail-ids"
  mkdir -p "${dir}/counts.json"
  runj hadolint
  [ "${status}" -eq 1 ]
  grep -qE '^hadolint +failed' <<<"${output}"
}

@test "the disk watcher: a TERM between starting the sleep and noting its id leaves no sleep behind" {
  make_fast_sleep
  echo 3 >"${REC}/sleep.secs"
  run bash -c '
    source "$1"
    SCRATCH="$2"
    DOCKER_ROOT="$2"
    /usr/bin/sleep 30 >/dev/null 2>&1 &
    act=$!
    (
      set -T
      trap '"'"'[[ "${BASH_COMMAND}" != nap=* ]] || /usr/bin/sleep 0.6'"'"' DEBUG
      watch_disk "${act}" >/dev/null 2>&1
    ) &
    watcher=$!
    /usr/bin/sleep 0.3
    kill -TERM "${watcher}"
    wait "${watcher}"
    /usr/bin/sleep 0.3
    kill "${act}"
  ' _ "${SCRIPT}" "${BATS_TEST_TMPDIR}"
  no_helper_left
}

@test "the disk watcher leaves a process alone that is no longer its script's child" {
  mkdir -p "${REC}/dockerroot"
  echo 524288 >"${REC}/free.scratch"
  make_df
  run bash -c '
    source "$1"
    SCRATCH="$2"
    DOCKER_ROOT="$2"
    other="$( (/usr/bin/sleep 30 >/dev/null 2>&1 & echo $!) )"
    kill() { printf "%s\n" "$*" >>"$2/kills"; builtin kill "$@"; }
    sleep() { :; }
    watch_disk "${other}"
    builtin kill "${other}"
  ' _ "${SCRIPT}" "${BATS_TEST_TMPDIR}"
  [ ! -e "${BATS_TEST_TMPDIR}/disk-full" ]
  [ -z "$(grep -e '-INT' "${BATS_TEST_TMPDIR}/kills" 2>/dev/null || true)" ]
}

@test "counts: pytest needs one of its words, 'no tests ran' is a count of 0, and '12 files in 3s' is no count" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  local key file="${HOME}/.local/state/ci-replay/counts.json"
  key="$(git -C "${WORK}" rev-parse --show-toplevel)"
  counted hadolint "12 files in 3s"
  runj hadolint
  [ "${status}" -eq 0 ]
  [ "$(jq -c --arg k "${key}" '.[$k].hadolint' "${file}")" = '{}' ]
  counted hadolint "=== 5 passed, 1 skipped in 2.0s ==="
  runj hadolint
  [ "$(jq -c --arg k "${key}" '.[$k].hadolint' "${file}")" = '{"pytest":5}' ]
  counted hadolint "=== no tests ran in 0.01s ==="
  runj hadolint
  [ "${status}" -eq 1 ]
  grep -qE '^hadolint +zero-count .*pytest was 5 last time and is 0 now' <<<"${output}"
}

# counted_lines JOB LINE...: act's events for a successful job with these lines of output.
counted_lines() {
  local job="$1" line
  shift
  {
    for line in "$@"; do
      printf '{"job":"CI/%s","jobID":"%s","matrix":{},"step":"s","raw_output":true,"msg":"%s\\n"}\n' "${job}" "${job}" "${line}"
    done
    printf '{"job":"CI/%s","jobID":"%s","matrix":{},"jobResult":"success"}\n' "${job}" "${job}"
  } >"${REC}/fixture.${job}"
}

@test "counts: playwright counts the tests of 'Running N tests using', two runs add up, its result lines are no count" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  local key file="${HOME}/.local/state/ci-replay/counts.json"
  key="$(git -C "${WORK}" rev-parse --show-toplevel)"
  counted_lines hadolint "Running 38 tests using 12 workers" "  38 passed (11.1s)" "Running 84 tests using 1 worker" "  83 passed (1.1m)" "  1 failed" "  1 flaky" "  1 skipped"
  runj hadolint
  [ "${status}" -eq 0 ]
  [ "$(jq -c --arg k "${key}" '.[$k].hadolint' "${file}")" = '{"playwright":122}' ]
  counted_lines hadolint "  38 passed (11.1s)" "  1 failed"
  runj hadolint
  [ "${status}" -eq 1 ]
  grep -qE '^hadolint +zero-count .*playwright was 122 last time and is missing now' <<<"${output}"
}

@test "counts: node's test runner is counted from 'ℹ tests N' and '# tests N'" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  local key file="${HOME}/.local/state/ci-replay/counts.json"
  key="$(git -C "${WORK}" rev-parse --show-toplevel)"
  counted_lines hadolint "ℹ tests 18" "ℹ pass 18"
  runj hadolint
  [ "$(jq -c --arg k "${key}" '.[$k].hadolint' "${file}")" = '{"node-test":18}' ]
  counted_lines hadolint "# tests 7" "# pass 7"
  runj hadolint
  [ "$(jq -c --arg k "${key}" '.[$k].hadolint' "${file}")" = '{"node-test":7}' ]
}

@test "--all: a --port OLD=NEW that no job uses is exit 2 before the first run; one that a job uses goes on" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  runj --all --port 4999=4998
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *4999* ]]
  [ ! -e "${REC}/run.1" ]
  runj --all --port "${PGPORT}=$(free_port)"
  [ "${status}" -ne 2 ]
  [ -e "${REC}/run.1" ]
}

@test "without an origin the counters are kept under the path of the repository; with one, under its name" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  local key file="${HOME}/.local/state/ci-replay/counts.json"
  key="$(git -C "${WORK}" rev-parse --show-toplevel)"
  counted hadolint "1 commits scanned."
  runj hadolint
  [ "$(jq -c 'keys' "${file}")" = "$(jq -nc --arg k "${key}" '[$k]')" ]
  git -C "${WORK}" remote add origin "https://github.com/some-org/some-repo.git"
  runj hadolint
  [ "$(jq -c 'keys' "${file}")" = "$(jq -nc --arg k "${key}" '[$k, "some-org/some-repo"] | sort')" ]
}

@test "a zero-count row keeps the reason and the detail of the partial row it came from" {
  run python3 -I -c '
import sys
sys.path.insert(0, sys.argv[1])
import replay_results as r
row = r.JobResult("j", r.PARTIAL, 1.0, "step needs a token", "the tail")
res, _ = r.apply_counts(r.Result((row,)), {"x": {"j": {"vitest": 3}}}, "x")
j = res.jobs[0]
print(j.result, "|", j.reason, "|", j.detail)' "${REPO_ROOT}/scripts/ci"
  [ "${status}" -eq 0 ]
  [[ "${output}" == "zero-count | "*"vitest was 3 last time"*"step needs a token"*"| the tail" ]]
}

@test "the docs no longer say that --port cannot move the service itself" {
  [ -z "$(grep -n 'ignores published ports' "${REPO_ROOT}/wiki/ci-cd.md" "${SCRIPT}" || true)" ]
}

# ---- make targets: JOB and BASE reach the script as they were typed ------------------------------------------------------------

# make_replay_make: a copy of the Makefile in a temporary folder, with a stand-in scripts/ci-replay.sh that writes its arguments, one per line, to ${REC}/make-args.
make_replay_make() {
  mkdir -p "${BATS_TEST_TMPDIR}/mk/scripts"
  mkdir -p "${BATS_TEST_TMPDIR}/mk/tools"
  cp "${REPO_ROOT}/Makefile" "${REPO_ROOT}/pyproject.toml" "${BATS_TEST_TMPDIR}/mk/"
  cp "${REPO_ROOT}/tools/pins.tsv" "${BATS_TEST_TMPDIR}/mk/tools/"
  local name=ci-replay.sh # not spelled out as a path: the stand-in must not count as a use of the real script
  printf '#!/bin/sh\nprintf "%%s\\n" "$@" >%s\n' "${REC}/make-args" >"${BATS_TEST_TMPDIR}/mk/scripts/${name}"
  chmod +x "${BATS_TEST_TMPDIR}/mk/scripts/${name}"
}

@test "make ci-replay: a quote in JOB or BASE reaches the script unchanged, and nothing in JOB is run" {
  make_replay_make
  cd "${BATS_TEST_TMPDIR}/mk"
  run --separate-stderr make ci-replay "JOB=a'b" "BASE=x';touch hacked;'"
  [ "${status}" -eq 0 ]
  printf '%s\n' run "a'b" --base "x';touch hacked;'" >"${BATS_TEST_TMPDIR}/want"
  diff "${BATS_TEST_TMPDIR}/want" "${REC}/make-args"
  run --separate-stderr make ci-replay "JOB=x';touch hacked;'"
  [ "${status}" -eq 0 ]
  [ ! -e hacked ]
  [ "$(sed -n 2p "${REC}/make-args")" = "x';touch hacked;'" ]
  run --separate-stderr make ci-replay JOB=all ARGS="--port 5432=55432"
  printf '%s\n' run --all --port 5432=55432 >"${BATS_TEST_TMPDIR}/want"
  diff "${BATS_TEST_TMPDIR}/want" "${REC}/make-args"
}

@test "make ci-replay-plan: BASE with a quote reaches the script unchanged; without BASE there is no --base; ci-replay without JOB exits 2" {
  make_replay_make
  cd "${BATS_TEST_TMPDIR}/mk"
  run --separate-stderr make ci-replay-plan "BASE=it's"
  [ "${status}" -eq 0 ]
  printf '%s\n' plan --base "it's" >"${BATS_TEST_TMPDIR}/want"
  diff "${BATS_TEST_TMPDIR}/want" "${REC}/make-args"
  run --separate-stderr make ci-replay-plan
  printf '%s\n' plan >"${BATS_TEST_TMPDIR}/want"
  diff "${BATS_TEST_TMPDIR}/want" "${REC}/make-args"
  run --separate-stderr make ci-replay
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"JOB is needed"* ]]
}

# ---- 9. safety: the user's own computer ---------------------------------------------------------------------------------

# make_victim: a second repository, the one a hook's GIT_DIR would point at. snap_victim prints its HEAD, branches, remotes,
# config and index.
make_victim() {
  VICTIM="${BATS_TEST_TMPDIR}/victim-repo"
  git init -q -b main "${VICTIM}"
  printf 'v\n' >"${VICTIM}/v.txt"
  git -C "${VICTIM}" add v.txt
  git -C "${VICTIM}" commit -q -m victim
  git -C "${VICTIM}" branch spare
  git -C "${VICTIM}" remote add origin "${VICTIM}/nowhere"
}
snap_victim() {
  local g=(git --git-dir="${VICTIM}/.git")
  "${g[@]}" rev-parse HEAD
  "${g[@]}" symbolic-ref HEAD
  "${g[@]}" branch -a -v
  "${g[@]}" remote -v
  "${g[@]}" config --local --list
  sha256sum <"${VICTIM}/.git/index"
}

@test "an exported GIT_DIR, GIT_WORK_TREE and GIT_INDEX_FILE (a git hook) never point the script at another repository, for plan and for run" {
  make_victim
  make_docker
  make_run_act "${FIX}/plan-all.json"
  snap_victim >"${BATS_TEST_TMPDIR}/snap.before"
  export GIT_DIR="${VICTIM}/.git" GIT_WORK_TREE="${VICTIM}" GIT_INDEX_FILE="${VICTIM}/.git/index"
  plan
  snap_victim >"${BATS_TEST_TMPDIR}/snap.after"
  diff "${BATS_TEST_TMPDIR}/snap.before" "${BATS_TEST_TMPDIR}/snap.after"
  [ "${status}" -eq 0 ]
  runj hadolint
  snap_victim >"${BATS_TEST_TMPDIR}/snap.after"
  diff "${BATS_TEST_TMPDIR}/snap.before" "${BATS_TEST_TMPDIR}/snap.after"
  [ "${status}" -eq 0 ]
}

# commit_ci EXPR: change ci.yml with a yq expression and commit it as HEAD.
commit_ci() {
  yq -i "$1" "${WORK}/.github/workflows/ci.yml"
  git -C "${WORK}" commit -q -am "change ci.yml"
  HEAD_SHA="$(git -C "${WORK}" rev-parse HEAD)"
}

@test "uses: ./.github/workflows/ with a name that leaves the folder is exit 2 naming the job, and no file outside the scratch folder is touched, for plan and for run" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  printf 'keep\n' >"${BATS_TEST_TMPDIR}/victim.txt"
  local up bad
  up="$(printf '../%.0s' {1..14})"
  for bad in "${up}${BATS_TEST_TMPDIR#/}/victim.txt" ".." "." "a/b.yml" "x.txt" ".hidden/../x.yml"; do
    commit_ci ".jobs.backend.uses = \"./.github/workflows/${bad}\""
    plan
    [ "${status}" -eq 2 ] || {
      echo "plan ${bad}: ${status}"
      false
    }
    [[ "${stderr}" == *"backend"* ]]
    [ "$(cat "${BATS_TEST_TMPDIR}/victim.txt")" = keep ]
    runj hadolint
    [ "${status}" -eq 2 ] || {
      echo "run ${bad}: ${status}"
      false
    }
    [[ "${stderr}" == *"backend"* ]]
    [ "$(cat "${BATS_TEST_TMPDIR}/victim.txt")" = keep ]
  done
}

# commit_file PATH TEXT: write TEXT (appended to the file as it is) to a file of the source repository and commit it as HEAD.
commit_file() {
  printf '%s\n' "$2" >>"${WORK}/$1"
  git -C "${WORK}" add "$1"
  git -C "${WORK}" commit -q -m "change $1"
  HEAD_SHA="$(git -C "${WORK}" rev-parse HEAD)"
}

@test "plan runs HEAD's changes.sh and common.sh only when each is the base's or this tool's own copy; a changed one is exit 2 and nothing of it ran; --trust-head allows it" {
  make_act "${FIX}/plan-none.json"
  local f marker="${BATS_TEST_TMPDIR}/ran"
  # same as the base: HEAD (the file in make_source) changes neither
  plan
  [ "${status}" -eq 0 ]
  # same as this tool's own copy: the base differs from it, HEAD brings it back
  for f in scripts/ci/changes.sh scripts/lib/common.sh; do
    cp "${WORK}/${f}" "${BATS_TEST_TMPDIR}/own"
    commit_file "${f}" "# another version"
    git -C "${WORK}" update-ref refs/remotes/origin/main "${HEAD_SHA}"
    # the base now holds another version: HEAD adds a file only
    commit_file src/other.py "x = 1"
    plan
    [ "${status}" -eq 0 ] || {
      echo "same as the base, ${f}: ${status}"
      false
    }
    cp "${BATS_TEST_TMPDIR}/own" "${WORK}/${f}"
    git -C "${WORK}" commit -q -am "back to the tool's copy"
    HEAD_SHA="$(git -C "${WORK}" rev-parse HEAD)"
    plan
    [ "${status}" -eq 0 ] || {
      echo "same as the tool's own, ${f}: ${status}"
      false
    }
    git -C "${WORK}" update-ref refs/remotes/origin/main "${HEAD_SHA}"
    commit_file src/more.py "y = 2"
  done
  # changed: refused before anything of it runs, with the file's name
  for f in scripts/ci/changes.sh scripts/lib/common.sh; do
    rm -f "${marker}"
    git -C "${WORK}" update-ref refs/remotes/origin/main "${HEAD_SHA}"
    commit_file "${f}" "touch '${marker}'"
    plan
    [ "${status}" -eq 2 ] || {
      echo "changed ${f}: ${status}"
      false
    }
    [[ "${stderr}" == *"HEAD changes ${f}, which would run on this computer; read it, then run again with --trust-head"* ]]
    [ ! -e "${marker}" ]
    plan --trust-head
    [ "${status}" -eq 0 ] || {
      echo "changed ${f} with --trust-head: ${status}"
      false
    }
    [ -e "${marker}" ]
  done
}

@test "run refuses a changed changes.sh as plan does, and --trust-head lets it through" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  local marker="${BATS_TEST_TMPDIR}/ran"
  commit_file scripts/ci/changes.sh "touch '${marker}'"
  runj hadolint
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"--trust-head"* ]]
  [ ! -e "${marker}" ]
  [ ! -e "${REC}/run.1" ]
  runj hadolint --trust-head
  [ "${status}" -eq 0 ]
  [ -e "${marker}" ]
}

@test "a job that mounts a volume or opens the container (volumes, --mount, -v, --privileged, --network ...) is no in the plan and exit 2 for run, naming the job and the key" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  local clear='del(.jobs.integration.container) | del(.jobs.integration.services.postgres.volumes) | .jobs.integration.services.postgres.options = "--health-cmd pg_isready --health-retries 12" | '
  local row expr key
  for row in \
    '.jobs.integration.services.postgres.volumes = ["project_postgres_data:/d"]|services.postgres.volumes' \
    '.jobs.integration.container = {"image": "x", "volumes": ["/:/host"]}|container.volumes' \
    '.jobs.integration.container = {"image": "x", "options": "--privileged"}|container.options' \
    '.jobs.integration.services.postgres.options = "--health-retries 3 --mount type=bind,src=/,dst=/h"|services.postgres.options' \
    '.jobs.integration.services.postgres.options = "--mount=type=bind,src=/,dst=/h"|services.postgres.options' \
    '.jobs.integration.services.postgres.options = "-v /:/h"|services.postgres.options' \
    '.jobs.integration.services.postgres.options = "-v/:/h"|services.postgres.options' \
    '.jobs.integration.services.postgres.options = "--volume /:/h"|services.postgres.options' \
    '.jobs.integration.services.postgres.options = "--volume=/:/h"|services.postgres.options' \
    '.jobs.integration.services.postgres.options = "--volumes-from other"|services.postgres.options' \
    '.jobs.integration.services.postgres.options = "--privileged"|services.postgres.options' \
    '.jobs.integration.services.postgres.options = "--network host"|services.postgres.options' \
    '.jobs.integration.services.postgres.options = "--net=host"|services.postgres.options' \
    '.jobs.integration.services.postgres.options = "--pid host"|services.postgres.options' \
    '.jobs.integration.services.postgres.options = "--ipc=host"|services.postgres.options' \
    '.jobs.integration.services.postgres.options = "--cap-add SYS_ADMIN"|services.postgres.options' \
    '.jobs.integration.services.postgres.options = "--device /dev/sda"|services.postgres.options' \
    '.jobs.integration.services.postgres.options = "--security-opt seccomp=unconfined"|services.postgres.options' \
    '.jobs.integration.services.postgres.options = "--userns host"|services.postgres.options'; do
    expr="${row%|*}"
    key="${row##*|}"
    commit_workflow "${clear}${expr}"
    make_act "${FIX}/plan-all.json"
    plan
    [ "${status}" -eq 0 ]
    grep -qE "^backend/integration +no +.*${key//./\\.}" <<<"${output}" || {
      echo "plan, ${expr}: $(grep '^backend/integration' <<<"${output}")"
      false
    }
    make_run_act "${FIX}/plan-all.json"
    rm -rf "${REC}"/run.*
    runj backend/integration
    [ "${status}" -eq 2 ] || {
      echo "run, ${expr}: ${status}"
      false
    }
    [[ "${stderr}" == *"backend/integration"*"${key}"* ]]
    [ ! -e "${REC}/run.1" ]
  done
  # what our own jobs need stays allowed
  commit_workflow "${clear}."
  runj backend/integration
  [ "${status}" -eq 0 ]
}

@test "--dry-run, --yes and --quiet are taken by the shared flag parser and used by nothing: plan and run refuse them with exit 2 and start nothing" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  local flag
  for flag in --dry-run --yes -q --quiet; do
    plan "${flag}"
    [ "${status}" -eq 2 ] || {
      echo "plan ${flag}: ${status}"
      false
    }
    [[ "${stderr}" == *"${flag}"* ]]
    runj hadolint "${flag}"
    [ "${status}" -eq 2 ] || {
      echo "run ${flag}: ${status}"
      false
    }
    [[ "${stderr}" == *"${flag}"* ]]
    [ ! -e "${REC}/run.1" ]
    [ ! -e "${REC}/docker.calls" ]
  done
}

# ---- 14. what the plan must not hide: expressions, links, secrets, tokens ---------------------------------------------------

@test "an expression in options or volumes, or a container or service that is one fromJSON, is no in the plan and exit 2 for run" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  local clear='del(.jobs.integration.container) | del(.jobs.integration.services.postgres.volumes) | .jobs.integration.services.postgres.options = "--health-cmd pg_isready --health-retries 12" | '
  local row expr key orig
  orig="$(git -C "${WORK}" rev-parse HEAD)"
  for row in \
    '.jobs.integration.services.postgres.options = "${{ format(\"-{0} data:/d\", \"v\") }}"|services.postgres.options' \
    '.jobs.integration.container = {"image": "x", "options": "${{ format(\"-{0} data:/d\", \"v\") }}"}|container.options' \
    '.jobs.integration.services.postgres.volumes = "${{ fromJSON(vars.V) }}"|services.postgres.volumes' \
    '.jobs.integration.container = {"image": "x", "volumes": ["${{ vars.V }}:/d"]}|container.volumes' \
    '.jobs.integration.container = "${{ fromJSON(vars.C) }}"|container' \
    '.jobs.integration.services = "${{ fromJSON(vars.S) }}"|services' \
    '.jobs.integration.services.postgres = "${{ fromJSON(vars.S) }}"|services.postgres'; do
    expr="${row%|*}"
    key="${row##*|}"
    git -C "${WORK}" reset -q --hard "${orig}"
    commit_workflow "${clear}${expr}"
    make_act "${FIX}/plan-all.json"
    plan
    [ "${status}" -eq 0 ]
    grep -qE "^backend/integration +no +.*${key//./\\.}" <<<"${output}" || {
      echo "plan, ${expr}: ${output}"
      false
    }
    make_run_act "${FIX}/plan-all.json"
    rm -rf "${REC}"/run.*
    runj backend/integration
    [ "${status}" -eq 2 ] || {
      echo "run, ${expr}: ${status}"
      false
    }
    [ ! -e "${REC}/run.1" ]
  done
  # a plain image from an expression stays allowed
  git -C "${WORK}" reset -q --hard "${orig}"
  commit_workflow "${clear}.jobs.integration.services.postgres.image = \"\${{ vars.IMG }}\""
  runj backend/integration
  [ "${status}" -eq 0 ]
}

@test "a workflow file that is a symbolic link in the merge commit is refused with exit 2, plan and run" {
  make_docker
  make_act "${FIX}/plan-all.json"
  local f
  for f in ci.yml reusable-backend.yml; do
    cp "${WORK}/.github/workflows/${f}" "${BATS_TEST_TMPDIR}/other-${f}"
    rm -f "${WORK}/.github/workflows/${f}"
    ln -s "${BATS_TEST_TMPDIR}/other-${f}" "${WORK}/.github/workflows/${f}"
    git -C "${WORK}" add .github
    git -C "${WORK}" commit -q -m "link ${f}"
    plan
    [ "${status}" -eq 2 ] || {
      echo "plan ${f}: ${status}"
      false
    }
    [[ "${stderr}" == *"${f}"*"not a regular file"* ]]
    [ ! -e "${REC}/args" ]
    make_run_act "${FIX}/plan-all.json"
    runj backend/lint
    [ "${status}" -eq 2 ]
    [ ! -e "${REC}/run.1" ]
    git -C "${WORK}" reset -q --hard HEAD~1
    make_act "${FIX}/plan-all.json"
  done
}

@test "secrets read in other ways (secrets['X'], toJSON(secrets), workflow env, the caller's with and secrets) make a job partly" {
  make_docker
  cp "${FIX}/plan-all.json" "${BATS_TEST_TMPDIR}/sec.json"
  printf '{"job":"CI/zzz-sec","jobID":"zzz-sec","matrix":{},"jobResult":"success"}\n' >>"${BATS_TEST_TMPDIR}/sec.json"
  printf '\n  zzz-sec:\n    needs: [changes]\n    runs-on: ubuntu-24.04\n    steps:\n      - run: echo hi\n' >>"${WORK}/.github/workflows/ci.yml"
  git -C "${WORK}" commit -q -am "a job"
  make_act "${BATS_TEST_TMPDIR}/sec.json"
  plan
  grep -qE '^zzz-sec +yes' <<<"${output}"
  local row expr want
  for row in \
    ".jobs.zzz-sec.steps[0].if = \"\${{ secrets['NPM_X'] != '' }}\"|secrets.NPM_X" \
    ".jobs.zzz-sec.steps[0].if = \"\${{ secrets[\\\"NPM_X\\\"] != '' }}\"|secrets.NPM_X" \
    ".jobs.zzz-sec.steps[0].env.ALL = \"\${{ toJSON(secrets) }}\"|secrets (all)" \
    ".env.NPM_X = \"\${{ secrets.NPM_X }}\"|secrets.NPM_X"; do
    expr="${row%|*}"
    want="${row##*|}"
    git -C "${WORK}" reset -q --hard HEAD
    yq -i "${expr}" "${WORK}/.github/workflows/ci.yml"
    git -C "${WORK}" commit -q -am "secret"
    plan
    grep -qE "^zzz-sec +partly +reads .*${want//[()]/.}" <<<"${output}" || {
      echo "${expr}: $(grep '^zzz-sec' <<<"${output}")"
      false
    }
    git -C "${WORK}" reset -q --hard HEAD~1
  done
  git -C "${WORK}" reset -q --hard HEAD
  yq -i '.jobs.backend.secrets.T = "${{ secrets.T }}"' "${WORK}/.github/workflows/ci.yml"
  git -C "${WORK}" commit -q -am "caller secrets"
  plan
  grep -qE '^backend/lint +partly +reads secrets.T' <<<"${output}"
}

@test "run --all lists each job that would run but cannot be replayed as not-replayable, except changes and ci-ok" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  runj --all
  [ "${status}" -eq 1 ]
  grep -qE '^images +not-replayable +[0-9]+ +builds the images with Docker' <<<"${output}"
  grep -qE '^kind +not-replayable' <<<"${output}"
  grep -qE '^renovate +not-replayable' <<<"${output}"
  if grep -qE '^(changes|ci-ok) ' <<<"${output}"; then false; fi
  [ "$(jq -r '[.[] | select(.job == "images")] | .[0].result' "${BATS_TEST_TMPDIR}/out/results.json")" = not-replayable ]
}

@test "--matrix KEY:VALUE keeps the whole matrix of each leg: id:osv expects the leg of osv only, a value that fits no leg is exit 2" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  grep '"id":"osv"' "${FIX}/plan-all.json" | sed 's#"security/CI/advisory-1 *"#"security/CI/advisory-1"#' >"${REC}/fixture.security"
  runj security/advisory --matrix id:osv
  [ "${status}" -eq 1 ] || {
    echo "${output}"
    false
  }
  grep -qE "^security/advisory \(osv-scanner\) +partial" <<<"${output}"
  [ "$(jq length "${BATS_TEST_TMPDIR}/out/results.json")" -eq 1 ]
  runj security/advisory --matrix id:nosuch
  [ "${status}" -eq 2 ]
}

@test "a failed step of a hosted action, or of a step that lacks its token input, is partial; another failure stays failed" {
  make_docker
  cp "${FIX}/plan-all.json" "${BATS_TEST_TMPDIR}/cq.json"
  printf '{"job":"CI/zzz-cq","jobID":"zzz-cq","matrix":{},"jobResult":"success"}\n' >>"${BATS_TEST_TMPDIR}/cq.json"
  printf '\n  zzz-cq:\n    needs: [changes]\n    runs-on: ubuntu-24.04\n    steps:\n      - uses: github/codeql-action/init@v3\n      - run: "false"\n' >>"${WORK}/.github/workflows/ci.yml"
  git -C "${WORK}" commit -q -am "a hosted job"
  make_run_act "${BATS_TEST_TMPDIR}/cq.json"
  local j='"job":"CI/zzz-cq","jobID":"zzz-cq","matrix":{}'
  {
    printf '{%s,"step":"Run github/codeql-action/init@v3","stepID":["0"],"stepResult":"failure","msg":"x"}\n' "${j}"
    printf '{%s,"jobResult":"failure","msg":"x"}\n' "${j}"
  } >"${REC}/fixture.zzz-cq"
  runj zzz-cq
  grep -qE '^zzz-cq +partial .*needs a GitHub token' <<<"${output}"
  {
    printf '{%s,"step":"Run github/codeql-action/init@v3","stepID":["0"],"stepResult":"success","msg":"x"}\n' "${j}"
    printf '{%s,"step":"false","stepID":["1"],"stepResult":"failure","msg":"x"}\n' "${j}"
    printf '{%s,"jobResult":"failure","msg":"x"}\n' "${j}"
  } >"${REC}/fixture.zzz-cq"
  runj zzz-cq
  grep -qE '^zzz-cq +failed' <<<"${output}"
}

# ---- 15. final fixes: allow only what is known to be harmless, and check exactly what act reads ----------------------------

@test "a link in the path of changes.sh or common.sh, or a missing file, is exit 2 and nothing of it runs, also with --trust-head" {
  make_act "${FIX}/plan-none.json"
  local marker="${BATS_TEST_TMPDIR}/ran" orig d f
  orig="$(git -C "${WORK}" rev-parse HEAD)"
  for d in scripts/ci scripts/lib; do
    git -C "${WORK}" reset -q --hard "${orig}"
    f="$(basename "${d}")"
    mkdir -p "${WORK}/elsewhere"
    cp -R "${WORK}/${d}/." "${WORK}/elsewhere/"
    printf 'touch %q\n' "${marker}" >>"${WORK}/elsewhere/$([[ "${f}" == ci ]] && echo changes.sh || echo common.sh)"
    git -C "${WORK}" rm -rq "${d}"
    ln -s ../../elsewhere "${WORK}/${d}"
    git -C "${WORK}" add .
    git -C "${WORK}" commit -q -m "link ${d}"
    for flag in "" --trust-head; do
      plan ${flag:+"${flag}"}
      [ "${status}" -eq 2 ] || {
        echo "${d} ${flag}: ${status}"
        false
      }
      [[ "${stderr}" == *"scripts/"*"link"* ]]
      [ ! -e "${marker}" ]
      [ ! -e "${REC}/args" ]
    done
  done
  git -C "${WORK}" reset -q --hard "${orig}"
  git -C "${WORK}" rm -q scripts/ci/changes.sh
  git -C "${WORK}" commit -q -m "no changes.sh"
  plan --trust-head
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"scripts/ci/changes.sh"* ]]
  [ ! -e "${REC}/args" ]
}

@test "a merge key << (plain or quoted, block or flow, at any depth, in ci.yml or a called workflow) is exit 2 with the file's name; plain anchors and aliases stay allowed" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  local orig row file text
  orig="$(git -C "${WORK}" rev-parse HEAD)"
  for row in \
    'ci.yml|  <<: {zzz-a: {runs-on: ubuntu-24.04, steps: [{run: x}]}}' \
    'ci.yml|  zzz-b:\n    <<: {runs-on: ubuntu-24.04}\n    steps: [{run: x}]' \
    'ci.yml|  zzz-c:\n    "<<": {runs-on: ubuntu-24.04}\n    steps: [{run: x}]' \
    "ci.yml|  zzz-d: {'<<': {runs-on: ubuntu-24.04}, steps: [{run: x}]}" \
    'reusable-backend.yml|  zzz-e:\n    <<: {runs-on: ubuntu-24.04}\n    steps: [{run: x}]'; do
    file="${row%%|*}"
    text="${row#*|}"
    git -C "${WORK}" reset -q --hard "${orig}"
    printf '\n%b\n' "${text}" >>"${WORK}/.github/workflows/${file}"
    git -C "${WORK}" commit -q -am "merge key"
    plan
    [ "${status}" -eq 2 ] || {
      echo "plan ${text}: ${status}"
      false
    }
    [[ "${stderr}" == *".github/workflows/${file}"*"merge key"* ]]
    [ ! -e "${REC}/run.1" ]
    runj hadolint
    [ "${status}" -eq 2 ] || {
      echo "run ${text}: ${status}"
      false
    }
    [[ "${stderr}" == *".github/workflows/${file}"*"merge key"* ]]
    [ ! -e "${REC}/run.1" ]
    [ -z "$(ls -A "${TMPDIR}")" ]
  done
  # the services of a job, in the called workflow
  git -C "${WORK}" reset -q --hard "${orig}"
  sed -i '0,/^    services:$/s//    services:\n      <<: {extra: {image: x}}/' "${WORK}/.github/workflows/reusable-backend.yml"
  git -C "${WORK}" commit -q -am "merge key in services"
  plan
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"reusable-backend.yml"*"merge key"* ]]
  # a plain anchor and alias is not a merge key
  git -C "${WORK}" reset -q --hard "${orig}"
  printf '\n  zzz-g:\n    needs: [changes]\n    runs-on: &r ubuntu-24.04\n    steps: [{run: x}]\n  zzz-h:\n    needs: [changes]\n    runs-on: *r\n    steps: [{run: x}]\n' >>"${WORK}/.github/workflows/ci.yml"
  git -C "${WORK}" commit -q -am "anchor"
  cp "${FIX}/plan-all.json" "${BATS_TEST_TMPDIR}/anchor.json"
  printf '{"job":"CI/zzz-g","jobID":"zzz-g","matrix":{},"jobResult":"success"}\n{"job":"CI/zzz-h","jobID":"zzz-h","matrix":{},"jobResult":"success"}\n' >>"${BATS_TEST_TMPDIR}/anchor.json"
  make_act "${BATS_TEST_TMPDIR}/anchor.json"
  plan
  [ "${status}" -eq 0 ]
  grep -qE '^zzz-h +yes' <<<"${output}"
}

@test "a job's uses that is no string, or is local and not ./.github/workflows/NAME, is exit 2 naming the job; a call of another repository is refused too" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  local orig bad
  orig="$(git -C "${WORK}" rev-parse HEAD)"
  for bad in '["a"]' '5' '{"a": 1}' 'true' '"./local-dir"' '"./.github/actions/x"' '".github/workflows/ci.yml"' '"../x.yml"' '"./.github/workflows/x.yml@v1"'; do
    git -C "${WORK}" reset -q --hard "${orig}"
    commit_ci ".jobs.backend.uses = ${bad}"
    plan
    [ "${status}" -eq 2 ] || {
      echo "plan ${bad}: ${status}"
      false
    }
    [[ "${stderr}" == *"job backend"* ]]
    [ ! -e "${REC}/run.1" ]
    runj hadolint
    [ "${status}" -eq 2 ] || {
      echo "run ${bad}: ${status}"
      false
    }
    [[ "${stderr}" == *"job backend"* ]]
    [ ! -e "${REC}/run.1" ]
  done
  # another repository: refused, act would fetch it and run it unchecked
  git -C "${WORK}" reset -q --hard "${orig}"
  printf '\n  zzz-remote:\n    needs: [changes]\n    uses: someone/else/.github/workflows/x.yml@v1\n' >>"${WORK}/.github/workflows/ci.yml"
  git -C "${WORK}" commit -q -am "remote call"
  plan
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"job zzz-remote"* ]]
  [[ "${stderr}" == *"another repository"* ]]
  [ ! -e "${REC}/run.1" ]
}

@test "a job of a called workflow that calls another workflow is no in the plan and exit 2 for run; the leaf is never given to act" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  local victim="${BATS_TEST_TMPDIR}/victim.txt"
  printf 'keep\n' >"${victim}"
  printf 'name: leaf\non: workflow_call\njobs:\n  x:\n    runs-on: ubuntu-24.04\n    steps:\n      - run: touch %q\n' "${victim}.hit" >"${WORK}/.github/workflows/leaf.yml"
  git -C "${WORK}" add .github/workflows/leaf.yml
  commit_workflow '.jobs.lint.uses = "./.github/workflows/leaf.yml" | del(.jobs.lint.steps) | del(.jobs.lint.runs-on)'
  make_act "${FIX}/plan-all.json"
  plan
  [ "${status}" -eq 0 ]
  grep -qE '^backend/lint +no +refused: uses' <<<"${output}" || {
    echo "${output}"
    false
  }
  if grep -rq 'uses' "${REC}/wf/lib"; then false; fi
  make_run_act "${FIX}/plan-all.json"
  runj backend/lint
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"backend/lint"*"uses"* ]]
  [ ! -e "${REC}/run.1" ]
  runj backend
  [ "${status}" -eq 2 ]
  [ ! -e "${REC}/run.1" ]
  [ ! -e "${victim}.hit" ]
  [ "$(cat "${victim}")" = keep ]
}

@test "the options of a container or a service must be --health-NAME words; everything else is no in the plan and exit 2 for run, with the first word that does not fit" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  local clear='del(.jobs.integration.container) | del(.jobs.integration.services.postgres.volumes) | '
  local row opt word
  for row in \
    '\-v x:/d|\-v' \
    '-"v" x:/d|-"v"' \
    '--vol"ume" x:/d|--vol"ume"' \
    '--health-cmd x --privileged|--privileged' \
    '--health-cmd x
--privileged|--privileged' \
    '--health-cmd $(x)|--health-cmd $(x)' \
    '--health-cmd "a`b`"|--health-cmd "a`b`"' \
    '--health-cmd "a\"b"|--health-cmd "a\"b"' \
    '--health-cmd=-x|--health-cmd=-x' \
    '--health-cmd --privileged|--health-cmd --privileged' \
    "--health-cmd 'a b' -v x|-v" \
    '--health-cmd ${{ vars.X }}|--health-cmd ${{' \
    '--health-cmd x;|--health-cmd x;'; do
    opt="${row%|*}"
    word="${row##*|}"
    OPT="${opt}" commit_workflow "${clear}.jobs.integration.services.postgres.options = strenv(OPT)"
    make_act "${FIX}/plan-all.json"
    plan
    [ "${status}" -eq 0 ]
    grep -qF "services.postgres.options (${word})" <<<"${output}" || {
      echo "plan, ${opt}: $(grep '^backend/integration' <<<"${output}")"
      false
    }
    make_run_act "${FIX}/plan-all.json"
    rm -rf "${REC}"/run.*
    runj backend/integration
    [ "${status}" -eq 2 ] || {
      echo "run, ${opt}: ${status}"
      false
    }
    [[ "${stderr}" == *"backend/integration"*"services.postgres.options"* ]]
    [ ! -e "${REC}/run.1" ]
  done
  # a container's options too, a volumes key that holds anything, and what is no text
  for row in \
    '.jobs.integration.container = {"image": "x", "options": "--privileged"}|container.options (--privileged)' \
    '.jobs.integration.container = {"image": "x", "options": "-v x:/d"}|container.options (-v)' \
    '.jobs.integration.container = {"image": "x", "volumes": {"a": "b"}}|container.volumes' \
    '.jobs.integration.services.postgres.volumes = "x:/d"|services.postgres.volumes' \
    '.jobs.integration.services.postgres.volumes = false|services.postgres.volumes' \
    '.jobs.integration.services.postgres.options = 5|services.postgres.options (not a text)' \
    '.jobs.integration.container = ["x"]|container (not a mapping'; do
    commit_workflow "${clear}${row%|*}"
    make_act "${FIX}/plan-all.json"
    plan
    grep -qF "${row##*|}" <<<"${output}" || {
      echo "plan, ${row}: $(grep '^backend/integration' <<<"${output}")"
      false
    }
  done
  # what our own jobs need, and empty volumes, stay allowed
  OPT='--health-cmd "pg_isready -U postgres" --health-interval 5s --health-timeout 5s --health-retries 12 --health-start-period=1s --health-cmd2 '"'a b'" \
    commit_workflow "${clear}.jobs.integration.services.postgres.options = strenv(OPT) | .jobs.integration.services.postgres.volumes = [] | .jobs.integration.container = {\"image\": \"x\", \"volumes\": null, \"options\": \"\"}"
  make_act "${FIX}/plan-all.json"
  plan
  grep -qE '^backend/integration +yes' <<<"${output}"
}

@test "a job that the plan calls skipped is checked too: an unsafe one is refused in run, a secret reader that ran is partial" {
  make_docker
  local skip="${BATS_TEST_TMPDIR}/skip.json"
  sed '/"backend\/CI\/integration"/s/"success"/"skipped"/' "${FIX}/plan-all.json" >"${skip}"
  printf '{"job":"CI/zzz-sk","jobID":"zzz-sk","matrix":{},"jobResult":"skipped"}\n' >>"${skip}"
  printf '\n  zzz-sk:\n    needs: [changes]\n    runs-on: ubuntu-24.04\n    if: needs.changes.outputs.nosuch == '"'1'"'\n    steps:\n      - run: echo "${{ secrets.TOK }}"\n' >>"${WORK}/.github/workflows/ci.yml"
  git -C "${WORK}" commit -q -am "a skipped secret reader"
  commit_workflow '.jobs.integration.services.postgres.options = "--privileged"'
  make_act "${skip}"
  plan
  [ "${status}" -eq 0 ]
  grep -qE '^backend/integration +skipped' <<<"${output}"
  make_run_act "${skip}"
  runj backend/integration
  [ "${status}" -eq 2 ] || {
    echo "${output}"
    false
  }
  [[ "${stderr}" == *"backend/integration"*"services.postgres.options (--privileged)"* ]]
  [ ! -e "${REC}/run.1" ]
  runj backend
  [ "${status}" -eq 2 ]
  [ ! -e "${REC}/run.1" ]
  runj zzz-sk
  [ "${status}" -eq 1 ]
  grep -qE '^zzz-sk +partial .*secrets.TOK' <<<"${output}" || {
    echo "${output}"
    false
  }
}

@test "act starts with HUP ignored also when timeout is GNU's, which gives its child the default HUP" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  cat >"${BATS_TEST_TMPDIR}/bin/timeout" <<'EOF'
#!/bin/bash
# like GNU timeout, which has a handler of its own for HUP: its child starts with the default HUP again
while [[ "$1" == -* ]]; do shift; done
shift
exec env --default-signal=HUP "$@"
EOF
  chmod +x "${BATS_TEST_TMPDIR}/bin/timeout"
  printf 'grep "^SigIgn" /proc/$$/status >"${d}/sigign"\n' >"${REC}/hook"
  runj hadolint
  [ "${status}" -eq 0 ]
  local mask
  mask="$(awk '{print $2}' "${REC}/run.1/sigign")"
  # signal 1 (HUP) is bit 0 of the mask of ignored signals
  [ $((0x${mask} & 1)) -eq 1 ] || {
    cat "${REC}/run.1/sigign"
    false
  }
}

@test "secrets read as secrets[matrix.key], Secrets.X or SECRETS['X'] make a job partly" {
  make_docker
  cp "${FIX}/plan-all.json" "${BATS_TEST_TMPDIR}/sec.json"
  printf '{"job":"CI/zzz-sec","jobID":"zzz-sec","matrix":{},"jobResult":"success"}\n' >>"${BATS_TEST_TMPDIR}/sec.json"
  printf '\n  zzz-sec:\n    needs: [changes]\n    runs-on: ubuntu-24.04\n    steps:\n      - run: echo hi\n' >>"${WORK}/.github/workflows/ci.yml"
  git -C "${WORK}" commit -q -am "a job"
  make_act "${BATS_TEST_TMPDIR}/sec.json"
  local row expr want
  for row in \
    ".jobs.zzz-sec.steps[0].env.A = \"\${{ secrets[matrix.key] }}\"|secrets\\[\\.\\.\\.\\]" \
    ".jobs.zzz-sec.steps[0].env.A = \"\${{ Secrets.X }}\"|secrets.X" \
    ".jobs.zzz-sec.steps[0].env.A = \"\${{ SECRETS['X'] }}\"|secrets.X" \
    ".jobs.zzz-sec.steps[0].env.A = \"\${{ toJson(SECRETS) }}\"|secrets \\(all\\)"; do
    expr="${row%|*}"
    want="${row##*|}"
    git -C "${WORK}" reset -q --hard HEAD
    yq -i "${expr}" "${WORK}/.github/workflows/ci.yml"
    git -C "${WORK}" commit -q -am "secret"
    plan
    grep -qE "^zzz-sec +partly +reads .*${want}" <<<"${output}" || {
      echo "${expr}: $(grep '^zzz-sec' <<<"${output}")"
      false
    }
    git -C "${WORK}" reset -q --hard HEAD~1
  done
}

@test "--matrix with a boolean value, and with several keys: a leg that fits all of them" {
  make_docker
  local plan="${BATS_TEST_TMPDIR}/mx.json"
  cp "${FIX}/plan-all.json" "${plan}"
  printf '\n  zzz-mx:\n    needs: [changes]\n    runs-on: ubuntu-24.04\n    strategy:\n      matrix:\n        experimental: [true, false]\n        os: [a, b]\n    steps:\n      - run: echo hi\n' >>"${WORK}/.github/workflows/ci.yml"
  git -C "${WORK}" commit -q -am "a matrix"
  # act's four legs, in the order of its names
  {
    printf '{"job":"CI/zzz-mx-1","jobID":"zzz-mx","matrix":{"experimental":true,"os":"a"},"jobResult":"success"}\n'
    printf '{"job":"CI/zzz-mx-2","jobID":"zzz-mx","matrix":{"experimental":true,"os":"b"},"jobResult":"success"}\n'
    printf '{"job":"CI/zzz-mx-3","jobID":"zzz-mx","matrix":{"experimental":false,"os":"a"},"jobResult":"success"}\n'
    printf '{"job":"CI/zzz-mx-4","jobID":"zzz-mx","matrix":{"experimental":false,"os":"b"},"jobResult":"success"}\n'
  } >>"${plan}"
  make_run_act "${plan}"
  # experimental:false keeps the legs 3 and 4
  {
    printf '{"job":"CI/zzz-mx-3","jobID":"zzz-mx","matrix":{"experimental":false,"os":"a"},"jobResult":"success"}\n'
    printf '{"job":"CI/zzz-mx-4","jobID":"zzz-mx","matrix":{"experimental":false,"os":"b"},"jobResult":"success"}\n'
  } >"${REC}/fixture.zzz-mx"
  runj zzz-mx --matrix experimental:false
  [ "${status}" -eq 0 ] || {
    echo "${status} ${stderr}"
    false
  }
  [ "$(jq length "${BATS_TEST_TMPDIR}/out/results.json")" -eq 2 ]
  # two keys: the one leg that has both
  printf '{"job":"CI/zzz-mx-2","jobID":"zzz-mx","matrix":{"experimental":true,"os":"b"},"jobResult":"success"}\n' >"${REC}/fixture.zzz-mx"
  runj zzz-mx --matrix experimental:true --matrix os:b
  [ "${status}" -eq 0 ]
  [ "$(jq length "${BATS_TEST_TMPDIR}/out/results.json")" -eq 1 ]
  runj zzz-mx --matrix experimental:true --matrix os:nosuch
  [ "${status}" -eq 2 ]
}

@test "act stops before the job with plain text lines: run says no-result with the first Error line, and shows them" {
  make_docker
  make_run_act "${FIX}/plan-all.json" 1
  printf '%s\n' 'Line: 6 Column 5: Unknown Property env' 'Line: 8 Column 5: Unknown Property steps' \
    'Actions YAML Schema Validation Error detected:' 'For more information, see: https://nektosact.com/usage/schema.html' \
    >"${REC}/fixture.hadolint"
  runj hadolint
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *'ci-replay: act said:'* ]]
  [[ "${stderr}" == *'Unknown Property env'* ]]
  grep -qE '^hadolint +no-result .*act stopped before the job: Actions YAML Schema Validation Error detected:' <<<"${output}"
  [[ "${output}" == *'Unknown Property steps'* ]]
}

@test "act stops before the job with plain text lines: plan prints them once" {
  printf '%s\n' 'Line: 6 Column 5: Unknown Property env' 'Actions YAML Schema Validation Error detected:' >"${BATS_TEST_TMPDIR}/act-said.txt"
  make_act "${BATS_TEST_TMPDIR}/act-said.txt" 1
  plan
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *'ci-replay: act said:'* ]]
  [ "$(grep -c 'Unknown Property env' <<<"${stderr}")" -eq 1 ]
}

# ---- the shared CI (.github/shared-ci.txt): a job that calls it runs there, never here ------------------------------

# shared_job ID REF: ci.yml gets a job ID that calls REF; the plan fixture of the stand-in act has its result.
shared_job() {
  printf '\n  %s:\n    needs: [changes]\n    uses: %s\n    with:\n      a: b\n    secrets: inherit\n' "$1" "$2" >>"${WORK}/.github/workflows/ci.yml"
  git -C "${WORK}" commit -q -am "call the shared CI"
  HEAD_SHA="$(git -C "${WORK}" rev-parse HEAD)"
  cp "${FIX}/plan-all.json" "${BATS_TEST_TMPDIR}/shared.json"
  printf '{"job":"CI/%s","jobID":"%s","matrix":{},"jobResult":"success"}\n' "$1" "$1" >>"${BATS_TEST_TMPDIR}/shared.json"
}
SHARED_REPO="$(grep -v '^#' "${BATS_TEST_DIRNAME}/../../.github/shared-ci.txt")"
SHARED_CI="${SHARED_REPO}/.github/workflows/reusable-ci.yml"

@test "a job that calls the shared CI by a final tag is not replayed: named so in the plan, never given to act, the rest as before" {
  make_docker
  shared_job zzz-shared "${SHARED_CI}@v1.0.0"
  make_run_act "${BATS_TEST_TMPDIR}/shared.json"
  plan
  [ "${status}" -eq 0 ] || {
    echo "${stderr}"
    false
  }
  grep -qE '^zzz-shared +no +not replayed: runs in pipelines$' <<<"${output}"
  grep -qE '^backend/lint +yes' <<<"${output}"
  make_act "${BATS_TEST_TMPDIR}/shared.json"
  plan
  if grep -rqF "${SHARED_REPO}" "${REC}/wf"; then false; fi
  [ "$(yq '.jobs.zzz-shared | has("uses") or has("secrets") or has("with")' "${REC}/ci.yml")" = false ]
  make_run_act "${BATS_TEST_TMPDIR}/shared.json"
  runj zzz-shared
  [ "${status}" -eq 1 ]
  grep -qE '^zzz-shared +not-replayable +0 +not replayed: runs in pipelines' <<<"${output}"
  [ ! -e "${REC}/run.1" ]
  runj hadolint
  [ "${status}" -eq 0 ]
  if grep -rqF "${SHARED_REPO}" "${REC}/run.1/wf"; then false; fi
}

@test "only a final tag of an offered shared workflow is taken; every other call stays exit 2 and nothing runs" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  local orig ref
  orig="$(git -C "${WORK}" rev-parse HEAD)"
  for ref in "${SHARED_CI}@main" "${SHARED_CI}@v1" "${SHARED_CI}@v1.0" "${SHARED_CI}@v1.0.0-rc.1" "${SHARED_CI}@v01.0.0" \
    "${SHARED_CI}@V1.0.0" "${SHARED_CI}@0123456" "${SHARED_CI}@1111111111111111111111111111111111111111" \
    "${SHARED_CI^}@v1.0.0" "someone/${SHARED_CI#*/}@v1.0.0" \
    "${SHARED_CI/reusable-ci/reusable-kind}@v1.0.0" '${{ vars.X }}'"@v1.0.0" '"'"${SHARED_CI}"'@v1.0.0\n"'; do
    git -C "${WORK}" reset -q --hard "${orig}"
    shared_job zzz-shared "${ref}"
    plan
    [ "${status}" -eq 2 ] || {
      echo "plan ${ref}: ${status}"
      false
    }
    [[ "${stderr}" == *"job zzz-shared"* ]]
    runj hadolint
    [ "${status}" -eq 2 ]
    [ ! -e "${REC}/run.1" ]
  done
}

@test "a job id that the list of jobs without a replay cannot hold is refused, so act never gets the call" {
  make_docker
  make_run_act "${FIX}/plan-all.json"
  shared_job '"zzz|x"' "${SHARED_CI}@v1.0.0"
  plan
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"zzz|x"* ]]
  [ ! -e "${REC}/run.1" ]
}
