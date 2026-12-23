#!/usr/bin/env bash
# infra/adapt/adopt.sh
# =============================================================================
# Config-driven template adoption: writes the project's name to project.yaml, and the domain,
# registry, repository and code owner into the files of infra/adapt/identity-files.txt
# (adopt_stamp.py). Nothing is moved, renamed or added and no code is rewritten. The first run also
# writes .template-version, the template release this copy was made from, and starts the copy's own
# version line (wiki/template-upgrades.md).
# Re-execs under bash, reads and checks adopt.conf, and forwards --dry-run.
#
# Usage:
#   infra/adapt/adopt.sh            # apply adopt.conf
#   infra/adapt/adopt.sh --dry-run  # preview (touches nothing)
#   infra/adapt/adopt.sh -h         # usage
#
# Dry-run first. Real runs back up every touched file to .adapt-backup/<timestamp>/ (gitignored)
# before writing. SERVICE_NAME must be a lowercase identifier [a-z][a-z0-9_]*. adopt.conf is read as
# data, never run: comments, blank lines and KEY="value" lines only.
# =============================================================================
if [ -z "${BASH_VERSION:-}" ]; then exec bash "$0" "$@"; fi
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
PYTHON="${PYTHON:-python3}"

usage() {
  cat <<'EOF'
Usage: infra/adapt/adopt.sh [--dry-run] [-h|--help]

Adopts the template from infra/adapt/adopt.conf (or the file ADOPT_CONF names): the project's name
in project.yaml (SERVICE_NAME with - for _), then the domain, the registry and, when set, the
repository and the code owner, in the files of infra/adapt/identity-files.txt. No file is moved or
renamed. Run it again with other values to replace the earlier ones.

  --dry-run   preview the changes; nothing is written
  -h, --help  this help

A real run backs up every file it touches to .adapt-backup/<timestamp>/ first.

Exit codes: 0 done (also --help); 1 the config is missing or invalid, or a file cannot be written;
2 an unknown argument; 127 python3 is missing.
EOF
}

# ---- Arguments (before anything is read or written) -------------------------
DRY_RUN="false"
for arg in "$@"; do
  case "${arg}" in
    --dry-run) DRY_RUN="true" ;;
    -h | --help)
      usage
      exit 0
      ;;
    # The options of the 4.x rename script.
    -o | --old-name | -n | --new-name | -r | --root | --include-exts | --exclude-dirs | -b | --backup-dir)
      echo "ERROR: ${arg} is gone: set SERVICE_NAME in infra/adapt/adopt.conf and run infra/adapt/adopt.sh, which reads the current name from the files." >&2
      exit 2
      ;;
    *)
      echo "ERROR: unknown argument: ${arg}" >&2
      usage >&2
      exit 2
      ;;
  esac
done

# ---- Load the config (the single edit point) -------------------------------
CONF="${ADOPT_CONF:-${SCRIPT_DIR}/adopt.conf}"
if [ ! -f "${CONF}" ]; then
  echo "ERROR: adoption config not found: ${CONF}" >&2
  echo "       create it (copy ${SCRIPT_DIR}/adopt.conf) and set SERVICE_NAME / DOMAIN / REGISTRY" >&2
  exit 1
fi
# The config is read as data, never run (sourcing it would run any command planted in it, even under
# --dry-run): comments, blank lines and KEY=value lines for the keys below. A value is "text",
# 'text' or a bare word, optionally followed by a space and a comment. $, ` and \ are refused in
# every form: a shell would expand them.
# Anything else stops the run, naming the line. The keys come from this file only, never from the
# caller's environment.
ADOPT_KEYS=(SERVICE_NAME DOMAIN REGISTRY REPOSITORY CODEOWNER)
unset "${ADOPT_KEYS[@]}"
sq="'"
bs=$'\\'
re_assign='^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)=(.*)$'
re_double='^"([^"$`\\]*)"([[:space:]]+#.*)?[[:space:]]*$'
re_single="^${sq}([^${sq}\$\`${bs}]*)${sq}([[:space:]]+#.*)?[[:space:]]*\$"
re_bare='^([A-Za-z0-9@%+=:,./_-]*)([[:space:]]+#.*)?[[:space:]]*$'
line_no=0
while IFS= read -r line || [ -n "${line}" ]; do
  line_no=$((line_no + 1))
  line="${line%$'\r'}"
  [[ "${line}" =~ ^[[:space:]]*(#.*)?$ ]] && continue
  if ! [[ "${line}" =~ ${re_assign} ]]; then
    echo "ERROR: ${CONF}:${line_no}: not a KEY=value line (the file is read as data, not run)" >&2
    exit 1
  fi
  key="${BASH_REMATCH[1]}"
  rest="${BASH_REMATCH[2]}"
  if [[ " ${ADOPT_KEYS[*]} " != *" ${key} "* ]]; then
    echo "ERROR: ${CONF}:${line_no}: unknown key ${key} (known: ${ADOPT_KEYS[*]})" >&2
    exit 1
  fi
  if [[ "${rest}" =~ ${re_double} || "${rest}" =~ ${re_single} || "${rest}" =~ ${re_bare} ]]; then
    printf -v "${key}" '%s' "${BASH_REMATCH[1]}"
  else
    echo "ERROR: ${CONF}:${line_no}: ${key}: write the value as \"text\", 'text' or a bare word, without \$, \` or \\" >&2
    echo "       (the file is read as data, not run, so nothing in it is expanded)" >&2
    exit 1
  fi
done <"${CONF}"

# ---- Validate the config ----------------------------------------------------
if [ -z "${SERVICE_NAME:-}" ] || [ -z "${DOMAIN:-}" ] || [ -z "${REGISTRY:-}" ]; then
  echo "❌ adopt.conf must set SERVICE_NAME, DOMAIN and REGISTRY (none may be empty)" >&2
  exit 1
fi
# app is the chart and the package in every project.
if [ "${SERVICE_NAME}" = app ]; then
  echo "❌ Invalid SERVICE_NAME 'app': the chart and the Python package are called app in every project" >&2
  exit 1
fi
if ! [[ "${SERVICE_NAME}" =~ ^[a-z][a-z0-9_]*$ ]]; then
  echo "❌ Invalid SERVICE_NAME '${SERVICE_NAME}' (use lowercase letters, digits, underscores; start with a letter)" >&2
  exit 1
fi
# Its hyphen form is the release name, set in project.yaml: the rule of lib_release_name_ok (scripts/lib/common.sh).
PROJECT_NAME="${SERVICE_NAME//_/-}"
if ! [[ "${PROJECT_NAME}" =~ ^[a-z]([-a-z0-9]{0,39}[a-z0-9])?$ ]]; then
  echo "❌ Invalid SERVICE_NAME '${SERVICE_NAME}': its release name ${PROJECT_NAME} must not end in - and has at most 41 characters" >&2
  exit 1
fi
if ! command -v "${PYTHON}" >/dev/null 2>&1; then
  echo "ERROR: python3 is required to run the adapter (install Python 3.8+)" >&2
  exit 127
fi

# Backups live with the repo being adapted, so ADAPT_ROOT (when set) steers them too.
ROOT_DIR="${ADAPT_ROOT:-.}"
BACKUP_DIR="${ROOT_DIR}/.adapt-backup/$(date +%Y%m%d-%H%M%S)"

echo "[adopt] SERVICE_NAME=${SERVICE_NAME}  DOMAIN=${DOMAIN}  REGISTRY=${REGISTRY}"
[[ "${DRY_RUN}" == "true" ]] && echo "[adopt] (dry-run — no files will be modified)"

args=(--name "${PROJECT_NAME}" --domain "${DOMAIN}" --registry "${REGISTRY}" --root "${ROOT_DIR}" --backup-dir "${BACKUP_DIR}")
[ -n "${REPOSITORY:-}" ] && args+=(--repository "${REPOSITORY}")
[ -n "${CODEOWNER:-}" ] && args+=(--codeowner "${CODEOWNER}")
[[ "${DRY_RUN}" == "true" ]] && args+=(--dry-run)
"${PYTHON}" -I "${SCRIPT_DIR}/adopt_stamp.py" "${args[@]}"

if [ "${DRY_RUN}" == "true" ]; then
  echo "✅ Adoption preview complete. Re-run without --dry-run to apply."
else
  echo "✅ Adoption complete. Backups in: ${BACKUP_DIR}"
  echo "   Next: set the per-environment image tag + create the pull secret, then deploy (wiki/adaptation.md)."
fi
