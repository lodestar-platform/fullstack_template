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
# new `kubescape` case there — the one sanctioned edit to a frozen script).
#
# CI has no cluster, so this is an offline *workload* scan over the Helm charts +
# K8s manifests in the repo (`scan framework … <dir>`, path positional), NOT
# `scan cluster`.
#
# This is the SINGLE SOURCE OF TRUTH for the K8s scan: the CI `kubescape` leg of `advisory` and
# the local `devsec.sh k8s` command both call it.
#
# The verdict comes from the scan's results, not from its exit code: Kubescape exits 0
# for a scan that found misconfigurations (they are results in its SARIF and JSON), and
# exits 1, with 0-byte report files, for an error (YAML that cannot be parsed, no
# manifest found, an unknown framework, no network and nothing cached).
#   GREEN   exit 0, both reports readable, no result left after the accepted exceptions: exit 0
#   RED     exit 0, both reports readable, at least one result left: exit 0 (advisory)
#   ERROR   any other exit code, a report that is missing, empty or not valid, or an
#           exceptions file that is missing, not valid JSON or not a list: exit 1
#   SKIPPED no manifests, or Kubescape cannot be installed: exit 0
# On ERROR the merged SARIF is empty, so nothing that says "clean" is uploaded. The CI
# job is the kubescape leg of `advisory` in .github/workflows/security.yml: an exit code
# other than 0 fails it (and the required check), RED and SKIPPED only warn.
#
# Usage: scan-k8s.sh [SEC_OUTPUT_DIR] [REPO_ROOT]
# -----------------------------------------------------------------------------
set -Eeuo pipefail

# ---------- Shared runtime ----------
# This script lives in infra/security/local/, so _helpers.sh is one level up.
# shellcheck source=/dev/null
source "$(dirname "$(dirname "${BASH_SOURCE[0]}")")/_helpers.sh"
trap 'trap_err' ERR

# --help short-circuit (usage() is defined above).
usage() {
  cat <<'USAGE'
Usage: scan-k8s.sh [SEC_OUTPUT_DIR] [REPO_ROOT]

Kubernetes workload/posture scan (Kubescape) against NSA-CISA + MITRE frameworks.
Advisory: a misconfiguration (RED) is reported, not a hard gate (exit 0). The verdict
comes from the scan's results, not from Kubescape's exit code (it exits 0 for findings).
Exit 1 with status ERROR: a Kubescape exit other than 0 (for example a YAML file it cannot
parse), a report that is missing, empty or not valid, or an exceptions file that is
missing, not valid JSON or not a list. No manifests, or no Kubescape: SKIPPED, exit 0.
A file that is not a Kubernetes manifest can be left out with a .kubescapeignore file at
the repository root (gitignore syntax; Kubescape reads it by itself).

  SEC_OUTPUT_DIR  security output dir  (default: config.yaml output.base)
  REPO_ROOT       repo root            (default: this script's ../..)
USAGE
  exit 0
}
case "${1:-}" in -h|--help) usage ;; esac

# ---------- Defaults ----------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SEC_DIR="$(dirname "$SCRIPT_DIR")"                       # infra/security
# CONFIG_FILE defaults to a *relative* path in _helpers.sh; pin it to this repo's
# config.yaml absolutely so cfg() resolves from any cwd — the bats suite runs this
# script from a temp dir, where the relative default ("infra/security/config.yaml")
# would miss and the script would stop on an advisory scan. An explicit
# absolute CONFIG_FILE from the environment is still honoured.
case "$CONFIG_FILE" in /*) ;; *) CONFIG_FILE="$SEC_DIR/config.yaml" ;; esac
SEC_OUTPUT_DIR="${1:-${SEC_OUTPUT_DIR:-}}"
resolve_sec_output_dir                                   # env → config → output/security
OUT_DIR="${SEC_OUTPUT_DIR%/}/k8s"
# Merged SARIF — written empty here so it exists on EVERY path, including the
# SKIPPED exits below (a skip writes no scan SARIF of its own). The scan overwrites
# it with real content when it runs, so the code scanning upload always has a file in CI.
mkdir -p "$OUT_DIR"
merged_sarif="${OUT_DIR}/k8s.sarif"
echo '{"version":"2.1.0","runs":[]}' > "$merged_sarif"
REPO_ROOT="${2:-$(cd "${SEC_DIR}/../.." && pwd)}"
KUBESCAPE_BIN="${KUBESCAPE_BIN:-kubescape}"              # overridable: the test seam
KUBESCAPE_FRAMEWORKS="nsa,mitre"                         # NSA-CISA + MITRE ATT&CK
# Verbose passthrough (off by default): KUBESCAPE_VERBOSE=1 appends Kubescape's -v,
# which prints the per-resource control failures the summary otherwise hides
# ("Run with --verbose/-v to see control failures for each resource"). An array, so
# it is a separate argv word when on and nothing when off — the invocation stays
# byte-identical to a plain run unless the flag is set. Honoured in both the
# _show_run banner and the real run, so what the banner previews is what runs.
if [[ "${KUBESCAPE_VERBOSE:-0}" == "1" ]]; then ks_verbose=(-v); else ks_verbose=(); fi
# Never scan vendored third-party deps or VCS metadata: they are not the repo's
# workload and only add parse noise (e.g. frontend/node_modules tsconfig files).
# Mirrors the node_modules/.git exclusion already used by the has_k8s detection above.
KUBESCAPE_EXCLUDE=(--exclude-path node_modules --exclude-path .git)
# ADR-0012 (wiki/adr/0012-cpu-requests-no-cpu-limits.md) sets no CPU limit by default, so the
# exceptions file disables Kubescape's CPU-limit control (C-0270) and nothing else. Overridable
# (KUBESCAPE_EXCEPTIONS=<file>, e.g. for an adopter who sets CPU limits); set but empty means none.
# An array, so the flag is separate argv words when on and nothing when off, in the banner and the run.
KUBESCAPE_EXCEPTIONS="${KUBESCAPE_EXCEPTIONS-${SCRIPT_DIR}/kubescape-exceptions.json}"
if [[ -n "$KUBESCAPE_EXCEPTIONS" ]]; then ks_exceptions=(--exceptions "$KUBESCAPE_EXCEPTIONS"); else ks_exceptions=(); fi
TOOLS_INSTALLER="${TOOLS_INSTALLER:-${SEC_DIR}/tools-install.sh}"
# TOOLS_DEST — where a missing tool is installed: the repo's .tools/bin by default (no
# sudo), the same directory devsec.sh uses; set TOOLS_DEST to install elsewhere.
TOOLS_DEST="${TOOLS_DEST:-$(cd "${SEC_DIR}/../.." && pwd)/.tools/bin}"
[[ "$TOOLS_DEST" == /* ]] || TOOLS_DEST="$PWD/$TOOLS_DEST"   # a relative PATH entry would resolve against the cwd at lookup time

lib_banner "scan-k8s" "Kubernetes workload/posture scan (Kubescape)"

need_cmd jq

# ---------- Tool: pin + verify (checksum), install if missing ---------------
# The pin is the single source of truth in config.yaml (.tools.kubescape) — the
# SAME flat key the CI job reads. Install through the repo's checksum-verifying
# installer, never curl|bash. Absent tool → install; present tool (e.g. the CI job
# pre-installed it) → used as-is.
ks_version="$(cfg '.tools.kubescape')"
[[ -n "$ks_version" ]] || die "no pinned Kubescape version (add .tools.kubescape to ${CONFIG_FILE##*/})"
if ! command -v "$KUBESCAPE_BIN" >/dev/null 2>&1; then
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
    run bash "$TOOLS_INSTALLER" kubescape "$ks_version" "$TOOLS_DEST" \
      || warn "kubescape install failed — the scan degrades to SKIPPED if the tool is still absent"
    # Put the install dir on PATH (if absent) so the presence check below finds the tool.
    [[ ":$PATH:" == *":$TOOLS_DEST:"* ]] || PATH="$TOOLS_DEST:$PATH"
  else
    warn "kubescape missing — cannot install ${ks_version} (no curl to fetch the release) — the scan degrades to SKIPPED"
  fi
fi
# A real run must have the tool now. If it is still absent, degrade to SKIPPED (advisory:
# never gate, never falsely report clean) rather than dying at need_cmd.
if [[ "$DRY_RUN" != "true" ]] && ! command -v "$KUBESCAPE_BIN" >/dev/null 2>&1; then
  _skipped_scan "$OUT_DIR" "Kubescape" "kubescape ${ks_version} unavailable (not present and install failed)"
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
if [[ -n "$(find "$REPO_ROOT" -type f \( -name 'Chart.yaml' -o -name 'kustomization.yaml' -o -name 'kustomization.yml' \) \
       -not -path '*/node_modules/*' -not -path '*/.git/*' -print -quit 2>/dev/null)" ]]; then
  has_k8s=1
elif [[ -n "$(find "$REPO_ROOT" -type f -not -path '*/node_modules/*' -not -path '*/.git/*' \
       -exec grep -lE '^kind:' {} + 2>/dev/null)" ]]; then
  has_k8s=1
fi
if [[ "$has_k8s" -eq 0 ]]; then
  _skipped_scan "$OUT_DIR" "Kubescape" "no K8s/Helm manifests found under ${REPO_ROOT}"
  exit 0
fi

# ---------- Scan (offline workload scan, NSA + MITRE frameworks) -------------
# One invocation writes both the SARIF and the JSON. Kubescape exits 0 whether or not it
# found anything; the exit code is captured (an `if`, so `set -e`/ERR does not abort first)
# and only a code other than 0 is an error.
mkdir -p "$OUT_DIR"
report="${OUT_DIR}/report.json"
# ks_error RC MESSAGE — the ERROR verdict: an empty merged SARIF (nothing that says "clean" is
# uploaded), a report that carries the status and the exit code (an earlier report is never
# taken for this run's), one line saying what to do, exit 1. _helpers.sh's die exits 2: not used.
ks_error() {
  echo '{"version":"2.1.0","runs":[]}' > "$merged_sarif"
  jq -n --arg tool "Kubescape" --arg frameworks "$KUBESCAPE_FRAMEWORKS" --argjson rc "$1" \
    '{tool:$tool, framework:$frameworks, exit_code:$rc, status:"ERROR"}' > "$report"
  error "❌ k8s-scan ERROR: $2"
  exit 1
}
# The exceptions file is checked before the scan: a named file that is missing, not valid JSON or
# not a list is a tool error, never a scan without the exceptions (Kubescape would only warn).
if [[ "$DRY_RUN" != "true" && -n "$KUBESCAPE_EXCEPTIONS" ]]; then
  if [[ ! -f "$KUBESCAPE_EXCEPTIONS" ]]; then
    ks_error 0 "kubescape exceptions file not found: ${KUBESCAPE_EXCEPTIONS} (fix KUBESCAPE_EXCEPTIONS, or set it empty for none)"
  elif ! jq -e 'type == "array"' "$KUBESCAPE_EXCEPTIONS" >/dev/null 2>&1; then
    ks_error 0 "kubescape exceptions file is not a JSON list: ${KUBESCAPE_EXCEPTIONS} (fix the file, or set KUBESCAPE_EXCEPTIONS empty for none)"
  fi
fi
# Kubescape v4 writes one file per --format, appending the extension to the single
# --output base (e.g. `--format sarif,json --output base` -> base.sarif + base.json),
# and takes the scan path positionally — it dropped the `--input <dir>` flag the old
# invocation used. So `k8s.sarif.json`/`kubescape.json` become `kubescape.sarif`/
# `kubescape.json`; the merged k8s.sarif and report.json are unchanged, so
# CI's SARIF upload path is unaffected.
base="${OUT_DIR}/kubescape"
sarif="${base}.sarif"          # v4 appends .sarif / .json to the --output base
# Remove the reports of an earlier run: what is read below is only what this run wrote.
rm -f "$sarif" "${base}.json"
_show_run "$KUBESCAPE_BIN" scan framework "$KUBESCAPE_FRAMEWORKS" "$REPO_ROOT" \
  "${ks_verbose[@]}" "${KUBESCAPE_EXCLUDE[@]}" "${ks_exceptions[@]}" --format sarif,json --output "$base"
if run "$KUBESCAPE_BIN" scan framework "$KUBESCAPE_FRAMEWORKS" "$REPO_ROOT" \
      "${ks_verbose[@]}" "${KUBESCAPE_EXCLUDE[@]}" "${ks_exceptions[@]}" --format sarif,json --output "$base"; then
  ks_rc=0
else
  ks_rc=$?
fi

# ---------- Errors: a tool error is never a verdict ---------------------------
# Not on a dry run: nothing ran, so there are no reports to read.
if [[ "$DRY_RUN" != "true" ]]; then
  [ "$ks_rc" -eq 0 ] || ks_error "$ks_rc" "kubescape exited ${ks_rc}: its own error is above. Fix what it names. A file that is not a Kubernetes manifest can be left out with a .kubescapeignore file at the repository root (gitignore syntax; Kubescape reads it by itself)."
  if ! { [ -s "$sarif" ] && jq -e '.runs | type == "array"' "$sarif" >/dev/null 2>&1; }; then
    ks_error "$ks_rc" "kubescape exited 0 but its SARIF report is missing, empty or not valid: ${sarif}. Run it again, with KUBESCAPE_VERBOSE=1 for more."
  fi
  if ! { [ -s "${base}.json" ] && jq -e 'type == "object"' "${base}.json" >/dev/null 2>&1; }; then
    ks_error "$ks_rc" "kubescape exited 0 but its JSON report is missing, empty or not valid: ${base}.json. Run it again, with KUBESCAPE_VERBOSE=1 for more."
  fi
fi

# ---------- Merge SARIF into one SARIF report (grype/osv pattern) --------
# Overwrite the empty Merged SARIF (written up-front, so it also exists on the
# SKIPPED paths) with the scan's SARIF when the scan produced one.
# A result an exception disabled stays in Kubescape's own SARIF and JSON, marked with an accepted
# suppression. Code scanning is not documented to honour result suppressions, so the merged SARIF
# drops those results (the JSON report keeps them, the audit trail) and the count is logged.
excepted=0
results=0
if [ -s "$sarif" ]; then
  accepted='any(.suppressions[]?; .status == "accepted")'
  excepted="$(jq "[.runs[].results[]? | select(${accepted})] | length" "$sarif")"
  jq -s "{version:\"2.1.0\", runs: (map(.runs[]) | map(if .results then .results |= map(select((${accepted}) | not)) else . end))}" \
    "$sarif" > "$merged_sarif"
  results="$(jq '[.runs[].results[]?] | length' "$merged_sarif")"
  if [ "$excepted" -gt 0 ]; then
    warn "kubescape: ${excepted} result(s) excepted by $(basename "$KUBESCAPE_EXCEPTIONS") (kept in the JSON report, not in the SARIF)"
  fi
fi

# ---------- Verdict (advisory) -----------------------------------------------
# The results left in the merged SARIF decide; the exit code is 0 here.
if [ "$results" -gt 0 ]; then
  status="RED"
  warn "⚠ kubescape reported ${results} result(s) — advisory, not blocking"
else
  status="GREEN"
  success "k8s-scan clean (exit 0)"
fi
jq -n --arg tool "Kubescape" --arg frameworks "$KUBESCAPE_FRAMEWORKS" \
      --arg status "$status" --argjson rc "$ks_rc" --argjson results "$results" --argjson excepted "$excepted" \
  '{tool:$tool, framework:$frameworks, exit_code:$rc, status:$status, results:$results}
   + (if $excepted > 0 then {excepted_results:$excepted} else {} end)' > "$report"
success "k8s reports written: ${report}, ${merged_sarif}"

# Advisory: a misconfiguration is a red, never a gate. Only an ERROR (above) exits 1.
exit 0
