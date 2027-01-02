#!/usr/bin/env bash
# =============================================================================
# lib/common.sh — Shared runtime for the scripts/ operations toolkit
# =============================================================================
# Sourced (never executed) by every script in this directory. It provides one
# consistent surface for the things every operations script needs:
#
#   - Colour + emoji logging that degrades gracefully (no TTY / NO_COLOR / dumb)
#   - Framed banners and section dividers (the "UI/UX" of a CLI)
#   - Dry-run-aware command runners (run / run_sh)
#   - A *safe* .env parser (no `source` — arbitrary code is never executed)
#   - Secret masking, interactive confirmation, pre-flight command/cluster checks
#   - A cleanup registry (exit_hook_add; a script using it sets no EXIT/INT/TERM/HUP
#     trap itself), redaction (redact_add / redact_stream / run_redacted), an ERR
#     reporter that names the caller's line and the wrapper's argv; UTC line stamps
#     (HH:MM:SSZ); contracts in the comment above each
#   - confirm: 0 yes, 1 declined, 2 no terminal and no yes; answers from /dev/tty
#   - Output (S20-S28): ok / fail / warn_line (✓ ✗ ⚠, ASCII fallback, stderr, Actions
#     annotations), group_start / group_end, run_banner, step_begin / step_end + summary
#   - Guards (S30-S33): need_tool (127), need_env, need_file, need_secret_file, refuse_root (exit 2)
#   - Flags and locks (S11, S42, S46, S53): parse_common_flags, confirm_break_glass, run_lock, retry
#   - Namespace discovery from a built Kustomize overlay
#
# Design rules baked in here (and expected of every script that uses it):
#   - set -Eeuo pipefail + errtrace + an ERR trap that names the failing line
#   - every state-mutating external command goes through run()/run_sh()
#   - secrets are loaded into an associative array and are never printed whole
#   - destructive actions require --yes/-y or an interactive confirmation
#
# Usage in a script:
#   #!/usr/bin/env bash
#   set -Eeuo pipefail; set -o errtrace
#   source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
#   trap 'lib_err_trap "${BASH_SOURCE[0]##*}"' ERR
# =============================================================================

# bash 4 or newer, checked first and in syntax bash 3.2 (macOS's own) can parse. Exit 2, like a refused environment.
if [ "${BASH_VERSINFO:-0}" -lt 4 ]; then
  echo "${0##*/}: needs bash 4 or newer, this is ${BASH_VERSION:+bash }${BASH_VERSION:-a shell that is not bash} (on macOS: brew install bash, then run it with that bash)" >&2
  exit 2
fi

# Guard against double-sourcing (keeps re-source idempotent).
if [[ -n "${_LIB_SOURCED:-}" ]]; then
  # shellcheck disable=SC2317  # reachable on re-source (this is the idempotent-sourcing guard)
  return 0 2>/dev/null || true
fi
_LIB_SOURCED=1

# ---------------------------------------------------------------------------
# Colour resolution — honour NO_COLOR, a non-TTY stdout, and `dumb` terminals.
# ---------------------------------------------------------------------------
if [[ -n "${NO_COLOR:-}" || ! -t 1 || "${TERM:-dumb}" == "dumb" ]]; then
  _LIB_COLOR=0
else
  _LIB_COLOR=1
fi

if [[ "${_LIB_COLOR}" -eq 1 ]]; then
  C_RED="$(printf '\033[31m')"
  C_GREEN="$(printf '\033[32m')"
  C_YEL="$(printf '\033[33m')"
  C_BLU="$(printf '\033[34m')"
  C_MAG="$(printf '\033[35m')"
  C_CYN="$(printf '\033[36m')"
  C_DIM="$(printf '\033[2m')"
  C_BLD="$(printf '\033[1m')"
  C_RST="$(printf '\033[0m')"
else
  C_RED=""
  C_GREEN=""
  C_YEL=""
  C_BLU=""
  C_MAG=""
  C_CYN=""
  C_DIM=""
  C_BLD=""
  C_RST=""
fi

# Timestamps on log lines (compact HH:MM:SS). Disable with LIB_TS=0.
LIB_TS="${LIB_TS:-1}"

# ---------------------------------------------------------------------------
# Small primitives
# ---------------------------------------------------------------------------
lib_now() { date -u +%Y-%m-%dT%H:%M:%SZ; }
lib_clock() { date +%H:%M:%S; }

_lib_ts() {
  [[ "${LIB_TS}" == "0" ]] && return 0
  printf '%s%s%s ' "${C_DIM}" "$(date -u +%H:%M:%SZ)" "${C_RST}"
}

# ---------------------------------------------------------------------------
# Logging — emoji-prefixed, timestamped. Errors/warnings go to stderr so a
# consumer can pipe stdout and still see problems.
# ---------------------------------------------------------------------------
_LIB_REDACT_VALUES=() # registered secrets, longest first (redact_add)

# _lib_mask TEXT — sets _LM to TEXT with every registered value replaced. Nothing registered: no process.
_lib_mask() {
  _LM="$1"
  [[ ${#_LIB_REDACT_VALUES[@]} -eq 0 ]] || _LM="$(printf '%s' "$1" | redact_stream)"
}

log_step() {
  _lib_mask "$*"
  printf '%s%s▶  %s%s\n' "$(_lib_ts)" "${C_BLD}${C_CYN}" "${_LM}" "${C_RST}"
}
log_info() {
  _lib_mask "$*"
  printf '%s%sℹ  %s%s\n' "$(_lib_ts)" "${C_BLU}" "${_LM}" "${C_RST}"
}
log_meta() {
  _lib_mask "$*"
  printf '%s%s▸  %s%s\n' "$(_lib_ts)" "${C_DIM}" "${_LM}" "${C_RST}"
}
log_ok() {
  _lib_mask "$*"
  printf '%s%s✅ %s%s\n' "$(_lib_ts)" "${C_GREEN}" "${_LM}" "${C_RST}"
}
log_warn() {
  _lib_mask "$*"
  printf '%s%s⚠  %s%s\n' "$(_lib_ts)" "${C_YEL}" "${_LM}" "${C_RST}" >&2
}
log_err() {
  _lib_mask "$*"
  printf '%s%s❌ %s%s\n' "$(_lib_ts)" "${C_RED}" "${_LM}" "${C_RST}" >&2
}

# _lib_rc DEFAULT — prints LIB_EXIT when it is a whole number from 1 to 255, else DEFAULT. A refusal never
# exits 0, and a word or 256 is no exit code: the caller's own default stands.
_lib_rc() {
  local c="${LIB_EXIT:-$1}"
  if [[ "${c}" =~ ^[1-9][0-9]{0,2}$ ]] && ((c <= 255)); then printf '%s' "${c}"; else printf '%s' "$1"; fi
}

# die MSG — the message, then exit LIB_EXIT (default 1; a LIB_EXIT that is not 1 to 255 counts as 1).
die() {
  local _d_rc
  _d_rc="$(_lib_rc 1)"
  log_err "$*"
  exit "${_d_rc}"
}

# ERR-trap reporter (S50): names the script, the line and the failing command.
# The line is the first frame outside scripts/lib/*.sh (BASH_SOURCE/BASH_LINENO), so a
# failure inside a wrapper (run) names the caller's line, and the wrapper's argv is
# printed expanded and quoted, never its source text "$@". The command goes through
# redact_stream. Call it as: trap 'lib_err_trap "name" "${LINENO}" "${BASH_COMMAND}" "$?"' ERR
lib_err_trap() {
  local rc_now=$?
  local script="${1:-<script>}" line="${2:-?}" cmd="${3:-<unknown>}" rc="${4:-${rc_now}}"
  local i arg quoted
  if _lib_is_lib_file "${BASH_SOURCE[1]:-}"; then
    for ((i = 2; i < ${#BASH_SOURCE[@]}; i++)); do
      _lib_is_lib_file "${BASH_SOURCE[i]}" && continue
      line="${BASH_LINENO[i - 1]}"
      break
    done
  fi
  if [[ ("${cmd}" == '"$@"' || "${cmd}" == 'bash -c "$*"') && ${#_LIB_WRAP_ARGV[@]} -gt 0 ]]; then
    cmd=""
    for arg in "${_LIB_WRAP_ARGV[@]}"; do # redact each argument, then quote it
      if [[ ${#_LIB_REDACT_VALUES[@]} -gt 0 ]]; then arg="$(printf '%s' "${arg}" | redact_stream)"; fi
      printf -v quoted '%q' "${arg}"
      cmd+="${quoted//\\\*\\\*\\\*/***} "
    done
    cmd="${cmd% }"
  elif [[ ${#_LIB_REDACT_VALUES[@]} -gt 0 ]]; then
    cmd="$(printf '%s' "${cmd}" | redact_stream)"
  fi
  log_err "failed at ${script}:${line} (exit ${rc}): ${cmd}"
}

# _lib_is_lib_file FILE — true for a file recorded under this library's directory, in
# the same spelling bash recorded common.sh with when it was sourced (so it does not
# depend on the current directory, which a script may change).
_LIB_SRC_PREFIX="${BASH_SOURCE[0]%/*}/"
[[ "${BASH_SOURCE[0]}" == */* ]] || _LIB_SRC_PREFIX="./"
_lib_is_lib_file() {
  [[ -n "${1:-}" && "$1" == "${_LIB_SRC_PREFIX}"* ]]
}

# ---------------------------------------------------------------------------
# Objects of a render
# ---------------------------------------------------------------------------
# lib_pick_objects SOURCE KIND NAME [KIND NAME]...: of the `helm template` output on stdin, print the object of each
# KIND and NAME (a NAME that starts with * is an ending), in the order asked, under "# Source: SOURCE". The text of an
# object is not changed. Returns 1, and prints nothing, unless each is found exactly once.
lib_pick_objects() {
  awk -v src="$1" -v want="${*:2}" '
    function flush(    first, last, i, kind, name, meta, p, w) {
      first = 1; last = n
      while (first <= last && (line[first] == "" || line[first] ~ /^# Source: /)) first++
      while (last >= first && line[last] == "") last--
      for (i = first; i <= last; i++) {
        if (line[i] ~ /^kind: /) kind = substr(line[i], 7)
        if (line[i] ~ /^[^ #]/) meta = (line[i] == "metadata:")
        if (meta && name == "" && line[i] ~ /^  name: /) name = substr(line[i], 9)
      }
      gsub(/"/, "", name)
      for (p = 1; p < count; p += 2) {
        w = pair[p + 1]
        if (kind != pair[p]) continue
        if (w ~ /^\*/ ? substr(name, length(name) - length(w) + 2) != substr(w, 2) : name != w) continue
        found[p]++
        text[p] = "---\n# Source: " src "\n"
        for (i = first; i <= last; i++) text[p] = text[p] line[i] "\n"
        # Helm 4 keeps the blank lines after an object, and shows one more when it prints one template only.
        if (n > last) for (i = last; i <= n; i++) text[p] = text[p] "\n"
      }
      n = 0
    }
    BEGIN { count = split(want, pair, " ") }
    $0 == "---" { flush(); next }
    { line[++n] = $0 }
    END {
      flush()
      for (p = 1; p < count; p += 2)
        if (found[p] != 1) {
          printf "%d objects of kind %s named %s in the render, expected one\n", found[p], pair[p], pair[p + 1] > "/dev/stderr"
          exit 1
        }
      for (p = 1; p < count; p += 2) printf "%s", text[p]
    }
  '
}

# ---------------------------------------------------------------------------
# Banners & dividers — the visible face of the tool. A banner is printed once at
# the top; dividers separate phases. Width is fixed so output stays aligned in
# CI logs.
# ---------------------------------------------------------------------------
_LIB_WIDTH=60
lib_banner() {
  local title="$1" subtitle="${2:-}"
  local bar
  bar="$(printf '━%.0s' $(seq 1 "${_LIB_WIDTH}"))"
  printf '%s%s┏━ %s ' "${C_BLD}${C_MAG}" "${C_RST}" "${C_BLD}${title}${C_RST}"
  printf '%s%s\n' "${bar}" "${C_RST}"
  if [[ -n "${subtitle}" ]]; then
    printf '%s┃ %s%s\n' "${C_DIM}" "${subtitle}" "${C_RST}"
    printf '%s┗%s %s%s\n' "${C_MAG}" "${bar}" "$(lib_now)" "${C_RST}"
  else
    printf '%s┗%s%s\n' "${C_MAG}" "${bar}" "${C_RST}"
  fi
  echo
}

lib_sep() {
  local label="$1"
  local bar
  bar="$(printf '━%.0s' $(seq 1 "$((_LIB_WIDTH - ${#label} - 4))"))"
  printf '%s━━━ %s %s%s\n' "${C_CYN}" "${label}" "${bar}" "${C_RST}"
}

# ---------------------------------------------------------------------------
# Output and UI (S20-S28). Additive: the log_* helpers above are unchanged.
# All of these write for people on stderr (S20); stdout stays for data.
#
# _lib_ascii — true when glyphs fall back to ASCII (S21): LIB_ASCII=1, or the
# effective locale (LC_ALL, else LC_CTYPE, else LANG; empty counts as C) is not UTF-8.
# _lib_glyph KIND — the glyph for ok|fail|warn|cmd: ✓ ✗ ⚠ ▶, or ok x ! > in ASCII.
# _lib_oneline TEXT — sets REPLY to TEXT with CR dropped and each LF followed by two
# spaces, so no printed line can start with "::" (a workflow-command injection).
# _lib_display TEXT — sets REPLY to TEXT for people (S93): the repo root removed from
# paths, $HOME written ~, registered secrets masked (S40).
# _lib_annotate KIND MSG — under GITHUB_ACTIONS=true prints ::error:: / ::warning::
# with MSG escaped (% -> %25, CR -> %0D, LF -> %0A) so it cannot inject a command.
# ---------------------------------------------------------------------------
_lib_ascii() {
  local loc="${LC_ALL:-${LC_CTYPE:-${LANG:-}}}"
  [[ "${LIB_ASCII:-0}" == "1" ]] && return 0
  [[ "${loc,,}" == *utf-8* || "${loc,,}" == *utf8* ]] || return 0
  return 1
}

_lib_glyph() {
  if _lib_ascii; then
    case "$1" in ok) printf 'ok' ;; fail) printf 'x' ;; warn) printf '!' ;; *) printf '>' ;; esac
  else
    case "$1" in ok) printf '✓' ;; fail) printf '✗' ;; warn) printf '⚠' ;; *) printf '▶' ;; esac
  fi
}

_lib_oneline() {
  REPLY="${1//$'\r'/}"
  REPLY="${REPLY//$'\n'/$'\n'  }"
}

_lib_display() {
  local s="$1" tilde='~'
  [[ -z "${LIB_REPO_ROOT:-}" ]] || s="${s//"${LIB_REPO_ROOT}/"/}"
  if [[ -n "${HOME:-}" && "${HOME}" != "/" && "${s}" == *"${HOME}"* ]]; then
    # only at a boundary: the next character is not [A-Za-z0-9._-] (or the end), so /home/u2 and /home/u.bak stay
    local rest="${s}" out="" after
    while [[ "${rest}" == *"${HOME}"* ]]; do
      out+="${rest%%"${HOME}"*}"
      after="${rest#*"${HOME}"}"
      if [[ -z "${after}" || "${after:0:1}" != [A-Za-z0-9._-] ]]; then out+="${tilde}"; else out+="${HOME}"; fi
      rest="${after}"
    done
    s="${out}${rest}"
  fi
  if [[ ${#_LIB_REDACT_VALUES[@]} -gt 0 ]]; then s="$(printf '%s' "${s}" | redact_stream)"; fi
  REPLY="${s}"
}

_lib_annotate() {
  [[ "${GITHUB_ACTIONS:-}" == "true" ]] || return 0
  local m="$2"
  m="${m//'%'/%25}"
  m="${m//$'\r'/%0D}"
  m="${m//$'\n'/%0A}"
  printf '::%s::%s\n' "$1" "${m}" >&2
}

# ok MSG — "✓ MSG" in green, on stderr.
ok() {
  _lib_display "$*"
  _lib_oneline "${REPLY}"
  printf '%s%s%s %s%s\n' "$(_lib_ts)" "${C_GREEN}" "$(_lib_glyph ok)" "${REPLY}" "${C_RST}" >&2
}

# fail MSG — "✗ MSG" in red on stderr; under Actions also an ::error:: annotation.
# It only reports: it does not exit (use die for that). Say the fix in MSG (S28).
fail() {
  local m
  _lib_display "$*"
  m="${REPLY}"
  _lib_oneline "${m}"
  printf '%s%s%s %s%s\n' "$(_lib_ts)" "${C_RED}" "$(_lib_glyph fail)" "${REPLY}" "${C_RST}" >&2
  _lib_annotate error "${m}"
}

# warn_line MSG — "⚠ MSG" in yellow on stderr; under Actions also a ::warning:: annotation.
warn_line() {
  local m
  _lib_display "$*"
  m="${REPLY}"
  _lib_oneline "${m}"
  printf '%s%s%s %s%s\n' "$(_lib_ts)" "${C_YEL}" "$(_lib_glyph warn)" "${REPLY}" "${C_RST}" >&2
  _lib_annotate warning "${m}"
}

# group_start TITLE / group_end — a section. Under Actions: ::group::TITLE and
# ::endgroup:: (TITLE has CR/LF removed). Elsewhere: a plain "== TITLE ==" header, and
# group_end prints nothing.
group_start() {
  local t="${1:-}"
  t="${t//$'\r'/ }"
  t="${t//$'\n'/ }"
  if [[ "${GITHUB_ACTIONS:-}" == "true" ]]; then
    printf '::group::%s\n' "${t}" >&2
  else
    printf '%s== %s ==%s\n' "${C_BLD}${C_CYN}" "${t}" "${C_RST}" >&2
  fi
}
group_end() {
  [[ "${GITHUB_ACTIONS:-}" != "true" ]] || printf '::endgroup::\n' >&2
}

# ---------------------------------------------------------------------------
# run_banner (S24) — the run banner of a top-level mutating script, on stderr.
#   run_banner WHAT [TARGET [-- ARGV...]]   (put -- before ARGV; pass "$@" there)
# Names: what runs (WHAT); the target (environment, region, cluster or repo; TARGET);
# the git revision, "(dirty)" when the tree has changes; the UTC time (HH:MM:SSZ,
# omitted when LIB_TS=0); the command as run, "make TARGET → script ARGV" when
# LIB_MAKE_TARGET is set (ARGV quoted with %q, repo-relative, masked: S93, S40); the
# run id LIB_RUN_ID (made once, exported so child scripts share it).
# On a TTY it is a framed box of at most 60 columns; under Actions a ::group:: with
# the lines inside and ::endgroup::; otherwise plain lines. lib_banner is unchanged.
# ---------------------------------------------------------------------------
run_banner() {
  local what="${1:-${0##*/}}" target="" rev dirty cmd="" a q
  [[ $# -eq 0 ]] || shift
  if [[ $# -gt 0 && "$1" != "--" ]]; then
    target="$1"; shift
  fi
  [[ "${1:-}" != "--" ]] || shift
  rev="$(git -C "${LIB_REPO_ROOT}" rev-parse --short HEAD 2>/dev/null)" || rev="unknown"
  dirty="$(git -C "${LIB_REPO_ROOT}" status --porcelain 2>/dev/null)" || dirty=""
  [[ -z "${dirty}" ]] || rev="${rev} (dirty)"
  export LIB_RUN_ID="${LIB_RUN_ID:-$(date -u +%Y%m%dT%H%M%SZ)-$$}"
  for a in "$0" "$@"; do # mask the raw argument first (S40), then quote it
    if [[ ${#_LIB_REDACT_VALUES[@]} -gt 0 ]]; then a="$(printf '%s' "${a}" | redact_stream)"; fi
    printf -v q '%q' "${a}"
    cmd+="${q//\\\*\\\*\\\*/***} "
  done
  cmd="${cmd% }"
  [[ -z "${LIB_MAKE_TARGET:-}" ]] || cmd="make ${LIB_MAKE_TARGET} → ${cmd}"
  local -a lines=()
  _lib_display "${what}"
  local w="${REPLY}"
  [[ -z "${target}" ]] || {
    _lib_display "${target}"
    lines+=("target  ${REPLY}")
  }
  lines+=("rev     ${rev}")
  [[ "${LIB_TS}" == "0" ]] || lines+=("time    $(date -u +%H:%M:%SZ)")
  _lib_display "${cmd}"
  lines+=("command ${REPLY}")
  lines+=("run id  ${LIB_RUN_ID}")
  local l
  if [[ "${GITHUB_ACTIONS:-}" == "true" ]]; then
    printf '::group::%s\n' "${w//[$'\r\n']/ }" >&2
    for l in "${lines[@]}"; do
      _lib_oneline "${l}"
      printf '%s\n' "${REPLY}" >&2
    done
    printf '::endgroup::\n' >&2
  elif [[ -t 2 && "${TERM:-dumb}" != "dumb" ]]; then
    local tl="┏" bl="┗" v="┃" h="━" max=56
    if _lib_ascii; then
      tl="+"
      bl="+"
      v="|"
      h="-"
    fi
    _lib_oneline "${w}"
    w="${REPLY//$'\n'/ }" # a long title wraps like the lines (S24)
    printf '%s%s %s%s\n' "${C_MAG}${tl}${h}" "${C_BLD}" "${w:0:max}" "${C_RST}" >&2
    while [[ ${#w} -gt ${max} ]]; do
      w="${w:max}"
      printf '%s%s%s %s\n' "${C_MAG}" "${v}" "${C_RST}" "${w:0:max}" >&2
    done
    for l in "${lines[@]}"; do # a line longer than the box wraps; nothing is cut (S24)
      _lib_oneline "${l}"
      l="${REPLY//$'\n'/ }"
      while [[ ${#l} -gt ${max} ]]; do
        printf '%s%s%s %s\n' "${C_MAG}" "${v}" "${C_RST}" "${l:0:max}" >&2
        l="  ${l:max}"
      done
      printf '%s%s%s %s\n' "${C_MAG}" "${v}" "${C_RST}" "${l}" >&2
    done
    printf '%s%s%s\n' "${C_MAG}" "${bl}$(printf -- "${h}%.0s" $(seq 1 "$((_LIB_WIDTH - 1))"))" "${C_RST}" >&2
  else
    printf '%s\n' "${w}" >&2
    for l in "${lines[@]}"; do
      _lib_oneline "${l}"
      printf '  %s\n' "${REPLY}" >&2
    done
  fi
}

# ---------------------------------------------------------------------------
# Step table (S26). A script with steps calls
#   step_begin NAME     start timing a step (one at a time; a second begin dies)
#   step_end [RC]       close it with its exit code (default 0; non-zero = failed)
# and, at exit, the table prints on its own: the first step_begin registers
# `summary` through exit_hook_add (never a second EXIT trap, S51). `summary` may also
# be called by hand; it prints once. A step still open at exit counts as failed
# (the script stopped inside it).
#   summary — prints on stderr: each step's name, ✓/✗ (+ exit code) and duration
#   (whole seconds), then a closing line ✓/✗ with the total. Under Actions, when
#   $GITHUB_STEP_SUMMARY is set and writable, it appends the same as a markdown
#   table, once. Returns 0 (it reports, the script's own status stands). No steps:
#   prints nothing.
# ---------------------------------------------------------------------------
_LIB_STEP_NAMES=()
_LIB_STEP_RCS=()
_LIB_STEP_SECS=()
_LIB_STEP_OPEN=""
_LIB_STEP_T0=0
_LIB_STEP_ALL0=0
_LIB_SUMMARY_DONE=0

step_begin() {
  [[ -n "${1:-}" ]] || die "step_begin: a step name is required"
  [[ -z "${_LIB_STEP_OPEN}" ]] || die "step_begin: step '${_LIB_STEP_OPEN}' is still open (call step_end first)"
  [[ ${#_LIB_STEP_NAMES[@]} -gt 0 ]] || {
    _LIB_STEP_ALL0="${SECONDS}"
    exit_hook_add summary
  }
  _LIB_STEP_OPEN="$1"
  _LIB_STEP_T0="${SECONDS}"
}

step_end() {
  [[ -n "${_LIB_STEP_OPEN}" ]] || die "step_end: no step is open"
  _lib_step_record "${1:-0}"
}

_lib_step_record() {
  _LIB_STEP_NAMES+=("${_LIB_STEP_OPEN}")
  _LIB_STEP_RCS+=("$1")
  _LIB_STEP_SECS+=("$((SECONDS - _LIB_STEP_T0))")
  _LIB_STEP_OPEN=""
}

_lib_dur() { if [[ $1 -lt 60 ]]; then printf '%ss' "$1"; else printf '%sm%02ds' "$(($1 / 60))" "$(($1 % 60))"; fi; }

# summary [RC] — print the step table once; RC (default: the exit runner's code) is the script's exit
# status, and a non-zero one fails the closing line. A closed pipe on stderr is ignored while it prints, so
# the script's own exit status stays what it was.
summary() {
  local _sm_old
  _sm_old="$(trap -p PIPE)"
  trap '' PIPE
  _lib_summary "$@" || true
  if [[ -n "${_sm_old}" ]]; then eval "${_sm_old}"; else trap - PIPE; fi
  return 0
}

_lib_summary() {
  [[ "${_LIB_SUMMARY_DONE}" -eq 0 ]] || return 0
  _LIB_SUMMARY_DONE=1
  [[ -z "${_LIB_STEP_OPEN}" ]] || _lib_step_record "?"
  local n="${#_LIB_STEP_NAMES[@]}" i res failed=0 width=4 name md="" q
  [[ ${n} -gt 0 ]] || return 0
  local xrc="${1:-${_LIB_EXIT_RC:-0}}" # the argument, else set by the exit runner: a non-zero script status fails the table (S26)
  local -a shown=()
  for ((i = 0; i < n; i++)); do
    _lib_display "${_LIB_STEP_NAMES[i]}"
    _lib_oneline "${REPLY}"
    shown+=("${REPLY//$'\n'/ }")
    [[ ${#shown[i]} -le ${width} ]] || width="${#shown[i]}"
    [[ "${_LIB_STEP_RCS[i]}" == "0" ]] || failed=$((failed + 1))
  done
  [[ ${width} -le 40 ]] || width=40
  md=$'| step | result | time |\n| --- | --- | --- |\n'
  printf '%s%-*s  %s  %s%s\n' "${C_BLD}" "${width}" "step" "result" "time" "${C_RST}" >&2
  for ((i = 0; i < n; i++)); do
    if [[ "${_LIB_STEP_RCS[i]}" == "0" ]]; then res="$(_lib_glyph ok)"; else res="$(_lib_glyph fail) (exit ${_LIB_STEP_RCS[i]})"; fi
    printf '%-*s  %-12s  %s\n' "${width}" "${shown[i]:0:width}" "${res}" "$(_lib_dur "${_LIB_STEP_SECS[i]}")" >&2
    name="${shown[i]}"
    for q in \\ '|' '`' '<' '>'; do name="${name//"${q}"/\\${q}}"; done
    md+="| ${name} | ${res} | $(_lib_dur "${_LIB_STEP_SECS[i]}") |"$'\n'
  done
  local total=$((SECONDS - _LIB_STEP_ALL0))
  if [[ ${failed} -eq 0 && "${xrc}" == "0" ]]; then
    printf '%s%s %s step(s) in %s%s\n' "${C_GREEN}" "$(_lib_glyph ok)" "${n}" "$(_lib_dur "${total}")" "${C_RST}" >&2
  elif [[ "${xrc}" != "0" ]]; then
    printf '%s%s script exited %s (%s of %s step(s) failed), %s%s\n' "${C_RED}" "$(_lib_glyph fail)" "${xrc}" "${failed}" "${n}" "$(_lib_dur "${total}")" "${C_RST}" >&2
  else
    printf '%s%s %s of %s step(s) failed, %s%s\n' "${C_RED}" "$(_lib_glyph fail)" "${failed}" "${n}" "$(_lib_dur "${total}")" "${C_RST}" >&2
  fi
  if [[ "${GITHUB_ACTIONS:-}" == "true" && -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    { printf '%s\n' "${md}"; } 2>/dev/null >>"${GITHUB_STEP_SUMMARY}" || true
  fi
}

# ---------------------------------------------------------------------------
# Pre-flight checks
# ---------------------------------------------------------------------------
# Exit 127 when one is missing (the shell's "command not found"); LIB_EXIT overrides.
need_cmd() {
  local c
  local missing=()
  for c in "$@"; do
    command -v "${c}" >/dev/null 2>&1 || missing+=("${c}")
  done
  [[ ${#missing[@]} -eq 0 ]] && return 0
  log_err "missing required command(s): ${missing[*]}"
  echo "   hint: the pinned dev tools: make tools (or scripts/tools.sh install <name>); anything else: install it with your package manager" >&2
  exit "$(_lib_rc 127)"
}

# lib_oneline TEXT — TEXT on one line: whitespace runs (newlines too) become one space, capped at 300 characters plus "…".
lib_oneline() {
  local s="$*"
  s="$(printf '%s' "${s}" | tr -s '[:space:]' ' ')"
  s="${s# }"
  s="${s% }"
  if [[ ${#s} -gt 300 ]]; then s="${s:0:300}…"; fi
  printf '%s' "${s}"
}

# need_request_limit [--no-text] — the limit on each short kubectl call: DEPLOY_REQUEST_TIMEOUT_SECONDS,
# 30 when unset, else a positive whole number with no leading zero (the same pattern as retry). A bad
# value exits 2 (LIB_EXIT overrides). --no-text keeps the refused text out of the message.
need_request_limit() {
  DEPLOY_REQUEST_TIMEOUT_SECONDS="${DEPLOY_REQUEST_TIMEOUT_SECONDS-30}" # set but empty is refused
  [[ "${DEPLOY_REQUEST_TIMEOUT_SECONDS}" =~ ^[1-9][0-9]*$ ]] && return 0
  if [[ "${1:-}" == --no-text ]]; then
    fail "DEPLOY_REQUEST_TIMEOUT_SECONDS must be a positive whole number of seconds (no leading zero; the text given is not printed); unset it for the default 30"
  else
    fail "DEPLOY_REQUEST_TIMEOUT_SECONDS must be a positive whole number of seconds (no leading zero), not '${DEPLOY_REQUEST_TIMEOUT_SECONDS}'; unset it for the default 30"
  fi
  exit "$(_lib_rc 2)"
}

# refuse_arg ARG — refuse a command-line word (always exit 2). Only an option's name is
# printed, and only when it has the form of one (--name or -x, up to the first "="): any other text
# may be a value, or half of one.
refuse_arg() {
  local n="${1%%=*}"
  [[ "${n}" =~ ^(--[A-Za-z0-9-]+|-[A-Za-z])$ ]] || LIB_EXIT=2 die "unexpected argument (its text is not printed; try --help)"
  LIB_EXIT=2 die "unknown option '${n}' (try --help)"
}

# need_label NAME VALUE — VALUE must be a DNS-1123 label, which also keeps a comma from smuggling an
# extra --set key into helm. Always exit 2, naming NAME, never the text given.
need_label() {
  [[ "$2" =~ ^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$ ]] && return 0
  LIB_EXIT=2 die "$1 must be a DNS-1123 label (lowercase letters, digits and -, at most 63; the text given is not printed)"
}

# lib_refuse_old_env ENV — the third environment was renamed; its old name stops before anything runs.
lib_refuse_old_env() {
  [[ "${1:-}" != production ]] || LIB_EXIT=2 die "the environment production is now called prod: use prod (see wiki/upgrade-to-v5.md)"
}

# require_kube [KUBECTL-ARG...] — kubectl present AND a cluster reachable: one `get --raw /version` within the request limit,
# and the answer must be a Kubernetes version document. This script never repeats it (client-go itself repeats a
# request that gets a Retry-After). kubectl's own error and the answer are never printed (they hold the server's
# address). --request-timeout does not cover a kubeconfig sign-in plugin, so where `timeout` exists the call runs
# under it, ending at the limit plus 5 seconds (the plugin itself is left running until its own limit); without
# a `timeout` that takes --foreground (macOS without coreutils, BusyBox) a plugin that waits for a browser can hold
# the check longer. --foreground keeps Ctrl-C working. The input is closed: a context without
# credentials makes kubectl ask for a user name, and the limit does not cover that either.
require_kube() {
  need_cmd kubectl
  need_request_limit
  local out rc=0 guard=()
  # probed once: a timeout without --foreground (BusyBox) would end every call with an option error. 124 (the
  # probe itself timed out on a stalled machine) means the option is known; any other code drops the guard.
  local probe=0
  timeout --foreground -k 5 1 true >/dev/null 2>&1 || probe=$?
  [[ "${probe}" -eq 0 || "${probe}" -eq 124 ]] && guard=(timeout --foreground -k 5 "$((DEPLOY_REQUEST_TIMEOUT_SECONDS + 5))")
  out="$(run_read ${guard[@]+"${guard[@]}"} kubectl "$@" --request-timeout="${DEPLOY_REQUEST_TIMEOUT_SECONDS}s" get --raw /version 2>/dev/null </dev/null)" || rc=$?
  if [[ "${rc}" -ne 0 ]]; then
    die "the Kubernetes cluster did not answer within ${DEPLOY_REQUEST_TIMEOUT_SECONDS} seconds or refused the request (a sign-in that needs you also ends here); run kubectl get --raw /version to see why. Are credentials/context set?"
  fi
  if [[ "${out}" != *'"gitVersion"'* ]]; then
    die "the address answers but is no Kubernetes API (no gitVersion in the answer); run kubectl get --raw /version to see what answers. Is the right context set?"
  fi
}

# assert_non_root — docker/kubectl ops misbehave as root; refuse loudly.
assert_non_root() {
  [[ "$(id -u)" -ne 0 ]] || die "refusing to run as root (drop privileges or use a user account)"
}

# need_tool NAME... (S30) — every external tool must be on PATH. A ✗ line names ALL the
# missing ones and the fix (make tools), then exit 127. need_cmd above does the same with its own message.
need_tool() {
  local t missing=()
  for t in "$@"; do
    command -v "${t}" >/dev/null 2>&1 || missing+=("${t}")
  done
  [[ ${#missing[@]} -eq 0 ]] && return 0
  fail "missing tool(s): ${missing[*]}; run make tools"
  exit 127
}

# yq_show_cause FILE ERRFILE YQ-ARGS... — runs yq; its stdout and exit status pass through unchanged. yq's message goes
# to ERRFILE (a path in the caller's work folder, so an interrupt leaves nothing behind). When yq fails and FILE exists,
# the message is shown as one warning line (the cause was discarded before).
yq_show_cause() {
  local f="$1" err="$2" rc=0 out; shift 2
  out="$(yq "$@" 2>"${err}")" || rc=$?
  if [ "${rc}" -ne 0 ] && [ -e "${f}" ]; then log_warn "yq failed on ${f}: $(lib_oneline "$(cat "${err}")")"; fi
  printf '%s' "${out}"
  return "${rc}"
}

# need_env KEY... (S31) — every KEY must be a set, non-empty environment variable. One ✗
# line names ALL the missing ones (never a value, S40), then exit 2. A KEY that is not a
# valid variable name is misuse: exit 2 too.
need_env() { # locals are _ne_*: a local named like a KEY would shadow the lookup
  local _ne_key _ne_missing=()
  for _ne_key in "$@"; do
    if [[ ! "${_ne_key}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
      fail "need_env: '${_ne_key}' is not a variable name; pass names like MY_TOKEN"
      exit 2
    fi
    [[ -n "${!_ne_key:-}" ]] || _ne_missing+=("${_ne_key}")
  done
  [[ ${#_ne_missing[@]} -eq 0 ]] && return 0
  fail "missing required variable(s): ${_ne_missing[*]}; set them in the environment"
  exit 2
}

# need_file PATH... (S31) — every PATH must be an existing, readable, regular file (a
# symlink to one is fine). One ✗ line per problem, with the path repo-relative (S93), and
# the fix; exit 2 after checking them all.
need_file() {
  local f q bad=0
  for f in "$@"; do
    _lib_qpath "${f}"
    q="${REPLY}"
    if [[ ! -e "${f}" ]]; then
      fail "file not found: ${f}; check the path"
      bad=1
    elif [[ ! -f "${f}" ]]; then
      fail "not a regular file: ${f}; pass a file, not a directory or device"
      bad=1
    elif [[ ! -r "${f}" ]]; then
      fail "file not readable: ${f}; run chmod u+r ${q}"
      bad=1
    fi
  done
  [[ ${bad} -eq 0 ]] || exit 2
}

# _lib_qpath PATH — sets REPLY to PATH as a shell word for a fix text (S28): shown the way
# people see it first (_lib_display: repo-relative or ~/, masked, S93), then %q-quoted, so a
# HOME with a space still matches; a leading ~/ stays unquoted so the shell expands it.
_lib_qpath() {
  local tilde='~'
  _lib_display "$1"
  if [[ "${REPLY}" == "${tilde}" ]]; then
    : # the home directory itself: a bare ~ stays ~ (%q would escape it to \~)
  elif [[ "${REPLY}" == "${tilde}/"* ]]; then
    printf -v REPLY '%s/%q' "${tilde}" "${REPLY#"${tilde}/"}"
  else
    printf -v REPLY '%q' "${REPLY}"
  fi
}

# _lib_stat_om PATH — sets REPLY to "UID OCTALMODE" from ONE stat call (owner and mode
# cannot differ between two calls). GNU `stat -c '%u %a'`; else BSD/macOS
# `stat -f '%u %Mp%Lp'` (M: setuid/setgid/sticky digit, L: rwx digits). Returns 1 if both fail.
_lib_stat_om() {
  REPLY="$(stat -c '%u %a' -- "$1" 2>/dev/null)" || REPLY="$(stat -f '%u %Mp%Lp' -- "$1" 2>/dev/null)" || return 1
}

# need_secret_file PATH... (S32) — every PATH holds a secret: it must exist, be a regular
# file (not a symlink), be owned by the current user, and be mode 600 or stricter (no
# group/other bits, no execute, no setuid/setgid/sticky). Its parent directory (resolved
# physically) must be owned by you or root and not world-writable unless sticky; a
# group-writable one only draws a ⚠ (chmod g-w DIR), because umask 002 (Debian/Ubuntu
# user-private groups) makes checkouts and home subdirectories 775 and a refusal would
# break ordinary local runs.
# One ✗ line per problem naming the fix, all paths checked, then exit 2. It never reads or
# prints the content. Limits: the check and the later use of the file are two steps, and
# shell cannot make them one (a race stays possible); macOS ACLs (chmod +a) do not show
# in the mode bits, so a file can pass and still be shared. Only the immediate parent is
# checked: an ancestor that others can write (no sticky bit) still allows a later swap.
# Ownership is read from ${EUID}, not `id -u`. An exported EUID survives `sudo -E` in bash
# (the variable is read-only only when the shell sets it), so the check then compares with the
# exported value; this is recorded here, with no change of behaviour.
need_secret_file() {
  local f q dir bad=0 uid mode
  [[ $# -gt 0 ]] || {
    fail "need_secret_file: a path is required"; exit 2
  }
  for f in "$@"; do
    _lib_qpath "${f}"
    q="${REPLY}"
    if [[ -z "${f}" ]]; then
      fail "need_secret_file: an empty path; pass the secret file's path"
      bad=1; continue
    elif [[ -L "${f}" ]]; then
      fail "secret file is a symlink: ${f}; use the real file"
      bad=1; continue
    elif [[ ! -e "${f}" ]]; then
      fail "secret file not found: ${f}; create it (mode 600)"
      bad=1; continue
    elif [[ ! -f "${f}" ]]; then
      fail "secret file is not a regular file: ${f}; pass the file, not a directory or device"
      bad=1; continue
    fi
    if ! _lib_stat_om "${f}"; then
      fail "cannot read the owner and mode of ${f}; check that stat works"
      bad=1; continue
    fi
    read -r uid mode <<<"${REPLY}"
    if [[ "${uid}" != "${EUID}" ]]; then
      fail "secret file is not owned by you: ${f}; run chown to your user on ${q}"
      bad=1
    fi
    if (((8#${mode} & 8#7177) != 0)); then
      fail "secret file mode is ${mode}, want 600 or stricter: ${f}; run chmod 600 ${q}"
      bad=1
    fi
    dir="$(CDPATH='' cd -P -- "$(dirname -- "${f}")" 2>/dev/null && pwd -P)" || dir=""
    if [[ -z "${dir}" ]] || ! _lib_stat_om "${dir}"; then
      fail "cannot read the directory of ${f}; check that it exists"
      bad=1; continue
    fi
    read -r uid mode <<<"${REPLY}"
    _lib_qpath "${dir}"
    q="${REPLY}"
    if [[ "${uid}" != "${EUID}" && "${uid}" != "0" ]]; then
      fail "directory of the secret file is owned by someone else: ${dir}; move the file to your own directory"
      bad=1
    elif (((8#${mode} & 8#002) != 0 && (8#${mode} & 8#1000) == 0)); then
      fail "directory of the secret file is writable by everyone (mode ${mode}): ${dir}; run chmod o-w ${q}"
      bad=1
    elif (((8#${mode} & 8#020) != 0 && (8#${mode} & 8#1000) == 0)); then
      warn_line "directory of the secret file is group-writable (mode ${mode}): ${dir}; run chmod g-w ${q}"
    fi
  done
  [[ ${bad} -eq 0 ]] || exit 2
}

# refuse_root (S33) — for scripts that touch machines, clusters or cloud accounts: exit 2
# (refusal) with a ✗ line when the user is root. The standard allows no override. Call it
# from a script, never at library load (CI checkers may run as root). The user id comes
# from `id -u`, like assert_non_root, which keeps its legacy exit 1 and ❌ message.
refuse_root() {
  [[ "$(id -u)" -ne 0 ]] && return 0
  fail "refusing to run as root; use a user account"
  exit 2
}

# ---------------------------------------------------------------------------
# Dry-run-aware command runners. Every mutating command is wrapped so
# `--dry-run` prints the exact argv/snippet and executes nothing.
# ---------------------------------------------------------------------------
_LIB_WRAP_ARGV=()
run() {
  if [[ "${DRY_RUN:-false}" == "true" ]]; then
    _lib_mask "$*"
    printf '%s%s⇢ %s%s\n' "$(_lib_ts)" "${C_YEL}" "${_LM}" "${C_RST}"
    return 0
  fi
  local -a prev_argv=("${_LIB_WRAP_ARGV[@]}")
  _LIB_WRAP_ARGV=("$@") # for lib_err_trap: the argv, not the source text "$@"
  "$@"
  local rc=$?
  _LIB_WRAP_ARGV=("${prev_argv[@]}") # restore: an outer run still owns its argv
  return "${rc}"
}

# run_read CMD [ARG...] (S95) — a read (kubectl get, helm status, ...). With LIB_VERBOSE=true it first prints
# "▷ CMD ARG..." (%q-quoted, masked, home shortened) on a copy of the script's own stderr, so a 2>/dev/null
# or a 2>&1 on the call neither hides the line nor captures it. It then runs the command unchanged,
# also under --dry-run. Reads only; a change goes through run().
_LIB_VFD=""
# A closed stderr (2>&-) has nothing to copy: no descriptor, no line, and the script goes on.
_lib_verbose_open() {
  [[ -z "${_LIB_VFD}" ]] || return 0
  [[ -e /dev/fd/2 ]] || return 0
  exec {_LIB_VFD}>&2 || _LIB_VFD=""
}
# lib_verbose_on — what a script's own -v/--verbose does: LIB_VERBOSE=true and the stderr copy opened now.
lib_verbose_on() {
  export LIB_VERBOSE=true
  _lib_verbose_open
}
[[ "${LIB_VERBOSE:-}" != "true" ]] || _lib_verbose_open
# lib_show_read CMD [ARG...] — only the "▷" line of run_read, for a read that is started by exec or in the background.
lib_show_read() {
  [[ "${LIB_VERBOSE:-}" == "true" ]] || return 0
  _lib_verbose_open
  [[ -n "${_LIB_VFD}" ]] || return 0
  # The value after --set, --set-string, --set-json, --set-literal (also --set=...) shows up to its first =, then ***.
  local -a shown=("$@")
  local i v
  for ((i = 0; i < ${#shown[@]}; i++)); do
    case "${shown[i]}" in
      --set | --set-string | --set-json | --set-literal)
        ((i + 1 < ${#shown[@]})) || continue
        v="${shown[i + 1]}"
        [[ "${v}" == *=* ]] && shown[i + 1]="${v%%=*}=LIBSTARMASK" || shown[i + 1]="LIBSTARMASK"
        i=$((i + 1))
        ;;
      --set=* | --set-string=* | --set-json=* | --set-literal=*)
        v="${shown[i]#*=}"
        [[ "${v}" == *=* ]] && shown[i]="${shown[i]%%=*}=${v%%=*}=LIBSTARMASK" || shown[i]="${shown[i]%%=*}=LIBSTARMASK"
        ;;
    esac
  done
  local line
  printf -v line '%q ' "${shown[@]}"
  line="${line//LIBSTARMASK/***}" # after %q, which would escape the stars
  _lib_display "${line% }"
  printf '%s%s▷ %s%s\n' "$(_lib_ts)" "${C_DIM}" "${REPLY}" "${C_RST}" >&"${_LIB_VFD}"
}
run_read() {
  lib_show_read "$@"
  local -a prev_argv=("${_LIB_WRAP_ARGV[@]}")
  _LIB_WRAP_ARGV=("$@") # for lib_err_trap: a failing read is named by its own argv, as with run
  "$@"
  local rc=$?
  _LIB_WRAP_ARGV=("${prev_argv[@]}")
  return "${rc}"
}

run_sh() {
  if [[ "${DRY_RUN:-false}" == "true" ]]; then
    _lib_mask "$*"
    printf '%s%s⇢ %s%s\n' "$(_lib_ts)" "${C_YEL}" "${_LM}" "${C_RST}"
    return 0
  fi
  local -a prev_argv=("${_LIB_WRAP_ARGV[@]}")
  _LIB_WRAP_ARGV=(bash -c "$*")
  bash -c "$*"
  local rc=$?
  _LIB_WRAP_ARGV=("${prev_argv[@]}")
  return "${rc}"
}

# is_local_context NAME — true for a cluster on this machine: minikube's, a kind one (kind-...), docker-desktop,
# rancher-desktop, k3d-... or colima. The one list; any other context gets a question first.
is_local_context() {
  case "$1" in
    minikube | kind-* | docker-desktop | rancher-desktop | k3d-* | colima) return 0 ;;
    *) return 1 ;;
  esac
}

# pin_kube_context NAME DIR — every later kubectl and helm, also of a script started from here, goes to context NAME,
# whatever another shell makes current meanwhile: a kubeconfig in DIR that holds nothing but current-context comes
# first in KUBECONFIG, and the first file that names a current context wins. Nothing of the caller's files is copied.
pin_kube_context() {
  local name="${1//\\/\\\\}"
  printf 'apiVersion: v1\nkind: Config\ncurrent-context: "%s"\n' "${name//\"/\\\"}" >"$2/context.yaml"
  export KUBECONFIG="$2/context.yaml:${KUBECONFIG:-${HOME-}/.kube/config}"
}

# ---------------------------------------------------------------------------
# Interactive confirmation for destructive actions. Bypassed by --yes/-y
# (LIB_ASSUME_YES=true). Always returns 0 under --dry-run (nothing happens).
# The answer is read from /dev/tty, never from stdin or stderr, so a pipe into
# the script cannot answer it. Returns 0 yes, 1 declined, 2 no terminal and no
# yes (unattended: it never hangs). A caller that tests only success is unchanged.
# LIB_TEST_ONLY_TTY_DEVICE replaces /dev/tty; tests/scripts/lib.bats sets it and
# nothing else should. The prompt goes to the same device the answer comes from.
# ---------------------------------------------------------------------------
LIB_ASSUME_YES="${LIB_ASSUME_YES:-false}"
confirm() {
  local prompt="$1"
  if [[ "${DRY_RUN:-false}" == "true" ]]; then
    _lib_mask "${prompt}"
    printf '%s%s⇢ (dry-run) would confirm: %s%s\n' "$(_lib_ts)" "${C_YEL}" "${_LM}" "${C_RST}"
    return 0
  fi
  if [[ "${LIB_ASSUME_YES}" == "true" ]]; then
    return 0
  fi
  local tty="${LIB_TEST_ONLY_TTY_DEVICE:-/dev/tty}" answer=""
  if ! (: <"${tty}") 2>/dev/null; then
    log_warn "no terminal to confirm on: pass --yes to proceed unattended"
    return 2
  fi
  _lib_mask "${prompt}"
  printf '%s⚠  %s [y/N]%s ' "${C_YEL}" "${_LM}" "${C_RST}" >>"${tty}"
  read -r -e answer <"${tty}" || answer="n"
  case "${answer,,}" in
    y | yes) return 0 ;;
    *)
      log_warn "aborted by user"; return 1
      ;;
  esac
}

# ---------------------------------------------------------------------------
# Cleanup registry (S51). exit_hook_add CMD registers a command string or a
# function name; exit_hook_add CMD ARG... (two or more words) is stored as a
# quoted argv, so a path with a space survives. Hooks run once, last registered
# first, on EXIT and on INT/TERM/HUP; for a signal the script then exits
# 130/143/129, on EXIT it keeps its own status. Each hook runs in its own subshell
# with `set +e` (and `set -u` as the script has it), so a failing hook, `exit`,
# `die` or an unset variable in one stops only that hook (a hook cannot change the
# script's variables). INT, TERM and HUP are ignored while the runner works, but
# restored to their defaults inside each hook so a command it starts can be stopped.
# The traps are installed by the FIRST exit_hook_add. A script that uses it must
# not set its own EXIT, INT, TERM or HUP trap (S51): if one of the four already
# holds a trap, exit_hook_add refuses with exit 2. Put that work in a hook.
# ---------------------------------------------------------------------------
_LIB_EXIT_HOOKS=()
_LIB_EXIT_HOOKS_RAN=0
_LIB_EXIT_RC=

exit_hook_add() {
  [[ $# -ge 1 && -n "$1" ]] || die "exit_hook_add: a command or function name is required"
  local sig existing hook
  if [[ ${#_LIB_EXIT_HOOKS[@]} -eq 0 ]]; then
    for sig in EXIT INT TERM HUP; do
      existing="$(trap -p "${sig}")"
      # `trap -- '' SIG` is a signal ignored at entry (nohup, a background start): not ours to refuse.
      if [[ -n "${existing}" && "${existing}" != "trap -- '' "* ]]; then
        log_err "exit_hook_add: ${sig} already has a trap; register cleanup with exit_hook_add instead (S51)"
        exit 2
      fi
    done
    trap '_lib_exit_hooks_run' EXIT
    trap '_lib_exit_hooks_signal 130' INT
    trap '_lib_exit_hooks_signal 143' TERM
    trap '_lib_exit_hooks_signal 129' HUP
  fi
  if [[ $# -eq 1 ]]; then hook="$1"; else printf -v hook '%q ' "$@"; fi
  _LIB_EXIT_HOOKS+=("${hook}")
}

_lib_exit_hooks_run() {
  local rc=$? i
  : "${_LIB_EXIT_RC:=${rc}}" # summary reads it (S26); the signal path has set it already
  [[ "${_LIB_EXIT_HOOKS_RAN}" -eq 0 ]] || return "${rc}"
  _LIB_EXIT_HOOKS_RAN=1
  trap '' INT TERM HUP
  set +e
  trap - ERR
  for ((i = ${#_LIB_EXIT_HOOKS[@]} - 1; i >= 0; i--)); do
    (
      set +e
      trap - ERR INT TERM HUP
      eval "${_LIB_EXIT_HOOKS[i]}"
    ) || true
  done
  return "${rc}"
}

_lib_exit_hooks_signal() {
  _LIB_EXIT_RC="$1"
  _lib_exit_hooks_run
  exit "$1"
}

# ---------------------------------------------------------------------------
# Redaction (S71). redact_add VALUE registers a secret. An empty value is nothing
# to hide: silent success. A multi-line value registers each line of at least
# ${LIB_REDACT_MIN_LEN:-4} characters (shorter lines are skipped). A single-line
# value shorter than that is NOT registered: a warning names the minimum, never
# the value, and it returns 1 (fail closed; a short value would blank out
# ordinary text).
# redact_stream is a filter, stdin to stdout, replacing every registered value
# with ***: a literal match (no regex), longest first, with digit boundaries (a
# value that starts or ends with a digit does not match beside another digit, so
# 10.0.0.1 leaves 10.0.0.11 alone). Overlapping or touching matches collapse into
# one ***. Output is byte-exact otherwise, including a missing final newline;
# NUL bytes are dropped (bash cannot hold them).
# run_redacted CMD... runs CMD with stdout and stderr both filtered (stderr stays
# on stderr) and returns CMD's status. It is for the diagnostic output of
# external commands, never for data output (S71: data channels are never
# filtered). CMD runs in a pipeline, so a shell function's errexit does not apply
# inside it and its variable changes are lost.
# S40: values live only in a bash array and are matched with bash string
# operations inside the shell; no helper process (sed, awk) ever sees one in argv.
# ---------------------------------------------------------------------------

redact_add() {
  local v="${1:-}" min="${LIB_REDACT_MIN_LEN:-4}" part
  [[ -n "${v}" ]] || return 0
  if [[ "${v}" != *$'\n'* ]]; then
    if [[ ${#v} -lt ${min} ]]; then
      log_warn "redact_add: value shorter than ${min} characters not registered; it cannot be masked safely"
      return 1
    fi
    _lib_redact_insert "${v}"
    return 0
  fi
  while IFS= read -r part || [[ -n "${part}" ]]; do
    [[ ${#part} -ge ${min} ]] && _lib_redact_insert "${part}"
  done <<<"${v}"
  return 0
}

_lib_redact_insert() {
  local v="$1" i
  for ((i = 0; i < ${#_LIB_REDACT_VALUES[@]}; i++)); do
    [[ "${_LIB_REDACT_VALUES[i]}" == "${v}" ]] && return 0
    [[ ${#_LIB_REDACT_VALUES[i]} -lt ${#v} ]] && break
  done
  _LIB_REDACT_VALUES=("${_LIB_REDACT_VALUES[@]:0:i}" "${v}" "${_LIB_REDACT_VALUES[@]:i}")
}

# redact_add_url URL — registers the passwords a URL carries; prints nothing, returns 0, and does nothing for a text
# without ://. The user information ends at the first / ? or # for http and https; for any other scheme it is not cut,
# because SQLAlchemy takes a raw / in a password. The password runs from the first : to the first @ and to the last @
# (both are registered when they differ). A http(s) user name with no password and 16 or more characters is a token.
# The values of the query parameters password, passwd, pwd and sslpassword are registered too. Each value is
# registered as written and URL-decoded; one shorter than the redaction minimum is skipped.
redact_add_url() {
  local url="${1:-}" scheme rest auth ui q pair k
  [[ "${url}" == *://* ]] || return 0
  scheme="${url%%://*}"
  scheme="${scheme,,}"
  rest="${url#*://}"
  q=""
  [[ "${rest}" != *\?* ]] || q="${rest#*\?}"
  auth="${rest}"
  if [[ "${scheme}" == http || "${scheme}" == https ]]; then
    auth="${auth%%[/?#]*}"
    q="${q%%#*}"
  fi
  if [[ "${auth}" == *@* ]]; then
    for ui in "${auth%%@*}" "${auth%@*}"; do
      if [[ "${ui}" == *: && "${scheme}" == @(http|https|git+http|git+https) && ${#ui} -gt 16 ]]; then
        _lib_redact_url_value "${ui%:}"
      elif [[ "${ui}" == *:* ]]; then
        _lib_redact_url_value "${ui#*:}"
      elif [[ "${scheme}" == @(http|https|git+http|git+https) && ${#ui} -ge 16 ]]; then
        _lib_redact_url_value "${ui}"
      fi
    done
  fi
  while [[ -n "${q}" ]]; do
    pair="${q%%&*}"
    if [[ "${q}" == *\&* ]]; then q="${q#*&}"; else q=""; fi
    k="${pair%%=*}"
    k="${k,,}"
    if [[ "${pair}" == *=* && ("${k}" == password || "${k}" == passwd || "${k}" == pwd || "${k}" == sslpassword) ]]; then
      _lib_redact_url_value "${pair#*=}"
    fi
  done
  return 0
}

# _lib_redact_url_value V — registers V as written and URL-decoded, each only when long enough.
_lib_redact_url_value() {
  local v="$1" d min="${LIB_REDACT_MIN_LEN:-4}"
  [[ ${#v} -lt ${min} ]] || redact_add "${v}"
  [[ "${v}" == *%* ]] || return 0
  d="${v//\\/\\\\}"
  d="$(printf '%b' "$(printf '%s' "${d}" | sed -E 's/%([0-9A-Fa-f]{2})/\\x\1/g')")"
  [[ ${#d} -lt ${min} ]] || redact_add "${d}"
  return 0
}

# _lib_redact_line LINE — sets REPLY to LINE with every registered value replaced.
# Finds each value's valid occurrences as (start,end) pairs, merges the pairs that
# overlap or touch, and builds the output from slices (no per-character work).
_lib_redact_line() {
  local line="$1" v rest base pre s e first last n i j ts te
  local -a st=() en=()
  for v in "${_LIB_REDACT_VALUES[@]}"; do
    [[ "${line}" == *"${v}"* ]] || continue
    first="${v:0:1}"
    last="${v: -1}"
    base=0
    rest="${line}"
    while [[ "${rest}" == *"${v}"* ]]; do
      pre="${rest%%"${v}"*}"
      s=$((base + ${#pre}))
      e=$((s + ${#v}))
      if ! { [[ "${first}" == [0-9] && ${s} -gt 0 && "${line:s-1:1}" == [0-9] ]] ||
        [[ "${last}" == [0-9] && "${line:e:1}" == [0-9] ]]; }; then
        st+=("${s}")
        en+=("${e}")
      fi
      base=$((s + 1))
      rest="${line:base}"
    done
  done
  n=${#st[@]}
  if [[ ${n} -eq 0 ]]; then
    REPLY="${line}"; return 0
  fi
  for ((i = 1; i < n; i++)); do # insertion sort by start
    ts="${st[i]}"
    te="${en[i]}"
    j=$((i - 1))
    while [[ ${j} -ge 0 && ${st[j]} -gt ${ts} ]]; do
      st[j + 1]="${st[j]}"
      en[j + 1]="${en[j]}"
      j=$((j - 1))
    done
    st[j + 1]="${ts}"
    en[j + 1]="${te}"
  done
  local out="" pos=0 cs ce
  cs="${st[0]}"
  ce="${en[0]}"
  for ((i = 1; i <= n; i++)); do
    if [[ ${i} -lt ${n} && ${st[i]} -le ${ce} ]]; then
      [[ ${en[i]} -le ${ce} ]] || ce="${en[i]}"
      continue
    fi
    out+="${line:pos:cs-pos}***"
    pos="${ce}"
    if [[ ${i} -lt ${n} ]]; then
      cs="${st[i]}"
      ce="${en[i]}"
    fi
  done
  REPLY="${out}${line:pos}"
}

redact_stream() {
  local line
  while IFS= read -r line; do
    _lib_redact_line "${line}"
    printf '%s\n' "${REPLY}"
  done
  if [[ -n "${line}" ]]; then
    _lib_redact_line "${line}"
    printf '%s' "${REPLY}"
  fi
}

run_redacted() {
  local rc=0 had_pipefail=0
  shopt -qo pipefail && had_pipefail=1
  set -o pipefail
  { "$@" 2>&1 >&3 | redact_stream >&2; } 3>&1 | redact_stream || rc=$?
  [[ "${had_pipefail}" -eq 1 ]] || set +o pipefail
  return "${rc}"
}

# ---------------------------------------------------------------------------
# Secret-safe .env loader.
#
# Parses KEY=VALUE (optionally `export KEY=VALUE`), skipping blanks and comments.
# Does NOT `source` the file — arbitrary shell is never executed. Values may be
# single/double quoted; a trailing inline comment is NOT stripped (env values can
# legitimately contain '#'), matching docker-compose .env semantics.
#
# Populates the caller's associative array named by $2 (default ENVV), so scripts
# export only the keys they actually need instead of leaking the whole file.
# ---------------------------------------------------------------------------
load_env_file() {
  local file="$1" arrname="${2:-ENVV}"
  [[ -f "${file}" ]] || die "env file not found: ${file}"

  local lineno=0 line key val
  while IFS= read -r line || [[ -n "${line}" ]]; do
    lineno=$((lineno + 1))
    line="${line%$'\r'}"               # tolerate CRLF
    [[ -z "${line// /}" ]] && continue # blank
    [[ "${line}" == \#* ]] && continue # full-line comment
    line="${line#export }"             # optional export
    [[ "${line}" == *=* ]] || {
      log_warn "skipping malformed line ${file}:${lineno}"; continue
    }
    key="${line%%=*}"
    val="${line#*=}"
    key="${key// /}"
    [[ "${key}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || {
      log_warn "skipping invalid key ${file}:${lineno} (its text is not printed)"; continue
    }
    # Strip one layer of matching surrounding quotes.
    if [[ "${val}" == \"*\" ]]; then
      val="${val:1:${#val}-2}"
    elif [[ "${val}" == \'*\' ]]; then val="${val:1:${#val}-2}"; fi
    printf -v "${arrname}[${key}]" '%s' "${val}"
    _lib_env_register "${key}" "${val}"
  done <"${file}"
}

# _lib_env_register KEY VALUE — registers for redaction what a loaded value may hold that is secret.
# A value that is a URL: its passwords (redact_add_url), whatever the key. A key that is OTLP_HEADERS: the value and, per
# comma part, the text after the first = (without a leading Bearer or Basic). A key with a word of PASSWORD, PASSWD,
# PASS, PWD, TOKEN, SECRET, KEY, APIKEY, DSN, CREDENTIAL: the whole value. Never registered: true, false, yes, no, on,
# off, none, null (any case), and a key that ends in _FILE _DIR _PATH _NAME _HEADER _ID _TYPE _ALGORITHM _LENGTH
# _ENABLED _REQUIRED _SECONDS _MINUTES _HOURS _DAYS _TTL. A value shorter than the redaction minimum is skipped,
# silently: a .env file holds many short values.
_lib_env_register() {
  local key="${1^^}" val="$2" min="${LIB_REDACT_MIN_LEN:-4}" part
  [[ -n "${val}" ]] || return 0
  [[ "${val}" != *://* ]] || redact_add_url "${val}"
  case "${val,,}" in true | false | yes | no | on | off | none | null) return 0 ;; esac
  case "${key}" in
    *_FILE | *_DIR | *_PATH | *_NAME | *_HEADER | *_ID | *_TYPE | *_ALGORITHM | *_LENGTH | *_ENABLED | *_REQUIRED | *_SECONDS | *_MINUTES | *_HOURS | *_DAYS | *_TTL) return 0 ;;
    *OTLP_HEADERS)
      [[ ${#val} -lt ${min} ]] || redact_add "${val}"
      while IFS= read -r part; do
        [[ "${part}" == *=* ]] || continue
        part="${part#*=}"
        part="${part#Bearer }"
        part="${part#Basic }"
        part="${part#Bearer%20}"
        part="${part#Basic%20}"
        [[ ${#part} -lt ${min} ]] || redact_add "${part}"
      done <<<"${val//,/$'\n'}"
      return 0
      ;;
  esac
  if [[ "${key}" =~ (^|_)(PASSWORD|PASSWD|PASS|PWD|TOKEN|SECRET|KEY|APIKEY|DSN|CREDENTIALS?)S?(_|$) || "${key}" =~ (PASSWORD|PASSWD|TOKEN|SECRET|APIKEY|CREDENTIALS?)S?$ ]]; then
    [[ ${#val} -lt ${min} ]] || redact_add "${val}"
  fi
  return 0
}

# env_get KEY — read a loaded variable from ENVV (empty if unset).
env_get() {
  local key="$1"
  printf '%s' "${ENVV[${key}]:-}"
}

# require_env_keys KEY... — every KEY must be a non-empty key of the ENVV array that
# load_env_file filled; names ALL the missing ones and dies
# (exit 2; LIB_EXIT overrides). It once took its second argument for an array name and
# never checked that key; every argument is a key now.
require_env_keys() {
  local key missing=()
  for key in "$@"; do
    [[ -n "${ENVV[${key}]:-}" ]] || missing+=("${key}")
  done
  [[ ${#missing[@]} -eq 0 ]] && return 0
  LIB_EXIT="$(_lib_rc 2)" die "env file is missing required key(s): ${missing[*]}"
}

# ---------------------------------------------------------------------------
# Secret masking — show that a value exists without revealing it.
#   mask "supersecret"        ->  su****
#   mask_conn "postgresql://u:p@h/db" -> postgresql://u:****@h/db
# ---------------------------------------------------------------------------
mask() {
  local s="$1"
  [[ -z "${s}" ]] && {
    printf '****'; return
  }
  if [[ ${#s} -le 4 ]]; then printf '****'; else printf '%s****' "${s:0:2}"; fi
}

mask_conn() {
  # Hide the password of a URL/conn-string: after the first colon of the user information up to the last @ (the user name
  # may be empty and the password may hold @ and /), and the values of the query parameters password, passwd, pwd and
  # sslpassword.
  local s="$1"
  printf '%s' "${s}" | sed -E -e 's,([?&](password|passwd|pwd|sslpassword)=)[^&]*,\1****,gI' \
    -e 's,(://[^:/]*:).*@,\1****@,'
}

# ---------------------------------------------------------------------------
# Helm namespace/name resolution. The operational surface now drives the chart
# (charts/app) with `helm upgrade --install`, so there is no
# overlay to render; namespaces follow a deterministic convention instead:
#
#   DEPLOY_RELEASE (default: the name in project.yaml) is the release name, and the
#     chart names every object after it (<release>-backend, -secret, -db-credentials,
#     …) unless fullnameOverride is set (lib_release_fullname).
#   app namespace = <DEPLOY_RELEASE>-<env>      (e.g. <release>-dev)
#   db  namespace = <DEPLOY_RELEASE>-<env>-db   (e.g. <release>-dev-db)
#
# The chart derives the db namespace as <.Release.Namespace>-db (namespaces.dbSuffix),
# so these match exactly the namespaces scripts/k8s-bootstrap.sh creates for <env>.
#   lib_helm_ns app dev   ->   <release>-dev
#   lib_helm_ns db  dev   ->   <release>-dev-db
# ---------------------------------------------------------------------------
lib_helm_ns() {
  local role="${1:-}" env="${2:-}"
  [ -n "${env}" ] || die "lib_helm_ns: environment required (call: lib_helm_ns app|db <env>)"
  local release="${DEPLOY_RELEASE:-}" base
  [ -n "${release}" ] || release="$(lib_release_from_project "${LIB_REPO_ROOT}/project.yaml")" || exit 2
  base="${release}-${env}"
  case "${role}" in
    app) printf '%s\n' "${base}" ;;
    db) printf '%s-db\n' "${base}" ;;
    *) die "lib_helm_ns: role must be 'app' or 'db', got '${role:-}'" ;;
  esac
}

# ---------------------------------------------------------------------------
# The project's name: project.yaml at the repository root, the default release name.
#   lib_release_name_ok NAME   0 when NAME may be one: lowercase letters, digits and -, starts with a letter, does
#     not end in -, at most 41 characters. <name>-postgresql names a StatefulSet, which may have 52.
#   lib_project_read [FILE]    the one reader of project.yaml, so no caller needs yq: blank lines, # comments, CRLF
#     endings and `key: value` (bare, "quoted" or 'quoted', then an optional comment) or, for a list, `key: [a, b]`.
#     Keys: name (required), profile (lite, standard, production), frontends, dockerfiles, docs_site. An unknown key
#     or value, a key twice, a missing file or a name that may not be one: exit 2, naming the file and the line.
#     manifest_folders, kind_suites, live_suites and chart, the settings of the shared CI, are passed over.
#   lib_project_name [FILE]    prints the name. It does not look at what the other keys list.
#   lib_project_value FIELD [FILE]  prints FIELD (not name), one entry per line. Absent: profile is standard;
#     frontends (frontend-*/ with a package.json), dockerfiles (Dockerfile*) and docs_site (docs-site/) are what
#     exists beside FILE. A listed entry that does not exist there: exit 2.
#   lib_chart_name [CHART_DIR] prints the chart's name (the top-level name: of its Chart.yaml; no yq). Exit 2,
#     naming the file, when it cannot.
#   lib_chart_dir_in ROOT      prints the app chart's folder under ROOT: ROOT/charts/app, else the one other
#     ROOT/charts/*/ with a Chart.yaml (a commit from before the chart was called app). Exit 2 when it cannot tell.
#   lib_chart_of_commit COMMIT DEST  exports charts/ of COMMIT into DEST and prints that commit's chart folder.
#   lib_release_from_project [FILE]  lib_project_name, and exit 2 when the file holds the template's placeholder in
#     an adopted tree (.template-version beside it, written by infra/adapt/adopt.sh): a repository that merged the
#     template's file would start an empty release in new namespaces. A name given by the caller (DEPLOY_RELEASE,
#     --release, SERVICE_NAME) is never held against it.
#   lib_default_release        sets DEPLOY_RELEASE by it when it is unset or empty; else reads nothing.
#   lib_release_fullname [ENV] prints what the chart names the release's objects with (chart.fullname): the
#     fullnameOverride of values.<ENV>.yaml, else of values.yaml (top-level lines of the chart's folder; no yq), else
#     the release (DEPLOY_RELEASE, else lib_release_from_project); 63 characters at most. Exit 2 for a line it
#     cannot read.
#   lib_services FILE ENV [FIELD...]  reads services.yaml with those filled in (see the function).
#   lib_need_env_for_names ENV FLAGS  exit 2 when ENV is empty and a values.<env>.yaml sets fullnameOverride.
#   lib_expand_names TEXT [ENV]  prints TEXT with {release} and {fullname} (ENV's) filled in, as services.yaml holds
#     them. A text without either reads nothing.
# ---------------------------------------------------------------------------
lib_release_name_ok() { [[ "$1" =~ ^[a-z]([-a-z0-9]{0,39}[a-z0-9])?$ ]]; }

# lib_project_read [FILE] — reads project.yaml into LIB_PROJECT_NAME, and for each other key that is present its
# value into LIB_PROJECT_<key> (a list: one word per entry) and its line into LIB_PROJECT_LINE_<key>. Plain
# variables, not an associative array: declare -g needs bash 4.2 and the library admits 4.0.
lib_project_read() {
  local file="${1:-${LIB_REPO_ROOT}/project.yaml}" line key value item items number=0 sq="'" seen
  local skip='^[[:space:]]*(#.*)?$' after='([[:space:]]+#.*)?[[:space:]]*$'
  local scalar="^(\"[^\"]*\"|${sq}[^${sq}]*${sq}|[^][:space:]\"${sq}#[][^[:space:]\"${sq}#]*)${after}"
  local list="^\\[([^][#]*)\\]${after}" entry='^[A-Za-z0-9_][A-Za-z0-9._-]*(/[A-Za-z0-9_][A-Za-z0-9._-]*)*$'
  LIB_PROJECT_NAME=""
  # The settings of the shared CI, which reads and checks them itself; their values may be nested.
  local nested=false
  for key in name profile frontends dockerfiles docs_site manifest_folders kind_suites live_suites chart; do
    printf -v "LIB_PROJECT_${key}" '%s' ""
    printf -v "LIB_PROJECT_LINE_${key}" '%s' ""
  done
  [[ -f "${file}" && -r "${file}" ]] ||
    LIB_EXIT=2 die "${file}: not found or not readable; it holds the project's name: name: <release name>"
  while IFS= read -r line || [[ -n "${line}" ]]; do
    number=$((number + 1))
    line="${line%$'\r'}"
    [[ ! "${line}" =~ ${skip} ]] || continue
    [[ "${nested}" != true || ! "${line}" =~ ^([[:space:]]|-[[:space:]]) ]] || continue
    nested=false
    if [[ "${line}" =~ ^(manifest_folders|kind_suites|live_suites|chart):([[:space:]]*([[{].*)?)$ ]]; then
      seen="LIB_PROJECT_LINE_${BASH_REMATCH[1]}" nested=true
      [[ -z "${!seen}" ]] || LIB_EXIT=2 die "${file}:${number}: ${BASH_REMATCH[1]} is there twice"
      printf -v "${seen}" '%s' "${number}"
      continue
    fi
    [[ "${line}" =~ ^(name|profile|frontends|dockerfiles|docs_site):[[:space:]]+(.*)$ ]] ||
      LIB_EXIT=2 die "${file}:${number}: not understood; a line is name, profile, frontends, dockerfiles or docs_site, then a colon and the value"
    key="${BASH_REMATCH[1]}" value="${BASH_REMATCH[2]}"
    seen="LIB_PROJECT_LINE_${key}"
    [[ -z "${!seen}" ]] || LIB_EXIT=2 die "${file}:${number}: ${key} is there twice"
    printf -v "${seen}" '%s' "${number}"
    case "${key}" in
      frontends | dockerfiles)
        [[ "${value}" =~ ${list} ]] || LIB_EXIT=2 die "${file}:${number}: ${key} is a list on one line: [first, second]"
        value="${BASH_REMATCH[1]}" items=""
        if [[ -n "${value//[[:space:]]/}" ]]; then
          while :; do
            item="${value%%,*}"
            item="${item#"${item%%[![:space:]]*}"}"
            item="${item%"${item##*[![:space:]]}"}"
            case "${item}" in \"*\" | "${sq}"*"${sq}") item="${item:1:${#item}-2}" ;; esac
            [[ "${item}" =~ ${entry} ]] ||
              LIB_EXIT=2 die "${file}:${number}: ${key}: an entry is a path in the repository, without spaces or .."
            items+="${items:+ }${item}"
            [[ "${value}" == *,* ]] || break
            value="${value#*,}"
          done
        fi
        printf -v "LIB_PROJECT_${key}" '%s' "${items}"
        ;;
      *)
        [[ "${value}" =~ ${scalar} ]] || LIB_EXIT=2 die "${file}:${number}: ${key}: not one value"
        value="${BASH_REMATCH[1]}"
        case "${value}" in \"* | "${sq}"*) value="${value:1:${#value}-2}" ;; esac
        case "${key}" in
          name)
            lib_release_name_ok "${value}" ||
              LIB_EXIT=2 die "${file}:${number}: the name must be lowercase letters, digits and -, start with a letter, not end in -, at most 41 characters"
            LIB_PROJECT_NAME="${value}"
            ;;
          profile)
            [[ "${value}" =~ ^(lite|standard|production)$ ]] ||
              LIB_EXIT=2 die "${file}:${number}: profile is lite, standard or production"
            ;;
          docs_site)
            [[ "${value}" =~ ${entry} ]] ||
              LIB_EXIT=2 die "${file}:${number}: docs_site is a folder of the repository"
            ;;
        esac
        printf -v "LIB_PROJECT_${key}" '%s' "${value}"
        ;;
    esac
  done <"${file}"
  [[ -n "${LIB_PROJECT_NAME}" ]] || LIB_EXIT=2 die "${file}: no name: line"
}

lib_project_name() {
  lib_project_read "${1:-}"
  printf '%s\n' "${LIB_PROJECT_NAME}"
}

lib_project_value() {
  local field="$1" file="${2:-${LIB_REPO_ROOT}/project.yaml}" dir="." entry path
  local -a found=()
  [[ "${field}" =~ ^(profile|frontends|dockerfiles|docs_site)$ ]] ||
    LIB_EXIT=2 die "lib_project_value: no field ${field}"
  lib_project_read "${file}"
  [[ "${file}" != */* ]] || dir="${file%/*}"
  local at="LIB_PROJECT_LINE_${field}" listed="LIB_PROJECT_${field}"
  if [[ -z "${!at}" ]]; then
    case "${field}" in
      profile) found=(standard) ;;
      frontends)
        for path in "${dir}"/frontend-*/package.json; do
          [[ ! -f "${path}" ]] || {
            path="${path%/package.json}"
            found+=("${path##*/}")
          }
        done
        ;;
      dockerfiles)
        for path in "${dir}"/Dockerfile*; do
          [[ ! -f "${path}" ]] || found+=("${path##*/}")
        done
        ;;
      docs_site) [[ ! -f "${dir}/docs-site/package.json" ]] || found=(docs-site) ;;
    esac
  else
    read -ra found <<<"${!listed}"
    for entry in ${found[@]+"${found[@]}"}; do
      case "${field}" in
        frontends | docs_site) path="${dir}/${entry}/package.json" ;;
        dockerfiles) path="${dir}/${entry}" ;;
        *) continue ;;
      esac
      [[ -f "${path}" ]] ||
        LIB_EXIT=2 die "${file}:${!at}: ${field}: there is no ${path#"${dir}/"}"
    done
  fi
  ((${#found[@]} == 0)) || printf '%s\n' "${found[@]}"
}

lib_chart_name() {
  local file="${1:-${LIB_CHART_DIR}}/Chart.yaml" line sq="'"
  local key="^name:[[:space:]]+[\"${sq}]?([a-z0-9]([-a-z0-9]*[a-z0-9])?)[\"${sq}]?([[:space:]]+#.*)?[[:space:]]*\$"
  [[ -f "${file}" && -r "${file}" ]] || LIB_EXIT=2 die "${file}: not found or not readable; it holds the chart's name"
  while IFS= read -r line || [[ -n "${line}" ]]; do
    [[ "${line%$'\r'}" =~ ${key} ]] || continue
    printf '%s\n' "${BASH_REMATCH[1]}"
    return 0
  done <"${file}"
  LIB_EXIT=2 die "${file}: no name: line with a chart name"
}

lib_chart_dir_in() {
  local dir="$1/charts/app" found
  if [[ ! -f "${dir}/Chart.yaml" ]]; then
    found=("$1"/charts/*/Chart.yaml)
    [[ ${#found[@]} -eq 1 && -f "${found[0]}" ]] ||
      LIB_EXIT=2 die "$1/charts: no chart to take: neither app/Chart.yaml nor exactly one other */Chart.yaml"
    dir="${found[0]%/Chart.yaml}"
  fi
  printf '%s\n' "${dir}"
}

lib_chart_of_commit() {
  git -C "${LIB_REPO_ROOT}" archive "$1" charts | tar -x -C "$2" || die "cannot export charts/ of commit $1"
  lib_chart_dir_in "$2"
}

lib_release_from_project() {
  local file="${1:-${LIB_REPO_ROOT}/project.yaml}" name dir="."
  # Spelled in two pieces, so the rename of an adoption leaves it.
  local placeholder="your-""service-name"
  name="$(lib_project_name "${file}")" || exit 2
  [[ "${file}" != */* ]] || dir="${file%/*}"
  [[ "${name}" != "${placeholder}" || ! -e "${dir}/.template-version" ]] ||
    LIB_EXIT=2 die "${file}: the name is still the template's placeholder ${placeholder} in an adopted repository: put the name of the running release into project.yaml, or set DEPLOY_RELEASE (in workflows: the variable SERVICE_NAME)"
  printf '%s\n' "${name}"
}

lib_default_release() {
  [[ -z "${DEPLOY_RELEASE:-}" ]] || return 0
  DEPLOY_RELEASE="$(lib_release_from_project "${LIB_REPO_ROOT}/project.yaml")" || exit 2
}

# lib_fullname_override FILE — prints what FILE's top-level fullnameOverride says (empty too); 1 when FILE has none.
lib_fullname_override() {
  local file="$1" line value sq="'"
  local key='^fullnameOverride:(.*)$' after='([[:space:]]+#.*)?[[:space:]]*$'
  local scalar="^[[:space:]]*(\"[-a-z0-9]*\"|${sq}[-a-z0-9]*${sq}|[-a-z0-9]+|~|null)?${after}"
  [[ -f "${file}" ]] || return 1
  while IFS= read -r line || [[ -n "${line}" ]]; do
    line="${line%$'\r'}"
    [[ "${line}" =~ ${key} ]] || continue
    [[ "${BASH_REMATCH[1]}" =~ ${scalar} ]] ||
      LIB_EXIT=2 die "${file}: cannot read fullnameOverride: write it as one plain or quoted name"
    value="${BASH_REMATCH[1]}"
    case "${value}" in \"* | "${sq}"*) value="${value:1:${#value}-2}" ;; "~" | null) value="" ;; esac
    printf '%s\n' "${value}"
    return 0
  done <"${file}"
  return 1
}

lib_release_fullname() {
  local env="${1:-}" file name="" rc
  for file in ${env:+"${LIB_CHART_DIR}/values.${env}.yaml"} "${LIB_CHART_DIR}/values.yaml"; do
    rc=0
    name="$(lib_fullname_override "${file}")" || rc=$?
    ((rc < 2)) || exit 2
    # The environment's file wins over values.yaml, an empty value too, as helm merges them.
    ((rc != 0)) || break
  done
  if [[ -z "${name}" ]]; then
    name="${DEPLOY_RELEASE:-}"
    [[ -n "${name}" ]] || name="$(lib_release_from_project "${LIB_REPO_ROOT}/project.yaml")" || exit 2
  fi
  name="${name:0:63}"
  printf '%s\n' "${name%-}"
}

# lib_need_env_for_names ENV FLAGS — with no ENV, the object names of an environment with its own fullnameOverride
# cannot be told: exit 2 before anything is contacted. FLAGS: the flags that name the object outright.
lib_need_env_for_names() {
  local file value
  [[ -z "${1:-}" ]] || return 0
  for file in "${LIB_CHART_DIR}"/values.*.yaml; do
    value="$(lib_fullname_override "${file}")" || {
      (($? < 2)) && continue; exit 2
    }
    [[ -z "${value}" ]] ||
      LIB_EXIT=2 die "${file##*/} sets fullnameOverride, so the object names depend on the environment: pass --env, or name the object with $2"
  done
}

lib_expand_names() {
  local text="$1" name
  if [[ "${text}" == *"{fullname}"* ]]; then
    name="$(lib_release_fullname "${2:-}")" || exit 2
    text="${text//\{fullname\}/"${name}"}"
  fi
  if [[ "${text}" == *"{release}"* ]]; then
    name="${DEPLOY_RELEASE:-}"
    [[ -n "${name}" ]] || name="$(lib_release_from_project "${LIB_REPO_ROOT}/project.yaml")" || exit 2
    text="${text//\{release\}/"${name}"}"
  fi
  printf '%s\n' "${text}"
}

# lib_services FILE ENV [FIELD...] — reads a services.yaml into LIB_SERVICES_OUT: the namespace on the first line,
# then, with FIELDs, one line per service, the fields separated by \x1f. {release} and {fullname} are filled in, so
# every reader must come through here. LIB_SERVICES_REQUIRED: keys (blank-separated) each service must have.
# Exit 1 when the file cannot be read or holds another placeholder, 2 when a name cannot be told. Call it directly,
# never inside $(…).
# shellcheck disable=SC2034 # the output of lib_services, read by the scripts that source this file
LIB_SERVICES_OUT=""
lib_services() {
  local file="$1" env="$2" err out rc=0
  shift 2
  err="$(mktemp)"
  out="$(python3 - "${file}" "${LIB_SERVICES_REQUIRED:-}" "$@" 2>"${err}" <<'PY'
import re, sys, yaml
path, required, fields = sys.argv[1], sys.argv[2].split(), sys.argv[3:]
def one_line(value, what):
    if "\x1f" in value or "\n" in value:
        sys.exit("%s holds a newline (write it on one line)" % what)
    return value
def placeholders(value):
    if re.search(r"[{}]", value.replace("{release}", "").replace("{fullname}", "")):
        sys.exit("unknown placeholder in %r: only {release} and {fullname} are filled in" % value)
    return value
try:
    with open(path) as fh:
        data = yaml.safe_load(fh) or {}
    if not isinstance(data, dict):
        sys.exit("the file is not a mapping with a services list")
    rows = [placeholders(one_line(str(data.get("namespace") or "").strip(), "the value of namespace"))]
    for n, s in enumerate((data.get("services") or []) if fields else [], 1):
        if required and not isinstance(s, dict):
            sys.exit("service #%d is not a mapping" % n)
        name = str(s.get("key") or "#%d" % n)
        for k in required:
            if s.get(k) in (None, ""):
                sys.exit("service %s: the key %s is missing or empty" % (name, k))
        values = ["" if s.get(k) is None else str(s.get(k)) for k in fields]
        values = [one_line(v, "service %s: the value of %s" % (name, k)) for k, v in zip(fields, values)]
        rows.append("\x1f".join(placeholders(v) if k == "workload" else v for k, v in zip(fields, values)))
except Exception as e:
    sys.exit("%s: %s" % (type(e).__name__, e))
print("\n".join(rows))
PY
  )" || rc=$?
  if ((rc == 1)); then # the reader's own refusal
    out="$(lib_oneline "$(<"${err}")")"
    rm -f "${err}"
    die "cannot read ${file}: ${out}"
  fi
  rm -f "${err}"
  ((rc == 0)) || return "${rc}"
  # shellcheck disable=SC2034 # read by the caller, a script that sources this file
  LIB_SERVICES_OUT="$(lib_expand_names "${out}" "${env}")" || exit 2
}

# lib_helm_values_file ENV — path to the chart's per-env values file (used by
# `helm upgrade --install -f …` and to read an env's image tag/registry).
lib_helm_values_file() {
  local env="${1:-}" f
  [ -n "${env}" ] || die "lib_helm_values_file: environment required"
  f="${LIB_REPO_ROOT}/charts/app/values.${env}.yaml"
  [ -f "${f}" ] || die "values file not found: ${f} (env '${env}')"
  printf '%s\n' "${f}"
}

# ---------------------------------------------------------------------------
# Wait helper — poll a condition up to N times with a delay.
#   lib_wait "describe" 60 2   (tries every 2s, up to 60 times)
# The check command must exit 0 for success; it runs under `set +e`.
# ---------------------------------------------------------------------------
lib_wait() {
  local desc="$1" tries="$2" delay="$3"; shift 3
  local i
  for ((i = 1; i <= tries; i++)); do
    if "$@" >/dev/null 2>&1; then
      log_ok "${desc} (after ${i} check(s))"
      return 0
    fi
    sleep "${delay}"
  done
  log_err "${desc} — gave up after $((tries * delay))s"
  return 1
}

# ---------------------------------------------------------------------------
# lib_deprecate_env OLD NEW — a renamed variable keeps working for one minor release (NAMING.md, class B).
# NEW wins. An empty name counts as unset. When only OLD is set, NEW takes its value (exported, so a child script does not warn again) and one
# warning goes to stderr. Neither set: nothing happens and the caller's default stands.
# ---------------------------------------------------------------------------
lib_deprecate_env() {
  local old="${1:?old name}" new="${2:?new name}"
  [ -z "${!new:-}" ] && [ -n "${!old:-}" ] || return 0
  log_warn "${old} is deprecated and goes at the next minor release: use ${new}"
  export "${new}=${!old}"
}
lib_deprecate_env HELM_RELEASE DEPLOY_RELEASE

# ---------------------------------------------------------------------------
# Resolve repo root and canonical paths relative to this library.
# ---------------------------------------------------------------------------
LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LIB_REPO_ROOT="$(cd "${LIB_DIR}/.." && pwd)"
LIB_SERVICES_YAML="${LIB_SERVICES_YAML:-${LIB_DIR}/services.yaml}"
# The Helm chart every operations script now drives (charts/app).
LIB_CHART_DIR="${LIB_CHART_DIR:-${LIB_REPO_ROOT}/charts/app}"

# ---------------------------------------------------------------------------
# Common flags, break-glass, run lock, retry (S11, S42, S46, S53)
# ---------------------------------------------------------------------------

# parse_common_flags "$@" (S11) — consumes the common flags wherever they stand before a `--`:
#   -h | --help   calls the script's `usage` (else `print_usage`, else a one-line pointer) and exits 0
#   -q | --quiet  LIB_QUIET=true      -v | --verbose  LIB_VERBOSE=true  (both together: exit 2, S95)
#   --dry-run     DRY_RUN=true        --yes      LIB_ASSUME_YES=true
# Every other argument, in order, ends up in the array LIB_ARGS (reset on each call); the caller
# runs `set -- "${LIB_ARGS[@]}"` (guard an empty array on bash 3/4.3). `--` ends parsing and is
# itself dropped. An unknown flag is NOT an error: it stays in LIB_ARGS for the script's own parser.
# `-n` (the scripts' namespace flag, C04) and `-y` are never consumed. A script flag whose
# VALUE could look like a common flag (`--tag --yes`) must put it after `--`.
LIB_ARGS=()
# shellcheck disable=SC2034  # LIB_QUIET and LIB_VERBOSE are read by the scripts that source this file
parse_common_flags() {
  LIB_ARGS=()
  local q=0 v=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -h | --help)
        if declare -F usage >/dev/null; then
          usage
        elif declare -F print_usage >/dev/null; then
          print_usage
        else printf 'usage: see the script header\n'; fi
        exit 0
        ;;
      -q | --quiet)
        LIB_QUIET=true
        q=1
        ;;
      -v | --verbose)
        lib_verbose_on
        v=1
        ;;
      --dry-run) DRY_RUN=true ;;
      --yes) LIB_ASSUME_YES=true ;;
      --)
        shift
        LIB_ARGS+=("$@"); break
        ;;
      *) LIB_ARGS+=("$1") ;;
    esac
    shift
  done
  if [[ ${q} -eq 1 && ${v} -eq 1 ]]; then
    fail "--quiet and --verbose contradict each other; pass one of them"
    exit 2
  fi
}

# confirm_break_glass OP [REASON...] (S42) — consent for an irreversible operation. `--yes` /
# LIB_ASSUME_YES does NOT answer it. Consent is typing the exact operation name OP on the
# terminal (read from /dev/tty, like confirm; LIB_TEST_ONLY_TTY_DEVICE is the test seam and
# prints a ⚠ line when set), or, unattended, LIB_BREAK_GLASS=OP in the environment (the same
# exact name, never 1 or true). Returns 0 consent, 1 declined or a wrong phrase, 2 no terminal
# and no override. Under --dry-run it prints what it would ask and returns 0. OP and REASON are
# shown masked and with home paths shortened (S40, S93). S91: the frozen infra/security/_helpers.sh
# keeps its own VAR=1 / YES form.
confirm_break_glass() {
  local op="${1:-}"
  [[ -n "${op}" ]] || {
    fail "confirm_break_glass: an operation name is required"; exit 2
  }
  shift
  local reason="$*" tty="${LIB_TEST_ONLY_TTY_DEVICE:-/dev/tty}" answer="" sop="" sreason=""
  _lib_display "${op}"
  _lib_oneline "${REPLY}"
  sop="${REPLY}"
  _lib_display "${reason}"
  _lib_oneline "${REPLY}"
  sreason="${REPLY}"
  if [[ "${DRY_RUN:-false}" == "true" ]]; then
    printf '%s%s⇢ (dry-run) would require break-glass consent: %s%s\n' "$(_lib_ts)" "${C_YEL}" "${sop}" "${C_RST}"
    return 0
  fi
  if [[ "${LIB_BREAK_GLASS:-}" == "${op}" ]]; then
    warn_line "LIB_BREAK_GLASS=${op}: proceeding with an irreversible operation"
    return 0
  fi
  if ! (: <"${tty}") 2>/dev/null; then
    fail "no terminal for break-glass '${op}'; --yes does not cover it: set LIB_BREAK_GLASS=${op} to mean it"
    return 2
  fi
  [[ -z "${LIB_TEST_ONLY_TTY_DEVICE:-}" ]] || warn_line "a test hook (LIB_TEST_ONLY_TTY_DEVICE) answers this prompt"
  {
    printf '%s⚠  IRREVERSIBLE: %s%s\n' "${C_YEL}" "${sop}" "${C_RST}"
    [[ -z "${sreason}" ]] || {
      _lib_mask "${sreason}"
      printf '   %s\n' "${_LM}"
    }
    printf 'type %s to proceed: ' "${sop}"
  } >>"${tty}"
  read -r -e answer <"${tty}" || answer=""
  [[ "${answer}" == "${op}" ]] && return 0
  warn_line "aborted: not confirmed"
  return 1
}

# _lib_lock_dir DIR — creates DIR (umask 077) and, if safe, sets REPLY to its physical path (0);
# else REPLY is the reason (1). Safe: resolved with cd -P, owned by you, mode 700, and its real
# parent owned by you, or by root with the sticky bit (so no one else can swap it), and not writable by group
# or others unless it has the sticky bit.
_lib_lock_dir() {
  local d="$1" rd par u m
  (
    umask 077
    mkdir -p -- "${d}"
  ) 2>/dev/null || true
  rd="$(CDPATH='' cd -P -- "${d}" 2>/dev/null && pwd -P)" || rd=""
  if [[ -z "${rd}" ]]; then
    REPLY="cannot create or enter it"; return 1
  fi
  _lib_stat_om "${rd}" || {
    REPLY="cannot stat it"; return 1
  }
  u="${REPLY% *}"
  m="${REPLY#* }"
  if [[ "${u}" != "${EUID}" ]]; then
    REPLY="not owned by you"; return 1
  fi
  # The rwx digits only: a directory made under a setgid parent inherits that bit, chmod 700 keeps it, and with no
  # group or other rights it gives nobody anything.
  if [[ "${m: -3}" != "700" ]]; then
    REPLY="mode ${m}, not 700; run chmod 700"; return 1
  fi
  par="${rd%/*}"
  [[ -n "${par}" ]] || par="/"
  _lib_stat_om "${par}" || {
    REPLY="cannot stat its parent"; return 1
  }
  u="${REPLY% *}"
  m="${REPLY#* }"
  if [[ "${u}" != "${EUID}" ]] && ! { [[ "${u}" == "0" ]] && ((8#${m} & 8#1000)); }; then
    REPLY="its parent is not yours (or root's with the sticky bit)"; return 1
  fi
  # Others who can write the parent can swap the directory, and a second run would then lock a file of its own.
  # need_secret_file only warns on a group-writable parent, because a refusal there breaks ordinary runs on
  # umask 002 machines. Here a refusal costs nothing: the next candidate directory is tried.
  if ((8#${m} & 8#022)) && (((8#${m} & 8#1000) == 0)); then
    REPLY="its parent (mode ${m}) can be written by group or others; run chmod go-w on it when no other run is active"; return 1
  fi
  REPLY="${rd}"
}

# run_lock NAME (S46) — a non-blocking per-target lock for a script that changes shared state.
# The lock file is NAME.lock in the first safe directory of $XDG_RUNTIME_DIR/<release>-locks,
# $TMPDIR/<release>-locks, $HOME/.cache/<release>/locks (<release> is the name in project.yaml,
# app when it cannot be read; _lib_lock_dir: resolved physically, yours,
# mode 700, an inherited setgid bit is fine, real parent yours or root's with the sticky bit, and not writable by group
# or others unless it has the sticky bit); an unsafe one is skipped with a ⚠
# line, and if none is safe: exit 2 naming the fix. A symlinked lock file is refused too. Once
# the flock is held, the path is checked again (not a symlink, same file as the locked fd), so
# the file checked is the file locked. Nothing in run_lock ever truncates: files are opened
# with <> (create, read-write). The holder line goes through a NEW <> fd that must be the
# locked file (-ef; else a ⚠ line, nothing written, the lock kept), as a fixed-width 255-byte
# line (space padded, plus a newline) at offset 0, so a shorter line leaves no stale bytes.
# Not through /dev/fd/N: macOS/BSD open that as a dup of N (no truncation, append). Only the
# directory and its real parent are vetted: an ancestor above them that others can write can
# still be swapped; at worst the lock is then not shared with your other runs, or an empty
# file is created; no file is ever truncated or overwritten.
# NAME is letters, digits, dot, dash, underscore. The holder writes "PID COMMAND" into the file
# (data only: read back as text, never run). The flock is the truth and the line only
# information, so the line is NOT cleared at release (it ends with the process). When held: a ✗
# line names that PID and command and the call exits 2; if that PID is gone, a child of it still
# holds the lock and the line says how to find it (fuser -v FILE). Children inherit the lock
# while they run (intended: a background job of the holder keeps it). The liveness check is the
# builtin `kill -0`. No exit hook is needed:
# the kernel drops the flock when the last holder ends, on EXIT and on INT/TERM/HUP alike.
# Without flock: exit 127.
run_lock() {
  local name="${1:-}"
  if [[ ! "${name}" =~ ^[A-Za-z0-9._-]+$ ]]; then
    fail "run_lock: bad lock name '${name}'; use letters, digits, dot, dash, underscore"
    exit 2
  fi
  command -v flock >/dev/null 2>&1 || {
    fail "missing tool: flock; install util-linux (flock)"; exit 127
  }
  local dir file fd wfd line pid cmd cand xdg="${XDG_RUNTIME_DIR:-}" project
  # A lock never fails on project.yaml: without a readable name the directory is app's.
  project="$(lib_project_name "${LIB_REPO_ROOT}/project.yaml" 2>/dev/null)" || project=app
  dir=""
  for cand in "${xdg:+${xdg}/${project}-locks}" "${TMPDIR:+${TMPDIR}/${project}-locks}" "${HOME:+${HOME}/.cache/${project}/locks}"; do
    [[ -n "${cand}" ]] || continue
    if _lib_lock_dir "${cand}"; then
      dir="${REPLY}"; break
    fi
    warn_line "lock directory skipped: ${cand}: ${REPLY}"
  done
  if [[ -z "${dir}" ]]; then
    fail "no safe lock directory; set XDG_RUNTIME_DIR to a directory you own (mode 700)"; exit 2
  fi
  file="${dir}/${name}.lock"
  if [[ -L "${file}" ]]; then
    fail "lock file is a symlink: ${file}; remove it"; exit 2
  fi
  exec {fd}<>"${file}" || {
    fail "cannot open lock file ${file}; check the directory"; exit 2
  }
  if ! flock -n "${fd}"; then
    line=""
    IFS= read -r line <"${file}" || true
    line="${line%"${line##*[! ]}"}" # drop the fixed-width padding
    pid="${line%% *}"
    cmd="${line#* }"
    if [[ "${pid}" =~ ^[0-9]+$ ]]; then
      if kill -0 "${pid}" 2>/dev/null; then
        fail "another run holds lock '${name}' (pid ${pid}, ${cmd}); wait for it or stop it"
      else
        _lib_qpath "${file}"
        fail "lock '${name}' is held by a child of pid ${pid} (${cmd}), which has exited; find it with: fuser -v ${REPLY} (or lsof ${REPLY})"
      fi
    else
      fail "another run holds lock '${name}' (holder unknown); wait for it or stop it"
    fi
    exit 2
  fi
  if [[ -L "${file}" || ! "${file}" -ef "/dev/fd/${fd}" ]]; then
    fail "lock file changed while opening: ${file}; remove it and rerun"; exit 2
  fi
  if ! exec {wfd}<>"${file}"; then
    warn_line "lock '${name}' held; holder line not written: cannot reopen ${file}"; return 0
  fi
  if [[ "/dev/fd/${wfd}" -ef "/dev/fd/${fd}" ]]; then
    LC_ALL=C printf '%-255.255s\n' "$$ ${0##*/}" >&"${wfd}"
  else
    warn_line "lock '${name}' held; holder line not written: ${file} is no longer the locked file"
  fi
  exec {wfd}>&-
}

# retry [-n N] [-d S] [-t S] -- CMD... (S52/S53) — runs CMD up to N times (default 3; long forms
# --attempts, --delay, --timeout, each needing a value). Between attempts it waits S seconds
# (whole, default 1), doubling each time with the 300 s cap applied at every step;
# LIB_RETRY_SLEEP replaces `sleep` (tests set it to `:`). -t wraps each attempt in
# `timeout --foreground -k 5 S` (so Ctrl-C reaches CMD; CMD must be an external command; no
# timeout(1): exit 127 up front). Each failed attempt is logged with warn_line (arguments
# masked, then quoted). Returns CMD's last status; it stops at once on 2 (misuse), 126, 127
# and 128+ (a signal, including INT/TERM): a retry cannot fix them. A shell function as CMD runs
# without errexit, so it must `return` its status explicitly. With --foreground, grandchildren of
# CMD can outlive -t (T6 note for retry.sh). retry arms the cleanup registry (exit_hook_add true,
# S51) on its first call when the script has none of its own EXIT/INT/TERM/HUP traps, so an
# INT/TERM ends the script even when CMD traps it and exits 1. A script with its own INT trap
# already stops after the attempt; one with only an EXIT trap keeps the limit that a CMD which
# traps INT and exits normally is retried. For idempotent reads only (S53):
# never wrap an apply, create, delete, patch or upgrade. Misuse of retry itself: exit 2.
retry() {
  local n=3 d=1 t="" sleeper="${LIB_RETRY_SLEEP:-sleep}" i rc=0 rt_cmd="" arg quoted wait
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -n | --attempts | -d | --delay | -t | --timeout)
        if [[ $# -lt 2 ]]; then
          fail "retry: $1 needs a value; usage: retry [-n N] [-d S] [-t S] -- CMD..."; exit 2
        fi
        case "$1" in -n | --attempts) n="$2" ;; -d | --delay) d="$2" ;; *) t="$2" ;; esac
        shift 2
        ;;
      --)
        shift; break
        ;;
      *)
        fail "retry: unexpected '$1'; usage: retry [-n N] [-d S] [-t S] -- CMD..."; exit 2
        ;;
    esac
  done
  if [[ ! "${n}" =~ ^[1-9][0-9]*$ || ! "${d}" =~ ^[0-9]+$ || (-n "${t}" && ! "${t}" =~ ^[1-9][0-9]*$) || $# -eq 0 ]]; then
    fail "retry: need whole numbers and a command; usage: retry [-n N] [-d S] [-t S] -- CMD..."
    exit 2
  fi
  if [[ ${#_LIB_EXIT_HOOKS[@]} -eq 0 ]]; then # arm the registry only when the script has no trap of its own
    local tr own=0
    local traps
    traps="$(trap -p EXIT INT TERM HUP)" # in $(...) bash still lists the parent's traps
    while IFS= read -r tr; do [[ -z "${tr}" || "${tr}" == "trap -- '' "* ]] || own=1; done <<<"${traps}"
    [[ ${own} -eq 1 ]] || exit_hook_add true
  fi
  if [[ -n "${t}" ]]; then
    command -v timeout >/dev/null 2>&1 || {
      fail "missing tool: timeout; install coreutils (timeout)"; exit 127
    }
  fi
  for arg in "$@"; do # mask each argument, then quote it (as lib_err_trap does)
    if [[ ${#_LIB_REDACT_VALUES[@]} -gt 0 ]]; then arg="$(printf '%s' "${arg}" | redact_stream)"; fi
    printf -v quoted '%q' "${arg}"
    rt_cmd+="${quoted//\\\*\\\*\\\*/***} "
  done
  rt_cmd="${rt_cmd% }"
  wait=${d}
  [[ ${wait} -le 300 ]] || wait=300
  for ((i = 1; i <= n; i++)); do
    if [[ -n "${t}" ]]; then
      timeout --foreground -k 5 "${t}" "$@" && rc=0 || rc=$?
    else "$@" && rc=0 || rc=$?; fi
    [[ ${rc} -ne 0 ]] || return 0
    if [[ ${rc} -eq 2 || ${rc} -eq 126 || ${rc} -eq 127 || ${rc} -ge 128 ]]; then
      warn_line "attempt ${i}/${n} failed (exit ${rc}, not retried): ${rt_cmd}"
      return "${rc}"
    fi
    if [[ ${i} -lt ${n} ]]; then
      warn_line "attempt ${i}/${n} failed (exit ${rc}); retrying in ${wait}s: ${rt_cmd}"
      ${sleeper} "${wait}"
      wait=$((wait * 2))
      [[ ${wait} -le 300 ]] || wait=300
    else
      warn_line "attempt ${i}/${n} failed (exit ${rc}); giving up: ${rt_cmd}"
    fi
  done
  return "${rc}"
}
