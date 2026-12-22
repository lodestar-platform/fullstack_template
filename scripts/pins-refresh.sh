#!/usr/bin/env bash
# Refresh (default) or check (--check, read-only) the pinned checksums against the vendors' published
# ones; see scripts/pins_refresh.py. Usage: pins-refresh.sh [--check] [--base REF] [name...] | -h | --help
# Exit codes: 0 all pins match (or --help), 1 a difference or an error, 2 a bad command line, 127 a tool is missing (uv, python3).
set -Eeuo pipefail
case "${1:-}" in -h | --help)
  sed -n '2,4p' "$0"; exit 0
  ;;
esac
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
exec python3 -I "${REPO_ROOT}/scripts/pins_refresh.py" "$@"
