#!/usr/bin/env bash
# render-admission-policy.sh <Owner>/<Repo> — print the admission policies with the placeholders filled.
#
# <Owner>/<Repo> is the repository exactly as GitHub spells it. The certificate subject and the
# repository claim need that exact case; the image glob needs the lowercase registry path.
#
# <shared-ci> and <shared-owner> are filled from .github/shared-ci.txt, the repository of the shared CI.
#
# Stdout is meant to be piped into kubectl apply: it holds the two policies or nothing. The whole text is built
# first and printed last, so a missing file or a failed sed leaves stdout empty.
#
# Exit codes: 0 ok; 1 a placeholder is left or a policy could not be read; 2 usage
if [ -z "${BASH_VERSION:-}" ]; then exec bash "$0" "$@"; fi
set -Eeuo pipefail
set -o errtrace

# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
trap 'lib_err_trap "render-admission-policy" "${LINENO}" "${BASH_COMMAND}" "$?"' ERR

USAGE="usage: ${0##*/} <Owner>/<Repo>   (the repository exactly as GitHub spells it)"

usage() {
  echo "${USAGE}" >&2
  exit 2
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  echo "${USAGE}"
  exit 0
fi

[[ $# -eq 1 && "$1" =~ ^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$ ]] || usage
slug="$1"
lower="${slug,,}"
# The subject is a regexp inside single-quoted YAML: escape the dots, and sed needs each backslash doubled.
escaped="${slug//./\\\\.}"

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
dir="${root}/deploy/policies"
shared="$(grep -v '^#' "${root}/.github/shared-ci.txt" 2>/dev/null)" || shared=""
[[ "${shared}" =~ ^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$ ]] || {
  echo "render-admission-policy: cannot read the shared CI's repository from .github/shared-ci.txt" >&2
  exit 1
}
shared_escaped="${shared//./\\\\.}"
# The alias policy matches the path inside a regexp: there, too, each dot is escaped.
lower_escaped="${lower//./\\\\.}"
out=""
for f in kyverno-verify-images.yaml kyverno-deny-image-aliases.yaml; do
  part="$(sed \
    -e "s|?/<owner>/<repo>/|?/${lower_escaped}/|g" \
    -e "s|github\\\\.com/<Owner>/<Repo>/|github\\\\.com/${escaped}/|g" \
    -e "s|github\\\\.com/<shared-ci>/|github\\\\.com/${shared_escaped}/|g" \
    -e "s|<Owner>/<Repo>|${slug}|g" \
    -e "s|<shared-ci>|${shared}|g" \
    -e "s|<shared-owner>|${shared%/*}|g" \
    -e "s|<owner>/<repo>|${lower}|g" "${dir}/${f}" 2>/dev/null)" ||
    {
      echo "render-admission-policy: cannot read deploy/policies/${f}" >&2; exit 1
    }
  out+="${part}"$'\n---\n'
done

if grep -Eq '<([Oo]wner|[Rr]epo|shared-ci|shared-owner)>' <<<"${out}"; then
  echo "render-admission-policy: a placeholder is left unfilled" >&2
  exit 1
fi
printf '%s' "${out%---$'\n'}"
