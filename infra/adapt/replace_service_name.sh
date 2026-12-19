#!/usr/bin/env bash
# Deprecated name, kept until the next minor release (CHANGELOG Deprecated): use infra/adapt/replace-service-name.sh.
set -Eeuo pipefail
printf '%s\n' "⚠ infra/adapt/replace_service_name.sh is deprecated and goes at the next minor release: use infra/adapt/replace-service-name.sh" >&2
p=$0; while [ -L "$p" ]; do l=$(readlink -- "$p"); case $l in /*) p=$l ;; *) p=$(dirname -- "$p")/$l ;; esac; done
exec bash "$(dirname -- "$p")/replace-service-name.sh" "$@"
