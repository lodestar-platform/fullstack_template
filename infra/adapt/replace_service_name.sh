#!/usr/bin/env bash
# Deprecated name, kept until the next minor release (CHANGELOG Deprecated): use infra/adapt/replace-service-name.sh.
printf '%s\n' "⚠ infra/adapt/replace_service_name.sh is deprecated and goes at the next minor release: use infra/adapt/replace-service-name.sh" >&2
exec bash "$(dirname -- "$0")/replace-service-name.sh" "$@"
