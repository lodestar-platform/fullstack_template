#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# goldens-ci.bats — the data the scripts under scripts/ci print, pinned byte for byte (and the exit status), so a
# later change to their code cannot change the output unseen: edge-api-host-lib.sh (one line per case: the status,
# stdout and stderr) and mask-derived.sh (the ::add-mask:: lines of a full input). The goldens live in golden/.
#
# A golden holds no placeholder, or has an extension the adapter rewrites. These are .txt files with a neutral
# service name. Regenerate on purpose with UPDATE_GOLDEN=1 bats tests/scripts/goldens-ci.bats, then read the diff.
# -----------------------------------------------------------------------------

# shellcheck disable=SC2016 # child bash snippets are single-quoted on purpose
bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  GOLD="${BATS_TEST_DIRNAME}/golden"
  export NO_COLOR=1 LIB_TS=0
  unset EDGE_API_HOST GCP_WIF_PROVIDER DRIFT_WIF_PROVIDER TRUSTED_PROXY_CIDRS GCP_DEPLOYER_SA DRIFT_SA GCP_PROJECT_ID
}

golden() {
  if [[ -n "${UPDATE_GOLDEN:-}" ]]; then
    printf '%s\n' "${output}" >"${GOLD}/$1"; return 0
  fi
  diff <(printf '%s\n' "${output}") "${GOLD}/$1"
}

# edge_case VALUE DOMAIN SUFFIX REPO_ROOT [preview] — one line: the EDGE_API_HOST value, the status, stdout, stderr.
edge_case() {
  local value="$1" out err rc
  out="$(EDGE_API_HOST="${value}" bash -c 'source "$1"; shift; edge_api_host_lib::compose_host "$@"' _ "${REPO_ROOT}/scripts/ci/edge-api-host-lib.sh" demo "${@:3:1}" "$2" "$4" "${5:-}" 2>"${BATS_TEST_TMPDIR}/err")" && rc=0 || rc=$?
  err="$(cat "${BATS_TEST_TMPDIR}/err")"
  printf 'EDGE_API_HOST=%s rc=%s out=[%s] err=[%s]\n' "${value}" "${rc}" "${out}" "${err}"
}

@test "golden: edge-api-host-lib.sh edge_api_host_lib::compose_host, every form and every refusal" {
  output="$({
    edge_case "" example.org -dev demo-dev.example.org
    edge_case true example.org -dev demo-dev.example.org
    edge_case true example.org "" demo.example.org
    edge_case true example.org -pr-7 demo-pr-7.example.org preview
    edge_case apiblue example.org -dev demo-dev.example.org
    edge_case apiblue example.org -dev demo-dev.example.org preview
    edge_case true "" -dev demo-dev.example.org
    edge_case Bad_Label example.org -dev demo-dev.example.org
    edge_case a.b example.org -dev demo-dev.example.org
    edge_case demo-dev example.org -dev demo-dev.example.org
    edge_case true example.org "-$(printf 'x%.0s' {1..60})" root.example.org
  })"
  golden edge-api-host-lib.txt
}

@test "golden: mask-derived.sh with every kind of input" {
  GCP_WIF_PROVIDER="projects/123456789012/locations/global/workloadIdentityPools/p/providers/q" \
    DRIFT_WIF_PROVIDER="//iam.googleapis.com/projects/222222222222/locations/global/workloadIdentityPools/p/providers/q" \
    GCP_DEPLOYER_SA="deployer@proj-one-12345.iam.gserviceaccount.com" \
    DRIFT_SA="drift@proj-two-67890.iam.gserviceaccount.com" \
    GCP_PROJECT_ID="proj-two-67890" \
    TRUSTED_PROXY_CIDRS=$'10.1.2.3, 192.0.2.0/24\n2001:db8::1,not-an-ip,1.2.3' \
    run --separate-stderr bash "${REPO_ROOT}/scripts/ci/mask-derived.sh"
  [ "${status}" -eq 0 ]
  [ "${stderr}" = "::warning::mask-derived.sh: TRUSTED_PROXY_CIDRS has 2 item(s) that give no mask (not an IP network, or too short)" ]
  golden mask-derived.txt
}
