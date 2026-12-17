#!/usr/bin/env bash
# =============================================================================
# CI Check: Validate Secret Templates
# =============================================================================
# Ensures that secret template files contain only placeholder values and not
# real secrets. Fails the CI job if a real value is detected.
#
# What is read: every *secret*.yaml and *secret*.yml (any letter case) outside VCS and build caches;
# in each, every YAML document whose kind is Secret or that names no kind (an ExternalSecret, a
# SecretStore or a ConfigMap is skipped); in it, every value under the top-level stringData: and data:
# maps. A value passes when it is empty, null or ~, a REPLACE_WITH_* placeholder, or holds a Helm
# template expression ({{ … }}) that renders it from the chart's values. Anything else is a real
# value, whatever its first character. Each line of a multi-line value is checked on its own.
#
# A hit is reported by file and line only. The CI log is public to anyone who can read the run, and on
# a line inside a multi-line value even the text before a colon is part of the value.
# =============================================================================

set -euo pipefail

echo "== Checking secret templates for real values =="

FOUND=0
FAILED=0

# is_placeholder VALUE: 0 when VALUE (unquoted, trimmed) may stay in a committed template. A placeholder
# is one word (REPLACE_WITH_DB_PASSWORD): text after it would be a real value.
is_placeholder() {
  local value="$1"
  [[ -z "$value" || "$value" == "null" || "$value" == "~" ]] && return 0
  [[ "$value" =~ ^REPLACE_WITH_[A-Za-z0-9_.-]*$ ]] && return 0
  [[ "$value" == *"{{"*"}}"* ]] && return 0
  return 1
}

# trim TEXT: TEXT without leading and trailing whitespace.
trim() {
  local text="$1"
  text="${text#"${text%%[![:space:]]*}"}"
  printf '%s' "${text%"${text##*[![:space:]]}"}"
}

# unquote VALUE: the text inside a "…" or '…' value (up to its first closing quote, so a quote in a
# trailing comment cannot extend it), or a plain value without a trailing " # comment", trimmed. Anything
# else (an unterminated quote, an escaped quote, text after the closing quote) comes back as it is,
# quote included, and is never a placeholder.
unquote() {
  local value re_double re_single
  value="$(trim "$1")"
  re_double='^"([^"]*)"[[:space:]]*(#.*)?$'
  re_single="^'([^']*)'[[:space:]]*(#.*)?\$"
  if [[ "$value" =~ $re_double || "$value" =~ $re_single ]]; then
    value="${BASH_REMATCH[1]}"
  elif [[ "$value" == \#* ]]; then
    value=""
  elif [[ "$value" != [\"\']* ]]; then
    value="${value%%[[:space:]]#*}"
  fi
  trim "$value"
}

# report FILE LINE: one real value, named by its file and line only.
report() {
  echo "❌ ERROR: Real value detected in $1:"
  echo "   $1:$2: (value hidden)"
  echo "   Secrets must use placeholder pattern: REPLACE_WITH_*"
  echo "   Or use sealed-secrets/External Secrets Operator."
}

# check_file FILE: report every real value in FILE's Secret documents; returns 1 when there is one,
# and 2 when FILE cannot be read (a file the check cannot read is not a file it has checked).
check_file() {
  local file="$1" lines=() line n i kind="" block=0 key_indent=-1 lead value hits=() hit failed=0
  local re_kind="^kind:[[:space:]]*[\"']?([A-Za-z]+)"
  local re_map='^(stringData|data):(.*)$'
  local re_key='^[[:space:]]*[^[:space:]#][^:]*:([[:space:]]+(.*))?$'
  local re_block_scalar='^[|>][-+0-9]*([[:space:]]+#.*)?$'
  if ! mapfile -t lines 2>/dev/null <"$file"; then
    echo "::error::check-secrets: cannot read $file, so it was not checked" >&2
    return 2
  fi
  for ((i = 0; i <= ${#lines[@]}; i++)); do
    # The end of the file ends the last document, like a --- line.
    if ((i == ${#lines[@]})); then line="---"; else line="${lines[i]%$'\r'}"; fi
    n=$((i + 1))

    # A document ends at ---: its hits count only if it is a Secret or names no kind.
    if [[ "$line" =~ ^---([[:space:]]|$) ]]; then
      if [[ -z "$kind" || "$kind" == "Secret" ]] && ((${#hits[@]} > 0)); then
        for hit in "${hits[@]}"; do report "$file" "$hit"; done
        failed=1
      fi
      kind="" block=0 key_indent=-1 hits=()
      continue
    fi
    [[ "$line" =~ $re_kind ]] && kind="${BASH_REMATCH[1]}"

    # The top-level stringData: and data: maps. An inline map ({K: v}) on the same line is checked as one
    # value: only an empty one ({}), null or ~ passes.
    if [[ "$line" =~ $re_map ]]; then
      value="$(unquote "${BASH_REMATCH[2]}")"
      if [[ -z "$value" ]]; then
        block=1 key_indent=-1
      else
        block=0
        [[ "$value" =~ ^\{[[:space:]]*\}$ ]] || is_placeholder "$value" || hits+=("$n")
      fi
      continue
    fi
    ((block)) || continue

    # The map ends at the next top-level key; a template line ({{- end }}) or a comment does not end it.
    if [[ "$line" =~ ^[^[:space:]#{] ]]; then
      block=0
      continue
    fi
    [[ "$line" =~ ^[[:space:]]*$ ]] && continue
    [[ "$line" =~ ^[[:space:]]*\{\{.*\}\}[[:space:]]*$ ]] && continue

    # The map's keys sit at the indent of its first entry. A deeper line belongs to a multi-line value
    # (a block scalar or a continuation) and is checked whole; there a # starts text, not a comment.
    lead="${line%%[![:space:]]*}"
    if ((key_indent >= 0 && ${#lead} > key_indent)); then
      is_placeholder "$(trim "$line")" || hits+=("$n")
      continue
    fi
    [[ "$line" =~ ^[[:space:]]*# ]] && continue
    ((key_indent < 0)) && key_indent=${#lead}

    # One of the map's own keys: KEY: VALUE. A block scalar's lines follow it and are checked above.
    # Anything else is not a value a Secret can hold, so it is not trusted.
    if [[ "$line" =~ $re_key ]]; then
      value="${BASH_REMATCH[2]}"
      [[ "$value" =~ $re_block_scalar ]] && continue
      is_placeholder "$(unquote "$value")" || hits+=("$n")
    else
      hits+=("$n")
    fi
  done
  return "$failed"
}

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
     -name .mypy_cache \
  \) -prune -o \
  -type f \( -iname '*secret*.yaml' -o -iname '*secret*.yml' \) -print0 >"$list" 2>"$find_err" || find_rc=$?
if ((find_rc != 0)); then
  msg="$(tr '\n' ' ' <"$find_err")"
  echo "::error::check-secrets: find failed (exit $find_rc), so not every file was checked: ${msg% }" >&2
  exit 1
fi

while IFS= read -r -d '' secret_file; do
  FOUND=1
  echo "Checking: $secret_file"
  check_file "$secret_file" || FAILED=1
done <"$list"

if [[ "$FOUND" -eq 0 ]]; then
  echo "No secret files found. Skipping check."
  exit 0
fi

if [[ $FAILED -eq 1 ]]; then
  echo ""
  echo "❌ Secret validation FAILED. Real values detected in secret templates."
  echo "   Please use placeholder values (REPLACE_WITH_*) or sealed-secrets/ESO."
  exit 1
fi

echo "✅ All secret templates contain only placeholder values."
exit 0
