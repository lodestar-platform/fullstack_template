#!/usr/bin/env bash
# preview-cleanup.sh — remove pull request previews from the preview namespace (.github/workflows/preview.yml).
#
#   preview-cleanup.sh --pr N   remove the preview of pull request N (closed, or its `preview` label removed)
#   preview-cleanup.sh --sweep  remove every preview whose pull request is not open (OPEN_PRS) or whose
#                               last deploy is older than PREVIEW_TTL_DAYS
#
# A preview is the Helm release <SERVICE_NAME>-pr-<N> in <SERVICE_NAME>-preview (scripts/ci/deploy-env.sh,
# DEPLOY_ENV=preview). Removing one uninstalls the release, then deletes what Helm keeps: its migration
# Jobs (helm.sh/resource-policy keep) in the preview namespace and its PostgreSQL volume (a StatefulSet's
# claim) in the preview database namespace, both by the release's app.kubernetes.io/instance label.
# It runs as the preview deployer, whose rights end at those two namespaces (infra/k8s/bootstrap), and it
# refuses any other namespace and any release name that is not <SERVICE_NAME>-pr-<N>.
#
# When the script cannot be sure that a preview should go, it keeps it and says why, or it stops. Every
# input is checked before the first call to helm or kubectl. helm and kubectl (and jq for --sweep) must be
# on the PATH: if not, it exits 127 and names them. A release is "not there" only when helm says
# `release: not found`; any other failure of `helm status` stops that preview with helm's last line.
#
# Env: SERVICE_NAME (required); NAMESPACE (optional, and then it must be <SERVICE_NAME>-preview);
# OPEN_PRS (--sweep, required: the open pull request numbers, separated by commas, blanks, tabs or line
# breaks, each one a whole number from 1; write the word `none` when no pull request is open; an empty
# or unset value is refused, because a lost list looks like an empty one and every preview would go);
# OPEN_PRS_LISTED_AT (--sweep, optional: when the list was made, in seconds since 1970; a release deployed
# at or after that time is kept, because it may belong to a pull request opened since; a time more than
# five minutes in the future is refused); the sweep also
# reads each release again just before it removes it, and keeps it if it was deployed again meanwhile;
# PREVIEW_TTL_DAYS (7; one to four digits, read as decimal; 0 removes every preview);
# DEPLOY_TIMEOUT (5m; the old name HELM_TIMEOUT is still read); DB_SUFFIX (db, the chart's namespaces.dbSuffix).
set -Eeuo pipefail

fail() { echo "::error::$*" >&2; exit 1; }
usage() { sed -n '3,4p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2; exit 2; }

[[ -n "${SERVICE_NAME:-}" ]] || fail "SERVICE_NAME is required"
expected="${SERVICE_NAME}-preview"
NAMESPACE="${NAMESPACE:-$expected}"
[[ "$NAMESPACE" == "$expected" ]] || fail "refusing namespace ${NAMESPACE}: previews live in ${expected} only"
DB_NAMESPACE="${NAMESPACE}-${DB_SUFFIX:-db}"
# HELM_TIMEOUT is the old name of DEPLOY_TIMEOUT; it is read for one minor release.
[[ -n "${DEPLOY_TIMEOUT:-}" || -z "${HELM_TIMEOUT:-}" ]] || { echo "⚠ HELM_TIMEOUT is deprecated and goes at the next minor release: use DEPLOY_TIMEOUT" >&2; DEPLOY_TIMEOUT="$HELM_TIMEOUT"; }
DEPLOY_TIMEOUT="${DEPLOY_TIMEOUT:-5m}"
TTL_DAYS="${PREVIEW_TTL_DAYS:-7}"
[[ "$TTL_DAYS" =~ ^[0-9]{1,4}$ ]] || fail "PREVIEW_TTL_DAYS must be a whole number of days"
TTL_DAYS=$((10#$TTL_DAYS))
TIME_FORMAT="2006-01-02T15:04:05Z07:00"
pattern="^${SERVICE_NAME//./\\.}-pr-([1-9][0-9]{0,9})$"

remove() {
  local release="$1" gone="${2:-}"
  [[ "$release" =~ $pattern ]] || fail "refusing ${release}: not a preview release (${SERVICE_NAME}-pr-<N>)"
  local out rc=0
  out="$(helm status "$release" -n "$NAMESPACE" 2>&1)" || rc=$?
  if (( rc == 0 )); then
    [[ -z "$gone" ]] || fail "${release}: the second read did not list it, but helm status finds it (deployed in between?); kept"
    helm uninstall "$release" -n "$NAMESPACE" --wait --timeout "$DEPLOY_TIMEOUT"
  elif [[ "$out" == *"release: not found"* ]]; then
    echo "${release}: no release in ${NAMESPACE}"
  else
    fail "cannot read the release ${release} in ${NAMESPACE}: $(tail -n 1 <<<"$out")"
  fi
  kubectl -n "$NAMESPACE" delete jobs -l "app.kubernetes.io/instance=${release}" --ignore-not-found
  kubectl -n "$DB_NAMESPACE" delete pvc -l "app.kubernetes.io/instance=${release}" --ignore-not-found
  echo "Removed the preview ${release}"
  echo "- Removed the preview \`${release}\`" >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
}

# RFC 3339 time to epoch seconds: GNU date -d first, then the BSD form (+hh:mm offsets lose the colon).
epoch() {
  local t="$1"
  date -u -d "$t" +%s 2>/dev/null && return 0
  t="${t/%Z/+0000}"
  [[ ! "$t" =~ ^(.*[+-][0-9]{2}):([0-9]{2})$ ]] || t="${BASH_REMATCH[1]}${BASH_REMATCH[2]}"
  date -u -j -f "%Y-%m-%dT%H:%M:%S%z" "$t" +%s 2>/dev/null
}

# The release as helm lists it now: "gone", or "=" and its last deploy time. Fails when helm or jq does.
reread() {
  local out
  out="$(helm list -n "$NAMESPACE" --deployed --failed --pending --uninstalling \
    --time-format "$TIME_FORMAT" -o json --filter "^${1}\$")" || return 1
  [[ -n "${out//[[:space:]]/}" ]] || return 1
  jq -r --arg n "$1" 'if type != "array" then error("not a list") else . end | map(select(.name == $n)) | if length == 0 then "gone" else "=" + (.[0].updated // "") end' <<<"$out"
}

[[ $# -ge 1 ]] || usage
tools=(helm kubectl)
[[ "$1" != --sweep ]] || tools+=(jq)
missing=()
for tool in "${tools[@]}"; do
  command -v "$tool" >/dev/null 2>&1 || missing+=("$tool")
done
(( ${#missing[@]} == 0 )) || { echo "::error::missing tools: ${missing[*]}" >&2; exit 127; }
case "$1" in
  --pr)
    [[ $# -eq 2 && "$2" =~ ^[1-9][0-9]{0,9}$ ]] || fail "--pr needs a pull request number"
    remove "${SERVICE_NAME}-pr-$2" ;;
  --sweep)
    [[ $# -eq 1 ]] || usage
    list="${OPEN_PRS-}"
    read -r -a words <<<"${list//[,$'\t\n']/ }" || true
    (( ${#words[@]} > 0 )) || fail "OPEN_PRS is empty: write \`none\` when no pull request is open"
    open=" "
    if [[ "${words[*]}" != none ]]; then
      for w in "${words[@]}"; do
        if [[ ! "$w" =~ ^[1-9][0-9]*$ ]]; then
          w="${w:0:40}"
          fail "OPEN_PRS has a word that is not a pull request number: ${w//[[:cntrl:]]/?}"
        fi
        open+="${w} "
      done
    fi
    listed_at=""
    if [[ -n "${OPEN_PRS_LISTED_AT+set}" ]]; then
      [[ "$OPEN_PRS_LISTED_AT" =~ ^[0-9]{1,12}$ ]] || fail "OPEN_PRS_LISTED_AT must be seconds since 1970 (digits only)"
      listed_at=$((10#$OPEN_PRS_LISTED_AT))
      (( listed_at <= $(date -u +%s) + 300 )) || fail "OPEN_PRS_LISTED_AT is more than five minutes in the future: it would protect no preview"
    fi
    now="$(date -u +%s)"
    # Every release whatever its state (a stuck pending one too), its last deploy time as RFC 3339.
    releases="$(helm list -n "$NAMESPACE" --deployed --failed --pending --uninstalling \
      --time-format "$TIME_FORMAT" -o json)"
    entries="$(jq -c '.[]' <<<"$releases")" || fail "cannot parse the helm list output of ${NAMESPACE}"
    failed=()
    while IFS= read -r entry; do
      [[ -n "$entry" ]] || continue
      if ! row="$(jq -r '[.name, .updated] | @tsv' <<<"$entry")"; then
        echo "::error::cannot read the release entry of $(jq -r '.name? // "?"' <<<"$entry" 2>/dev/null || echo "?")" >&2
        failed+=("?")
        continue
      fi
      IFS=$'\t' read -r release updated <<<"$row"
      [[ -n "$release" ]] || continue
      if [[ ! "$release" =~ $pattern ]]; then
        echo "${release}: not a preview release, left alone"
        continue
      fi
      pr="${BASH_REMATCH[1]}"
      if [[ ! "$updated" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]+)?(Z|[+-][0-9]{2}:[0-9]{2})$ ]] \
        || ! updated_epoch="$(epoch "$updated")"; then
        echo "::error::${release}: cannot read its last deploy time (${updated})" >&2
        failed+=("$release")
        continue
      fi
      age_days=$(( (now - updated_epoch) / 86400 ))
      if [[ -n "$listed_at" ]] && (( updated_epoch >= listed_at )); then
        echo "${release}: kept (deployed after the list of open pull requests was made)"
        continue
      elif [[ "$open" != *" ${pr} "* ]]; then
        echo "${release}: pull request ${pr} is not open"
      elif (( age_days >= TTL_DAYS )); then
        echo "${release}: last deployed ${age_days} days ago (PREVIEW_TTL_DAYS ${TTL_DAYS})"
      else
        echo "${release}: kept (pull request ${pr} is open, last deployed ${age_days} days ago)"
        continue
      fi
      # The sweep may have waited: read the release once more, and keep it if it was deployed again.
      if ! again="$(reread "$release")"; then
        echo "::error::${release}: cannot read it again before removing it, kept" >&2
        failed+=("$release")
        continue
      fi
      if [[ "$again" != gone && "$again" != "=${updated}" ]]; then
        echo "${release}: kept (deployed again while the sweep ran)"
        continue
      fi
      gone=""
      [[ "$again" != gone ]] || gone=gone
      # A failing remove must not stop the sweep: run it in a subshell that keeps set -e.
      set +e
      ( set -e; remove "$release" "$gone" )
      rc=$?
      set -e
      (( rc == 0 )) || failed+=("$release")
    done <<<"$entries"
    (( ${#failed[@]} == 0 )) || fail "the sweep failed for: ${failed[*]}"
    ;;
  *) usage ;;
esac
