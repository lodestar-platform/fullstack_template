#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# secrets-files.bats — scripts/ci/secrets-files-lib.sh (the `e2e.sh render` check that the backend
# and the migration read the app Secret as files) against the real chart render: it passes, and it
# fails when the SECRETS_DIR env entry or the mount is gone from either workload alone.
# -----------------------------------------------------------------------------

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(dirname "${BATS_TEST_DIRNAME}")/.."
  command -v helm >/dev/null || skip "helm is not installed"
  # shellcheck disable=SC1091
  source "${REPO_ROOT}/scripts/ci/secrets-files-lib.sh"
  export HELM_CONFIG_HOME="${BATS_TEST_TMPDIR}/helm/config" HELM_CACHE_HOME="${BATS_TEST_TMPDIR}/helm/cache" HELM_DATA_HOME="${BATS_TEST_TMPDIR}/helm/data"
  helm template svc "${REPO_ROOT}/charts/app" -n app -f "${REPO_ROOT}/charts/app/ci/identity.yaml" >"${BATS_TEST_TMPDIR}/render.yaml"
}

# without KIND COMP REGEX: the render minus the lines that match REGEX (and, for the SECRETS_DIR name
# line, the value line after it) in the one document of that kind and component (POSIX awk).
without() {
  awk -v kind="$1" -v comp="$2" -v re="$3" '
    function emit(   i, skip) {
      for (i = 1; i <= n; i++) {
        if (k == kind && c == comp && skip_next) { skip_next = 0; continue }
        if (k == kind && c == comp && buf[i] ~ re) { skip_next = (buf[i] ~ /SECRETS_DIR/); continue }
        print buf[i]
      }
      n = 0; k = ""; c = ""; skip_next = 0
    }
    /^---$/ { emit(); print; next }
    { buf[++n] = $0 }
    /^kind: / { k = $2 }
    /^ *app.kubernetes.io\/component: / { c = $2 }
    END { emit() }' "${BATS_TEST_TMPDIR}/render.yaml"
}

@test "the real render passes" {
  run secrets_files_lib::list_missing <"${BATS_TEST_TMPDIR}/render.yaml"
  [ -z "${output}" ]
}

@test "no SECRETS_DIR env entry in the backend Deployment alone fails, naming it" {
  without Deployment backend '^ *- name: SECRETS_DIR$' >"${BATS_TEST_TMPDIR}/x.yaml"
  run ! cmp -s "${BATS_TEST_TMPDIR}/x.yaml" "${BATS_TEST_TMPDIR}/render.yaml"
  run secrets_files_lib::list_missing <"${BATS_TEST_TMPDIR}/x.yaml"
  [ "${output}" = "backend: no SECRETS_DIR env entry" ]
}

@test "no SECRETS_DIR env entry in the migration Job alone fails, naming it" {
  without Job migration '^ *- name: SECRETS_DIR$' >"${BATS_TEST_TMPDIR}/x.yaml"
  run ! cmp -s "${BATS_TEST_TMPDIR}/x.yaml" "${BATS_TEST_TMPDIR}/render.yaml"
  run secrets_files_lib::list_missing <"${BATS_TEST_TMPDIR}/x.yaml"
  [ "${output}" = "migration: no SECRETS_DIR env entry" ]
}

@test "no mount in one workload alone fails, naming it" {
  without Deployment backend 'mountPath: /run/secrets/app$' >"${BATS_TEST_TMPDIR}/x.yaml"
  run secrets_files_lib::list_missing <"${BATS_TEST_TMPDIR}/x.yaml"
  [ "${output}" = "backend: no /run/secrets/app mount" ]
}
