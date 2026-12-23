#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# services-readers.bats — every script that reads scripts/services.yaml, against the SHIPPED file: no {release} or
# {fullname} placeholder reaches kubectl, helm or the output. Stand-ins only; no cluster is contacted.
# -----------------------------------------------------------------------------

# shellcheck disable=SC2016 # stub bodies are single-quoted on purpose: the stub expands them
bats_require_minimum_version 1.5.0

load lib/stubs

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  stubs_init
  unset DEPLOY_REQUEST_TIMEOUT_SECONDS DRY_RUN LIB_ASSUME_YES LIB_SERVICES_YAML
  stub_id_nonroot
  export NO_COLOR=1 LIB_TS=0 DEPLOY_RELEASE=shop
  stub kubectl '
case " $* " in
  *" --raw /version "*) echo "{\"gitVersion\":\"v1.30.0\"}" ;;
  *" config "*) echo stub-ctx ;;
esac'
  stub helm ''
  stub docker ''
}

# no_placeholder — neither the output of the last run nor a recorded tool call holds one.
no_placeholder() {
  run ! grep -E '\{(release|fullname)\}' "${STUB_LOG}" <(printf '%s\n' "$1")
}

# reads SCRIPT WANT ARGS... — runs it; WANT (a name the shipped file yields for release shop) is in what it did.
reads() {
  local script="$1" want="$2" out
  shift 2
  : >"${STUB_LOG}"
  run bash "${REPO_ROOT}/scripts/${script}" "$@"
  out="${output}"
  [ "${status}" -eq 0 ] || {
    printf '%s\n' "${out}"; return 1
  }
  grep -qF -e "${want}" "${STUB_LOG}" <(printf '%s\n' "${out}") || {
    printf 'no %s in:\n%s\n' "${want}" "${out}"; return 1
  }
  no_placeholder "${out}"
}

@test "logs.sh reads the shipped services.yaml" {
  reads logs.sh "logs -n shop-dev deployment/shop-backend" --env dev
  reads logs.sh "logs -n shop deployment/shop-frontend"
}

@test "k8s-env.sh apply and wait read the shipped services.yaml" {
  reads k8s-env.sh "rollout status deployment/shop-backend" wait --env dev
  reads k8s-env.sh "rollout status deployment/shop-frontend" apply --env dev --dry-run
}

@test "port-forward.sh reads the shipped services.yaml" {
  reads port-forward.sh "shop-backend" --env dev --dry-run
}

@test "rebuild-and-roll.sh reads the shipped services.yaml" {
  reads rebuild-and-roll.sh "deployment/shop-backend" --env dev --dry-run
}

@test "secrets.sh and db-backup.sh read the shipped services.yaml" {
  reads secrets.sh "-n shop " update --dry-run --key A=b
  reads db-backup.sh "shop-db" --dry-run
}

@test "a placeholder the loader does not know stops before any tool call" {
  local svc="${BATS_TEST_TMPDIR}/services.yaml"
  sed 's/{fullname}-backend/{fulname}-backend/' "${REPO_ROOT}/scripts/services.yaml" >"${svc}"
  LIB_SERVICES_YAML="${svc}" run bash "${REPO_ROOT}/scripts/logs.sh" -n ns1
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"unknown placeholder"* ]]
  run ! grep -q "kubectl logs" "${STUB_LOG}"
}

# A new reader must go through lib_services (lib/common.sh), which fills the placeholders.
@test "only the library parses services.yaml" {
  run ! grep -rnE 'python3[^|]*"\$\{(LIB_SERVICES_YAML|CONFIG)\}"' "${REPO_ROOT}/scripts" --include='*.sh' --exclude=common.sh
}
