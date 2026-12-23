#!/usr/bin/env bash
# check-placeholder-leftovers.sh — fail an ADOPTED repo that still mentions the template placeholder.
#
# Template mode: project.yaml names the placeholder and there is no .template-version (infra/adapt/adopt.sh
# writes it), so the placeholder is meant to be there; pass.
# Adopted mode: anything else, so any path or text in the working tree that still names the
# placeholder (underscore or hyphen form) is a missed rename; list it and fail.
# Allowed to keep the placeholder: the paths in infra/adapt/excludes.txt (what the adapter leaves alone).
#
# What counts as a hit:
#   - a path that exists or is a link (a dangling one too) and holds the placeholder in its name; paths are
#     read NUL-separated, so a non-ASCII letter is no problem; a path with a control character is printed
#     quoted (%q) so it stays on one line;
#   - a text file that holds the placeholder (printed as path:line:text);
#   - a binary file that holds it (printed as its path only);
#   - the capital form too: the adapter rewrites it (SETUPTOOLS_SCM_PRETEND_VERSION_FOR_<NAME> in
#     Dockerfile.backend), so the match ignores case.
# A failing git is exit 1 with git's message, never "none".
#
# Usage: check-placeholder-leftovers.sh (no arguments; -h prints this usage)
# Exit codes: 0 no leftover, or a template tree (also -h); 1 a leftover, or a failing git; 2 an argument is given.
# Run from the repo root (prek does). The placeholders are spelled in two pieces so the
# adapt tooling, which rewrites this very file, can never turn them into the new name.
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

# Decided from the working tree, not the index: a rename that is not staged yet must still be checked.
if [[ ! -e .template-version ]] && grep -qx "name: ${dash}" project.yaml 2>/dev/null; then
  echo "placeholder-leftovers: template repo (project.yaml names the placeholder); nothing to check"
  exit 0
fi

need_tool git

# The paths the adapter never rewrites: the one list infra/adapt/excludes.txt, read by the adapter too.
allow=()
while IFS= read -r line; do
  [[ -z "${line}" || "${line}" == \#* ]] || allow+=(":(exclude)${line}")
done <infra/adapt/excludes.txt

work="$(mktemp -d)"
exit_hook_add rm -rf "${work}"

# git_run NAME OUTFILE ARGS...: run git, keep stdout in OUTFILE; an error (not git grep's 1 for "no match")
# stops the check with exit 1 and git's own message.
git_run() {
  local what="$1" out="$2" rc=0 msg
  shift 2
  git "$@" >"${out}" 2>"${work}/err" || rc=$?
  if ((rc > 1)) || { ((rc == 1)) && [[ "${what}" != "git grep" ]]; }; then
    msg="$(tr '\n' ' ' <"${work}/err")"
    echo "::error::placeholder-leftovers: ${what} failed (exit ${rc}): ${msg% }" >&2
    exit 1
  fi
}

# One line per path, whatever the name holds.
show() { if [[ "$1" =~ [[:cntrl:]] ]]; then printf '%q' "$1"; else printf '%s' "$1"; fi; }

# Working-tree files: tracked and untracked-not-ignored; a path still in the index but gone from disk is skipped.
# git grep exits 0 on a match, 1 on none, 2 or more on an error (no git tree, dubious ownership): an error is not "none".
pat=(-i -F -e "${under}" -e "${dash}")
git_run "git grep" "${work}/text" grep --untracked -In "${pat[@]}" -- . "${allow[@]}"
git_run "git grep" "${work}/text-files" grep --untracked -Il -z "${pat[@]}" -- . "${allow[@]}"
git_run "git grep" "${work}/all-files" grep --untracked -al -z "${pat[@]}" -- . "${allow[@]}"
hits="$(cat "${work}/text")"

declare -A is_text=()
while IFS= read -r -d '' f; do is_text["${f}"]=1; done <"${work}/text-files"
binaries=""
while IFS= read -r -d '' f; do
  [[ -n "${is_text[${f}]:-}" ]] || binaries+="binary: $(show "${f}")"$'\n'
done <"${work}/all-files"

git_run "git ls-files" "${work}/names" ls-files -z --cached --others --exclude-standard -- . "${allow[@]}"
paths=""
while IFS= read -r -d '' f; do
  [[ -e "${f}" || -L "${f}" ]] || continue
  lower="${f,,}"
  [[ "${lower}" == *"${under}"* || "${lower}" == *"${dash}"* ]] && paths+="path: $(show "${f}")"$'\n'
done <"${work}/names"

if [[ -n "${hits}${binaries}${paths}" ]]; then
  echo "placeholder-leftovers: the placeholder survives in an adopted repo:" >&2
  [[ -z "${paths}" ]] || printf '%s' "${paths}" >&2
  [[ -z "${binaries}" ]] || printf '%s' "${binaries}" >&2
  [[ -z "${hits}" ]] || printf '%s\n' "${hits}" >&2
  exit 1
fi
echo "placeholder-leftovers: none"
