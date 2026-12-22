#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# scan-chain.bats — unit tests for devsec.sh's scan chain + fail policy
# cmd_sbom/vuln/license/vex/audit/ci_hardening + cmd_all, and the CI-mirroring gate:
# STOP steps (sbom/vuln/vex/ci-hardening) halt the chain
# and fail the gate; REPORT steps (license/audit) warn and continue.
#
# TDD: written first and run RED (`sbom`..`all` dispatch to _not_implemented, so
# the chain never runs and the exit code / order is wrong), then GREEN once the
# scan chain lands. The chain mutates the system and shells out to the eight CI
# scripts, so — like cmd_tools — we drive it via `bash "$SCRIPT" all`
# in a subprocess with a controlled PATH: every scanner is stubbed (see
# _setup_chain), so the test never runs a real scan, and the CI-script stubs exit with a
# per-step code the test controls via <NAME>_EXIT. Each case gets a fresh temp
# dir, so module state and PATH never bleed between cases.
# -----------------------------------------------------------------------------

# Each test sets its stand-in variables in its own subshell: that is the point.
# shellcheck disable=SC2030,SC2031
setup() {
  # $BATS_TEST_DIRNAME is this file's dir (.../tests); devsec.sh is its parent.
  SCRIPT="$(dirname "${BATS_TEST_DIRNAME}")/devsec.sh"
  # Isolation: the executed devsec.sh puts these dirs first on PATH; never the ambient repo .tools/bin.
  export DEVSEC_TOOLS_BIN="${BATS_TEST_TMPDIR}/repo-tools-bin" TOOLS_DEST="${BATS_TEST_TMPDIR}/dest"
  # CI runners carry tools (yq, curl, docker) in /usr/bin that dev machines may not.
  CORE_PATH="${DEVSEC_TEST_CORE_PATH:-/usr/bin:/bin}"
}

# _setup_chain — stub every scanner cmd_all runs. The five gating/report CI scripts
# (sbom, vuln, license, vex, ci-hardening) append their name to run.log and exit
# ${<NAME>_EXIT:-0}; the five advisory scanners (osv, malware-heuristic, iac, k8s,
# dast) write a GREEN report.json and exit 0 without logging. Failing curl, wget,
# docker, sudo, pip, pip3 and uv stubs fail when an unstubbed step reaches for the network
# or the system; _chain_report downgrades that failure to a warning, so the structural
# test at the end of this file is the real guard. It points devsec.sh's *_SH vars at the
# stubs, gives it a ready scan.env (so cmd_all skips the Docker build) and an empty
# REPO_ROOT (so the report-only audit skips: no tool / no lockfile). The
# five <NAME>_EXIT vars default to 0, so a case that sets none gets an all-green
# chain; a case overrides the ones it needs.
_setup_chain() {
  local bindir="${BATS_TEST_TMPDIR}/bin"
  mkdir -p "${bindir}" "${BATS_TEST_TMPDIR}/repo"

  # scan.env lives at $SEC_OUTPUT_DIR/scan.env, which cmd_all requires.
  printf 'IMAGE_TAG=%s\n' "local-test" >"${BATS_TEST_TMPDIR}/scan.env"

  export SEC_OUTPUT_DIR="${BATS_TEST_TMPDIR}"
  export REPO_ROOT="${BATS_TEST_TMPDIR}/repo"
  export CHAIN_RUN_LOG="${BATS_TEST_TMPDIR}/run.log"
  : >"${CHAIN_RUN_LOG}"

  # One stub per CI script: record the step name, exit per <NAME>_EXIT.
  cat >"${bindir}/sbom-generate.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "sbom" >> "$CHAIN_RUN_LOG"
exit ${SBOM_EXIT:-0}
EOF
  cat >"${bindir}/scan-vulnerabilities.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "vuln" >> "$CHAIN_RUN_LOG"
exit ${VULN_EXIT:-0}
EOF
  cat >"${bindir}/scan-licenses.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "license" >> "$CHAIN_RUN_LOG"
exit ${LICENSE_EXIT:-0}
EOF
  cat >"${bindir}/generate-vex.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "vex" >> "$CHAIN_RUN_LOG"
exit ${VEX_EXIT:-0}
EOF
  cat >"${bindir}/check-ci-hardening.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "ci-hardening" >> "$CHAIN_RUN_LOG"
exit ${CIH_EXIT:-0}
EOF

  # Advisory scanners: a GREEN report in <SEC_OUTPUT_DIR>/<name>/, no run.log entry.
  local name var
  for name in osv:OSV_SCAN_SH malware-heuristic:MALWARE_HEURISTIC_SH iac:IAC_SCAN_SH \
    k8s:KUBESCAPE_SCAN_SH dast:DAST_SCAN_SH; do
    var="${name#*:}"
    name="${name%%:*}"
    cat >"${bindir}/scan-${name}.sh" <<EOF
#!/usr/bin/env bash
mkdir -p "\$SEC_OUTPUT_DIR/${name}"
printf '%s' '{"tool":"${name}","status":"GREEN","findings":[]}' > "\$SEC_OUTPUT_DIR/${name}/report.json"
exit 0
EOF
    export "${var}=${bindir}/scan-${name}.sh"
  done

  # Tools no chain test may reach: fail loudly.
  for name in curl wget docker sudo pip pip3 uv; do
    printf '#!/usr/bin/env bash\necho "stub %s: network/system access is not allowed in chain tests" >&2\nexit 1\n' \
      "${name}" >"${bindir}/${name}"
    chmod +x "${bindir}/${name}"
  done
  chmod +x "${bindir}"/*.sh

  export SBOM_GEN_SH="${bindir}/sbom-generate.sh"
  export VULN_SCAN_SH="${bindir}/scan-vulnerabilities.sh"
  export LICENSE_SCAN_SH="${bindir}/scan-licenses.sh"
  export VEX_GEN_SH="${bindir}/generate-vex.sh"
  export CI_HARDEN_SH="${bindir}/check-ci-hardening.sh"

  export PATH="${bindir}:${CORE_PATH}"
}

# RED anchor: with the scan chain not yet implemented, `all` dispatches to
# _not_implemented and exits 2, so run.log stays empty and the exit code is
# wrong — both assertions below fail until cmd_all lands.

FIVE_STEPS='sbom
vuln
license
vex
ci-hardening'

@test "all runs the scan chain in CI order" {
  _setup_chain
  run bash "${SCRIPT}" all
  # Every step ran, exactly once, in CI order; the gate is green.
  [ "${status}" -eq 0 ]
  [ "$(cat "${CHAIN_RUN_LOG}")" = "${FIVE_STEPS}" ]
}

@test "license RED only warns, chain continues (report-only)" {
  _setup_chain
  export LICENSE_EXIT=1
  run bash "${SCRIPT}" all
  # license is report-only: it fails, but the chain keeps going (vex,
  # ci-hardening still run) and the gate stays green.
  [ "${status}" -eq 0 ]
  [ "$(cat "${CHAIN_RUN_LOG}")" = "${FIVE_STEPS}" ]
}

@test "vex with 0 statements does not fail the chain" {
  _setup_chain
  # generate-vex exits 0 with 0 statements (the stub's default exit) — a
  # must-succeed step that succeeded, so the chain treats it as a pass.
  run bash "${SCRIPT}" all
  [ "${status}" -eq 0 ]
  [ "$(cat "${CHAIN_RUN_LOG}")" = "${FIVE_STEPS}" ]
}

@test "a SKIPPED source scan (tool unavailable) is rendered yellow and does not gate" {
  _setup_chain
  # osv stub: the advisory layer could not run — it writes a SKIPPED verdict and
  # exits 0 (advisory never gates). malware-heuristic stub: ran clean (GREEN).
  cat >"${BATS_TEST_TMPDIR}/bin/scan-osv.sh" <<'EOF'
#!/usr/bin/env bash
mkdir -p "$SEC_OUTPUT_DIR/osv"
printf '%s' '{"tool":"OSV-Scanner","status":"SKIPPED","reason":"osv-scanner unavailable"}' > "$SEC_OUTPUT_DIR/osv/report.json"
exit 0
EOF
  cat >"${BATS_TEST_TMPDIR}/bin/scan-malware-heuristic.sh" <<'EOF'
#!/usr/bin/env bash
mkdir -p "$SEC_OUTPUT_DIR/malware-heuristic"
printf '%s' '{"tool":"GuardDog","status":"GREEN","scanned":0,"findings":[]}' > "$SEC_OUTPUT_DIR/malware-heuristic/report.json"
exit 0
EOF
  chmod +x "${BATS_TEST_TMPDIR}/bin/scan-osv.sh" "${BATS_TEST_TMPDIR}/bin/scan-malware-heuristic.sh"
  export OSV_SCAN_SH="${BATS_TEST_TMPDIR}/bin/scan-osv.sh"
  export MALWARE_HEURISTIC_SH="${BATS_TEST_TMPDIR}/bin/scan-malware-heuristic.sh"
  run bash "${SCRIPT}" all
  [ "${status}" -eq 0 ]                 # a skipped advisory layer never fails the gate
  [[ "${output}" == *"skipped: osv"* ]] # the gap is listed, not buried as a green pass
  [[ "${output}" != *"ERROR @"* ]]      # no hard-die
}

@test "every scanner the chain runs is stubbed by _setup_chain" {
  _setup_chain
  local vars var
  vars="$(sed -n '/^cmd_all()/,/^}/p' "${SCRIPT}" | grep -oE '\$\{?[A-Z0-9_]+_SH\}?([^A-Za-z0-9_]|$)' | tr -d '{}$' | sed -E 's/[^A-Z0-9_]+$//' | sort -u)"
  [ -n "${vars}" ]
  for var in ${vars}; do
    [[ "${!var}" == "${BATS_TEST_TMPDIR}/bin/"* ]] || {
      echo "${var} is not stubbed: ${!var:-unset}"; return 1
    }
  done
}

# ---------- the summary says what each advisory scan really found -------------
# _osv_stub EXIT REPORT_JSON — replace the osv stub: write REPORT_JSON (nothing if
# empty) to osv/report.json, then exit EXIT.
_osv_stub() {
  local rc="$1" json="$2"
  cat >"${BATS_TEST_TMPDIR}/bin/scan-osv.sh" <<EOF
#!/usr/bin/env bash
mkdir -p "\$SEC_OUTPUT_DIR/osv"
[ -z '${json}' ] || printf '%s' '${json}' > "\$SEC_OUTPUT_DIR/osv/report.json"
exit ${rc}
EOF
  chmod +x "${BATS_TEST_TMPDIR}/bin/scan-osv.sh"
}

@test "summary: exit 0 and GREEN is a pass" {
  _setup_chain
  _osv_stub 0 '{"status":"GREEN"}'
  run bash "${SCRIPT}" all
  [ "${status}" -eq 0 ]
  [[ "$(grep "passed:" <<<"${output}")" == *osv* ]]
  [[ "${output}" != *"findings:"* && "${output}" != *"incomplete:"* && "${output}" != *"could not run:"* ]]
}

@test "summary: exit 0 and no report (license) is a pass" {
  _setup_chain
  run bash "${SCRIPT}" all
  [ "${status}" -eq 0 ]
  [[ "$(grep "passed:" <<<"${output}")" == *license* ]]
}

@test "summary: exit 0 and RED is findings, not a pass" {
  _setup_chain
  _osv_stub 0 '{"status":"RED"}'
  run bash "${SCRIPT}" all
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"findings: osv"* ]]
  [[ "$(grep "passed:" <<<"${output}")" != *osv* ]]
}

@test "summary: exit 0 and INCOMPLETE is incomplete, not a pass" {
  _setup_chain
  _osv_stub 0 '{"status":"INCOMPLETE"}'
  run bash "${SCRIPT}" all
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"incomplete: osv"* ]]
  [[ "$(grep "passed:" <<<"${output}")" != *osv* ]]
}

@test "summary: exit 0 and SKIPPED stays skipped" {
  _setup_chain
  _osv_stub 0 '{"status":"SKIPPED"}'
  run bash "${SCRIPT}" all
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"skipped: osv"* ]]
}

@test "summary: a non-zero exit could not run, whatever the report says" {
  _setup_chain
  _osv_stub 3 '{"status":"GREEN"}'
  run bash "${SCRIPT}" all
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"could not run: osv (exit 3)"* ]]
  [[ "${output}" != *"osv (report-only)"* ]]
  [[ "$(grep "passed:" <<<"${output}")" != *osv* ]]
}

@test "summary: a non-zero exit with a SKIPPED report could not run" {
  _setup_chain
  _osv_stub 2 '{"status":"SKIPPED"}'
  run bash "${SCRIPT}" all
  [[ "${output}" == *"could not run: osv (exit 2)"* ]]
  [[ "${output}" != *"skipped: osv"* ]]
}

@test "summary: exit 0 and status ERROR could not run" {
  _setup_chain
  _osv_stub 0 '{"status":"ERROR"}'
  run bash "${SCRIPT}" all
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"could not run: osv"* ]]
  [[ "$(grep "passed:" <<<"${output}")" != *osv* ]]
}

@test "summary: an unreadable report could not run" {
  _setup_chain
  _osv_stub 0 'not json {'
  run bash "${SCRIPT}" all
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"could not run: osv (unreadable report)"* ]]
  [[ "$(grep "passed:" <<<"${output}")" != *osv* ]]
}

@test "summary: a report with another status could not run" {
  _setup_chain
  _osv_stub 0 '{"status":"PURPLE"}'
  run bash "${SCRIPT}" all
  [[ "${output}" == *"could not run: osv (unreadable report)"* ]]
}

@test "summary: an old report.json is not read when the scan dies at its start" {
  _setup_chain
  mkdir -p "${BATS_TEST_TMPDIR}/osv"
  printf '%s' '{"status":"SKIPPED"}' >"${BATS_TEST_TMPDIR}/osv/report.json"
  printf '#!/usr/bin/env bash\nexit 4\n' >"${BATS_TEST_TMPDIR}/bin/scan-osv.sh"
  run bash "${SCRIPT}" all
  [[ "${output}" == *"could not run: osv (exit 4)"* ]]
  [[ "${output}" != *"skipped: osv"* ]]
  # exit 0 with no new report is not the old verdict
  printf '#!/usr/bin/env bash\nexit 0\n' >"${BATS_TEST_TMPDIR}/bin/scan-osv.sh"
  printf '%s' '{"status":"RED"}' >"${BATS_TEST_TMPDIR}/osv/report.json"
  run bash "${SCRIPT}" all
  [[ "${output}" != *"findings: osv"* ]]
  [[ "${output}" == *"could not run: osv (no report)"* ]]
}

@test "summary: a dry run does not remove an old report and does not change" {
  _setup_chain
  mkdir -p "${BATS_TEST_TMPDIR}/osv"
  printf '%s' '{"status":"RED"}' >"${BATS_TEST_TMPDIR}/osv/report.json"
  run env DRY_RUN=true bash "${SCRIPT}" all
  [ "${status}" -eq 0 ]
  [ -f "${BATS_TEST_TMPDIR}/osv/report.json" ]
  [ ! -s "${CHAIN_RUN_LOG}" ] # nothing ran
  [[ "${output}" != *"findings:"* && "${output}" != *"could not run:"* ]]
}

@test "summary: the exit code of the whole chain is the same for every kind of result" {
  _setup_chain
  local case
  for case in '0|{"status":"RED"}' '0|{"status":"INCOMPLETE"}' '5|{"status":"GREEN"}' \
    '0|{"status":"ERROR"}' '0|garbage' '1|'; do
    _osv_stub "${case%%|*}" "${case#*|}"
    run bash "${SCRIPT}" all
    [ "${status}" -eq 0 ]
  done
  # a failing STOP step still fails the chain
  run env VULN_EXIT=1 bash "${SCRIPT}" all
  [ "${status}" -eq 1 ]
}

@test "summary: every group is listed apart, and the last line names the report" {
  _setup_chain
  _osv_stub 0 '{"status":"RED"}'
  cat >"${BATS_TEST_TMPDIR}/bin/scan-iac.sh" <<'EOF'
#!/usr/bin/env bash
mkdir -p "$SEC_OUTPUT_DIR/iac"
printf '%s' '{"status":"INCOMPLETE"}' > "$SEC_OUTPUT_DIR/iac/report.json"
EOF
  printf '#!/usr/bin/env bash\nexit 7\n' >"${BATS_TEST_TMPDIR}/bin/scan-k8s.sh"
  run bash "${SCRIPT}" all
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"findings: osv"* ]]
  [[ "${output}" == *"incomplete: iac"* ]]
  [[ "${output}" == *"could not run: k8s (exit 7)"* ]]
  [[ "${output}" == *"passed: "* ]]
  [[ "${lines[-1]}" == *"osv: ${BATS_TEST_TMPDIR}/osv/report.json"* ]]
  [[ "${lines[-1]}" == *"k8s: its output above"* ]]
}

# ---------- fix round: steps without a report, real osv record, details --------

# _stub_step NAME EXIT — replace a stub script with one that only exits EXIT.
_stub_step() {
  printf '#!/usr/bin/env bash\nexit %s\n' "$2" >"${BATS_TEST_TMPDIR}/bin/$1"
  chmod +x "${BATS_TEST_TMPDIR}/bin/$1"
}

@test "license: exit 1 is findings, with the words for a policy" {
  _setup_chain
  cat >"${BATS_TEST_TMPDIR}/bin/scan-licenses.sh" <<'EOF'
#!/usr/bin/env bash
mkdir -p "$SEC_OUTPUT_DIR/grant"
: > "$SEC_OUTPUT_DIR/grant/summary.txt"
exit 1
EOF
  run bash "${SCRIPT}" all
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"findings: license (a policy violation or a broken policy)"* ]]
  [[ "${output}" != *"could not run: license"* ]]
  [[ "${output}" == *"license: ${BATS_TEST_TMPDIR}/grant/summary.txt"* ]]
}

@test "license: exit 2 could not run" {
  _setup_chain
  _stub_step scan-licenses.sh 2
  run bash "${SCRIPT}" all
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"could not run: license (exit 2)"* ]]
  [[ "${output}" != *"findings: license"* ]]
  [[ "${output}" == *"license: its output above"* ]] # no grant/summary.txt was written
}

@test "audit: no pip-audit or manifest is skipped, not a pass" {
  _setup_chain
  _hide_tools pip-audit uv
  run bash "${SCRIPT}" all
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"skipped: audit"* ]]
  [[ "$(grep "passed:" <<<"${output}")" != *audit* ]]
}

# _audit_stubs — stand-ins for pip-audit and uv (never the real ones).
# uv: logs its arguments, writes $STUB_UV_OUT (default two pins) to the -o file; $STUB_UV_EXIT is its
#   exit code; with $STUB_UV_STALE it refuses --locked (exit 2) and, as --frozen does, exports
#   without the newest dependency.
# pip-audit: logs its arguments and the file given with -r, and answers as measured: it
#   leaves out a line with a marker that does not hold here (win32) without a word, refuses
#   two versions of one name (exit 1, no JSON), gives an unknown package a skip_reason and no
#   version. $PA_VULNS (name -> vulns), $PA_UNKNOWN, $PA_DROP (names it omits), $PA_FAIL_IF (fails,
#   no JSON, when the file holds the text), $PA_NOJSON, $PA_RAW, $PA_EXIT, $PA_KILL (signal sent
#   to its parent) steer it.
# devsec.sh takes its repository root from where it lives, so the tests run a copy of
# infra/security inside a fake repository ($REPO_ROOT), which gets a uv.lock.
_audit_stubs() {
  local bindir="${BATS_TEST_TMPDIR}/bin"
  REPO_ROOT="${BATS_TEST_TMPDIR}/fake"
  mkdir -p "${REPO_ROOT}/infra"
  cp -r "$(dirname "$(dirname "${BATS_TEST_DIRNAME}")")" "${REPO_ROOT}/infra/security"
  rm -rf "${REPO_ROOT}/infra/security/local/tests"
  SCRIPT="${REPO_ROOT}/infra/security/local/devsec.sh"
  export REPO_ROOT
  printf 'version = 1\n' >"${REPO_ROOT}/uv.lock"
  cat >"${bindir}/pip-audit" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$BATS_TEST_TMPDIR/pip-audit.log"
args=("$@")
for ((i=0; i<${#args[@]}; i++)); do
  case "${args[$i]}" in
    -o) out="${args[$((i+1))]}" ;;
    -r) req="${args[$((i+1))]}" ;;
  esac
done
printf '%s\n' "$req" >> "$BATS_TEST_TMPDIR/pip-audit.req-path"
cat "$req" >> "$BATS_TEST_TMPDIR/pip-audit.reqs"
if [[ -n "${PA_KILL:-}" ]]; then
  # as a terminal does: the signal reaches the process that runs the audit and its parent
  kill -"$PA_KILL" "$PPID" "$(awk '{print $4}' "/proc/$PPID/stat")"; exit 0
fi
if [[ -n "${PA_FAIL_IF:-}" ]] && grep -qF -- "$PA_FAIL_IF" "$req"; then exit 1; fi
[[ -z "${PA_NOJSON:-}" ]] || exit "${PA_EXIT:-1}"
if [[ -n "${PA_RAW:-}" ]]; then printf '%s' "$PA_RAW" > "$out"; exit "${PA_EXIT:-0}"; fi
m="${PA_VULNS:-}"; [[ -n "$m" ]] || m='{}'
declare -A seen
deps='[]'
while IFS= read -r l; do
  [[ -n "$l" ]] || continue
  [[ "$l" != *"sys_platform == 'win32'"* ]] || continue
  n="${l%%==*}"; v="${l#*==}"; v="${v%% *}"; k="${n,,}"
  [[ -z "${seen[$k]:-}" ]] || { echo "has duplicate requirements" >&2; exit 1; }
  seen[$k]=1
  [[ " ${PA_DROP:-} " != *" $n "* ]] || continue
  if [[ " ${PA_UNKNOWN:-} " == *" $n "* ]]; then
    deps="$(jq -c --arg n "$n" '. + [{name: $n, skip_reason: "Dependency not found on PyPI and could not be audited"}]' <<<"$deps")"
  else
    deps="$(jq -c --arg n "$n" --arg v "$v" --argjson m "$m" '. + [{name: $n, version: $v, vulns: ($m[$n] // [])}]' <<<"$deps")"
  fi
done < "$req"
jq -n --argjson d "$deps" '{dependencies: $d, fixes: []}' > "$out"
rc="${PA_EXIT:-}"
if [[ -z "$rc" ]]; then rc=0; jq -e 'any(.dependencies[]; (.vulns // []) | length > 0)' "$out" >/dev/null && rc=1; fi
exit "$rc"
EOF
  cat >"${bindir}/uv" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$BATS_TEST_TMPDIR/uv.log"
args=("$@")
for ((i=0; i<${#args[@]}; i++)); do
  [[ "${args[$i]}" != -o ]] || out="${args[$((i+1))]}"
  if [[ "${STUB_UV_STALE:-}" && "${args[$i]}" == --locked ]]; then echo "the lockfile needs to be updated" >&2; exit 2; fi
done
[[ "${STUB_UV_EXIT:-0}" -eq 0 ]] || exit "$STUB_UV_EXIT"
d='alpha==1.0\nbeta==2.0\n'
printf '%b' "${STUB_UV_OUT-$d}" > "$out"
# without --no-emit-workspace the export holds the project and its members as -e lines
[[ " $* " == *" --no-emit-workspace "* ]] || printf -- '-e .\n-e ./member\n' >> "$out"
EOF
  chmod +x "${bindir}/pip-audit" "${bindir}/uv"
}

# _hide_tools NAME... — a PATH that has the system tools but none of NAME, whatever the machine has.
_hide_tools() {
  local d f n skip
  mkdir -p "${BATS_TEST_TMPDIR}/core"
  for d in ${CORE_PATH//:/ }; do
    for f in "${d}"/*; do
      n="${f##*/}"
      skip=
      for h in "$@"; do [[ "${n}" != "${h}" ]] || skip=1; done
      [[ -n "${skip}" ]] || ln -sfn "${f}" "${BATS_TEST_TMPDIR}/core/${n}"
    done
  done
  export PATH="${BATS_TEST_TMPDIR}/bin:${BATS_TEST_TMPDIR}/core"
}

_audit_status() { jq -r '.status' "${BATS_TEST_TMPDIR}/audit/report.json"; }
_audit_field() { jq -r "$1" "${BATS_TEST_TMPDIR}/audit/report.json"; }

@test "audit: the export leaves out the project and the workspace members" {
  _setup_chain
  _audit_stubs
  run bash "${SCRIPT}" audit
  [ "${status}" -eq 0 ]
  [ "$(_audit_status)" = GREEN ]
  grep -q -- '--no-emit-workspace' "${BATS_TEST_TMPDIR}/uv.log"
}

@test "audit: the log says how many packages were checked, and says nothing of the kind when none was" {
  _setup_chain
  _audit_stubs
  export STUB_UV_OUT='alpha==1.0\nbeta==2.0\ngamma==3.0\n'
  PA_DROP=beta run bash "${SCRIPT}" audit
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"2 of 3 packages audited from uv.lock"* ]]
  PA_NOJSON=1 run bash "${SCRIPT}" audit
  [ "${status}" -eq 1 ]
  [[ "${output}" != *"packages audited from"* ]]
  run bash "${SCRIPT}" audit
  [[ "${output}" == *"3 packages audited from uv.lock"* ]]
}

@test "audit: a name unknown at one version does not cover the same name at another version, which failed" {
  _setup_chain
  _audit_stubs
  export STUB_UV_OUT='alpha==1.0\nalpha==2.0\n' PA_UNKNOWN=alpha PA_FAIL_IF='alpha==2.0'
  run bash "${SCRIPT}" audit
  [ "${status}" -eq 1 ]
  [ "$(_audit_status)" = ERROR ]
  [ "$(_audit_field .unscanned_count)" = 2 ]
  [[ "$(_audit_field '.unscanned[] | select(.version == "1.0") | .reason')" == *"not found on PyPI"* ]]
  [ "$(_audit_field '.unscanned[] | select(.version == "2.0") | .reason')" = "pip-audit returned no result for it" ]
}

@test "audit: a clean uv.lock is GREEN, from the locked versions, with the count and the file in the log" {
  _setup_chain
  _audit_stubs
  run bash "${SCRIPT}" audit
  [ "${status}" -eq 0 ]
  [ "$(_audit_status)" = GREEN ]
  [ "$(_audit_field .packages)" = 2 ]
  [[ "${output}" == *"2 packages audited from uv.lock"* ]]
  grep -q -- 'export --locked --all-groups --all-extras --no-emit-workspace' "${BATS_TEST_TMPDIR}/uv.log"
  [[ "$(cat "${BATS_TEST_TMPDIR}/uv.log")" != *--frozen* ]]
  grep -q -- '--no-deps' "${BATS_TEST_TMPDIR}/pip-audit.log"
  grep -q -- '--disable-pip' "${BATS_TEST_TMPDIR}/pip-audit.log"
  grep -q -- '-f json' "${BATS_TEST_TMPDIR}/pip-audit.log"
  [[ "$(cat "${BATS_TEST_TMPDIR}/pip-audit.log")" != *--require-hashes* ]]
  grep -q 'alpha==1.0' "${BATS_TEST_TMPDIR}/pip-audit.reqs"
}

@test "audit: the temporary folder is removed" {
  _setup_chain
  _audit_stubs
  run bash "${SCRIPT}" audit
  [ "${status}" -eq 0 ]
  [ -s "${BATS_TEST_TMPDIR}/pip-audit.req-path" ]
  [ ! -e "$(dirname "$(head -1 "${BATS_TEST_TMPDIR}/pip-audit.req-path")")" ]
}

@test "audit: the temporary folder is removed when the audit is ended by TERM or INT" {
  local sig
  for sig in TERM INT; do
    _setup_chain
    _audit_stubs
    : >"${BATS_TEST_TMPDIR}/pip-audit.req-path"
    PA_KILL=${sig} run bash "${SCRIPT}" audit
    [ "${status}" -ne 0 ]
    [ -s "${BATS_TEST_TMPDIR}/pip-audit.req-path" ]
    [ ! -e "$(dirname "$(head -1 "${BATS_TEST_TMPDIR}/pip-audit.req-path")")" ]
  done
}

@test "audit: a vulnerability is RED, listed and printed once, names package, version, id and fix; exit 1; findings in the chain, which exits 0" {
  _setup_chain
  _audit_stubs
  export PA_VULNS='{"alpha":[{"id":"PYSEC-1","fix_versions":["1.1","1.2"]},{"id":"PYSEC-1","fix_versions":["1.1","1.2"]}]}'
  run bash "${SCRIPT}" audit
  [ "${status}" -eq 1 ]
  [ "$(_audit_status)" = RED ]
  [ "$(_audit_field '.vulnerabilities | length')" = 1 ]
  [ "$(grep -c "alpha 1.0: PYSEC-1" <<<"${output}")" = 1 ]
  [[ "${output}" == *"alpha 1.0: PYSEC-1, fixed in 1.1, 1.2"* ]]
  run bash "${SCRIPT}" all
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"findings: audit"* ]]
  [[ "${output}" != *"pip-audit found something or failed"* ]]
}

@test "audit: a package pip-audit could not check (no version) is INCOMPLETE, exit 0, with the locked version" {
  _setup_chain
  _audit_stubs
  export STUB_UV_OUT='alpha==1.0\ngamma==3.0\n' PA_UNKNOWN=gamma
  run bash "${SCRIPT}" audit
  [ "${status}" -eq 0 ]
  [ "$(_audit_status)" = INCOMPLETE ]
  [ "$(_audit_field .unscanned_count)" = 1 ]
  [ "$(_audit_field '.unscanned[0].package')" = gamma ]
  [ "$(_audit_field '.unscanned[0].version')" = 3.0 ]
  run bash "${SCRIPT}" all
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"incomplete: audit"* ]]
}

@test "audit: text from pip-audit is cleaned of control characters" {
  _setup_chain
  _audit_stubs
  export PA_RAW='{"dependencies":[{"name":"alpha","skip_reason":"bad\u001b[31m reason\u0007"},{"name":"beta","version":"2.0","vulns":[]}]}'
  run bash "${SCRIPT}" audit
  [ "$(_audit_status)" = INCOMPLETE ]
  [ "$(_audit_field '.unscanned[0].reason')" = "bad [31m reason " ]
}

@test "audit: no readable result (also with exit 0) is ERROR; exit 1; could not run in the chain" {
  _setup_chain
  _audit_stubs
  PA_NOJSON=1 run bash "${SCRIPT}" audit
  [ "${status}" -eq 1 ]
  [ "$(_audit_status)" = ERROR ]
  PA_NOJSON=1 run bash "${SCRIPT}" all
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"could not run: audit (status ERROR)"* ]]
  PA_RAW='not json' PA_EXIT=0 run bash "${SCRIPT}" audit
  [ "${status}" -eq 1 ]
  [ "$(_audit_status)" = ERROR ]
}

@test "audit: exit 1 with a result that lists no vulnerability is ERROR, not GREEN" {
  _setup_chain
  _audit_stubs
  PA_EXIT=1 run bash "${SCRIPT}" audit
  [ "${status}" -eq 1 ]
  [ "$(_audit_status)" = ERROR ]
}

@test "audit: a failed uv export is ERROR and pip-audit does not run" {
  _setup_chain
  _audit_stubs
  STUB_UV_EXIT=2 run bash "${SCRIPT}" audit
  [ "${status}" -eq 1 ]
  [ "$(_audit_status)" = ERROR ]
  [[ "$(_audit_field .reason)" == *"uv export"* || "$(_audit_field .reason)" == *"uv lock"* ]]
  [ ! -e "${BATS_TEST_TMPDIR}/pip-audit.log" ]
}

@test "audit: a uv.lock that does not match pyproject.toml is ERROR (--locked), never GREEN without the new dependency" {
  _setup_chain
  _audit_stubs
  STUB_UV_STALE=1 run bash "${SCRIPT}" audit
  [ "${status}" -eq 1 ]
  [ "$(_audit_status)" = ERROR ]
  [ "$(_audit_field .reason)" = "uv.lock cannot be read or does not match pyproject.toml (run: uv lock)" ]
}

@test "audit: a marker that does not hold here is dropped, so the package is audited anyway; hashes and extras too" {
  _setup_chain
  _audit_stubs
  export STUB_UV_OUT="alpha[x]==1.0 \\\\\n    --hash=sha256:abc\njinja2==2.10 ; sys_platform == 'win32'\n"
  run bash "${SCRIPT}" audit
  [ "${status}" -eq 0 ]
  [ "$(_audit_status)" = GREEN ]
  [ "$(_audit_field .packages)" = 2 ]
  grep -q '^jinja2==2.10$' "${BATS_TEST_TMPDIR}/pip-audit.reqs"
  grep -q '^alpha==1.0$' "${BATS_TEST_TMPDIR}/pip-audit.reqs"
  [[ "$(cat "${BATS_TEST_TMPDIR}/pip-audit.reqs")" != *";"* ]]
}

@test "audit: two versions of one package are audited in two runs" {
  _setup_chain
  _audit_stubs
  export STUB_UV_OUT='alpha==1.0\nalpha==2.0\nbeta==2.0\n'
  run bash "${SCRIPT}" audit
  [ "${status}" -eq 0 ]
  [ "$(_audit_status)" = GREEN ]
  [ "$(_audit_field .packages)" = 3 ]
  [ "$(wc -l <"${BATS_TEST_TMPDIR}/pip-audit.log")" = 2 ]
  grep -q '^alpha==2.0$' "${BATS_TEST_TMPDIR}/pip-audit.reqs"
}

@test "audit: a locked version that no result names is unscanned, INCOMPLETE" {
  _setup_chain
  _audit_stubs
  PA_DROP=beta run bash "${SCRIPT}" audit
  [ "${status}" -eq 0 ]
  [ "$(_audit_status)" = INCOMPLETE ]
  [ "$(_audit_field '.unscanned[0].package')" = beta ]
  [ "$(_audit_field '.unscanned[0].reason')" = "pip-audit returned no result for it" ]
}

@test "audit: names are compared in normalized form" {
  _setup_chain
  _audit_stubs
  STUB_UV_OUT='Zope_Interface==5.0\n' PA_RAW='{"dependencies":[{"name":"zope-interface","version":"5.0","vulns":[]}]}' run bash "${SCRIPT}" audit
  [ "$(_audit_status)" = GREEN ]
}

@test "audit: nothing to audit is SKIPPED, not GREEN" {
  _setup_chain
  _audit_stubs
  STUB_UV_OUT='' run bash "${SCRIPT}" audit
  [ "${status}" -eq 0 ]
  [ "$(_audit_status)" = SKIPPED ]
  [ "$(_audit_field .reason)" = "uv.lock names no package" ]
  [[ "${output}" == *"SKIPPED: uv.lock names no package"* ]]
  [ ! -e "${BATS_TEST_TMPDIR}/pip-audit.log" ]
  rm "${REPO_ROOT}/uv.lock"
  printf '# nothing\n' >"${REPO_ROOT}/requirements.txt"
  run bash "${SCRIPT}" audit
  [ "$(_audit_status)" = SKIPPED ]
  [ "$(_audit_field .reason)" = "requirements.txt names no package" ]
}

@test "audit: one run that fails is ERROR, with its packages unscanned" {
  _setup_chain
  _audit_stubs
  export STUB_UV_OUT='alpha==1.0\nalpha==2.0\nbeta==2.0\n' PA_FAIL_IF='alpha==2.0'
  run bash "${SCRIPT}" audit
  [ "${status}" -eq 1 ]
  [ "$(_audit_status)" = ERROR ]
  [ "$(_audit_field '.unscanned | map(.package + .version) | join(",")')" = alpha2.0 ]
}

@test "audit: a finding in one run and a failure in another is RED, and the unchecked packages are printed" {
  _setup_chain
  _audit_stubs
  export STUB_UV_OUT='alpha==1.0\nalpha==2.0\nbeta==2.0\n' PA_FAIL_IF='alpha==2.0' PA_VULNS='{"beta":[{"id":"PYSEC-9","fix_versions":[]}]}'
  run bash "${SCRIPT}" audit
  [ "${status}" -eq 1 ]
  [ "$(_audit_status)" = RED ]
  [ "$(_audit_field .unscanned_count)" = 1 ]
  [[ "${output}" == *"beta 2.0: PYSEC-9, fixed in no known version"* ]]
  [[ "${output}" == *"1 package(s) were not checked"* ]]
}

@test "audit: no pip-audit is SKIPPED and the reason says how to get it, whatever the machine has" {
  _setup_chain
  _audit_stubs
  rm "${BATS_TEST_TMPDIR}/bin/pip-audit"
  _hide_tools pip-audit uv
  run bash "${SCRIPT}" audit
  [ "${status}" -eq 0 ]
  [ "$(_audit_status)" = SKIPPED ]
  [[ "$(_audit_field .reason)" == *"pip-audit"*"make tools"* ]]
}

@test "audit: uv.lock without uv is SKIPPED and the reason names uv, whatever the machine has" {
  _setup_chain
  _audit_stubs
  rm "${BATS_TEST_TMPDIR}/bin/uv"
  _hide_tools pip-audit uv
  printf '#!/usr/bin/env bash\nexit 0\n' >"${BATS_TEST_TMPDIR}/bin/pip-audit"
  chmod +x "${BATS_TEST_TMPDIR}/bin/pip-audit"
  run bash "${SCRIPT}" audit
  [ "${status}" -eq 0 ]
  [ "$(_audit_status)" = SKIPPED ]
  [[ "$(_audit_field .reason)" == *"uv not found"*"make tools"* ]]
  [[ "${output}" == *"SKIPPED: uv not found"* ]]
  [[ "${output}" != *"pip-audit unavailable"* ]]
  [ ! -e "${BATS_TEST_TMPDIR}/pip-audit.log" ]
}

@test "audit: a repository with a pyproject.toml but no lock is SKIPPED, pip-audit does not run" {
  _setup_chain
  _audit_stubs
  rm "${REPO_ROOT}/uv.lock"
  printf '[project]\n' >"${REPO_ROOT}/pyproject.toml"
  run bash "${SCRIPT}" audit
  [ "${status}" -eq 0 ]
  [ "$(_audit_status)" = SKIPPED ]
  [ ! -e "${BATS_TEST_TMPDIR}/pip-audit.log" ]
}

@test "audit: no uv.lock but a fully pinned requirements.txt is audited, without uv" {
  _setup_chain
  _audit_stubs
  rm "${REPO_ROOT}/uv.lock"
  printf '# pins\nalpha==1.0 \\\n    --hash=sha256:abc\nbeta[extra]==2.0 ; python_version > "3"\n' >"${REPO_ROOT}/requirements.txt"
  run bash "${SCRIPT}" audit
  [ "${status}" -eq 0 ]
  [ "$(_audit_status)" = GREEN ]
  [[ "${output}" == *"2 packages audited from requirements.txt"* ]]
  grep -q -- '--no-deps' "${BATS_TEST_TMPDIR}/pip-audit.log"
  grep -q '^beta==2.0$' "${BATS_TEST_TMPDIR}/pip-audit.reqs"
  [ ! -e "${BATS_TEST_TMPDIR}/uv.log" ]
}

@test "audit: a requirements.txt line that is not name==version is SKIPPED (-r, -e, URL, range)" {
  local line
  for line in '-r other.txt' '-e .' 'pkg @ https://example.invalid/pkg.whl' 'pkg @ https://user:SECRETTOKEN@example.invalid/p.whl' 'beta>=2.0'; do
    _setup_chain
    _audit_stubs
    rm "${REPO_ROOT}/uv.lock"
    printf 'alpha==1.0\n%s\n' "${line}" >"${REPO_ROOT}/requirements.txt"
    run bash "${SCRIPT}" audit
    [ "${status}" -eq 0 ]
    [ "$(_audit_status)" = SKIPPED ]
    [[ "$(_audit_field .reason)" == *"not pinned"* ]]
    [[ "${output}" == *"SKIPPED: requirements.txt has 1 line(s) that are not pinned"*"the first is line 2"* ]]
    [ ! -e "${BATS_TEST_TMPDIR}/pip-audit.log" ]
    [[ "${output}" != *SECRETTOKEN* ]]
    [[ "$(cat "${SEC_OUTPUT_DIR}/audit/report.json")" != *SECRETTOKEN* ]]
  done
}

@test "audit: an old report never stands for this run, also when pip-audit fails before it writes anything" {
  _setup_chain
  _audit_stubs
  mkdir -p "${BATS_TEST_TMPDIR}/audit"
  printf '%s' '{"status":"GREEN"}' >"${BATS_TEST_TMPDIR}/audit/report.json"
  PA_NOJSON=1 run bash "${SCRIPT}" audit
  [ "${status}" -eq 1 ]
  [ "$(_audit_status)" = ERROR ]
}

@test "audit: an old report in a folder that is not writable is emptied in place and replaced" {
  [ "$(id -u)" -ne 0 ] || skip "root can remove it"
  _setup_chain
  _audit_stubs
  mkdir -p "${BATS_TEST_TMPDIR}/audit"
  printf '%s' '{"status":"GREEN"}' >"${BATS_TEST_TMPDIR}/audit/report.json"
  chmod a-w "${BATS_TEST_TMPDIR}/audit"
  PA_NOJSON=1 run bash "${SCRIPT}" audit
  chmod u+w "${BATS_TEST_TMPDIR}/audit"
  [ "${status}" -eq 1 ]
  [ "$(_audit_status)" = ERROR ]
}

@test "audit: a report that cannot be written is exit 1, never the old status, never 'no known vulnerabilities'" {
  [ "$(id -u)" -ne 0 ] || skip "root can write it"
  _setup_chain
  _audit_stubs
  mkdir -p "${BATS_TEST_TMPDIR}/audit"
  printf '%s' '{"status":"GREEN"}' >"${BATS_TEST_TMPDIR}/audit/report.json"
  chmod a-w "${BATS_TEST_TMPDIR}/audit/report.json" "${BATS_TEST_TMPDIR}/audit"
  run bash "${SCRIPT}" audit
  chmod u+w "${BATS_TEST_TMPDIR}/audit" "${BATS_TEST_TMPDIR}/audit/report.json"
  [ "${status}" -eq 1 ]
  [[ "${output}" != *"no known vulnerabilities"* ]]
  [[ "${output}" == *"could not write"* ]]
}

@test "audit: the help line and the banner name the lock file" {
  run bash "${SCRIPT}" help
  [[ "${output}" == *"audit"*"uv.lock"* ]]
}

@test "a scanner that exits 0 and writes no report could not run" {
  _setup_chain
  _stub_step scan-osv.sh 0
  run bash "${SCRIPT}" all
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"could not run: osv (no report)"* ]]
  [[ "$(grep "passed:" <<<"${output}")" != *osv* ]]
}

@test "dry run: an old SKIPPED report is skipped, as before" {
  _setup_chain
  mkdir -p "${BATS_TEST_TMPDIR}/osv"
  printf '%s' '{"status":"SKIPPED"}' >"${BATS_TEST_TMPDIR}/osv/report.json"
  run env DRY_RUN=true bash "${SCRIPT}" all
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"skipped: osv"* ]]
}

@test "details: each listed step names its own file, also a skipped one" {
  _setup_chain
  _osv_stub 0 '{"status":"RED"}'
  cat >"${BATS_TEST_TMPDIR}/bin/scan-k8s.sh" <<'EOF'
#!/usr/bin/env bash
mkdir -p "$SEC_OUTPUT_DIR/k8s"
printf '%s' '{"status":"SKIPPED"}' > "$SEC_OUTPUT_DIR/k8s/report.json"
EOF
  run bash "${SCRIPT}" all
  [[ "${lines[-1]}" == *"osv: ${BATS_TEST_TMPDIR}/osv/report.json"* ]]
  [[ "${lines[-1]}" == *"k8s: ${BATS_TEST_TMPDIR}/k8s/report.json"* ]]
  [[ "${lines[-1]}" == *"audit: ${BATS_TEST_TMPDIR}/audit/report.json"* ]]
}

@test "an old report that cannot be removed does not stop the chain" {
  _setup_chain
  mkdir -p "${BATS_TEST_TMPDIR}/osv/report.json/keep"
  run bash "${SCRIPT}" all
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"could not run: osv (old report could not be removed)"* ]]
  [ "$(tail -1 "${CHAIN_RUN_LOG}")" = "ci-hardening" ]
}

@test "a failing stop step after a listed group still fails the chain" {
  _setup_chain
  _osv_stub 0 '{"status":"RED"}'
  export CIH_EXIT=1
  run bash "${SCRIPT}" all
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"findings: osv"* ]]
}

@test "license: old grant output is removed before the step, not on a dry run" {
  _setup_chain
  mkdir -p "${BATS_TEST_TMPDIR}/grant"
  touch "${BATS_TEST_TMPDIR}/grant/backend.license.grant.json" "${BATS_TEST_TMPDIR}/grant/summary.txt" \
    "${BATS_TEST_TMPDIR}/grant/summary.json" "${BATS_TEST_TMPDIR}/grant/other.txt"
  run env DRY_RUN=true bash "${SCRIPT}" all
  [ -f "${BATS_TEST_TMPDIR}/grant/summary.txt" ]
  run bash "${SCRIPT}" all
  [ ! -e "${BATS_TEST_TMPDIR}/grant/backend.license.grant.json" ]
  [ ! -e "${BATS_TEST_TMPDIR}/grant/summary.txt" ]
  [ ! -e "${BATS_TEST_TMPDIR}/grant/summary.json" ]
  [ -e "${BATS_TEST_TMPDIR}/grant/other.txt" ]
}

# _real_osv EXIT — run the chain with the real scan-osv.sh and an osv-scanner stand-in that
# writes osv-scanner's own JSON (no status) and exits EXIT.
_real_osv() {
  local orig="${PATH}"
  _setup_chain
  export PATH="${BATS_TEST_TMPDIR}/bin:${orig}"
  cat >"${BATS_TEST_TMPDIR}/bin/osv-scanner" <<'EOF'
#!/usr/bin/env bash
fmt=""; out=""; args=("$@")
for ((i=0; i<${#args[@]}; i++)); do
  case "${args[$i]}" in
    -f) fmt="${args[$((i+1))]}" ;;
    --output-file) out="${args[$((i+1))]}" ;;
  esac
done
case "$fmt" in
  sarif) printf '%s' '{"version":"2.1.0","runs":[{"results":[]}]}' > "$out" ;;
  json)  printf '%s' '{"results":[{"packages":[]}],"experimental_config":{}}' > "$out" ;;
esac
exit "${OSV_EXIT:-0}"
EOF
  chmod +x "${BATS_TEST_TMPDIR}/bin/osv-scanner"
  export OSV_BIN="${BATS_TEST_TMPDIR}/bin/osv-scanner" OSV_EXIT="$1"
  OSV_SCAN_SH="$(dirname "${BATS_TEST_DIRNAME}")/scan-osv.sh"
  export OSV_SCAN_SH
  # Stand-ins, so a laptop with the real pip-audit never runs it here.
  _audit_stubs
}

@test "real scan-osv.sh: a clean scan is a pass in the chain, and keeps .results" {
  _real_osv 0
  run bash "${SCRIPT}" all
  [ "${status}" -eq 0 ]
  [[ "$(grep "passed:" <<<"${output}")" == *osv* ]]
  [[ "${output}" != *"could not run:"* ]]
  [ "$(jq -r '.status' "${BATS_TEST_TMPDIR}/osv/report.json")" = GREEN ]
  [ "$(jq -r '.results | length' "${BATS_TEST_TMPDIR}/osv/report.json")" = 1 ]
}

@test "real scan-osv.sh: a scan with findings is findings in the chain" {
  _real_osv 1
  run bash "${SCRIPT}" all
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"findings: osv"* ]]
  [ "$(jq -r '.status' "${BATS_TEST_TMPDIR}/osv/report.json")" = RED ]
}

@test "a stopped chain keeps the last license output" {
  _setup_chain
  mkdir -p "${BATS_TEST_TMPDIR}/grant"
  touch "${BATS_TEST_TMPDIR}/grant/summary.txt"
  run env VULN_EXIT=1 bash "${SCRIPT}" all
  [ "${status}" -eq 1 ]
  [ -e "${BATS_TEST_TMPDIR}/grant/summary.txt" ]
}

@test "without a marker file an old report that cannot be removed is not trusted" {
  [ "$(id -u)" -ne 0 ] || skip "root can remove it"
  _setup_chain
  mkdir -p "${BATS_TEST_TMPDIR}/osv"
  printf '%s' '{"status":"GREEN"}' >"${BATS_TEST_TMPDIR}/osv/report.json"
  chmod a-w "${BATS_TEST_TMPDIR}/osv" # rm fails; the file itself stays writable
  cat >"${BATS_TEST_TMPDIR}/bin/scan-osv.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s' '{"status":"GREEN"}' > "$SEC_OUTPUT_DIR/osv/report.json"
EOF
  chmod +x "${BATS_TEST_TMPDIR}/bin/scan-osv.sh"
  printf '#!/usr/bin/env bash\nexit 1\n' >"${BATS_TEST_TMPDIR}/bin/mktemp"
  chmod +x "${BATS_TEST_TMPDIR}/bin/mktemp"
  run bash "${SCRIPT}" all
  chmod u+w "${BATS_TEST_TMPDIR}/osv"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"could not run: osv (old report could not be removed)"* ]]
}

@test "details: a step whose file does not exist says its output above" {
  _setup_chain
  _stub_step scan-osv.sh 3
  run bash "${SCRIPT}" all
  [[ "${lines[-1]}" == *"osv: its output above"* ]]
}

@test "details: an old report that could not be removed is not named" {
  [ "$(id -u)" -ne 0 ] || skip "root can remove it"
  _setup_chain
  mkdir -p "${BATS_TEST_TMPDIR}/osv"
  printf '%s' '{"status":"GREEN"}' >"${BATS_TEST_TMPDIR}/osv/report.json"
  chmod a-w "${BATS_TEST_TMPDIR}/osv"
  _stub_step scan-osv.sh 0
  run bash "${SCRIPT}" all
  chmod u+w "${BATS_TEST_TMPDIR}/osv"
  [[ "${output}" == *"could not run: osv (old report could not be removed)"* ]]
  [[ "${lines[-1]}" == *"osv: its output above"* ]]
}
