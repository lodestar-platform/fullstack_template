#!/usr/bin/env bash
# _skeleton.sh: copy this file to start a script (rename it; the name starts with an area word, then a verb). Every convention
# shows once; delete what the new script does not need. It fetches one page into a temp folder and prints its size.
# Usage: scripts/_skeleton.sh [--dry-run] [--yes] [--url URL]
#        scripts/_skeleton.sh --help
# Environment: SKELETON_URL (the page to fetch; --url wins), NO_COLOR
# Exit codes: 0 done (also --help and --dry-run), 1 the fetch failed or was declined, 2 wrong arguments, 127 a tool is missing
# S03: strict mode comes first; a script that must run without -e says why in a "standard S03" comment instead.
set -Eeuo pipefail
# S04, S05: one library, sourced from this folder. It stops with exit 2 under a bash older than 4, so no check is needed here.
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

# S10: --help prints usage on stdout and exits 0; parse_common_flags calls usage for it.
usage() {
  cat <<'EOS'
_skeleton.sh: fetch one page into a temp folder and print its size.

Usage: scripts/_skeleton.sh [--dry-run] [--yes] [--url URL]
       scripts/_skeleton.sh --help

  --url URL   the page to fetch (default: SKELETON_URL, else https://example.com/)
  --dry-run   print the fetch and run nothing
  --yes       do not ask before fetching
  --help      this text
EOS
}

# S11: the common flags (--help, --dry-run, --yes, --quiet) are parsed by the library; the script's own flags are read next.
parse_common_flags "$@"
set -- "${LIB_ARGS[@]+"${LIB_ARGS[@]}"}"
url="${SKELETON_URL:-https://example.com/}"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --url)
      [[ $# -ge 2 ]] || {
        usage >&2; exit 2
      }
      url="$2"
      shift 2
      ;;
    *)
      usage >&2; exit 2
      ;; # an unknown option prints usage on stderr and exits 2
  esac
done

# S30: guards come first, before anything changes: every tool the script calls (exit 127 when one is missing).
need_tool curl

# S51: a temp folder is removed at exit through the cleanup registry, never through a trap of the script's own.
tmp="$(mktemp -d)"
exit_hook_add rm -rf "${tmp}"

# confirm asks first (--yes skips it, --dry-run never asks); 1 declined, 2 no terminal and no --yes.
confirm "Fetch ${url}?" || exit "$?"

# A command that changes or reads the outside goes through run (it only prints under --dry-run), and a network call (S54)
# carries its limits: --max-time for the whole call, --connect-timeout for the first answer.
log_step "fetch ${url}"
run curl --fail --silent --show-error --max-time 30 --connect-timeout 10 --output "${tmp}/page" "${url}"

# Under --dry-run nothing was fetched, so nothing is read back.
if [[ "${DRY_RUN:-false}" != "true" ]]; then
  log_ok "fetched $(wc -c <"${tmp}/page") bytes"
fi
