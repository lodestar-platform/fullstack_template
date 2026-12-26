#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# nested-actions-check.bats — scripts/ci/nested-actions-check.sh against fixture action.yml files
# (NESTED_ACTIONS_FIXTURES) in a small scanned tree (NESTED_ACTIONS_ROOT), and against a stub curl.
# No real network is used.
# -----------------------------------------------------------------------------

bats_require_minimum_version 1.5.0

setup() {
  SCRIPT="$(dirname "${BATS_TEST_DIRNAME}")/../scripts/ci/nested-actions-check.sh"
  T="${BATS_TEST_TMPDIR}/tree"
  FX="${BATS_TEST_TMPDIR}/fx"
  mkdir -p "${T}/.github/workflows" "${FX}"
  export NESTED_ACTIONS_ROOT="${T}" NESTED_ACTIONS_FIXTURES="${FX}"
  # The allow-list is the real one plus the made-up wrappers these tests use as the repository's own actions.
  cat >"${BATS_TEST_TMPDIR}/settings.sh" <<STUB
#!/usr/bin/env bash
"$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)/scripts/github-settings.sh" --print-allowlist
printf '%s\n' 'acme/wrap@*' 'acme/other@*' 'acme/tools/sub@*' 'acme/gone@*' 'acme/a0@*' 'acme/flows/.github/workflows/call.yml@*'
STUB
  chmod +x "${BATS_TEST_TMPDIR}/settings.sh"
  export NESTED_ACTIONS_SETTINGS="${BATS_TEST_TMPDIR}/settings.sh"
  SHA_A=1111111111111111111111111111111111111111
  SHA_B=2222222222222222222222222222222222222222
}

# uses NAME@SHA: a workflow step that uses it. fixture OWNER/REPO[/SUB] BODY: its action.yml.
uses() {
  [[ -s "${T}/.github/workflows/w.yml" ]] || printf 'jobs:\n  a:\n    steps:\n' >"${T}/.github/workflows/w.yml"
  printf '      - uses: %s@%s # v1\n' "$1" "${2:-${SHA_A}}" >>"${T}/.github/workflows/w.yml"
}
fixture() {
  mkdir -p "${FX}/$1"
  printf '%s\n' "$2" >"${FX}/$1/action.yml"
}

@test "a nested action that the allow-list covers passes" {
  uses actions/attest-sbom
  fixture actions/attest-sbom $'runs:\n  using: composite\n  steps:\n    - uses: actions/attest@'"${SHA_B}"
  fixture actions/attest 'runs: {using: node24, main: index.js}'
  run "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"all 1 pinned actions"* ]]
}

@test "a nested action missing from the allow-list fails, naming the wrapper, the action and the fix" {
  uses acme/wrap
  fixture acme/wrap $'runs:\n  using: composite\n  steps:\n    - uses: evil/inner@'"${SHA_B}"
  fixture evil/inner 'runs: {using: node24, main: index.js}'
  run "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"acme/wrap calls evil/inner"* ]]
  [[ "${output}" == *"NESTED_ACTIONS in scripts/github-settings.sh"* ]]
  [[ "${output}" == *"--apply"* ]]
}

@test "the second level is followed" {
  uses acme/wrap
  fixture acme/wrap $'runs:\n  using: composite\n  steps:\n    - uses: actions/attest@'"${SHA_B}"
  fixture actions/attest $'runs:\n  using: composite\n  steps:\n    - uses: deep/er@'"${SHA_B}"
  fixture deep/er 'runs: {using: node24, main: index.js}'
  run "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"actions/attest (called by acme/wrap) calls deep/er"* ]]
}

@test "a subpath action is read at its subpath" {
  uses github/codeql-action/init
  fixture github/codeql-action/init $'runs:\n  using: composite\n  steps:\n    - uses: evil/inner@'"${SHA_B}"
  fixture evil/inner 'runs: {using: node24, main: index.js}'
  run "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"github/codeql-action/init calls evil/inner"* ]]
}

@test "local and docker:// uses are skipped, and action.yaml is accepted" {
  uses acme/wrap
  mkdir -p "${FX}/acme/wrap"
  printf '%s\n' 'runs:' '  steps:' '    - uses: ./.github/actions/local' '    - uses: docker://alpine:3' '    - uses: actions/attest@'"${SHA_B}" >"${FX}/acme/wrap/action.yaml"
  fixture actions/attest 'runs: {using: node24, main: index.js}'
  run "${SCRIPT}"
  [ "${status}" -eq 0 ]
}

@test "a pin that cannot be fetched fails closed" {
  uses acme/gone
  run "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"no action.yml or action.yaml for acme/gone"* ]]
}

@test "a nested action that cannot be fetched fails closed" {
  uses acme/wrap
  fixture acme/wrap $'runs:\n  steps:\n    - uses: actions/attest@'"${SHA_B}"
  run "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"no action.yml or action.yaml for actions/attest"* ]]
}

@test "a tree with no pinned uses is an error, not a pass" {
  printf 'on: push\n' >"${T}/.github/workflows/w.yml"
  run "${SCRIPT}"
  [ "${status}" -eq 1 ]
}

# A stub curl: answers per $CURL_CODE, records argv.
stub_curl() {
  mkdir -p "${BATS_TEST_TMPDIR}/bin"
  cat >"${BATS_TEST_TMPDIR}/bin/curl" <<'STUB'
#!/usr/bin/env bash
echo "curl $*" >> "$CURL_LOG"
url="${*: -1}"
while (($#)); do case "$1" in -o) out="$2"; shift ;; -H) hdr="$2"; shift ;; esac; shift; done
[[ -z "${hdr-}" ]] || cat "${hdr#@}" >> "$CURL_LOG"
if [[ -n "${CURL_BODY+x}" ]]; then printf '%s' "$CURL_BODY" > "$out"
elif [[ "$url" == */.github/workflows/* ]]; then
  printf 'jobs:\n  a:\n    steps:\n      - run: "true"\n' > "$out"
elif [[ "$url" == */attest-build-provenance/* || "$url" == */attest-sbom/* ]]; then
  printf 'runs:\n  using: composite\n  steps:\n    - uses: actions/attest@%s\n' "$(printf 'a%.0s' {1..40})" > "$out"
else printf 'runs: {using: node24, main: index.js}\n' > "$out"; fi
printf '%s' "${CURL_CODE:-200}"
STUB
  chmod +x "${BATS_TEST_TMPDIR}/bin/curl"
  export PATH="${BATS_TEST_TMPDIR}/bin:${PATH}" CURL_LOG="${BATS_TEST_TMPDIR}/curl.log"
  unset NESTED_ACTIONS_FIXTURES
}

# A stub curl that serves $CURL_DIR/OWNER/REPO/PATH for https://raw.githubusercontent.com/OWNER/REPO/REF/PATH, REF being
# one segment or refs/tags/TAG (404 otherwise)
# It logs every request.
stub_curl_dir() {
  mkdir -p "${BATS_TEST_TMPDIR}/bin"
  cat >"${BATS_TEST_TMPDIR}/bin/curl" <<'STUB'
#!/usr/bin/env bash
echo "curl $*" >> "$CURL_LOG"
url="${*: -1}"
while (($#)); do case "$1" in -o) out="$2"; shift ;; esac; shift; done
url="${url/\/refs\/tags\//\/}" # a tag named in full takes one segment of REF here
IFS=/ read -r o r _ path <<<"${url#https://raw.githubusercontent.com/}"
if [[ -f "$CURL_DIR/$o/$r/$path" ]]; then cp "$CURL_DIR/$o/$r/$path" "$out"; printf 200; else : > "$out"; printf 404; fi
STUB
  chmod +x "${BATS_TEST_TMPDIR}/bin/curl"
  CURL_DIR="${FX}"
  export PATH="${BATS_TEST_TMPDIR}/bin:${PATH}" CURL_LOG="${BATS_TEST_TMPDIR}/curl.log" CURL_DIR
  unset NESTED_ACTIONS_FIXTURES
}

@test "the token goes in a header file and never in the output or the command line" {
  stub_curl
  uses acme/wrap
  run env GITHUB_TOKEN=ghs_secrettoken123 "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [[ "${output}" != *ghs_secrettoken123* ]]
  grep -q 'raw.githubusercontent.com/acme/wrap/1111' "${CURL_LOG}"
  grep -q 'Authorization: Bearer ghs_secrettoken123' "${CURL_LOG}"
  run grep -E '^curl .*ghs_secrettoken123' "${CURL_LOG}"
  [ "${status}" -eq 1 ]
}

@test "a server error after the retries fails closed and does not leak the token" {
  stub_curl
  uses acme/wrap
  run env GITHUB_TOKEN=ghs_secrettoken123 CURL_CODE=503 "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"failed (HTTP 503)"* ]]
  [[ "${output}" != *ghs_secrettoken123* ]]
}

@test "the real tree passes when the attest wrappers call actions/attest" {
  stub_curl
  unset NESTED_ACTIONS_ROOT
  run "${SCRIPT}"
  [ "${status}" -eq 0 ]
  grep -q 'raw.githubusercontent.com/actions/attest/' "${CURL_LOG}"
}

@test "the real tree fails when actions/attest is missing from the list" {
  stub_curl
  unset NESTED_ACTIONS_ROOT
  C="${BATS_TEST_TMPDIR}/copy"
  unset NESTED_ACTIONS_SETTINGS
  mkdir -p "${C}/scripts/ci"
  cp "${SCRIPT}" "${C}/scripts/ci/"
  cp -R "$(dirname "${SCRIPT}")/../lib" "${C}/scripts/lib"
  cp "$(dirname "${SCRIPT}")/../../mise.toml" "${C}/mise.toml"
  sed 's/^NESTED_ACTIONS=(actions\/attest)/NESTED_ACTIONS=()/' "$(dirname "${SCRIPT}")/../github-settings.sh" >"${C}/scripts/github-settings.sh"
  chmod +x "${C}/scripts/github-settings.sh"
  mkdir -p "${C}/scripts/lib"
  cp "$(dirname "${SCRIPT}")/../lib/common.sh" "${C}/scripts/lib/"
  cp -R "$(dirname "${SCRIPT}")/../../.github" "${C}/.github"
  sed -i '/^actions\/attest@/d' "${C}/.github/allowed-actions.txt" # listed for a tree that calls a shared workflow
  run "${C}/scripts/ci/nested-actions-check.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"actions/attest-sbom calls actions/attest,"* ]]
  [[ "${output}" == *"actions/attest-build-provenance calls actions/attest,"* ]]
}

# shared_caller: a copy of the real tree in $C that also calls a shared workflow by commit; the workflow runs one action of
# its own repository ($/), and .github/allowed-actions.txt of the copy lists the lines given.
shared_caller() {
  local repo
  repo="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  C="${BATS_TEST_TMPDIR}/caller"
  mkdir -p "${C}/scripts/ci"
  cp "${SCRIPT}" "${C}/scripts/ci/"
  cp -R "${repo}/scripts/lib" "${C}/scripts/lib"
  cp "${repo}/scripts/github-settings.sh" "${C}/scripts/"
  cp "${repo}/mise.toml" "${C}/"
  cp -R "${repo}/.github" "${C}/.github"
  # Only the call made here: the tree's own calls of shared workflows have no fixtures.
  find "${C}/.github/workflows" -type f -exec sed -i -E \
    '/^[[:space:]-]*uses:[[:space:]]*[^.[:space:]][^[:space:]]*\/\.github\/workflows\//d' {} +
  printf 'jobs:\n  ci:\n    uses: acme/shared/.github/workflows/ci.yml@%s\n' "${SHA_A}" >"${C}/.github/workflows/zz-caller.yml"
  printf '%s\n' "$@" >>"${C}/.github/allowed-actions.txt"
  mkdir -p "${FX}/acme/shared/.github/workflows" "${FX}/acme/shared/.github/actions/inner"
  printf 'jobs:\n  a:\n    steps:\n      - uses: $/.github/actions/inner\n' >"${FX}/acme/shared/.github/workflows/ci.yml"
  printf 'runs: {using: composite, steps: []}\n' >"${FX}/acme/shared/.github/actions/inner/action.yml"
  # Every action the copy pins itself, as a plain action; the attest wrappers as they are in the other tests.
  local spec
  while read -r spec; do
    mkdir -p "${FX}/${spec}"
    printf 'runs: {using: node24, main: index.js}\n' >"${FX}/${spec}/action.yml"
  done < <("${C}/scripts/github-settings.sh" --print-allowlist | sed 's/@\*$//' | grep -v '\.github')
  stub_curl_dir
  unset NESTED_ACTIONS_ROOT NESTED_ACTIONS_SETTINGS
}

@test "a shared workflow called by commit is read with the actions of its own repository" {
  shared_caller 'acme/shared/.github/actions/inner@*'
  run "${C}/scripts/ci/nested-actions-check.sh"
  [ "${status}" -eq 0 ]
  grep -q "raw.githubusercontent.com/acme/shared/${SHA_A}/.github/actions/inner/action.yml" "${CURL_LOG}"
}

@test "an action of a shared workflow's repository that the list lacks fails the check" {
  shared_caller
  run "${C}/scripts/ci/nested-actions-check.sh"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"acme/shared/.github/workflows/ci.yml calls acme/shared/.github/actions/inner,"* ]]
  [[ "${output}" == *"add acme/shared/.github/actions/inner@* to .github/allowed-actions.txt"* ]]
  [[ "${output}" != *"NESTED_ACTIONS"* ]]
}

@test "the tree with a call of the shared CI by a final tag passes: the list is read, and its own action at that tag" {
  shared_caller "${SHARED_REPO}/.github/actions/inner@*"
  sed -i "s|acme/shared/\(.*\)/ci.yml@.*|${SHARED_REPO}/\1/reusable-ci.yml@v1.0.0|" "${C}/.github/workflows/zz-caller.yml"
  mkdir -p "${FX}/${SHARED_REPO}"
  cp -R "${FX}/acme/shared/." "${FX}/${SHARED_REPO}/"
  mv "${FX}/${SHARED_REPO}/.github/workflows/ci.yml" "${FX}/${SHARED_REPO}/.github/workflows/reusable-ci.yml"
  run "${C}/scripts/ci/nested-actions-check.sh"
  [ "${status}" -eq 0 ] || {
    echo "${output}"
    false
  }
  grep -q "raw.githubusercontent.com/${SHARED_REPO}/refs/tags/v1.0.0/.github/actions/inner/action.yml" "${CURL_LOG}"
  grep -q "raw.githubusercontent.com/${SHARED_REPO}/refs/tags/v1.0.0/.github/workflows/reusable-ci.yml" "${CURL_LOG}"
  if grep -q "${SHARED_REPO}/v1.0.0/" "${CURL_LOG}"; then false; fi
}

@test "an empty body is an error, not a pass" {
  stub_curl
  uses acme/wrap
  run env CURL_BODY= "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"empty or has no top-level runs:"* ]]
}

@test "a body without runs: (a proxy page) is an error, not a pass" {
  stub_curl
  uses acme/wrap
  run env CURL_BODY='<html>blocked</html>' "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"empty or has no top-level runs:"* ]]
}

@test "an empty fixture is an error too" {
  uses acme/wrap
  fixture acme/wrap ''
  run "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"empty or has no top-level runs:"* ]]
}

@test "an empty body for a subpath action names the path once" {
  uses acme/tools/sub
  fixture acme/tools/sub ''
  run "${SCRIPT}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"acme/tools/sub at "* ]]
  [[ "${output}" != *"subsub"* ]]
}

@test "a subpath of an already-listed repository fails when its full path isn't listed" {
  uses acme/wrap
  fixture acme/wrap $'runs:\n  steps:\n    - uses: github/codeql-action/unlisted@'"${SHA_B}"
  fixture github/codeql-action/unlisted 'runs: {using: node24, main: index.js}'
  run "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"acme/wrap calls github/codeql-action/unlisted,"* ]]
  [[ "${output}" == *"add github/codeql-action/unlisted to NESTED_ACTIONS"* ]]
}

@test "a nested subpath action passes when its full path is listed" {
  uses acme/wrap
  fixture acme/wrap $'runs:\n  steps:\n    - uses: github/codeql-action/init@'"${SHA_B}"
  fixture github/codeql-action/init 'runs: {using: node24, main: index.js}'
  run "${SCRIPT}"
  [ "${status}" -eq 0 ]
}

@test "quoted values are parsed" {
  uses acme/wrap
  fixture acme/wrap $'runs:\n  steps:\n    - uses: "evil/one@'"${SHA_B}"$'"\n    - uses: \'evil/two@'"${SHA_B}"$'\''
  fixture evil/one 'runs: {using: node24}'
  fixture evil/two 'runs: {using: node24}'
  run "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"acme/wrap calls evil/one,"* ]]
  [[ "${output}" == *"acme/wrap calls evil/two,"* ]]
}

@test "a tag-pinned nested action is followed and judged" {
  uses acme/wrap
  fixture acme/wrap $'runs:\n  steps:\n    - uses: evil/inner@v1.2.3'
  fixture evil/inner 'runs: {using: node24}'
  run "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"acme/wrap calls evil/inner,"* ]]
}

@test "a uses: in a YAML comment is ignored" {
  uses acme/wrap
  fixture acme/wrap $'runs:\n  steps:\n    # - uses: evil/inner@'"${SHA_B}"$'\n    - uses: actions/attest@'"${SHA_B}"' # uses: evil/other@'"${SHA_B}"
  fixture actions/attest 'runs: {using: node24}'
  run "${SCRIPT}"
  [ "${status}" -eq 0 ]
}

@test "a uses: line inside a run: block is not an action" {
  uses acme/wrap
  fixture acme/wrap $'runs:\n  steps:\n    - run: |\n        echo hi\n        uses: evil/inner@'"${SHA_B}"
  run "${SCRIPT}"
  [ "${status}" -eq 0 ]
}

# ---- the YAML is read as YAML (the pinned yq), to any depth ----

# nested BODY-LINE: acme/wrap calls evil/inner through the step BODY-LINE (a YAML snippet).
nested_step() {
  uses acme/wrap
  fixture acme/wrap "$(printf 'runs:\n  using: composite\n  steps:\n%s' "$1")"
  fixture evil/inner 'runs: {using: node24}'
}

@test "a nested uses is found in every YAML spelling, not only at the start of a line" {
  local body
  for body in \
    "    - 'uses': evil/inner@${SHA_B}" \
    "    - \"uses\": evil/inner@${SHA_B}" \
    "    - uses : evil/inner@${SHA_B}" \
    "    - { uses: evil/inner@${SHA_B} }" \
    "    - {uses: 'evil/inner@${SHA_B}', name: x}" \
    $'    - uses: >-\n        evil/inner@'"${SHA_B}" \
    $'    - uses: |-\n        evil/inner@'"${SHA_B}" \
    "    - uses: &a evil/inner@${SHA_B}" \
    $'    - name: x\n      uses: evil/inner@'"${SHA_B}"; do
    rm -rf "${FX}"
    mkdir -p "${FX}"
    nested_step "${body}"
    run "${SCRIPT}"
    [ "${status}" -eq 1 ] || {
      echo "passed: ${body}" >&2
      false
    }
    [[ "${output}" == *"acme/wrap calls evil/inner,"* ]]
  done
}

@test "an alias of an anchored uses is resolved" {
  uses acme/wrap
  fixture acme/wrap $'runs:\n  steps:\n    - uses: &x evil/inner@'"${SHA_B}"$'\n    - uses: *x'
  fixture evil/inner 'runs: {using: node24}'
  run "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"acme/wrap calls evil/inner,"* ]]
}

@test "the workflow's own uses in a flow map or with a quoted key is read" {
  printf 'jobs:\n  a:\n    steps:\n      - { uses: acme/wrap@%s }\n      - "uses": acme/other@%s\n' "${SHA_A}" "${SHA_A}" >"${T}/.github/workflows/w.yml"
  fixture acme/wrap $'runs:\n  steps:\n    - uses: evil/inner@'"${SHA_B}"
  fixture acme/other 'runs: {using: node24}'
  fixture evil/inner 'runs: {using: node24}'
  run "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"acme/wrap calls evil/inner,"* ]]
}

@test "a reusable workflow call at job level is fetched as that workflow file and read, a local one is skipped" {
  printf 'jobs:\n  a:\n    uses: ./.github/workflows/other.yml\n  b:\n    uses: acme/flows/.github/workflows/call.yml@%s\n' "${SHA_A}" >"${T}/.github/workflows/w.yml"
  mkdir -p "${FX}/acme/flows/.github/workflows"
  printf 'jobs:\n  x:\n    steps:\n      - uses: evil/inner@%s\n' "${SHA_B}" >"${FX}/acme/flows/.github/workflows/call.yml"
  fixture evil/inner 'runs: {using: node24}'
  run "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"acme/flows/.github/workflows/call.yml calls evil/inner,"* ]]
}

@test "a reusable workflow that is not on the allow-list fails, although its own steps are fine; a listed one passes" {
  mkdir -p "${FX}/acme/unlisted/.github/workflows" "${FX}/acme/flows/.github/workflows"
  printf 'jobs:\n  x:\n    steps:\n      - run: "true"\n' >"${FX}/acme/unlisted/.github/workflows/call.yml"
  cp "${FX}/acme/unlisted/.github/workflows/call.yml" "${FX}/acme/flows/.github/workflows/call.yml"
  printf 'jobs:\n  b:\n    uses: acme/unlisted/.github/workflows/call.yml@%s\n' "${SHA_A}" >"${T}/.github/workflows/w.yml"
  run "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"uses acme/unlisted/.github/workflows/call.yml, which is not in the Actions allow-list"* ]]
  printf 'jobs:\n  b:\n    uses: acme/flows/.github/workflows/call.yml@%s\n' "${SHA_A}" >"${T}/.github/workflows/w.yml"
  run "${SCRIPT}"
  [ "${status}" -eq 0 ]
}

@test "a reusable workflow file without jobs: is an error" {
  printf 'jobs:\n  b:\n    uses: acme/flows/.github/workflows/call.yml@%s\n' "${SHA_A}" >"${T}/.github/workflows/w.yml"
  mkdir -p "${FX}/acme/flows/.github/workflows"
  printf 'on: push\n' >"${FX}/acme/flows/.github/workflows/call.yml"
  run "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"call.yml"*"top-level jobs:"* ]]
}

@test "an action of the repository's own files that is not on the allow-list fails, whatever the YAML spelling" {
  local body
  for body in "      - { uses: acme/unlisted@${SHA_A} }" "      - 'uses': acme/unlisted@${SHA_A}" "      - uses : acme/unlisted@${SHA_A}"; do
    printf 'jobs:\n  a:\n    steps:\n%s\n' "${body}" >"${T}/.github/workflows/w.yml"
    fixture acme/unlisted 'runs: {using: node24}'
    run "${SCRIPT}"
    [ "${status}" -eq 1 ] || {
      echo "passed: ${body}" >&2
      false
    }
    [[ "${output}" == *"w.yml uses acme/unlisted"*"allow-list"* ]]
  done
}

@test "a composite action of the repository that uses an unlisted action fails too" {
  mkdir -p "${T}/.github/actions/mine"
  printf 'runs:\n  using: composite\n  steps:\n    - { uses: acme/unlisted@%s }\n' "${SHA_A}" >"${T}/.github/actions/mine/action.yml"
  uses acme/wrap
  fixture acme/wrap 'runs: {using: node24}'
  fixture acme/unlisted 'runs: {using: node24}'
  run "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"mine/action.yml uses acme/unlisted"* ]]
}

@test "a reference that is not a full commit fails, in our own files and in nested actions" {
  printf 'jobs:\n  a:\n    steps:\n      - uses: acme/wrap@v1\n      - uses: acme/other@%s\n' "${SHA_A}" >"${T}/.github/workflows/w.yml"
  fixture acme/wrap 'runs: {using: node24}'
  fixture acme/other $'runs:\n  steps:\n    - uses: actions/attest@main'
  fixture actions/attest 'runs: {using: node24}'
  run "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"acme/wrap@v1 is not pinned to a full commit"* ]]
  [[ "${output}" == *"actions/attest@main is not pinned to a full commit"* ]]
  [[ "${output}" == *"sha_pinning_required"* ]]
  run grep -c "not pinned" <<<"${output}"
  [ "${output}" -eq 2 ]
}

@test "a composite action of this repository is read for its pinned uses" {
  mkdir -p "${T}/.github/actions/mine"
  printf 'runs:\n  using: composite\n  steps:\n    - uses: acme/wrap@%s\n' "${SHA_A}" >"${T}/.github/actions/mine/action.yml"
  printf 'jobs: {}\n' >"${T}/.github/workflows/w.yml"
  fixture acme/wrap $'runs:\n  steps:\n    - uses: evil/inner@'"${SHA_B}"
  fixture evil/inner 'runs: {using: node24}'
  run "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"acme/wrap calls evil/inner,"* ]]
}

@test "a uses that is not a string, or not an action reference, is an error naming the file and the value" {
  local value
  # shellcheck disable=SC2016 # ${{ }} is literal text here
  for value in 5 '[a]' 'null' '"just-a-word"' '"evil/inner"' '"a b/c@d"' '"${{ matrix.action }}"' '"evil/inner@"' '"/inner@v1"'; do
    rm -rf "${FX}"
    mkdir -p "${FX}"
    uses acme/wrap
    fixture acme/wrap "$(printf 'runs:\n  steps:\n    - uses: %s\n' "${value}")"
    run "${SCRIPT}"
    [ "${status}" -eq 1 ] || {
      echo "passed: ${value}" >&2
      false
    }
    [[ "${output}" == *"acme/wrap"* ]]
    [[ "${output}" == *"uses"* ]]
  done
}

@test "a workflow uses that is not an action reference is an error naming the file and the value" {
  printf 'jobs:\n  a:\n    steps:\n      - uses: 7\n' >"${T}/.github/workflows/w.yml"
  run "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"w.yml"* ]]
  [[ "${output}" == *"7"* ]]
}

@test "a workflow that yq cannot read is an error naming the file, not a pass" {
  uses acme/wrap
  fixture acme/wrap 'runs: {using: node24}'
  printf 'jobs: [\n' >"${T}/.github/workflows/broken.yml"
  run "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"broken.yml"* ]]
}

@test "a workflow with several YAML documents is an error naming the file" {
  uses acme/wrap
  fixture acme/wrap 'runs: {using: node24}'
  printf 'jobs: {}\n---\njobs: {}\n' >"${T}/.github/workflows/two.yml"
  run "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"two.yml"* ]]
  [[ "${output}" == *"documents"* ]]
}

@test "an action with several YAML documents is an error naming it" {
  uses acme/wrap
  fixture acme/wrap $'runs: {using: node24}\n---\nruns: {using: node24}'
  run "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"acme/wrap"*"documents"* ]]
}

@test "the third level and deeper are followed, and the message names the whole chain" {
  uses acme/wrap
  fixture acme/wrap $'runs:\n  steps:\n    - uses: actions/attest@'"${SHA_B}"
  fixture actions/attest $'runs:\n  steps:\n    - uses: actions/checkout@'"${SHA_B}"
  fixture actions/checkout $'runs:\n  steps:\n    - uses: evil/deep@'"${SHA_B}"
  fixture evil/deep 'runs: {using: node24}'
  run "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"actions/checkout (called by acme/wrap -> actions/attest) calls evil/deep,"* ]]
  [[ "${output}" == *"add evil/deep to NESTED_ACTIONS"* ]]
}

@test "a call cycle ends, and a diamond reads the shared action once" {
  uses acme/wrap
  fixture acme/wrap $'runs:\n  steps:\n    - uses: actions/attest@'"${SHA_B}"$'\n    - uses: actions/checkout@'"${SHA_B}"
  fixture actions/attest $'runs:\n  steps:\n    - uses: actions/cache@'"${SHA_B}"
  fixture actions/checkout $'runs:\n  steps:\n    - uses: actions/cache@'"${SHA_B}"
  fixture actions/cache $'runs:\n  steps:\n    - uses: actions/attest@'"${SHA_B}"
  stub_curl_dir
  run "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ "$(grep -c 'actions/cache/.*/action.yml$' "${CURL_LOG}")" -eq 1 ]
  [ "$(grep -c 'actions/attest/.*/action.yml$' "${CURL_LOG}")" -eq 1 ]
  [ "$(grep -c 'acme/wrap/.*/action.yml$' "${CURL_LOG}")" -eq 1 ]
}

@test "more than 200 different actions is an error, not an endless run" {
  uses acme/a0
  local i
  for ((i = 0; i < 210; i++)); do
    fixture "acme/a${i}" "$(printf 'runs:\n  steps:\n    - uses: actions/checkout@%s\n    - uses: acme/a%d@%s' "${SHA_B}" "$((i + 1))" "${SHA_B}")"
  done
  fixture actions/checkout 'runs: {using: node24}'
  fixture acme/a210 'runs: {using: node24}'
  run "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"more than 200"* ]]
}

# ---- nothing unreadable is a pass ----

@test "an unreadable workflow file is an error naming it, not a missing pin" {
  [ "$(id -u)" -ne 0 ] || skip "root reads everything"
  uses acme/wrap
  fixture acme/wrap 'runs: {using: node24}'
  chmod 000 "${T}/.github/workflows/w.yml"
  run "${SCRIPT}"
  chmod 600 "${T}/.github/workflows/w.yml"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"w.yml"* ]]
}

@test "an unreadable .github/actions folder is an error, a missing one is not" {
  [ "$(id -u)" -ne 0 ] || skip "root reads everything"
  uses acme/wrap
  fixture acme/wrap 'runs: {using: node24}'
  run "${SCRIPT}"
  [ "${status}" -eq 0 ]
  mkdir -p "${T}/.github/actions/x"
  chmod 000 "${T}/.github/actions"
  run "${SCRIPT}"
  chmod 700 "${T}/.github/actions"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *".github/actions"* ]]
}

@test "a missing .github/workflows folder is an error" {
  rm -rf "${T}/.github/workflows"
  run "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *".github/workflows"* ]]
}

# ---- the tools, the library, the usage ----

@test "a missing yq is exit 127 naming it; a yq that is not the pinned one is exit 1" {
  uses acme/wrap
  fixture acme/wrap 'runs: {using: node24}'
  mkdir -p "${BATS_TEST_TMPDIR}/tools" "${BATS_TEST_TMPDIR}/fake"
  for t in bash env git sed dirname cat awk grep mktemp rm id date sort head tail tr find wc cut; do
    [ ! -e "/usr/bin/${t}" ] || ln -sf "/usr/bin/${t}" "${BATS_TEST_TMPDIR}/tools/${t}"
  done
  PATH="${BATS_TEST_TMPDIR}/tools" run -127 "${SCRIPT}"
  [[ "${output}" == *"missing tool"*"yq"* ]]
  printf '#!/bin/sh\necho "yq (https://github.com/mikefarah/yq/) version v1.0.0"\n' >"${BATS_TEST_TMPDIR}/fake/yq"
  chmod +x "${BATS_TEST_TMPDIR}/fake/yq"
  PATH="${BATS_TEST_TMPDIR}/fake:${BATS_TEST_TMPDIR}/tools" run "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"not the pinned"* ]]
}

@test "an argument is a usage error (2) with the usage; --help prints the usage and exits 0" {
  run --separate-stderr "${SCRIPT}" --bogus
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"usage: nested-actions-check.sh (no arguments)"* ]]
  [[ "${stderr}" == *"Usage:"* ]]
  run "${SCRIPT}" --help
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"Usage:"* ]]
}

@test "the token is in the header file only: not in the output, not in an argument, even when the run fails" {
  stub_curl
  uses acme/wrap
  run env GITHUB_TOKEN=ghs_secrettoken123 CURL_BODY='<html>blocked</html>' "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" != *ghs_secrettoken123* ]]
  run grep -E '^curl .*ghs_secrettoken123' "${CURL_LOG}"
  [ "${status}" -eq 1 ]
}

@test "in a reusable workflow of another repository, a job-level ./ call means that repository at the same commit and is read" {
  printf 'jobs:\n  b:\n    uses: acme/flows/.github/workflows/call.yml@%s\n' "${SHA_A}" >"${T}/.github/workflows/w.yml"
  mkdir -p "${FX}/acme/flows/.github/workflows"
  printf 'jobs:\n  x:\n    uses: ./.github/workflows/inner.yml\n' >"${FX}/acme/flows/.github/workflows/call.yml"
  printf 'jobs:\n  y:\n    steps:\n      - uses: evil/inner@%s\n' "${SHA_B}" >"${FX}/acme/flows/.github/workflows/inner.yml"
  fixture evil/inner 'runs: {using: node24}'
  run "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"acme/flows/.github/workflows/inner.yml (called by "*"call.yml) calls evil/inner"* ]]
  # a listed neighbour with only listed actions passes; the inner workflow itself must be on the allow-list
  printf 'jobs:\n  y:\n    steps:\n      - run: "true"\n' >"${FX}/acme/flows/.github/workflows/inner.yml"
  run "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"calls acme/flows/.github/workflows/inner.yml, which is not in the Actions allow-list"* ]]
  sed -i "s|'acme/gone@\*'|'acme/gone@*' 'acme/flows/.github/workflows/inner.yml@*'|" "${BATS_TEST_TMPDIR}/settings.sh"
  run "${SCRIPT}"
  [ "${status}" -eq 0 ]
}

@test "a step-level ./ in a reusable workflow of another repository stays skipped" {
  printf 'jobs:\n  b:\n    uses: acme/flows/.github/workflows/call.yml@%s\n' "${SHA_A}" >"${T}/.github/workflows/w.yml"
  mkdir -p "${FX}/acme/flows/.github/workflows"
  printf 'jobs:\n  x:\n    steps:\n      - uses: ./.github/actions/local\n' >"${FX}/acme/flows/.github/workflows/call.yml"
  run "${SCRIPT}"
  [ "${status}" -eq 0 ]
}

@test "a reusable workflow without a pin is not read: the message names this repository's rule" {
  printf 'jobs:\n  b:\n    uses: acme/flows/.github/workflows/call.yml@main\n' >"${T}/.github/workflows/w.yml"
  run "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"this repository requires it for a reusable workflow too"* ]]
}

@test "a neighbour workflow that calls back to the first one ends, and passes when all is listed" {
  printf 'jobs:\n  b:\n    uses: acme/flows/.github/workflows/call.yml@%s\n' "${SHA_A}" >"${T}/.github/workflows/w.yml"
  mkdir -p "${FX}/acme/flows/.github/workflows"
  printf 'jobs:\n  x:\n    uses: ./.github/workflows/inner.yml\n' >"${FX}/acme/flows/.github/workflows/call.yml"
  printf 'jobs:\n  y:\n    uses: ./.github/workflows/call.yml\n' >"${FX}/acme/flows/.github/workflows/inner.yml"
  sed -i "s|'acme/gone@\*'|'acme/gone@*' 'acme/flows/.github/workflows/inner.yml@*'|" "${BATS_TEST_TMPDIR}/settings.sh"
  run timeout 20 "${SCRIPT}"
  [ "${status}" -eq 0 ]
}

# The shared CI's workflows (.github/shared-ci.txt), called by a final tag.
# shared_call REF: a job that calls the image release at REF. shared_fixtures: what it reaches, with STEP as the
# one step of its action.
# allow_too: the stand-in allow-list also prints the lines of $BATS_TEST_TMPDIR/shared-allowed.
allow_too() {
  grep -q shared-allowed "${NESTED_ACTIONS_SETTINGS}" ||
    printf 'cat %q\n' "${BATS_TEST_TMPDIR}/shared-allowed" >>"${NESTED_ACTIONS_SETTINGS}"
}
SHARED_REPO="$(grep -v '^#' "${BATS_TEST_DIRNAME}/../../.github/shared-ci.txt")"
SHARED="${SHARED_REPO}/.github/workflows/reusable-build-sign-attest.yml"
shared_call() {
  printf 'jobs:\n  b:\n    uses: %s@%s\n' "${1%@*}" "${1##*@}" >"${T}/.github/workflows/w.yml"
  printf '%s@*\n' "${SHARED}" "${SHARED_REPO}/.github/actions/x" \
    "${SHARED_REPO}/.github/workflows/inner.yml" >"${BATS_TEST_TMPDIR}/shared-allowed"
  allow_too
}
shared_fixtures() {
  local base="${FX}/${SHARED_REPO}/.github"
  mkdir -p "${base}/workflows" "${base}/actions/x"
  printf 'jobs:\n  x:\n    steps:\n      - uses: $/.github/actions/x\n  y:\n    uses: ./.github/workflows/inner.yml\n' >"${base}/workflows/reusable-build-sign-attest.yml"
  printf 'jobs:\n  z:\n    steps:\n      - uses: $/.github/actions/x\n' >"${base}/workflows/inner.yml"
  printf 'runs:\n  using: composite\n  steps:\n    - %s\n' "$1" >"${base}/actions/x/action.yml"
}

@test "a shared workflow called by a final tag passes, and what it calls is read at that tag" {
  shared_call "${SHARED}@v1.2.3"
  shared_fixtures "uses: actions/attest@${SHA_B}"
  fixture actions/attest 'runs: {using: node24, main: index.js}'
  run "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"all 1 pinned actions"* ]]
}

@test "behind a shared workflow's tag an action off the allow-list still fails" {
  shared_call "${SHARED}@v1.2.3"
  shared_fixtures "uses: evil/inner@${SHA_B}"
  fixture evil/inner 'runs: {using: node24, main: index.js}'
  run "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"calls evil/inner"* ]]
}

@test "a tag written inside a shared workflow is refused" {
  shared_call "${SHARED}@v1.2.3"
  shared_fixtures "uses: ${SHARED_REPO}/.github/actions/x@v1.2.3"
  run "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"not pinned to a full commit"* ]]
}

@test "no other reference by tag is taken" {
  local ref
  shared_fixtures 'run: "true"'
  for ref in "${SHARED}@v1" "${SHARED}@v1.2" "${SHARED}@v1.2.3-rc.1" "${SHARED}@v01.2.3" "${SHARED}@main" "${SHARED}@0123456" \
    "someone/${SHARED#*/}@v1.2.3" "${SHARED^}@v1.2.3" "${SHARED}@V1.2.3" "${SHARED/build-sign-attest/backend}@v1.2.3"; do
    shared_call "${ref}"
    run "${SCRIPT}"
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"${ref}"* && "${output}" == *"not pinned to a full commit"* ]]
  done
}

@test "a shared workflow by tag as a step's action is refused" {
  uses "${SHARED}" v1.2.3
  printf '%s@*\n' "${SHARED}" >"${BATS_TEST_TMPDIR}/shared-allowed"
  allow_too
  shared_fixtures 'run: "true"'
  run "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"not pinned to a full commit"* ]]
}
