#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# render-admission-policy.bats — scripts/render-admission-policy.sh prints the two admission policies with
# the repository filled in. The output is piped to `kubectl apply`, so stdout is pinned byte for byte and a
# run that fails prints nothing there. No cluster is contacted.
# -----------------------------------------------------------------------------

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  SCRIPT="${REPO_ROOT}/scripts/render-admission-policy.sh"
  POL="${REPO_ROOT}/deploy/policies"
  SLUG="My-Org/Re.po-x"
  SHARED="$(grep -v '^#' "${REPO_ROOT}/.github/shared-ci.txt")"
}

# The expected output, built with bash's own replacement (not the script's sed): each policy with its
# placeholders filled, a "---" line between the two, one newline at the end, no "---" there.
expected() {
  local f c
  for f in kyverno-verify-images.yaml kyverno-deny-image-aliases.yaml; do
    c="$(<"${POL}/${f}")"
    c="${c//'github\.com/<Owner>/<Repo>/'/'github\.com/My-Org/Re\.po-x/'}"
    c="${c//'?/<owner>/<repo>/'/'?/my-org/re\.po-x/'}"
    c="${c//'<Owner>/<Repo>'/My-Org/Re.po-x}"
    c="${c//'<owner>/<repo>'/my-org/re.po-x}"
    c="${c//'<shared-ci>'/${SHARED}}"
    c="${c//'<shared-owner>'/${SHARED%/*}}"
    printf '%s\n' "${c}"
    if [[ "${f}" == kyverno-verify-images.yaml ]]; then printf -- '---\n'; fi
  done
}

@test "the output is exactly the two policies with the repository filled in" {
  expected >"${BATS_TEST_TMPDIR}/want"
  run --separate-stderr bash "${SCRIPT}" "${SLUG}"
  [ "${status}" -eq 0 ]
  [ -z "${stderr}" ]
  printf '%s\n' "${output}" >"${BATS_TEST_TMPDIR}/got"
  cmp "${BATS_TEST_TMPDIR}/want" "${BATS_TEST_TMPDIR}/got"
}

@test "the output ends with one newline and no separator" {
  bash "${SCRIPT}" "${SLUG}" >"${BATS_TEST_TMPDIR}/out"
  [ "$(tail -c 1 "${BATS_TEST_TMPDIR}/out" | od -An -c | tr -d ' ')" = '\n' ]
  [ "$(tail -n 1 "${BATS_TEST_TMPDIR}/out")" != '---' ]
  [ "$(tail -c 2 "${BATS_TEST_TMPDIR}/out" | head -c 1)" != $'\n' ]
}

@test "two documents with one separator between them" {
  run bash "${SCRIPT}" "${SLUG}"
  [ "${status}" -eq 0 ]
  [ "$(grep -c '^---$' <<<"${output}")" -eq 1 ]
}

@test "no placeholder is left" {
  run bash "${SCRIPT}" "${SLUG}"
  [ "${status}" -eq 0 ]
  run ! grep -Eq '<([Oo]wner|[Rr]epo|shared-ci|shared-owner)>' <<<"${output}"
}

@test "the dot is escaped in the subject regexp and the case is kept" {
  run bash "${SCRIPT}" "${SLUG}"
  grep -qF "subjectRegExp: ^https://github\\.com/My-Org/Re\\.po-x/" <<<"${output}"
  grep -qF "subjectRegExp: ^https://github\\.com/${SHARED}/\\.github/workflows/reusable-build-sign-attest\\.yml@refs/tags/v" <<<"${output}"
  grep -qF 'githubWorkflowRepository: My-Org/Re.po-x' <<<"${output}"
}

@test "the image glob is lower case" {
  run bash "${SCRIPT}" "${SLUG}"
  grep -qF 'glob: ghcr.io/my-org/re.po-x/*' <<<"${output}"
  run ! grep -q 'ghcr.io/My-Org' <<<"${output}"
}

@test "the alias policy's pattern escapes the dot of the repository" {
  run bash "${SCRIPT}" "${SLUG}"
  grep -qF '(:[0-9]+)?/my-org/re\.po-x/' <<<"${output}"
}

@test "-h and --help print the usage on stdout and exit 0" {
  run --separate-stderr bash "${SCRIPT}" -h
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"usage:"* ]]
  [ -z "${stderr}" ]
  run --separate-stderr bash "${SCRIPT}" --help
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"usage:"* ]]
}

@test "no argument, two arguments and a bad slug exit 2 with nothing on stdout" {
  local a
  for a in "" "nope" "a/b/c" 'a/b;c'; do
    if [[ -z "${a}" ]]; then run --separate-stderr bash "${SCRIPT}"; else run --separate-stderr bash "${SCRIPT}" ${a}; fi
    [ "${status}" -eq 2 ]
    [ -z "${output}" ]
    [ -n "${stderr}" ]
  done
  run --separate-stderr bash "${SCRIPT}" a/b c/d
  [ "${status}" -eq 2 ]
  [ -z "${output}" ]
}

# A copy of the script, the library and the policies, so a test can break one policy.
copy() {
  d="${BATS_TEST_TMPDIR}/copy"
  mkdir -p "${d}/scripts" "${d}/deploy"
  cp -R "${REPO_ROOT}/scripts/lib" "${d}/scripts/"
  cp "${SCRIPT}" "${d}/scripts/"
  cp -R "${POL}" "${d}/deploy/policies"
  mkdir -p "${d}/.github"
  cp "${REPO_ROOT}/.github/shared-ci.txt" "${d}/.github/"
}

@test "a missing policy file: one message naming it, exit 1, nothing on stdout" {
  copy
  rm "${d}/deploy/policies/kyverno-deny-image-aliases.yaml"
  run --separate-stderr bash "${d}/scripts/render-admission-policy.sh" "${SLUG}"
  [ "${status}" -eq 1 ]
  [ -z "${output}" ]
  [ "${stderr}" = "render-admission-policy: cannot read deploy/policies/kyverno-deny-image-aliases.yaml" ]
}

@test "a policy file that cannot be read: one message naming it, exit 1, nothing on stdout" {
  [ "$(id -u)" -ne 0 ] || skip "root reads every file"
  copy
  chmod 000 "${d}/deploy/policies/kyverno-verify-images.yaml"
  run --separate-stderr bash "${d}/scripts/render-admission-policy.sh" "${SLUG}"
  [ "${status}" -eq 1 ]
  [ -z "${output}" ]
  [ "${stderr}" = "render-admission-policy: cannot read deploy/policies/kyverno-verify-images.yaml" ]
}

@test "without the shared CI's repository: one message, exit 1, nothing on stdout" {
  copy
  rm "${d}/.github/shared-ci.txt"
  run --separate-stderr bash "${d}/scripts/render-admission-policy.sh" "${SLUG}"
  [ "${status}" -eq 1 ]
  [ -z "${output}" ]
  [ "${stderr}" = "render-admission-policy: cannot read the shared CI's repository from .github/shared-ci.txt" ]
}
