#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# deploy-settings-lib.bats — scripts/ci/deploy-settings-lib.sh: the six deploy settings as one
# generated values file. Empty writes nothing; any refusal names the variable and never its value.
# -----------------------------------------------------------------------------

setup() {
  LIB="$(dirname "${BATS_TEST_DIRNAME}")/../scripts/ci/deploy-settings-lib.sh"
  OUT="${BATS_TEST_TMPDIR}/deploy-settings.json"
  unset EDGE_MODE TRUSTED_PROXY_CIDRS TRUST_CF_CONNECTING_IP SECRET_STORE_NAME \
    SECRET_STORE_KEY_TEMPLATE SECRET_STORE_PROPERTY
}

run_lib() {
  run bash -c 'source "$1"; deploy_settings_lib::render_values "$2"' _ "${LIB}" "${OUT}"
}

@test "all six empty or unset: succeeds and writes no file" {
  run_lib
  [ "${status}" -eq 0 ]
  [ ! -e "${OUT}" ]
  EDGE_MODE="" TRUSTED_PROXY_CIDRS="" TRUST_CF_CONNECTING_IP="" SECRET_STORE_NAME="" \
    SECRET_STORE_KEY_TEMPLATE="" SECRET_STORE_PROPERTY="" run_lib
  [ "${status}" -eq 0 ]
  [ ! -e "${OUT}" ]
}

@test "every valid setting lands under its chart key, the CIDR list in network form" {
  EDGE_MODE=tunnel TRUSTED_PROXY_CIDRS="10.0.0.0/8, fd00::/8,192.0.2.7" TRUST_CF_CONNECTING_IP=true \
    SECRET_STORE_NAME=store-dev run_lib
  [ "${status}" -eq 0 ]
  [ "$(jq -c . "${OUT}")" = '{"edge":{"mode":"tunnel"},"config":{"TRUSTED_PROXY_CIDRS":"10.0.0.0/8,fd00::/8,192.0.2.7/32","TRUST_CF_CONNECTING_IP":"true"},"secrets":{"externalSecret":{"secretStoreRef":{"name":"store-dev"}}}}' ]
}

@test "only the set ones are written" {
  EDGE_MODE=ingress run_lib
  [ "${status}" -eq 0 ]
  [ "$(jq -c . "${OUT}")" = '{"edge":{"mode":"ingress"}}' ]
  rm -f "${OUT}"
  TRUST_CF_CONNECTING_IP=false run_lib
  [ "$(jq -c . "${OUT}")" = '{"config":{"TRUST_CF_CONNECTING_IP":"false"}}' ]
}

@test "EDGE_MODE: only gateway, ingress or tunnel" {
  for m in gateway ingress tunnel; do
    EDGE_MODE=${m} run_lib
    [ "${status}" -eq 0 ]
  done
  for v in Gateway "tunnel " nope "a b" zq; do
    EDGE_MODE="${v}" run_lib
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"EDGE_MODE"* ]]
    [[ "${output}" != *"${v}"* ]]
  done
}

@test "TRUST_CF_CONNECTING_IP: only true or false; true needs tunnel and CIDRs" {
  for v in TRUE yes 1 "false " zq; do
    TRUST_CF_CONNECTING_IP="${v}" run_lib
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"TRUST_CF_CONNECTING_IP"* ]]
    [[ "${output}" != *"${v}"* ]]
  done
  TRUST_CF_CONNECTING_IP=true run_lib
  [ "${status}" -eq 1 ]
  TRUST_CF_CONNECTING_IP=true EDGE_MODE=tunnel run_lib
  [ "${status}" -eq 1 ]
  TRUST_CF_CONNECTING_IP=true TRUSTED_PROXY_CIDRS=10.0.0.0/8 EDGE_MODE=gateway run_lib
  [ "${status}" -eq 1 ]
  TRUST_CF_CONNECTING_IP=true TRUSTED_PROXY_CIDRS=10.0.0.0/8 run_lib
  [ "${status}" -eq 1 ]
  TRUST_CF_CONNECTING_IP=true TRUSTED_PROXY_CIDRS=10.0.0.0/8 EDGE_MODE=tunnel run_lib
  [ "${status}" -eq 0 ]
}

@test "SECRET_STORE_NAME: a DNS label that is not the placeholder" {
  for v in your-secret-store Store a_b -a "a.b" "$(printf 'a%.0s' {1..64})"; do
    SECRET_STORE_NAME="${v}" run_lib
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"SECRET_STORE_NAME"* ]]
    [[ "${output}" != *"${v}"* ]]
  done
  SECRET_STORE_NAME="$(printf 'a%.0s' {1..63})" run_lib
  [ "${status}" -eq 0 ]
}

@test "the three store settings land together as strings under secrets.externalSecret" {
  SECRET_STORE_NAME=openbao SECRET_STORE_KEY_TEMPLATE='svc/dev/{key}' SECRET_STORE_PROPERTY=value run_lib
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
  [ "$(jq -c . "${OUT}")" = '{"secrets":{"externalSecret":{"secretStoreRef":{"name":"openbao"},"remoteKeyTemplate":"svc/dev/{key}","remoteProperty":"value"}}}' ]
  rm -f "${OUT}"
  SECRET_STORE_NAME=openbao SECRET_STORE_KEY_TEMPLATE='{key}' run_lib
  [ "$(jq -c . "${OUT}")" = '{"secrets":{"externalSecret":{"secretStoreRef":{"name":"openbao"},"remoteKeyTemplate":"{key}"}}}' ]
  rm -f "${OUT}"
  SECRET_STORE_NAME=openbao SECRET_STORE_PROPERTY=value run_lib
  [ "$(jq -c . "${OUT}")" = '{"secrets":{"externalSecret":{"secretStoreRef":{"name":"openbao"},"remoteProperty":"value"}}}' ]
}

@test "SECRET_STORE_KEY_TEMPLATE: the accepted forms" {
  for v in '{key}' '/{key}' '/svc/{key}' 'svc/dev/{key}' 'svc-dev-{key}' 'Svc_1.x/{key}/y' 'a/..b/{key}' \
    "$(printf 'a%.0s' {1..248}){key}"; do
    rm -f "${OUT}"
    SECRET_STORE_NAME=openbao SECRET_STORE_KEY_TEMPLATE="${v}" run_lib
    [ "${status}" -eq 0 ]
    [ "$(jq -r .secrets.externalSecret.remoteKeyTemplate "${OUT}")" = "${v}" ]
  done
}

@test "SECRET_STORE_KEY_TEMPLATE: refused forms, the value never printed" {
  for v in 'zq' '{key}{key}' 'zq/{key}/{key}' 'zq/{Key}' 'zq/{key}}' 'zq/{}{key}' 'zq {key}' 'zq/{key};x' "zq\$x/{key}" \
    '-zq/{key}' '.zq/{key}' '_zq/{key}' '//{key}' 'zq//{key}' './{key}' 'zq/./{key}' 'zq/../{key}' '{key}/..' \
    'zq/{key}/.' '/../{key}' $'zq/{key}\nzz' $'zq/{key}\n' "$(printf 'a%.0s' {1..249}){key}"; do
    SECRET_STORE_NAME=openbao SECRET_STORE_KEY_TEMPLATE="${v}" run_lib
    [ "${status}" -eq 1 ]
    [[ "${output}" == "::error::SECRET_STORE_KEY_TEMPLATE "* ]]
    [[ "${output}" != *"${v}"* ]]
    [ ! -e "${OUT}" ]
  done
}

@test "SECRET_STORE_PROPERTY: the accepted and the refused forms" {
  for v in value V1 a.b a_b-c "$(printf 'a%.0s' {1..63})"; do
    rm -f "${OUT}"
    SECRET_STORE_NAME=openbao SECRET_STORE_PROPERTY="${v}" run_lib
    [ "${status}" -eq 0 ]
    [ "$(jq -r .secrets.externalSecret.remoteProperty "${OUT}")" = "${v}" ]
  done
  rm -f "${OUT}"
  for v in -zq .zq _zq 'zq/x' 'zq x' 'zq{key}' $'zq\nx' "$(printf 'a%.0s' {1..64})"; do
    SECRET_STORE_NAME=openbao SECRET_STORE_PROPERTY="${v}" run_lib
    [ "${status}" -eq 1 ]
    [[ "${output}" == "::error::SECRET_STORE_PROPERTY "* ]]
    [[ "${output}" != *"${v}"* ]]
    [ ! -e "${OUT}" ]
  done
}

@test "a key template or a property without SECRET_STORE_NAME is refused, naming what is missing" {
  SECRET_STORE_KEY_TEMPLATE='zq/{key}' run_lib
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"SECRET_STORE_KEY_TEMPLATE"*"SECRET_STORE_NAME"* && "${output}" != *"zq/"* ]]
  SECRET_STORE_PROPERTY=zqzq run_lib
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"SECRET_STORE_PROPERTY"*"SECRET_STORE_NAME"* && "${output}" != *"zqzq"* ]]
  [ ! -e "${OUT}" ]
}

@test "TRUSTED_PROXY_CIDRS: host bits, garbage, the whole internet and empty lists are refused, the value never printed" {
  for v in 10.1.2.3/8 "not-a-cidr" 0.0.0.0/0 ::/0 "10.0.0.0/8,0.0.0.0/0" "10.0.0.0/33" ",," "  " "10.0.0.0/8;x" "10.0.0.0/8 10.1.0.0/16" "fd00::1/8" "10.0.0.0/8, 10.1.2.3/8" "7.7.7.7/8 , x" "zq"; do
    TRUSTED_PROXY_CIDRS="${v}" run_lib
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"TRUSTED_PROXY_CIDRS"* ]]
    [[ "${output}" != *"${v}"* ]]
    [[ "${output}" != *"${v// /}"* || "${v}" == "  " ]]
    [ ! -e "${OUT}" ]
  done
}

@test "TRUSTED_PROXY_CIDRS: networks that together cover a whole address family are refused" {
  for v in "0.0.0.0/1,128.0.0.0/1" "::/1,8000::/1" "0.0.0.0/1, 128.0.0.0/2 ,192.0.0.0/2" "10.0.0.0/8,0.0.0.0/1,128.0.0.0/1"; do
    TRUSTED_PROXY_CIDRS="${v}" run_lib
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"TRUSTED_PROXY_CIDRS"* ]]
    [[ "${output}" != *"${v}"* && "${output}" != *"${v// /}"* ]]
    [ ! -e "${OUT}" ]
  done
  TRUSTED_PROXY_CIDRS="0.0.0.0/1,::/1" run_lib
  [ "${status}" -eq 0 ]
}

@test "TRUSTED_PROXY_CIDRS: a bad value prints no Python traceback and no part of the value" {
  TRUSTED_PROXY_CIDRS="203.0.113.9/99" run_lib
  [ "${status}" -eq 1 ]
  [[ "${output}" != *"203.0.113"* && "${output}" != *"Traceback"* ]]
}

@test "TRUSTED_PROXY_CIDRS without python3 is refused, naming the tool" {
  mkdir -p "${BATS_TEST_TMPDIR}/nopy"
  for t in bash jq; do ln -s "$(command -v ${t})" "${BATS_TEST_TMPDIR}/nopy/${t}"; done
  TRUSTED_PROXY_CIDRS=10.0.0.0/8 PATH="${BATS_TEST_TMPDIR}/nopy" run_lib
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"python3"* ]]
}

@test "no value of a valid setting is printed either" {
  EDGE_MODE=tunnel TRUSTED_PROXY_CIDRS="198.51.100.0/24" TRUST_CF_CONNECTING_IP=true SECRET_STORE_NAME=store-x run_lib
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
}
