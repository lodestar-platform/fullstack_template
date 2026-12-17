#!/usr/bin/env bash
# Deprecated name, kept until the next minor release (CHANGELOG Deprecated): use run-backend.sh.
printf '%s\n' "⚠ run_backend.sh is deprecated and goes at the next minor release: use run-backend.sh" >&2
exec bash "$(dirname -- "$0")/run-backend.sh" "$@"
