#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# kubeconform.bats — scripts/ci/kubeconform.sh in a small copy of the tree, against stand-in helm, kubeconform,
# yq, python3 and k8s-bootstrap.sh: the pass and fail lines, the exit codes, the canaries, the render floor, the
# generated schemas, the guards, and the arguments kubeconform gets (local schemas only).
# -----------------------------------------------------------------------------

# shellcheck disable=SC2016 # stub bodies are single-quoted on purpose
bats_require_minimum_version 1.5.0

load lib/stubs

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  stubs_init
  printf 'abc' >"${BATS_TEST_TMPDIR}/spec"
  ABC=ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad
  P="${BATS_TEST_TMPDIR}/proj"
  mkdir -p "${P}/scripts/ci" "${P}/scripts/lib" "${P}/tools" "${P}/.tools/opt/k8s-openapi-1.0.0" \
    "${P}/charts/app/ci/crds" "${P}/deploy/external-secrets/a" "${P}/deploy/cloudflared"
  cp "${REPO_ROOT}/scripts/ci/kubeconform.sh" "${REPO_ROOT}/scripts/ci/render-floor.sh" "${P}/scripts/ci/"
  cp "${REPO_ROOT}/scripts/lib/common.sh" "${REPO_ROOT}/scripts/lib/sha256.sh" "${P}/scripts/lib/"
  cp "${REPO_ROOT}/project.yaml" "${P}/"
  mkdir -p "${P}/charts/app"
  cp "${REPO_ROOT}/charts/app/Chart.yaml" "${P}/charts/app/"
  echo '# generator' >"${P}/scripts/ci/kube_schemas.py"
  cp "${BATS_TEST_TMPDIR}/spec" "${P}/.tools/opt/k8s-openapi-1.0.0/k8s-openapi"
  printf 'k8s-openapi\t1.0.0\tany\thttps://example.invalid/x\t%s\n' "${ABC}" >"${P}/tools/pins.tsv"
  : >"${P}/charts/app/values.dev.yaml"
  : >"${P}/charts/app/ci/edge-values.yaml"
  : >"${P}/deploy/external-secrets/a/Chart.yaml"
  : >"${P}/deploy/cloudflared/c.yaml"
  printf '#!/usr/bin/env bash\necho "kind: ConfigMap"\n' >"${P}/scripts/k8s-bootstrap.sh"
  chmod +x "${P}/scripts/k8s-bootstrap.sh"
  # helm: 30 kinds (the floor is 27); fails when its arguments hold $STUB_HELM_FAIL_WHEN; adds a bad document
  # when they hold $STUB_HELM_BAD
  stub helm '[[ -z "${STUB_HELM_FAIL_WHEN:-}" || "$*" != *"$STUB_HELM_FAIL_WHEN"* ]] || { echo "boom from helm" >&2; exit 1; }
for _ in $(seq 30); do echo "kind: ConfigMap"; done
[[ -z "${STUB_HELM_BAD:-}" || "$*" != *"$STUB_HELM_BAD"* ]] || echo "# BADDOC"'
  # kubeconform: the canaries (unknownField, Widget) fail unless $STUB_CANARY_PASS; a BADDOC fails
  stub kubeconform 'f="${@: -1}"
if grep -qE "unknownField|Widget" "$f"; then [[ -z "${STUB_CANARY_PASS:-}" ]] || exit 0; echo "canary rejected"; exit 1; fi
if grep -q BADDOC "$f"; then echo "bad document"; exit 1; fi
echo "Summary: 30 resources found parsing stdin - Valid: 30, Invalid: 0, Errors: 0, Skipped: 0"'
  stub yq ':'
  # python3: the generator writes one file into its last argument, then dies when $STUB_GENERATOR_DIE
  stub python3 'if [[ "$*" == *" core "* ]]; then mkdir -p "${@: -1}"; echo "{}" > "${@: -1}/a.json"; [[ -z "${STUB_GENERATOR_DIE:-}" ]] || exit 1; fi'
  ORIG_PATH="${PATH}"
  export TMPDIR="${BATS_TEST_TMPDIR}/tmp"
  mkdir -p "${TMPDIR}"
  SCRIPT="${P}/scripts/ci/kubeconform.sh"
  CORE="${P}/.tools/k8s-schemas/v1.0.0-standalone-strict"
}

# A curated PATH without the named tool, with sha256sum added (the pin check runs first).
path_without() {
  local sha
  sha="$(PATH=/usr/bin:/bin command -v sha256sum)"
  stubs_path_without "$@"
  /usr/bin/ln -sf "${sha}" "${BATS_TEST_TMPDIR}/curated-path/"
}

@test "every render valid: one ok line each and the closing line, on stdout" {
  run --separate-stderr bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ "$(grep -c '^ok   ' <<<"${output}")" -eq 8 ]
  [[ "${output}" == *"ok   dev edge prometheus-operator: Valid: 30, Invalid: 0, Errors: 0, Skipped: 0"* ]]
  [[ "${output}" == *"ok   manifest deploy/cloudflared/c.yaml: Valid: 30"* ]]
  [[ "${output}" == *"ok   secret store a: Valid: 30"* ]]
  [ "${lines[-1]}" = "kubeconform: all 8 renders valid (strict, offline, Kubernetes 1.0.0)" ]
}

@test "--library-charts validates the bootstrap and the secret stores, and no other render" {
  run --separate-stderr bash "${SCRIPT}" --library-charts
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"ok   dev bootstrap: "* ]]
  [[ "${output}" == *"ok   prod bootstrap with the gmp ClusterRules: "* ]]
  [[ "${output}" == *"ok   secret store a: "* ]]
  [ "${lines[-1]}" = "kubeconform: all 3 renders valid (strict, offline, Kubernetes 1.0.0)" ]
}

@test "--library-charts fails on a store the validator refuses" {
  STUB_HELM_BAD="external-secrets/a" run --separate-stderr bash "${SCRIPT}" --library-charts
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"kubeconform: 1 of 3 renders failed: secret store a"* ]]
}

@test "--library-charts takes the spec from the tools of the kubeconform on PATH when the project has none" {
  mkdir -p "${BATS_TEST_TMPDIR}/gate/bin"
  mv "${P}/.tools/opt" "${BATS_TEST_TMPDIR}/gate/opt"
  cp "$(command -v kubeconform)" "${BATS_TEST_TMPDIR}/gate/bin/"
  PATH="${BATS_TEST_TMPDIR}/gate/bin:${PATH}" run --separate-stderr bash "${SCRIPT}" --library-charts
  [ "${status}" -eq 0 ]
  [ -d "${BATS_TEST_TMPDIR}/gate/k8s-schemas" ]
  [ ! -e "${P}/.tools/k8s-schemas" ]
}

@test "a failed render shows its stderr, the run goes on, exit 1, the count and the name in the last message" {
  STUB_HELM_FAIL_WHEN="monitoring.flavour=gmp" run --separate-stderr bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"FAIL dev edge gmp: the render failed"* ]]
  [[ "${output}" == *"boom from helm"* ]]
  [ "$(grep -c '^ok   ' <<<"${output}")" -eq 7 ]
  [[ "${stderr}" == *"kubeconform: 1 of 8 renders failed: dev edge gmp"* ]]
}

@test "a failed validation prints FAIL and the validator's text, exit 1" {
  STUB_HELM_BAD="cloudSqlProxy.enabled" run --separate-stderr bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *$'FAIL dev cloud sql proxy\nbad document'* ]]
  [[ "${stderr}" == *"kubeconform: 1 of 8 renders failed: dev cloud sql proxy"* ]]
}

@test "a canary that validates ends the run at once, before any render" {
  STUB_CANARY_PASS=1 run --separate-stderr bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"kubeconform: the core kind canary validated; the schemas are not strict"* ]]
  run ! stub_called "helm"
}

@test "a default render below the floor ends the run, exit 1" {
  stub helm 'echo "kind: ConfigMap"'
  run --separate-stderr bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"kubeconform: the default render is below its resource floor"* ]]
  [[ "${stderr}" == *"has 1 resources, below the floor of 27"* ]]
}

@test "kubeconform gets local schema locations only: no URL, no -ignore-missing-schemas, no default" {
  run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  run ! grep -E 'ignore-missing-schemas|://|schema-location default' <(grep '^kubeconform ' "${STUB_LOG}")
  [ "$(grep -c '^kubeconform .*-strict' "${STUB_LOG}")" -ge 8 ]
  grep -q -- "-schema-location ${P}/.tools/k8s-schemas/" "${STUB_LOG}"
  grep -q -- "-schema-location ${P}/charts/app/ci/crds/" "${STUB_LOG}"
}

@test "every missing tool is named with the install hint, exit 127" {
  local t
  for t in helm kubeconform yq python3; do
    PATH="${ORIG_PATH}"
    path_without "${t}"
    run -127 bash "${SCRIPT}"
    [[ "${output}" == *"kubeconform: ${t} is required (scripts/tools.sh install helm4 kubeconform yq)"* ]]
  done
}

@test "--help prints the usage on stdout and exits 0 before any tool is needed" {
  path_without helm kubeconform yq python3
  run --separate-stderr bash "${SCRIPT}" --help
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"kubeconform.sh"* ]]
  [ -z "${stderr}" ]
  run -0 bash "${SCRIPT}" -h
}

@test "a stray argument exits 2 and runs nothing" {
  run --separate-stderr bash "${SCRIPT}" extra
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"extra"* ]]
  run ! stub_called "helm"
}

@test "a pins file without the k8s-openapi row says so, exit 1" {
  : >"${P}/tools/pins.tsv"
  run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"kubeconform: tools/pins.tsv has no k8s-openapi row"* ]]
}

@test "a missing spec says how to install it, exit 1" {
  rm "${P}/.tools/opt/k8s-openapi-1.0.0/k8s-openapi"
  run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"is missing: run scripts/tools.sh install k8s-openapi"* ]]
}

@test "a pin row without a checksum never accepts the spec" {
  printf 'k8s-openapi\t1.0.0\tany\thttps://example.invalid/x\t\n' >"${P}/tools/pins.tsv"
  run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"does not match its pin"* ]]
  run ! stub_called "python3"
  run ! stub_called "helm"
}

@test "a pin row with only four columns never accepts the spec" {
  printf 'k8s-openapi\t1.0.0\tany\thttps://example.invalid/x\n' >"${P}/tools/pins.tsv"
  run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"does not match its pin"* ]]
}

@test "a spec that differs from its pin is refused, exit 1" {
  printf 'x' >>"${P}/.tools/opt/k8s-openapi-1.0.0/k8s-openapi"
  run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"does not match its pin; reinstall it"* ]]
}

@test "schemas are generated once: the second run does not call the generator" {
  run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ -f "${CORE}/.stamp" ]
  [ -f "${CORE}/a.json" ]
  : >"${STUB_LOG}"
  run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  run ! stub_called "python3"
}

@test "a generator that stops half way leaves no schemas the next run takes as complete" {
  STUB_GENERATOR_DIE=1 run bash "${SCRIPT}"
  [ "${status}" -ne 0 ]
  [ ! -e "${CORE}/.stamp" ]
  [ ! -e "${CORE}" ]
  run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  stub_called "python3 -I ${P}/scripts/ci/kube_schemas.py core"
  [ -f "${CORE}/.stamp" ]
  [ -f "${CORE}/a.json" ]
  [ ! -e "${CORE}.part" ]
}

@test "a changed generator regenerates the schemas" {
  run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  echo '# changed' >>"${P}/scripts/ci/kube_schemas.py"
  : >"${STUB_LOG}"
  run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  stub_called "python3 -I"
}

@test "the work directory is removed on exit, also after a failure" {
  run bash "${SCRIPT}"
  [ -z "$(ls -A "${TMPDIR}")" ]
  STUB_HELM_FAIL_WHEN="gmp" run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [ -z "$(ls -A "${TMPDIR}")" ]
}
