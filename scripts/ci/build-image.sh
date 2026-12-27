#!/usr/bin/env bash
# build-image.sh — build one image of .github/container-images.yml into the local docker daemon. The one
# build path of `make image-checks` and the local kind release; the shared CI builds with its own copy. No push,
# no registry login, no build cache.
#
# Usage: build-image.sh [-h|--help] <matrix-entry-json> <tag>
#   matrix-entry-json  one entry of `container_matrix.py --matrix` (id, dockerfile, context, build_args)
# Env: SOURCE_URL (the source and url labels), VCS_REF (a commit; its commit time is BUILD_DATE) and VCS_BRANCH, the label values the
#      release build passes too; PLATFORM (optional) builds that platform. Needs docker, git and jq.
# Exit codes: 0 built; 1 a variable is unset, the entry is not a JSON object or has no dockerfile or context,
# or jq or git failed; 2 wrong arguments; 127 a tool is missing; otherwise docker's own status.
set -Eeuo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=scripts/lib/common.sh
source "${REPO_ROOT}/scripts/lib/common.sh"
trap 'lib_err_trap "build-image" "${LINENO}" "${BASH_COMMAND}" "$?"' ERR

case "${1:-}" in
  -h | --help)
    sed -n '2,/^set -/p' "${BASH_SOURCE[0]}" | sed -e '/^set -/d' -e 's/^# \{0,1\}//'; exit 0
    ;;
esac
[[ $# -eq 2 ]] || {
  echo "usage: build-image.sh <matrix-entry-json> <tag>" >&2; exit 2
}
entry="$1" ref="$2"
: "${SOURCE_URL:?SOURCE_URL is required}" "${VCS_REF:?VCS_REF is required}" "${VCS_BRANCH:?VCS_BRANCH is required}"
need_tool docker git jq

jq -e 'type == "object"' <<<"${entry}" >/dev/null 2>&1 || die "build-image: the matrix entry is not a JSON object"
entry_key() { # entry_key KEY — a non-empty string of the entry, or the end of the script
  local value
  value="$(jq -r --arg key "$1" '.[$key] | if type == "string" and length > 0 then . else empty end' <<<"${entry}")" ||
    die "build-image: jq failed reading '$1' of the matrix entry"
  [[ -n "${value}" ]] || die "build-image: the matrix entry has no '$1'"
  printf '%s' "${value}"
}
dockerfile="$(entry_key dockerfile)" || exit
context="$(entry_key context)" || exit
build_args="$(jq -r '(.build_args // {}) | to_entries[] | "\(.key)=\(.value)"' <<<"${entry}")" ||
  die "build-image: jq failed reading build_args of the matrix entry"

created="$(TZ=UTC git show -s --format=%cd --date=format-local:%Y-%m-%dT%H:%M:%SZ "${VCS_REF}")" ||
  die "build-image: git cannot show the commit ${VCS_REF}"
args=()
if [[ -n "${build_args}" ]]; then
  while IFS= read -r arg; do args+=(--build-arg "${arg}"); done <<<"${build_args}"
fi
# The vendor label: the owner in the repository URL, <host>/<owner>/<repo>.
vendor="${SOURCE_URL%/*}"
args+=(--build-arg "SOURCE_URL=${SOURCE_URL}" --build-arg "IMAGE_URL=${SOURCE_URL}" --build-arg "IMAGE_VENDOR=${vendor##*/}"
  --build-arg "VCS_REF=${VCS_REF}" --build-arg "VCS_BRANCH=${VCS_BRANCH}" --build-arg "BUILD_DATE=${created}")
if [[ -n "${PLATFORM:-}" ]]; then args+=(--platform "${PLATFORM}"); fi
docker buildx build --load --file "${dockerfile}" --tag "${ref}" "${args[@]}" "${context}"
