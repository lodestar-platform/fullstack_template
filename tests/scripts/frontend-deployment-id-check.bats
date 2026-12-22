#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# frontend-deployment-id-check.bats — scripts/ci/frontend-deployment-id-check.sh against stub docker and curl:
# the build args, the throwaway names, the page checks and the cleanup. No image is built, no port is bound.
# -----------------------------------------------------------------------------

# shellcheck disable=SC2016 # stub bodies are single-quoted on purpose: the stub expands them
bats_require_minimum_version 1.5.0

load lib/stubs

ID="1_2_3_g1a2b-0123456789ab"

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  SCRIPT="${REPO_ROOT}/scripts/ci/frontend-deployment-id-check.sh"
  stubs_init
  stub_nosleep
  # docker: build and run succeed ("rm" and "rmi" too, unless STUB_RM_FAIL); "port" answers an ephemeral host port;
  # STUB_BUILD_FAIL makes the build fail.
  stub docker '
case "$1" in
  build) [[ -z "${STUB_BUILD_FAIL:-}" ]] || { echo "build failed" >&2; exit 5; } ;;
  port) [[ -n "${STUB_PORT_EMPTY:-}" ]] || { echo "127.0.0.1:41234"; echo "[::]:41234"; } ;;
  rm|rmi) [[ -z "${STUB_RM_FAIL:-}" ]] || exit 1 ;;
  inspect) echo "state: exited (code 3)" ;;
  logs) echo "stub log line one"; echo "stub log line two" ;;
  run) [[ -z "${STUB_SIGNAL:-}" ]] || kill -"$STUB_SIGNAL" "$PPID" ;;
esac'
  # curl: prints $STUB_PAGE, or fails when it is unset.
  stub curl '[[ -n "${STUB_PAGE-}" ]] || exit 7; printf "%s" "$STUB_PAGE"'
  PAGE="<html data-dpl-id=\"${ID}\"><script src=\"/_next/static/chunks/main.js?dpl=${ID}\"></script></html>"
}

@test "a page with the deployment id and a dpl asset URL passes" {
  STUB_PAGE="${PAGE}" run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"ok: the page and its asset URLs carry the deployment id ${ID}"* ]]
}

@test "the image is built with the dotted VERSION and the commit, from the repo root" {
  STUB_PAGE="${PAGE}" run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  stub_called "docker build --file Dockerfile.frontend --tag frontend-deployment-id-check:"
  stub_called "--build-arg VERSION=1.2.3+g1a2b --build-arg VCS_REF=0123456789abcdef0123456789abcdef01234567 ."
}

@test "the container is bound to loopback on a free port and the page is fetched from the port docker reports" {
  STUB_PAGE="${PAGE}" run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  stub_called "--publish 127.0.0.1::3000 frontend-deployment-id-check:"
  stub_called "docker port frontend-deployment-id-check-"
  stub_called "curl -fsS --noproxy * --max-time 3 http://127.0.0.1:41234/"
}

@test "the container and the image are removed by their exact names on success" {
  STUB_PAGE="${PAGE}" run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  stub_called "docker rm -f frontend-deployment-id-check-"
  stub_called "docker rmi frontend-deployment-id-check:"
  tag="$(grep '^docker build' "${STUB_LOG}" | sed -E 's/.*--tag ([^ ]+).*/\1/')"
  stub_called "docker rmi ${tag}"
}

@test "a page without data-dpl-id fails with exit 1, naming the id, and still cleans up" {
  STUB_PAGE="<html><script src=\"/_next/static/chunks/main.js?dpl=${ID}\"></script></html>" run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"ERROR: the page has no data-dpl-id=\"${ID}\""* ]]
  stub_called "docker rm -f frontend-deployment-id-check-"
}

@test "a page whose asset URLs lack the dpl query fails with exit 1" {
  STUB_PAGE="<html data-dpl-id=\"${ID}\"><script src=\"/_next/static/chunks/main.js\"></script></html>" run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"ERROR: no asset URL carries ?dpl=${ID}"* ]]
}

@test "a dpl on a stale id does not pass" {
  STUB_PAGE="<html data-dpl-id=\"${ID}\"><script src=\"/_next/static/chunks/main.js?dpl=other\"></script></html>" run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
}

@test "a frontend that never serves a page fails after 60 tries, with no real sleep" {
  run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"ERROR: the frontend image did not serve a page"* ]]
  [ "$(grep -c '^curl ' "${STUB_LOG}")" -eq 60 ]
  [ "$(grep -c '^sleep 1$' "${STUB_LOG}")" -eq 60 ]
}

@test "a failed build stops before any run and still removes by name" {
  STUB_BUILD_FAIL=1 STUB_PAGE="${PAGE}" run bash "${SCRIPT}"
  [ "${status}" -eq 5 ]
  run ! stub_called "docker run"
  stub_called "docker rm -f frontend-deployment-id-check-"
  stub_called "docker rmi frontend-deployment-id-check:"
}

@test "a failing cleanup does not change the verdict" {
  STUB_RM_FAIL=1 STUB_PAGE="${PAGE}" run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
}

@test "-h and --help print the usage and exit 0; a stray argument is exit 2; nothing is built" {
  run bash "${SCRIPT}" -h
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"usage: frontend-deployment-id-check.sh"* ]]
  run bash "${SCRIPT}" --help
  [ "${status}" -eq 0 ]
  run bash "${SCRIPT}" extra
  [ "${status}" -eq 2 ]
  run ! stub_called "docker build"
}

@test "a missing docker is exit 127" {
  stubs_path_without docker
  run -127 bash "${SCRIPT}"
  [[ "${output}" == *"docker"* ]]
}

@test "INT while the container runs: both are removed, exit 130" {
  STUB_SIGNAL=INT STUB_PAGE="${PAGE}" run bash "${SCRIPT}"
  [ "${status}" -eq 130 ]
  stub_called "docker rm -f frontend-deployment-id-check-"
  stub_called "docker rmi frontend-deployment-id-check:"
}

@test "TERM while the container runs: both are removed, exit 143" {
  STUB_SIGNAL=TERM STUB_PAGE="${PAGE}" run bash "${SCRIPT}"
  [ "${status}" -eq 143 ]
  stub_called "docker rm -f frontend-deployment-id-check-"
  stub_called "docker rmi frontend-deployment-id-check:"
}

@test "a failed removal is said on stderr and does not change the exit code" {
  STUB_RM_FAIL=1 STUB_PAGE="${PAGE}" run --separate-stderr bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"could not remove the container frontend-deployment-id-check-"* ]]
  [[ "${stderr}" == *"could not remove the image frontend-deployment-id-check:"* ]]
}

@test "a failed removal after a failed check keeps exit 1" {
  STUB_RM_FAIL=1 run --separate-stderr bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"could not remove the container"* ]]
}

@test "no page: the container's state and its last 20 log lines come on stderr before the message" {
  run --separate-stderr bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  stub_called "docker inspect"
  stub_called "docker logs --tail 20 frontend-deployment-id-check-"
  [[ "${stderr}" == *"state: exited (code 3)"*"stub log line two"*"ERROR: the frontend image did not serve a page"* ]]
}

@test "docker port with no port is its own error, with the diagnosis, and no page is fetched" {
  STUB_PORT_EMPTY=1 STUB_PAGE="${PAGE}" run --separate-stderr bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"ERROR: docker reported no host port for the container"* ]]
  [[ "${stderr}" == *"stub log line two"* ]]
  run ! stub_called "curl "
  stub_called "docker rm -f frontend-deployment-id-check-"
}

@test "behind a proxy the page is fetched without asking the proxy" {
  # shellcheck disable=SC2016 # the stub body is expanded by the stub
  stub curl '[[ -z "${http_proxy:-}" || "$*" == *"--noproxy"* ]] || { echo "asked the proxy" >> "$STUB_LOG"; exit 7; }
printf "%s" "$STUB_PAGE"'
  http_proxy=http://127.0.0.1:9 STUB_PAGE="${PAGE}" run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  run ! stub_called "asked the proxy"
  stub_called "curl -fsS --noproxy * --max-time 3 http://127.0.0.1:41234/"
}
