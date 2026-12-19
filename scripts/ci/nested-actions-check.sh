#!/usr/bin/env bash
# nested-actions-check.sh — every action a pinned composite action calls must be in the Actions allow-list.
#
# GitHub's allowed-actions policy also checks the `uses:` inside a composite action (actions/attest-sbom calls
# actions/attest, for one). The allow-list (scripts/github-settings.sh --print-allowlist) is built from our own
# `uses:` lines plus a short list of these nested actions, so a pin bump that adds a nested action would fail
# the release jobs on main. This check finds it first: for every SHA-pinned `uses:` in .github/workflows and
# .github/actions it reads that action's action.yml (or action.yaml) at the pinned SHA, collects the nested
# non-local `uses:` (./ and docker:// skipped), follows those one more level, and fails for any whose owner/repo
# is not in the allow-list. A fetch that fails after its retries is an error, never a pass.
#
# Usage: scripts/ci/nested-actions-check.sh
# Env:   GITHUB_TOKEN              optional, read-only; lifts the rate limit only; sent as a header to raw.githubusercontent.com.
#        NESTED_ACTIONS_FIXTURES   a directory of <owner>/<repo>[/<subpath>]/action.yml files read instead of the network (tests).
#        NESTED_ACTIONS_ROOT       the tree whose .github is scanned (default: the repository root; tests).
# Exit codes: 0 covered, 1 a nested action is missing from the allow-list or a fetch failed, 2 usage.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$HERE/../.." && pwd -P)"
ROOT="${NESTED_ACTIONS_ROOT:-$REPO_ROOT}"
FIXTURES="${NESTED_ACTIONS_FIXTURES:-}"
(($# == 0)) || { echo "usage: nested-actions-check.sh (no arguments)" >&2; exit 2; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
HDR=()
if [[ -z "$FIXTURES" && -n "${GITHUB_TOKEN:-}" ]]; then
  # A header file, so the token is in neither the command line nor the output.
  (umask 077; printf 'Authorization: Bearer %s\n' "$GITHUB_TOKEN" >"$TMP/hdr")
  HDR=(-H "@$TMP/hdr")
fi

USES_RE='^[[:space:]-]*uses:[[:space:]]*["'"'"']?([A-Za-z0-9_-][A-Za-z0-9_.-]*/[A-Za-z0-9_.-]+(/[A-Za-z0-9_./-]+)?)@([A-Za-z0-9_./-]+)'

# fetch_file OWNER REPO SUBPATH REF NAME -> body on stdout; status 0 found, 44 absent, other = failed.
fetch_file() {
  local o="$1" r="$2" sub="$3" ref="$4" name="$5" path
  path="${sub:+$sub/}$name"
  if [[ -n "$FIXTURES" ]]; then
    [[ -f "$FIXTURES/$o/$r/$path" ]] || return 44
    cat "$FIXTURES/$o/$r/$path"
    return 0
  fi
  local url="https://raw.githubusercontent.com/$o/$r/$ref/$path" code
  # The repo's download convention (scripts/tools.sh): bounded retries, a connect timeout and a stall limit. No -f, so a
  # 404 (try action.yaml) is told apart from an outage; curl retries 429 and 5xx itself; --max-time bounds each attempt.
  code="$(curl -sSL --proto '=https' --tlsv1.2 --retry 3 --retry-connrefused --connect-timeout 15 --speed-limit 1024 --speed-time 30 --max-time 60 \
    "${HDR[@]}" -o "$TMP/body" -w '%{http_code}' "$url")" || return 1
  case "$code" in
    200) cat "$TMP/body" ;;
    404) return 44 ;;
    *) echo "error: fetching $o/$r/$path at $ref failed (HTTP $code)" >&2; return 1 ;;
  esac
}

# action_yml SPEC (owner/repo[/sub]@ref) -> action.yml or action.yaml; an error when neither is fetched, or when the body
# is empty or has no top-level runs: (a truncated body or a proxy page must not read as "no nested uses").
action_yml() {
  local spec="$1" ref path o r sub rc body name
  ref="${spec##*@}"; path="${spec%@*}"
  IFS=/ read -r o r sub <<<"$path"
  for name in action.yml action.yaml; do
    rc=0
    body="$(fetch_file "$o" "$r" "$sub" "$ref" "$name")" || rc=$?
    if ((rc == 0)); then
      if ! grep -qE '^runs:' <<<"$body"; then
        echo "error: $o/$r${sub:+/$sub} at $ref: $name is empty or has no top-level runs:; refusing to treat it as having no nested uses" >&2
        return 1
      fi
      printf '%s\n' "$body"
      return 0
    fi
    ((rc == 44)) || return 1
  done
  echo "error: no action.yml or action.yaml for $path at $ref" >&2
  return 1
}

# uses_of: the non-local, non-docker `uses:` specs (path@ref) in the text on stdin.
uses_of() {
  local line
  while IFS= read -r line; do
    if [[ "$line" =~ $USES_RE ]]; then printf '%s@%s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[3]}"; fi
  done
}

# The allow-list, as owner/repo.
ALLOWED="$("$REPO_ROOT/scripts/github-settings.sh" --print-allowlist)"
[[ -n "$ALLOWED" ]] || { echo "error: --print-allowlist printed nothing" >&2; exit 1; }
# allowed OWNER/REPO[/SUB]: the full path must be listed (owner/repo@* is not known to cover a subpath action).
allowed() { grep -qxF "$1@*" <<<"$ALLOWED"; }

# The SHA-pinned actions our workflows and composite actions use.
mapfile -t PINNED < <(
  { grep -rhE '^[[:space:]-]*uses:' "$ROOT/.github/workflows" "$ROOT/.github/actions" 2>/dev/null || true; } |
    uses_of | grep -E '@[0-9a-f]{40}$' | LC_ALL=C sort -u
)
((${#PINNED[@]})) || { echo "error: no SHA-pinned uses: found under $ROOT/.github" >&2; exit 1; }

fail=0
declare -A SEEN
for wrapper in "${PINNED[@]}"; do
  yml="$(action_yml "$wrapper")" || exit 1
  while IFS= read -r nested; do
    [[ -n "$nested" ]] || continue
    chain="${wrapper%@*} -> ${nested%@*}"
    nest_repo="${nested%@*}"
    if ! allowed "$nest_repo" && [[ -z "${SEEN[$chain]:-}" ]]; then
      SEEN[$chain]=1
      echo "error: ${wrapper%@*} calls ${nested%@*}, which is not in the Actions allow-list (its full path must be listed); GitHub checks nested uses: too, so the job would fail." >&2
      echo "       Fix: add $nest_repo to NESTED_ACTIONS in scripts/github-settings.sh, then re-run that script with --apply." >&2
      fail=1
    fi
    # One more level.
    yml2="$(action_yml "$nested")" || exit 1
    while IFS= read -r deeper; do
      [[ -n "$deeper" ]] || continue
      chain2="${wrapper%@*} -> ${nested%@*} -> ${deeper%@*}"
      nest2="${deeper%@*}"
      if ! allowed "$nest2" && [[ -z "${SEEN[$chain2]:-}" ]]; then
        SEEN[$chain2]=1
        echo "error: ${nested%@*} (called by ${wrapper%@*}) calls ${deeper%@*}, which is not in the Actions allow-list." >&2
        echo "       Fix: add $nest2 to NESTED_ACTIONS in scripts/github-settings.sh, then re-run that script with --apply." >&2
        fail=1
      fi
    done < <(uses_of <<<"$yml2")
  done < <(uses_of <<<"$yml")
done
((fail == 0)) || exit 1
echo "nested actions: all ${#PINNED[@]} pinned actions call only allow-listed actions"
