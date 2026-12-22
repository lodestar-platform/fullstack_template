#!/usr/bin/env bash
# infra/security/local/lib/ui.sh
# Sourced by devsec.sh and report.sh; never run.
# =============================================================================
# The local runner's ONE presentation layer (devsec.sh, report.sh).
#
# The shared runtime (_helpers.sh) already provides colour + logging helpers and
# degrades them cleanly (NO_COLOR / non-TTY / dumb TERM -> empty colour vars, so
# piped CI logs stay clean text). This layer sits *on top* of that contract and
# is the single place the local runner decides how its output looks, so every
# command and every view shares one vocabulary instead of each site inventing an
# ad-hoc printf. That is the "centralized" goal: change the look in one file.
#
# Why a library of its own, not scripts/lib/common.sh: the frozen _helpers.sh is a contract that
# adopted services carry, so the folder's code builds on it and sources nothing outside the folder.
#
# It only affects the LOCAL process. The seven CI scripts run as their own
# subprocesses (invoked verbatim) and keep the frozen styling byte-for-byte —
# the CI log must not change just because the laptop experience is prettier.
#
# Design rules (production-grade CLI UX, restrained not decorative):
#   - Colour is borrowed from the frozen palette, so it degrades in lock-step
#     with the frozen helpers — never a stray escape on CI or in a pipe.
#   - Meaning never relies on colour alone: every status carries a glyph, so a
#     colourblind reader — or a grepped log with the colour stripped — still
#     sees pass vs warn vs fail. (The one thing the runner is asked to make
#     easy to find is "which command actually ran", so that line gets its own
#     colour + bold + a glyph and jumps out of a long run.)
#   - No new dependencies: pure bash + printf, like the rest of the runner, so
#     it runs on any laptop out of the box (Linux / macOS, any UTF-8 terminal).
# =============================================================================

# ---------- palette (self-contained, so the layer works standalone) ----------
# Borrow the shared runtime's palette when it is already active (devsec.sh
# sources _helpers.sh first, which sets these from the same rule), otherwise
# compute it here — so the layer also works from a script that does not source
# the runtime, e.g. the read-only report.sh. Either way the rule is identical to
# the frozen one: no colour under NO_COLOR, when stdout is not a TTY (piped /
# CI), or on a "dumb" terminal — so piped logs stay clean text everywhere.
if [[ -z "${RESET:-}" ]]; then
  if [[ -n "${NO_COLOR:-}" || ! -t 1 || "${TERM:-dumb}" == "dumb" ]]; then
    RED=""
    GREEN=""
    YELLOW=""
    BLUE=""
    DIM=""
    RESET=""
  else
    RED="$(printf '\033[31m')"
    GREEN="$(printf '\033[32m')"
    YELLOW="$(printf '\033[33m')"
    BLUE="$(printf '\033[34m')"
    DIM="$(printf '\033[2m')"
    RESET="$(printf '\033[0m')"
  fi
fi

# Extra emphasis, derived from the palette above: when colour is off, RESET is
# "" and these become "" too (clean text on CI).
if [[ -n "${RESET}" ]]; then
  BOLD="$(printf '\033[1m')"
  CYAN="$(printf '\033[36m')"
else
  BOLD=""
  CYAN=""
fi

# Glyphs. UTF-8 (the runner already emits box-drawing + ⇢ / ⚠ elsewhere), kept
# as variables so the set lives in one place. Plain by construction (rendered
# via %s, never colourized) so each is legible with the colour stripped.
G_INFO="•"
G_OK="✓"
G_WARN="!"
G_FAIL="✗"
G_RUN="▶"

# _ui::ts — the frozen runtime's "[HH:MM:SS] " prefix when it was sourced before
# us (devsec.sh has it); nothing otherwise (a standalone sourcer such as
# report.sh may not), so this layer degrades gracefully either way.
_ui::ts() { if command -v _ts >/dev/null 2>&1; then _ts; fi; }

# _ui::mask TEXT — set _SM to TEXT with every secret registered in _helpers.sh replaced by ***
# (helpers_redact_add). Without _helpers.sh, or with nothing registered, _SM is TEXT as it is.
_ui::mask() { if declare -F _sec_mask >/dev/null; then _sec_mask "$1"; else _SM="$1"; fi; }

# ---------- semantic status helpers (replace the frozen success/warn/error; log and _show_run stay the frozen versions)
# Each mirrors the frozen helper's format and stream exactly, adding one glyph
# so the status is visible without colour. warn/error go to stderr (as before).

# ui::info MSG — context line (blue, no glyph: it is background, not a verdict).
ui::info() {
  _ui::mask "$*"
  printf '%b%s%s%b\n' "${BLUE}" "$(_ui::ts)" "${_SM}" "${RESET}"
}

# ui::ok MSG — a positive status / verdict. Every ui:: print function hides a registered secret.
ui::ok() {
  _ui::mask "$*"
  printf '%b%s%s %s%b\n' "${GREEN}" "$(_ui::ts)" "${G_OK}" "${_SM}" "${RESET}"
}

# ui::warn MSG — a warning or advisory gap (SKIPPED, no-SBOM, validation error).
ui::warn() {
  _ui::mask "$*"
  printf '%b%s%s %s%b\n' "${YELLOW}" "$(_ui::ts)" "${G_WARN}" "${_SM}" "${RESET}" >&2
}

# ui::err MSG — an error.
ui::err() {
  _ui::mask "$*"
  printf '%b%s%s %s%b\n' "${RED}" "$(_ui::ts)" "${G_FAIL}" "${_SM}" "${RESET}" >&2
}

# ui::run CMD [ARG...] — the command about to execute (ui::show_run is the restyled run echo devsec.sh uses,
# not an override). Bold + distinct colour + glyph so it is the easiest line to find in
# a long run. Suppressed under --dry-run, where `run` already echoes the argv.
ui::run() {
  _ui::mask "$*"
  printf '%b%s%s %s%b\n' "${BOLD}${CYAN}" "$(_ui::ts)" "${G_RUN}" "${_SM}" "${RESET}"
}

# ---------- overrides (local process only) ------------------------------------
# Sourced after _helpers.sh, so these win for the rest of this process. The CI
# subprocesses have their own copy of the frozen helpers and are unaffected.

# ui::show_run CMD [ARG...] — the step's command line; was the frozen _show_run
# (blue "$ ..."). Only devsec.sh calls it, so it has no alias.
# S91: DRY_RUN is set by the caller
ui::show_run() {
  : "${DRY_RUN?set by _helpers.sh}"
  [[ "${DRY_RUN}" == "true" ]] && return 0
  ui::run "$@"
}

# success/warn/error stay as one-line aliases: the frozen _helpers.sh functions that run in
# this shell (pass, fail, skipped, die, confirm, the summary) call them by these names.
# success MSG — same as ui::ok.
success() { ui::ok "$*"; }
# warn MSG — same as ui::warn.
warn() { ui::warn "$*"; }
# error MSG — same as ui::err.
error() { ui::err "$*"; }
# die() is left as the frozen `error "$*"; exit 2` — it now calls our ui::err, so
# a fatal error prints the ✗ glyph and still exits 2.

# ui::hdr LABEL — a section header for the read-only views (report.sh). Reuses the
# runner's colour + degradation so the two surfaces share one vocabulary.
ui::hdr() {
  _ui::mask "$1"
  printf '\n%s%s== %s ==%s\n' "${BOLD}${CYAN}" "${RESET}" "${_SM}" "${RESET}"
}

# ui::absent MSG — a muted placeholder for an output the pipeline has not produced
# yet (report.sh). Dim, so "not run yet" is visibly quieter than a verdict.
ui::absent() {
  _ui::mask "$1"
  printf '  %s%s %s%s\n' "${DIM}" "${G_INFO}" "${_SM}" "${RESET}"
}
