#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# mask-derived.sh — masks what is derived from a secret (the project number inside a WIF provider, each
# CIDR). The inputs come only from `secrets.X` expressions, so they are empty when the value is a variable.
# -----------------------------------------------------------------------------

bats_require_minimum_version 1.5.0

setup() {
  SCRIPT="$(dirname "${BATS_TEST_DIRNAME}")/../scripts/ci/mask-derived.sh"
  unset GCP_WIF_PROVIDER DRIFT_WIF_PROVIDER TRUSTED_PROXY_CIDRS GCP_DEPLOYER_SA DRIFT_SA GCP_PROJECT_ID
}

@test "nothing set: prints nothing" {
  run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
}

@test "the project number of a WIF provider is masked, and only it" {
  GCP_WIF_PROVIDER="projects/123456789012/locations/global/workloadIdentityPools/pool/providers/prov" run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "::add-mask::123456789012" ]
}

@test "the full provider URL form and the drift provider are masked too" {
  GCP_WIF_PROVIDER="//iam.googleapis.com/projects/111111111111/locations/global/workloadIdentityPools/p/providers/q" \
    DRIFT_WIF_PROVIDER="projects/222222222222/locations/global/workloadIdentityPools/p/providers/q" run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ "${output}" = $'::add-mask::111111111111\n::add-mask::222222222222' ]
}

@test "each CIDR of the list is masked on its own" {
  TRUSTED_PROXY_CIDRS="10.0.0.0/8, 192.0.2.0/24 ,fd00::/8,," run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ "${output}" = $'::add-mask::10.0.0.0/8\n::add-mask::192.0.2.0/24\n::add-mask::fd00::/8' ]
}

@test "a provider without a project number masks nothing and prints nothing else on stdout" {
  GCP_WIF_PROVIDER="not-a-provider-name" run --separate-stderr bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
  [ "${stderr}" = "::warning::mask-derived.sh: GCP_WIF_PROVIDER is set but holds no part this script can mask" ]
}

@test "the script reads no other input and prints no value outside an add-mask line" {
  GCP_WIF_PROVIDER="projects/123456789012/locations/global/workloadIdentityPools/pool/providers/prov" \
    TRUSTED_PROXY_CIDRS=10.0.0.0/8 run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  while IFS= read -r line; do [[ "${line}" == ::add-mask::* ]]; done <<<"${output}"
  [[ "${output}" != *"workloadIdentityPools"* ]]
}

@test "every line of a multi-line list is masked, not only the first" {
  TRUSTED_PROXY_CIDRS=$'10.0.0.0/8\n192.0.2.0/24,198.51.100.0/24\r\n  fd00::/8  ' run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ "${output}" = $'::add-mask::10.0.0.0/8\n::add-mask::192.0.2.0/24\n::add-mask::198.51.100.0/24\n::add-mask::fd00::/8' ]
}

@test "a bare address and a CIDR with host bits are masked raw and in network form" {
  TRUSTED_PROXY_CIDRS="10.0.0.1,10.1.2.3/8" run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ "${output}" = $'::add-mask::10.0.0.1\n::add-mask::10.0.0.1/32\n::add-mask::10.1.2.3/8\n::add-mask::10.0.0.0/8' ]
}

@test "an item that is not a CIDR is not masked" {
  TRUSTED_PROXY_CIDRS="abc,10.0.0.0/8,not a cidr" run --separate-stderr bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "::add-mask::10.0.0.0/8" ]
  [ "${stderr}" = "::warning::mask-derived.sh: TRUSTED_PROXY_CIDRS has 2 item(s) that give no mask (not an IP network, or too short)" ]
}

@test "no mask is shorter than 5 characters" {
  TRUSTED_PROXY_CIDRS="::/0,1::/8,::1" GCP_WIF_PROVIDER="projects/1234/locations/global/x" run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  while IFS= read -r line; do [ "${#line}" -ge 17 ]; done <<<"${output}"
  [[ "${output}" != *"::add-mask::::/0"$'\n'* && "${output}" != *"::add-mask::1234" ]]
}

@test "without python3 a CIDR list is refused rather than left unmasked, with exit 127" {
  mkdir -p "${BATS_TEST_TMPDIR}/nopy"
  ln -s "$(command -v bash)" "${BATS_TEST_TMPDIR}/nopy/bash"
  TRUSTED_PROXY_CIDRS=10.0.0.0/8 PATH="${BATS_TEST_TMPDIR}/nopy" run -127 bash "${SCRIPT}"
  [[ "${output}" == *"python3"* && "${output}" != *"10.0.0.0"* ]]
}

@test "the project id of a secret service account is masked when the project id is no secret" {
  GCP_DEPLOYER_SA="gh-deployer-dev@my-project-1.iam.gserviceaccount.com" DRIFT_SA="gh-drift-dev@other-proj-2.iam.gserviceaccount.com" run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ "${output}" = $'::add-mask::my-project-1\n::add-mask::other-proj-2' ]
}

@test "the project id is not masked a second time when the project id is itself a secret" {
  GCP_PROJECT_ID=my-project-1 GCP_DEPLOYER_SA="gh-deployer-dev@my-project-1.iam.gserviceaccount.com" run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
}

@test "a python3 that fails fails the step instead of masking nothing" {
  mkdir -p "${BATS_TEST_TMPDIR}/badpy"
  ln -s "$(command -v bash)" "${BATS_TEST_TMPDIR}/badpy/bash"
  printf '#!/bin/sh\nexit 3\n' >"${BATS_TEST_TMPDIR}/badpy/python3"
  chmod +x "${BATS_TEST_TMPDIR}/badpy/python3"
  TRUSTED_PROXY_CIDRS=10.0.0.0/8 PATH="${BATS_TEST_TMPDIR}/badpy" run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"::error::"*"python3 failed"* ]]
  [[ "${output}" != *"10.0.0.0"* ]]
}

@test "the deployer account's project is skipped only when it equals the project id secret" {
  GCP_PROJECT_ID=another-project GCP_DEPLOYER_SA="gh-deployer-dev@my-project-1.iam.gserviceaccount.com" run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "::add-mask::my-project-1" ]
  GCP_PROJECT_ID=my-project-1 GCP_DEPLOYER_SA="gh-deployer-dev@my-project-1.iam.gserviceaccount.com" run bash "${SCRIPT}"
  [ -z "${output}" ]
}

@test "the Compute Engine and Cloud Services accounts mask their project number, the App Engine account its project id" {
  GCP_DEPLOYER_SA="123456789012-compute@developer.gserviceaccount.com" DRIFT_SA="210987654321@cloudservices.gserviceaccount.com" run --separate-stderr bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ "${output}" = $'::add-mask::123456789012\n::add-mask::210987654321' ]
  [ -z "${stderr}" ]
  GCP_DEPLOYER_SA="my-project-1@appspot.gserviceaccount.com" run --separate-stderr bash "${SCRIPT}"
  [ "${output}" = "::add-mask::my-project-1" ]
  [ -z "${stderr}" ]
}

@test "the App Engine account's project is skipped when it equals the project id secret, without a warning" {
  GCP_PROJECT_ID=my-project-1 GCP_DEPLOYER_SA="my-project-1@appspot.gserviceaccount.com" run --separate-stderr bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
  [ -z "${stderr}" ]
}

@test "a set variable with no known part, and a list with items that are no network, warn by name only (SENTINEL)" {
  GCP_WIF_PROVIDER="SENTINEL-wif-qz7k" DRIFT_WIF_PROVIDER="SENTINEL-drift-qz7k" GCP_DEPLOYER_SA="SENTINEL-sa-qz7k@example.org" \
    DRIFT_SA="SENTINEL-dsa-qz7k@developer.gserviceaccount.com" TRUSTED_PROXY_CIDRS="10.0.0.0/8,SENTINEL-cidr-qz7k,SENTINEL2-qz7k" \
    run --separate-stderr bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "::add-mask::10.0.0.0/8" ]
  [ "$(grep -c '^::warning::' <<<"${stderr}")" -eq 5 ]
  [ "$(wc -l <<<"${stderr}")" -eq 5 ]
  for name in GCP_WIF_PROVIDER DRIFT_WIF_PROVIDER GCP_DEPLOYER_SA DRIFT_SA; do
    [[ "${stderr}" == *"::warning::mask-derived.sh: ${name} is set but holds no part this script can mask"* ]]
  done
  [[ "${stderr}" == *"TRUSTED_PROXY_CIDRS has 2 item(s) that give no mask (not an IP network, or too short)"* ]]
  for part in SENTINEL qz7k example developer wif drift cidr; do
    [[ "${stderr}" != *"${part}"* && "${output}" != *"${part}"* ]]
  done
}

@test "a variable that holds a known part gives no warning, and an empty one is not set" {
  GCP_WIF_PROVIDER="projects/123456789012/locations/global/x" GCP_DEPLOYER_SA="a@my-project-1.iam.gserviceaccount.com" \
    TRUSTED_PROXY_CIDRS="10.0.0.0/8" DRIFT_SA="" DRIFT_WIF_PROVIDER="" run --separate-stderr bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ -z "${stderr}" ]
}

@test "-h and --help print the usage and exit 0, a stray word or an unknown option exits 2 and prints no mask" {
  for h in -h --help; do
    run --separate-stderr bash "${SCRIPT}" "${h}"
    [ "${status}" -eq 0 ]
    [[ "${output}" == "usage: mask-derived.sh"* ]]
    [ -z "${stderr}" ]
  done
  for a in --nope stray; do
    TRUSTED_PROXY_CIDRS=10.0.0.0/8 run --separate-stderr bash "${SCRIPT}" "${a}"
    [ "${status}" -eq 2 ]
    [ -z "${output}" ]
    [[ "${stderr}" == "usage: mask-derived.sh"* ]]
  done
  TRUSTED_PROXY_CIDRS=10.0.0.0/8 run --separate-stderr bash "${SCRIPT}" -h extra
  [ "${status}" -eq 0 ]
}

@test "with only bash on the PATH the provider and account forms are still masked, with no banner and no stamp" {
  mkdir -p "${BATS_TEST_TMPDIR}/onlybash"
  ln -s "$(command -v bash)" "${BATS_TEST_TMPDIR}/onlybash/bash"
  GCP_WIF_PROVIDER="projects/123456789012/locations/global/x" GCP_DEPLOYER_SA="a@my-project-1.iam.gserviceaccount.com" \
    run --separate-stderr env PATH="${BATS_TEST_TMPDIR}/onlybash" "$(command -v bash)" "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ "${output}" = $'::add-mask::123456789012\n::add-mask::my-project-1' ]
  [ -z "${stderr}" ]
}

@test "a list with no item, a network with nothing to mask and a provider name with a too short number warn by name" {
  TRUSTED_PROXY_CIDRS=" , " run --separate-stderr bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
  [ "${stderr}" = "::warning::mask-derived.sh: TRUSTED_PROXY_CIDRS is set but holds no part this script can mask" ]
  TRUSTED_PROXY_CIDRS="::/0" run --separate-stderr bash "${SCRIPT}"
  [ -z "${output}" ]
  [ "${stderr}" = "::warning::mask-derived.sh: TRUSTED_PROXY_CIDRS has 1 item(s) that give no mask (not an IP network, or too short)" ]
  GCP_WIF_PROVIDER="projects/1234/locations/global/x" run --separate-stderr bash "${SCRIPT}"
  [ -z "${output}" ]
  [ "${stderr}" = "::warning::mask-derived.sh: GCP_WIF_PROVIDER is set but holds no part this script can mask" ]
}

@test "a service agent account masks its number, not the agent's domain" {
  GCP_DEPLOYER_SA="service-123456789012@gcp-sa-x.iam.gserviceaccount.com" run --separate-stderr bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "::add-mask::123456789012" ]
  [ -z "${stderr}" ]
}

@test "a name that merely ends in service-<number> still has its project masked, not only the number" {
  GCP_DEPLOYER_SA="ci-service-12345@made-up-proj.iam.gserviceaccount.com" run --separate-stderr bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "::add-mask::made-up-proj" ]
  [ -z "${stderr}" ]
}

@test "service-<number> masks the project and the number, and a number that is too short is silent beside a masked project" {
  GCP_DEPLOYER_SA="service-12345@made-up-proj.iam.gserviceaccount.com" run --separate-stderr bash "${SCRIPT}"
  [ "${output}" = $'::add-mask::12345\n::add-mask::made-up-proj' ]
  [ -z "${stderr}" ]
  GCP_DEPLOYER_SA="service-1@made-up-proj.iam.gserviceaccount.com" run --separate-stderr bash "${SCRIPT}"
  [ "${output}" = "::add-mask::made-up-proj" ]
  [ -z "${stderr}" ]
  GCP_DEPLOYER_SA="service-12345678@compute-system.iam.gserviceaccount.com" run --separate-stderr bash "${SCRIPT}"
  [ "${output}" = $'::add-mask::12345678\n::add-mask::compute-system' ]
  [ -z "${stderr}" ]
}

@test "a service agent in gcp-sa-<name> masks its number only, and another name in gcp-sa-<name> keeps its project masked" {
  GCP_DEPLOYER_SA="service-12345678@gcp-sa-x.iam.gserviceaccount.com" run --separate-stderr bash "${SCRIPT}"
  [ "${output}" = "::add-mask::12345678" ]
  [ -z "${stderr}" ]
  GCP_DEPLOYER_SA="deployer@gcp-sa-prod.iam.gserviceaccount.com" run --separate-stderr bash "${SCRIPT}"
  [ "${output}" = "::add-mask::gcp-sa-prod" ]
  [ -z "${stderr}" ]
}
