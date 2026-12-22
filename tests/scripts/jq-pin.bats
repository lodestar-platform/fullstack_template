#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# jq-pin.bats — the jq on PATH is the one scripts/tools.sh pins. jq releases differ in the syntax they
# accept, so a filter that one version runs can be a syntax error in another. In CI (CI is set) another
# version fails the suite; elsewhere it skips, so a contributor's own jq does not block a local run.
# -----------------------------------------------------------------------------

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
}

@test "the jq on PATH is the pinned one" {
  pin="$("${REPO_ROOT}/scripts/tools.sh" list | awk '$1 == "jq" {print $2}' || true)"
  if [ -z "${pin}" ]; then
    msg="no jq pin found: scripts/tools.sh list names none (an unsupported platform, or no jq row)"
    if [ -z "${CI:-}" ]; then skip "${msg}"; fi
    echo "${msg}" >&2
    return 1
  fi
  found="$(jq --version 2>/dev/null || echo "no jq")"
  [ "${found}" = "jq-${pin}" ] && return 0
  msg="jq on PATH is '${found}', the pinned one is jq-${pin}; install it with: scripts/tools.sh install jq (and put .tools/bin first on PATH)"
  if [ -z "${CI:-}" ]; then skip "${msg}"; fi
  echo "${msg}" >&2
  return 1
}
