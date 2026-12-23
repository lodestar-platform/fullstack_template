#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# scan-k8s.sh — Kubernetes workload + posture scan with Kubescape.
#
# Kubescape (kubescape/kubescape) is the K8s *workload hardening* layer: it scans
# manifests and Helm charts against the NSA-CISA and MITRE ATT&CK frameworks (and
# their controls) — the posture complement to Checkov, which owns IaC *policy*
# over the templates (see wiki/supply-chain-tooling-assessment.md for the
# Checkov<->Kubescape division + the one deliberate overlap). Kubescape is a Go
# static binary, so it installs via the checksum-verifying tools-install.sh (a
# new `kubescape` case there).
#
# CI has no cluster, so this is an offline *workload* scan over the Helm charts +
# K8s manifests in the repo (`scan framework … <dir>`, path positional), NOT
# `scan cluster`.
#
# This is the SINGLE SOURCE OF TRUTH for the K8s scan: the CI `kubescape` leg of `advisory` and
# the local `devsec.sh k8s` command both call it.
#
# The verdict comes from the scan's reports, not from its exit code: Kubescape exits 0
# for a scan that found misconfigurations (they are results in its SARIF and JSON), and
# exits 1, with 0-byte report files, for an error (YAML that cannot be parsed, no
# manifest found, an unknown framework, no network and nothing cached). With a manifest it
# cannot parse beside good ones it exits 0 and scans the rest: its JSON then has a
# scanCoverage object that lists what was left out.
#   GREEN      exit 0, both reports readable, no failed control, nothing left out: exit 0
#   RED        at least one failed control in the JSON report: exit 0 (advisory)
#   INCOMPLETE exit 0, no failed control, but files or controls were left out: exit 0, an
#              empty SARIF (nothing is uploaded, open alerts stay open)
#   When something was not scanned and the SARIF has no result, nothing is uploaded and open
#   alerts stay open; with at least one result the file is uploaded, so the alerts of a file
#   that was not scanned can close.
#   ERROR      an exit code other than 0, a report that is missing, empty or not valid, or
#              exceptions that did not load (a file that is missing, not valid JSON or not a
#              list of objects, or a policyDegradation of the component "exceptions"): exit 1
#              Another policyDegradation (controlInputs, the control settings) only makes the
#              scan INCOMPLETE.
#   SKIPPED    no manifests, or Kubescape cannot be installed: exit 0
# On ERROR the merged SARIF is empty, so nothing that says "clean" is uploaded. A run that
# stops early (a die, an error trap) leaves report.json at ERROR, "the run did not finish".
# The CI job is the kubescape leg of `advisory` in .github/workflows/security.yml: an exit
# code other than 0 fails it (and the required check), the other states only warn.
#
# Usage: scan-k8s.sh [SEC_OUTPUT_DIR] [REPO_ROOT]
# -----------------------------------------------------------------------------
set -Eeuo pipefail

# ---------- Shared runtime ----------
# This script lives in infra/security/local/, so _helpers.sh is one level up.
# shellcheck source=/dev/null
source "$(dirname "$(dirname "${BASH_SOURCE[0]}")")/_helpers.sh"
: "${DRY_RUN?set by _helpers.sh}"
trap 'trap_err' ERR

# --help short-circuit (usage() is defined above).
usage() {
  cat <<'USAGE'
Usage: scan-k8s.sh [SEC_OUTPUT_DIR] [REPO_ROOT]

Kubernetes workload/posture scan (Kubescape) against NSA-CISA + MITRE frameworks.
Advisory: a misconfiguration (RED) is reported, not a hard gate (exit 0). The verdict
comes from the reports, not from Kubescape's exit code (it exits 0 for findings).
GREEN: nothing failed, nothing left out. INCOMPLETE (exit 0): no finding, but files or
controls were left out (a file Kubescape cannot parse beside good ones); nothing is uploaded.
Exit 1 with status ERROR: a Kubescape exit other than 0 (for example no manifest it can
parse), a report that is missing, empty or not valid, or exceptions that did not load.
No manifests, or no Kubescape: SKIPPED, exit 0.
A file that is not a Kubernetes manifest can be left out with a .kubescapeignore file at
the repository root (gitignore syntax; Kubescape reads it by itself).

  SEC_OUTPUT_DIR  security output dir  (default: config.yaml output.base)
  REPO_ROOT       repo root            (default: this script's ../..)
USAGE
  exit 0
}
case "${1:-}" in -h | --help) usage ;; esac

# ---------- Defaults ----------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SEC_DIR="$(dirname "${SCRIPT_DIR}")" # infra/security
# CONFIG_FILE defaults to a *relative* path in _helpers.sh; pin it to this repo's
# config.yaml absolutely so cfg() resolves from any cwd — the bats suite runs this
# script from a temp dir, where the relative default ("infra/security/config.yaml")
# would miss and the script would stop on an advisory scan. An explicit
# absolute CONFIG_FILE from the environment is still honoured.
case "${CONFIG_FILE}" in /*) ;; *) CONFIG_FILE="${SEC_DIR}/config.yaml" ;; esac
SEC_OUTPUT_DIR="${1:-${SEC_OUTPUT_DIR:-}}"
resolve_sec_output_dir # env → config → output/security
OUT_DIR="${SEC_OUTPUT_DIR%/}/k8s"
# Merged SARIF — written empty here so it exists on EVERY path, including the
# SKIPPED exits below (a skip writes no scan SARIF of its own). The scan overwrites
# it with real content when it runs, so the code scanning upload always has a file in CI.
merged_sarif="${OUT_DIR}/k8s.sarif"
report="${OUT_DIR}/report.json"
base="${OUT_DIR}/kubescape"
sarif="${base}.sarif"            # Kubescape v4 appends .sarif / .json to the --output base
KUBESCAPE_FRAMEWORKS="nsa,mitre" # NSA-CISA + MITRE ATT&CK
# ks_error_report RC REASON — report.json with the ERROR status, so a report of an earlier run is
# never taken for this one's. An empty RC is no exit code (the scan did not run).
ks_error_report() {
  jq -n --arg tool "Kubescape" --arg frameworks "${KUBESCAPE_FRAMEWORKS}" --arg rc "$1" --arg reason "$2" \
    '{tool:$tool, framework:$frameworks, status:"ERROR", reason:$reason}
     + (if $rc == "" then {} else {exit_code:($rc | tonumber)} end)' >"${report}"
}
# A dry run writes and deletes nothing. Otherwise: an empty merged SARIF, a report at ERROR and no
# raw report of an earlier run, so a run that stops before the verdict (a die, an error trap) leaves
# nothing that reads as a result. The scan and the SKIPPED exits overwrite them.
if [[ "${DRY_RUN}" != "true" ]]; then
  mkdir -p "${OUT_DIR}"
  echo '{"version":"2.1.0","runs":[]}' >"${merged_sarif}"
  rm -f "${sarif}" "${base}.json" "${OUT_DIR}/merged.tmp" "${report}.tmp" "${OUT_DIR}/jq.err"
  # printf, not jq: jq may be missing (need_cmd below says so), and the report must still be valid JSON.
  printf '{"tool":"Kubescape","framework":"%s","status":"ERROR","reason":"the run did not finish"}\n' "${KUBESCAPE_FRAMEWORKS}" >"${report}"
fi
REPO_ROOT="${2:-$(cd "${SEC_DIR}/../.." && pwd)}"
KUBESCAPE_BIN="${KUBESCAPE_BIN:-kubescape}" # overridable: the test seam
# Verbose passthrough (off by default): KUBESCAPE_VERBOSE=1 appends Kubescape's -v,
# which prints the per-resource control failures the summary otherwise hides
# ("Run with --verbose/-v to see control failures for each resource"). An array, so
# it is a separate argv word when on and nothing when off — the invocation stays
# byte-identical to a plain run unless the flag is set. Honoured in both the
# _show_run banner and the real run, so what the banner previews is what runs.
if [[ "${KUBESCAPE_VERBOSE:-0}" == "1" ]]; then ks_verbose=(-v); else ks_verbose=(); fi
# Never scan vendored third-party deps or VCS metadata: they are not the repo's
# workload and only add parse noise (e.g. frontend-nextjs/node_modules tsconfig files).
# Mirrors the node_modules/.git exclusion already used by the has_k8s detection above.
KUBESCAPE_EXCLUDE=(--exclude-path node_modules --exclude-path .git)
# ADR-0012 (wiki/adr/0012-cpu-requests-no-cpu-limits.md) sets no CPU limit by default, so the
# exceptions file disables Kubescape's CPU-limit control (C-0270) and nothing else. Overridable
# (KUBESCAPE_EXCEPTIONS=<file>, e.g. for an adopter who sets CPU limits); set but empty means none.
# An array, so the flag is separate argv words when on and nothing when off, in the banner and the run.
KUBESCAPE_EXCEPTIONS="${KUBESCAPE_EXCEPTIONS-${SCRIPT_DIR}/kubescape-exceptions.json}"
if [[ -n "${KUBESCAPE_EXCEPTIONS}" ]]; then ks_exceptions=(--exceptions "${KUBESCAPE_EXCEPTIONS}"); else ks_exceptions=(); fi
TOOLS_INSTALLER="${TOOLS_INSTALLER:-${SEC_DIR}/tools-install.sh}"
# TOOLS_DEST — where a missing tool is installed: the repo's .tools/bin by default (no
# sudo), the same directory devsec.sh uses; set TOOLS_DEST to install elsewhere.
TOOLS_DEST="${TOOLS_DEST:-$(cd "${SEC_DIR}/../.." && pwd)/.tools/bin}"
[[ "${TOOLS_DEST}" == /* ]] || TOOLS_DEST="${PWD}/${TOOLS_DEST}" # a relative PATH entry would resolve against the cwd at lookup time

lib_banner "scan-k8s" "Kubernetes workload/posture scan (Kubescape)"

need_cmd jq

# ---------- Tool: pin + verify (checksum), install if missing ---------------
# The pin is the single source of truth in config.yaml (.tools.kubescape) — the
# SAME flat key the CI job reads. Install through the repo's checksum-verifying
# installer, never curl|bash. Absent tool → install; present tool (e.g. the CI job
# pre-installed it) → used as-is.
ks_version="$(cfg '.tools.kubescape')"
[[ -n "${ks_version}" ]] || die "no pinned Kubescape version (add .tools.kubescape to ${CONFIG_FILE##*/})"
if ! command -v "${KUBESCAPE_BIN}" >/dev/null 2>&1; then
  # Install is best-effort, never a gate: a laptop where TOOLS_DEST is not writable, or
  # a CI image that did not pre-seed the tool, must not hard-die an advisory scan. Catch
  # the failure so it cannot trip the ERR trap; the presence check below then degrades to
  # an honest SKIPPED verdict instead of a false clean or a crash.
  #
  # tools-install.sh fetches the release with `curl` (frozen: it is a standalone `run
  # curl`, so a missing curl fires the ERR trap's "ERROR @" even though we catch the
  # outer failure — a false hard-die). So only attempt the install when a fetch tool is
  # present; with none, skip the attempt and let the presence check degrade to SKIPPED.
  if command -v curl >/dev/null 2>&1; then
    warn "kubescape missing — installing ${ks_version} via tools-install.sh"
    run bash "${TOOLS_INSTALLER}" kubescape "${ks_version}" "${TOOLS_DEST}" ||
      warn "kubescape install failed — the scan degrades to SKIPPED if the tool is still absent"
    # Put the install dir on PATH (if absent) so the presence check below finds the tool.
    [[ ":${PATH}:" == *":${TOOLS_DEST}:"* ]] || PATH="${TOOLS_DEST}:${PATH}"
  else
    warn "kubescape missing — cannot install ${ks_version} (no curl to fetch the release) — the scan degrades to SKIPPED"
  fi
fi
# A real run must have the tool now. If it is still absent, degrade to SKIPPED (advisory:
# never gate, never falsely report clean) rather than dying at need_cmd.
if [[ "${DRY_RUN}" != "true" ]] && ! command -v "${KUBESCAPE_BIN}" >/dev/null 2>&1; then
  _skipped_scan "${OUT_DIR}" "Kubescape" "kubescape ${ks_version} unavailable (not present and install failed)"
  exit 0
fi

# ---------- Enumerate inputs (K8s / Helm present?) ---------------------------
# Kubescape is a K8s/Helm scanner; a repo with no manifests has nothing for it to
# read. Detect that up front (cheap: a find + a grep) and degrade to an honest
# SKIPPED — the *current* template state — rather than running an empty scan or
# falsely reporting GREEN. Excludes node_modules + .git.
has_k8s=0
# Each test reads a captured value, never a pipe: a reader that stops early could kill a still-
# writing find with SIGPIPE under pipefail. The first find stops at its first hit (-print -quit);
# the fallback greps the files in batches (-exec ... {} +) and its whole output is captured.
if [[ -n "$(find "${REPO_ROOT}" -type f \( -name 'Chart.yaml' -o -name 'kustomization.yaml' -o -name 'kustomization.yml' \) \
  -not -path '*/node_modules/*' -not -path '*/.git/*' -print -quit 2>/dev/null)" ]]; then
  has_k8s=1
elif [[ -n "$(find "${REPO_ROOT}" -type f -not -path '*/node_modules/*' -not -path '*/.git/*' \
  -exec grep -lE '^kind:' {} + 2>/dev/null)" ]]; then
  has_k8s=1
fi
if [[ "${has_k8s}" -eq 0 ]]; then
  [[ "${DRY_RUN}" != "true" ]] || {
    warn "dry run: no manifests under ${REPO_ROOT}, nothing scanned"; exit 0
  }
  _skipped_scan "${OUT_DIR}" "Kubescape" "no K8s/Helm manifests found under ${REPO_ROOT}"
  exit 0
fi

# ---------- Scan (offline workload scan, NSA + MITRE frameworks) -------------
# One invocation writes both the SARIF and the JSON. Kubescape exits 0 whether or not it
# found anything; the exit code is captured (an `if`, so `set -e`/ERR does not abort first)
# and only a code other than 0 is an error.
# ks_error RC MESSAGE — the ERROR verdict: an empty merged SARIF (nothing that says "clean" is
# uploaded), a report that carries the status and the exit code (an earlier report is never
# taken for this run's), one line saying what to do, exit 1. _helpers.sh's die exits 2: not used.
ks_error() {
  rm -f "${OUT_DIR}/merged.tmp" "${OUT_DIR}/jq.err" "${report}.tmp"
  echo '{"version":"2.1.0","runs":[]}' >"${merged_sarif}"
  ks_error_report "$1" "$2"
  error "❌ k8s-scan ERROR: $2"
  exit 1
}
# The exceptions file is checked before the scan: a named file that is missing, not valid JSON or
# not a list is a tool error, never a scan without the exceptions (Kubescape would only warn).
if [[ "${DRY_RUN}" != "true" && -n "${KUBESCAPE_EXCEPTIONS}" ]]; then
  if [[ ! -f "${KUBESCAPE_EXCEPTIONS}" ]]; then
    ks_error 0 "kubescape exceptions file not found: ${KUBESCAPE_EXCEPTIONS} (fix KUBESCAPE_EXCEPTIONS, or set it empty for none)"
  elif ! jq -e 'type == "array" and all(.[]; type == "object")' "${KUBESCAPE_EXCEPTIONS}" >/dev/null 2>&1; then
    ks_error 0 "kubescape exceptions file is not a JSON list of objects: ${KUBESCAPE_EXCEPTIONS} (fix the file, or set KUBESCAPE_EXCEPTIONS empty for none)"
  fi
fi
# Kubescape v4 writes one file per --format, appending the extension to the single
# --output base (e.g. `--format sarif,json --output base` -> base.sarif + base.json),
# and takes the scan path positionally — it dropped the `--input <dir>` flag the old
# invocation used. So `k8s.sarif.json`/`kubescape.json` become `kubescape.sarif`/
# `kubescape.json`; the merged k8s.sarif and report.json are unchanged, so
# CI's SARIF upload path is unaffected.
# A .kubescapeignore at the scanned root hides files from the scan: say how many patterns it has,
# before the scan, so a pattern that breaks the scan (a `*`) is seen with its error.
ignore_patterns=null
if [ -f "${REPO_ROOT%/}/.kubescapeignore" ]; then
  ignore_patterns="$(grep -cvE '^[[:space:]]*(#|$)' "${REPO_ROOT%/}/.kubescapeignore" || true)"
  warn "kubescape: .kubescapeignore at the repository root, ${ignore_patterns} pattern(s): the files they name are not scanned"
fi
_show_run "${KUBESCAPE_BIN}" scan framework "${KUBESCAPE_FRAMEWORKS}" "${REPO_ROOT}" \
  "${ks_verbose[@]}" "${KUBESCAPE_EXCLUDE[@]}" "${ks_exceptions[@]}" --format sarif,json --output "${base}"
if [[ "${DRY_RUN}" == "true" ]]; then
  run "${KUBESCAPE_BIN}" scan framework "${KUBESCAPE_FRAMEWORKS}" "${REPO_ROOT}" \
    "${ks_verbose[@]}" "${KUBESCAPE_EXCLUDE[@]}" "${ks_exceptions[@]}" --format sarif,json --output "${base}"
  warn "dry run: nothing scanned"
  exit 0
fi
if run "${KUBESCAPE_BIN}" scan framework "${KUBESCAPE_FRAMEWORKS}" "${REPO_ROOT}" \
  "${ks_verbose[@]}" "${KUBESCAPE_EXCLUDE[@]}" "${ks_exceptions[@]}" --format sarif,json --output "${base}"; then
  ks_rc=0
else
  ks_rc=$?
fi

# ---------- Errors: a tool error is never a verdict ---------------------------
[ "${ks_rc}" -eq 0 ] || ks_error "${ks_rc}" "kubescape exited ${ks_rc}: its own error is above. Fix what it names. A file that is not a Kubernetes manifest can be left out with a .kubescapeignore file at the repository root (gitignore syntax; Kubescape reads it by itself)."
# The SARIF needs a run and every run a results list; the JSON a results list, and a scanCoverage
# that is an object when it is there.
if ! { [ -s "${sarif}" ] && jq -e '.runs | type == "array" and length > 0 and all(.[]; type == "object" and (.results | type) == "array")' "${sarif}" >/dev/null 2>&1; }; then
  ks_error "${ks_rc}" "kubescape exited 0 but its SARIF report is missing, empty or not valid (it needs a run with a results list): ${sarif}. Run it again, with KUBESCAPE_VERBOSE=1 for more."
fi
if ! { [ -s "${base}.json" ] && jq -e 'type == "object" and (.results | type) == "array" and ((has("scanCoverage") | not) or (.scanCoverage | type) == "object")' "${base}.json" >/dev/null 2>&1; }; then
  ks_error "${ks_rc}" "kubescape exited 0 but its JSON report is missing, empty or not valid (it needs a results list, and a scanCoverage that is an object): ${base}.json. Run it again, with KUBESCAPE_VERBOSE=1 for more."
fi

# ---------- Read the reports ---------------------------------------------------
# Text that comes from scanned files (paths, reasons) is cleaned before it reaches the log or the
# report: control characters are removed, and the sequences GitHub Actions reads as a command are
# replaced by a space (removing one could join its neighbours into a new one). A path
# is shown relative to the scanned root, a reason cut to 120 characters.
jq_clean='def clean: tostring | gsub("[\u0000-\u001f\u007f-\u009f]"; "") | gsub("::"; " ") | gsub("##\\["; " ");'
# What the JSON report says: failed controls, excepted ones, and what the scan left out.
if ! facts="$(jq -c --arg root "${REPO_ROOT%/}/" "${jq_clean}"'
  def ctl: .results[]?.controls[]?;
  (.scanCoverage // {}) as $c
  | ($c.skippedManifests // []) as $sk
  | ($c.policyDegradations // []) as $pd
  | (if ($pd | type) == "array" then $pd else ["policyDegradations is not a list"] end) as $pdl
  | {
      failed: [ctl | select(.status.status == "failed") | (.controlID // "unknown" | clean)],
      excepted: ([ctl | select(.status.subStatus == "w/exceptions")] | length),
      bad: [$pdl[] | select((type != "object") or ((.component | type) != "string") or .component == "exceptions")
            | (if type == "string" then . elif type == "object" and (.reason | type) == "string" then .reason else tojson end) | clean[0:120]],
      exceptions_bad: ([$pdl[] | select(type == "object" and .component == "exceptions")] | length > 0),
      degradations: [$pdl[] | select(type == "object" and (.component | type) == "string" and .component != "exceptions")
                     | {component: (.component | clean[0:60]), reason: ((.reason // "") | clean[0:120])}],
      skipped: (if ($sk | type) == "array"
                then [$sk[] | {path: ((.path // "?") | tostring | ltrimstr($root) | clean), reason: ((.reason // "") | clean[0:120])}]
                else error("skippedManifests is not a list") end),
      short: (($c.evaluatedControls // 0) < ($c.totalControls // 0)),
      evaluated: $c.evaluatedControls, total: $c.totalControls,
      degraded: ($c.degraded == true)
    }' "${base}.json" 2>"${OUT_DIR}/jq.err")"; then
  ks_error "${ks_rc}" "kubescape's JSON report cannot be read ($(tr -d '[:cntrl:]' <"${OUT_DIR}/jq.err" | sed 's/::/ /g; s/##\[/ /g' | cut -c1-120)): ${base}.json."
fi
rm -f "${OUT_DIR}/jq.err"
# Only the exceptions (or an entry of a kind not known here) make the run an error: Kubescape then
# scanned without them. Other components (the control settings) only make the scan incomplete.
if [ "$(jq '.exceptions_bad' <<<"${facts}")" = "true" ]; then
  ks_error "${ks_rc}" "kubescape did not load the exceptions ($(jq -r '.bad[0]' <<<"${facts}")): it scanned without them. Fix the exceptions file (${KUBESCAPE_EXCEPTIONS:-none set})."
elif [ "$(jq '.bad | length' <<<"${facts}")" -gt 0 ]; then
  ks_error "${ks_rc}" "kubescape reported a policy degradation of a kind this script does not know ($(jq -r '.bad[0]' <<<"${facts}")). Look at scanCoverage in ${base}.json."
fi
results="$(jq '.failed | length' <<<"${facts}")"
excepted="$(jq '.excepted' <<<"${facts}")"
unscanned_count="$(jq '.skipped | length' <<<"${facts}")"
incomplete=0
if [ "${unscanned_count}" -gt 0 ] || [ "$(jq '.short or .degraded or (.degradations | length > 0)' <<<"${facts}")" = "true" ]; then incomplete=1; fi

# ---------- Merge SARIF into one SARIF report (grype/osv pattern) --------
# Overwrite the empty Merged SARIF (written up-front, so it also exists on the
# SKIPPED paths) with the scan's SARIF.
# A result an exception disabled stays in Kubescape's own SARIF and JSON, marked with an accepted
# suppression. Code scanning is not documented to honour result suppressions, so the merged SARIF
# drops those results (the JSON report keeps them, the audit trail).
accepted='any(.suppressions[]?; .status == "accepted")'
if ! jq -s "{version:\"2.1.0\", runs: (map(.runs[]) | map(.results |= map(select((${accepted}) | not))))}" \
  "${sarif}" >"${OUT_DIR}/merged.tmp" 2>/dev/null; then
  rm -f "${OUT_DIR}/merged.tmp"
  ks_error "${ks_rc}" "kubescape's SARIF report cannot be merged: ${sarif}."
fi
merged_tmp="${OUT_DIR}/merged.tmp" # moved into place as the very last step
sarif_results="$(jq '[.runs[].results[]?] | length' "${merged_tmp}")"
if [ "${excepted}" -gt 0 ]; then
  warn "kubescape: ${excepted} result(s) excepted by $(basename "${KUBESCAPE_EXCEPTIONS}") (kept in the JSON report, not in the SARIF)"
fi
# Kubescape leaves a finding out of its SARIF when it has no file path, without a word: the JSON
# counts them. A SARIF with more results than the JSON has findings means the two do not belong together.
not_in_sarif=$((results - sarif_results))
not_in_sarif_controls='[]'
if [ "${not_in_sarif}" -lt 0 ]; then
  ks_error "${ks_rc}" "the SARIF has ${sarif_results} result(s), the JSON report ${results} failed control(s): the two reports do not belong together."
elif [ "${not_in_sarif}" -gt 0 ]; then
  not_in_sarif_controls="$(jq -n -c --slurpfile f <(printf '%s' "${facts}") --slurpfile s "${merged_tmp}" \
    "${jq_clean}"'($f[0].failed | group_by(.) | map({key: .[0], value: length})) as $jc
     | ([$s[0].runs[].results[]? | (.ruleId // "unknown" | clean)] | group_by(.) | map({key: .[0], value: length}) | from_entries) as $sc
     | [$jc[] | select(.value > ($sc[.key] // 0)) | .key] | sort')"
  warn "kubescape: ${not_in_sarif} finding(s) are in the JSON report and not in the SARIF (no file path): $(jq -r 'join(", ")' <<<"${not_in_sarif_controls}")"
fi

# What the scan left out: a warning with the number and the first three, and the way out.
if [ "${incomplete}" -eq 1 ]; then
  warn "⚠ $(jq -r '"kubescape did not scan everything as asked"
    + (if (.skipped | length) > 0 then ": \(.skipped | length) file(s) not scanned (first three: " + ([.skipped[:3][] | "\(.path) (\(.reason))"] | join("; ")) + "). Repair the file, or leave it out with a .kubescapeignore file at the repository root (gitignore syntax; Kubescape reads it by itself)" else "" end)
    + (if .short then "; \(.evaluated) of \(.total) controls evaluated" else "" end)
    + (if (.degradations | length) > 0 then "; not loaded: " + ([.degradations[] | "\(.component) (\(.reason))"] | join("; ")) + ". Fix that input (for controlInputs, the control settings file), or run it again if the download failed" else "" end)
    + "."' <<<"${facts}")"
fi

# ---------- Verdict (advisory) -----------------------------------------------
# The failed controls in the JSON report decide, then what the scan left out; the exit code is 0 here.
if [ "${results}" -gt 0 ]; then
  status="RED"
  warn "⚠ kubescape reported ${results} result(s) — advisory, not blocking"
elif [ "${incomplete}" -eq 1 ]; then
  status="INCOMPLETE"
else
  status="GREEN"
  success "k8s-scan clean (exit 0)"
fi
# Something not scanned and no result in the SARIF: write it without runs, so nothing is uploaded and
# open alerts stay open (an upload with an empty run would close them all).
if [ "${incomplete}" -eq 1 ] && [ "${sarif_results}" -eq 0 ]; then
  echo '{"version":"2.1.0","runs":[]}' >"${merged_tmp}"
fi
jq -n --arg tool "Kubescape" --arg frameworks "${KUBESCAPE_FRAMEWORKS}" \
  --arg status "${status}" --argjson rc "${ks_rc}" --argjson results "${results}" --argjson excepted "${excepted}" \
  --argjson not_in_sarif "${not_in_sarif}" --argjson controls "${not_in_sarif_controls}" \
  --argjson unscanned "$(jq -c '.skipped[:50]' <<<"${facts}")" --argjson unscanned_count "${unscanned_count}" \
  --argjson evaluated "$(jq -c '.evaluated' <<<"${facts}")" --argjson total "$(jq -c '.total' <<<"${facts}")" \
  --argjson ignore "${ignore_patterns}" --argjson degradations "$(jq -c '.degradations' <<<"${facts}")" \
  '{tool:$tool, framework:$frameworks, exit_code:$rc, status:$status, results:$results,
    unscanned:$unscanned, unscanned_count:$unscanned_count, degradations:$degradations}
   + (if $excepted > 0 then {excepted_results:$excepted} else {} end)
   + (if $not_in_sarif > 0 then {not_in_sarif:$not_in_sarif, not_in_sarif_controls:$controls} else {} end)
   + (if $evaluated != null and $total != null then {evaluated_controls:$evaluated, total_controls:$total} else {} end)
   + (if $ignore != null then {ignore_patterns:$ignore} else {} end)' >"${report}.tmp"
mv "${report}.tmp" "${report}"
mv "${merged_tmp}" "${merged_sarif}"
success "k8s reports written: ${report}, ${merged_sarif}"

# Advisory: a misconfiguration is a red, never a gate. Only an ERROR (above) exits 1.
exit 0
