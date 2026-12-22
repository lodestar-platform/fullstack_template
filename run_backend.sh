#!/usr/bin/env bash
# Deprecated name, kept until the next minor release (CHANGELOG Deprecated): use run-backend.sh.
printf '%s\n' "⚠ run_backend.sh is deprecated and goes at the next minor release: use run-backend.sh" >&2
p=$0
while [ -L "${p}" ]; do
  l=$(readlink -- "${p}")
  case ${l} in /*) p=${l} ;; *) p=$(dirname -- "${p}")/${l} ;; esac
done
exec bash "$(dirname -- "${p}")/run-backend.sh" "$@"
