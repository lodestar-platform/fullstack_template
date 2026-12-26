#!/usr/bin/env bash
# nested-actions-check.sh — every action a pinned action calls, at any depth, must be in the Actions allow-list.
#
# GitHub's allowed-actions policy also checks the `uses:` inside a composite action (actions/attest-sbom calls
# actions/attest, for one). The allow-list (scripts/github-settings.sh --print-allowlist) is built from our own
# `uses:` lines plus a short list of these nested actions, so a pin bump that adds a nested action would fail
# the release jobs on main. This check finds it first. It reads the YAML with the repository's pinned yq (anchors
# resolved), not line by line: in a workflow `jobs.*.uses` and `jobs.*.steps[].uses`, in an action
# `runs.steps[].uses`. For every SHA-pinned `uses:` in .github/workflows and .github/actions it reads that action's
# action.yml (or action.yaml) at the pinned SHA, then the actions that one calls, and so on until no new action
# appears (each file is fetched once; more than 200 different actions is an error). It fails for any whose
# owner/repo[/path] is not in the allow-list, naming the whole chain. The actions that our own workflows and actions
# use must be on the allow-list too (it is built from lines, which miss a flow map or a quoted key). A reference that is
# not a full 40-digit commit fails: for an action GitHub itself refuses it (the repository setting sha_pinning_required);
# for a reusable workflow it is this repository's rule. One exception: a job-level call of a workflow that
# the shared CI's repository (.github/shared-ci.txt) offers to callers, at a final tag vX.Y.Z; it is read at that tag, and its own ./ and $/
# calls mean the same tag. A job-level OWNER/REPO/.github/workflows/FILE.yml@COMMIT is
# fetched as that workflow file and read as one; inside it a job-level `uses: ./.github/workflows/inner.yml` means the
# same repository at the same commit, so it is read too (it counts for the limit and appears in the chain), while a
# step-level `uses: ./path` there means the caller's checkout and is skipped, as is every ./ in our own files.
# In another repository's file `$/PATH` is that repository at the same commit: read and judged like any other call.
# docker:// is skipped; any other value
# that is not OWNER/REPO[/PATH]@REF, or not a string, is an error naming the file. A file that yq cannot read, or
# that holds several YAML documents, or a fetch that fails after its retries, is an error, never a pass.
#
# Usage: scripts/ci/nested-actions-check.sh [-h|--help]
# Env:   GITHUB_TOKEN              optional, read-only; lifts the rate limit only; sent as a header to raw.githubusercontent.com.
#        NESTED_ACTIONS_FIXTURES   a directory of <owner>/<repo>[/<subpath>]/action.yml files read instead of the network (tests).
#        NESTED_ACTIONS_ROOT       the tree whose .github is scanned (default: the repository root; tests).
#        NESTED_ACTIONS_SETTINGS   the script that prints the allow-list (default: scripts/github-settings.sh; tests).
# Needs: the pinned yq (scripts/tools.sh install yq), and curl unless NESTED_ACTIONS_FIXTURES is set.
# Exit codes: 0 covered; 1 a nested action is missing from the allow-list, a file cannot be read or a fetch failed;
# 2 usage; 127 a tool is missing; 130 on INT; 143 on TERM.
set -Eeuo pipefail
set -o errtrace

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "${HERE}/../.." && pwd -P)"
# shellcheck source=/dev/null
source "${REPO_ROOT}/scripts/lib/common.sh"
# shellcheck source=/dev/null
source "${REPO_ROOT}/scripts/lib/yq.sh"
trap 'lib_err_trap "nested-actions-check" "${LINENO}" "${BASH_COMMAND}" "$?"' ERR

usage() { sed -n '/^# Usage:/,/^# Exit codes:/s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"; }
case "${1:-}" in
  -h | --help)
    usage; exit 0
    ;;
esac
(($# == 0)) || {
  echo "usage: nested-actions-check.sh (no arguments)" >&2
  usage >&2; exit 2
}

ROOT="${NESTED_ACTIONS_ROOT:-${REPO_ROOT}}"
FIXTURES="${NESTED_ACTIONS_FIXTURES:-}"
MAX_ACTIONS=200
# The script that prints the allow-list (tests may point this at a stand-in).
SETTINGS="${NESTED_ACTIONS_SETTINGS:-${REPO_ROOT}/scripts/github-settings.sh}"
fail=0

need_tool yq grep sort mktemp find
[[ -n "${FIXTURES}" ]] || need_tool curl
yq::require_pinned "${REPO_ROOT}" || exit 1

TMP="$(mktemp -d)"
exit_hook_add rm -rf "${TMP}"
HDR=()
if [[ -z "${FIXTURES}" && -n "${GITHUB_TOKEN:-}" ]]; then
  # A header file, so the token is in neither the command line nor the output.
  (
    umask 077
    printf 'Authorization: Bearer %s\n' "${GITHUB_TOKEN}" >"${TMP}/hdr"
  )
  HDR=(-H "@${TMP}/hdr")
fi

# A value of `uses:` as JSON (what yq prints) and its two readable forms.
LOCAL_RE='^"(\./[^"\\]*|docker://[^"\\]*)"$'
ACTION_RE='^"([A-Za-z0-9_-][A-Za-z0-9_.-]*/[A-Za-z0-9_.-]+(/[A-Za-z0-9_./-]+)?)@([A-Za-z0-9_./-]+)"$'

# fetch_file OWNER REPO SUBPATH REF NAME -> body in $TMP/body; status 0 found, 44 absent, other = failed.
fetch_file() {
  local o="$1" r="$2" sub="$3" ref="$4" name="$5" path
  path="${sub:+${sub}/}${name}"
  if [[ -n "${FIXTURES}" ]]; then
    [[ -f "${FIXTURES}/${o}/${r}/${path}" ]] || return 44
    cp "${FIXTURES}/${o}/${r}/${path}" "${TMP}/body"
    return 0
  fi
  local at="${ref}" code
  # A shared workflow's tag as a tag: a branch of the same name is not taken.
  [[ "${o}/${r}" != "${SHARED_REPOSITORY}" || ! "${ref}" =~ ^${FINAL_TAG}$ ]] || at="refs/tags/${ref}"
  local url="https://raw.githubusercontent.com/${o}/${r}/${at}/${path}"
  # The repo's download convention (scripts/tools.sh): bounded retries, a connect timeout and a stall limit. No -f, so a
  # 404 (try action.yaml) is told apart from an outage; curl retries 429 and 5xx itself; --max-time bounds each attempt.
  code="$(curl -sSL --proto '=https' --tlsv1.2 --retry 7 --retry-connrefused --connect-timeout 15 --speed-limit 1024 --speed-time 30 --max-time 60 \
    "${HDR[@]}" -o "${TMP}/body" -w '%{http_code}' "${url}")" || return 1
  case "${code}" in
    200) ;;
    404) return 44 ;;
    *)
      echo "error: fetching ${o}/${r}/${path} at ${ref} failed (HTTP ${code})" >&2; return 1
      ;;
  esac
}

# yaml_ok FILE LABEL: one YAML document that yq can read; otherwise a message naming LABEL, status 1.
yaml_ok() {
  local docs
  docs="$(yq 'document_index' "$1" 2>"${TMP}/yq.err")" || {
    echo "error: $2 cannot be read as YAML: $(head -n 1 "${TMP}/yq.err")" >&2
    return 1
  }
  if [[ "${docs}" == *$'\n'* ]]; then
    echo "error: $2 holds several YAML documents; refusing to guess which one counts" >&2
    return 1
  fi
}

# uses_values FILE KIND LABEL: every `uses:` value of a workflow or an action, one JSON value a line, anchors resolved.
uses_values() {
  local file="$1" kind="$2" label="$3" expr
  if [[ "${kind}" == jobs ]]; then
    expr='explode(.) | .jobs[] | select(has("uses")) | .uses'
  elif [[ "${kind}" == workflow ]]; then
    expr='explode(.) | (.jobs[] | select(has("uses")) | .uses), (.jobs[].steps[] | select(has("uses")) | .uses)'
  else
    expr='explode(.) | .runs.steps[] | select(has("uses")) | .uses'
  fi
  yq -o=json -I=0 "${expr}" "${file}" 2>"${TMP}/yq.err" || {
    echo "error: ${label}: cannot read its uses: $(head -n 1 "${TMP}/yq.err")" >&2
    return 1
  }
}

# The shared workflows that a job may call by a final tag. infra/security/ci_hardening_lint.py holds the list
# (SHARED_WORKFLOWS); a test compares this copy with it.
NUMBER='(0|[1-9][0-9]*)'
SHARED_REPOSITORY="$(grep -xE '[A-Za-z0-9_-]+/[A-Za-z0-9_-]+' "${REPO_ROOT}/.github/shared-ci.txt" 2>/dev/null)" ||
  SHARED_REPOSITORY='no shared CI'
SHARED_WORKFLOWS='reusable-ci|reusable-build-sign-attest|reusable-chart-release|reusable-override-report'
FINAL_TAG="v${NUMBER}\.${NUMBER}\.${NUMBER}"
SHARED_RE="^${SHARED_REPOSITORY}/\.github/workflows/(${SHARED_WORKFLOWS})\.yml@${FINAL_TAG}\$"

# spec_of VALUE LABEL [LEVEL] -> sets SPEC to path@ref, or "" for ./ and docker://; anything else is an error naming LABEL.
# A ref that is not a full commit (40 hex digits) is an error too, but the check goes on (fail=1): the repository
# setting sha_pinning_required makes GitHub refuse such a reference at run time. LEVEL job: a shared workflow at a
# final tag is fine; LEVEL same: the reference stands for a ./ or $/ of such a workflow. Both set TAGGED=1.
spec_of() {
  SPEC="" TAGGED=0
  if [[ "$1" =~ ${LOCAL_RE} ]]; then return 0; fi
  if [[ "$1" =~ ${ACTION_RE} ]]; then
    local apath="${BASH_REMATCH[1]}" aref="${BASH_REMATCH[3]}"
    SPEC="${apath}@${aref}"
    if [[ "${3:-}" == same || ("${3:-}" == job && "${SPEC}" =~ ${SHARED_RE}) ]]; then
      TAGGED=1
    elif [[ ! "${aref}" =~ ^[0-9a-f]{40}$ ]]; then
      if [[ "${apath}" =~ ^[^/]+/[^/]+/\.github/workflows/[^/]+\.ya?ml$ ]]; then
        echo "error: $2: uses: ${SPEC} is not pinned to a full commit (40 hex digits); this repository requires it for a reusable workflow too (GitHub's own rule covers actions only). By tag, only a job may call ${SHARED_REPOSITORY}'s (${SHARED_WORKFLOWS}).yml at vX.Y.Z." >&2
      else
        echo "error: $2: uses: ${SPEC} is not pinned to a full commit (40 hex digits); the repository setting sha_pinning_required makes GitHub refuse it at run time." >&2
      fi
      fail=1
    fi
    return 0
  fi
  echo "error: $2: uses: $1 is not ./PATH, docker://IMAGE or OWNER/REPO[/PATH]@REF" >&2
  return 1
}

# remote_yml SPEC (owner/repo[/sub]@ref) -> the file in $TMP/action.yml and KIND (action or workflow). A path of the form
# OWNER/REPO/.github/workflows/FILE.yml is fetched as that file and read as a workflow; any other is an action.yml or
# action.yaml. An error when nothing is fetched, or when the body is empty, not YAML, several documents, or has no
# top-level runs: (jobs: for a workflow) mapping (a truncated body or a proxy page must not read as "no nested uses").
remote_yml() {
  local spec="$1" ref path o r sub rc name kind names top
  ref="${spec##*@}"
  path="${spec%@*}"
  IFS=/ read -r o r sub <<<"${path}"
  if [[ "${path}" =~ ^[^/]+/[^/]+/(\.github/workflows)/([^/]+\.ya?ml)$ ]]; then
    KIND=workflow top=jobs sub="${BASH_REMATCH[1]}" names="${BASH_REMATCH[2]}"
  else
    KIND=action top=runs names="action.yml action.yaml"
  fi
  for name in ${names}; do
    rc=0
    fetch_file "${o}" "${r}" "${sub}" "${ref}" "${name}" || rc=$?
    if ((rc == 0)); then
      cp "${TMP}/body" "${TMP}/action.yml"
      yaml_ok "${TMP}/action.yml" "${o}/${r}${sub:+/${sub}} at ${ref} (${name})" || return 1
      kind="$(yq ".${top} | type" "${TMP}/action.yml" 2>/dev/null)" || kind=""
      if [[ "${kind}" != '!!map' ]]; then
        echo "error: ${o}/${r}${sub:+/${sub}} at ${ref}: ${name} is empty or has no top-level ${top}:; refusing to treat it as having no nested uses" >&2
        return 1
      fi
      return 0
    fi
    ((rc == 44)) || return 1
  done
  echo "error: no ${names// / or } for ${path} at ${ref}" >&2
  return 1
}

# The allow-list, as owner/repo.
ALLOWED="$("${SETTINGS}" --print-allowlist)"
[[ -n "${ALLOWED}" ]] || {
  echo "error: --print-allowlist printed nothing" >&2; exit 1
}
# allowed OWNER/REPO[/SUB]: the full path must be listed (owner/repo@* is not known to cover a subpath action).
allowed() { grep -qxF "$1@*" <<<"${ALLOWED}"; }

# The SHA-pinned actions our workflows and composite actions use.
[[ -d "${ROOT}/.github/workflows" ]] || {
  echo "error: no ${ROOT}/.github/workflows folder" >&2; exit 1
}
find "${ROOT}/.github/workflows" -type f \( -name '*.yml' -o -name '*.yaml' \) >"${TMP}/files" ||
  {
    echo "error: cannot list ${ROOT}/.github/workflows" >&2; exit 1
  }
sed -i 's/^/workflow /' "${TMP}/files"
if [[ -d "${ROOT}/.github/actions" ]]; then # a repository may have no composite actions of its own
  find "${ROOT}/.github/actions" -type f \( -name action.yml -o -name action.yaml \) >"${TMP}/actions" ||
    {
      echo "error: cannot list ${ROOT}/.github/actions" >&2; exit 1
    }
  sed 's/^/action /' "${TMP}/actions" >>"${TMP}/files"
fi
LC_ALL=C sort -u "${TMP}/files" >"${TMP}/sorted"

declare -A PIN=() SEEN=() READ=() DERIVED=()
while read -r kind file; do
  yaml_ok "${file}" "${file}" || exit 1
  values="$(uses_values "${file}" "${kind}" "${file}")" || exit 1
  # The values are the jobs' calls first, then the steps'.
  jobs="" left=0
  if [[ "${kind}" == workflow ]]; then jobs="$(uses_values "${file}" jobs "${file}")" || exit 1; fi
  [[ -z "${jobs}" ]] || { left="${jobs//[!$'\n']/}" && left=$((${#left} + 1)); }
  while IFS= read -r value; do
    [[ -n "${value}" ]] || continue
    level=step
    if ((left > 0)); then level=job left=$((left - 1)); fi
    spec_of "${value}" "${file}" "${level}" || exit 1
    [[ -n "${SPEC}" ]] || continue
    # Our own actions must be on the allow-list too: the list is built from lines, which miss a flow map or a quoted key.
    if ! allowed "${SPEC%@*}" && [[ -z "${SEEN["own ${file} ${SPEC%@*}"]:-}" ]]; then
      SEEN["own ${file} ${SPEC%@*}"]=1
      echo "error: ${file} uses ${SPEC%@*}, which is not in the Actions allow-list; GitHub would refuse the job." >&2
      echo "       Fix: make scripts/github-settings.sh list it (it reads uses: lines only), then re-run that script with --apply." >&2
      fail=1
    fi
    if ((TAGGED)) || [[ "${SPEC}" =~ @[0-9a-f]{40}$ ]]; then PIN[${SPEC}]=1; fi
  done <<<"${values}"
done <"${TMP}/sorted"
PINNED=()
if ((${#PIN[@]})); then
  printf '%s\n' "${!PIN[@]}" | LC_ALL=C sort >"${TMP}/pinned"
  mapfile -t PINNED <"${TMP}/pinned"
fi
((${#PINNED[@]})) || {
  echo "error: no SHA-pinned uses: found under ${ROOT}/.github" >&2; exit 1
}

# Follow the calls until no new action appears: a queue and the set of those already read.
QUEUE=() CHAINS=()
for wrapper in "${PINNED[@]}"; do
  READ[${wrapper}]=1
  QUEUE+=("${wrapper}")
  CHAINS+=("${wrapper%@*}")
done
# enqueue NESTED EDGE: read NESTED later, once, within the limit.
enqueue() {
  if [[ -n "${READ[$1]:-}" ]]; then return 0; fi
  if ((${#READ[@]} >= MAX_ACTIONS)); then
    echo "error: more than ${MAX_ACTIONS} different actions are reached from the pinned ones (at $2); refusing to go on" >&2
    exit 1
  fi
  READ[$1]=1
  QUEUE+=("$1")
  CHAINS+=("$2")
}
for ((i = 0; i < ${#QUEUE[@]}; i++)); do
  current="${QUEUE[i]}" chain="${CHAINS[i]}"
  cur_path="${current%@*}"
  remote_yml "${current}" || exit 1
  values="$(uses_values "${TMP}/action.yml" "${KIND}" "${chain}")" || exit 1
  # What ./ and $/ stand for, when the file that holds them is ours at a final tag.
  DERIVED=()
  own_tag=0
  [[ ! "${current}" =~ ^${SHARED_REPOSITORY}/[^@]+@${FINAL_TAG}$ ]] || own_tag=1
  # In a reusable workflow of another repository a job-level ./.github/workflows/F.yml is that repository at the same
  # commit: judged and read like any other call.
  if [[ "${KIND}" == workflow ]]; then
    jobs="$(uses_values "${TMP}/action.yml" jobs "${chain}")" || exit 1
    IFS=/ read -r owner repo _ <<<"${cur_path}"
    while IFS= read -r value; do
      [[ "${value}" =~ ^\"\./\.github/workflows/([^\"\\/]+\.ya?ml)\"$ ]] || continue
      derived="\"${owner}/${repo}/.github/workflows/${BASH_REMATCH[1]}@${current##*@}\""
      values+=$'\n'"${derived}"
      DERIVED[${derived}]=1
    done <<<"${jobs}"
  fi
  while IFS= read -r value; do
    [[ -n "${value}" ]] || continue
    # `$/PATH` there is that repository at the same commit.
    if [[ "${value}" =~ ^\"\$/([^\"\\]+)\"$ ]]; then
      IFS=/ read -r owner repo _ <<<"${cur_path}"
      value="\"${owner}/${repo}/${BASH_REMATCH[1]}@${current##*@}\""
      DERIVED[${value}]=1
    fi
    level=step
    if ((own_tag)) && [[ -n "${DERIVED[${value}]:-}" ]]; then level=same; fi
    spec_of "${value}" "${chain}" "${level}" || exit 1
    nested="${SPEC}"
    [[ -n "${nested}" ]] || continue
    nest_path="${nested%@*}"
    edge="${chain} -> ${nest_path}"
    if ! allowed "${nest_path}" && [[ -z "${SEEN[${edge}]:-}" ]]; then
      SEEN[${edge}]=1
      if [[ "${chain}" == "${cur_path}" ]]; then
        echo "error: ${cur_path} calls ${nest_path}, which is not in the Actions allow-list (its full path must be listed); GitHub checks nested uses: too, so the job would fail." >&2
      else
        echo "error: ${cur_path} (called by ${chain% -> "${cur_path}"}) calls ${nest_path}, which is not in the Actions allow-list." >&2
      fi
      # A shared workflow's own actions are listed in the file; a pinned action's in the script.
      where="${nest_path} to NESTED_ACTIONS in scripts/github-settings.sh"
      [[ "${chain%% -> *}" != */.github/workflows/* ]] || where="${nest_path}@* to .github/allowed-actions.txt"
      echo "       Fix: add ${where}, then re-run scripts/github-settings.sh with --apply." >&2
      fail=1
    fi
    enqueue "${nested}" "${edge}"
  done <<<"${values}"
done
((fail == 0)) || exit 1
echo "nested actions: all ${#PINNED[@]} pinned actions call only allow-listed actions"
