#!/usr/bin/env bash
# image-checks-local.sh — build each image in .github/container-images.yml with a throwaway tag, run
# scripts/ci/image-checks.sh --strict on it (the shared CI makes the same call with its own copy), and remove
# the images. `make image-checks` runs it.
#
# Usage: image-checks-local.sh [-h|--help] [<image-id>...]    (default: every image in the manifest)
#
# The build is scripts/ci/build-image.sh (the shared CI has its own copy), with the manifest's own build arguments
# rendered by .github/scripts/container_matrix.py exactly as in CI, plus local label values (a reserved
# .invalid source URL, HEAD's commit and time), so the strict label checks hold. Needs docker, jq and Python with PyYAML (the project venv has it); IMAGE_CHECKS_MANIFEST
# overrides the manifest path.
#
# The images of this run are removed on every way out, INT and TERM included, by their exact tag: the one
# being built at that moment too. A removal that fails is a warning on stderr with the tag.
# Exit codes: 0 every image built and checked; 1 a check failed, an image is unknown, or the manifest has no
# images or cannot be read; the exit code of a failed build; 2 misuse; 127 a tool is missing; 130 on INT; 143 on TERM.
set -Eeuo pipefail
set -o errtrace

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
export PATH="${root}/.tools/bin:${PATH}"
# shellcheck source=/dev/null
source "${root}/scripts/lib/common.sh"
trap 'lib_err_trap "image-checks-local" "${LINENO}" "${BASH_COMMAND}" "$?"' ERR

usage() { sed -n '/^# Usage:/,/^# Exit codes:/s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"; }
for arg in "$@"; do
  case "${arg}" in
    -h | --help)
      usage; exit 0
      ;;
    -*)
      echo "image-checks-local: unknown option: ${arg}" >&2
      usage >&2; exit 2
      ;;
  esac
done

IMAGE_CHECKS_MANIFEST="${IMAGE_CHECKS_MANIFEST:-${root}/.github/container-images.yml}"
export IMAGE_CHECKS_MANIFEST
cd "${root}"

python="python3"
if [[ -x "${root}/.venv/bin/python" ]]; then python="${root}/.venv/bin/python"; fi
need_tool docker jq git "${python}"
head_sha="$(git rev-parse HEAD)"
matrix_rc=0
matrix="$(GITHUB_REF_NAME=local GITHUB_REF_TYPE=branch GITHUB_SHA="${head_sha}" \
  GITHUB_REPOSITORY_OWNER=local GITHUB_REPOSITORY=local/local \
  "${python}" .github/scripts/container_matrix.py --matrix --config "${IMAGE_CHECKS_MANIFEST}")" || matrix_rc=$?
if ((matrix_rc != 0)); then
  echo "::error::the image manifest ${IMAGE_CHECKS_MANIFEST} has no usable images (container_matrix.py exit ${matrix_rc})" >&2
  exit 1
fi
matrix="${matrix%%$'\n'*}" # its first line

ids=("$@")
if ((${#ids[@]} == 0)); then
  id_list="$(jq -r '.include[].id' <<<"${matrix}")"
  [[ -n "${id_list}" ]] || {
    echo "::error::the image manifest ${IMAGE_CHECKS_MANIFEST} lists no image" >&2; exit 1
  }
  mapfile -t ids <<<"${id_list}"
fi

# Every tag of this run, the one being built included: an interrupted build may have left it.
built=() building=""
# shellcheck disable=SC2329  # runs through exit_hook_add
cleanup() {
  local ref
  for ref in ${built[@]+"${built[@]}"} ${building:+"${building}"}; do
    # A build that was stopped before it made the image leaves nothing to remove: no warning for that.
    docker image inspect "${ref}" >/dev/null 2>&1 || continue
    docker rmi "${ref}" >/dev/null 2>&1 || warn_line "could not remove the image ${ref}"
  done
}
exit_hook_add cleanup

rc=0 first_build_rc=0
for id in "${ids[@]}"; do
  entry="$(ID="${id}" jq -c '.include[] | select(.id == env.ID)' <<<"${matrix}")"
  if [[ -z "${entry}" ]]; then
    echo "::error::no image '${id}' in the manifest"
    rc=1
    continue
  fi
  ref="image-checks-local/${id}:$$"
  build_rc=0
  building="${ref}"
  SOURCE_URL="https://example.invalid/local/image-checks" VCS_REF="${head_sha}" VCS_BRANCH=local \
    bash scripts/ci/build-image.sh "${entry}" "${ref}" || build_rc=$?
  if ((build_rc != 0)); then
    building="" # a failed build made no image
    echo "::error::build of '${id}' failed"
    ((first_build_rc != 0)) || first_build_rc=${build_rc} # a failed build ends the run with its own exit code
    continue
  fi
  built+=("${ref}")
  building=""
  bash scripts/ci/image-checks.sh --strict "${id}" "${ref}" || rc=1
done
if ((first_build_rc != 0)); then exit "${first_build_rc}"; fi
exit "${rc}"
