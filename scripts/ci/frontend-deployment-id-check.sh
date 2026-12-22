#!/usr/bin/env bash
# frontend-deployment-id-check.sh — build the frontend image with a dotted VERSION and a commit VCS_REF,
# run it, and check that a real page carries the sanitised deployment id (version + first 12 characters of
# the commit, anything Next.js refuses turned into _) on its asset URLs. Throwaway tag and container
# names, bound to loopback on a free port, removed by exact name on every exit, also after INT and TERM
# (exit 130, 143); a removal that fails is said on stderr and does not change the exit code. When no page
# comes, the container's state and its last 20 log lines are printed on stderr first. `make
# frontend-deployment-id` runs it. Needs docker and curl.
# Usage: frontend-deployment-id-check.sh (no arguments; -h prints this usage; a stray argument is exit 2)
set -Eeuo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=/dev/null
source "${root}/scripts/lib/common.sh"
trap 'lib_err_trap "frontend-deployment-id-check" "${LINENO}" "${BASH_COMMAND}" "$?"' ERR

usage() { echo "usage: frontend-deployment-id-check.sh (no arguments)"; }
case "${1:-}" in -h | --help)
  usage; exit 0
  ;;
esac
(($# == 0)) || {
  usage >&2; exit 2
}
need_tool docker curl
cd "${root}"

version="1.2.3+g1a2b"
commit="0123456789abcdef0123456789abcdef01234567"
expected="1_2_3_g1a2b-0123456789ab"
tag="frontend-deployment-id-check:$$"
name="frontend-deployment-id-check-$$"
built=0

cleanup() {
  docker rm -f "${name}" >/dev/null 2>&1 || echo "frontend-deployment-id-check: could not remove the container ${name}" >&2
  # No image exists when the build did not finish: nothing to remove, nothing to report.
  docker rmi "${tag}" >/dev/null 2>&1 || [[ "${built}" -eq 0 ]] || echo "frontend-deployment-id-check: could not remove the image ${tag}" >&2
}
exit_hook_add cleanup

# The container's state and its last 20 log lines, for a failure.
diagnose() {
  echo "frontend-deployment-id-check: state of ${name}:" >&2
  docker inspect --format 'state: {{.State.Status}} (exit code {{.State.ExitCode}})' "${name}" >&2 2>&1 || true
  echo "frontend-deployment-id-check: last 20 log lines of ${name}:" >&2
  docker logs --tail 20 "${name}" >&2 2>&1 || true
}

docker build --file Dockerfile.frontend --tag "${tag}" \
  --build-arg "VERSION=${version}" --build-arg "VCS_REF=${commit}" .
built=1
docker run --detach --name "${name}" --publish 127.0.0.1::3000 "${tag}" >/dev/null
port="$(docker port "${name}" 3000/tcp 2>/dev/null | sed -n '1s/.*://p')" || port=""
if [[ ! "${port}" =~ ^[0-9]+$ ]]; then
  diagnose
  echo "ERROR: docker reported no host port for the container" >&2
  exit 1
fi

page=""
for _ in $(seq 1 60); do
  if page="$(curl -fsS --noproxy '*' --max-time 3 "http://127.0.0.1:${port}/" 2>/dev/null)"; then break; fi
  sleep 1
done
[[ -n "${page}" ]] || {
  diagnose
  echo "ERROR: the frontend image did not serve a page" >&2; exit 1
}

grep -q "data-dpl-id=\"${expected}\"" <<<"${page}" ||
  {
    echo "ERROR: the page has no data-dpl-id=\"${expected}\"" >&2; exit 1
  }
grep -Eq "/_next/static/[^\"\\\\]+\\.js\\?dpl=${expected}" <<<"${page}" ||
  {
    echo "ERROR: no asset URL carries ?dpl=${expected}" >&2; exit 1
  }
echo "ok: the page and its asset URLs carry the deployment id ${expected}"
