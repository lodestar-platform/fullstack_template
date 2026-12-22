#!/usr/bin/env bash
# rescan-scan.sh — the weekly re-scan of one image digest, on every platform of its index.
# Lists the platforms of ${IMAGE_REPOSITORY}@${IMAGE_DIGEST} (an index; a single manifest is scanned as is),
# runs grype per platform and merges the matches into findings/${IMAGE_SHORT}.json, the file
# scripts/rescan_report.py reads. grype exits 2 when it finds something at the config's fail-on severity:
# a finding, not an error. Registry auth comes from the GRYPE_REGISTRY_AUTH_* and docker login of the caller.
#
# Usage: rescan-scan.sh [-h|--help]   (any other argument is wrong use)
# Env: IMAGE_REPOSITORY, IMAGE_DIGEST and IMAGE_SHORT (required); GRYPE_CONFIG (default
#      infra/security/grype.yaml). Needs docker, grype and jq; writes parts/ and findings/ in the current folder.
# Exit codes: 0 scanned (a grype finding, exit 2, is not an error); 1 a variable is unset, the platforms cannot be
# read or listed, or grype or jq failed; 2 an argument other than -h or --help; 127 a tool is missing.
set -Eeuo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=scripts/lib/common.sh
source "${REPO_ROOT}/scripts/lib/common.sh"
trap 'lib_err_trap "rescan-scan" "${LINENO}" "${BASH_COMMAND}" "$?"' ERR

case "${1:-}" in
  "") ;;
  -h | --help)
    sed -n '2,/^set -/p' "${BASH_SOURCE[0]}" | sed -e '/^set -/d' -e 's/^# \{0,1\}//'; exit 0
    ;;
  *)
    echo "rescan-scan: unknown argument: $1; run scripts/ci/rescan-scan.sh --help" >&2; exit 2
    ;;
esac

: "${IMAGE_REPOSITORY:?}" "${IMAGE_DIGEST:?}" "${IMAGE_SHORT:?}"
mkdir -p findings
rm -f "findings/${IMAGE_SHORT}.json" # a failed run must leave no result of an earlier one
need_tool docker grype jq
ref="${IMAGE_REPOSITORY}@${IMAGE_DIGEST}"
config="${GRYPE_CONFIG:-infra/security/grype.yaml}"
mkdir -p findings parts

# The platform list must be readable: a failure here must never fall back to scanning one platform.
if ! raw="$(docker buildx imagetools inspect --raw "${ref}")"; then
  echo "::error::cannot read the platforms of ${ref} (docker buildx imagetools inspect failed); not scanning one platform only" >&2
  exit 1
fi
# One jq call decides: index or single manifest. Its failure (also a body that is no JSON) stops the script.
if ! kind="$(jq -r 'if type != "object" then "invalid" elif has("manifests") then "index" else "manifest" end' <<<"${raw}")"; then
  echo "::error::cannot parse the manifest of ${ref} to list its platforms" >&2
  exit 1
fi
if [[ "${kind}" == index ]]; then
  # os/arch[/variant] of every real manifest; attestation manifests carry the platform unknown/unknown.
  if ! list="$(jq -r '.manifests[]?.platform | select(. != null and .os != "unknown")
    | "\(.os)/\(.architecture)" + (if .variant then "/\(.variant)" else "" end)' <<<"${raw}")"; then
    echo "::error::cannot read the platforms of ${ref} (jq failed)" >&2
    exit 1
  fi
  if [[ -z "${list}" ]]; then
    echo "::error::the index ${ref} lists no platform to scan" >&2
    exit 1
  fi
  mapfile -t platforms <<<"${list}"
elif [[ "${kind}" == manifest ]]; then
  platforms=("") # a plain single-platform manifest
else
  echo "::error::cannot parse the manifest of ${ref} to list its platforms" >&2
  exit 1
fi

reports=()
for platform in "${platforms[@]}"; do
  out="parts/${IMAGE_SHORT}.${platform//\//_}.json"
  args=()
  if [[ -n "${platform}" ]]; then args=(--platform "${platform}"); fi
  rm -f "${out}" # a report of an earlier run must not stand for this one
  rc=0
  grype "registry:${ref}" "${args[@]}" -c "${config}" -o json --file "${out}" || rc=$?
  if ((rc != 0 && rc != 2)) || ! jq -e '.matches | type == "array"' "${out}" >/dev/null 2>&1; then
    echo "::error::grype failed on ${ref} ${platform} (exit ${rc})" >&2
    exit 1
  fi
  reports+=("${out}")
done

key='[.vulnerability.id, .artifact.name, .artifact.version, .artifact.type]'
# The findings file gets its name only when it is complete.
partial="findings/${IMAGE_SHORT}.json.partial"
exit_hook_add rm -f "${partial}"
jq -s ".[0] + {
    matches: (map(.matches) | add | unique_by(${key})),
    ignoredMatches: (map(.ignoredMatches // []) | add | unique_by(${key}))
  }" "${reports[@]}" >"${partial}"
mv "${partial}" "findings/${IMAGE_SHORT}.json"

echo "- \`${ref}\`: $(jq '.matches | length' "findings/${IMAGE_SHORT}.json") finding(s) over ${#reports[@]} platform(s)" >>"${GITHUB_STEP_SUMMARY:-/dev/null}"
