#!/usr/bin/env bash
# mask-derived.sh — mask what is derived from a secret, so a log line that holds only a part of it stays hidden.
#
# GitHub masks a secret's whole value, not the pieces of it: the project number inside a Workload Identity
# provider name (projects/<number>/...), the project id inside a service account (name@<project>.iam...) and each
# CIDR of a list would show unmasked when a tool prints just that part. For the values that came from SECRETS
# (the step's env sets each from a bare `secrets.X`, so it is empty when the value is a variable and this script
# does nothing), print `::add-mask::` for the project number of GCP_WIF_PROVIDER and DRIFT_WIF_PROVIDER, for the
# part of GCP_DEPLOYER_SA and DRIFT_SA that names the project, and for every item of TRUSTED_PROXY_CIDRS (items
# split on commas and on every line), as written and in network form (a bare address gets its /32 or /128).
# The account forms: name@<project>.iam.gserviceaccount.com and <project>@appspot.gserviceaccount.com give the
# project id (not when it equals GCP_PROJECT_ID, which is masked as a whole then, and not when the name is
# exactly service-<number> and the project starts with gcp-sa-, the domain of a Google service agent); <number>-compute@developer.gserviceaccount.com
# and <number>@cloudservices.gserviceaccount.com give the number. A name that is exactly service-<number> gives
# the number as well, besides the project. An item that is not an IP network is skipped. Nothing shorter than
# 5 characters is masked, since a short mask would hide every occurrence of itself in the logs.
#
# A variable that is set but holds no part this script knows, and a TRUSTED_PROXY_CIDRS item that is not a
# network, give one ::warning:: on stderr: the variable's NAME (for the list: how many items), never a value or
# a part of it. The exit status stays 0. stdout holds nothing but the ::add-mask:: lines, and never a value
# before it is masked.
#
# It does not source scripts/lib/common.sh: that file calls `dirname`, and the tests run this script with only
# bash on the PATH. Its output must not go through redact_stream either, which would turn a mask into ***.
# Exit: 0 done, 1 python3 failed, 2 wrong use, 127 python3 is missing (only when TRUSTED_PROXY_CIDRS is set).
set -Eeuo pipefail
trap 'echo "::error::mask-derived.sh: failed at line ${LINENO} (exit $?)" >&2' ERR

usage() { printf '%s\n' 'usage: mask-derived.sh [-h]' \
  '  prints ::add-mask:: lines for what GCP_WIF_PROVIDER, DRIFT_WIF_PROVIDER, GCP_DEPLOYER_SA, DRIFT_SA' \
  '  (with GCP_PROJECT_ID) and TRUSTED_PROXY_CIDRS derive from a secret; takes no other argument'; }
if (($# > 0)); then
  case "$1" in
    -h | --help)
      usage; exit 0
      ;;
    *)
      usage >&2; exit 2
      ;;
  esac
fi

# Prints a mask; returns 1 (and prints nothing) for a value shorter than 5 characters.
emit() {
  ((${#1} >= 5)) || return 1
  echo "::add-mask::$1"
}
unknown() { echo "::warning::mask-derived.sh: ${1} is set but holds no part this script can mask" >&2; }

for v in GCP_WIF_PROVIDER DRIFT_WIF_PROVIDER; do
  [[ -n "${!v:-}" ]] || continue
  if [[ "${!v}" =~ projects/([0-9]+)/ ]]; then
    emit "${BASH_REMATCH[1]}" || unknown "${v}"
  else
    unknown "${v}"
  fi
done
for v in GCP_DEPLOYER_SA DRIFT_SA; do
  [[ -n "${!v:-}" ]] || continue
  sa="${!v}" handled=0 agent=0
  # A name that is exactly service-<number> gives the number, and the part after the @ is masked as well.
  if [[ "${sa}" =~ (^|[^-a-z0-9._])service-([0-9]+)@ ]]; then
    agent=1
    ! emit "${BASH_REMATCH[2]}" || handled=1
  fi
  if [[ "${sa}" =~ @([a-z][-a-z0-9.:]*[a-z0-9])\.iam\.gserviceaccount\.com ]] ||
    [[ "${sa}" =~ (^|[^-a-z0-9.:])([a-z][-a-z0-9.:]*[a-z0-9])@appspot\.gserviceaccount\.com ]]; then
    project="${BASH_REMATCH[${#BASH_REMATCH[@]} - 1]}"
    if [[ "${project}" == "${GCP_PROJECT_ID:-}" ]]; then
      handled=1
    elif ((! agent)) || [[ "${project}" != gcp-sa-* ]]; then
      ! emit "${project}" || handled=1
    fi
  elif [[ "${sa}" =~ ([0-9]+)-compute@developer\.gserviceaccount\.com ]] ||
    [[ "${sa}" =~ ([0-9]+)@cloudservices\.gserviceaccount\.com ]]; then
    ! emit "${BASH_REMATCH[1]}" || handled=1
  fi
  ((handled)) || unknown "${v}"
done
if [[ -n "${TRUSTED_PROXY_CIDRS:-}" ]]; then
  command -v python3 >/dev/null || {
    echo "::error::TRUSTED_PROXY_CIDRS cannot be masked: python3 is not installed here" >&2
    exit 127
  }
  # One "=" per item, then "+" and the item to mask, or "-" for an item that gives no mask (no network, or too short).
  items="$(python3 -I -c '
import ipaddress, os, re
seen = set()
for raw in re.split(r"[,\r\n]+", os.environ["TRUSTED_PROXY_CIDRS"]):
    raw = raw.strip()
    if not raw:
        continue
    print("=")
    try:
        net = ipaddress.ip_network(raw, strict=False)
    except ValueError:
        print("-")
        continue
    if len(raw) < 5 and len(str(net)) < 5:
        print("-")
        continue
    for item in (raw, str(net)):
        if item not in seen:
            seen.add(item)
            print("+" + item)
')" || {
    echo "::error::TRUSTED_PROXY_CIDRS cannot be masked: python3 failed" >&2
    exit 1
  }
  skipped=0 count=0
  while IFS= read -r item; do
    case "${item}" in
      =) count=$((count + 1)) ;;
      +*) emit "${item:1}" || true ;;
      -) skipped=$((skipped + 1)) ;;
    esac
  done <<<"${items}"
  if ((count == 0)); then
    unknown TRUSTED_PROXY_CIDRS
  elif ((skipped > 0)); then
    echo "::warning::mask-derived.sh: TRUSTED_PROXY_CIDRS has ${skipped} item(s) that give no mask (not an IP network, or too short)" >&2
  fi
fi
