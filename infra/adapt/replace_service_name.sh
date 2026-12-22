#!/usr/bin/env bash
# Deprecated name, kept until the next minor release (CHANGELOG Deprecated): use infra/adapt/replace-service-name.sh.
# Usage: infra/adapt/replace_service_name.sh [options]   (the options of replace-service-name.sh; --help is passed on to it)
# Exit codes: the code of replace-service-name.sh, which this script runs in its place (exec); see its --help.
# Callers may use sh, and the sh of Ubuntu 24.04 has no pipefail: reach bash first.
if [ -z "${BASH_VERSION:-}" ]; then exec bash "$0" "$@"; fi
set -Eeuo pipefail
printf '%s\n' "⚠ infra/adapt/replace_service_name.sh is deprecated and goes at the next minor release: use infra/adapt/replace-service-name.sh" >&2
p=$0
while [ -L "${p}" ]; do
  l=$(readlink -- "${p}")
  case ${l} in /*) p=${l} ;; *) p=$(dirname -- "${p}")/${l} ;; esac
done
exec bash "$(dirname -- "${p}")/replace-service-name.sh" "$@"
