#!/usr/bin/env bash
# infra/adapt/adopt.sh
# =============================================================================
# Config-driven template adoption. THIN wrapper over the two Python adapters:
#   * replace_service_name.py -- the service NAME (identity: image
#     suffix, k8s name prefix, display name)
#   * adopt_stamp.py          -- the deployment COORDINATES (ingress domain +
#     image registry), and .template-version: the template release this copy
#     was made from (written once; wiki/template-upgrades.md)
# Both read the same adopt.conf, so editing that one file applies everywhere.
# Re-execs under bash, validates the config, runs the name adapter then the
# stamping step (name first: the two are independent and commute), and forwards
# --dry-run. Mirrors the local runner's wrapper pattern (infra/security/local).
#
# Usage:
#   infra/adapt/adopt.sh            # apply adopt.conf
#   infra/adapt/adopt.sh --dry-run  # preview (touches nothing)
#   infra/adapt/adopt.sh -h         # usage
#
# Dry-run first. Real runs back up every touched file to
# .adapt-backup/<timestamp>/ (gitignored) before writing. SERVICE_NAME must be a
# lowercase identifier [a-z][a-z0-9_]*. adopt.conf is read as data, never run:
# comments, blank lines and KEY="value" lines only.
# =============================================================================
if [ -z "${BASH_VERSION:-}" ]; then exec bash "$0" "$@"; fi
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
PYTHON="${PYTHON:-python3}"

usage() {
  cat <<'EOF'
Usage: infra/adapt/adopt.sh [--dry-run] [-h|--help]

Adopts the template from infra/adapt/adopt.conf (or the file ADOPT_CONF names): the service name,
then the domain, the registry and, when set, the repository and the code owner, and sets the name in
project.yaml (SERVICE_NAME with - for _) while it holds the placeholder or the replaced name.

  --dry-run   preview the changes; nothing is written
  -h, --help  this help

A real run backs up every file it touches to .adapt-backup/<timestamp>/ first.

Exit codes: 0 done (also --help); 1 the config is missing or invalid, or the chart's unit tests fail;
2 an unknown argument; 127 python3 is missing; a failing adapter step ends the run with its own code.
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
# every form: a shell would expand them, and the stamping step uses the values as regex replacements.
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

# ---- Shared run coordinates (one backup dir for both steps) -----------------
# Backups live with the repo being adapted, so --root (when set) steers them too.
TS="$(date +%Y%m%d-%H%M%S)"
ADAPT_ROOT="${ADAPT_ROOT:-}"
if [ -n "${ADAPT_ROOT}" ]; then
  BACKUP_DIR="${ADAPT_ROOT}/.adapt-backup/${TS}"
else
  BACKUP_DIR=".adapt-backup/${TS}"
fi
[ "${DRY_RUN}" != "true" ] && mkdir -p "${BACKUP_DIR}"

# Reuse the name adapter's file selection so both steps touch the same tree (the file types and
# excluded paths come from _common.py and infra/adapt/excludes.txt, read by both Python scripts).

common_args=(
  --backup-dir "${BACKUP_DIR}"
)
[ -n "${ADAPT_ROOT}" ] && common_args+=(--root "${ADAPT_ROOT}")
[[ "${DRY_RUN}" == "true" ]] && common_args+=(--dry-run)

echo "[adopt] SERVICE_NAME=${SERVICE_NAME}  DOMAIN=${DOMAIN}  REGISTRY=${REGISTRY}"
[[ "${DRY_RUN}" == "true" ]] && echo "[adapt] (dry-run — no files will be modified)"
echo

# The name this adoption replaces, read before the rename changes pyproject.toml.
OLD_NAME="$(python3 -I -c 'import sys; from pathlib import Path
sys.path.insert(0, sys.argv[1])
from replace_service_name import detect_old_name
print(detect_old_name(Path(sys.argv[2])))' "${SCRIPT_DIR}" "${ADAPT_ROOT:-.}")"

# ---- 1) Identity: the service name -----------------------------------------
echo "==> [1/2] Service name (${SERVICE_NAME})…"
python3 "${SCRIPT_DIR}/replace_service_name.py" --new "${SERVICE_NAME}" "${common_args[@]}"
echo

# ---- 2) Deployment: domain + registry --------------------------------------
echo "==> [2/2] Domain (${DOMAIN}) + registry (${REGISTRY})${REPOSITORY:+ + repository (${REPOSITORY})}…"
stamp_args=(--domain "${DOMAIN}" --registry "${REGISTRY}" --project-name "${PROJECT_NAME}" --replaced-name "${OLD_NAME//_/-}")
[ -n "${REPOSITORY:-}" ] && stamp_args+=(--repository "${REPOSITORY}")
[ -n "${CODEOWNER:-}" ] && stamp_args+=(--codeowner "${CODEOWNER}")
python3 "${SCRIPT_DIR}/adopt_stamp.py" "${stamp_args[@]}" "${common_args[@]}"
echo

# ---- Then: the chart's helm-unittest snapshots ------------------------------
# The steps above stamp the names inside them, but a renamed host changes the width of a padded
# column (NOTES' route table), so the snapshots are rendered again from the adopted chart with the
# pinned helm and plugin (scripts/tools.sh install helm4 helm-unittest), when they are installed.
ROOT_DIR="${ADAPT_ROOT:-${PWD}}"
CHART_DIR="charts/app" # the chart keeps its name; an adoption renames no folder
HELM="${ROOT_DIR}/.tools/bin/helm"
if [ "${DRY_RUN}" != "true" ] && [ -d "${ROOT_DIR}/${CHART_DIR}/tests/__snapshot__" ]; then
  if [ -x "${HELM}" ] && [ -d "${ROOT_DIR}/.tools/helm-plugins" ]; then
    echo "==> Chart snapshots (${CHART_DIR})…"
    # helm-unittest reports a failing test on stdout: keep it for the failure message.
    if ! out="$(cd "${ROOT_DIR}" && HELM_PLUGINS="${ROOT_DIR}/.tools/helm-plugins" "${HELM}" unittest -u "${CHART_DIR}" 2>&1)"; then
      printf '%s\n' "${out}" >&2
      echo "❌ The chart's unit tests fail in the adopted chart. The rename and the stamp are already applied" >&2
      echo "   (backups in: ${BACKUP_DIR}); fix the tests, then render the snapshots again:" >&2
      echo "   HELM_PLUGINS=.tools/helm-plugins .tools/bin/helm unittest -u ${CHART_DIR}" >&2
      exit 1
    fi
    echo
  else
    echo "[adopt] NOTE: render the chart's snapshots again once the tools are installed:"
    echo "        HELM_PLUGINS=.tools/helm-plugins .tools/bin/helm unittest -u ${CHART_DIR}"
    echo
  fi
fi

# ---- And the Python formatting -----------------------------------------------
# A new name sorts elsewhere among the imports and, of another length, moves where ruff wraps a line,
# so the Python the repo owns has its imports sorted and is formatted again (make ruff-imports-fix
# ruff-format: nothing else is fixed) with the project's ruff: .venv/bin/ruff, or RUFF, when installed.
RUFF="${RUFF:-${ROOT_DIR}/.venv/bin/ruff}"
if [ "${DRY_RUN}" != "true" ] && [ -f "${ROOT_DIR}/Makefile" ]; then
  if [ -x "${RUFF}" ]; then
    echo "==> Python imports and formatting (make ruff-imports-fix ruff-format)…"
    if ! (cd "${ROOT_DIR}" && PATH="$(dirname "${RUFF}"):${PATH}" make -s ruff-imports-fix ruff-format); then
      echo "[adopt] WARNING: ruff could not sort or format every file; fix what it names, then run: make ruff-imports-fix ruff-format"
    fi
    echo
  else
    echo "[adopt] NOTE: sort and format the Python again once the backend is installed: make ruff-imports-fix ruff-format"
    echo
  fi
fi

if [ "${DRY_RUN}" == "true" ]; then
  echo "✅ Adoption preview complete. Re-run without --dry-run to apply."
else
  echo "✅ Adoption complete. Backups in: ${BACKUP_DIR}"
  echo "   Next: set the per-environment image tag + create the pull secret, then deploy (wiki/adaptation.md)."
fi
