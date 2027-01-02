#!/usr/bin/env bash
# github-settings.sh — the repository settings as code (dry run by default).
#
# Usage: github-settings.sh --repo <owner>/<repo> [--vars-file <path>] [--template] [--backup-dir <dir>] [--actions-app-id <N>]
#                           [--drift] [--diff] [--dry-run | --apply]
#   --dry-run    (default) print every call it would make, with method, path and JSON payload. A variable's value
#                prints as ***; the ruleset bodies show an app id and the environment body the reviewer's user id (public ids).
#   --diff       with --dry-run, also do the GET reads, so the output shows create, update and delete.
#   --apply      perform the calls. Run it after the first push (wiki/github-repository-settings.md).
#                It refuses a repository whose variable SETTINGS_AS_CODE is true (settings managed as code elsewhere).
#   --vars-file  an env file kept OUTSIDE the repo, one NAME=value per line. Variables are set only from
#                it, and only the names it contains. Secrets are never set; the script prints the list.
#   --print-allowlist  print the Actions allow-list patterns, one per line, and exit (no API call, no --repo).
#   --drift      also make the live-drift environments drift-dev, drift-qa and drift-prod, which only the branch main
#                may use (wiki/ci-cd.md, Live drift). --apply reads each back and fails when it is open to more: run it
#                before any credential goes into one.
#   --template   also mark the repository as a template (off by default, for adopters' copies).
#   --backup-dir where --apply saves what it is about to overwrite (default: under ~/.local/state).
# Needs: gh (authenticated as a repository admin), jq, python3. Idempotent: it reads current state and updates in
# place (PUT/PATCH by id or name), creates only what is missing and deletes stale deployment rules.
# Exit codes: 0 done, 1 error, 2 usage (a missing, empty or bad value, an unknown argument, no or a bad --repo, a
# --vars-file that does not exist, a --vars-file or --backup-dir inside the repository), 3 done but some settings were
# skipped (the summary lists them), or --apply refused because the repository sets SETTINGS_AS_CODE=true, 127 a tool is
# missing, 129/130/143 stopped by HUP, INT or TERM.
# An --apply that stops half-way (an error or a signal) prints one line: how many changes were sent, that nothing is
# taken back, where the backup is. Running it again is safe: it reads the state and updates in place.
# --backup-dir (default: under ~/.local/state) is a parent: each --apply makes its own folder in it (timestamp and
# process id, mode 700, refused if it exists), so a second run never overwrites the first run's backup. Files are 600
# (they hold variable values). Saved before they are overwritten: rulesets, Actions permissions, environments, deployment
# rules, variables, the label, the fork approval and the repository record (without temp_clone_token, a temporary
# credential; for an admin it holds the secret scanning, push protection and Dependabot security updates settings).
# Not saved: private vulnerability reporting, Dependabot alerts and immutable releases (plain switches; a refused one is
# only a skip), and the fork approval when GitHub refuses to read it (a note says so).
# Rulesets and the deployment rules of each environment are read as one page of 100; with 100 entries the script stops
# before the first change instead of guessing.
#
# REST docs, by area:
#   rulesets      https://docs.github.com/en/rest/repos/rules
#   environments  https://docs.github.com/en/rest/deployments/environments
#   policies      https://docs.github.com/en/rest/deployments/branch-policies
#   variables     https://docs.github.com/en/rest/actions/variables
#   actions       https://docs.github.com/en/rest/actions/permissions
#   runners       https://docs.github.com/en/rest/actions/self-hosted-runners
#   repo          https://docs.github.com/en/rest/repos/repos
#   pages         https://docs.github.com/en/rest/pages/pages
# One value is not in those pages: the id of the GitHub Actions app (15368) that must produce the required check.
# It is verified against GitHub in the pre-flight (and can be set with --actions-app-id).
set -Eeuo pipefail
# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
MODE=dry
DIFF=0
TEMPLATE=0
DRIFT=0
REPO=""
VARS_FILE=""
BACKUP_DIR=""
declare -A VARS=()
SKIPS=()
LAST_ERR=""
SENT=0
BACKUP_MADE=0
RUN_DIR=""
CHANGING=0
FINISHED=0
EMPTY="{}"
REVIEWER_ID='"<id of the reviewer, looked up at --apply>"'
REPO_PRIVATE=unknown
APP_SLUG=unverified

# The required status checks, and the app that must produce them (integration_id; the REST field is documented,
# the value 15368 for GitHub Actions is the well-known id). The pre-flight checks it against GitHub on CI OK.
# CI OK covers the pull request title too: the shared CI's title gate enforces the breaking-change marker that
# release-please reads.
REQUIRED_CHECK="CI OK"
REQUIRED_CHECK_APP_ID=""
RESOLVED_ID=""
# Names the vars-file may carry. Repository-scoped, then environment-scoped (as ENV_<env>_<NAME>); kept in
# step with wiki/platform-setup.md by tests/supply_chain/test_required_checks.py. The opt-in `preview`
# environment is not one of ENVS: its owner creates it by hand (wiki/ci-cd.md, Pull request previews).
REPO_VARS=" GCP_PROJECT_ID GKE_CLUSTER GKE_LOCATION DEPLOY_ENABLED DEPLOY_ENVS SERVICE_NAME DEPLOY_TIMEOUT HELM_TIMEOUT HISTORY_KEEP SCORECARD_ENABLED BUILD_ARM64 CLOUDFLARE_ACCOUNT_ID PREVIEWS_ENABLED PREVIEW_TTL_DAYS RELEASE_APP_ID PR_AGENT_ENABLED DRIFT_ENABLED "
ENV_VARS=" GCP_WIF_PROVIDER GCP_DEPLOYER_SA DEPLOY_MODE DEPLOY_URL EDGE_DOMAIN EDGE_API_HOST EDGE_MODE TRUSTED_PROXY_CIDRS TRUST_CF_CONNECTING_IP SECRET_STORE_NAME SECRET_STORE_KEY_TEMPLATE SECRET_STORE_PROPERTY ALLOW_STATEFUL_REMOVAL ALLOW_SERVICE_ACCOUNT_CHANGE GCP_PROJECT_ID GKE_CLUSTER GKE_LOCATION "
# Script inputs that are never sent as variables. REVIEWER_USER_ID: the numeric id of the prod reviewer;
# REQUIRED_CHECK_APP_ID: the app that must produce the required check (default 15368, GitHub Actions).
# ACTIONS_APP_ID is the old key of REQUIRED_CHECK_APP_ID; it is read for one minor release.
CONTROL_VARS=" REVIEWER_USER_ID REQUIRED_CHECK_APP_ID ACTIONS_APP_ID "
ENVS=(dev qa prod release github-pages)
PRINT_ALLOWLIST=0

# --- the allow-list: the one source of truth, also printed by --print-allowlist ---
# The allowlist is every action a `uses:` line names (local and docker:// skipped), as the full path
# (github/codeql-action/init@*) and as owner/repo@*, so it holds under either reading of the match.
# GitHub checks the `uses:` inside a composite action too, so it also holds the actions that our pinned composite
# actions call; no workflow names them, so they are listed here, each as its full path (a subpath action as owner/repo/sub).
# Keep it in step with the pins:
# scripts/ci/nested-actions-check.sh (the pins job) fails when a pinned wrapper calls an action that is missing.
# A workflow of another repository (a shared one, called by commit, or the shared CI's by a final tag) runs actions that no line here names: once a
# workflow calls one, the patterns of .github/allowed-actions.txt are listed too.
#   actions/attest   called by actions/attest-build-provenance and actions/attest-sbom
NESTED_ACTIONS=(actions/attest)
allowlist() {
  {
    grep -rhoE '^[[:space:]-]*uses:[[:space:]]*[A-Za-z0-9_-][A-Za-z0-9_.-]*/[A-Za-z0-9_.-]+(/[A-Za-z0-9_./-]+)?@' "${REPO_ROOT}/.github/workflows" "${REPO_ROOT}/.github/actions" 2>/dev/null |
      sed -E 's/^[[:space:]-]*uses:[[:space:]]*//; s/@$//' || true
    printf '%s\n' "${NESTED_ACTIONS[@]}"
    local n='(0|[1-9][0-9]*)' call='^[[:space:]-]*uses:[[:space:]]*' shared
    shared="$(grep -xE '[A-Za-z0-9_-]+/[A-Za-z0-9_-]+' "${REPO_ROOT}/.github/shared-ci.txt" 2>/dev/null)" ||
      shared='no shared CI'
    if grep -rqE -e "${call}"'[^.[:space:]][^[:space:]]*/\.github/workflows/[^[:space:]]+@[0-9a-f]{40}' \
      -e "${call}${shared}/\.github/workflows/[^[:space:]@]+@v${n}\.${n}\.${n}([[:space:]]|\$)" \
      "${REPO_ROOT}/.github/workflows" 2>/dev/null; then
      sed -nE 's|^([A-Za-z0-9_-][A-Za-z0-9_./-]*)@\*$|\1|p' "${REPO_ROOT}/.github/allowed-actions.txt" 2>/dev/null || true
    fi
  } | awk -F/ '{print $0; print $1 "/" $2}' | LC_ALL=C sort -u | sed 's/$/@*/'
}

die() {
  echo "error: $*" >&2; exit 1
}
# misuse MSG: the message and the usage lines on stderr, exit 2.
misuse() {
  {
    echo "error: $*"
    sed -n '4,5p' "$0"
  } >&2; exit 2
}
# needs_value OPTION VALUE: a value must be there, not empty and not another option.
needs_value() { [[ -n "${2:-}" && "$2" != -* ]] || misuse "$1 needs a value"; }
note() { echo "# $*" >&2; }
skip() {
  SKIPS+=("$1")
  note "skipped: $1"
}

while (($#)); do
  case "$1" in
    --dry-run) MODE=dry ;;
    --apply) MODE=apply ;;
    --diff) DIFF=1 ;;
    --template) TEMPLATE=1 ;;
    --drift) DRIFT=1 ;;
    --print-allowlist) PRINT_ALLOWLIST=1 ;;
    --repo)
      needs_value "$@"
      REPO="$2"; shift
      ;;
    --vars-file)
      needs_value "$@"
      VARS_FILE="$2"; shift
      ;;
    --backup-dir)
      needs_value "$@"
      BACKUP_DIR="$2"; shift
      ;;
    --actions-app-id)
      needs_value "$@"
      [[ "$2" =~ ^[0-9]+$ ]] || misuse "--actions-app-id must be a number"
      REQUIRED_CHECK_APP_ID="$2"; shift
      ;;
    -h | --help)
      sed -n '2,/^# REST docs/{/^# REST docs/d;p}' "$0" | sed '$d'; exit 0
      ;;
    *) misuse "unknown argument: ${1%%=*}" ;;
  esac
  shift
done
DRIFT_ENVS=()
if ((DRIFT)); then DRIFT_ENVS=(drift-dev drift-qa drift-prod); fi
ENVS+=(${DRIFT_ENVS[@]+"${DRIFT_ENVS[@]}"})
((PRINT_ALLOWLIST)) && {
  allowlist; exit 0
}
[[ "${REPO}" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || misuse "--repo <owner>/<repo> is required"
OWNER="${REPO%%/*}"
need_tool jq gh python3
ERRF="$(mktemp)" || die "cannot create a temporary file"
exit_hook_add rm -f "${ERRF}"

# An --apply that stops before the end says what was sent. It runs on an error exit, a die and a signal.
half_way() {
  [[ "${MODE}" == apply && "${CHANGING}" == 1 && "${FINISHED}" == 0 ]] || return 0
  local saved="no backup was written"
  ((BACKUP_MADE)) && saved="backups of what was overwritten: ${RUN_DIR}"
  echo "# stopped half-way: ${SENT} change(s) sent (a refused one counts), nothing is taken back; ${saved}; not saved: private vulnerability reporting, Dependabot alerts and immutable releases (plain switches), and the fork approval when its read was refused; it is safe to run again (it reads the state and updates in place)" >&2
}
exit_hook_add half_way

# A path that resolves under the repository root would put the file where git can see it.
outside_repo() { # path what
  local real
  real="$(python3 -c 'import os,sys;print(os.path.realpath(sys.argv[1]))' "$1")"
  [[ "${real}/" != "${REPO_ROOT}/"* ]] || misuse "$2 must be outside the repository (${real})"
}

# --- vars-file: NAME=value lines, # comments and blank lines allowed; anything else is refused. ---
parse_vars() {
  local line n=0 name
  while IFS= read -r line || [[ -n "${line}" ]]; do
    n=$((n + 1))
    [[ -z "${line//[[:space:]]/}" || "${line}" =~ ^[[:space:]]*# ]] && continue
    [[ "${line}" =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]] || die "${VARS_FILE}:${n}: not NAME=value"
    name="${BASH_REMATCH[1]}"
    [[ "${name}" != ENV_production_* ]] || die "${VARS_FILE}:${n}: the environment production is now called prod: use prod (see wiki/upgrade-to-v5.md)"
    VARS["${name}"]="${BASH_REMATCH[2]}"
    [[ "${name}" != ACTIONS_APP_ID ]] || echo "⚠ ACTIONS_APP_ID is deprecated and goes at the next minor release: use REQUIRED_CHECK_APP_ID" >&2
    [[ "${name}" != HELM_TIMEOUT ]] || echo "⚠ HELM_TIMEOUT is deprecated and goes at the next minor release: use DEPLOY_TIMEOUT" >&2
    if [[ "${name}" =~ ^ENV_([a-z]+)_(.+)$ ]]; then
      [[ " ${ENVS[*]} " == *" ${BASH_REMATCH[1]} "* && "${ENV_VARS}" == *" ${BASH_REMATCH[2]} "* ]] || die "${VARS_FILE}:${n}: unknown environment variable ${name}"
    else
      [[ "${REPO_VARS}${CONTROL_VARS}" == *" ${name} "* ]] || die "${VARS_FILE}:${n}: unknown variable ${name}"
    fi
  done <"${VARS_FILE}"
}
if [[ -n "${VARS_FILE}" ]]; then
  [[ -r "${VARS_FILE}" ]] || misuse "cannot read ${VARS_FILE}"
  outside_repo "${VARS_FILE}" "--vars-file"
  parse_vars
fi
REQUIRED_CHECK_APP_ID="${REQUIRED_CHECK_APP_ID:-${VARS[REQUIRED_CHECK_APP_ID]:-${VARS[ACTIONS_APP_ID]:-15368}}}"
for n in RELEASE_APP_ID REVIEWER_USER_ID REQUIRED_CHECK_APP_ID; do
  v="${VARS[${n}]:-}"
  [[ "${n}" != REQUIRED_CHECK_APP_ID ]] || v="${REQUIRED_CHECK_APP_ID}"
  [[ -z "${v}" || "${v}" =~ ^[0-9]+$ ]] || die "${n} must be a number"
done

# --- calls ---
reads() { [[ "${MODE}" == apply || "${DIFF}" == 1 ]]; }
GH_ARGS=(-H "X-GitHub-Api-Version: 2022-11-28")

# get PATH: the body on stdout. Empty for a 404 or when reads are off; any other error stops the run.
# A 404 means "does not exist" (a variable, a label, Pages not yet made). GitHub also answers 404 for something the
# token may not see; then the write that follows is refused too: that stops the run, except for the optional
# settings (soft), where it is a named skip. So a 404 never hides a change.
get() {
  reads || return 0
  local out
  if out="$(gh api "${GH_ARGS[@]}" "$1" 2>"${ERRF}")"; then
    printf '%s' "${out}"
  elif grep -q 'HTTP 404' "${ERRF}"; then
    return 0
  else
    die "GET $1 failed: $(cat "${ERRF}")"
  fi
}

# try METHOD PATH [JSON]: prints in a dry run, sends with --apply. Returns the status; the error is in LAST_ERR.
try() {
  local method="$1" path="$2" body="${3:-}"
  LAST_ERR=""
  if [[ "${MODE}" == dry ]]; then
    echo "DRY-RUN ${method} ${path}"
    # A variable's value is not printed: the names, and *** for the value.
    [[ -z "${body}" ]] || jq -c 'if type == "object" and has("value") then .value = "***" else . end' <<<"${body}"
    return 0
  fi
  echo "APPLY ${method} ${path}"
  SENT=$((SENT + 1))
  if [[ -n "${body}" ]]; then
    gh api -X "${method}" "${GH_ARGS[@]}" "${path}" --input - < <(jq -c . <<<"${body}") >/dev/null 2>"${ERRF}" || {
      LAST_ERR="$(cat "${ERRF}")"; return 1
    }
  else
    gh api -X "${method}" "${GH_ARGS[@]}" "${path}" >/dev/null 2>"${ERRF}" || {
      LAST_ERR="$(cat "${ERRF}")"; return 1
    }
  fi
}
api() { try "$@" || die "$1 $2 failed: ${LAST_ERR}"; }
# soft WHAT METHOD PATH [JSON]: a refusal (plan limit, private repo) is recorded and the run goes on.
soft() {
  local what="$1"; shift
  try "$@" || skip "${what} ($1 $2): ${LAST_ERR:-refused}"
}

# Under --apply, whatever a replacing PUT or PATCH will overwrite is saved first. The first save makes this run's own
# folder (a timestamp and the process id) inside the backup directory, mode 700, and refuses one that exists: a second
# run never overwrites the first run's backup. The files are 600 (variable values are in them), whatever the umask.
backup() { # path [body]
  [[ "${MODE}" == apply ]] || return 0
  local body=""
  if (($# >= 2)); then body="$2"; else body="$(get "$1")"; fi
  [[ -n "${body}" ]] || return 0
  if ((! BACKUP_MADE)); then
    (
      umask 077
      mkdir -p "${BACKUP_DIR}" && mkdir -m 700 "${RUN_DIR}"
    ) || die "cannot make the backup folder ${RUN_DIR} (it exists, or the place is not writable)"
    BACKUP_MADE=1
  fi
  (
    umask 077
    printf '%s\n' "${body}" >"${RUN_DIR}/$(tr '/?' '__' <<<"${1#/}").json"
  )
}

# --- pre-flight: everything that can be checked before the first change ---
preflight() {
  # A repository whose settings are managed as code elsewhere carries SETTINGS_AS_CODE=true; a read that fails stops --apply.
  if reads; then
    local managed
    managed="$(get "/repos/${REPO}/actions/variables/SETTINGS_AS_CODE")"
    managed="$(jq -r '.value // empty' <<<"${managed:-null}")"
    if [[ "${managed,,}" == true ]]; then
      if [[ "${MODE}" == apply ]]; then
        echo "error: ${REPO} has SETTINGS_AS_CODE=true: its settings are managed as code elsewhere, so this script will not apply them. A dry run (the default) still shows what it would set." >&2
        exit 3
      fi
      note "NOTE: ${REPO} has SETTINGS_AS_CODE=true; --apply would refuse"
    fi
  fi
  [[ "${MODE}" != apply || -n "${VARS[RELEASE_APP_ID]:-}" ]] || die "RELEASE_APP_ID is missing from the vars-file; refusing to apply the v* tag ruleset"
  if [[ "${MODE}" == apply ]]; then
    BACKUP_DIR="${BACKUP_DIR:-${XDG_STATE_HOME:-${HOME}/.local/state}/github-settings-backups/${REPO//\//-}}"
    outside_repo "${BACKUP_DIR}" "the backup directory"
    RUN_DIR="${BACKUP_DIR}/$(date -u +%Y%m%dT%H%M%SZ)-$$"
  fi
  local e
  for e in "${ENVS[@]}"; do wanted_policies "${e}" >/dev/null; done
  # A plain dry run does no reads, but shows the reviewer the vars-file names.
  [[ -z "${VARS[REVIEWER_USER_ID]:-}" ]] || REVIEWER_ID="${VARS[REVIEWER_USER_ID]}"
  reads || return 0
  local id login owner_json runners repo_json branch run app_id
  if [[ -n "${VARS[REVIEWER_USER_ID]:-}" ]]; then
    id="${VARS[REVIEWER_USER_ID]}"
    login="$(get "/user/${id}" | jq -r '.login // empty')"
    [[ -n "${login}" ]] || die "REVIEWER_USER_ID ${id} is not a GitHub user"
  else
    owner_json="$(get "/users/${OWNER}")"
    [[ "$(jq -r '.type // empty' <<<"${owner_json}")" == User ]] || die "${OWNER} is not a user account; set REVIEWER_USER_ID in the vars-file"
    id="$(jq -r .id <<<"${owner_json}")"
    login="${OWNER}"
  fi
  REVIEWER_ID="${id}"
  # One page of 100 is all that is read: with 100 entries the script stops before the first change, rather than
  # create a second ruleset of the same name or miss a stale deployment rule.
  local list n
  list="$(get "/repos/${REPO}/rulesets?per_page=100")"
  n="$(jq 'if type == "array" then length else 0 end' <<<"${list:-[]}")" || die "cannot read the answer for the rulesets"
  [[ "${n}" -lt 100 ]] || die "the answer holds 100 rulesets, one full page; this script reads no second page and would risk a second ruleset of the same name. Remove or merge rulesets by hand first"
  for e in "${ENVS[@]}"; do
    list="$(get "/repos/${REPO}/environments/${e}/deployment-branch-policies?per_page=100")"
    n="$(jq '.branch_policies // [] | length' <<<"${list:-${EMPTY}}")" || die "cannot read the answer for the deployment rules of ${e}"
    [[ "${n}" -lt 100 ]] || die "environment ${e} has 100 deployment rules, one full page; this script reads no second page and would risk a duplicate or a missed stale rule. Remove rules by hand first"
  done
  repo_json="$(get "/repos/${REPO}")"
  REPO_PRIVATE="$(jq -r '.private | if . == null then "unknown" else tostring end' <<<"${repo_json:-${EMPTY}}")"
  # The required check must come from the app we pin: look at a real run, else at the documented app.
  branch="$(jq -r '.default_branch // "main"' <<<"${repo_json:-${EMPTY}}")"
  run="$(get "/repos/${REPO}/commits/${branch}/check-runs?check_name=${REQUIRED_CHECK// /%20}&per_page=1")"
  app_id="$(jq -r '.check_runs[0].app.id // empty' <<<"${run:-${EMPTY}}")"
  APP_SLUG="$(jq -r '.check_runs[0].app.slug // empty' <<<"${run:-${EMPTY}}")"
  if [[ -z "${app_id}" ]]; then
    run="$(get "/apps/github-actions")"
    app_id="$(jq -r '.id // empty' <<<"${run:-${EMPTY}}")"
    APP_SLUG="$(jq -r '.slug // empty' <<<"${run:-${EMPTY}}")"
  fi
  RESOLVED_ID="${app_id}"
  if [[ -z "${app_id}" ]]; then
    [[ "${MODE}" != apply ]] || die "could not resolve the app behind the \"${REQUIRED_CHECK}\" check; refusing to pin integration_id ${REQUIRED_CHECK_APP_ID}"
    note "WARNING: could not resolve the app behind the \"${REQUIRED_CHECK}\" check; --apply would refuse"
  elif [[ "${app_id}" != "${REQUIRED_CHECK_APP_ID}" ]]; then
    [[ "${MODE}" != apply ]] || die "the \"${REQUIRED_CHECK}\" check comes from ${APP_SLUG:-an app} (id ${app_id}), not app id ${REQUIRED_CHECK_APP_ID}; use --actions-app-id ${app_id} if that is right"
    note "WARNING: the \"${REQUIRED_CHECK}\" check comes from ${APP_SLUG:-an app} (id ${app_id}), not ${REQUIRED_CHECK_APP_ID}; --apply would refuse"
  fi
  note "prod reviewer: ${login} (id ${id})"
  # No self-hosted runners: a hosted runner is fresh for every job, a self-hosted one keeps state between jobs.
  runners="$(get "/repos/${REPO}/actions/runners" | jq -r '.total_count // 0')"
  if ((runners > 0)); then
    [[ "${MODE}" != apply ]] || die "the repository has ${runners} self-hosted runner(s); the template allows none (remove them first)"
    note "WARNING: the repository has ${runners} self-hosted runner(s); --apply would refuse"
  fi
}

# --- rulesets: https://docs.github.com/en/rest/repos/rules ---
ruleset() {
  local name="$1" body="$2" list id
  list="$(get "/repos/${REPO}/rulesets?per_page=100")"
  id="$(jq -r --arg n "${name}" '[(if type == "array" then .[] else empty end) | select(.name == $n) | .id][0] // empty' <<<"${list}")"
  if [[ -n "${id}" ]]; then
    backup "/repos/${REPO}/rulesets/${id}"
    api PUT "/repos/${REPO}/rulesets/${id}" "${body}"
  else
    api POST "/repos/${REPO}/rulesets" "${body}"
  fi
}

main_ruleset() {
  # No bypass actor: everyone, the admin included, merges only through a pull request with the check green.
  # 0 approvals, so a single owner still merges their own pull requests. No linear-history rule.
  ruleset "main" "$(jq -n --arg c "${REQUIRED_CHECK}" --argjson app "${REQUIRED_CHECK_APP_ID}" '{
    name: "main", target: "branch", enforcement: "active",
    bypass_actors: [],
    conditions: {ref_name: {include: ["~DEFAULT_BRANCH"], exclude: []}},
    rules: [
      {type: "pull_request", parameters: {required_approving_review_count: 0, dismiss_stale_reviews_on_push: false,
        require_code_owner_review: false, require_last_push_approval: false, required_review_thread_resolution: false}},
      {type: "required_status_checks", parameters: {strict_required_status_checks_policy: false,
        required_status_checks: [{context: $c, integration_id: $app}]}},
      {type: "non_fast_forward"},
      {type: "deletion"}
    ]}')"
}

tag_ruleset() {
  # Only the release GitHub App (an Integration) may create, update or delete v* tags.
  local app="${VARS[RELEASE_APP_ID]:-\"<RELEASE_APP_ID>\"}"
  ruleset "release-tags" "$(jq -n --argjson app "${app}" '{
    name: "release-tags", target: "tag", enforcement: "active",
    bypass_actors: [{actor_id: $app, actor_type: "Integration", bypass_mode: "always"}],
    conditions: {ref_name: {include: ["refs/tags/v*"], exclude: []}},
    rules: [{type: "creation"}, {type: "update"}, {type: "deletion"}]}')"
}

# --- environments: https://docs.github.com/en/rest/deployments/environments and .../branch-policies ---
# The wanted deployment rules of an environment, as "type name" lines.
wanted_policies() {
  case "$1" in
    dev | qa) printf '%s\n' "branch main" "tag v*" ;;
    prod) printf '%s\n' "tag v*" ;;
    release) printf '%s\n' "branch main" ;;
    # A stored drift credential is only as safe as this rule: Google's login checks the branch itself, a secret does not.
    drift-dev | drift-qa | drift-prod) printf '%s\n' "branch main" ;;
    # The docs site's Pages deploy (docs-site.yml): set and checked here, not left to GitHub's default rule.
    github-pages) printf '%s\n' "branch main" ;;
    # An environment with no rules here would have every rule it has deleted: stop instead.
    *) die "no deployment rules defined for environment $1" ;;
  esac
}

policies() { # env: create the missing rules, delete every rule that is not wanted
  local env="$1" base="/repos/${REPO}/environments/$1/deployment-branch-policies" have line type name id wanted rows n
  have="$(get "${base}?per_page=100")"
  # Each jq runs on its own line, so a jq failure stops the run (inside [[ "$(...)" ]] or < <(...) it would be lost).
  wanted="$(wanted_policies "${env}")" || exit 1 # the die inside has printed the reason
  while read -r type name; do
    [[ -n "${type}" && -n "${name}" ]] || continue
    n="$(jq -r --arg n "${name}" --arg t "${type}" '[.branch_policies[]? | select(.name == $n and .type == $t)] | length' <<<"${have:-${EMPTY}}")" || die "cannot read the answer for the deployment rules of ${env}"
    [[ "${n}" != 0 ]] || api POST "${base}" "$(jq -nc --arg n "${name}" --arg t "${type}" '{name: $n, type: $t}')"
  done <<<"${wanted}"
  rows="$(jq -r '.branch_policies[]? | [.id, (.type // "branch"), .name] | @tsv' <<<"${have:-${EMPTY}}")" || die "cannot read the answer for the deployment rules of ${env}"
  while IFS=$'\t' read -r id type name; do
    [[ -n "${id}" ]] || continue
    line="${type} ${name}"
    ! grep -qxF -- "${line}" <<<"${wanted}" || continue
    backup "${base}" "${have}"
    api DELETE "${base}/${id}"
  done <<<"${rows}"
}

environment() { # env
  local env="$1" body with have names
  body='{"deployment_branch_policy": {"protected_branches": false, "custom_branch_policies": true}}'
  backup "/repos/${REPO}/environments/${env}"
  if [[ "${env}" == prod ]]; then
    # One owner, so self-approval stays allowed. Reviewers need a public repo or Enterprise.
    with="$(jq -n --argjson id "${REVIEWER_ID}" '{prevent_self_review: false, reviewers: [{type: "User", id: $id}],
      deployment_branch_policy: {protected_branches: false, custom_branch_policies: true}}')"
    if ! try PUT "/repos/${REPO}/environments/${env}" "${with}"; then
      # Only a 422 is a plan refusal, and only a private repo may go without the approval gate.
      [[ "${LAST_ERR}" == *422* && "${REPO_PRIVATE}" == true ]] || die "PUT environments/prod with reviewers failed: ${LAST_ERR}"
      skip "required reviewers on prod (PUT environments/prod): ${LAST_ERR}; the plan does not allow them on a private repository"
      api PUT "/repos/${REPO}/environments/${env}" "${body}"
    elif [[ "${MODE}" == apply ]]; then
      have="$(get "/repos/${REPO}/environments/${env}")"
      names="$(jq -r '[.protection_rules[]? | select(.type == "required_reviewers") | .reviewers[]?.reviewer.login] | join(", ")' <<<"${have:-${EMPTY}}")"
      note "prod reviewers: ${names:-none}"
      if [[ -z "${names}" ]]; then
        [[ "${REPO_PRIVATE}" == true ]] || die "prod has no required reviewers after the update; the approval gate is missing"
        skip "prod has no required reviewers after the update (private repository); the approval gate is missing"
      fi
    fi
  else
    api PUT "/repos/${REPO}/environments/${env}" "${body}"
  fi
  policies "${env}"
}

# What GitHub holds for a drift environment, read after the changes: custom branch rules, and the one rule `branch main`.
drift_check() { # env
  reads || return 0
  local env="$1" have rules custom
  have="$(get "/repos/${REPO}/environments/${env}")"
  custom="$(jq -r '.deployment_branch_policy.custom_branch_policies == true' <<<"${have:-${EMPTY}}")" || die "cannot read the answer for the environment ${env}"
  have="$(get "/repos/${REPO}/environments/${env}/deployment-branch-policies?per_page=100")"
  rules="$(jq -r '.branch_policies[]? | (.type // "branch") + " " + .name' <<<"${have:-${EMPTY}}")" || die "cannot read the answer for the deployment rules of ${env}"
  if [[ "${custom}" == true && "${rules}" == "branch main" ]]; then
    note "${env}: only the branch main may use it"
  elif [[ "${MODE}" == apply ]]; then
    die "${env} is not limited to the branch main: store no credential there, and remove one that is there"
  else
    note "${env} is not limited to the branch main yet: store no credential there until --apply has passed"
  fi
}

# --- variables: https://docs.github.com/en/rest/actions/variables ---
upsert_var() { # base-path name value  (base: /repos/R/actions/variables or /repos/R/environments/E/variables)
  local base="$1" name="$2" value="$3" payload
  payload="$(printf '%s' "${value}" | jq -Rsc --arg n "${name}" '{name: $n, value: .}')" # the value goes in on stdin, never in an argument
  local have
  have="$(get "${base}/${name}")"
  if [[ -n "${have}" ]]; then
    backup "${base}/${name}" "${have}"
    api PATCH "${base}/${name}" "${payload}"
  else api POST "${base}" "${payload}"; fi
}

variables() {
  local name env
  for name in "${!VARS[@]}"; do
    if [[ "${REPO_VARS}" == *" ${name} "* ]]; then upsert_var "/repos/${REPO}/actions/variables" "${name}" "${VARS[${name}]}"; fi
  done
  for env in "${ENVS[@]}"; do
    for name in "${!VARS[@]}"; do
      if [[ "${name}" == "ENV_${env}_"* ]]; then upsert_var "/repos/${REPO}/environments/${env}/variables" "${name#"ENV_${env}_"}" "${VARS[${name}]}"; fi
    done
  done
}

# --- the Actions policy: https://docs.github.com/en/rest/actions/permissions ---
actions_policy() {
  local patterns have_sha perm allowed fork
  patterns="$(allowlist | jq -R . | jq -sc .)"
  perm="$(get "/repos/${REPO}/actions/permissions")"
  backup "/repos/${REPO}/actions/permissions" "${perm}"
  # The selected-actions list exists only while allowed_actions is "selected" (the default is "all").
  allowed="$(jq -r '.allowed_actions // empty' <<<"${perm:-${EMPTY}}")" || die "cannot read the answer for the Actions permissions"
  if [[ "${allowed}" == selected ]]; then
    backup "/repos/${REPO}/actions/permissions/selected-actions"
  fi
  backup "/repos/${REPO}/actions/permissions/workflow"
  # The fork approval has three values; the old one is saved when GitHub lets us read it, and the run goes on if not.
  if [[ "${MODE}" == apply ]]; then
    if fork="$(gh api "${GH_ARGS[@]}" "/repos/${REPO}/actions/permissions/fork-pr-contributor-approval" 2>"${ERRF}")"; then
      backup "/repos/${REPO}/actions/permissions/fork-pr-contributor-approval" "${fork}"
    elif grep -qE 'HTTP (403|404|409|422)' "${ERRF}"; then
      note "fork pull request approval: old value not saved (the read was refused: $(tr '\n' ' ' <"${ERRF}"))"
    else
      die "GET fork-pr-contributor-approval failed: $(cat "${ERRF}")" # nothing has been sent yet
    fi
  fi
  if ! try PUT "/repos/${REPO}/actions/permissions" '{"enabled": true, "allowed_actions": "selected", "sha_pinning_required": true}'; then
    [[ "${LAST_ERR}" == *422* ]] || die "PUT actions/permissions failed: ${LAST_ERR}"
    skip "sha_pinning_required was refused (422): ${LAST_ERR}"
    api PUT "/repos/${REPO}/actions/permissions" '{"enabled": true, "allowed_actions": "selected"}'
  fi
  api PUT "/repos/${REPO}/actions/permissions/selected-actions" "$(jq -nc --argjson p "${patterns}" '{github_owned_allowed: false, verified_allowed: false, patterns_allowed: $p}')"
  api PUT "/repos/${REPO}/actions/permissions/workflow" '{"default_workflow_permissions": "read", "can_approve_pull_request_reviews": false}'
  soft "fork pull request approval" PUT "/repos/${REPO}/actions/permissions/fork-pr-contributor-approval" '{"approval_policy": "all_external_contributors"}'
  if reads; then
    have_sha="$(get "/repos/${REPO}/actions/permissions" | jq -r '.sha_pinning_required | if . == null then "unknown" else tostring end')"
    note "sha_pinning_required is now: ${have_sha}"
  fi
}

# --- repository security and the template flag: https://docs.github.com/en/rest/repos/repos ---
repo_security() {
  # The repository record holds the merge settings and, for an admin, security_and_analysis. temp_clone_token is a
  # temporary read credential: it is never written.
  local rec
  rec="$(get "/repos/${REPO}")"
  if [[ -n "${rec}" ]]; then
    rec="$(jq 'del(.. | objects | .temp_clone_token)' <<<"${rec}")" || die "cannot read the answer for the repository record"
    backup "/repos/${REPO}" "${rec}"
  fi
  soft "secret scanning and push protection" PATCH "/repos/${REPO}" '{"security_and_analysis": {"secret_scanning": {"status": "enabled"}, "secret_scanning_push_protection": {"status": "enabled"}}}'
  soft "private vulnerability reporting" PUT "/repos/${REPO}/private-vulnerability-reporting"
  # Dependabot is limited to security updates (.github/dependabot.yml): these two switch them on. The alerts switch is not saved (a plain flag); security updates are in the saved repository record for an admin.
  soft "Dependabot alerts" PUT "/repos/${REPO}/vulnerability-alerts"
  soft "Dependabot security updates" PUT "/repos/${REPO}/automated-security-fixes"
  soft "immutable releases" PUT "/repos/${REPO}/immutable-releases"
  # Squash merges only, the pull request title as the commit title: the shared CI lints it, release-please reads it.
  api PATCH "/repos/${REPO}" '{"allow_squash_merge": true, "allow_merge_commit": false, "allow_rebase_merge": false, "squash_merge_commit_title": "PR_TITLE", "squash_merge_commit_message": "PR_BODY", "allow_auto_merge": true, "allow_update_branch": true}'
  if ((TEMPLATE)); then api PATCH "/repos/${REPO}" '{"is_template": true}'; fi
}

# --- the breaking-change label (read by the api-compat job; wiki/api-lifecycle.md): https://docs.github.com/en/rest/issues/labels ---
LABEL_NAME="breaking-change"
labels() {
  local have payload
  payload="$(jq -nc --arg n "${LABEL_NAME}" '{name: $n, color: "b60205", description: "A deliberate breaking change to the API contract; lets the oasdiff gate pass"}')"
  have="$(get "/repos/${REPO}/labels/${LABEL_NAME}")"
  if [[ -n "${have}" ]]; then
    backup "/repos/${REPO}/labels/${LABEL_NAME}" "${have}"
    api PATCH "/repos/${REPO}/labels/${LABEL_NAME}" "${payload}"
  else
    api POST "/repos/${REPO}/labels" "${payload}"
  fi
}

# --- GitHub Pages for the docs site (docs-site.yml), Source: GitHub Actions: https://docs.github.com/en/rest/pages/pages ---
# Created when missing (a plan that refuses Pages, as for some private repositories, is a skip). A site that already
# builds from a branch (a gh-pages Helm index, say) is left as it is, with a skip that says how to switch on purpose;
# until Pages builds from GitHub Actions, docs-site.yml deploys nothing, with a notice.
pages() {
  local have build
  have="$(get "/repos/${REPO}/pages")"
  if [[ -z "${have}" ]]; then
    soft "GitHub Pages" POST "/repos/${REPO}/pages" '{"build_type": "workflow"}'
  else
    build="$(jq -r '.build_type // empty' <<<"${have}")"
    [[ "${build}" == workflow ]] ||
      skip "GitHub Pages builds from a branch (build_type ${build:-unknown}), left as it is; to publish the docs site instead, set Settings > Pages > Source to GitHub Actions (wiki/github-pages-setup.md)"
  fi
}

secrets_list() {
  cat >&2 <<'LIST'
# Secrets are never set by this script. Set by hand (Settings -> Environments, or gh secret set --env):
#   release:     RELEASE_APP_PRIVATE_KEY  (the release GitHub App's private key)
#   dev/qa/prod, only with DEPLOY_MODE=kubeconfig: KUBECONFIG_B64
#   drift-<env>, only with DEPLOY_MODE=kubeconfig: DRIFT_KUBECONFIG_B64 (never the deployer's; first --drift --apply)
#   Instead of a variable, as an environment secret (a public repository's logs show variables, not secrets):
#     dev/qa/prod: GCP_WIF_PROVIDER GCP_DEPLOYER_SA GCP_PROJECT_ID GKE_CLUSTER GKE_LOCATION EDGE_DOMAIN TRUSTED_PROXY_CIDRS
#     drift-<env>: DRIFT_WIF_PROVIDER DRIFT_SA (and the same ones as above that the drift render and login read)
#     preview: PREVIEW_DOMAIN (and the cluster ones)
#   prod, only if the site deploy is used: CLOUDFLARE_API_TOKEN (and the optional R2 keys)
#   ai-review (an environment you create), only with PR_AGENT_ENABLED=true: ANTHROPIC_KEY
LIST
}

echo "# github-settings: ${REPO}, mode=${MODE}$([[ "${DIFF}" == 1 ]] && echo ', diff')"
preflight
[[ "${MODE}" != apply ]] || note "backups of what is overwritten go to ${RUN_DIR} (made at the first one)"
if [[ -n "${RESOLVED_ID}" ]]; then
  note "${REQUIRED_CHECK}: pinned app id ${REQUIRED_CHECK_APP_ID}; resolved ${APP_SLUG:-unnamed} (id ${RESOLVED_ID})"
else
  note "${REQUIRED_CHECK}: pinned app id ${REQUIRED_CHECK_APP_ID}; resolved: none"
fi
CHANGING=1
actions_policy
repo_security
main_ruleset
tag_ruleset
for e in "${ENVS[@]}"; do environment "${e}"; done
for e in ${DRIFT_ENVS[@]+"${DRIFT_ENVS[@]}"}; do drift_check "${e}"; done
variables
labels
pages
secrets_list
FINISHED=1
if ((${#SKIPS[@]})); then
  echo "# SKIPPED (${#SKIPS[@]}):" >&2
  printf '#   %s\n' "${SKIPS[@]}" >&2
  exit 3
fi
