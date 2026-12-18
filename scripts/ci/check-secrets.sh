#!/usr/bin/env bash
# =============================================================================
# CI Check: Validate Secret Templates
# =============================================================================
# Ensures that Secret templates contain only placeholder values and not real secrets. Fails the CI job
# if a real value is detected. Run it from the repository root; it scans the current folder.
#
# This script lists every *.yaml and *.yml file (any letter case) outside VCS, build caches, .tools and
# .worktrees, and prints the summary. scripts/ci/check_secrets.py reads them (python3 -I, standard
# library only; no python3 is exit 127). It reads text by lines and indentation, and renders nothing.
#
# What is read: a file whose name holds "secret", or that has a `kind: Secret` line (any indentation,
# with or without a dash, quotes or a comment behind it). In it, a document is checked when a kind: line at
# its lowest indentation is Secret (another kind beside it in an if/else does not take it out) or when
# it names no kind; in a kind List, an item whose own kind is Secret. In it, every value under its
# stringData: and data: maps (quoted or not), at the indentation of kind:. A flow map
# (stringData: {…}) passes only when empty or only placeholders; one key per line is the form that can
# be checked.
#
# A value passes when it is empty, null or ~, a REPLACE_WITH_* placeholder, or holds a Helm template
# expression ({{ … }}) that renders it from the chart's values. With an expression, the text left
# beside it counts: a URL's user information (the part between the first colon and the @) must be
# empty, and a key that names a secret (PASSWORD, PASSWD, PASS, PWD, TOKEN, SECRET, KEY, DSN or
# CREDENTIAL, any letter case) must have nothing beside the expression and no quoted real value
# inside it (a default, coalesce or ternary argument, the first word, the only argument of print,
# printf or quote). Each line of a multi-line value is checked on its own.
#
# A hit is reported by file and line only. The CI log is public to anyone who can read the run, and on
# a line inside a multi-line value even the text before a colon is part of the value. A file that
# cannot be read fails the check with its name.
# =============================================================================

set -euo pipefail

echo "== Checking secret templates for real values =="

if ! command -v python3 >/dev/null 2>&1; then
  echo "::error::check-secrets: python3 is missing, so nothing was checked" >&2
  exit 127
fi
reader="$(dirname "${BASH_SOURCE[0]}")/check_secrets.py"

# The file list is written to a temp file first, so a find failure (an unreadable directory) is seen
# and fails the check instead of leaving files unread. NUL-separated names are whitespace-safe (P-L4).
list="$(mktemp)"
find_err="$(mktemp)"
trap 'rm -f "$list" "$find_err"' EXIT
find_rc=0
find . \
  \( \
     -name .git -o \
     -name node_modules -o \
     -name .venv -o \
     -name .ruff_cache -o \
     -name .pytest_cache -o \
     -name .mypy_cache -o \
     -name .tools -o \
     -name .worktrees \
  \) -prune -o \
  -type f \( -iname '*.yaml' -o -iname '*.yml' -o -iname '*.tpl' \) -print0 >"$list" 2>"$find_err" || find_rc=$?
if ((find_rc != 0)); then
  msg="$(tr '\n' ' ' <"$find_err")"
  echo "::error::check-secrets: find failed (exit $find_rc), so not every file was checked: ${msg% }" >&2
  exit 1
fi

rc=0
python3 -I "$reader" <"$list" || rc=$?

case "$rc" in
  0)
    echo "✅ All secret templates contain only placeholder values."
    ;;
  12)
    echo "No secret files found. Skipping check."
    ;;
  10)
    echo ""
    echo "❌ Secret validation FAILED. Real values detected in secret templates."
    echo "   Please use placeholder values (REPLACE_WITH_*) or sealed-secrets/ESO."
    exit 1
    ;;
  11)
    echo ""
    echo "❌ Secret validation FAILED. A file could not be read, so it was not checked."
    exit 1
    ;;
  *)
    echo "::error::check-secrets: the reader failed (exit $rc), so nothing was checked" >&2
    exit 1
    ;;
esac
exit 0
