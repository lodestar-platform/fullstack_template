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
# A new deploy while a preview is removed: after the uninstall, and again before the volume is deleted, it asks
# Helm whether the release exists. If it is there again, the Jobs and the volume that are left stay, a warning
# says so, and that preview ends with 0. If Helm cannot answer, nothing more is deleted and the preview fails.
# Every `kubectl delete` has --timeout DEPLOY_TIMEOUT. The short calls of helm and kubectl get have no limit:
# the workflow job has one.
#
# Leftovers (--sweep): when the uninstall works and a later delete fails, the next sweep would find no release and
# the volume would stay for ever. So the sweep also reads the Jobs (preview namespace) and the volume claims
# (database namespace) with an app.kubernetes.io/instance label, BEFORE it lists the releases. One named
# <SERVICE_NAME>-pr-<N> that has no release in the later list is removed when N is not open, its newest object is
# older than OPEN_PRS_LISTED_AT (when set), and `helm status` still says `release: not found` right before the
# delete. When the read fails, that part ends with exit 1 and deletes nothing; the releases are still handled.
#
# When a step fails (--pr, and each preview of a sweep), one ::error:: line names the step and what is still
# there, then one line gives the command that runs the script again with --pr (with NAMESPACE, DB_SUFFIX and
# DEPLOY_TIMEOUT when they were given). Run it only while the preview should still go: it uninstalls a release that
# is there, a new deploy included, and deletes its volume; only a deploy that starts during the run is kept. After a
# failed uninstall it asks Helm again and names only what is left. "Removed the preview" is printed only when
# something was removed.
#
# A release that someone uninstalled by hand with --keep-history is not in the list of the sweep, which keeps
# it (its Jobs and volume stay with it); `--pr N` removes it.
# Exit: 0 done, 1 a step or a read failed, 2 wrong use (an unknown option, a missing or refused variable),
# 127 a tool is missing.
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
set -o errtrace

# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"
err_trap_on() { trap 'lib_err_trap "preview-cleanup" "${LINENO}" "${BASH_COMMAND}" "$?"' ERR; }
err_trap_on

# The script's own exits. The library's `fail` only reports and does not exit, so it is not used here.
stop() {
  echo "::error::$*" >&2; exit 1
}
refuse() {
  echo "::error::$*" >&2; exit 2
}
usage() {
  printf '%s\n' \
    'usage: preview-cleanup.sh --pr N | --sweep | -h' \
    '  --pr N    remove the preview of pull request N' \
    '  --sweep   remove every preview whose pull request is not open or whose last deploy is older than' \
    '            PREVIEW_TTL_DAYS, and the Jobs and volume claims left behind by an earlier removal' \
    'env: SERVICE_NAME (required); NAMESPACE; DB_SUFFIX (db); DEPLOY_TIMEOUT (5m);' \
    '     --sweep: OPEN_PRS (required, "none" when none is open), OPEN_PRS_LISTED_AT, PREVIEW_TTL_DAYS (7)' \
    'exit codes: 0 done, 1 a step failed, 2 wrong use, 127 a tool is missing'
}

case "${1:-}" in -h | --help)
  usage; exit 0
  ;;
esac
[[ -n "${SERVICE_NAME:-}" ]] || refuse "SERVICE_NAME is required"
expected="${SERVICE_NAME}-preview"
printf -v again_env 'SERVICE_NAME=%q' "${SERVICE_NAME}"
[[ -z "${NAMESPACE:-}" ]] || printf -v again_env '%s NAMESPACE=%q' "${again_env}" "${NAMESPACE}"
[[ -z "${DB_SUFFIX:-}" ]] || printf -v again_env '%s DB_SUFFIX=%q' "${again_env}" "${DB_SUFFIX}"
NAMESPACE="${NAMESPACE:-${expected}}"
[[ "${NAMESPACE}" == "${expected}" ]] || refuse "refusing namespace ${NAMESPACE}: previews live in ${expected} only"
DB_NAMESPACE="${NAMESPACE}-${DB_SUFFIX:-db}"
# HELM_TIMEOUT is the old name of DEPLOY_TIMEOUT; it is read for one minor release.
[[ -n "${DEPLOY_TIMEOUT:-}" || -z "${HELM_TIMEOUT:-}" ]] || {
  echo "⚠ HELM_TIMEOUT is deprecated and goes at the next minor release: use DEPLOY_TIMEOUT" >&2
  DEPLOY_TIMEOUT="${HELM_TIMEOUT}"
}
[[ -z "${DEPLOY_TIMEOUT:-}" ]] || printf -v again_env '%s DEPLOY_TIMEOUT=%q' "${again_env}" "${DEPLOY_TIMEOUT}"
DEPLOY_TIMEOUT="${DEPLOY_TIMEOUT:-5m}"
TTL_DAYS="${PREVIEW_TTL_DAYS:-7}"
[[ "${TTL_DAYS}" =~ ^[0-9]{1,4}$ ]] || refuse "PREVIEW_TTL_DAYS must be a whole number of days"
TTL_DAYS=$((10#${TTL_DAYS}))
TIME_FORMAT="2006-01-02T15:04:05Z07:00"
RFC3339='^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]+)?(Z|[+-][0-9]{2}:[0-9]{2})$'
pattern="^${SERVICE_NAME//./\\.}-pr-([1-9][0-9]{0,9})$"

# Whether Helm has the release: prints "there" or "gone". When it cannot tell, it prints helm's last line and returns 1.
release_state() {
  local out rc=0
  out="$(helm status "$1" -n "${NAMESPACE}" 2>&1)" || rc=$?
  if ((rc == 0)); then
    echo there
  elif [[ "${out}" == *"release: not found"* ]]; then
    echo gone
  else
    tail -n 1 <<<"${out}"
    return 1
  fi
}

# What the steps still to do stand for: "the release, its Jobs and its volume".
left_words() {
  local w=() s
  for s in "$@"; do
    case "${s}" in uninstall) w+=("the release") ;; jobs) w+=("its Jobs") ;; pvc) w+=("its volume") ;; esac
  done
  case ${#w[@]} in
    1) echo "${w[0]}" ;;
    2) echo "${w[0]} and ${w[1]}" ;;
    *) echo "${w[0]}, ${w[1]} and ${w[2]}" ;;
  esac
}

# A step failed or could not be checked: one ::error:: line with the step and what is still there, then the
# command that runs the script again (it asks Helm before each delete). `maybe` among the steps means the
# release may still be there. Exits 1.
halt() {
  local release="$1" step="$2" detail="$3" s left=() maybe=""
  shift 3
  for s in "$@"; do
    if [[ "${s}" == maybe ]]; then maybe="; the release may still be there"; else left+=("${s}"); fi
  done
  echo "::error::${release}: ${step} failed (${detail}); still there: $(left_words "${left[@]}")${maybe}" >&2
  echo "If this preview should still go, run it again: ${again_env} scripts/ci/preview-cleanup.sh --pr ${release##*-}" >&2
  exit 1
}

# Ask Helm again before the next delete. Returns 0 when the release is still gone. When it is there again (a new
# deploy), it warns that what is left stays and returns 1. When Helm cannot say, it halts: nothing more is deleted.
still_gone() {
  local release="$1" step="$2" state
  shift 2
  state="$(release_state "${release}")" ||
    halt "${release}" "${step}" "cannot read the release ${release} in ${NAMESPACE}: ${state}" "$@" maybe
  [[ "${state}" != gone ]] || return 0
  local verb=stay
  (($# != 1)) || verb=stays
  echo "::warning::${release}: the release is there again (a new deploy), so $(left_words "$@") ${verb}" >&2
  return 1
}

# Remove one preview. MODE: "" (a named preview), gone (the second read did not list it), leftover (it has Jobs or a
# volume but no release). Helm's own short calls and kubectl get have no limit here: the workflow job has one.
remove() {
  local release="$1" mode="${2:-}" state out rc removed=0
  [[ "${release}" =~ ${pattern} ]] || stop "refusing ${release}: not a preview release (${SERVICE_NAME}-pr-<N>)"
  state="$(release_state "${release}")" ||
    halt "${release}" "helm status" "cannot read the release ${release} in ${NAMESPACE}: ${state}" uninstall jobs pvc
  if [[ "${state}" == there ]]; then
    [[ "${mode}" != gone ]] || stop "${release}: the second read did not list it, but helm status finds it (deployed in between?); kept"
    if [[ "${mode}" == leftover ]]; then
      echo "${release}: kept (a release exists now)"
      return 0
    fi
    rc=0
    helm uninstall "${release}" -n "${NAMESPACE}" --wait --timeout "${DEPLOY_TIMEOUT}" || rc=$?
    if ((rc != 0)); then
      # Helm 4 may have purged the release before it returned the error: ask, and name only what is left.
      state="$(release_state "${release}")" || state=unknown
      case "${state}" in
        gone) halt "${release}" "helm uninstall" "exit ${rc}" jobs pvc ;;
        there) halt "${release}" "helm uninstall" "exit ${rc}" uninstall jobs pvc ;;
        *) halt "${release}" "helm uninstall" "exit ${rc}" jobs pvc maybe ;;
      esac
    fi
    removed=1
    still_gone "${release}" "the check after the uninstall" jobs pvc || return 0
  else
    echo "${release}: no release in ${NAMESPACE}"
  fi
  rc=0
  out="$(kubectl -n "${NAMESPACE}" delete jobs -l "app.kubernetes.io/instance=${release}" --ignore-not-found --timeout "${DEPLOY_TIMEOUT}")" || rc=$?
  [[ -z "${out}" ]] || echo "${out}"
  ((rc == 0)) || halt "${release}" "the delete of the Jobs" "exit ${rc}" jobs pvc
  [[ "${out}" != *" deleted"* ]] || removed=1
  still_gone "${release}" "the check before the volume" pvc || return 0
  out="$(kubectl -n "${DB_NAMESPACE}" delete pvc -l "app.kubernetes.io/instance=${release}" --ignore-not-found --timeout "${DEPLOY_TIMEOUT}")" || rc=$?
  [[ -z "${out}" ]] || echo "${out}"
  ((rc == 0)) || halt "${release}" "the delete of the volume" "exit ${rc}" pvc
  [[ "${out}" != *" deleted"* ]] || removed=1
  if ((removed)); then
    echo "Removed the preview ${release}"
    echo "- Removed the preview \`${release}\`" >>"${GITHUB_STEP_SUMMARY:-/dev/null}"
  else
    echo "${release}: nothing to remove"
  fi
}

# RFC 3339 time to epoch seconds: GNU date -d first, then the BSD form (+hh:mm offsets lose the colon).
epoch() {
  local t="$1"
  date -u -d "${t}" +%s 2>/dev/null && return 0
  t="${t/%Z/+0000}"
  [[ ! "${t}" =~ ^(.*[+-][0-9]{2}):([0-9]{2})$ ]] || t="${BASH_REMATCH[1]}${BASH_REMATCH[2]}"
  date -u -j -f "%Y-%m-%dT%H:%M:%S%z" "${t}" +%s 2>/dev/null
}

# The release as helm lists it now: "gone", or "=" and its last deploy time. Fails when helm or jq does.
reread() {
  local out
  out="$(helm list -n "${NAMESPACE}" --deployed --failed --pending --uninstalling \
    --time-format "${TIME_FORMAT}" -o json --filter "^${1}\$")" || return 1
  [[ -n "${out//[[:space:]]/}" ]] || return 1
  jq -r --arg n "$1" 'if type != "array" then error("not a list") else . end | map(select(.name == $n)) | if length == 0 then "gone" else "=" + (.[0].updated // "") end' <<<"${out}"
}

# A failing remove must not stop the sweep: run it in a subshell that keeps set -e. Its status is in remove_rc.
# The parent's ERR trap is off meanwhile, so a failure that remove has reported is not reported twice.
remove_one() {
  trap - ERR
  set +e
  (
    err_trap_on
    set -e
    remove "$@"
  )
  remove_rc=$?
  set -e
  err_trap_on
  return 0
}

# The Jobs (preview namespace) and volume claims (database namespace) that carry a release's instance label, one
# line each: the label's value and the creation time. Fails when kubectl or jq does.
read_leftovers() {
  local jobs claims
  jobs="$(kubectl -n "${NAMESPACE}" get jobs -l app.kubernetes.io/instance -o json)" || return 1
  claims="$(kubectl -n "${DB_NAMESPACE}" get pvc -l app.kubernetes.io/instance -o json)" || return 1
  [[ -n "${jobs//[[:space:]]/}" && -n "${claims//[[:space:]]/}" ]] || return 1
  printf '%s\n%s\n' "${jobs}" "${claims}" |
    jq -r '.items[] | [(.metadata.labels["app.kubernetes.io/instance"] // ""), (.metadata.creationTimestamp // "")] | @tsv'
}

[[ $# -ge 1 ]] || {
  usage >&2; exit 2
}
# Wrong use is found before a missing tool.
case "$1" in
  --pr) [[ $# -eq 2 && "$2" =~ ^[1-9][0-9]{0,9}$ ]] || refuse "--pr needs a pull request number" ;;
  --sweep) [[ $# -eq 1 ]] || {
    usage >&2; exit 2
  } ;;
  *)
    usage >&2; exit 2
    ;;
esac
tools=(helm kubectl)
[[ "$1" != --sweep ]] || tools+=(jq)
missing=()
for tool in "${tools[@]}"; do
  command -v "${tool}" >/dev/null 2>&1 || missing+=("${tool}")
done
((${#missing[@]} == 0)) || {
  echo "::error::missing tools: ${missing[*]}" >&2; exit 127
}
case "$1" in
  --pr)
    remove "${SERVICE_NAME}-pr-$2"
    ;;
  --sweep)
    list="${OPEN_PRS-}"
    read -r -a words <<<"${list//[,$'\t\n']/ }" || true
    ((${#words[@]} > 0)) || refuse "OPEN_PRS is empty: write \`none\` when no pull request is open"
    open=" "
    if [[ "${words[*]}" != none ]]; then
      for w in "${words[@]}"; do
        if [[ ! "${w}" =~ ^[1-9][0-9]*$ ]]; then
          w="${w:0:40}"
          refuse "OPEN_PRS has a word that is not a pull request number: ${w//[[:cntrl:]]/?}"
        fi
        open+="${w} "
      done
    fi
    listed_at=""
    if [[ -n "${OPEN_PRS_LISTED_AT+set}" ]]; then
      [[ "${OPEN_PRS_LISTED_AT}" =~ ^[0-9]{1,12}$ ]] || refuse "OPEN_PRS_LISTED_AT must be seconds since 1970 (digits only)"
      listed_at=$((10#${OPEN_PRS_LISTED_AT}))
      ((listed_at <= $(date -u +%s) + 300)) || refuse "OPEN_PRS_LISTED_AT is more than five minutes in the future: it would protect no preview"
    fi
    now="$(date -u +%s)"
    failed=()
    # The Jobs and volume claims that carry a preview's label are read BEFORE the release list: one that has no
    # release in the later list really had none. A failed read skips the leftovers and fails the run.
    lo_names=() lo_epoch=()
    if objects="$(read_leftovers)"; then
      while IFS=$'\t' read -r inst created; do
        [[ "${inst}" =~ ${pattern} ]] || continue
        if [[ "${created}" =~ ${RFC3339} ]] && c_epoch="$(epoch "${created}")"; then :; else c_epoch=bad; fi
        for ((k = 0; k < ${#lo_names[@]}; k++)); do [[ "${lo_names[k]}" != "${inst}" ]] || break; done
        if ((k == ${#lo_names[@]})); then
          lo_names+=("${inst}")
          lo_epoch+=("${c_epoch}")
        elif [[ "${lo_epoch[k]}" == bad || "${c_epoch}" == bad ]]; then
          lo_epoch[k]=bad
        elif ((c_epoch > lo_epoch[k])); then
          lo_epoch[k]="${c_epoch}"
        fi
      done <<<"${objects}"
    else
      echo "::error::cannot read the Jobs of ${NAMESPACE} or the volume claims of ${DB_NAMESPACE}: what an earlier removal left behind is not looked at" >&2
      failed+=("leftovers")
    fi
    # Every release whatever its state (a stuck pending one too), its last deploy time as RFC 3339.
    releases="$(helm list -n "${NAMESPACE}" --deployed --failed --pending --uninstalling \
      --time-format "${TIME_FORMAT}" -o json)" ||
      stop "cannot read the releases of ${NAMESPACE} (helm list failed): nothing was deleted"
    entries="$(jq -c '.[]' <<<"${releases}")" || stop "cannot parse the helm list output of ${NAMESPACE}"
    listed=" "
    while IFS= read -r entry; do
      [[ -n "${entry}" ]] || continue
      if ! row="$(jq -r '[.name, .updated] | @tsv' <<<"${entry}")"; then
        echo "::error::cannot read the release entry of $(jq -r '.name? // "?"' <<<"${entry}" 2>/dev/null || echo "?")" >&2
        failed+=("?")
        continue
      fi
      IFS=$'\t' read -r release updated <<<"${row}"
      [[ -n "${release}" ]] || continue
      listed+="${release} "
      if [[ ! "${release}" =~ ${pattern} ]]; then
        echo "${release}: not a preview release, left alone"
        continue
      fi
      pr="${BASH_REMATCH[1]}"
      if [[ ! "${updated}" =~ ${RFC3339} ]] || ! updated_epoch="$(epoch "${updated}")"; then
        echo "::error::${release}: cannot read its last deploy time (${updated})" >&2
        failed+=("${release}")
        continue
      fi
      age_days=$(((now - updated_epoch) / 86400))
      if [[ -n "${listed_at}" ]] && ((updated_epoch >= listed_at)); then
        echo "${release}: kept (deployed after the list of open pull requests was made)"
        continue
      elif [[ "${open}" != *" ${pr} "* ]]; then
        echo "${release}: pull request ${pr} is not open"
      elif ((age_days >= TTL_DAYS)); then
        echo "${release}: last deployed ${age_days} days ago (PREVIEW_TTL_DAYS ${TTL_DAYS})"
      else
        echo "${release}: kept (pull request ${pr} is open, last deployed ${age_days} days ago)"
        continue
      fi
      # The sweep may have waited: read the release once more, and keep it if it was deployed again.
      if ! again="$(reread "${release}")"; then
        echo "::error::${release}: cannot read it again before removing it, kept" >&2
        failed+=("${release}")
        continue
      fi
      if [[ "${again}" != gone && "${again}" != "=${updated}" ]]; then
        echo "${release}: kept (deployed again while the sweep ran)"
        continue
      fi
      gone=""
      [[ "${again}" != gone ]] || gone=gone
      remove_one "${release}" "${gone}"
      ((remove_rc == 0)) || failed+=("${release}")
    done <<<"${entries}"
    # A preview with Jobs or a volume but no release: removed only when its pull request is not open, its objects
    # are older than the list of open pull requests, and Helm (asked again inside remove) still has no release.
    for ((k = 0; k < ${#lo_names[@]}; k++)); do
      release="${lo_names[k]}"
      [[ "${listed}" != *" ${release} "* ]] || continue
      [[ "${release}" =~ ${pattern} ]] || continue
      pr="${BASH_REMATCH[1]}"
      if [[ "${lo_epoch[k]}" == bad ]]; then
        echo "::error::${release}: cannot read when its Jobs or volume were made, kept" >&2
        failed+=("${release}")
        continue
      elif [[ "${open}" == *" ${pr} "* ]]; then
        echo "${release}: Jobs or volume without a release, kept (pull request ${pr} is open)"
        continue
      elif [[ -n "${listed_at}" ]] && ((lo_epoch[k] >= listed_at)); then
        echo "${release}: Jobs or volume without a release, kept (made after the list of open pull requests was made)"
        continue
      fi
      echo "${release}: Jobs or volume left without a release (pull request ${pr} is not open)"
      remove_one "${release}" leftover
      ((remove_rc == 0)) || failed+=("${release}")
    done
    ((${#failed[@]} == 0)) || stop "the sweep failed for: ${failed[*]}"
    ;;
  *)
    usage >&2; exit 2
    ;;
esac
