#!/usr/bin/env bash
# deploy-settings-lib.sh — source me. The one place the six per-environment deploy settings become chart values.
#
#   deploy_settings_lib::render_values OUTFILE
#
# Reads EDGE_MODE (gateway, ingress or tunnel: edge.mode), TRUSTED_PROXY_CIDRS (comma-separated CIDRs:
# config.TRUSTED_PROXY_CIDRS), TRUST_CF_CONNECTING_IP (true or false: config.TRUST_CF_CONNECTING_IP, a string)
# SECRET_STORE_NAME (a DNS label: secrets.externalSecret.secretStoreRef.name), SECRET_STORE_KEY_TEMPLATE (a
# remote key name with one {key}: secrets.externalSecret.remoteKeyTemplate) and SECRET_STORE_PROPERTY
# (secrets.externalSecret.remoteProperty), and writes the ones that are set to OUTFILE as a values file. All
# empty: writes nothing, so the committed values decide. The last two need SECRET_STORE_NAME.
# Any other value is refused with an `::error::` line on stderr naming the variable, never its value
# (these are identifying values and the logs of a public repository are public).
# The CIDR rule is the backend's (settings.py): a bare address is a /32 or /128, host bits are refused;
# A /0 network (0.0.0.0/0, ::/0), or networks that together cover a whole address family, are refused here
# as well: they would trust every client.
# deploy-env.sh calls this; drift-render.sh runs the deployed commit's deploy-env.sh, so both share it.

deploy_settings_lib::render_values() {
  local out="$1" mode="${EDGE_MODE:-}" cidrs="${TRUSTED_PROXY_CIDRS:-}" cf="${TRUST_CF_CONNECTING_IP:-}" store="${SECRET_STORE_NAME:-}"
  local template="${SECRET_STORE_KEY_TEMPLATE:-}" property="${SECRET_STORE_PROPERTY:-}" probe normalized=""
  [[ -n "${mode}${cidrs}${cf}${store}${template}${property}" ]] || return 0
  if [[ -n "${mode}" && ! "${mode}" =~ ^(gateway|ingress|tunnel)$ ]]; then
    echo "::error::EDGE_MODE is not accepted: use empty, gateway, ingress or tunnel" >&2
    return 1
  fi
  if [[ -n "${cf}" && ! "${cf}" =~ ^(true|false)$ ]]; then
    echo "::error::TRUST_CF_CONNECTING_IP is not accepted: use empty, true or false" >&2
    return 1
  fi
  if [[ -n "${store}" ]]; then
    if [[ ! "${store}" =~ ^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$ ]]; then
      echo "::error::SECRET_STORE_NAME is not accepted: use empty or one lower-case DNS label" >&2
      return 1
    fi
    if [[ "${store}" == your-secret-store ]]; then
      echo "::error::SECRET_STORE_NAME is the template's placeholder; set the environment's store name" >&2
      return 1
    fi
  fi
  if [[ -n "${template}" ]]; then
    # {key} stands for a key's name; any other brace, or a second {key}, fails the character class.
    probe="${template/\{key\}/k}"
    if [[ "${template}" != *'{key}'* || ${#template} -gt 253 || ! "${probe}" =~ ^/?[A-Za-z0-9][A-Za-z0-9_./-]*$ ||
      "${probe}" == *//* || "/${probe}/" == */./* || "/${probe}/" == */../* ]]; then
      echo "::error::SECRET_STORE_KEY_TEMPLATE is not accepted: use empty or a key name with one {key} (letters, digits, _ . / -; no //, . or .. part; at most 253 characters)" >&2
      return 1
    fi
  fi
  if [[ -n "${property}" && ! "${property}" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,62}$ ]]; then
    echo "::error::SECRET_STORE_PROPERTY is not accepted: use empty or letters, digits, _ . - (at most 63 characters)" >&2
    return 1
  fi
  if [[ -z "${store}" && -n "${template}" ]]; then
    echo "::error::SECRET_STORE_KEY_TEMPLATE needs SECRET_STORE_NAME set as well" >&2
    return 1
  fi
  if [[ -z "${store}" && -n "${property}" ]]; then
    echo "::error::SECRET_STORE_PROPERTY needs SECRET_STORE_NAME set as well" >&2
    return 1
  fi
  if [[ -n "${cidrs}" ]]; then
    command -v python3 >/dev/null || {
      echo "::error::TRUSTED_PROXY_CIDRS is checked with python3, which is not installed here" >&2
      return 1
    }
    normalized="$(CIDRS="${cidrs}" python3 -I -c '
import ipaddress, os, sys
try:
    nets = [ipaddress.ip_network(i.strip()) for i in os.environ["CIDRS"].split(",") if i.strip()]
except ValueError:
    sys.exit(1)
if not nets:
    sys.exit(1)
for version in (4, 6):
    same = [n for n in nets if n.version == version]
    if any(n.prefixlen == 0 for n in ipaddress.collapse_addresses(same)):
        sys.exit(1)
print(",".join(str(n) for n in nets))
' 2>/dev/null)" || normalized=""
  fi
  if [[ -n "${cidrs}" && -z "${normalized}" ]]; then
    echo "::error::TRUSTED_PROXY_CIDRS is not accepted: use comma-separated CIDRs in network form (no host bits, and not a default route that trusts every address)" >&2
    return 1
  fi
  if [[ "${cf}" == true && ("${mode}" != tunnel || -z "${cidrs}") ]]; then
    echo "::error::TRUST_CF_CONNECTING_IP=true needs EDGE_MODE=tunnel and TRUSTED_PROXY_CIDRS set" >&2
    return 1
  fi
  jq -n --arg mode "${mode}" --arg cidrs "${normalized}" --arg cf "${cf}" --arg store "${store}" \
    --arg template "${template}" --arg property "${property}" '
    (if $mode == "" then {} else {edge: {mode: $mode}} end)
    + (if $cidrs == "" and $cf == "" then {} else {config:
        ((if $cidrs == "" then {} else {TRUSTED_PROXY_CIDRS: $cidrs} end)
        + (if $cf == "" then {} else {TRUST_CF_CONNECTING_IP: $cf} end))} end)
    + (if $store == "" then {} else {secrets: {externalSecret:
        ({secretStoreRef: {name: $store}}
        + (if $template == "" then {} else {remoteKeyTemplate: $template} end)
        + (if $property == "" then {} else {remoteProperty: $property} end))}} end)' >"${out}"
}
