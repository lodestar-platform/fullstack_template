#!/usr/bin/env bash
# Refresh (default) or check (--check, read-only) the pinned checksums against the vendors' published
# ones; see scripts/pins_refresh.py. Usage: pins-refresh.sh [--check] [--base REF] [name...]
# Exit: 0 all pins match, 1 a difference or an error, 2 a bad command line, 127 a tool is missing (uv, python3).
set -Eeuo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
exec python3 -I "$REPO_ROOT/scripts/pins_refresh.py" "$@"
