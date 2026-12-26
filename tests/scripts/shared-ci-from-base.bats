#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# shared-ci-from-base.bats — scripts/ci/shared-ci-from-base.sh on throwaway repositories: on a pull request the shared
# CI's name is the base's; on a push the checkout's stays.
# -----------------------------------------------------------------------------

bats_require_minimum_version 1.5.0

setup() {
  SCRIPT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)/scripts/ci/shared-ci-from-base.sh"
  export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.org GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.org
  export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
  REPO="${BATS_TEST_TMPDIR}/repo"
  FILE=.github/shared-ci.txt
  git init -q -b main "${REPO}"
  cd "${REPO}" || return 1
  mkdir .github
  export EVENT_NAME=pull_request
}

# commit MESSAGE: everything as it is.
commit() {
  git add -A
  git commit -q --allow-empty -m "$1"
}

# merged CHANGE...: the base is what is there now; CHANGE runs on a branch, and HEAD becomes the merge commit.
merged() {
  commit base
  git checkout -q -b change
  "$@"
  commit change
  git checkout -q --detach main
  git merge -q --no-ff -m merge change
}

name() { printf '%s\n' "$1" >"${FILE}"; }

@test "a pull request's other name is replaced by the base's, with a notice" {
  name base/ci
  merged name other/ci
  run "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"::notice"*"counts after its merge"* ]]
  [ "$(cat "${FILE}")" = base/ci ]
}

@test "an unchanged name stays, without a notice" {
  name base/ci
  merged true
  run "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [[ "${output}" != *"::notice"* ]]
  [ "$(cat "${FILE}")" = base/ci ]
}

@test "a file that the base has not is removed, with a notice" {
  merged name other/ci
  run "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"::notice"* ]]
  [ ! -e "${FILE}" ]
}

@test "a file that the change removes comes back from the base" {
  name base/ci
  merged rm "${FILE}"
  run "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ "$(cat "${FILE}")" = base/ci ]
}

@test "a link in the change becomes a plain file, and its target is not written" {
  name base/ci
  printf 'keep\n' >"${BATS_TEST_TMPDIR}/victim"
  merged ln -sfn "${BATS_TEST_TMPDIR}/victim" "${FILE}"
  run "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ ! -L "${FILE}" ]
  [ "$(cat "${FILE}")" = base/ci ]
  [ "$(cat "${BATS_TEST_TMPDIR}/victim")" = keep ]
}

@test "a link to the same text is a difference too" {
  name base/ci
  printf 'base/ci\n' >"${BATS_TEST_TMPDIR}/same"
  merged ln -sfn "${BATS_TEST_TMPDIR}/same" "${FILE}"
  run "${SCRIPT}"
  [[ "${output}" == *"::notice"* ]]
  [ ! -L "${FILE}" ]
}

@test "a link to the whole .github folder is refused" {
  name base/ci
  merged true
  mv .github "${BATS_TEST_TMPDIR}/elsewhere"
  ln -s "${BATS_TEST_TMPDIR}/elsewhere" .github
  run "${SCRIPT}"
  [ "${status}" -eq 1 ]
}

@test "a base whose entry is a link is red" {
  ln -s ../x "${FILE}"
  merged true
  run "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"not a regular file"* ]]
}

@test "a base that cannot be read is red, never none: the checkout's file stays as it is" {
  name base/ci
  merged name other/ci
  local tree
  tree="$(git rev-parse 'HEAD^1^{tree}')"
  rm -f ".git/objects/${tree:0:2}/${tree:2}"
  run "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [ "$(cat "${FILE}")" = other/ci ]
}

@test "a checkout that is no merge commit is red" {
  name base/ci
  commit base
  run "${SCRIPT}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"not a merge commit"* ]]
}

@test "on a push nothing changes, and no EVENT_NAME is wrong use" {
  name base/ci
  merged name other/ci
  EVENT_NAME=push run "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ "$(cat "${FILE}")" = other/ci ]
  run env -u EVENT_NAME "${SCRIPT}"
  [ "${status}" -eq 2 ]
}

@test "--help is the header, an argument is wrong use" {
  run "${SCRIPT}" --help
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"Usage: scripts/ci/shared-ci-from-base.sh"* ]]
  run "${SCRIPT}" x
  [ "${status}" -eq 2 ]
}
