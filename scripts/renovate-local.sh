#!/usr/bin/env bash
# your-service-name — adaptable service template (see wiki/getting-started.md)
# ===========================================================================
# renovate-local.sh — validate renovate.json5, or show what Renovate would propose
# ===========================================================================
# Purpose
#   Run the official Renovate image (pinned by digest below) against this working tree, read-only:
#   the repository is mounted :ro, Renovate runs with platform=local and dryRun=lookup, so nothing
#   is pushed, no branch is created and no GitHub API write is made. Anyone can repeat it, and CI
#   runs it whenever the Renovate config changes (the `renovate` job in ci.yml).
#
# Commands
#   validate    renovate-config-validator --strict on renovate.json5
#   dry-run     a lookup-only Renovate run; saves the JSON log and prints one row per proposed update
#               and per failed lookup, then a count line
#
# Inputs (flags, dry-run)
#       --include GLOB   look only at files matching GLOB (repeatable; becomes RENOVATE_INCLUDE_PATHS)
#       --strict         exit 1 on a lookup failure, an error in the log or an invalid config
#       --log FILE       save the JSON log there (default: output/renovate/dry-run.jsonl)
#   -h, --help
#
# Environment
#   RENOVATE_GITHUB_COM_TOKEN   passed to the container by name when set (never printed): GitHub tag and
#                               release lookups then run (without it Renovate skips them, and the run says how many)
#   RENOVATE_IMAGE              overrides the pinned image, to try a newer Renovate
#
# Exit codes
#   0 ok · 1 invalid config, strict failure, a Renovate error or a log that cannot be written · 2 usage · 3 docker or jq missing,
#   or docker could not run the image (pull or daemon error) · 129, 130, 143 stopped by HUP, INT or TERM
#   (the work folder is removed first)
# ===========================================================================
if [ -z "${BASH_VERSION:-}" ]; then exec bash "$0" "$@"; fi
set -Eeuo pipefail
set -o errtrace

# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
trap 'lib_err_trap "renovate-local" "${LINENO}" "${BASH_COMMAND}" "$?"' ERR

# Renovate keeps this line current (the "Inline image digests" rule in renovate.json5); keep it on one line.
RENOVATE_IMAGE_DEFAULT="ghcr.io/renovatebot/renovate:45.24.1@sha256:e7c8403548eb8ca00d2612014a21ef0bf661dd1742bbc0aedf7ddc7c17a1142b"
RENOVATE_IMAGE="${RENOVATE_IMAGE:-${RENOVATE_IMAGE_DEFAULT}}"

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

print_usage() {
  cat <<'EOF2'
Usage: renovate-local.sh validate
       renovate-local.sh dry-run [--include GLOB]... [--strict] [--log FILE]

  validate    run Renovate's config validator (--strict) on renovate.json5
  dry-run     read-only, lookup-only Renovate run; prints what it would propose

Options (dry-run):
      --include GLOB   only files matching GLOB (repeatable), e.g. --include 'Dockerfile.*'
      --strict         exit 1 on a lookup failure, an error in the log or an invalid config
      --log FILE       save the JSON log here (default: output/renovate/dry-run.jsonl)
  -h, --help           show this help

Environment:
  RENOVATE_GITHUB_COM_TOKEN   passed by name when set; never printed
  RENOVATE_IMAGE              override the pinned Renovate image

Exit codes: 0 ok, 1 failure, 2 usage, 3 docker or jq missing or unable to run the image.
EOF2
}

usage_err() {
  print_usage >&2; exit 2
}

# ---- Flags ------------------------------------------------------------------
CMD="${1:-}"
[[ $# -gt 0 ]] && shift
INCLUDES=()
STRICT="false"
LOG_FILE="${REPO_ROOT}/output/renovate/dry-run.jsonl"
case "${CMD}" in
  -h | --help)
    print_usage; exit 0
    ;;
  validate) [[ $# -eq 0 ]] || usage_err ;;
  dry-run)
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --include)
          [[ $# -ge 2 ]] || usage_err
          INCLUDES+=("$2"); shift 2
          ;;
        --strict)
          STRICT="true"; shift
          ;;
        --log)
          [[ $# -ge 2 ]] || usage_err
          LOG_FILE="$2"; shift 2
          ;;
        -h | --help)
          print_usage; exit 0
          ;;
        *) usage_err ;;
      esac
    done
    ;;
  *) usage_err ;;
esac

command -v docker >/dev/null 2>&1 || { LIB_EXIT=3 die "docker is needed to run Renovate (install Docker, or use Podman's docker alias) and was not found on PATH"; }

JQ=""
if [[ "${CMD}" == "dry-run" ]]; then
  if [[ -x "${REPO_ROOT}/.tools/bin/jq" ]]; then
    JQ="${REPO_ROOT}/.tools/bin/jq"
  elif command -v jq >/dev/null 2>&1; then
    JQ="jq"
  else
    LIB_EXIT=3 die "jq is needed to read the Renovate log; run: scripts/tools.sh install jq"
  fi
fi

# ---- docker arguments ---------------------------------------------------------
WORK="$(mktemp -d)"
exit_hook_add "rm -rf -- \"\$WORK\""

DOCKER_ARGS=(run --rm --user "$(id -u):$(id -g)"
  -v "${REPO_ROOT}:/repo:ro" -w /repo
  -v "${WORK}:/tmp/renovate" -e HOME=/tmp/renovate -e RENOVATE_BASE_DIR=/tmp/renovate
  -e GIT_CONFIG_COUNT=1 -e GIT_CONFIG_KEY_0=safe.directory -e GIT_CONFIG_VALUE_0=/repo)

# A linked worktree's .git file points at the main repository's git dir by absolute path: mount it at the same path.
if COMMON="$(git -C "${REPO_ROOT}" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" && [[ "${COMMON}" != "${REPO_ROOT}"/* ]]; then
  DOCKER_ARGS+=(-v "${COMMON}:${COMMON}:ro")
fi

# docker run exits 125 for its own errors (a refused pull, an unreachable daemon)
docker_failed() {
  LIB_EXIT=3 die "docker could not run the Renovate image (pull or daemon error); check that the Docker daemon is running and that ghcr.io is reachable"
}

if [[ "${CMD}" == "validate" ]]; then
  rc=0
  docker "${DOCKER_ARGS[@]}" "${RENOVATE_IMAGE}" renovate-config-validator --strict || rc=$?
  [[ "${rc}" -ne 125 ]] || docker_failed
  exit $((rc == 0 ? 0 : 1))
fi

# ---- dry-run ------------------------------------------------------------------
if [[ -n "${RENOVATE_GITHUB_COM_TOKEN:-}" ]]; then
  DOCKER_ARGS+=(-e RENOVATE_GITHUB_COM_TOKEN)
else
  log_warn "RENOVATE_GITHUB_COM_TOKEN is not set: Renovate skips GitHub tag and release lookups without one, so the results will be incomplete (export a read-only token)"
fi
# The dry run never probes a cloud metadata server and never uses a host's cloud credentials (for example, a self-hosted runner on GCP).
DOCKER_ARGS+=(-e METADATA_SERVER_DETECTION=none)
DOCKER_ARGS+=(-e RENOVATE_PLATFORM=local -e RENOVATE_DRY_RUN=lookup -e RENOVATE_ONBOARDING=false -e LOG_FORMAT=json -e LOG_LEVEL=debug)
if [[ ${#INCLUDES[@]} -gt 0 ]]; then
  # shellcheck disable=SC2016  # $ARGS is jq's, not the shell's
  DOCKER_ARGS+=(-e "RENOVATE_INCLUDE_PATHS=$("${JQ}" -cn '$ARGS.positional' --args "${INCLUDES[@]}")")
fi

{ mkdir -p "$(dirname "${LOG_FILE}")" && : >"${LOG_FILE}"; } 2>/dev/null ||
  die "cannot write the Renovate log ${LOG_FILE} (check that the folder can be created and the file written)"
rc=0
docker "${DOCKER_ARGS[@]}" "${RENOVATE_IMAGE}" renovate >"${LOG_FILE}" || rc=$?
[[ "${rc}" -ne 125 ]] || docker_failed

# Every dependency of every "packageFiles with updates" line, with its file; the log is read line by line so
# a stray non-JSON line (docker noise) is skipped.
# shellcheck disable=SC2016  # jq programs: the $variables are jq's
DEPS='[inputs | fromjson? | select(type == "object")] as $lines
  | [$lines[] | select(.msg == "packageFiles with updates") | (.config // {}) | to_entries[].value[]
     | .packageFile as $f | .deps[]? | . + {file: $f}] as $deps
  | [$deps[] | select([.warnings[]?.message | startswith("Failed to look up")] | any)] as $failed'

ROWS="${DEPS}
  | (\$deps[] | . as \$d | (.updates[]? | [\$d.file, \$d.depName, ((\$d.currentValue | select(. != null and . != \"\")) // \$d.currentDigest // \"-\"),
        (.newVersion // (\"digest \" + (.newDigest // \"-\" | ltrimstr(\"sha256:\") | .[0:12]))), (.updateType // \"-\"),
        ((.branchName // \"-\") | ltrimstr(\"renovate/\")), (if .pendingChecks == true then \"release age\" else \"-\" end)])),
    (\$failed[] | [.file, .depName, (.currentValue // \"-\"), \"LOOKUP FAILED\", \"-\", \"-\", \"-\"])
  | map(if . == null or . == \"\" then \"-\" else . end)
  | @tsv"

COUNTS="${DEPS}
  | [\$deps | length, ([\$deps[].updates[]?] | length), ([\$deps[].updates[]? | select(.pendingChecks == true)] | length),
     (\$failed | length), ([\$lines[] | select((.level // 0) >= 50 or .msg == \"Repository has invalid config\")] | length),
     ([\$lines[] | select(.msg == \"packageFiles with updates\")] | length),
     ([\$lines[] | select(.msg == \"Repository has invalid config\")] | length),
     ([\$lines[] | select(((.msg // \"\") | startswith(\"Rate limit exceeded for \")) or .msg == \"GitHub failure: rate limit\"
        or ((.err.message? // \"\") | type == \"string\" and (. == \"rate-limit-exceeded\" or contains(\"rate limit exceeded\"))))] | length),
     ([\$deps[] | select(.skipReason == \"github-token-required\")] | length)]
  | @tsv"

ROWS_OUT="$("${JQ}" -rRn "${ROWS}" <"${LOG_FILE}")"
COUNT_OUT="$("${JQ}" -rRn "${COUNTS}" <"${LOG_FILE}")" || die "could not read the Renovate log ${LOG_FILE}"
read -r N_DEPS N_UPD N_WAIT N_FAIL N_BAD N_PKG N_INVALID N_RATE N_TOKEN <<<"${COUNT_OUT}"
[[ -n "${N_TOKEN:-}" ]] || die "could not read the Renovate log ${LOG_FILE} (empty counts)"

if [[ -n "${ROWS_OUT}" ]]; then
  { printf 'FILE\tDEPENDENCY\tCURRENT\tPROPOSED\tTYPE\tBRANCH\tWAITS\n%s\n' "${ROWS_OUT}"; } | { column -t -s $'\t' 2>/dev/null || cat; }
fi
printf '%s dependencies, %s updates (%s waiting for the release age), %s lookup failures; log: %s\n' \
  "${N_DEPS}" "${N_UPD}" "${N_WAIT}" "${N_FAIL}" "${LOG_FILE}"

DEPS_WORD="${N_TOKEN} dependencies were"
((N_TOKEN != 1)) || DEPS_WORD="1 dependency was"
if ((N_TOKEN > 0)); then
  log_warn "${DEPS_WORD} not looked up: Renovate needs a GitHub token for GitHub tags and releases, so the results are incomplete; export RENOVATE_GITHUB_COM_TOKEN and run again (wiki/operations-runbook.md, \"Check what Renovate would propose\")"
fi
if ((N_RATE > 0)); then
  log_warn "GitHub refused requests as rate-limited (without a token, GitHub's GraphQL API allows none), so the results are incomplete; export RENOVATE_GITHUB_COM_TOKEN, or with a token wait for the hourly reset, and run again"
fi

if ((N_INVALID > 0)); then
  log_err "Renovate refused renovate.json5 (invalid config); run: make renovate-validate"
  exit 1
fi
if [[ "${rc}" -ne 0 ]]; then
  log_err "Renovate exited with status ${rc}; see ${LOG_FILE}"
  exit 1
fi
if [[ "${STRICT}" == "true" ]]; then
  if ((N_DEPS == 0 || N_PKG == 0)); then
    log_err "strict: no dependency was looked up (check --include)"
    exit 1
  fi
  if ((N_TOKEN > 0)); then
    log_err "strict: ${DEPS_WORD} not looked up without a GitHub token; set RENOVATE_GITHUB_COM_TOKEN"
    exit 1
  fi
  if ((N_RATE > 0)); then
    log_err "strict: GitHub refused requests as rate-limited, so the lookups are incomplete; set RENOVATE_GITHUB_COM_TOKEN"
    exit 1
  fi
  if ((N_FAIL > 0 || N_BAD > 0)); then
    log_err "strict: ${N_FAIL} lookup failure(s), ${N_BAD} error or invalid-config line(s) in the log"
    exit 1
  fi
fi
