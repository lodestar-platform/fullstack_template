#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# nested-actions-check.bats — scripts/ci/nested-actions-check.sh against fixture action.yml files
# (NESTED_ACTIONS_FIXTURES) in a small scanned tree (NESTED_ACTIONS_ROOT), and against a stub curl.
# No real network is used.
# -----------------------------------------------------------------------------

setup() {
  SCRIPT="$(dirname "$BATS_TEST_DIRNAME")/../scripts/ci/nested-actions-check.sh"
  T="$BATS_TEST_TMPDIR/tree"
  FX="$BATS_TEST_TMPDIR/fx"
  mkdir -p "$T/.github/workflows" "$FX"
  export NESTED_ACTIONS_ROOT="$T" NESTED_ACTIONS_FIXTURES="$FX"
  SHA_A=1111111111111111111111111111111111111111
  SHA_B=2222222222222222222222222222222222222222
}

# uses NAME@SHA: a workflow step that uses it. fixture OWNER/REPO[/SUB] BODY: its action.yml.
uses() { printf '    - uses: %s@%s # v1\n' "$1" "${2:-$SHA_A}" >> "$T/.github/workflows/w.yml"; }
fixture() { mkdir -p "$FX/$1"; printf '%s\n' "$2" > "$FX/$1/action.yml"; }

@test "a nested action that the allow-list covers passes" {
  uses actions/attest-sbom
  fixture actions/attest-sbom $'runs:\n  using: composite\n  steps:\n    - uses: actions/attest@'"$SHA_B"
  fixture actions/attest 'runs: {using: node24, main: index.js}'
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"all 1 pinned actions"* ]]
}

@test "a nested action missing from the allow-list fails, naming the wrapper, the action and the fix" {
  uses acme/wrap
  fixture acme/wrap $'runs:\n  using: composite\n  steps:\n    - uses: evil/inner@'"$SHA_B"
  fixture evil/inner 'runs: {using: node24, main: index.js}'
  run "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"acme/wrap calls evil/inner"* ]]
  [[ "$output" == *"NESTED_ACTIONS in scripts/github-settings.sh"* ]]
  [[ "$output" == *"--apply"* ]]
}

@test "the second level is followed" {
  uses acme/wrap
  fixture acme/wrap $'runs:\n  using: composite\n  steps:\n    - uses: actions/attest@'"$SHA_B"
  fixture actions/attest $'runs:\n  using: composite\n  steps:\n    - uses: deep/er@'"$SHA_B"
  fixture deep/er 'runs: {using: node24, main: index.js}'
  run "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"actions/attest (called by acme/wrap) calls deep/er"* ]]
}

@test "a subpath action is read at its subpath" {
  uses github/codeql-action/init
  fixture github/codeql-action/init $'runs:\n  using: composite\n  steps:\n    - uses: evil/inner@'"$SHA_B"
  fixture evil/inner 'runs: {using: node24, main: index.js}'
  run "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"github/codeql-action/init calls evil/inner"* ]]
}

@test "local and docker:// uses are skipped, and action.yaml is accepted" {
  uses acme/wrap
  mkdir -p "$FX/acme/wrap"
  printf '%s\n' 'runs:' '  steps:' '    - uses: ./.github/actions/local' '    - uses: docker://alpine:3' '    - uses: actions/attest@'"$SHA_B" > "$FX/acme/wrap/action.yaml"
  fixture actions/attest 'runs: {using: node24, main: index.js}'
  run "$SCRIPT"
  [ "$status" -eq 0 ]
}

@test "a pin that cannot be fetched fails closed" {
  uses acme/gone
  run "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"no action.yml or action.yaml for acme/gone"* ]]
}

@test "a nested action that cannot be fetched fails closed" {
  uses acme/wrap
  fixture acme/wrap $'runs:\n  steps:\n    - uses: actions/attest@'"$SHA_B"
  run "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"no action.yml or action.yaml for actions/attest"* ]]
}

@test "a tree with no pinned uses is an error, not a pass" {
  printf 'on: push\n' > "$T/.github/workflows/w.yml"
  run "$SCRIPT"
  [ "$status" -eq 1 ]
}

# A stub curl: answers per $CURL_CODE, records argv.
stub_curl() {
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  cat > "$BATS_TEST_TMPDIR/bin/curl" <<'STUB'
#!/usr/bin/env bash
echo "curl $*" >> "$CURL_LOG"
url="${*: -1}"
while (($#)); do case "$1" in -o) out="$2"; shift ;; -H) hdr="$2"; shift ;; esac; shift; done
[[ -z "${hdr-}" ]] || cat "${hdr#@}" >> "$CURL_LOG"
if [[ -n "${CURL_BODY+x}" ]]; then printf '%s' "$CURL_BODY" > "$out"
elif [[ "$url" == */attest-build-provenance/* || "$url" == */attest-sbom/* ]]; then
  printf 'runs:\n  using: composite\n  steps:\n    - uses: actions/attest@%s\n' "$(printf 'a%.0s' {1..40})" > "$out"
else printf 'runs: {using: node24, main: index.js}\n' > "$out"; fi
printf '%s' "${CURL_CODE:-200}"
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/curl"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH" CURL_LOG="$BATS_TEST_TMPDIR/curl.log"
  unset NESTED_ACTIONS_FIXTURES
}

@test "the token goes in a header file and never in the output or the command line" {
  stub_curl
  uses acme/wrap
  run env GITHUB_TOKEN=ghs_secrettoken123 "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" != *ghs_secrettoken123* ]]
  grep -q 'raw.githubusercontent.com/acme/wrap/1111' "$CURL_LOG"
  grep -q 'Authorization: Bearer ghs_secrettoken123' "$CURL_LOG"
  run grep -E '^curl .*ghs_secrettoken123' "$CURL_LOG"
  [ "$status" -eq 1 ]
}

@test "a server error after the retries fails closed and does not leak the token" {
  stub_curl
  uses acme/wrap
  run env GITHUB_TOKEN=ghs_secrettoken123 CURL_CODE=503 "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"failed (HTTP 503)"* ]]
  [[ "$output" != *ghs_secrettoken123* ]]
}

@test "the real tree passes when the attest wrappers call actions/attest" {
  stub_curl
  unset NESTED_ACTIONS_ROOT
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -q 'raw.githubusercontent.com/actions/attest/' "$CURL_LOG"
}

@test "the real tree fails when actions/attest is missing from the list" {
  stub_curl
  unset NESTED_ACTIONS_ROOT
  C="$BATS_TEST_TMPDIR/copy"
  mkdir -p "$C/scripts/ci"
  cp "$SCRIPT" "$C/scripts/ci/"
  sed 's/^NESTED_ACTIONS=(actions\/attest)/NESTED_ACTIONS=()/' "$(dirname "$SCRIPT")/../github-settings.sh" > "$C/scripts/github-settings.sh"
  chmod +x "$C/scripts/github-settings.sh"
  mkdir -p "$C/scripts/lib"
  cp "$(dirname "$SCRIPT")/../lib/common.sh" "$C/scripts/lib/"
  ln -s "$(cd "$(dirname "$SCRIPT")/../.." && pwd)/.github" "$C/.github"
  run "$C/scripts/ci/nested-actions-check.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"actions/attest-sbom calls actions/attest,"* ]]
  [[ "$output" == *"actions/attest-build-provenance calls actions/attest,"* ]]
}

@test "an empty body is an error, not a pass" {
  stub_curl
  uses acme/wrap
  run env CURL_BODY= "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"empty or has no top-level runs:"* ]]
}

@test "a body without runs: (a proxy page) is an error, not a pass" {
  stub_curl
  uses acme/wrap
  run env CURL_BODY='<html>blocked</html>' "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"empty or has no top-level runs:"* ]]
}

@test "an empty fixture is an error too" {
  uses acme/wrap
  fixture acme/wrap ''
  run "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"empty or has no top-level runs:"* ]]
}

@test "an empty body for a subpath action names the path once" {
  uses acme/tools/sub
  fixture acme/tools/sub ''
  run "$SCRIPT"
  [ "$status" -ne 0 ]
  [[ "$output" == *"acme/tools/sub at "* ]]
  [[ "$output" != *"subsub"* ]]
}

@test "a subpath of an already-listed repository fails when its full path isn't listed" {
  uses acme/wrap
  fixture acme/wrap $'runs:\n  steps:\n    - uses: github/codeql-action/unlisted@'"$SHA_B"
  fixture github/codeql-action/unlisted 'runs: {using: node24, main: index.js}'
  run "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"acme/wrap calls github/codeql-action/unlisted,"* ]]
  [[ "$output" == *"add github/codeql-action/unlisted to NESTED_ACTIONS"* ]]
}

@test "a nested subpath action passes when its full path is listed" {
  uses acme/wrap
  fixture acme/wrap $'runs:\n  steps:\n    - uses: github/codeql-action/init@'"$SHA_B"
  fixture github/codeql-action/init 'runs: {using: node24, main: index.js}'
  run "$SCRIPT"
  [ "$status" -eq 0 ]
}

@test "quoted values are parsed" {
  uses acme/wrap
  fixture acme/wrap $'runs:\n  steps:\n    - uses: "evil/one@'"$SHA_B"$'"\n    - uses: \'evil/two@'"$SHA_B"$'\''
  fixture evil/one 'runs: {using: node24}'
  fixture evil/two 'runs: {using: node24}'
  run "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"acme/wrap calls evil/one,"* ]]
  [[ "$output" == *"acme/wrap calls evil/two,"* ]]
}

@test "a tag-pinned nested action is followed and judged" {
  uses acme/wrap
  fixture acme/wrap $'runs:\n  steps:\n    - uses: evil/inner@v1.2.3'
  fixture evil/inner 'runs: {using: node24}'
  run "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"acme/wrap calls evil/inner,"* ]]
}

@test "a uses: in a YAML comment is ignored" {
  uses acme/wrap
  fixture acme/wrap $'runs:\n  steps:\n    # - uses: evil/inner@'"$SHA_B"$'\n    - uses: actions/attest@'"$SHA_B"' # uses: evil/other@'"$SHA_B"
  fixture actions/attest 'runs: {using: node24}'
  run "$SCRIPT"
  [ "$status" -eq 0 ]
}

@test "a uses: line inside a run: block is read as a nested use and fails closed with a clear message" {
  uses acme/wrap
  fixture acme/wrap $'runs:\n  steps:\n    - run: |\n        echo hi\n        uses: evil/inner@'"$SHA_B"
  run "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"acme/wrap calls evil/inner,"* ]]
}
