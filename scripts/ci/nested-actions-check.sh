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
# owner/repo[/path] is not in the allow-list, naming the whole chain. ./ and docker:// are skipped; any other value
# that is not OWNER/REPO[/PATH]@REF, or not a string, is an error naming the file. A file that yq cannot read, or
# that holds several YAML documents, or a fetch that fails after its retries, is an error, never a pass.
#
# Usage: scripts/ci/nested-actions-check.sh [-h|--help]
# Env:   GITHUB_TOKEN              optional, read-only; lifts the rate limit only; sent as a header to raw.githubusercontent.com.
#        NESTED_ACTIONS_FIXTURES   a directory of <owner>/<repo>[/<subpath>]/action.yml files read instead of the network (tests).
#        NESTED_ACTIONS_ROOT       the tree whose .github is scanned (default: the repository root; tests).
# Needs: the pinned yq (scripts/tools.sh install yq), and curl unless NESTED_ACTIONS_FIXTURES is set.
# Exit codes: 0 covered; 1 a nested action is missing from the allow-list, a file cannot be read or a fetch failed;
# 2 usage; 127 a tool is missing; 130 on INT; 143 on TERM.
set -Eeuo pipefail
set -o errtrace

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$HERE/../.." && pwd -P)"
# shellcheck source=/dev/null
source "$REPO_ROOT/scripts/lib/common.sh"
# shellcheck source=/dev/null
source "$REPO_ROOT/scripts/lib/yq.sh"
trap 'lib_err_trap "nested-actions-check" "${LINENO}" "${BASH_COMMAND}" "$?"' ERR

usage() { sed -n '/^# Usage:/,/^# Exit codes:/s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"; }
case "${1:-}" in
  -h|--help) usage; exit 0 ;;
esac
(($# == 0)) || { echo "usage: nested-actions-check.sh (no arguments)" >&2; usage >&2; exit 2; }

ROOT="${NESTED_ACTIONS_ROOT:-$REPO_ROOT}"
FIXTURES="${NESTED_ACTIONS_FIXTURES:-}"
MAX_ACTIONS=200

need_tool yq grep sort mktemp find
[[ -n "$FIXTURES" ]] || need_tool curl
yq::require_pinned "$REPO_ROOT" || exit 1

TMP="$(mktemp -d)"
exit_hook_add rm -rf "$TMP"
HDR=()
if [[ -z "$FIXTURES" && -n "${GITHUB_TOKEN:-}" ]]; then
  # A header file, so the token is in neither the command line nor the output.
  (umask 077; printf 'Authorization: Bearer %s\n' "$GITHUB_TOKEN" >"$TMP/hdr")
  HDR=(-H "@$TMP/hdr")
fi

# A value of `uses:` as JSON (what yq prints) and its two readable forms.
LOCAL_RE='^"(\./[^"\\]*|docker://[^"\\]*)"$'
ACTION_RE='^"([A-Za-z0-9_-][A-Za-z0-9_.-]*/[A-Za-z0-9_.-]+(/[A-Za-z0-9_./-]+)?)@([A-Za-z0-9_./-]+)"$'

# fetch_file OWNER REPO SUBPATH REF NAME -> body in $TMP/body; status 0 found, 44 absent, other = failed.
fetch_file() {
  local o="$1" r="$2" sub="$3" ref="$4" name="$5" path
  path="${sub:+$sub/}$name"
  if [[ -n "$FIXTURES" ]]; then
    [[ -f "$FIXTURES/$o/$r/$path" ]] || return 44
    cp "$FIXTURES/$o/$r/$path" "$TMP/body"
    return 0
  fi
  local url="https://raw.githubusercontent.com/$o/$r/$ref/$path" code
  # The repo's download convention (scripts/tools.sh): bounded retries, a connect timeout and a stall limit. No -f, so a
  # 404 (try action.yaml) is told apart from an outage; curl retries 429 and 5xx itself; --max-time bounds each attempt.
  code="$(curl -sSL --proto '=https' --tlsv1.2 --retry 3 --retry-connrefused --connect-timeout 15 --speed-limit 1024 --speed-time 30 --max-time 60 \
    "${HDR[@]}" -o "$TMP/body" -w '%{http_code}' "$url")" || return 1
  case "$code" in
    200) ;;
    404) return 44 ;;
    *) echo "error: fetching $o/$r/$path at $ref failed (HTTP $code)" >&2; return 1 ;;
  esac
}

# yaml_ok FILE LABEL: one YAML document that yq can read; otherwise a message naming LABEL, status 1.
yaml_ok() {
  local docs
  docs="$(yq 'document_index' "$1" 2>"$TMP/yq.err")" || {
    echo "error: $2 cannot be read as YAML: $(head -n 1 "$TMP/yq.err")" >&2
    return 1
  }
  if [[ "$docs" == *$'\n'* ]]; then
    echo "error: $2 holds several YAML documents; refusing to guess which one counts" >&2
    return 1
  fi
}

# uses_values FILE KIND LABEL: every `uses:` value of a workflow or an action, one JSON value a line, anchors resolved.
uses_values() {
  local file="$1" kind="$2" label="$3" expr
  if [[ "$kind" == workflow ]]; then
    expr='explode(.) | (.jobs[] | select(has("uses")) | .uses), (.jobs[].steps[] | select(has("uses")) | .uses)'
  else
    expr='explode(.) | .runs.steps[] | select(has("uses")) | .uses'
  fi
  yq -o=json -I=0 "$expr" "$file" 2>"$TMP/yq.err" || {
    echo "error: $label: cannot read its uses: $(head -n 1 "$TMP/yq.err")" >&2
    return 1
  }
}

# spec_of VALUE LABEL -> sets SPEC to path@ref, or "" for ./ and docker://; anything else is an error naming LABEL.
spec_of() {
  SPEC=""
  if [[ "$1" =~ $LOCAL_RE ]]; then return 0; fi
  if [[ "$1" =~ $ACTION_RE ]]; then SPEC="${BASH_REMATCH[1]}@${BASH_REMATCH[3]}"; return 0; fi
  echo "error: $2: uses: $1 is not ./PATH, docker://IMAGE or OWNER/REPO[/PATH]@REF" >&2
  return 1
}

# action_yml SPEC (owner/repo[/sub]@ref) -> the action.yml or action.yaml in $TMP/action.yml; an error when neither is
# fetched, or when the body is empty, not YAML, several documents, or has no top-level runs: mapping (a truncated
# body or a proxy page must not read as "no nested uses").
action_yml() {
  local spec="$1" ref path o r sub rc name kind
  ref="${spec##*@}"; path="${spec%@*}"
  IFS=/ read -r o r sub <<<"$path"
  for name in action.yml action.yaml; do
    rc=0
    fetch_file "$o" "$r" "$sub" "$ref" "$name" || rc=$?
    if ((rc == 0)); then
      cp "$TMP/body" "$TMP/action.yml"
      yaml_ok "$TMP/action.yml" "$o/$r${sub:+/$sub} at $ref ($name)" || return 1
      kind="$(yq '.runs | type' "$TMP/action.yml" 2>/dev/null)" || kind=""
      if [[ "$kind" != '!!map' ]]; then
        echo "error: $o/$r${sub:+/$sub} at $ref: $name is empty or has no top-level runs:; refusing to treat it as having no nested uses" >&2
        return 1
      fi
      return 0
    fi
    ((rc == 44)) || return 1
  done
  echo "error: no action.yml or action.yaml for $path at $ref" >&2
  return 1
}

# The allow-list, as owner/repo.
ALLOWED="$("$REPO_ROOT/scripts/github-settings.sh" --print-allowlist)"
[[ -n "$ALLOWED" ]] || { echo "error: --print-allowlist printed nothing" >&2; exit 1; }
# allowed OWNER/REPO[/SUB]: the full path must be listed (owner/repo@* is not known to cover a subpath action).
allowed() { grep -qxF "$1@*" <<<"$ALLOWED"; }

# The SHA-pinned actions our workflows and composite actions use.
[[ -d "$ROOT/.github/workflows" ]] || { echo "error: no $ROOT/.github/workflows folder" >&2; exit 1; }
find "$ROOT/.github/workflows" -type f \( -name '*.yml' -o -name '*.yaml' \) >"$TMP/files" ||
  { echo "error: cannot list $ROOT/.github/workflows" >&2; exit 1; }
sed -i 's/^/workflow /' "$TMP/files"
if [[ -d "$ROOT/.github/actions" ]]; then # a repository may have no composite actions of its own
  find "$ROOT/.github/actions" -type f \( -name action.yml -o -name action.yaml \) >"$TMP/actions" ||
    { echo "error: cannot list $ROOT/.github/actions" >&2; exit 1; }
  sed 's/^/action /' "$TMP/actions" >>"$TMP/files"
fi
LC_ALL=C sort -u "$TMP/files" >"$TMP/sorted"

declare -A PIN=()
while read -r kind file; do
  yaml_ok "$file" "$file" || exit 1
  values="$(uses_values "$file" "$kind" "$file")" || exit 1
  while IFS= read -r value; do
    [[ -n "$value" ]] || continue
    spec_of "$value" "$file" || exit 1
    if [[ "$SPEC" =~ @[0-9a-f]{40}$ ]]; then PIN[$SPEC]=1; fi
  done <<<"$values"
done <"$TMP/sorted"
PINNED=()
if ((${#PIN[@]})); then
  printf '%s\n' "${!PIN[@]}" | LC_ALL=C sort >"$TMP/pinned"
  mapfile -t PINNED <"$TMP/pinned"
fi
((${#PINNED[@]})) || { echo "error: no SHA-pinned uses: found under $ROOT/.github" >&2; exit 1; }

# Follow the calls until no new action appears: a queue and the set of those already read.
fail=0
declare -A SEEN=() READ=()
QUEUE=() CHAINS=()
for wrapper in "${PINNED[@]}"; do
  READ[$wrapper]=1
  QUEUE+=("$wrapper")
  CHAINS+=("${wrapper%@*}")
done
for ((i = 0; i < ${#QUEUE[@]}; i++)); do
  current="${QUEUE[i]}" chain="${CHAINS[i]}"
  cur_path="${current%@*}"
  action_yml "$current" || exit 1
  values="$(uses_values "$TMP/action.yml" action "$chain")" || exit 1
  while IFS= read -r value; do
    [[ -n "$value" ]] || continue
    spec_of "$value" "$chain" || exit 1
    nested="$SPEC"
    [[ -n "$nested" ]] || continue
    nest_path="${nested%@*}"
    edge="$chain -> $nest_path"
    if ! allowed "$nest_path" && [[ -z "${SEEN[$edge]:-}" ]]; then
      SEEN[$edge]=1
      if [[ "$chain" == "$cur_path" ]]; then
        echo "error: $cur_path calls $nest_path, which is not in the Actions allow-list (its full path must be listed); GitHub checks nested uses: too, so the job would fail." >&2
      else
        echo "error: $cur_path (called by ${chain% -> "$cur_path"}) calls $nest_path, which is not in the Actions allow-list." >&2
      fi
      echo "       Fix: add $nest_path to NESTED_ACTIONS in scripts/github-settings.sh, then re-run that script with --apply." >&2
      fail=1
    fi
    if [[ -z "${READ[$nested]:-}" ]]; then
      if ((${#READ[@]} >= MAX_ACTIONS)); then
        echo "error: more than $MAX_ACTIONS different actions are reached from the pinned ones (at $edge); refusing to go on" >&2
        exit 1
      fi
      READ[$nested]=1
      QUEUE+=("$nested")
      CHAINS+=("$edge")
    fi
  done <<<"$values"
done
((fail == 0)) || exit 1
echo "nested actions: all ${#PINNED[@]} pinned actions call only allow-listed actions"
