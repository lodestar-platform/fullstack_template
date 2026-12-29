#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# goldens.bats — the data the scripts under scripts/ print on stdout, pinned byte for byte, so a later
# change to a script's code cannot change its output unseen: k8s-bootstrap.sh (the arguments it hands to helm),
# render-admission-policy.sh (the lines it fills in), github-settings.sh --print-allowlist,
# smoke-test.sh --format json|junit, tools.sh list (the tool names). The goldens live in golden/.
#
# A golden holds no placeholder, or has an extension the adapter rewrites (.snap): the adopted copy's script
# and its golden then change together. Runs set LIB_TS=0 and NO_COLOR=1. Regenerate on purpose with
# UPDATE_GOLDEN=1 bats tests/scripts/goldens.bats, then read the diff.
#
# Stubs only: helm and kubectl are the shared deny stubs (k8s-bootstrap gets a recording helm); curl answers
# every check with the same body and status. yq is the pinned one, a pure reader of the config files.
# -----------------------------------------------------------------------------

# shellcheck disable=SC2016,SC2030,SC2031 # stub bodies and library snippets are single-quoted on purpose: the stub or the child bash expands them, and bats sets status/output through run in helpers
bats_require_minimum_version 1.5.0

load lib/stubs

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  GOLD="${BATS_TEST_DIRNAME}/golden"
  stubs_init
  stub_id_nonroot
  export NO_COLOR=1 LIB_TS=0
  unset DRY_RUN DEPLOY_RELEASE LIB_ASSUME_YES
}

# golden FILE — $output must equal the golden file; UPDATE_GOLDEN=1 rewrites it instead.
golden() {
  if [[ -n "${UPDATE_GOLDEN:-}" ]]; then
    printf '%s\n' "${output}" >"${GOLD}/$1"; return 0
  fi
  diff <(printf '%s\n' "${output}") "${GOLD}/$1"
}

# own_tree: a copy of the script and .github in $COPY without the calls of shared workflows. Such a call adds
# .github/allowed-actions.txt to the output (github-settings.bats); the golden pins the tree's own actions.
own_tree() {
  COPY="${BATS_TEST_TMPDIR}/own"
  mkdir -p "${COPY}/scripts"
  cp "${REPO_ROOT}/scripts/github-settings.sh" "${COPY}/scripts/"
  cp -R "${REPO_ROOT}/scripts/lib" "${COPY}/scripts/lib"
  cp -R "${REPO_ROOT}/.github" "${COPY}/.github"
  find "${COPY}/.github/workflows" -type f -exec sed -i -E \
    '/^[[:space:]-]*uses:[[:space:]]*[^.[:space:]][^[:space:]]*\/\.github\/workflows\//d' {} +
}

@test "golden: github-settings.sh --print-allowlist" {
  own_tree
  run --separate-stderr bash "${COPY}/scripts/github-settings.sh" --print-allowlist
  [ "${status}" -eq 0 ]
  [ -z "${stderr}" ]
  golden github-settings-allowlist.txt
}

@test "golden: render-admission-policy.sh fills the placeholders (the lines it changes)" {
  run --separate-stderr bash "${REPO_ROOT}/scripts/render-admission-policy.sh" Acme/Wid.get
  [ "${status}" -eq 0 ]
  [ -z "${stderr}" ]
  [[ "${output}" != *"<Owner>"* && "${output}" != *"<owner>"* && "${output}" != *"<Repo>"* && "${output}" != *"<repo>"* ]]
  output="$(grep -F -e 'Acme/Wid.get' -e 'Wid\.get' -e 'acme/wid.get' <<<"${output}")"
  golden render-admission-policy.txt
}

@test "render-admission-policy.sh refuses a slug that is not Owner/Repo with exit 2 and a usage line" {
  run --separate-stderr bash "${REPO_ROOT}/scripts/render-admission-policy.sh" not-a-slug
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == "usage: "*"<Owner>/<Repo>"* ]]
  [ -z "${output}" ]
}

@test "golden: smoke-test.sh --format json (the report file)" {
  stub curl 'printf "{}\n200"'
  run bash "${REPO_ROOT}/scripts/smoke-test.sh" --base-url http://127.0.0.1:9 --format json --out "${BATS_TEST_TMPDIR}/r.json"
  [ "${status}" -eq 1 ] # today: the two stubbed checks that expect 201 fail
  [ -f "${BATS_TEST_TMPDIR}/r.json" ]
  output="$(cat "${BATS_TEST_TMPDIR}/r.json")"
  golden smoke-test-json.txt
}

@test "golden: smoke-test.sh --format junit (the report file)" {
  stub curl 'printf "{}\n200"'
  run bash "${REPO_ROOT}/scripts/smoke-test.sh" --base-url http://127.0.0.1:9 --format junit --out "${BATS_TEST_TMPDIR}/r.xml"
  [ "${status}" -eq 1 ] # today: the two stubbed checks that expect 201 fail
  [ -f "${BATS_TEST_TMPDIR}/r.xml" ]
  output="$(cat "${BATS_TEST_TMPDIR}/r.xml")"
  golden smoke-test-junit.txt
}

@test "tools.sh list prints 'name version [mise tool]' lines and still names every tool of the golden" {
  run --separate-stderr bash "${REPO_ROOT}/scripts/tools.sh" list
  [ "${status}" -eq 0 ]
  [ -z "${stderr}" ]
  bad="$(grep -Env '^[A-Za-z0-9._-]+ [0-9][^ ]* ?[^ ]*$' <<<"${output}" || true)"
  [ -z "${bad}" ]
  names="$(awk '{print $1}' <<<"${output}" | LC_ALL=C sort)"
  # The list is per platform, so only the golden names must be present; a new tool may be added.
  [ -z "$(LC_ALL=C comm -23 "${GOLD}/tools-list-names.txt" <(printf '%s\n' "${names}"))" ]
}

# k8s-bootstrap.sh prints what helm renders; here helm is a recorder that answers with the objects the script picks,
# so the golden is the argument list the script builds, in order, with the checkout path replaced.
bootstrap_golden() {
  command -v yq >/dev/null || {
    echo "yq not found: run make tools (scripts/tools.sh install yq)" >&2; return 1
  }
  stub helm 'echo "== helm $*" >>"$BATS_TEST_TMPDIR/args"
for o in Role:x-role RoleBinding:x-binding; do printf -- "---\nkind: %s\nmetadata:\n  name: %s\n" "${o%:*}" "${o#*:}"; done'
  run --separate-stderr bash "${REPO_ROOT}/scripts/k8s-bootstrap.sh" "$@"
  [ "${status}" -eq 0 ]
  [ -z "${stderr}" ]
  [[ "${output}" == *"kind: Role"*"kind: RoleBinding"* ]]
  output="$(sed "s|${REPO_ROOT}|<root>|g" "${BATS_TEST_TMPDIR}/args")"
}

@test "golden: k8s-bootstrap.sh dev" {
  bootstrap_golden dev --release fx-svc
  golden k8s-bootstrap-dev.snap
}

@test "golden: k8s-bootstrap.sh prod with every flag" {
  bootstrap_golden prod --release fx-svc --namespace fx-ns --no-db --chart-set image.tag=fx --chart-set-string k=1
  golden k8s-bootstrap-prod.snap
}
