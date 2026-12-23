#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# adopt-e2e.bats — infra/adapt/adopt.sh on a copy of this working tree (scripts/ci/adopted-copy.sh), end to end: only
# the listed identity files change, no placeholder is left in them, nothing is added, removed or renamed, and a second
# run is a no-op. The placeholders are spelled in two pieces, as in the other suites.
# -----------------------------------------------------------------------------

UNDER="your_""service_name"
DASH="your-""service-name"

setup_file() {
  REPO="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  # The template only, detected as tests/utils/template_tree.py does: an adopted repository has renamed
  # the package, and re-adopting it under the test name is no check of its own service.
  { [[ ! -e "${REPO}/.template-version" ]] && grep -qx "name: ${DASH}" "${REPO}/project.yaml"; } ||
    skip "not the template (project.yaml or .template-version): this check is the template's own"
  # ADOPTED_COPY: a copy scripts/ci/adopted-copy.sh already made, with its output in "$ADOPTED_COPY.log" (the
  # Adopted copy CI job sets it, so the tree is adopted once). Unset, the file makes its own copy.
  C="${ADOPTED_COPY:-${BATS_FILE_TMPDIR}/copy}"
  export REPO C
  if [[ -n "${ADOPTED_COPY:-}" ]]; then
    cp "${C}.log" "${BATS_FILE_TMPDIR}/adopt.log"
  elif ! (cd "${REPO}" && bash scripts/ci/adopted-copy.sh "${C}") >"${BATS_FILE_TMPDIR}/adopt.log" 2>&1; then
    cat "${BATS_FILE_TMPDIR}/adopt.log"
    return 1
  fi
}

listed() { grep -v -e '^#' -e '^$' "${C}/infra/adapt/identity-files.txt"; }

@test "the adoption ran" {
  grep -q "Adoption complete" "${BATS_FILE_TMPDIR}/adopt.log"
}

@test "only the identity files and the release record change; no path is added, removed or renamed" {
  local extra
  extra="$(git -C "${C}" diff --name-only HEAD~ HEAD | grep -vxF -f <(listed) |
    grep -vxF -e .template-version -e .release-please-manifest.json -e "$(jq -r '."version-file"' "${C}/release-please-config.json")")" || true
  [ -z "${extra}" ] || {
    echo "${extra}"
    false
  }
  run git -C "${C}" diff --no-renames --name-status --diff-filter=ADRT HEAD~ HEAD
  [ "${output}" = "A	.template-version" ]
}

@test "no placeholder is left in the identity files" {
  local files=()
  mapfile -t files < <(listed | grep -vx README.md)
  run git -C "${C}" grep -IEn -e "${UNDER}" -e "${DASH}" -e "your-""domain\.example" -e "your-""org" -- "${files[@]}"
  [ "${status}" -eq 1 ] || {
    echo "${output}"
    false
  }
}

@test "every rewritten file keeps its mode, and no binary file changes" {
  run git -C "${C}" diff --summary HEAD~ HEAD
  [[ "${output}" != *"mode change"* ]] || {
    echo "${output}"
    false
  }
  binaries="$(git -C "${C}" diff --numstat HEAD~ HEAD | awk '$1 == "-"')"
  [ -z "${binaries}" ] || {
    echo "${binaries}"
    false
  }
}
@test "a second run is a no-op" {
  (cd "${C}" && ADOPT_CONF="${C}/.adapt-backup/adopt.conf" ADAPT_ROOT="${C}" bash infra/adapt/adopt.sh) \
    >"${BATS_FILE_TMPDIR}/again.log" 2>&1
  run git -C "${C}" status --porcelain
  [ -z "${output}" ] || {
    echo "${output}"
    false
  }
  grep -q "Total: 0 file(s)" "${BATS_FILE_TMPDIR}/again.log"
}

@test "the leftover check passes in the copy" {
  run bash -c 'cd "$C" && bash scripts/ci/check-placeholder-leftovers.sh'
  [ "${status}" -eq 0 ] || {
    echo "${output}"
    false
  }
}

@test "the copy records the template's release and starts its own version line" {
  template="$(jq -r '."."' "${REPO}/.release-please-manifest.json")"
  [ "$(cat "${C}/.template-version")" = "v${template}" ]
  [ "$(jq -r '."."' "${C}/.release-please-manifest.json")" = "0.0.0" ]
}
