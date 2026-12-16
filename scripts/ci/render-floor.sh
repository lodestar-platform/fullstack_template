#!/usr/bin/env bash
# render-floor.sh — fail when a render holds fewer resources than a floor (a render that produced
# nothing validates clean, so the schema check alone would pass it).
#
# Reads the rendered YAML on stdin and counts its top-level `kind:` lines, one per document.
# Usage: helm template ... | render-floor.sh MIN [NAME]
set -Eeuo pipefail
(( $# >= 1 )) || { echo "usage: render-floor.sh MIN [NAME]" >&2; exit 2; }
min="$1" name="${2:-the render}"
count="$(grep -c '^kind:' || true)"
if (( count < min )); then
  echo "render-floor: $name has $count resources, below the floor of $min: the render lost objects (or the floor needs lowering on purpose)" >&2
  exit 1
fi
echo "render-floor: $name has $count resources (floor $min)"
