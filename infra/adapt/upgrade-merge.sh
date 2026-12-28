#!/usr/bin/env bash
# infra/adapt/upgrade-merge.sh
# =============================================================================
# Prepare the merge of a later template release into an adopted project (wiki/upgrade-to-v5.md,
# wiki/template-upgrades.md). It makes two commits, each on a new branch of its own:
#   template-base    the release the project was made from, adopted with the project's adopt.conf by
#                    that release's own adopt.sh
#   template-vendor  the new release, adopted with the same values by its adopt.sh; its parents are
#                    template-base and the new release
# With template-base as the merge base, git sees only what the template changed and only what the
# project changed. A release whose chart takes its objects from the library app-lib is merged only into a
# project of 7.0.0 or later: an older one takes the last 7.x release first. The version of --old is read from its
# .release-please-manifest.json; without it the script stops. The script touches no branch, index or file of yours: it works in temporary
# worktrees and prints the two merges for you to run.
#
# Usage: upgrade-merge.sh --new REF [--old REF] [--conf FILE] [--without-tools]
#        upgrade-merge.sh --last-full REFS
#        upgrade-merge.sh -h|--help
#   --new REF    the template release to take, e.g. refs/remotes/upstream/tags/v5.0.0
#   --old REF    the release the project was made from (default: refs/remotes/upstream/tags/<the
#                version in .template-version>)
#   --conf FILE  the project's adopt.conf (default: infra/adapt/adopt.conf as committed in HEAD)
#   --last-full REFS  print the newest 7.x tag below REFS (the last releases with the full chart), e.g.
#                refs/tags in the template; nothing when there is none. Takes no other argument.
#   --without-tools  go on without .tools and .venv: only when the first adoption had neither
#
# Run it at the project's root. It needs git, python3 and awk. A 4.x adopt.sh also renders the chart's
# snapshots again with .tools (make tools) and formats the Python with .venv/bin/ruff (uv sync). The
# script uses the project's, and stops without them: a base made without them would show every such
# file as a change of yours, and each would conflict.
# The script is self-contained: a project that does not have it yet takes it from the new release,
#   git show refs/remotes/upstream/tags/v5.0.0:infra/adapt/upgrade-merge.sh > /tmp/upgrade-merge.sh
# Exit codes: 0 both branches made; 1 a refusal or a failed step; 2 wrong arguments; 127 a missing tool.
# =============================================================================
if [ -z "${BASH_VERSION:-}" ]; then exec bash "$0" "$@"; fi
set -Eeuo pipefail

usage() { sed -n '/^# Usage:/,/^# Exit codes:/s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"; }
die() {
  echo "upgrade-merge: $*" >&2; exit 1
}
misuse() {
  echo "upgrade-merge: $*" >&2
  usage >&2; exit 2
}

# The newest 7.x tag below $1: 7.x is the last line whose chart holds its own templates.
last_full() { git for-each-ref --count=1 --sort=-v:refname --format='%(refname)' "$1/v7.*"; }

if [[ "${1:-}" == --last-full ]]; then
  [[ $# -eq 2 && "$2" == refs/* ]] || misuse "--last-full needs a ref prefix, alone"
  last_full "$2"
  exit
fi

new="" old="" conf="" without_tools=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --new | --old | --conf)
      [[ $# -ge 2 && -n "$2" && "$2" != -* ]] || misuse "$1 needs a value"
      case "$1" in --new) new="$2" ;; --old) old="$2" ;; *) conf="$2" ;; esac
      shift 2
      ;;
    --without-tools)
      without_tools=1; shift
      ;;
    -h | --help)
      usage; exit 0
      ;;
    *) misuse "unknown argument: $1" ;;
  esac
done
[[ -n "${new}" ]] || misuse "--new is required"
for tool in git python3 awk; do
  command -v "${tool}" >/dev/null 2>&1 || {
    echo "upgrade-merge: ${tool} is missing" >&2; exit 127
  }
done

root="$(git rev-parse --show-toplevel)" || die "run it in the project's git repository"
[[ "$(pwd -P)" == "$(cd "${root}" && pwd -P)" ]] || die "run it at the project's root, ${root}"
for branch in template-base template-vendor; do
  ! git rev-parse --verify --quiet "refs/heads/${branch}" >/dev/null ||
    die "the branch ${branch} exists, from an earlier run: delete it first (git branch -D ${branch})"
done

work="$(mktemp -d)"
cleanup() {
  local side
  for side in old new; do
    [[ ! -d "${work}/${side}" ]] || git worktree remove --force "${work}/${side}" >/dev/null 2>&1 || true
  done
  rm -rf -- "${work}"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if [[ -z "${old}" ]]; then
  version="$(git show HEAD:.template-version 2>/dev/null)" ||
    die "no .template-version in HEAD: name the release the project was made from with --old"
  old="refs/remotes/upstream/tags/${version}"
fi
old_sha="$(git rev-parse --verify --quiet "${old}^{commit}")" ||
  die "${old} is not a commit here: fetch the template's tags (wiki/template-upgrades.md), or give --old"
new_sha="$(git rev-parse --verify --quiet "${new}^{commit}")" ||
  die "${new} is not a commit here: fetch the template's tags (wiki/template-upgrades.md)"

# The thin chart merges only from 7.x: below it, git cannot tell your edits from what left.
if [[ "$(git ls-tree --name-only "${new_sha}" charts/app/charts/)" == *charts/app/charts/app-lib-*.tgz* ]]; then
  major="$(git show "${old_sha}:.release-please-manifest.json" 2>/dev/null |
    sed -n 's/.*"\.": *"\([0-9][0-9]*\)\..*/\1/p')" || major=""
  # Every release of the template has the manifest, so without it the version is not known and nothing is safe.
  [[ -n "${major}" ]] ||
    die "${new##*/} takes the chart from the library app-lib, and this needs a project of 7.0.0 or later, but cannot read the version of ${old##*/} in .release-please-manifest.json: nothing was changed. Give --old the template release your project was made from, as its tag (refs/remotes/upstream/tags/v<version>)"
  if ((major < 7)); then
    last="$(last_full 'refs/remotes/*/tags')"
    if [[ -n "${last}" ]]; then take="--new ${last}"; else take="the newest v7 release, after you fetch the template's tags"; fi
    die "${new##*/} takes the chart from the library app-lib and ${old##*/} is older than 7.0.0: nothing was changed. Take the last release with the full chart first (${take}), merge it, then run this again"
  fi
fi

if [[ -n "${conf}" ]]; then
  cp -- "${conf}" "${work}/adopt.conf" || die "cannot read ${conf}"
else
  git show HEAD:infra/adapt/adopt.conf >"${work}/adopt.conf" ||
    die "no infra/adapt/adopt.conf in HEAD: give the file with --conf"
fi
name="$(sed -n 's/^[[:space:]]*SERVICE_NAME=["'\'']\{0,1\}\([a-z0-9_]*\).*/\1/p' "${work}/adopt.conf" | tail -n 1)"
[[ -n "${name}" && "${name}" != your_service_name ]] ||
  die "adopt.conf holds no name of your own (SERVICE_NAME): set the values the project was adopted with"

# Only an adopt.sh that renames (4.x) renders and formats.
tools_dir="" ruff=""
[[ ! -x "${root}/.tools/bin/helm" || ! -d "${root}/.tools/helm-plugins" ]] || tools_dir="${root}/.tools"
[[ ! -x "${root}/.venv/bin/ruff" ]] || ruff="${root}/.venv/bin/ruff"
if [[ -z "${without_tools}" && (-z "${tools_dir}" || -z "${ruff}") ]] &&
  git cat-file -e "${old_sha}:infra/adapt/replace_service_name.py" 2>/dev/null; then
  die "the adoption of ${old##*/} renders the chart's snapshots and formats the Python: install the project's tools first (make tools, uv sync), or give --without-tools if the first adoption had neither"
fi

# Git in a temporary worktree: no hook runs and no ignore file of yours hides a file.
quiet_git() { git -c core.hooksPath=/dev/null -c core.excludesFile=/dev/null "$@"; }

# adopted SIDE COMMIT — the worktree ${work}/SIDE: the tree of COMMIT, adopted by its own adopt.sh.
adopted() {
  local side="$1" sha="$2" dir="${work}/$1"
  quiet_git worktree add --quiet --detach "${dir}" "${sha}" || die "cannot check out ${sha}"
  [[ -f "${dir}/infra/adapt/adopt.sh" ]] || die "${sha} has no infra/adapt/adopt.sh"
  if [[ "${side}" == old ]]; then
    cp -- "${work}/adopt.conf" "${dir}/infra/adapt/adopt.conf"
  else
    # The new release's file, with the project's values in it.
    awk 'BEGIN { keys = "^(SERVICE_NAME|DOMAIN|REGISTRY|REPOSITORY|CODEOWNER)=" }
      { line = $0; sub(/^[[:space:]]+/, "", line); key = line; sub(/=.*/, "", key) }
      NR == FNR { if (line ~ keys) own[key] = line; next }
      $0 ~ keys && (key in own) { print own[key]; next }
      { print }' "${work}/adopt.conf" "${dir}/infra/adapt/adopt.conf" >"${work}/new.conf"
    cp -- "${work}/new.conf" "${dir}/infra/adapt/adopt.conf"
  fi
  local formatter=""
  if [[ "${side}" == old ]]; then
    [[ -z "${tools_dir}" || -e "${dir}/.tools" ]] || ln -s "${tools_dir}" "${dir}/.tools"
    formatter="${ruff}"
  fi
  (
    cd "${dir}"
    unset ADAPT_ROOT ADOPT_CONF
    unset RUFF PYTHON
    [[ -z "${formatter}" ]] || export RUFF="${formatter}"
    bash infra/adapt/adopt.sh
  ) >"${work}/${side}.log" 2>&1 || {
    cat "${work}/${side}.log" >&2
    die "the adoption of ${sha} failed (its output is above)"
  }
  [[ ! -L "${dir}/.tools" ]] || rm -- "${dir}/.tools"
  quiet_git -C "${dir}" add -A
}

adopted old "${old_sha}"
base="$(git commit-tree "$(git -C "${work}/old" write-tree)" -p "${old_sha}" -m "chore: the template as ${name} had it (${old##*/})")"
adopted new "${new_sha}"
vendor="$(git commit-tree "$(git -C "${work}/new" write-tree)" -p "${base}" -p "${new_sha}" -m "chore: take the template ${new##*/} as ${name}")"
git branch template-base "${base}"
git branch template-vendor "${vendor}"

unrelated=""
git merge-base HEAD "${base}" >/dev/null 2>&1 || unrelated=" --allow-unrelated-histories"
own="$(git diff --name-only "${base}" HEAD | wc -l)"
cat <<EOF
upgrade-merge: made template-base and template-vendor. ${own// /} file(s) of HEAD differ from template-base: your own changes.
Now, on a branch for the upgrade:
  git switch -c template-upgrade
  git merge -s ours --no-edit${unrelated} template-base    # records the base; changes no file
  git merge --no-edit template-vendor                  # the template's changes; resolve what conflicts
EOF
