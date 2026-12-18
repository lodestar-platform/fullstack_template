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
# Env: SERVICE_NAME (required); NAMESPACE (optional, and then it must be <SERVICE_NAME>-preview);
# OPEN_PRS (--sweep, required: the open pull request numbers, space or comma separated; empty means
# none is open); PREVIEW_TTL_DAYS (7); DEPLOY_TIMEOUT (5m; the old name HELM_TIMEOUT is still read); DB_SUFFIX (db, the chart's namespaces.dbSuffix).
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
[[ "$TTL_DAYS" =~ ^[0-9]+$ ]] || fail "PREVIEW_TTL_DAYS must be a whole number of days"
pattern="^${SERVICE_NAME//./\\.}-pr-([1-9][0-9]{0,9})$"

remove() {
  local release="$1"
  [[ "$release" =~ $pattern ]] || fail "refusing ${release}: not a preview release (${SERVICE_NAME}-pr-<N>)"
  local out rc=0
  out="$(helm status "$release" -n "$NAMESPACE" 2>&1)" || rc=$?
  if (( rc == 0 )); then
    helm uninstall "$release" -n "$NAMESPACE" --wait --timeout "$DEPLOY_TIMEOUT"
  elif grep -qi "not found" <<<"$out"; then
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

[[ $# -ge 1 ]] || usage
case "$1" in
  --pr)
    [[ $# -eq 2 && "$2" =~ ^[1-9][0-9]{0,9}$ ]] || fail "--pr needs a pull request number"
    remove "${SERVICE_NAME}-pr-$2" ;;
  --sweep)
    [[ $# -eq 1 ]] || usage
    [[ -n "${OPEN_PRS+set}" ]] || fail "--sweep needs OPEN_PRS (the open pull request numbers; empty for none)"
    open=" ${OPEN_PRS//,/ } "
    now="$(date -u +%s)"
    # Every release whatever its state (a stuck pending one too), its last deploy time as RFC 3339.
    releases="$(helm list -n "$NAMESPACE" --deployed --failed --pending --uninstalling \
      --time-format "2006-01-02T15:04:05Z07:00" -o json)"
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
      if ! updated_epoch="$(epoch "$updated")"; then
        echo "::error::${release}: cannot read its last deploy time (${updated})" >&2
        failed+=("$release")
        continue
      fi
      age_days=$(( (now - updated_epoch) / 86400 ))
      if [[ "$open" != *" ${pr} "* ]]; then
        echo "${release}: pull request ${pr} is not open"
      elif (( age_days >= TTL_DAYS )); then
        echo "${release}: last deployed ${age_days} days ago (PREVIEW_TTL_DAYS ${TTL_DAYS})"
      else
        echo "${release}: kept (pull request ${pr} is open, last deployed ${age_days} days ago)"
        continue
      fi
      # A failing remove must not stop the sweep: run it in a subshell that keeps set -e.
      set +e
      ( set -e; remove "$release" )
      rc=$?
      set -e
      (( rc == 0 )) || failed+=("$release")
    done <<<"$entries"
    (( ${#failed[@]} == 0 )) || fail "the sweep failed for: ${failed[*]}"
    ;;
  *) usage ;;
esac
