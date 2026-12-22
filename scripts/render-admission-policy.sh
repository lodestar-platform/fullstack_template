#!/usr/bin/env bash
# render-admission-policy.sh <Owner>/<Repo> — print the admission policies with the placeholders filled.
#
# <Owner>/<Repo> is the repository exactly as GitHub spells it. The certificate subject and the
# repository claim need that exact case; the image glob needs the lowercase registry path.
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

dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/../deploy/policies" && pwd)"
out=""
for f in kyverno-verify-images.yaml kyverno-deny-image-aliases.yaml; do
  part="$(sed \
    -e "s|github\\\\.com/<Owner>/<Repo>/|github\\\\.com/${escaped}/|g" \
    -e "s|<Owner>/<Repo>|${slug}|g" \
    -e "s|<owner>/<repo>|${lower}|g" "${dir}/${f}" 2>/dev/null)" ||
    {
      echo "render-admission-policy: cannot read deploy/policies/${f}" >&2; exit 1
    }
  out+="${part}"$'\n---\n'
done

if grep -Eq '<([Oo]wner|[Rr]epo)>' <<<"${out}"; then
  echo "render-admission-policy: a placeholder is left unfilled" >&2
  exit 1
fi
printf '%s' "${out%---$'\n'}"
