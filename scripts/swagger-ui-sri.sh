#!/usr/bin/env bash
# Print the version and the two Subresource Integrity hashes for a swagger-ui-dist release.
# Usage: scripts/swagger-ui-sri.sh 5.35.1
# Paste the output into src/your_service_name/backend/api/docs_page.py (wiki/backend-architecture.md).
# Fails (non-zero, nothing printed) when a download fails or a hash is empty: no hash of an empty or error body.
# stdout is exactly three lines, printed only after both downloads are done; every message goes to stderr.
# Exit codes: 0 done, 1 a download or a hash failed, 2 usage (no version, a second argument, not an exact 5.x.y),
# 127 curl or openssl is missing, 129/130/143 stopped by HUP, INT or TERM. --help (or -h) as the only argument: this text, exit 0.
set -Eeuo pipefail
[[ $# -eq 1 && ("$1" == -h || "$1" == --help) ]] && {
  sed -n '2,8p' "$0"; exit 0
}
# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

usage() { echo "usage: swagger-ui-sri.sh <swagger-ui-dist version, for example 5.35.1>" >&2; }
[[ $# -eq 1 ]] || {
  usage; exit 2
}
version="$1"
[[ "${version}" =~ ^5\.[0-9]+\.[0-9]+$ ]] || {
  fail "not an exact 5.x.y version: ${version}"
  usage; exit 2
}
need_tool curl openssl

# mktemp runs here, in the main shell, and is checked; the file is removed on exit and on a signal.
body="$(mktemp)" || die "cannot create a temporary file"
exit_hook_add rm -f "${body}"

sri() {
  # `|| return 1`: this runs inside $(...), where set -e does not reach, so a partial body is never hashed.
  # Retry, connect timeout and stall limit are the values scripts/tools.sh uses; --max-time caps each attempt at 120 s.
  curl -fsS --proto '=https' --tlsv1.2 --retry 3 --retry-connrefused --connect-timeout 15 --max-time 120 \
    --speed-limit 1024 --speed-time 30 -o "${body}" "https://cdn.jsdelivr.net/npm/swagger-ui-dist@${version}/$1" || return 1
  [[ -s "${body}" ]] || {
    fail "empty download: $1"; return 1
  }
  openssl dgst -sha384 -binary <"${body}" | openssl base64 -A
}

css="$(sri swagger-ui.css)"
[[ -n "${css}" ]] || die "empty hash for swagger-ui.css"
js="$(sri swagger-ui-bundle.js)"
[[ -n "${js}" ]] || die "empty hash for swagger-ui-bundle.js"

echo "SWAGGER_UI_VERSION = \"${version}\""
echo "SWAGGER_UI_CSS_SRI = \"sha384-${css}\""
echo "SWAGGER_UI_JS_SRI  = \"sha384-${js}\""
