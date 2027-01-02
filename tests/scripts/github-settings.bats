#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# github-settings.bats — scripts/github-settings.sh against a stub gh that records argv and stdin.
# No real GitHub API is ever called. GET answers come from files in $STUB_DIR named after the path.
# -----------------------------------------------------------------------------

# shellcheck disable=SC2016,SC2030,SC2031,SC2034,SC2329  # stub bodies are written verbatim; the policies test sets variables the extracted function reads
bats_require_minimum_version 1.5.0

setup() {
  SCRIPT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)/scripts/github-settings.sh"
  B="${BATS_TEST_TMPDIR}/bin"
  mkdir -p "${B}"
  export STUB_DIR="${BATS_TEST_TMPDIR}/state"
  mkdir -p "${STUB_DIR}"
  export LOG="${BATS_TEST_TMPDIR}/gh.log"
  : >"${LOG}"
  cat >"${B}/gh" <<'STUB'
#!/usr/bin/env bash
# One log line per call: argv, then the stdin body (if any) on the next line.
echo "gh $*" >> "$LOG"
args=("$@")
body=""
if [[ "$*" == *"--input -"* ]]; then body="$(cat)"; echo "BODY $body" >> "$LOG"; fi
method=GET
while (($#)); do [[ "$1" == "-X" ]] && method="$2"; shift; done
for path in "${args[@]}"; do [[ "$path" == /* ]] && break; done
path="${path%%\?*}"
# $STUB_DIR/KILL holds a pid: the first change after that sends it TERM (a signal in the middle of --apply).
if [[ "$method" != GET && -f "$STUB_DIR/KILL" ]]; then kill -TERM "$(cat "$STUB_DIR/KILL")"; fi
# $STUB_DIR/FAIL: an ERE tested against "METHOD PATH BODY"; a match is refused with a 422.
fail=""; [[ -f "$STUB_DIR/FAIL" ]] && fail="$(cat "$STUB_DIR/FAIL")"
if [[ -n "$fail" && "$method $path${body:+ $body}" =~ $fail ]]; then
  if [[ -f "$STUB_DIR/FAIL_MSG" ]]; then cat "$STUB_DIR/FAIL_MSG" >&2; else echo "gh: Validation Failed (HTTP 422)" >&2; fi
  exit 1
fi
if [[ "$method" == GET ]]; then
  f="$STUB_DIR/$(tr '/' '_' <<<"$path")"
  if [[ -f "$f" ]]; then cat "$f"
  elif [[ "$path" == /users/* ]]; then echo '{"id":4242,"login":"o","type":"User"}'
  elif [[ "$path" == /user/* ]]; then echo '{"id":7,"login":"alice"}'
  elif [[ "$path" == /apps/github-actions ]]; then echo '{"id":15368,"slug":"github-actions"}'
  elif [[ "$path" == /repos/o/r ]]; then echo '{"private":false,"default_branch":"main"}'
  elif [[ "$path" == */environments/prod ]]; then echo '{"protection_rules":[{"type":"required_reviewers","reviewers":[{"reviewer":{"login":"o"}}]}]}'
  elif [[ "$path" == */actions/runners ]]; then echo '{"total_count":0,"runners":[]}'
  elif [[ "$path" == */variables/* || "$path" == */labels/* || "$path" == */pages ]]; then echo "gh: Not Found (HTTP 404)" >&2; exit 1
  else echo '{}'; fi
fi
STUB
  chmod +x "${B}/gh"
  export PATH="${B}:${PATH}"
  export HOME="${BATS_TEST_TMPDIR}/home"
  export XDG_STATE_HOME="${BATS_TEST_TMPDIR}/xdg"
  mkdir -p "${HOME}"
  VARS="${BATS_TEST_TMPDIR}/vars.env"
  cat >"${VARS}" <<'ENVF'
# comment
RELEASE_APP_ID=12345
DEPLOY_ENABLED=true
SERVICE_NAME=demo
ENV_dev_GCP_DEPLOYER_SA=dev-sa
ENV_prod_GCP_DEPLOYER_SA=prod-sa
ENVF
}

count() { grep -c -- "$1" "${LOG}" || true; }
mutating() { grep -cE '^gh (api )?-X (POST|PUT|PATCH|DELETE)|^gh api -X (POST|PUT|PATCH|DELETE)' "${LOG}" || true; }

@test "--repo is required" {
  run "${SCRIPT}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"--repo"* ]]
}

@test "dry run is the default and makes no call at all" {
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"DRY-RUN POST /repos/o/r/rulesets"* ]]
  [[ "${output}" == *"CI OK"* ]]
  [ ! -s "${LOG}" ]
}

@test "dry run with --diff reads but never mutates" {
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --diff
  [ "${status}" -eq 0 ]
  [ -s "${LOG}" ]
  [ "$(mutating)" -eq 0 ]
}

@test "a plain dry run shows the vars-file's production reviewer id, not a placeholder" {
  echo REVIEWER_USER_ID=77 >>"${VARS}"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}"
  [ "${status}" -eq 0 ]
  [ ! -s "${LOG}" ]
  [[ "${output}" == *'"reviewers":[{"type":"User","id":77}]'* ]]
  [[ "${output}" != *'looked up at --apply'* ]]
}

@test "--apply issues the expected calls" {
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply
  [ "${status}" -eq 0 ]
  grep -q 'gh api -X POST .*/repos/o/r/rulesets' "${LOG}"
  grep -q 'BODY .*"context":"CI OK"' "${LOG}"
  grep -q 'BODY .*"actor_type":"Integration".*"actor_id":12345\|BODY .*"actor_id":12345.*"actor_type":"Integration"' "${LOG}"
  grep -q 'gh api -X PUT .*/repos/o/r/environments/prod' "${LOG}"
  grep -q 'BODY .*"prevent_self_review":false' "${LOG}"
  grep -q 'BODY .*"id":4242' "${LOG}"
  grep -q 'gh api -X POST .*/environments/dev/deployment-branch-policies' "${LOG}"
  grep -q 'BODY {"name":"v\*","type":"tag"}' "${LOG}"
  grep -q 'gh api -X POST .*/repos/o/r/actions/variables' "${LOG}"
  grep -q 'BODY {"name":"GCP_DEPLOYER_SA","value":"prod-sa"}' "${LOG}"
  grep -q 'gh api -X PUT .*/actions/permissions/workflow' "${LOG}"
  grep -q 'BODY .*"secret_scanning_push_protection"' "${LOG}"
  [ "$(count '"is_template"')" -eq 0 ]
}

@test "--template is opt-in" {
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply --template
  [ "${status}" -eq 0 ]
  grep -q 'BODY {"is_template":true}' "${LOG}"
}

@test "the rulesets, Actions policy and environments carry the designed bodies" {
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply
  [ "${status}" -eq 0 ]
  main="$(grep '^BODY {"name":"main"' "${LOG}")"
  [[ "${main}" == *'"bypass_actors":[]'* ]] # no bypass: the admin merges only with the check green
  [[ "${main}" != *'RepositoryRole'* ]]
  [[ "${main}" == *'"required_approving_review_count":0'* ]]
  [[ "${main}" == *'{"type":"non_fast_forward"}'* ]]
  [[ "${main}" == *'{"type":"deletion"}'* ]]
  [[ "${main}" == *'"required_status_checks":[{"context":"CI OK","integration_id":15368}]'* ]]
  [[ "${main}" != *'"bypass_mode":"always"'* ]]
  tag="$(grep '^BODY {"name":"release-tags"' "${LOG}")"
  [[ "${tag}" == *'"refs/tags/v*"'* && "${tag}" == *'{"type":"creation"}'* && "${tag}" == *'{"type":"update"}'* ]]
  grep -q 'BODY {"enabled":true,"allowed_actions":"selected","sha_pinning_required":true}' "${LOG}"
  grep -q 'BODY {"github_owned_allowed":false,"verified_allowed":false,"patterns_allowed":\[' "${LOG}"
  grep -q 'BODY {"default_workflow_permissions":"read","can_approve_pull_request_reviews":false}' "${LOG}"
  grep -q 'BODY {"approval_policy":"all_external_contributors"}' "${LOG}"
  grep -q 'environments/qa/deployment-branch-policies' "${LOG}"
  grep -q 'BODY {"name":"main","type":"branch"}' "${LOG}"
  grep -q 'environments/release/deployment-branch-policies' "${LOG}"
  [ "$(grep -c 'environments/release/deployment-branch-policies' "${LOG}")" -ge 2 ] # the GET and one POST
}

@test "apply saves what it overwrites outside the repo, and says where" {
  applied_state
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"${XDG_STATE_HOME}/github-settings-backups"* ]]
  [ -n "$(find "${XDG_STATE_HOME}/github-settings-backups" -name '*rulesets_7.json')" ]
}

@test "a backup directory inside the repo is refused" {
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply --backup-dir "${BATS_TEST_DIRNAME}/b"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"outside the repository"* ]]
}

@test "a vars-file inside the repo is refused" {
  cp "${VARS}" "${BATS_TEST_DIRNAME}/../../.vars-test.env"
  run "${SCRIPT}" --repo o/r --vars-file "${BATS_TEST_DIRNAME}/../../.vars-test.env"
  rm -f "${BATS_TEST_DIRNAME}/../../.vars-test.env"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"outside the repository"* ]]
}

@test "the ids must be numbers" {
  echo 'REVIEWER_USER_ID=abc' >>"${VARS}"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"REVIEWER_USER_ID must be a number"* ]]
}

@test "the reviewer is resolved and printed; an organisation owner needs REVIEWER_USER_ID" {
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --diff
  [[ "${output}" == *"prod reviewer: o (id 4242)"* ]]
  echo '{"id":1,"login":"o","type":"Organization"}' >"${STUB_DIR}/_users_o"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"REVIEWER_USER_ID"* ]]
  [ "$(mutating)" -eq 0 ]
  echo 'REVIEWER_USER_ID=7' >>"${VARS}"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"prod reviewer: alice (id 7)"* ]]
}

@test "self-hosted runners fail --apply and warn otherwise" {
  echo '{"total_count":2,"runners":[]}' >"${STUB_DIR}/_repos_o_r_actions_runners"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --diff
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"self-hosted runner"* ]]
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply
  [ "${status}" -ne 0 ]
  [ "$(mutating)" -eq 0 ]
}

@test "a GET error other than 404 fails the run" {
  echo '^GET /repos/o/r/rulesets' >"${STUB_DIR}/FAIL"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"GET /repos/o/r/rulesets"* ]]
}

@test "refused immutable releases and fork approval are skipped, summarised, and exit 3" {
  echo 'PUT /repos/o/r/(immutable-releases|actions/permissions/fork-pr-contributor-approval)' >"${STUB_DIR}/FAIL"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply
  [ "${status}" -eq 3 ]
  [[ "${output}" == *"SKIPPED (2)"* ]]
  [[ "${output}" == *"immutable releases"* && "${output}" == *"fork pull request approval"* ]]
  grep -q 'rulesets' "${LOG}"
}

@test "a 422 on sha_pinning_required retries without it, then reports it" {
  echo 'PUT /repos/o/r/actions/permissions .*sha_pinning_required' >"${STUB_DIR}/FAIL"
  echo '{"sha_pinning_required":false}' >"${STUB_DIR}/_repos_o_r_actions_permissions"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply
  [ "${status}" -eq 3 ]
  [[ "${output}" == *"sha_pinning_required was refused"* ]]
  [[ "${output}" == *"sha_pinning_required is now: false"* ]]
  grep -q 'BODY {"enabled":true,"allowed_actions":"selected"}' "${LOG}"
}

@test "a 422 on the production reviewers degrades to a skip on a private repo" {
  echo '{"private":true,"default_branch":"main"}' >"${STUB_DIR}/_repos_o_r"
  echo 'PUT /repos/o/r/environments/prod .*reviewers' >"${STUB_DIR}/FAIL"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply
  [ "${status}" -eq 3 ]
  [[ "${output}" == *"required reviewers on prod"* ]]
}

@test "a 422 on the production reviewers is an error on a public repo" {
  echo 'PUT /repos/o/r/environments/prod .*reviewers' >"${STUB_DIR}/FAIL"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply
  [ "${status}" -eq 1 ]
  [ "$(count '"reviewers"')" -eq 1 ]
}

@test "a 5xx on the production reviewers never falls back to a reviewer-less PUT" {
  echo '{"private":true,"default_branch":"main"}' >"${STUB_DIR}/_repos_o_r"
  echo "gh: Server Error (HTTP 502)" >"${STUB_DIR}/FAIL_MSG"
  echo 'PUT /repos/o/r/environments/prod .*reviewers' >"${STUB_DIR}/FAIL"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply
  [ "${status}" -eq 1 ]
  [ "$(count 'gh api -X PUT .*environments/prod')" -eq 1 ] # the one PUT, with reviewers
  [ "$(count 'gh api -X [A-Z]* .*environments/release')" -eq 0 ]
}

@test "the reviewers are read back and printed" {
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"prod reviewers: o"* ]]
}

@test "no reviewers on read-back: an error on a public repo, a skip on a private one" {
  echo '{"protection_rules":[]}' >"${STUB_DIR}/_repos_o_r_environments_prod"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"no required reviewers"* ]]
  echo '{"private":true,"default_branch":"main"}' >"${STUB_DIR}/_repos_o_r"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply
  [ "${status}" -eq 3 ]
  [[ "${output}" == *"SKIPPED"*"no required reviewers"* ]]
}

@test "only HTTP 404 means not found; another 404 mention is an error" {
  echo '^GET /repos/o/r/rulesets' >"${STUB_DIR}/FAIL"
  echo "gh: Server Error (HTTP 500): upstream said 404 somewhere" >"${STUB_DIR}/FAIL_MSG"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply
  [ "${status}" -eq 1 ]
  echo "gh: Not Found (HTTP 404)" >"${STUB_DIR}/FAIL_MSG"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply
  [ "${status}" -eq 0 ]
}

@test "REQUIRED_CHECK_APP_ID in the vars-file is used, validated, and overridden by the flag" {
  echo '{"check_runs":[{"app":{"id":99,"slug":"other-app"}}]}' >"${STUB_DIR}/_repos_o_r_commits_main_check-runs"
  echo 'REQUIRED_CHECK_APP_ID=99' >>"${VARS}"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply
  [ "${status}" -eq 0 ]
  grep -q '"integration_id":99' "${LOG}"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply --actions-app-id 15368
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"other-app"* ]]
  sed -i.bak 's/REQUIRED_CHECK_APP_ID=99/REQUIRED_CHECK_APP_ID=abc/' "${VARS}"
  : >"${LOG}"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"REQUIRED_CHECK_APP_ID must be a number"* ]]
  [ ! -s "${LOG}" ]
}

@test "a different app behind CI OK refuses --apply with no change; --diff warns" {
  echo '{"check_runs":[{"app":{"id":99,"slug":"other-app"}}]}' >"${STUB_DIR}/_repos_o_r_commits_main_check-runs"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"other-app"* ]]
  [ "$(mutating)" -eq 0 ]
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --diff
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"WARNING"*"other-app"* ]]
}

@test "the required check and its app are printed; --actions-app-id overrides" {
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --diff
  [[ "${output}" == *"CI OK: pinned app id 15368; resolved github-actions (id 15368)"* ]]
  echo '{"check_runs":[{"app":{"id":99,"slug":"other-app"}}]}' >"${STUB_DIR}/_repos_o_r_commits_main_check-runs"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply --actions-app-id 99
  [ "${status}" -eq 0 ]
  grep -q '"integration_id":99' "${LOG}"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --actions-app-id x
  [ "${status}" -ne 0 ]
}

@test "nothing resolvable behind CI OK refuses --apply" {
  echo '{}' >"${STUB_DIR}/_apps_github-actions"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"could not resolve"* ]]
  [ "$(mutating)" -eq 0 ]
}

@test "a failed backup read stops the run before the PUT" {
  echo '^GET /repos/o/r/actions/permissions$' >"${STUB_DIR}/FAIL"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply
  [ "${status}" -eq 1 ]
  [ "$(mutating)" -eq 0 ]
}

@test "a failed variable read is not treated as missing" {
  echo '^GET .*/variables/SERVICE_NAME' >"${STUB_DIR}/FAIL"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply
  [ "${status}" -eq 1 ]
  [ "$(count 'gh api -X POST .*/variables')" -eq 0 ]
  [ "$(count 'gh api -X PATCH .*/variables')" -eq 0 ]
  [ "$(count '"name":"SERVICE_NAME"')" -eq 0 ]
}

@test "selected-actions is backed up only while allowed_actions is selected" {
  echo '{"allowed_actions":"all"}' >"${STUB_DIR}/_repos_o_r_actions_permissions"
  echo 'GET /repos/o/r/actions/permissions/selected-actions' >"${STUB_DIR}/FAIL"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply
  [ "${status}" -eq 0 ]
  echo '{"allowed_actions":"selected"}' >"${STUB_DIR}/_repos_o_r_actions_permissions"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply
  [ "${status}" -eq 1 ]
}

@test "each environment gets exactly its deployment rules" {
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply
  [ "${status}" -eq 0 ]
  rules() { # env: the bodies sent right after a POST to that environment's policies
    grep -A1 "^gh api -X POST .*/environments/$1/deployment-branch-policies" "${LOG}" | grep '^BODY' | LC_ALL=C sort
  }
  [ "$(rules release)" = 'BODY {"name":"main","type":"branch"}' ]
  [ "$(rules github-pages)" = 'BODY {"name":"main","type":"branch"}' ]
  grep -qE 'gh api -X PUT .*/repos/o/r/environments/github-pages( |$)' "${LOG}"
  [ "$(rules prod)" = 'BODY {"name":"v*","type":"tag"}' ]
  want="$(printf '%s\n' 'BODY {"name":"main","type":"branch"}' 'BODY {"name":"v*","type":"tag"}' | sort)"
  [ "$(rules qa)" = "${want}" ]
  [ "$(rules dev)" = "${want}" ]
}

@test "environments and stale rules are backed up before they are overwritten or deleted" {
  applied_state
  echo '{"protection_rules":[{"type":"required_reviewers","reviewers":[{"reviewer":{"login":"o"}}]}]}' >"${STUB_DIR}/_repos_o_r_environments_prod"
  echo '{"branch_policies":[{"id":2,"name":"v*","type":"tag"},{"id":9,"name":"v*","type":"branch"}]}' \
    >"${STUB_DIR}/_repos_o_r_environments_prod_deployment-branch-policies"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply
  [ "${status}" -eq 0 ]
  [ -n "$(find "${XDG_STATE_HOME}/github-settings-backups" -name 'repos_o_r_environments_prod.json')" ]
  [ -n "$(find "${XDG_STATE_HOME}/github-settings-backups" -name '*prod_deployment-branch-policies.json')" ]
}

applied_state() {
  echo '[{"id":7,"name":"main"},{"id":8,"name":"release-tags"}]' >"${STUB_DIR}/_repos_o_r_rulesets"
  echo '{"id":7}' >"${STUB_DIR}/_repos_o_r_rulesets_7"
  echo '{"name":"breaking-change"}' >"${STUB_DIR}/_repos_o_r_labels_breaking-change"
  echo '{"build_type":"workflow"}' >"${STUB_DIR}/_repos_o_r_pages"
  for v in DEPLOY_ENABLED SERVICE_NAME RELEASE_APP_ID; do echo "{\"name\":\"${v}\"}" >"${STUB_DIR}/_repos_o_r_actions_variables_${v}"; done
  echo '{"name":"GCP_DEPLOYER_SA"}' >"${STUB_DIR}/_repos_o_r_environments_dev_variables_GCP_DEPLOYER_SA"
  echo '{"name":"GCP_DEPLOYER_SA"}' >"${STUB_DIR}/_repos_o_r_environments_prod_variables_GCP_DEPLOYER_SA"
  for e in dev qa prod release github-pages; do
    case "${e}" in
      dev | qa) p='[{"id":1,"name":"main","type":"branch"},{"id":2,"name":"v*","type":"tag"}]' ;;
      prod) p='[{"id":2,"name":"v*","type":"tag"}]' ;;
      release | github-pages) p='[{"id":1,"name":"main","type":"branch"}]' ;;
    esac
    echo "{\"branch_policies\":${p}}" >"${STUB_DIR}/_repos_o_r_environments_${e}_deployment-branch-policies"
  done
}

@test "a second apply against the applied state updates in place and creates or deletes nothing" {
  applied_state
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply
  [ "${status}" -eq 0 ]
  grep -q 'gh api -X PUT .*/rulesets/7' "${LOG}"
  grep -q 'gh api -X PUT .*/rulesets/8' "${LOG}"
  grep -q 'gh api -X PATCH .*/actions/variables/SERVICE_NAME' "${LOG}"
  grep -q 'gh api -X PATCH .*/environments/dev/variables/GCP_DEPLOYER_SA' "${LOG}"
  grep -q 'gh api -X PATCH .*/repos/o/r/labels/breaking-change' "${LOG}"
  [ "$(count 'gh api -X POST')" -eq 0 ]
  [ "$(count 'gh api -X DELETE')" -eq 0 ]
}

@test "stale deployment rules are deleted, and shown as DRY-RUN DELETE under --diff" {
  applied_state
  echo '{"branch_policies":[{"id":2,"name":"v*","type":"tag"},{"id":9,"name":"v*","type":"branch"},{"id":10,"name":"*","type":"branch"}]}' \
    >"${STUB_DIR}/_repos_o_r_environments_prod_deployment-branch-policies"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --diff
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"DRY-RUN DELETE /repos/o/r/environments/prod/deployment-branch-policies/9"* ]]
  [[ "${output}" == *"DRY-RUN DELETE /repos/o/r/environments/prod/deployment-branch-policies/10"* ]]
  [[ "${output}" != *"deployment-branch-policies/2"* ]]
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply
  grep -q 'gh api -X DELETE .*/prod/deployment-branch-policies/9' "${LOG}"
  grep -q 'gh api -X DELETE .*/prod/deployment-branch-policies/10' "${LOG}"
}

@test "the allowlist is derived from the workflows' uses lines" {
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *'"actions/checkout@*"'* ]]
  [[ "${output}" == *'"github/codeql-action@*"'* ]]
  [[ "${output}" == *'"github/codeql-action/init@*"'* ]]
  [[ "${output}" == *'"actions/cache/restore@*"'* ]]
  [[ "${output}" != *'"./.github'* ]]
  [[ "${output}" != *'pragent'* ]] # the review step is a run: step (docker run, pinned by digest), not an allowlisted action
}

@test "--print-allowlist lists the derived and the nested patterns, one per line, with no API call" {
  run "${SCRIPT}" --print-allowlist
  [ "${status}" -eq 0 ]
  [[ "${output}" == *$'actions/attest@*\n'* ]]
  [[ "${output}" == *$'actions/checkout@*\n'* ]]
  [[ "${output}" == *$'github/codeql-action/init@*\n'* ]]
  [[ "${output}" != *'"'* ]]
  [ -z "$(printf '%s\n' "${output}" | sort | uniq -d)" ]
  [ ! -s "${LOG}" ]
}

# tree USES: a copy of the script with one workflow whose job has this `uses:`, and a list of the shared CI's actions.
tree() {
  C="${BATS_TEST_TMPDIR}/tree"
  mkdir -p "${C}/scripts" "${C}/.github/workflows"
  cp "${SCRIPT}" "${C}/scripts/"
  cp -R "$(dirname "${SCRIPT}")/lib" "${C}/scripts/lib"
  cp "$(dirname "${SCRIPT}")/../.github/shared-ci.txt" "${C}/.github/"
  SHARED_REPO="$(grep -v '^#' "${C}/.github/shared-ci.txt")"
  printf 'jobs:\n  a:\n    uses: %s\n' "$1" >"${C}/.github/workflows/w.yml"
  printf '# a comment@*\nacme/shared/.github/actions/inner@*\n\nacme/third@*\n' >"${C}/.github/allowed-actions.txt"
}

@test "--print-allowlist adds .github/allowed-actions.txt when a workflow calls a shared one by commit" {
  tree "acme/shared/.github/workflows/ci.yml@$(printf '1%.0s' {1..40}) # v1.0.0"
  run "${C}/scripts/github-settings.sh" --print-allowlist
  [ "${status}" -eq 0 ]
  [ "${output}" = "$(printf '%s@*\n' acme/shared acme/shared/.github/actions/inner acme/shared/.github/workflows/ci.yml \
    acme/third actions/attest)" ]
}

@test "--print-allowlist adds .github/allowed-actions.txt when the shared CI is called by a final tag" {
  local shared
  shared="$(grep -v '^#' "$(dirname "${SCRIPT}")/../.github/shared-ci.txt")"
  tree "${shared}/.github/workflows/reusable-ci.yml@v1.0.0"
  run "${C}/scripts/github-settings.sh" --print-allowlist
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"acme/shared/.github/actions/inner@*"* && "${output}" == *"reusable-ci.yml@*"* ]]
}

@test "--print-allowlist leaves the file out for any other workflow by tag" {
  local ref shared
  shared="$(grep -v '^#' "$(dirname "${SCRIPT}")/../.github/shared-ci.txt")/.github/workflows/reusable-ci.yml"
  for ref in acme/shared/.github/workflows/ci.yml@v1.0.0 "${shared}@v1" \
    "${shared}@main" \
    "${shared}@v1.0.0-rc.1"; do
    rm -rf "${BATS_TEST_TMPDIR}/tree"
    tree "${ref}"
    run "${C}/scripts/github-settings.sh" --print-allowlist
    [ "${status}" -eq 0 ]
    [[ "${output}" != *"acme/third"* ]] || {
      echo "${ref}: ${output}"
      false
    }
  done
}

@test "--print-allowlist leaves .github/allowed-actions.txt out without a call of a shared workflow" {
  tree './.github/workflows/local.yml'
  run "${C}/scripts/github-settings.sh" --print-allowlist
  [ "${status}" -eq 0 ]
  [ "${output}" = 'actions/attest@*' ]
}

@test "--print-allowlist still refuses an unknown flag" {
  run "${SCRIPT}" --print-allowlist --bogus
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"unknown argument: --bogus"* ]]
}

@test "the selected-actions payload holds the nested actions" {
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *'"actions/attest@*"'* ]]
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply
  grep -q 'BODY {"github_owned_allowed":false.*"actions/attest@\*"' "${LOG}"
}

@test "secrets are never set and are listed for the owner" {
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply
  [ "${status}" -eq 0 ]
  [ "$(count '/secrets')" -eq 0 ]
  [[ "${output}" == *"RELEASE_APP_PRIVATE_KEY"* ]]
  [[ "${output}" == *"ai-review"*"ANTHROPIC_KEY"* ]]
}

@test "private vulnerability reporting is turned on, and PR_AGENT_ENABLED is a repository variable" {
  echo 'PR_AGENT_ENABLED=true' >>"${VARS}"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply
  [ "${status}" -eq 0 ]
  grep -q 'gh api -X PUT .*/repos/o/r/private-vulnerability-reporting' "${LOG}"
  grep -q 'BODY {"name":"PR_AGENT_ENABLED","value":"true"}' "${LOG}"
}

@test "a missing RELEASE_APP_ID blocks --apply, before any change" {
  grep -v RELEASE_APP_ID "${VARS}" >"${VARS}.new"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}.new" --apply
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"RELEASE_APP_ID"* ]]
  [ "$(mutating)" -eq 0 ]
}

@test "the vars-file refuses lines that are not NAME=value" {
  echo 'not a var line' >>"${VARS}"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"not NAME=value"* ]]
}

@test "the vars-file still takes ACTIONS_APP_ID, with one warning to use REQUIRED_CHECK_APP_ID" {
  echo '{"check_runs":[{"app":{"id":99,"slug":"other-app"}}]}' >"${STUB_DIR}/_repos_o_r_commits_main_check-runs"
  echo 'ACTIONS_APP_ID=99' >>"${VARS}"
  run --separate-stderr "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply
  [ "${status}" -eq 0 ]
  grep -q '"integration_id":99' "${LOG}"
  [ "$(grep -c '⚠ ACTIONS_APP_ID is deprecated and goes at the next minor release: use REQUIRED_CHECK_APP_ID' <<<"${stderr}")" -eq 1 ]
}

@test "with both ACTIONS_APP_ID and REQUIRED_CHECK_APP_ID in the vars-file, the new key wins" {
  echo '{"check_runs":[{"app":{"id":99,"slug":"other-app"}}]}' >"${STUB_DIR}/_repos_o_r_commits_main_check-runs"
  printf 'ACTIONS_APP_ID=15368\nREQUIRED_CHECK_APP_ID=99\n' >>"${VARS}"
  run --separate-stderr "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply
  [ "${status}" -eq 0 ]
  grep -q '"integration_id":99' "${LOG}"
}

@test "the vars-file still takes HELM_TIMEOUT, with one warning to use DEPLOY_TIMEOUT" {
  echo 'HELM_TIMEOUT=7m' >>"${VARS}"
  run --separate-stderr "${SCRIPT}" --repo o/r --vars-file "${VARS}"
  [ "${status}" -eq 0 ]
  [ "$(grep -c '⚠ HELM_TIMEOUT is deprecated and goes at the next minor release: use DEPLOY_TIMEOUT' <<<"${stderr}")" -eq 1 ]
}

@test "the vars-file refuses unknown names" {
  echo 'EVIL=1' >>"${VARS}"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"unknown variable EVIL"* ]]
}

@test "the repository security step turns on Dependabot alerts and security updates" {
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"DRY-RUN PUT /repos/o/r/vulnerability-alerts"* ]]
  [[ "${output}" == *"DRY-RUN PUT /repos/o/r/automated-security-fixes"* ]]
}

@test "merges are squash-only, with the pull request title as the commit title" {
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *'{"allow_squash_merge":true,"allow_merge_commit":false,"allow_rebase_merge":false,"squash_merge_commit_title":"PR_TITLE","squash_merge_commit_message":"PR_BODY","allow_auto_merge":true,"allow_update_branch":true}'* ]]
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply
  [ "${status}" -eq 0 ]
  grep -q 'BODY {"allow_squash_merge":true,"allow_merge_commit":false,"allow_rebase_merge":false,"squash_merge_commit_title":"PR_TITLE","squash_merge_commit_message":"PR_BODY","allow_auto_merge":true,"allow_update_branch":true}' "${LOG}"
}

@test "refused Dependabot settings are skipped, summarised, and exit 3" {
  echo 'PUT /repos/o/r/(vulnerability-alerts|automated-security-fixes)' >"${STUB_DIR}/FAIL"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply
  [ "${status}" -eq 3 ]
  [[ "${output}" == *"Dependabot alerts"* && "${output}" == *"Dependabot security updates"* ]]
}

@test "the breaking-change label is created when missing, in dry run (with --diff) and under --apply" {
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --diff
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"DRY-RUN POST /repos/o/r/labels"* ]]
  [[ "${output}" == *'"name":"breaking-change"'* ]]
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply
  grep -q 'gh api -X POST .*/repos/o/r/labels' "${LOG}"
  grep -q 'BODY {"name":"breaking-change"' "${LOG}"
}

@test "an existing breaking-change label is updated in place, never duplicated" {
  echo '{"name":"breaking-change"}' >"${STUB_DIR}/_repos_o_r_labels_breaking-change"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply
  [ "${status}" -eq 0 ]
  grep -q 'gh api -X PATCH .*/repos/o/r/labels/breaking-change' "${LOG}"
  [ "$(count 'gh api -X POST .*/repos/o/r/labels')" -eq 0 ]
}

@test "GitHub Pages is enabled with Source: GitHub Actions, in dry run and under --apply" {
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *'DRY-RUN POST /repos/o/r/pages'*'{"build_type":"workflow"}'* ]]
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply
  [ "${status}" -eq 0 ]
  grep -q 'gh api -X POST .*/repos/o/r/pages' "${LOG}"
  grep -q 'BODY {"build_type":"workflow"}' "${LOG}"
}

@test "Pages that builds from a branch is left as it is, with a skip that says how to switch; Actions-built Pages is left alone" {
  echo '{"build_type":"legacy"}' >"${STUB_DIR}/_repos_o_r_pages"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply
  [ "${status}" -eq 3 ]
  [ "$(count 'gh api -X [A-Z]* .*/repos/o/r/pages')" -eq 0 ]
  [[ "${output}" == *"GitHub Pages builds from a branch (build_type legacy), left as it is"* ]]
  [[ "${output}" == *"Source to GitHub Actions"* ]]
  : >"${LOG}"
  echo '{"build_type":"workflow"}' >"${STUB_DIR}/_repos_o_r_pages"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply
  [ "${status}" -eq 0 ]
  [ "$(count 'gh api -X [A-Z]* .*/repos/o/r/pages')" -eq 0 ]
}

@test "a refused Pages site is skipped, summarised, and exits 3" {
  echo '^POST /repos/o/r/pages' >"${STUB_DIR}/FAIL"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply
  [ "${status}" -eq 3 ]
  [[ "${output}" == *"GitHub Pages (POST /repos/o/r/pages)"* ]]
}

@test "production in its own project: the five cluster values are planned on production only, beside the repository ones" {
  cat >>"${VARS}" <<'ENVF'
GCP_PROJECT_ID=np-project
GKE_CLUSTER=apps-dev
GKE_LOCATION=europe-west1
ENV_prod_GCP_PROJECT_ID=prod-project
ENV_prod_GKE_CLUSTER=apps-prod
ENV_prod_GKE_LOCATION=europe-west3
ENV_prod_GCP_WIF_PROVIDER=prod-provider
ENV_dev_GCP_WIF_PROVIDER=np-provider
ENVF
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}"
  [ "${status}" -eq 0 ]
  for pair in GCP_PROJECT_ID=np-project GKE_CLUSTER=apps-dev GKE_LOCATION=europe-west1; do
    [[ "${output}" == *"DRY-RUN POST /repos/o/r/actions/variables"$'\n''{"name":"'"${pair%%=*}"'","value":"***"}'* ]]
  done
  for pair in GCP_PROJECT_ID=prod-project GKE_CLUSTER=apps-prod GKE_LOCATION=europe-west3 GCP_WIF_PROVIDER=prod-provider GCP_DEPLOYER_SA=prod-sa; do
    [[ "${output}" == *"DRY-RUN POST /repos/o/r/environments/prod/variables"$'\n''{"name":"'"${pair%%=*}"'","value":"***"}'* ]]
  done
  # dev and qa get none of the production values, and qa gets no cluster variable at all
  [[ "${output}" != *"environments/dev/variables"$'\n''{"name":"GKE_CLUSTER"'* ]]
  [[ "${output}" != *"environments/qa/variables"* ]]
  [[ "${output}" != *"prod-project"*"environments/dev/variables"* ]]
}

@test "a dry run prints the variable names and ***, never their values, on stdout, stderr or in the step summary (SENTINEL)" {
  export GITHUB_STEP_SUMMARY="${BATS_TEST_TMPDIR}/summary"
  printf 'ENV_dev_GCP_WIF_PROVIDER=quartz-provider-value\nGKE_CLUSTER=zephyr-cluster-value\n' >>"${VARS}"
  echo '{"name":"SERVICE_NAME","value":"olden-previous-value"}' >"${STUB_DIR}/_repos_o_r_actions_variables_SERVICE_NAME"
  run --separate-stderr "${SCRIPT}" --repo o/r --vars-file "${VARS}" --dry-run
  [ "${status}" -eq 0 ]
  [[ "${output}${stderr}$(cat "${GITHUB_STEP_SUMMARY}" 2>/dev/null)" != *"quartz-provider-value"* ]]
  [[ "${output}${stderr}" != *"zephyr-cluster-value"* ]]
  [[ "${output}" == *"DRY-RUN POST /repos/o/r/actions/variables"$'\n''{"name":"GKE_CLUSTER","value":"***"}'* ]]
  [[ "${output}" == *"DRY-RUN POST /repos/o/r/environments/dev/variables"$'\n''{"name":"GCP_WIF_PROVIDER","value":"***"}'* ]]
  run --separate-stderr "${SCRIPT}" --repo o/r --vars-file "${VARS}" --dry-run --diff
  [ "${status}" -eq 0 ]
  [[ "${output}${stderr}$(cat "${GITHUB_STEP_SUMMARY}" 2>/dev/null)" != *"quartz-provider-value"* ]]
  [[ "${output}${stderr}" != *"zephyr-cluster-value"* && "${output}${stderr}" != *"olden-previous-value"* ]]
  [[ "${output}" == *"DRY-RUN PATCH /repos/o/r/actions/variables/SERVICE_NAME"$'\n''{"name":"SERVICE_NAME","value":"***"}'* ]]
}

@test "an unknown argument with = prints only the part before it; a variable's value reaches jq on stdin, not in its arguments (SENTINEL)" {
  run --separate-stderr "${SCRIPT}" --repo o/r --zephyr-flag=quartz-value
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"unknown argument: --zephyr-flag"* && "${stderr}" != *quartz-value* ]]
  real_jq="$(command -v jq)"
  printf '#!/usr/bin/env bash\necho "$*" >> "$STUB_DIR/jq-argv"\nexec %s "$@"\n' "${real_jq}" >"${B}/jq"
  chmod +x "${B}/jq"
  printf 'GKE_CLUSTER=zephyr-cluster-value\n' >>"${VARS}"
  run --separate-stderr "${SCRIPT}" --repo o/r --vars-file "${VARS}"
  [ "${status}" -eq 0 ]
  [ -s "${STUB_DIR}/jq-argv" ]
  run ! grep -q "zephyr-cluster-value" "${STUB_DIR}/jq-argv"
}

@test "EDGE_API_HOST is set per environment from the vars-file" {
  printf 'ENV_prod_EDGE_API_HOST=api\nENV_dev_EDGE_API_HOST=true\n' >>"${VARS}"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"DRY-RUN POST /repos/o/r/environments/prod/variables"$'\n''{"name":"EDGE_API_HOST","value":"***"}'* ]]
  [[ "${output}" == *"DRY-RUN POST /repos/o/r/environments/dev/variables"$'\n''{"name":"EDGE_API_HOST","value":"***"}'* ]]
}

@test "the six deploy settings are environment variables, set from the vars-file" {
  printf 'ENV_dev_EDGE_MODE=tunnel\nENV_dev_TRUSTED_PROXY_CIDRS=10.0.0.0/8\nENV_qa_TRUST_CF_CONNECTING_IP=false\nENV_prod_SECRET_STORE_NAME=store-prod\nENV_dev_SECRET_STORE_KEY_TEMPLATE=svc/dev/{key}\nENV_dev_SECRET_STORE_PROPERTY=value\n' >>"${VARS}"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"DRY-RUN POST /repos/o/r/environments/dev/variables"$'\n''{"name":"EDGE_MODE","value":"***"}'* ]]
  [[ "${output}" == *"DRY-RUN POST /repos/o/r/environments/dev/variables"$'\n''{"name":"TRUSTED_PROXY_CIDRS","value":"***"}'* ]]
  [[ "${output}" == *"DRY-RUN POST /repos/o/r/environments/qa/variables"$'\n''{"name":"TRUST_CF_CONNECTING_IP","value":"***"}'* ]]
  [[ "${output}" == *"DRY-RUN POST /repos/o/r/environments/prod/variables"$'\n''{"name":"SECRET_STORE_NAME","value":"***"}'* ]]
  [[ "${output}" == *"DRY-RUN POST /repos/o/r/environments/dev/variables"$'\n''{"name":"SECRET_STORE_KEY_TEMPLATE","value":"***"}'* ]]
  [[ "${output}" == *"DRY-RUN POST /repos/o/r/environments/dev/variables"$'\n''{"name":"SECRET_STORE_PROPERTY","value":"***"}'* ]]
}

@test "the printed secrets list names the identifying values that can be secrets instead" {
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}"
  [ "${status}" -eq 0 ]
  for n in GCP_WIF_PROVIDER GCP_DEPLOYER_SA GCP_PROJECT_ID GKE_CLUSTER GKE_LOCATION EDGE_DOMAIN TRUSTED_PROXY_CIDRS DRIFT_WIF_PROVIDER DRIFT_SA PREVIEW_DOMAIN; do
    [[ "${output}" == *"${n}"* ]]
  done
}

@test "an unknown ENV_prod_ name is refused" {
  echo 'ENV_prod_GKE_CLUSTR=apps-prod' >>"${VARS}"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"unknown environment variable ENV_prod_GKE_CLUSTR"* ]]
}

@test "--apply refuses a repository with SETTINGS_AS_CODE=true, before any write" {
  echo '{"name":"SETTINGS_AS_CODE","value":"true"}' >"${STUB_DIR}/_repos_o_r_actions_variables_SETTINGS_AS_CODE"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply
  [ "${status}" -eq 3 ]
  [[ "${output}" == *"SETTINGS_AS_CODE=true"* ]]
  [ "$(mutating)" -eq 0 ]
}

@test "--apply refuses SETTINGS_AS_CODE=TRUE too" {
  echo '{"name":"SETTINGS_AS_CODE","value":"TRUE"}' >"${STUB_DIR}/_repos_o_r_actions_variables_SETTINGS_AS_CODE"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply
  [ "${status}" -eq 3 ]
  [[ "${output}" == *"SETTINGS_AS_CODE=true"* ]]
  [ "$(mutating)" -eq 0 ]
}

@test "--apply goes on when SETTINGS_AS_CODE is not set (404)" {
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply
  [ "${status}" -eq 0 ]
  [ "$(count 'actions/variables/SETTINGS_AS_CODE')" -ge 1 ]
  [ "$(mutating)" -gt 0 ]
}

@test "--apply fails closed when the SETTINGS_AS_CODE read fails" {
  echo 'GET /repos/o/r/actions/variables/SETTINGS_AS_CODE' >"${STUB_DIR}/FAIL"
  echo 'gh: Forbidden (HTTP 403)' >"${STUB_DIR}/FAIL_MSG"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"SETTINGS_AS_CODE"* ]]
  [ "$(mutating)" -eq 0 ]
}

@test "--dry-run --diff notes SETTINGS_AS_CODE=true and carries on" {
  echo '{"name":"SETTINGS_AS_CODE","value":"true"}' >"${STUB_DIR}/_repos_o_r_actions_variables_SETTINGS_AS_CODE"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --diff
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"NOTE: o/r has SETTINGS_AS_CODE=true; --apply would refuse"* ]]
  [[ "${output}" == *"DRY-RUN POST /repos/o/r/rulesets"* ]]
}

@test "a plain dry run never reads SETTINGS_AS_CODE" {
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}"
  [ "${status}" -eq 0 ]
  [ "$(count 'SETTINGS_AS_CODE')" -eq 0 ]
}

@test "-h lists the exit codes: 0, 1, 2 and 3" {
  run bash "${SCRIPT}" -h
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"Exit codes:"* ]]
  [[ "${output}" == *"2 usage"* ]]
}

@test "--repo with no value exits 2 with the usage on stderr, and calls no gh" {
  run --separate-stderr bash "${SCRIPT}" --repo
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"--repo needs a value"* ]]
  [[ "${stderr}" == *"Usage: github-settings.sh"* ]]
  [ ! -s "${LOG}" ]
}

@test "--repo followed by a flag takes no flag as its value: exit 2" {
  run --separate-stderr bash "${SCRIPT}" --repo --dry-run
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"--repo needs a value"* ]]
  [ ! -s "${LOG}" ]
}

@test "a value option with no value, an empty value or a flag as its value is misuse: exit 2, no gh" {
  local o
  for o in "--vars-file" "--backup-dir" "--actions-app-id"; do
    run --separate-stderr bash "${SCRIPT}" --repo o/r "${o}"
    [ "${status}" -eq 2 ]
    [[ "${stderr}" == *"${o} needs a value"* ]]
    run --separate-stderr bash "${SCRIPT}" --repo o/r "${o}" ''
    [ "${status}" -eq 2 ]
    run --separate-stderr bash "${SCRIPT}" --repo o/r "${o}" --apply
    [ "${status}" -eq 2 ]
  done
  [ ! -s "${LOG}" ]
}

@test "an unknown argument, a missing or bad --repo and a bad --actions-app-id exit 2, with no gh" {
  run --separate-stderr bash "${SCRIPT}" --nosuch
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"unknown argument: --nosuch"* ]]
  run --separate-stderr bash "${SCRIPT}"
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"--repo <owner>/<repo> is required"* ]]
  run --separate-stderr bash "${SCRIPT}" --repo 'a b/c'
  [ "${status}" -eq 2 ]
  run --separate-stderr bash "${SCRIPT}" --repo o/r --actions-app-id abc
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"--actions-app-id must be a number"* ]]
  [ ! -s "${LOG}" ]
}

@test "-h lists exit 2 for every misuse" {
  run bash "${SCRIPT}" -h
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"2 usage (a missing"* ]]
}

@test "each run makes its own backup folder (700) with files 600, whatever the umask" {
  applied_state
  umask 022
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply --backup-dir "${BATS_TEST_TMPDIR}/bk/one"
  [ "${status}" -eq 0 ]
  local d=("${BATS_TEST_TMPDIR}"/bk/one/*/)
  [ "${#d[@]}" -eq 1 ]
  [ "$(stat -c %a "${d[0]}")" = 700 ]
  local f n=0
  for f in "${d[0]}"*.json; do
    [ "$(stat -c %a "${f}")" = 600 ]
    n=$((n + 1))
  done
  [ "${n}" -gt 0 ]
}

@test "a second run never overwrites the first run's backup, even in an open folder" {
  applied_state
  mkdir -p "${BATS_TEST_TMPDIR}/bk/open"
  chmod 777 "${BATS_TEST_TMPDIR}/bk/open"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply --backup-dir "${BATS_TEST_TMPDIR}/bk/open"
  [ "${status}" -eq 0 ]
  echo '{"id":7,"changed":"by the first run"}' >"${STUB_DIR}/_repos_o_r_rulesets_7"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply --backup-dir "${BATS_TEST_TMPDIR}/bk/open"
  [ "${status}" -eq 0 ]
  local d=("${BATS_TEST_TMPDIR}"/bk/open/*/)
  [ "${#d[@]}" -eq 2 ]
  [ "$(grep -l '"id":7}' "${d[0]}"*rulesets_7.json "${d[1]}"*rulesets_7.json | wc -l)" -eq 1 ]
  [ "$(grep -l 'by the first run' "${d[0]}"*rulesets_7.json "${d[1]}"*rulesets_7.json | wc -l)" -eq 1 ]
}

@test "a variable, the label and the repository record are saved before they are overwritten" {
  applied_state
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply --backup-dir "${BATS_TEST_TMPDIR}/bk/v"
  [ "${status}" -eq 0 ]
  [ -n "$(find "${BATS_TEST_TMPDIR}/bk/v" -name '*actions_variables_SERVICE_NAME.json')" ]
  [ -n "$(find "${BATS_TEST_TMPDIR}/bk/v" -name '*environments_dev_variables_GCP_DEPLOYER_SA.json')" ]
  [ -n "$(find "${BATS_TEST_TMPDIR}/bk/v" -name '*labels_breaking-change.json')" ]
  [ -n "$(find "${BATS_TEST_TMPDIR}/bk/v" -name '*repos_o_r.json')" ]
}

@test "a --vars-file that does not exist, and a vars-file or backup folder inside the repository, are misuse: exit 2" {
  run "${SCRIPT}" --repo o/r --vars-file "${BATS_TEST_TMPDIR}/nope.env"
  [ "${status}" -eq 2 ]
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply --backup-dir "${BATS_TEST_DIRNAME}/b"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"outside the repository"* ]]
}

@test "an existing backup directory keeps its mode" {
  applied_state
  mkdir -p "${BATS_TEST_TMPDIR}/bk/existing"
  chmod 755 "${BATS_TEST_TMPDIR}/bk/existing"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply --backup-dir "${BATS_TEST_TMPDIR}/bk/existing"
  [ "${status}" -eq 0 ]
  [ "$(stat -c %a "${BATS_TEST_TMPDIR}/bk/existing")" = 755 ]
}

@test "100 rulesets in the answer stop the run: no second page is read, no second ruleset is made" {
  jq -nc '[range(100) | {id: ., name: ("r" + tostring)}]' >"${STUB_DIR}/_repos_o_r_rulesets"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"100 rulesets"* ]]
  [ "$(mutating)" -eq 0 ]
  [ ! -e "${XDG_STATE_HOME}/github-settings-backups" ]
}

@test "100 deployment rules in the answer stop the run before the first change" {
  jq -nc '{total_count: 100, branch_policies: [range(100) | {id: ., name: ("b" + tostring), type: "branch"}]}' \
    >"${STUB_DIR}/_repos_o_r_environments_dev_deployment-branch-policies"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"100 deployment rules"* ]]
  [ "$(mutating)" -eq 0 ]
}

@test "an --apply that stops on an error says how many changes were sent, where the backup is, and that a re-run is safe" {
  applied_state
  echo '^PUT /repos/o/r/rulesets/7' >"${STUB_DIR}/FAIL"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply --backup-dir "${BATS_TEST_TMPDIR}/bk/err"
  [ "${status}" -eq 1 ]
  [[ "${output}" =~ stopped\ half-way:\ ([0-9]+)\ change ]]
  [ "${BASH_REMATCH[1]}" -gt 0 ]
  [[ "${output}" == *"nothing is taken back"* ]]
  [[ "${output}" == *"backups of what was overwritten: ${BATS_TEST_TMPDIR}/bk/err/"* ]]
  [[ "${output}" == *"a refused one counts"* ]]
  [[ "${output}" == *"safe to run again"* ]]
}

@test "a stop before any backup was written does not name a backup folder" {
  : >"${STUB_DIR}/_repos_o_r_actions_permissions"
  : >"${STUB_DIR}/_repos_o_r_actions_permissions_selected-actions"
  : >"${STUB_DIR}/_repos_o_r_actions_permissions_workflow"
  : >"${STUB_DIR}/_repos_o_r_actions_permissions_fork-pr-contributor-approval"
  echo '^PUT /repos/o/r/actions/permissions ' >"${STUB_DIR}/FAIL"
  echo "gh: Server Error (HTTP 500)" >"${STUB_DIR}/FAIL_MSG"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply --backup-dir "${BATS_TEST_TMPDIR}/bk/none"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"stopped half-way"* ]]
  [[ "${output}" == *"no backup was written"* ]]
  [[ "${output}" != *"overwritten: "* ]]
  [ ! -e "${BATS_TEST_TMPDIR}/bk/none" ]
}

@test "an --apply stopped by TERM says the same and exits 143" {
  applied_state
  mkdir -p "${BATS_TEST_TMPDIR}/hw"
  run bash -c 'echo $$ > "$STUB_DIR/KILL"; exec bash "$1" --repo o/r --vars-file "$2" --apply --backup-dir "$3"' _ "${SCRIPT}" "${VARS}" "${BATS_TEST_TMPDIR}/bk/sig"
  [ "${status}" -eq 143 ]
  [[ "${output}" == *"stopped half-way"* ]]
  [[ "${output}" == *"safe to run again"* ]]
}

@test "a finished --apply, a dry run and a refused --apply print no half-way line" {
  applied_state
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply
  [ "${status}" -eq 0 ]
  [[ "${output}" != *"half-way"* ]]
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}"
  [[ "${output}" != *"half-way"* ]]
  echo '{"value":"true"}' >"${STUB_DIR}/_repos_o_r_actions_variables_SETTINGS_AS_CODE"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply
  [ "${status}" -eq 3 ]
  [[ "${output}" != *"half-way"* ]]
}

# A jq that fails on one expression and is the real jq otherwise.
stub_jq_fail() {
  local real
  real="$(command -v jq)"
  printf '#!/usr/bin/env bash\n[[ "$*" != *"$STUB_JQ_FAIL"* ]] || { echo "jq: stub failure" >&2; exit 5; }\nexec "%s" "$@"\n' "${real}" >"${B}/jq"
  chmod +x "${B}/jq"
}

@test "a jq failure on the Actions permissions stops the run with a named message, before the allow-list is replaced" {
  applied_state
  stub_jq_fail
  export STUB_JQ_FAIL='.allowed_actions'
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"cannot read the answer for the Actions permissions"* ]]
  [ "$(count 'gh api -X PUT .*selected-actions')" -eq 0 ]
}

@test "a jq failure on the rulesets or the deployment rules exits 1 with a message that names the read" {
  applied_state
  stub_jq_fail
  export STUB_JQ_FAIL='then length'
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"cannot read the answer for the rulesets"* ]]
  export STUB_JQ_FAIL='@tsv'
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"cannot read the answer for the deployment rules of"* ]]
}

@test "the repository record is saved without temp_clone_token, which appears in no file and no output" {
  applied_state
  echo '{"private":false,"default_branch":"main","allow_squash_merge":false,"temp_clone_token":"tok-made-up-4711"}' >"${STUB_DIR}/_repos_o_r"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply --backup-dir "${BATS_TEST_TMPDIR}/bk/t"
  [ "${status}" -eq 0 ]
  [[ "${output}" != *tok-made-up-4711* ]]
  local f
  f="$(find "${BATS_TEST_TMPDIR}/bk/t" -name '*repos_o_r.json')"
  [ -n "${f}" ]
  grep -q allow_squash_merge "${f}"
  run ! grep -rq tok-made-up-4711 "${BATS_TEST_TMPDIR}/bk/t"
}

@test "the fork approval is saved when it can be read; when the read is refused a note says so and the run goes on" {
  applied_state
  echo '{"approval_policy":"first_time_contributors"}' >"${STUB_DIR}/_repos_o_r_actions_permissions_fork-pr-contributor-approval"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply --backup-dir "${BATS_TEST_TMPDIR}/bk/f1"
  [ "${status}" -eq 0 ]
  grep -rq first_time_contributors "${BATS_TEST_TMPDIR}/bk/f1"
  echo '^GET /repos/o/r/actions/permissions/fork-pr-contributor-approval' >"${STUB_DIR}/FAIL"
  echo "gh: Forbidden (HTTP 403)" >"${STUB_DIR}/FAIL_MSG"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply --backup-dir "${BATS_TEST_TMPDIR}/bk/f2"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"old value not saved"* ]]
  [ "$(count 'gh api -X PUT .*fork-pr-contributor-approval')" -ge 1 ]
}

@test "a backup place that cannot be written: the end line says no backup was written" {
  applied_state
  mkdir -p "${BATS_TEST_TMPDIR}/ro"
  chmod 500 "${BATS_TEST_TMPDIR}/ro"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply --backup-dir "${BATS_TEST_TMPDIR}/ro/sub"
  chmod 700 "${BATS_TEST_TMPDIR}/ro"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"cannot make the backup folder"* ]]
  [[ "${output}" == *"no backup was written"* ]]
  [[ "${output}" != *"needed so far"* ]]
}

@test "policies sends no rule when the wanted list is empty" {
  eval "$(sed -n '/^policies() {/,/^}/p' "${SCRIPT}")"
  get() { echo '{"branch_policies":[]}'; }
  api() { echo "API $*"; }
  backup() { :; }
  wanted_policies() { :; }
  EMPTY='{}'
  REPO=o/r
  run policies dev
  [ "${status}" -eq 0 ]
  [[ "${output}" != *API* ]]
}

@test "an environment with no wanted rules stops the run: nothing is created, nothing is deleted" {
  eval "$(sed -n '/^wanted_policies() {/,/^}/p;/^policies() {/,/^}/p' "${SCRIPT}")"
  die() {
    echo "error: $*" >&2; exit 1
  }
  get() { echo '{"branch_policies":[{"id":9,"name":"stray","type":"branch"}]}'; }
  api() { echo "API $*"; }
  backup() { :; }
  EMPTY='{}'
  REPO=o/r
  run policies nosuchenv
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"no deployment rules defined for environment nosuchenv"* ]]
  [[ "${output}" != *API* ]]
}

@test "a fork approval read that fails with 502 stops the run before any change; 403, 404, 409 and 422 only note it" {
  applied_state
  echo '^GET /repos/o/r/actions/permissions/fork-pr-contributor-approval' >"${STUB_DIR}/FAIL"
  echo "gh: Bad Gateway (HTTP 502)" >"${STUB_DIR}/FAIL_MSG"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply --backup-dir "${BATS_TEST_TMPDIR}/bk/g"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"GET fork-pr-contributor-approval failed"* ]]
  [ "$(mutating)" -eq 0 ]
  local c
  for c in 403 404 409 422; do
    echo "gh: refused (HTTP ${c})" >"${STUB_DIR}/FAIL_MSG"
    run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply --backup-dir "${BATS_TEST_TMPDIR}/bk/g${c}"
    [ "${status}" -eq 0 ]
    [[ "${output}" == *"old value not saved"* ]]
  done
}

@test "temp_clone_token is removed at every level of the repository record" {
  applied_state
  echo '{"private":false,"default_branch":"main","temp_clone_token":"tok-top-1","parent":{"temp_clone_token":"tok-parent-2","id":1},"template_repository":{"temp_clone_token":"tok-tmpl-3"},"source":{"x":[{"temp_clone_token":"tok-src-4"}]}}' >"${STUB_DIR}/_repos_o_r"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply --backup-dir "${BATS_TEST_TMPDIR}/bk/n"
  [ "${status}" -eq 0 ]
  [[ "${output}" != *tok-* ]]
  run ! grep -rq 'tok-' "${BATS_TEST_TMPDIR}/bk/n"
}

# --- the live-drift environments, on request (--drift) -----------------------------------------------

# drift_state ENVIRONMENT_JSON POLICIES_JSON: what GitHub answers for the three drift environments.
drift_state() {
  local e
  for e in dev qa prod; do
    printf '%s' "$1" >"${STUB_DIR}/_repos_o_r_environments_drift-${e}"
    printf '%s' "$2" >"${STUB_DIR}/_repos_o_r_environments_drift-${e}_deployment-branch-policies"
  done
}
CUSTOM='{"deployment_branch_policy":{"protected_branches":false,"custom_branch_policies":true}}'
MAIN='{"branch_policies":[{"id":1,"name":"main","type":"branch"}]}'

@test "without --drift no drift environment is touched" {
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --apply
  [ "${status}" -eq 0 ]
  [ "$(count 'environments/drift-')" -eq 0 ]
}

@test "--drift makes drift-dev, drift-qa and drift-prod for the branch main only, and reads them back" {
  drift_state "${CUSTOM}" '{"branch_policies":[]}'
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --drift --dry-run --diff
  [ "${status}" -eq 0 ]
  for e in dev qa prod; do
    [[ "${output}" == *"DRY-RUN PUT /repos/o/r/environments/drift-${e}"* ]]
    [[ "${output}" == *"DRY-RUN POST /repos/o/r/environments/drift-${e}/deployment-branch-policies"$'\n''{"name":"main","type":"branch"}'* ]]
    [[ "${output}" == *"drift-${e} is not limited to the branch main yet"* ]]
  done
  [ "$(mutating)" -eq 0 ]
  drift_state "${CUSTOM}" "${MAIN}"
  run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --drift --apply
  [ "${status}" -eq 0 ]
  for e in dev qa prod; do
    [[ "${output}" == *"drift-${e}: only the branch main may use it"* ]]
  done
}

@test "--drift --apply fails when the environment reads back open to more than the branch main" {
  local env policies
  for policies in '{"branch_policies":[]}' '{"branch_policies":[{"id":1,"name":"main","type":"tag"}]}' "{}"; do
    drift_state "${CUSTOM}" "${policies}"
    run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --drift --apply
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"drift-dev is not limited to the branch main: store no credential there"* ]]
  done
  for env in '{}' '{"deployment_branch_policy":null}' '{"deployment_branch_policy":{"protected_branches":true,"custom_branch_policies":false}}'; do
    drift_state "${env}" "${MAIN}"
    run "${SCRIPT}" --repo o/r --vars-file "${VARS}" --drift --apply
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"drift-dev is not limited to the branch main"* ]]
  done
}

@test "the printed secrets list names the drift kubeconfig and where it goes" {
  run "${SCRIPT}" --repo o/r
  [[ "${output}" == *"drift-<env>, only with DEPLOY_MODE=kubeconfig: DRIFT_KUBECONFIG_B64"* ]]
}
