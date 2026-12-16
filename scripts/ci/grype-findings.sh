#!/usr/bin/env bash
# grype-findings.sh — print a Grype report as Markdown: the severity counts and the table of the findings
# the gate blocks on. The "Findings summary" step of reusable-build.yml prints it to the job log and appends
# it to the run's Summary page, so a failed gate names its advisories without downloading the artifact.
#
# Usage: grype-findings.sh REPORT CONFIG TITLE
#   REPORT  a Grype JSON report (<id>.image.vuln.grype.json); a missing file prints "no report produced"
#   CONFIG  the Grype config (infra/security/grype.yaml): fail-on and only-fixed are read from it
#   TITLE   the heading text, e.g. "backend (linux-amd64)"
# Exit: 0 on success or a missing report; non-zero (message on stderr) for a report that is not JSON or a
# config that cannot be read. Needs jq and yq.
set -euo pipefail

if (( $# != 3 )); then
  echo "usage: grype-findings.sh REPORT CONFIG TITLE" >&2
  exit 2
fi
report="$1" config="$2" title="$3"

title="$(printf '%s' "${title}" | tr '[:cntrl:]' ' ')"  # the job log reads a line starting with :: as a command
echo "### Grype: ${title}"
if [[ ! -f "${report}" ]]; then
  echo "- no report produced"
  exit 0
fi
if ! jq -e 'type == "object"' "${report}" >/dev/null 2>&1; then
  echo "grype-findings: ${report} is not a JSON Grype report" >&2
  exit 1
fi

fail_on="$(yq -r '.["fail-on"]' "${config}")" || { echo "grype-findings: cannot read ${config}" >&2; exit 1; }
only_fixed="$(yq -r '.["only-fixed"] // false' "${config}")"
case "${fail_on,,}" in
  negligible | low | medium | high | critical) ;;
  *) echo "grype-findings: no valid fail-on in ${config}: '${fail_on}'" >&2; exit 1 ;;
esac

jq -r --arg failon "${fail_on}" --arg onlyfixed "${only_fixed}" '
  def rank: {negligible: 0, low: 1, medium: 2, high: 3, critical: 4}[ascii_downcase] // -1;
  def esc: gsub("[\u0000-\u001f\u007f]"; " ") | gsub("\\|"; "\\|");
  (.matches // []) as $m
  | ($m | map(.vulnerability.severity) | group_by(.) | map({s: .[0], n: length})
      | sort_by(-(.s | rank), .s)) as $counts
  | ($m | map(select((.vulnerability.severity | rank) >= ($failon | rank)
        and ($onlyfixed != "true" or .vulnerability.fix.state == "fixed")))
      | map({r: (.vulnerability.severity | rank), s: .vulnerability.severity, id: .vulnerability.id,
             p: .artifact.name, v: .artifact.version, f: ((.vulnerability.fix.versions // []) | join(", "))})
      | unique | sort_by(-.r, .id, .p)) as $rows
  | ($counts[] | "- \(.s | esc): \(.n)"),
    "- total: \($m | length)",
    "",
    "**Blocking findings** (fail-on: \($failon), only-fixed: \($onlyfixed)): \(if ($rows | length) == 0 then "none" else ($rows | length) end)",
    (if ($rows | length) == 0 then empty else
      "",
      "| Advisory | Severity | Package | Installed | Fixed in |",
      "|---|---|---|---|---|",
      ($rows[] | "| \(.id | esc) | \(.s | esc) | \(.p | esc) | \(.v | esc) | \(.f | esc) |")
    end)
' "${report}"
