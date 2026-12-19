#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# scan-dast.sh — Dynamic Application Security Test (DAST) with OWASP ZAP.
#
# This is the one scanner that departs from the static-binary / pip pattern: ZAP
# is consumed as a PINNED DOCKER IMAGE (tag plus digest, config.yaml dast.zap_image,
# overridable by DAST_ZAP_IMAGE), run via its zap-baseline.py — there is no
# tools-install.sh case and no config.yaml .tools pin for it. And, unlike the
# source/image scanners, it needs a RUNNING APP to scan: this script starts the
# target in an ephemeral container, health-checks it (bounded, so it never
# hangs), runs the baseline scan, and ALWAYS tears the app container down — even
# on a skip or a mid-scan failure (an EXIT trap), so nothing is leaked.
#
# This is the SINGLE SOURCE OF TRUTH for the DAST scan: the dast workflow and
# the local `devsec.sh dast` command both call it.
#
# DAST_TARGET_RUNNING=true scans a target that is already up (the kind job's release behind a
# port-forward) instead of starting one; DAST_ZAP_CONTAINER names the ZAP container, removed by name.
#
# Advisory (exit 0): a finding (ZAP exit 1/2) is reported, not a hard gate. Any other
# ZAP/docker exit, or a missing report, is a tool error: status ERROR, exit 1.
#
# Usage: scan-dast.sh [SEC_OUTPUT_DIR] [REPO_ROOT]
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
Usage: scan-dast.sh [SEC_OUTPUT_DIR] [REPO_ROOT]

Dynamic app scan (OWASP ZAP baseline). Needs a running app: starts the target,
health-checks it, scans, and always tears the app container down. Advisory: a
finding is reported, not a hard gate (exit 0).

Exit codes: 0 done, skipped (no Docker, no target image, target not ready), or findings (advisory; also --help);
1 a ZAP tool error or no report; 2 a missing jq, a missing health path or ZAP image, or running as root; 130 and 143 after INT
and TERM.

  SEC_OUTPUT_DIR  security output dir  (default: config.yaml output.base)
  REPO_ROOT       repo root            (default: this script's ../..)
USAGE
  exit 0
}
case "${1:-}" in -h|--help) usage ;; esac
assert_non_root                                          # ZAP would run as uid 0; ALLOW_ROOT=1 overrides

# ---------- Defaults ----------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SEC_DIR="$(dirname "$SCRIPT_DIR")"                       # infra/security
# CONFIG_FILE defaults to a *relative* path in _helpers.sh; pin it to this repo's
# config.yaml absolutely so cfg() resolves from any cwd — the bats suite runs this
# script from a temp dir, where the relative default ("infra/security/config.yaml")
# would miss and the script would hard-die on an advisory scan. An explicit
# absolute CONFIG_FILE from the environment is still honoured.
case "$CONFIG_FILE" in /*) ;; *) CONFIG_FILE="$SEC_DIR/config.yaml" ;; esac
SEC_OUTPUT_DIR="${1:-${SEC_OUTPUT_DIR:-}}"
resolve_sec_output_dir                                   # env → config → output/security
OUT_DIR="${SEC_OUTPUT_DIR%/}/dast"
# Merged SARIF — written empty here so it exists on EVERY path, including the
# SKIPPED exits below (a skip writes no scan SARIF of its own). The scan overwrites
# it with real content when it runs, so the code scanning upload always has a file in CI.
mkdir -p "$OUT_DIR"
chmod 750 "$OUT_DIR"                                     # owner + group only; an older run's a+rwx dir is tightened
OUT_DIR="$(cd "$OUT_DIR" && pwd)"                        # absolute: docker -v treats a relative source as a named volume
merged_sarif="${OUT_DIR}/dast.sarif"
echo '{"version":"2.1.0","runs":[]}' > "$merged_sarif"
# $2 (REPO_ROOT) is accepted for signature parity with the other scanners but
# is not used: a DAST scan targets a running app (a URL), not the repo tree.

# The one location every SARIF result carries: the file that holds dast.zap_image. Code scanning
# accepts only repository files; the URL that was scanned is not one.
readonly SARIF_LOCATION="infra/security/config.yaml"

# DOCKER_BIN is the old name of SECURITY_DOCKER_BIN; it is read for one minor release.
[[ -n "${SECURITY_DOCKER_BIN:-}" || -z "${DOCKER_BIN:-}" ]] || { echo "⚠ DOCKER_BIN is deprecated and goes at the next minor release: use SECURITY_DOCKER_BIN" >&2; SECURITY_DOCKER_BIN="$DOCKER_BIN"; }
SECURITY_DOCKER_BIN="${SECURITY_DOCKER_BIN:-docker}"                       # overridable: the test seam
CURL_BIN="${CURL_BIN:-curl}"                             # overridable: the test seam
# The ZAP image (the "version" pin for this scanner) and the app to scan. The app
# image defaults to the built backend; the target URL to localhost on the mapped
# port — override any of these at runtime (CI sets them via job variables).
DAST_ZAP_IMAGE="${DAST_ZAP_IMAGE:-$(cfg '.dast.zap_image')}"
DAST_TARGET_IMAGE="${DAST_TARGET_IMAGE:-}"               # empty → the script says what to set
DAST_TARGET_URL="${DAST_TARGET_URL:-http://localhost:8000}"
# The readiness probe path (config.yaml dast.health_path: the endpoint the backend serves without the gateway).
DAST_HEALTH_PATH="${DAST_HEALTH_PATH:-$(cfg '.dast.health_path')}"
DAST_PORT="${DAST_PORT:-8000}"
DAST_CONTAINER="${DAST_CONTAINER:-dast-target}"
# A target that is already running (the kind job's release behind a port-forward): no app container is
# started, only DAST_TARGET_URL is health-checked and scanned. Default false: start DAST_TARGET_IMAGE.
DAST_TARGET_RUNNING="${DAST_TARGET_RUNNING:-false}"
# A name for the ZAP container, removed by that name on every exit path; empty: an unnamed --rm container.
DAST_ZAP_CONTAINER="${DAST_ZAP_CONTAINER:-}"
zap_name=()
[[ -z "$DAST_ZAP_CONTAINER" ]] || zap_name=(--name "$DAST_ZAP_CONTAINER")
# Bounded health-poll: never hang on a not-ready app. Overridable (small in tests).
DAST_HEALTH_RETRIES="${DAST_HEALTH_RETRIES:-30}"
# DAST_HEALTH_DELAY is the old name of SECURITY_DAST_HEALTH_DELAY_SECONDS; it is read for one minor release.
[[ -n "${SECURITY_DAST_HEALTH_DELAY_SECONDS:-}" || -z "${DAST_HEALTH_DELAY:-}" ]] || { echo "⚠ DAST_HEALTH_DELAY is deprecated and goes at the next minor release: use SECURITY_DAST_HEALTH_DELAY_SECONDS" >&2; SECURITY_DAST_HEALTH_DELAY_SECONDS="$DAST_HEALTH_DELAY"; }
SECURITY_DAST_HEALTH_DELAY_SECONDS="${SECURITY_DAST_HEALTH_DELAY_SECONDS:-2}"

lib_banner "scan-dast" "Dynamic app scan (OWASP ZAP baseline)"

need_cmd jq
[[ "$DAST_HEALTH_PATH" == /* ]] || die "no health path: set dast.health_path in ${CONFIG_FILE} (needs yq) or DAST_HEALTH_PATH"
[[ -n "$DAST_ZAP_IMAGE" ]] || die "no ZAP image: set dast.zap_image in ${CONFIG_FILE} (needs yq) or DAST_ZAP_IMAGE"

# ---------- Always tear the app container down (EXIT trap) -------------------
# Registered before the app starts, so EVERY exit path — clean, finding, skip, or
# a mid-scan failure — removes the container. Guarded on DAST_STARTED so a run
# that never got as far as starting the app has nothing to remove.
DAST_STARTED=0
# shellcheck disable=SC2329  # invoked indirectly via the EXIT trap below
cleanup() {
  # Reached only via the EXIT trap below: tear the started app container down on
  # every exit path (clean, finding, skip, or a mid-scan failure). An `if` with no
  # matching branch returns 0, so a run that never started the app stays green.
  # shellcheck disable=SC2317  # reachable via the EXIT trap below (the older shellcheck in CI can't see the trap)
  if [[ "${DAST_STARTED}" == "1" ]]; then
    # shellcheck disable=SC2317  # reachable via the EXIT trap below (the teardown command)
    run "$SECURITY_DOCKER_BIN" rm -f "$DAST_CONTAINER" >/dev/null 2>&1 || warn "failed to remove container $DAST_CONTAINER"
  fi
  # shellcheck disable=SC2317  # reachable via the EXIT trap below
  if [[ -n "$DAST_ZAP_CONTAINER" ]]; then
    # shellcheck disable=SC2317  # reachable via the EXIT trap below (the teardown command)
    run "$SECURITY_DOCKER_BIN" rm -f "$DAST_ZAP_CONTAINER" >/dev/null 2>&1 || true
  fi
}
# One EXIT trap runs the teardown, then the library's cleanup registry (_helpers.sh installs its own
# EXIT trap, which a bare `trap … EXIT` here would replace). INT/TERM exit so that trap runs at once.
trap 'cleanup; _lib_cleanup_run' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# ---------- Pre-flight: Docker daemon reachable? -----------------------------
# No daemon → nothing to start the app on. Degrade to an honest SKIPPED (advisory:
# never gate, never falsely report clean, never hard-die). Under --dry-run the
# daemon is not touched (the ⇢ lines stand in).
if [[ "$DRY_RUN" != "true" ]] && ! "$SECURITY_DOCKER_BIN" info >/dev/null 2>&1; then
  _skipped_scan "$OUT_DIR" "OWASP ZAP" "Docker daemon unavailable — cannot start the target app for the DAST scan"
  exit 0
fi

# A real run needs the app image to scan. Without it there is nothing to start —
# say so as an actionable SKIPPED rather than failing obscurely.
if [[ "$DRY_RUN" != "true" && "$DAST_TARGET_RUNNING" != "true" && -z "$DAST_TARGET_IMAGE" ]]; then
  _skipped_scan "$OUT_DIR" "OWASP ZAP" \
    "no DAST_TARGET_IMAGE set — point it at the built app image (CI sets it; locally: DAST_TARGET_IMAGE=<repo>:<tag> devsec.sh dast)"
  exit 0
fi

# ---------- Start the target app (ephemeral container) -----------------------
if [[ "$DAST_TARGET_RUNNING" == "true" ]]; then
  log "DAST_TARGET_RUNNING=true: scanning the running ${DAST_TARGET_URL}; no app container is started"
else
  DAST_STARTED=1
  _show_run "$SECURITY_DOCKER_BIN" run -d --name "$DAST_CONTAINER" \
    -p "127.0.0.1:${DAST_PORT}:8000" "$DAST_TARGET_IMAGE"
  if ! run "$SECURITY_DOCKER_BIN" run -d --name "$DAST_CONTAINER" \
              -p "127.0.0.1:${DAST_PORT}:8000" "$DAST_TARGET_IMAGE" >/dev/null; then
    warn "target app failed to start (container $DAST_CONTAINER) — the scan degrades to SKIPPED"
  fi
fi

# ---------- Bounded health-poll (never hang on a not-ready app) --------------
# Poll the app's /health until it answers, capped at DAST_HEALTH_RETRIES. `run`
# makes each probe a no-op under --dry-run (returns 0 → "ready" immediately, so a
# preview never spins). A never-ready app falls through to SKIPPED below, where
# the EXIT trap tears the started container down.
# --noproxy replaces no_proxy, so this machine's names come first and the user's list follows.
user="${no_proxy:-${NO_PROXY:-}}"
np="127.0.0.1,localhost,::1${user:+,${user}}"; [[ "${user}" != '*' ]] || np='*'
ready=0
for ((i = 0; i < DAST_HEALTH_RETRIES; i++)); do
  if run "$CURL_BIN" -fsS --noproxy "$np" "${DAST_TARGET_URL%/}${DAST_HEALTH_PATH}" >/dev/null 2>&1; then
    ready=1
    break
  fi
  run sleep "$SECURITY_DAST_HEALTH_DELAY_SECONDS" || true           # wait a beat before retrying
done
if [[ "$ready" -ne 1 ]]; then
  warn "target app not ready at ${DAST_TARGET_URL} after ${DAST_HEALTH_RETRIES} attempt(s)"
  _skipped_scan "$OUT_DIR" "OWASP ZAP" "target app not ready at ${DAST_TARGET_URL} (health check failed)"
  exit 0
fi

# ---------- Scan (ZAP baseline over the running app) -------------------------
# ZAP runs as the caller (zap_user_args below), so the 0750 OUT_DIR is writable by it with no world access.
# HOME=/tmp and -Duser.home=/tmp give that arbitrary uid a writable home inside the (--rm) container: a
# uid with no passwd entry makes Java's user.home "?", and ZAP then fails to create ~/.ZAP.
# ZAP writes its reports into the mounted /zap/wrk (→ the host OUT_DIR). A finding
# exits non-zero — capture it as the verdict, still write both reports, via an
# `if` so `set -e`/ERR does not abort before the teardown trap has a chance.
mkdir -p "$OUT_DIR"
zap_json="${OUT_DIR}/zap.json"
report="${OUT_DIR}/report.json"
# ZAP must reach the app it just started: --network host puts ZAP on the same
# network as the app's published port, so the target URL resolves the same way
# on a native daemon and on the CI runner's own Docker daemon (Linux; --network host is
# not portable to macOS/Windows Docker Desktop — a documented local caveat).
# Drop the previous run's ZAP outputs: files an older run left under another uid could block the write.
[[ "$DRY_RUN" == "true" ]] || rm -f "$zap_json" "${OUT_DIR}/zap.yaml"
# zap_user_args — fill zap_user with the --user flags for ZAP. A rootless daemon (Docker, Podman) maps
# container root to the caller, so root is the user that can write the caller-owned dir there; a
# userns-remap daemon needs --userns=host for the caller's uid to be the real one. A failed detection
# keeps the plain uid:gid. No daemon call under --dry-run.
zap_user_args() {
  zap_user=(--user "$(id -u):$(id -g)")
  [[ "$DRY_RUN" != "true" ]] || return 0
  local v
  if v="$("$SECURITY_DOCKER_BIN" info --format '{{.Host.Security.Rootless}}' 2>/dev/null)" && [[ "$v" == "true" ]]; then
    zap_user=(--user 0:0)
    return 0
  fi
  if v="$("$SECURITY_DOCKER_BIN" info --format '{{json .SecurityOptions}}' 2>/dev/null)"; then
    if [[ "$v" == *name=rootless* ]]; then
      zap_user=(--user 0:0)
    elif [[ "$v" == *name=userns* ]]; then
      zap_user+=(--userns=host)
    fi
  fi
  return 0
}
zap_user_args
_show_run "$SECURITY_DOCKER_BIN" run --rm "${zap_name[@]}" "${zap_user[@]}" -e HOME=/tmp -e JAVA_TOOL_OPTIONS=-Duser.home=/tmp --network host -v "$OUT_DIR":/zap/wrk:rw "$DAST_ZAP_IMAGE" \
  zap-baseline.py -t "$DAST_TARGET_URL" \
  -J "$(basename "$zap_json")"
if run "$SECURITY_DOCKER_BIN" run --rm "${zap_name[@]}" "${zap_user[@]}" -e HOME=/tmp -e JAVA_TOOL_OPTIONS=-Duser.home=/tmp --network host -v "$OUT_DIR":/zap/wrk:rw "$DAST_ZAP_IMAGE" \
      zap-baseline.py -t "$DAST_TARGET_URL" \
      -J "$(basename "$zap_json")"; then
  zap_rc=0
else
  zap_rc=$?
fi

# ---------- Convert ZAP's JSON report to SARIF 2.1.0 (jq) --------------------
# One result per rule id (alerts with the same id, such as several sites, merge; first
# appearance sets the order). ruleId = pluginid-<slug of the alert name>; the highest riskcode
# of a merged rule sets the level: 3 (High) -> error, 2 (Medium) -> warning, else note.
# Code scanning accepts only repository files as locations, and a running URL is not one: so
# every result points at SARIF_LOCATION, line 1, and the tested addresses go in the message
# text (the alert name, then the first 10 distinct instance URIs in sorted order and "and N more";
# an instance without a uri is ignored; an alert with none gets the target URL). The text is escaped for SARIF message text: \ [ ] as the
# embedded-link rule asks (a backslash before each), { and } doubled (the placeholder rule).
# No partialFingerprints: the upload action computes primaryLocationLineHash and warns when
# another is present, so a finding is identified by its rule id and the fixed location (and the
# first lines of that file: editing it reopens the alerts once).
# The JSON report is kept.
if [ "$zap_rc" -le 2 ] && [ -s "$zap_json" ]; then
  jq --arg target "$DAST_TARGET_URL" --arg loc "$SARIF_LOCATION" '
    def slug: ascii_downcase | gsub("[^a-z0-9]+"; "-") | sub("^-"; "") | sub("-$"; "");
    def rank: if (.riskcode | tostring) == "3" then 3 elif (.riskcode | tostring) == "2" then 2 else 0 end;
    def rid: "\(.pluginid // .alertRef // "0")-\((.alert // .name // "alert") | slug)";
    def esc: gsub("\\\\"; "\\\\") | gsub("\\["; "\\[") | gsub("\\]"; "\\]") | gsub("\\{"; "{{") | gsub("\\}"; "}}");
    [.site[]?.alerts[]?] as $alerts
    | (reduce $alerts[] as $a ({order: [], m: {}};
        ($a | rid) as $k
        | if .m[$k] then .m[$k].rank = ([.m[$k].rank, ($a | rank)] | max) | .m[$k].uris += [$a.instances[]?.uri | select(type == "string" and . != "")]
          else .order += [$k]
               | .m[$k] = {id: $k, name: ($a.alert // $a.name // "alert"), rank: ($a | rank), uris: [$a.instances[]?.uri | select(type == "string" and . != "")]}
          end)) as $g
    | [$g.order[] as $k | $g.m[$k]] as $rules
    | {version: "2.1.0",
       "$schema": "https://json.schemastore.org/sarif-2.1.0.json",
       runs: [{
         tool: {driver: {name: "OWASP ZAP baseline",
                         rules: ($rules | map({id: .id, name: .name, shortDescription: {text: (.name | esc)}}))}},
         results: ($rules | map(
           (.uris | unique) as $all
           | (if ($all | length) == 0 then [$target] else $all end) as $u
           | {ruleId: .id,
              level: (if .rank == 3 then "error" elif .rank == 2 then "warning" else "note" end),
              message: {text: ((.name + ": " + ($u[:10] | join(", "))
                                + (if ($u | length) > 10 then " and \(($u | length) - 10) more" else "" end)) | esc)},
              locations: [{physicalLocation: {artifactLocation: {uri: $loc}, region: {startLine: 1}}}]}))
       }]}' "$zap_json" > "$merged_sarif" || echo '{"version":"2.1.0","runs":[]}' > "$merged_sarif"
fi

# ---------- Verdict ------------------------------------------------------------
# rc 0 clean, rc 1/2 findings (advisory), anything else (ZAP 3, docker 125-127, ...) or
# a missing zap.json is a TOOL ERROR: status ERROR and a non-zero exit, so the job fails.
alerts=0
if [[ "$DRY_RUN" == "true" ]]; then
  status="GREEN"                       # dry-run: nothing ran, so there is no report to classify
  success "dast-scan dry-run: nothing executed"
elif [ "$zap_rc" -gt 2 ] || [ ! -s "$zap_json" ]; then
  status="ERROR"
  error "ZAP baseline tool error (exit ${zap_rc}, report $([ -s "$zap_json" ] && echo present || echo missing))"
elif [ "$zap_rc" -ne 0 ]; then
  status="RED"
  warn "ZAP baseline reported findings (exit ${zap_rc}) — advisory, not blocking"
else
  status="GREEN"
  success "dast-scan clean (exit 0)"
fi
[ -s "$zap_json" ] && alerts="$(jq '[.site[]?.alerts[]?] | length' "$zap_json" 2>/dev/null || echo 0)"
jq -n --arg tool "OWASP ZAP baseline" --arg target "$DAST_TARGET_URL" \
      --arg status "$status" --argjson rc "$zap_rc" --argjson alerts "$alerts" \
  '{tool:$tool, target:$target, exit_code:$rc, status:$status, alerts:$alerts}' > "$report"
success "dast reports written: ${report}, ${merged_sarif}"

# Advisory: a finding is never a gate (exit 0); only a tool error exits non-zero.
[ "$status" != "ERROR" ] || exit 1
exit 0
