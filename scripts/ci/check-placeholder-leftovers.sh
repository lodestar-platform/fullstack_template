#!/usr/bin/env bash
# check-placeholder-leftovers.sh — fail an ADOPTED repo whose identity files still hold a template placeholder.
#
# Template mode: project.yaml names the placeholder and there is no .template-version (infra/adapt/adopt.sh
# writes it), so the placeholder is meant to be there; pass.
# Adopted mode: anything else. Only the files of infra/adapt/identity-files.txt carry the project's identity,
# so a placeholder there (the name in underscore or hyphen form, or the placeholder domain) is one that
# infra/adapt/adopt.sh did not write over: a merge from the template can bring one in. README.md is skipped:
# its text explains the placeholder. Also checked: any other charts/app/values.*.yaml, a values file of the
# adopter's own (values.<cluster>.yaml, values.staging.yaml), outside its comments; values.local.yaml is the
# template's and is skipped. Every other file is the template's own.
#
# One thing may stay in the template's own values files (dev, qa, prod, preview, the cluster example): the placeholder domain in a comment, or in a host of edge.hosts (root, api)
# that has a name of the project's own. The deploy composes the real host from EDGE_DOMAIN, so none has to be committed.
#
# The match ignores case. A listed file that is gone (the adopter removed it) is skipped. A failing git is
# exit 1 with git's message, never "none".
#
# Usage: check-placeholder-leftovers.sh (no arguments; -h prints this usage)
# Exit codes: 0 no leftover, or a template tree (also -h); 1 a leftover, or a failing git or no list; 2 an argument
# is given.
# Run from the repo root (prek does).
set -Eeuo pipefail
# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"
trap 'lib_err_trap "check-placeholder-leftovers" "${LINENO}" "${BASH_COMMAND}" "$?"' ERR

usage() { echo "usage: check-placeholder-leftovers.sh (no arguments; run from the repo root)"; }
case "${1:-}" in -h | --help)
  usage; exit 0
  ;;
esac
(($# == 0)) || {
  usage >&2; exit 2
}

under="your_""service_name"
dash="your-""service-name"
domain="your-""domain.example"

# Decided from the working tree, not the index: a rename that is not staged yet must still be checked.
if [[ ! -e .template-version ]] && grep -qx "name: ${dash}" project.yaml 2>/dev/null; then
  echo "placeholder-leftovers: template repo (project.yaml names the placeholder); nothing to check"
  exit 0
fi

need_tool git

# The files that hold the identity: the one list, read by the adapter too.
list=infra/adapt/identity-files.txt
[[ -r "${list}" ]] || {
  echo "::error::placeholder-leftovers: cannot read ${list}" >&2; exit 1
}
files=()
while IFS= read -r line; do
  [[ -z "${line}" || "${line}" == \#* || "${line}" == README.md || ! -e "${line}" ]] || files+=("${line}")
done <"${list}"
((${#files[@]})) || {
  echo "::error::placeholder-leftovers: ${list} names no file of this tree" >&2; exit 1
}

# The adopter's own values files: every other values.*.yaml of the chart that git does not ignore.
added=()
for f in charts/app/values.*.yaml; do
  [[ -e "${f}" && "${f}" != charts/app/values.local.yaml ]] || continue
  [[ " ${files[*]} " == *" ${f} "* ]] || added+=("${f}")
done

# git grep exits 0 on a match, 1 on none, 2 or more on an error (no git tree, dubious ownership): an error is not "none".
hits=""
# leftovers ARGS...: add the lines git grep finds to hits.
leftovers() {
  local rc=0 out
  out="$(git grep --untracked -In -i "$@" 2>&1)" || rc=$?
  if ((rc > 1)); then
    echo "::error::placeholder-leftovers: git grep failed (exit ${rc}): ${out//$'\n'/ }" >&2
    exit 1
  fi
  ((rc)) || hits+="${out}"$'\n'
}
leftovers -F -e "${under}" -e "${dash}" -e "${domain}" -- "${files[@]}"
# In an added file, only what comes before a comment: a copy of an example keeps its explanations.
if ((${#added[@]})); then
  leftovers -E -e "^[^#]*(${under}|${dash}|${domain//./\\.})" -- "${added[@]}"
fi
# In a values file, a comment may name the placeholder domain, and a host of edge.hosts may keep the placeholder domain: the setup guides commit no real one, the deploy composes it
# from EDGE_DOMAIN, and the deploy's own guard refuses the placeholder without it. With the placeholder name in it,
# the line is still a leftover.
host="^charts/app/values\.(dev|qa|prod|preview|cluster)\.[^:]+:[0-9]+:[[:space:]]*(#.*|(root|api):[[:space:]]+[a-z0-9.-]*${domain//./\\.}[[:space:]]*(#.*)?)$"
left=""
while IFS= read -r line; do
  [[ -z "${line}" ]] || { [[ "${line}" =~ ${host} && "${line}" != *"${under}"* && "${line}" != *"${dash}"* ]]; } ||
    left+="${line}"$'\n'
done <<<"${hits}"
hits="${left}"
if [[ -n "${hits}" ]]; then
  echo "placeholder-leftovers: a placeholder survives in an adopted repo (run infra/adapt/adopt.sh, or set the value):" >&2
  printf '%s' "${hits}" >&2
  exit 1
fi
echo "placeholder-leftovers: none"
