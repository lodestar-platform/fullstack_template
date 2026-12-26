#!/usr/bin/env bats
# shellcheck shell=bats disable=SC2154,SC2016 # BATS_* are bats's; single quotes hold script text
# -----------------------------------------------------------------------------
# shell-standard.bats: every script the template owns follows the shell standard. Each rule is a function that takes files and
# prints "path:line: what is wrong". One test runs every rule over the owned scripts and expects no line; one test shows every rule
# on a bad and a good fixture, so a rule that never fails is seen. A script you add is outside the lists below until you add it
# to one (wiki/scripts.md, "Writing a script"); a script you delete from the tree is skipped.
# -----------------------------------------------------------------------------

bats_require_minimum_version 1.5.0

# Owned scripts that are run (people, CI or a container start them).
OWNED_RUN="
  infra/adapt/adopt.sh infra/adapt/upgrade-merge.sh
  infra/runtime/entrypoint.sh
  infra/security/check-ci-hardening.sh infra/security/generate-vex.sh infra/security/sbom-generate.sh
  infra/security/scan-licenses.sh infra/security/scan-vulnerabilities.sh infra/security/tools-install.sh
  infra/security/verify-image-digest.sh
  infra/security/local/devsec.sh infra/security/local/report.sh infra/security/local/scan-dast.sh
  infra/security/local/scan-iac.sh infra/security/local/scan-k8s.sh infra/security/local/scan-malware-heuristic.sh
  infra/security/local/scan-osv.sh infra/security/local/verify-base-images.sh
  scripts/ci/upgrade-proof.sh
  scripts/skeleton.sh scripts/certs-local.sh scripts/db-backup.sh scripts/e2e.sh scripts/github-settings.sh
  scripts/k8s-bootstrap.sh scripts/k8s-env.sh scripts/kind-deploy.sh scripts/kind-up.sh scripts/logs.sh
  scripts/pins-refresh.sh scripts/port-forward.sh scripts/rebuild-and-roll.sh
  scripts/render-admission-policy.sh scripts/renovate-local.sh scripts/secrets.sh scripts/smoke-test.sh
  scripts/swagger-ui-sri.sh scripts/tools.sh
  scripts/docker/debian-fixes.sh scripts/release/cut-release-pr.sh scripts/release/push-chart.sh
  scripts/ci/adopted-copy.sh scripts/ci/build-image.sh
  scripts/ci/check-placeholder-leftovers.sh scripts/ci/changes.sh scripts/ci/check-secrets.sh scripts/ci-replay.sh scripts/ci/deploy-env.sh
  scripts/ci/deploy-verify.sh scripts/ci/drift-render.sh scripts/ci/frontend-deployment-id-check.sh
  scripts/ci/grype-findings.sh scripts/ci/hadolint.sh scripts/ci/hook-run.sh scripts/ci/image-checks-local.sh
  scripts/ci/image-checks.sh scripts/ci/kind-forward.sh scripts/ci/kubeconform.sh scripts/ci/lighthouse-assert.sh scripts/ci/live-suite.sh scripts/ci/local-loop-check.sh
  scripts/ci/mask-derived.sh scripts/ci/nested-actions-check.sh scripts/ci/oasdiff.sh scripts/ci/playwright-deps.sh scripts/ci/shared-ci-from-base.sh
  scripts/ci/preview-cleanup.sh scripts/ci/prod-environment-gate.sh scripts/ci/release-name.sh scripts/ci/remove-astro-check.sh scripts/ci/render-floor.sh scripts/ci/rescan-scan.sh scripts/ci/retry.sh
  scripts/ci/rules-test.sh scripts/ci/run-bats.sh scripts/ci/shell-lint.sh scripts/ci/squawk.sh scripts/ci/tasks.sh
  scripts/ci/stop-stack.sh scripts/ci/yamllint-values.sh
"
# The scripts that make kubectl or helm reads (S95).
OWNED_READS="
  scripts/certs-local.sh scripts/db-backup.sh scripts/e2e.sh scripts/k8s-bootstrap.sh scripts/k8s-env.sh
  scripts/kind-deploy.sh scripts/logs.sh scripts/rebuild-and-roll.sh scripts/secrets.sh
  scripts/ci/local-loop-check.sh scripts/ci/migration-job-lib.sh
"
# Owned scripts of the chart: they run in a Pod under sh, so only S80 reads them.
OWNED_CHART="
  charts/app/files/pg-backup-verify.sh charts/app/files/pg-client-lib.sh
"
# Owned libraries: sourced, never run.
OWNED_LIB="
  infra/security/_helpers.sh infra/security/local/lib/origin.sh infra/security/local/lib/ui.sh
  scripts/lib/common.sh scripts/lib/kind.sh scripts/lib/kind-release.sh scripts/lib/manifest.sh scripts/lib/sha256.sh scripts/lib/stateful.sh scripts/lib/yq.sh
  scripts/ci/deploy-settings-lib.sh scripts/ci/edge-api-host-lib.sh scripts/ci/migration-job-lib.sh
  scripts/ci/secrets-files-lib.sh
"
# Owned scripts that are not held to a rule, each with the reason ("path RULE reason"). The eight frozen infra/security scripts are
# never edited, so what they lack is named here and nowhere else.
EXEMPT=(
  "infra/security/check-ci-hardening.sh S03 frozen script; it collects every finding before it fails, so it runs without -e"
  "infra/security/check-ci-hardening.sh S02 frozen script; it names no exit codes"
  "infra/security/generate-vex.sh S02 frozen script; it names no exit codes"
  "infra/security/sbom-generate.sh S02 frozen script; it names no usage and no exit codes"
  "infra/security/sbom-generate.sh S10 frozen script; --help exits 2"
  "infra/security/scan-licenses.sh S02 frozen script; it names no usage and no exit codes"
  "infra/security/scan-licenses.sh S10 frozen script; --help exits 2"
  "infra/security/scan-vulnerabilities.sh S02 frozen script; it names no usage and no exit codes"
  "infra/security/scan-vulnerabilities.sh S10 frozen script; --help exits 2"
)

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  TESTS_DIR="${ROOT}/tests"
}

# -- helpers ------------------------------------------------------------------------------------------------------------------

# mode_of FILE: the git mode (100755 or 100644) when git tracks the file, else what the file system says.
mode_of() {
  local m
  m="$(git -C "$(dirname "$1")" ls-files -s -- "$(basename "$1")" 2>/dev/null | cut -d' ' -f1)"
  if [ -n "${m}" ]; then printf '%s' "${m}"; elif [ -x "$1" ]; then printf 100755; else printf 100644; fi
}

# code_lines FILE: "N:text" for each command line (a continued line is joined; comments, blank lines and heredoc bodies are left out).
code_lines() {
  awk -v q="'" '
    hd != "" { l = $0; sub(/^[ \t]+/, "", l); if (l == hd) hd = ""; next }
    cont == "" && $0 ~ /^[ \t]*(#|$)/ { next }
    { if (cont == "") start = NR; line = $0; cont = ""
      if (line ~ /\\$/) { sub(/\\$/, "", line); acc = acc line; cont = 1; next }
      acc = acc line
      print start ":" acc
      if (match(acc, /<<-?[ \t]*["\047]?[A-Za-z_][A-Za-z_0-9]*/)) {
        d = substr(acc, RSTART, RLENGTH); sub(/^<<-?[ \t]*["\047]?/, "", d); hd = d }
      acc = "" }' "$1"
}

# present LIST: the listed files that exist in this tree, one per line (an adopter may have deleted one).
present() {
  local f
  for f in ${1}; do [ -f "${ROOT}/${f}" ] && printf '%s\n' "${ROOT}/${f}"; done
  return 0
}

# without_exempt RULE FILE...: the files that are not exempt from RULE.
without_exempt() {
  local rule="$1" f e skip
  shift
  for f in "$@"; do
    skip=""
    for e in "${EXEMPT[@]}"; do
      [[ "${e}" == "${f#"${ROOT}"/} ${rule} "* ]] && skip=1
    done
    [ -n "${skip}" ] || printf '%s\n' "${f}"
  done
}

# -- the rules: each takes files and prints "path:line: what is wrong" --------------------------------------------------------

# S01: a script that is run starts with #!/usr/bin/env bash and is executable in git.
rule_s01() {
  local f
  for f in "$@"; do
    [ "$(head -n 1 "${f}")" = '#!/usr/bin/env bash' ] || echo "${f#"${ROOT}"/}:1: the first line is not #!/usr/bin/env bash"
    [ "$(mode_of "${f}")" = 100755 ] || echo "${f#"${ROOT}"/}:1: a script that is run must be executable in git"
  done
}
# S01 for a sourced library: not executable, and its header says that it is sourced.
rule_s01_lib() {
  local f
  for f in "$@"; do
    [ "$(mode_of "${f}")" = 100644 ] || echo "${f#"${ROOT}"/}:1: a sourced library must not be executable"
    head -n 15 "${f}" | grep -qiE '^#.*(\bsourced\b|source me)' || echo "${f#"${ROOT}"/}:1: the header must say that the library is sourced"
  done
}

# S03: set -Eeuo pipefail is the first command (after the guard that re-runs a script under bash), or a "standard S03" comment gives the reason.
rule_s03() {
  local f cl before
  for f in "$@"; do
    grep -qE '# standard S03: [^[:space:]]+[[:space:]]+[^[:space:]]+' "${f}" && continue
    cl="$(code_lines "${f}")"
    before="$(awk -F: '$2 ~ /^set / { exit } { print }' <<<"${cl}" | grep -vE 'BASH_VERSION|exec bash "\$0"|^[0-9]+:fi$' || true)"
    if [ -n "${before}" ]; then
      echo "${f#"${ROOT}"/}:${before%%:*}: a command comes before set -Eeuo pipefail"
    elif ! grep -qE '^[0-9]+:set -Eeuo pipefail' <<<"${cl}"; then
      echo "${f#"${ROOT}"/}:1: no set -Eeuo pipefail"
    fi
  done
}

# S12: no getopt call (getopts, the builtin, is fine).
rule_s12() {
  local f
  for f in "$@"; do
    code_lines "${f}" | grep -E '(^|[^A-Za-z_./-])getopt([[:space:]]|$)' | sed -E "s#^([0-9]+):.*#${f#"${ROOT}"/}:\1: getopt is not portable; use getopts or a while/case loop#"
  done
}

# S40: every source line names a library file, never an env file.
rule_s40() {
  local f
  for f in "$@"; do
    code_lines "${f}" | grep -E '^[0-9]+:[[:space:]]*(source|\.)[[:space:]]+(["$/]|\.\.?/|[A-Za-z_-]+/)' | grep -vE '[A-Za-z0-9_-]+\.sh"?[[:space:]]*(#.*)?$' |
      sed -E "s#^([0-9]+):.*#${f#"${ROOT}"/}:\1: a source line must name a library .sh file#"
    code_lines "${f}" | grep -E '^[0-9]+:[[:space:]]*(source|\.)[[:space:]].*\.env' |
      sed -E "s#^([0-9]+):.*#${f#"${ROOT}"/}:\1: an env file is read as data, never sourced#"
  done
}

# S54: every curl call that runs has --max-time, or --connect-timeout with --speed-time where the download is too big for one limit
# (an options array that holds the limits counts).
rule_s54() {
  local f arr cl
  for f in "$@"; do
    arr=""
    cl="$(code_lines "${f}")"
    grep -qE '=\(.*--max-time' <<<"${cl}" && arr=1
    grep -E '(^[0-9]+:|[;&|(`]|\$\(|\b(run|retry|command|exec|sudo|timeout [0-9a-z]+)[[:space:]]+)[[:space:]]*curl[[:space:]]' <<<"${cl}" |
      grep -vE '^[0-9]+:[[:space:]]*(echo|printf|log_[a-z]+|die|warn|fail|ok|cat)[[:space:]]' | grep -v -- '--max-time' | grep -vE -- '--connect-timeout.*--speed-time|--speed-time.*--connect-timeout' |
      { if [ -n "${arr}" ]; then grep -vE '\[@\]' || true; else cat; fi; } |
      sed -E "s#^([0-9]+):.*#${f#"${ROOT}"/}:\1: a curl call needs --max-time#"
  done
}

# S82: every script is named by a bats or pytest file under TESTS_DIR.
rule_s82() {
  local f
  for f in "$@"; do
    grep -rqF --include='*.bats' --include='*.py' -- "$(basename "${f}")" "${TESTS_DIR}" || echo "${f#"${ROOT}"/}:1: no bats or pytest file names this script"
  done
}

# S91: a deviation comment names the rule and gives a reason on the same line.
rule_s91() {
  local f
  for f in "$@"; do
    grep -nE '# standard S' "${f}" | grep -vE '# standard S[0-9]{2}: [^[:space:]]+[[:space:]]+[^[:space:]]+' |
      sed -E "s#^([0-9]+):.*#${f#"${ROOT}"/}:\1: a deviation comment needs a rule id and a reason on the same line#"
  done
}

# S80: every upper-case variable a script reads is assigned in that file, or declared there with : "${NAME?set by ...}". shellcheck's
# own messages go to the output too, so a missing or failing shellcheck is a fault and not a pass.
rule_s80() {
  printf '%s\0' "$@" | xargs -0 -r -n 8 -P 4 shellcheck -f gcc -i SC2154 -o check-unassigned-uppercase 2>&1 |
    sed -E "s|^${ROOT}/||; s/:[0-9]+: [a-z]+: ([A-Za-z0-9_]+) is referenced but not assigned.*/: \1 is read but never assigned: assign it, or declare it with : \"\${\1?set by ...}\"/"
  return 0
}

# S92: a library does not share its file name with a script in the folder of a script that sources it.
rule_s92() {
  local f line target dir
  for f in "$@"; do
    while IFS= read -r line; do
      target="$(sed -E 's/.*[/"]([A-Za-z0-9_.-]+\.sh)"?[[:space:]]*(#.*)?$/\1/' <<<"${line#*:}")"
      dir="$(dirname "${f}")"
      [ -e "${dir}/${target}" ] && [ "$(mode_of "${dir}/${target}")" = 100755 ] && echo "${f#"${ROOT}"/}:${line%%:*}: ${target} is also a script in ${dir#"${ROOT}"/}; the library needs another name"
    done < <(code_lines "${f}" | grep -E '^[0-9]+:[[:space:]]*(source|\.)[[:space:]]')
  done
  return 0
}

# sandbox: a PATH with the system tools every machine has (coreutils, bash, sed, grep, awk) and none of the template's tools, and a HOME
# in a temp folder. Sets SBOX_BIN and SBOX_HOME.
sandbox() {
  local t
  SBOX_BIN="${BATS_TEST_TMPDIR}/sandbox-bin"
  SBOX_HOME="${BATS_TEST_TMPDIR}/sandbox-home"
  mkdir -p "${SBOX_BIN}" "${SBOX_HOME}"
  for t in seq expr tac comm paste fold nproc bash env cat date dirname basename readlink realpath mkdir rm mktemp tr head tail cut wc sort uniq printf id uname ls ln chmod cp mv touch tee tty true false sleep stat timeout sed grep awk; do
    [ -e "${SBOX_BIN}/${t}" ] || ln -s "$(command -v "${t}")" "${SBOX_BIN}/${t}" 2>/dev/null || true
  done
}

# help_run FILE: runs FILE --help in the sandbox; sets HELP_OUT (stdout and stderr) and HELP_RC.
help_run() {
  sandbox
  HELP_OUT="$(cd "${SBOX_HOME}" && env -i HOME="${SBOX_HOME}" PATH="${SBOX_BIN}" LC_ALL=C timeout 20 "${SBOX_BIN}/bash" "$1" --help 2>&1 </dev/null)" && HELP_RC=0 || HELP_RC=$?
}

# S02: a script people run names Usage and Exit codes in its whole leading comment block (up to the first command) or in what --help prints.
rule_s02() {
  local f hdr
  for f in "$@"; do
    hdr="$(awk 'NR > 1 && /^[ \t]*[^# \t]/ { exit } /^#/' "${f}")"
    if grep -qE -- '--help|-h\)|-h\|' "${f}"; then
      help_run "${f}"
      [ "${HELP_RC}" -eq 0 ] && hdr+=$'\n'"${HELP_OUT}"
    fi
    grep -qiE 'usage' <<<"${hdr}" || echo "${f#"${ROOT}"/}:1: S02: neither the header nor --help names Usage"
    grep -qiE 'exit (codes?|status)' <<<"${hdr}" || echo "${f#"${ROOT}"/}:1: S02: neither the header nor --help names Exit codes"
  done
}

# S10: --help exits 0 and calls no tool (a PATH with the system tools only, HOME in a temp folder).
rule_s10() {
  local f
  for f in "$@"; do
    if ! grep -qE -- '--help|-h\)|-h\|' "${f}"; then
      echo "${f#"${ROOT}"/}:1: S10: the script has no --help"
      continue
    fi
    help_run "${f}"
    [ "${HELP_RC}" -eq 0 ] || echo "${f#"${ROOT}"/}:1: S10: --help exits ${HELP_RC}, not 0: $(head -n 1 <<<"${HELP_OUT}")"
    [[ "${HELP_OUT}" != *"command not found"* ]] || echo "${f#"${ROOT}"/}:1: S10: --help calls a tool: $(grep -m1 'command not found' <<<"${HELP_OUT}")"
    ! grep -qE '^ *set -' <<<"${HELP_OUT}" || echo "${f#"${ROOT}"/}:1: S10: the --help text holds a set - line"
  done
}

# S95: a script with kubectl or helm reads names --verbose in its help, and every read goes through run_read or carries a
# "# S95: reason" comment (on its line or the line above). The rule looks at each kubectl or helm on a line: one that stands
# where a command stands (after ; & | $( <( ` then do run timeout ...) is a command; one inside a message text is not.
S95_VERBS='get|describe|logs|config|auth|version|api-resources|wait|status|history|list|template|show'
S95_RE='(^|[^[:alnum:]_./-])(kubectl|helm)[[:space:]]+([^[:space:];|&)]+[[:space:]]+)*('"${S95_VERBS}"')([[:space:]]|$)'
S95_CMDWORD='(^|[^[:alnum:]_])command$'
S95_BEHIND='(^|[[:space:];&|(])(run_read|\$\{rr\})([[:space:]]+timeout([[:space:]]+-[^[:space:]]+)*[[:space:]]+[^[:space:]]+)?$'
S95_AFTER_OP='(;|&|\||\{|!|`|\$\(|<\(|>\()$'
S95_AFTER_KW='(^|[[:space:]])(then|do|else|elif|if|while|until|run|exec)$'
S95_AFTER_TIMEOUT='(^|[[:space:];&|(])timeout([[:space:]]+-[^[:space:]]+)*[[:space:]]+[^[:space:]]+$'
# s95_bare TEXT: succeeds when TEXT holds a kubectl or helm read that is not behind run_read.
s95_bare() {
  local t="$1" off=0 rest="$1" m before pre p q
  while [[ "${rest}" =~ ${S95_RE} ]]; do
    m="${BASH_REMATCH[0]}"
    before="${rest%%"${m}"*}"
    pre="${t:0:off}${before}${BASH_REMATCH[1]}"
    off=$((off + ${#before} + ${#BASH_REMATCH[1]} + ${#BASH_REMATCH[2]}))
    rest="${t:off}"
    p="${pre%"${pre##*[![:space:]]}"}"
    if [[ "${p}" =~ ${S95_CMDWORD} ]]; then
      p="${p%command}"
      p="${p%"${p##*[![:space:]]}"}"
    fi
    [[ "${p}" =~ ${S95_BEHIND} ]] && continue # run_read, also run_read timeout [opts] N
    # inside an open "..." after a plain ; & | : message text, not a command
    q="${pre//\\\"/}"
    q="${q//[^\"]/}"
    if ((${#q} % 2 == 1)) && [[ "${p}" =~ [\;\&\|\{\!]$ ]]; then continue; fi
    # where a command stands: bare
    if [ -z "${p}" ] || [[ "${p}" =~ ${S95_AFTER_OP} ]] || [[ "${p}" == "(" ]] ||
      [[ "${p}" =~ ${S95_AFTER_KW} ]] || [[ "${p}" =~ ${S95_AFTER_TIMEOUT} ]]; then
      return 0
    fi
  done
  return 1
}
rule_s95() {
  local f line n text
  for f in "$@"; do
    [[ "${f}" == *-lib.sh ]] || grep -qE -- '-v, --verbose' "${f}" || echo "${f#"${ROOT}"/}:1: the help does not name -v, --verbose"
    while IFS= read -r line; do
      n="${line%%:*}"
      text="${line#*:}"
      [[ "${text}" != *'# S95:'* ]] || continue
      text="$(sed -E 's/[[:space:]]+#[[:space:]].*$//' <<<"${text}")"
      s95_bare "${text}" || continue
      if [ "${n}" -gt 1 ] && sed -n "$((n - 1))p" "${f}" | grep -q '# S95:'; then continue; fi
      echo "${f#"${ROOT}"/}:${n}: a kubectl or helm read goes through run_read, or carries a '# S95: reason' comment"
    done < <(code_lines "${f}")
  done
}
rule_s96() {
  # wait as a command, with nothing, a redirection or the next command after it
  local f line call='^[0-9]+:(.*([;&|(][[:space:]]*|[{][[:space:]]+|[[:space:]](then|do|else|!)[[:space:]]+))?[[:space:]]*wait[[:space:]]*($|[0-9]?>|[;&|}#])'
  for f in "$@"; do
    while IFS= read -r line; do
      echo "${f#"${ROOT}"/}:${line%%:*}: a wait without a pid can spin forever after a signal: name the processes (wait \"\${pids[@]}\")"
    done < <(code_lines "${f}" | grep -E "${call}")
  done
}

# -- the tests ----------------------------------------------------------------------------------------------------------------

# run_rule RULE LIST: the rule over the present, not exempt files of LIST.
run_rule() {
  local rule="$1" list="$2" files
  mapfile -t files < <(present "${list}")
  mapfile -t files < <(without_exempt "${rule%%_*}" "${files[@]}")
  "rule_${rule,,}" "${files[@]}"
}

@test "every owned script follows the standard (one line per fault)" {
  local out="" r files f s80=""
  for r in S01 S02 S03 S10 S12 S40 S54 S82 S91 S92 S96; do
    out+="$(run_rule "${r}" "${OWNED_RUN}")"$'\n'
  done
  for r in S01_lib S12 S40 S54 S82 S91 S96; do
    out+="$(run_rule "${r}" "${OWNED_LIB}")"$'\n'
  done
  out+="$(run_rule S95 "${OWNED_READS}")"$'\n'
  # the frozen scripts directly under infra/security keep their content (AGENTS.md, rule 6)
  for f in ${OWNED_RUN} ${OWNED_LIB} ${OWNED_CHART}; do [[ "${f}" =~ ^infra/security/[^/]+$ ]] || s80+="${f} "; done
  out+="$(run_rule S80 "${s80}")"$'\n'
  out="$(grep . <<<"${out}" || true)"
  [ -z "${out}" ] || {
    printf '%s\n' "${out}"
    false
  }
  mapfile -t files < <(present "${OWNED_RUN} ${OWNED_LIB}")
  echo "# deviations: $(cat "${files[@]}" | grep -cE '# standard S[0-9]{2}:' || true)" >&3
}

# In a template tree (not an adopted copy) a script under scripts or infra that no list names is a fault: add it to a list above.
@test "the template names every script it tracks under scripts and infra" {
  local f missing=""
  { [[ ! -e "${ROOT}/.template-version" ]] && grep -qx "name: your-""service-name" "${ROOT}/project.yaml"; } ||
    skip "an adopted copy: its own scripts are outside the lists"
  git -C "${ROOT}" rev-parse --git-dir >/dev/null 2>&1 || skip "no git history to list the tracked scripts from"
  while IFS= read -r f; do
    [[ " ${OWNED_RUN} ${OWNED_LIB} " == *[[:space:]]"${f}"[[:space:]]* ]] || missing+="${f}: not in OWNED_RUN or OWNED_LIB of tests/scripts/shell-standard.bats"$'\n'
  done < <(git -C "${ROOT}" ls-files -- 'scripts/*.sh' 'infra/*.sh')
  [ -z "${missing}" ] || {
    printf '%s' "${missing}"
    false
  }
}

# bad_good RULE BADFILE GOODFILE...: the rule prints a line for the bad file and nothing for the good ones.
bad_good() {
  local rule="$1" bad="$2" f
  shift 2
  [ -n "$("rule_${rule,,}" "${bad}")" ] || {
    echo "${rule}: the bad fixture ${bad##*/} is not caught"
    false
  }
  for f in "$@"; do
    [ -z "$("rule_${rule,,}" "${f}")" ] || {
      echo "${rule}: the good fixture ${f##*/} is flagged: $("rule_${rule,,}" "${f}")"
      false
    }
  done
}

@test "every rule fails on a bad fixture and passes a good one" {
  local d="${BATS_TEST_TMPDIR}/fx"
  mkdir -p "${d}/lib" "${d}/t"
  # shellcheck disable=SC2030 # the rules read ROOT and TESTS_DIR; this test points them at the fixtures
  ROOT="${d}" TESTS_DIR="${d}/t"
  # S01
  printf '#!/bin/sh\n' >"${d}/s01-bad.sh"
  printf '#!/usr/bin/env bash\n' >"${d}/s01-good.sh"
  chmod +x "${d}/s01-good.sh"
  bad_good S01 "${d}/s01-bad.sh" "${d}/s01-good.sh"
  printf '# a library\n' >"${d}/lib/s01-bad.sh"
  printf '# Sourced by the scripts; never run.\n' >"${d}/lib/s01-good.sh"
  bad_good S01_lib "${d}/lib/s01-bad.sh" "${d}/lib/s01-good.sh"
  chmod +x "${d}/lib/s01-good.sh"
  [ -n "$(rule_s01_lib "${d}/lib/s01-good.sh")" ]
  # S03
  printf '#!/usr/bin/env bash\nset -euo pipefail\n' >"${d}/s03-bad.sh"
  printf '#!/usr/bin/env bash\nset -Eeuo pipefail\n' >"${d}/s03-good.sh"
  printf '#!/usr/bin/env bash\n# standard S03: it collects every finding first\nset -uo pipefail\n' >"${d}/s03-good2.sh"
  bad_good S03 "${d}/s03-bad.sh" "${d}/s03-good.sh" "${d}/s03-good2.sh"
  # S12
  printf 'x=$(getopt -o a -- "$@")\n' >"${d}/s12-bad.sh"
  printf 'while getopts a o; do :; done\n# getopt is not used\n' >"${d}/s12-good.sh"
  bad_good S12 "${d}/s12-bad.sh" "${d}/s12-good.sh"
  # S40
  printf 'source "${HOME}/app.env"\n' >"${d}/s40-bad.sh"
  printf 'source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"\n' >"${d}/s40-good.sh"
  bad_good S40 "${d}/s40-bad.sh" "${d}/s40-good.sh"
  # S54
  printf 'curl -fsS "${u}"\n' >"${d}/s54-bad.sh"
  printf 'curl -fsS --max-time 5 "${u}"\n# curl http://x is only a comment\ncat <<EOS\ncurl "${u}" in help text\nEOS\n' >"${d}/s54-good.sh"
  printf 'opts=(--max-time 5)\ncurl "${opts[@]}" "${u}"\n' >"${d}/s54-good2.sh"
  bad_good S54 "${d}/s54-bad.sh" "${d}/s54-good.sh" "${d}/s54-good2.sh"
  # S82
  printf '#!/usr/bin/env bash\n' >"${d}/s82-bad.sh"
  printf '#!/usr/bin/env bash\n' >"${d}/s82-good.sh"
  printf 'run s82-good.sh\n' >"${d}/t/x.bats"
  bad_good S82 "${d}/s82-bad.sh" "${d}/s82-good.sh"
  # S91
  printf '# standard S03: \n' >"${d}/s91-bad.sh"
  printf '# standard S03: it runs without -e on purpose\n' >"${d}/s91-good.sh"
  bad_good S91 "${d}/s91-bad.sh" "${d}/s91-good.sh"
  # S92: a script named like the library the folder sources
  mkdir -p "${d}/f/lib"
  printf '#!/usr/bin/env bash\nsource "$(dirname "$0")/lib/redact.sh"\n' >"${d}/f/a.sh"
  printf '#!/usr/bin/env bash\n' >"${d}/f/redact.sh"
  chmod +x "${d}/f/redact.sh"
  mkdir -p "${d}/g/lib"
  printf '#!/usr/bin/env bash\nsource "$(dirname "$0")/lib/redact.sh"\n' >"${d}/g/a.sh"
  bad_good S92 "${d}/f/a.sh" "${d}/g/a.sh"
  # S95
  printf '# -v, --verbose  show reads\nkubectl -n ns get pod\n' >"${d}/s95-bad.sh"
  printf '# help\nx="$(run_read kubectl get pod)"\n' >"${d}/s95-bad2.sh"
  printf '# -v, --verbose  show reads\nx="$(kubectl get pod)"\n' >"${d}/s95-bad3.sh"
  printf '# -v, --verbose  show reads\nx="$(run_read kubectl get pod)"\n# S95: a dry run must not call\nrun kubectl get pod\nrun kubectl wait pod # S95: dry run\nlog_info "kubectl get pod"\n' >"${d}/s95-good.sh"
  bad_good S95 "${d}/s95-bad.sh" "${d}/s95-good.sh"
  [ -n "$(rule_s95 "${d}/s95-bad2.sh")" ]
  [ -n "$(rule_s95 "${d}/s95-bad3.sh")" ]
  # S95: each kubectl or helm on a line is looked at, not the whole line
  local i=0 bad
  for bad in \
    'run_read kubectl get a; kubectl get b' \
    'local out="$(kubectl get pod)"' \
    'printf "%s" "$(helm status rel)"' \
    'die "$(kubectl get pod)"' \
    'cat <(kubectl get pod)' \
    "kubectl -n ns \\" \
    'command kubectl get pod' \
    'timeout 5 kubectl get pod'; do
    i=$((i + 1))
    printf '# -v, --verbose  show reads\n%s\n' "${bad}" >"${d}/s95-line${i}.sh"
    [[ "${bad}" != *"ns \\" ]] || printf '  get pod\n' >>"${d}/s95-line${i}.sh"
    [ -n "$(rule_s95 "${d}/s95-line${i}.sh")" ] || {
      echo "S95 missed: ${bad}"
      false
    }
  done
  printf '# -v, --verbose  show reads\ndie "see kubectl get pod and helm status rel"\necho "(kubectl get pod)"\nfix="roll back (helm rollback r 1; helm history lists them)"\nx="$(run_read kubectl get a)" y="$(run_read timeout 5 helm status r)"\n' >"${d}/s95-good2.sh"
  [ -z "$(rule_s95 "${d}/s95-good2.sh")" ]
  # S02: usage and exit codes in a long leading block, or in what --help prints; neither is a fault
  printf '#!/usr/bin/env bash\n# does a thing\n' >"${d}/h-bad.sh"
  printf '#!/usr/bin/env bash\n# Usage: h-good.sh\n# Exit codes: 0 done\n' >"${d}/h-good.sh"
  {
    printf '#!/usr/bin/env bash\n'
    printf '# line\n%.0s' {1..70}
    printf '# Usage: h-long.sh\n# Exit codes: 0 done\nset -e\n'
  } >"${d}/h-long.sh"
  printf '#!/usr/bin/env bash\nset -e\nif [ "$1" = --help ]; then echo "Usage: h-help.sh; Exit codes: 0 done"; exit 0; fi\n' >"${d}/h-help.sh"
  printf '#!/usr/bin/env bash\nset -e\n# Usage: after the first command\n# Exit codes: 0\n' >"${d}/h-late.sh"
  bad_good S02 "${d}/h-bad.sh" "${d}/h-good.sh" "${d}/h-long.sh" "${d}/h-help.sh"
  [ -n "$(rule_s02 "${d}/h-late.sh")" ]
  # S80
  printf '#!/usr/bin/env bash\necho "${GIVEN_NAME}"\n' >"${d}/u-bad.sh"
  printf '#!/usr/bin/env bash\n: "${GIVEN_NAME?set by the caller}"\necho "${GIVEN_NAME}"\n' >"${d}/u-good.sh"
  bad_good S80 "${d}/u-bad.sh" "${d}/u-good.sh"
  [ "$(rule_s80 "${d}/u-bad.sh")" = 'u-bad.sh:2: GIVEN_NAME is read but never assigned: assign it, or declare it with : "${GIVEN_NAME?set by ...}"' ]
  [ -n "$(rule_s80 "${d}/missing.sh")" ] # a file shellcheck cannot read is a fault, not a pass
  # S10: one script with no --help, one that needs a tool, one that is fine, one that uses sed, grep and awk (on the sandbox PATH)
  printf '#!/usr/bin/env bash\necho hi\n' >"${d}/p-bad.sh"
  printf '#!/usr/bin/env bash\nkubectl version\nif [ "$1" = --help ]; then echo usage; fi\n' >"${d}/p-bad2.sh"
  printf '#!/usr/bin/env bash\nif [ "$1" = --help ]; then echo usage; exit 0; fi\n' >"${d}/p-good.sh"
  printf '#!/usr/bin/env bash\nif [ "$1" = --help ]; then sed -n 1p "$0" | grep . | awk 1; exit 0; fi\n' >"${d}/p-good2.sh"
  bad_good S10 "${d}/p-bad.sh" "${d}/p-good.sh" "${d}/p-good2.sh"
  [ -n "$(rule_s10 "${d}/p-bad2.sh")" ]
  # S10: a help text that runs on into the set -Eeuo line is a fault
  printf '#!/usr/bin/env bash\n# Usage: p\nset -Eeuo pipefail\nif [ "$1" = --help ]; then sed -n 2,3p "$0"; exit 0; fi\n' >"${d}/p-bad3.sh"
  [[ "$(rule_s10 "${d}/p-bad3.sh")" == *"set - line"* ]]
  # S96: each line of the bad fixture is a fault
  printf '%s\n' 'stop() { kill "${p}"; wait 2>/dev/null || true; }' '  wait' 'a && wait || true' '(wait; b)' 'if a; then wait; fi' >"${d}/s96.bad"
  [ "$(rule_s96 "${d}/s96.bad" | wc -l)" -eq 5 ]
  printf '%s\n' '#!/usr/bin/env bash' '# wait' 'wait "${pids[@]}" 2>/dev/null || true' 'wait -n' 'wait $!' 'wait_for x' 'log "please wait"' '  wait) cmd_wait ;;' '[[ ${wait} -le 3 ]] || wait=3' 'nap "${wait}"' >"${d}/s96.good"
  bad_good S96 "${d}/s96.bad" "${d}/s96.good"
}

# -- the skeleton: scripts/skeleton.sh, read by every rule above and run here against stubs ------------------------------------

skel_setup() {
  # shellcheck disable=SC2031 # each test is its own subshell and the one above changed ROOT only inside itself
  SK="${BATS_TEST_DIRNAME}/../../scripts/skeleton.sh"
  STUB_BIN="${BATS_TEST_TMPDIR}/stubs"
  mkdir -p "${STUB_BIN}" "${BATS_TEST_TMPDIR}/tmp"
  printf '#!/usr/bin/env bash\necho "curl $*" >>"%s/curl.log"\nwhile [ $# -gt 0 ]; do [ "$1" = --output ] && printf abcde >"$2"; shift; done\n' "${BATS_TEST_TMPDIR}" >"${STUB_BIN}/curl"
  chmod +x "${STUB_BIN}/curl"
  unset DRY_RUN LIB_ASSUME_YES LIB_BREAK_GLASS GITHUB_ACTIONS GITHUB_STEP_SUMMARY
  export PATH="${STUB_BIN}:${PATH}" TMPDIR="${BATS_TEST_TMPDIR}/tmp" HOME="${BATS_TEST_TMPDIR}" NO_COLOR=1
}

@test "skeleton: --help prints usage and exits 0 without a tool" {
  skel_setup
  run --separate-stderr "${SK}" --help
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"Usage: scripts/skeleton.sh"* ]]
  [ ! -e "${BATS_TEST_TMPDIR}/curl.log" ]
}

@test "skeleton: an unknown option prints usage on stderr and exits 2" {
  skel_setup
  run --separate-stderr "${SK}" --nope
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"Usage:"* ]]
}

@test "skeleton: --dry-run prints the fetch, runs no curl and leaves no temp folder" {
  skel_setup
  run --separate-stderr "${SK}" --dry-run --url https://example.test/x
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"curl --fail --silent --show-error --max-time 30 --connect-timeout 10"* ]]
  [ ! -e "${BATS_TEST_TMPDIR}/curl.log" ]
  [ -z "$(ls -A "${BATS_TEST_TMPDIR}/tmp")" ]
}

@test "skeleton: a real run with --yes fetches through curl with its limits and cleans up" {
  skel_setup
  run --separate-stderr "${SK}" --yes --url https://example.test/x
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"fetched 5 bytes"* ]]
  grep -q -- '--max-time 30 --connect-timeout 10' "${BATS_TEST_TMPDIR}/curl.log"
  [ -z "$(ls -A "${BATS_TEST_TMPDIR}/tmp")" ]
}

@test "skeleton: no terminal and no --yes declines with exit 2 and runs no curl" {
  command -v setsid >/dev/null || skip "setsid is missing"
  skel_setup
  run --separate-stderr setsid -w "${SK}" --url https://example.test/x </dev/null
  [ "${status}" -eq 2 ]
  [ ! -e "${BATS_TEST_TMPDIR}/curl.log" ]
}
