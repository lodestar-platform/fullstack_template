#!/usr/bin/env bash
# edge-api-host-lib.sh — source me. The one place the optional `api` host (edge.hosts.api) is composed.
#
#   edge_api_host_lib::compose_host SERVICE SUFFIX DOMAIN ROOT_HOST [preview]
#
# Reads EDGE_API_HOST and prints the host, or nothing when it is empty or unset. Exits 1 with an
# `::error::` line on stderr (and prints nothing) otherwise; the line names the variable, never its value or a host. SUFFIX is the environment part of the name
# as the root host has it: "-<env>" (empty for production), or "-pr-<N>" for a preview, so the name is
# SERVICE-api SUFFIX.DOMAIN. EDGE_API_HOST is empty, exactly `true` (the composed name, for a shared
# domain), or one lower-case DNS label (`<label>.DOMAIN`, for a domain of one project).
# deploy-env.sh calls this; drift-render.sh runs the deployed commit's deploy-env.sh, so both compose here.

edge_api_host_lib::compose_host() {
  local service="$1" suffix="$2" domain="$3" root="$4" preview="${5:-}" value="${EDGE_API_HOST:-}" label host
  [[ -n "${value}" ]] || return 0
  if [[ -z "${domain}" ]]; then
    echo "::error::EDGE_API_HOST needs EDGE_DOMAIN (the zone the api host is composed under)" >&2
    return 1
  fi
  if [[ "${value}" == true ]]; then
    label="${service}-api${suffix}"
    if ((${#label} > 63)); then
      echo "::error::EDGE_API_HOST=true composes the label '${label}' (${#label} characters); a DNS label is at most 63 characters" >&2
      return 1
    fi
  elif [[ "${value}" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]]; then
    if [[ -n "${preview}" ]]; then
      echo "::error::EDGE_API_HOST is a DNS label, refused for a preview: every preview would share that host. It is probably set at the repository level; set it per environment, or use true so previews compose <service>-api-pr-<N>" >&2
      return 1
    fi
    label="${value}"
  else
    echo "::error::EDGE_API_HOST is not accepted: use empty, true, or one lower-case DNS label without a dot" >&2
    return 1
  fi
  host="${label}.${domain}"
  if [[ "${host}" == "${root}" ]]; then
    echo "::error::EDGE_API_HOST composes the same host as the root; choose another label" >&2
    return 1
  fi
  printf '%s\n' "${host}"
}
