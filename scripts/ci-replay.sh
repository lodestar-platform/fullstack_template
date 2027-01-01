#!/usr/bin/env bash
# ci-replay.sh — which CI jobs would my pull request start, and what does one of them do when I run it here with `act`?
#
# Usage: ci-replay.sh plan [--base REF] [--var-file FILE] [--trust-head]
#        ci-replay.sh run (JOB | --all) [--base REF] [--var-file FILE] [--matrix KEY:VALUE] [--event pull_request|push]
#                         [--timeout MINUTES] [--out DIR] [--port OLD=NEW]... [--min-free GB]
#                         [--accept-counts] [--trust-head]
#
# plan compares HEAD with REF the way GitHub compares a pull request with its base branch (the tip of REF, not the merge
# base). REF is the tip of origin's default branch as this repository knows it (refs/remotes/origin/HEAD, else origin/main).
# It prints one line per job, in ci.yml's order (a job of a reusable workflow is caller/job, a matrix leg ends in the first
# matrix value):
#
#   JOB  REPLAY  WHY
#
#   yes      a replay runs it; WHY names the path filters that chose it (or "always")
#   partly   it reads secrets (secrets.X, secrets['X'], secrets[...], toJSON(secrets), the workflow's env, the caller's with and secrets) or github.token, or talks to GitHub (CodeQL, dependency review); a replay lacks that part
#   no       a replay cannot run it (it needs Docker, or only sums up the others, or the filter script answers it)
#   skipped  its condition is false for this change; WHY is the condition
#
# A job that calls a workflow of the shared CI (.github/shared-ci.txt) by a final tag vX.Y.Z or a full commit is `no`,
# with the WHY `not replayed: runs in pipelines`. Nothing of it is fetched or run.
#
# plan starts no container and needs no image. act's dry run (-n) judges every condition, on a copy of ci.yml whose steps are
# emptied and whose `changes` job holds the answers of scripts/ci/changes.sh. Both files are read from a throwaway clone at the
# merge commit of REF and HEAD (what GitHub checks out for a pull request), so uncommitted changes are not in the plan. The
# clone, a sandbox HOME and an empty token file are made in a temporary folder that is removed when the script ends, also on
# Ctrl-C. A merge conflict stops the script with exit 2: GitHub starts no pull request workflow for it either. Only the label
# ubuntu-24.04 is mapped to the image; the old labels ubuntu-latest, ubuntu-22.04, 20.04 and 18.04 are given an empty image so act does not start its
# own old one. Act skips a job with another label without a result, and the message names the label and the
# jobs that use it.
#
# run runs one job with act, as the user `runner` in a local image (scripts/ci/ci-replay.Dockerfile, built once, by the hash
# of the file). JOB is written as plan prints it: `repo`, `backend/lint`, or `backend` for all its nested jobs. --all runs
# every job that plan shows as yes or partly, one after the other, and lists each job that would run but cannot be replayed (no)
# as not-replayable (not `changes` and `ci-ok`). The jobs the chosen one needs are one-step stand-ins
# (`changes` carries the answers); a job that reads the outputs of another job, or downloads an artifact, is refused. An
# upload of an artifact is a stand-in that checks the path and uploads nothing. --matrix KEY:VALUE runs the legs whose matrix has that value for that key, several --matrix the legs that fit all of them (no such leg: exit 2);
# --event push runs the job on HEAD itself, with every answer true; --timeout stops a job after that many minutes (default
# 60). A job that reads vars.NAME which --var-file does not set gets a note (stderr and the REASON), because GitHub's value may
# be set and a replay has an empty text. A job with services runs on the host's network (the others on the bridge), so before act starts the host ports of its
# services (and of the nested jobs of a group) are tried on 127.0.0.1 and on all addresses (a range is tried port by port); a taken
# one is the result port-taken, with the job, the service and the port. A port that cannot be tried (no right to it, or a form that
# is not read) is not called free: the job runs, and its reason says `port N of service S not checked`. --port OLD=NEW (repeatable) then changes the generated workflow, never
# the clone: the host side of services.*.ports, and 127.0.0.1:OLD and localhost:OLD in env values. A run: or with: text that
# names :OLD too is refused with exit 2 (the change would be incomplete). Before a run, Docker's data folder must have 10 GB
# free (--min-free GB changes that) and the scratch folder 2 GB, or the exit is 2. While act runs, both are looked at every 5
# seconds; below 1 GB act gets SIGINT and the result is no-result. A scanner that scanned nothing must not be green: the
# counters of the output (tests run, files checked, commits scanned) are kept for each repository, job and matrix leg in
# $XDG_STATE_HOME/ci-replay/counts.json (default ~/.local/state), updated only by a run that ended passed or partial. A counter that
# was above 0 and is 0 or missing now makes the result zero-count; --accept-counts takes the new numbers, for a check that
# really went away. The first run of a job only records; a job without any counter says `no counter`. Only one run at a time. It prints the table JOB, RESULT, SECONDS, REASON and writes results.json and one log per job
# to DIR (default: a new folder below the state folder). The results:
#
#   passed          the job ran and succeeded
#   failed          a step failed; the last 15 lines of its output follow the table
#   skipped         the plan says skipped, act agrees and exits 0 (a job that act skips although the plan says it runs is no-result)
#   partial         it succeeded, but plan calls it partly, or a step with continue-on-error failed, or the failed step needs a token
#                   (it reads one, uses CodeQL or dependency review, or says `Input required and not supplied: ...token`)
#   image-gap       a command is missing in the runner image (exit 127, or the shell's message for it)
#   port-taken      a host port of a service is in use; the hint is --port OLD=NEW
#   not-replayable  plan says no
#   zero-count      it would be passed or partial, but a counter (tests, files, commits scanned) that was above 0 last time
#                   is 0 or missing now; --accept-counts takes the new numbers
#   no-result       act gave none, the timeout came, the disk was full, or the run was cancelled
#
# Safety: workflow files can come from someone else's pull request. plan and run refuse a job (exit 2, or no in the plan) whose
# `uses` is not a string, or is not `./.github/workflows/NAME` with a plain NAME (a call of another repository,
# owner/repo/path@ref, is refused: act would fetch it and run it unchecked; the shared CI by a final tag or a commit is `no`, above), a ci.yml or called workflow that is not a regular
# file in the merge commit (a link), one with a merge key `<<` anywhere (yq, jq and act read it in different ways), a job of a
# called workflow that calls another workflow, a container or services that is one fromJSON, and any `volumes` of a container or
# service. Only what is known to be harmless is allowed in `options`: words of the form --health-NAME VALUE or --health-NAME=VALUE,
# VALUE a bare word or a text in quotes without backslash, backtick, $ or inner quote. The same checks hold for a job that the plan
# calls skipped, because it may run in `run GROUP`.
# plan runs scripts/ci/changes.sh and scripts/lib/common.sh of the merge commit on this computer; when one is neither the base's
# version nor this tool's own copy the exit is 2, and --trust-head (plan and run) allows it after you have read the file. A missing
# file, or a link in the path of one of them, is exit 2 always. act always
# mounts its own volume act-toolcache, which stays between replays: after replaying foreign code run `docker volume rm act-toolcache`.
# A job with services runs on the host's network and reaches everything that listens on 127.0.0.1. --dry-run, --yes and -q are refused.
#
# The limit of all this: the refusals catch mistakes and simple tricks; they are no sandbox against someone who wants to do harm.
# The replayed code runs in a container with network access, in act's own tool cache, and a job with services on the host's
# network. Replay a commit only when you would also run `make test` on it, and leave the pull request of a stranger to GitHub's
# runners. When you check such a pull request out, this script is theirs as well.
#
# The script refuses to start when a token or cloud credential is set in the environment; it names the variable, never the value.
#
# Needs git, jq, yq (mikefarah, v4) and act on the PATH; run also needs docker, flock, timeout and python3.
# Exit codes: 0 plan done, or every job of run passed or was skipped; 1 act failed or a job has no result, or a job of run did
# not pass; 2 wrong use, an unsafe environment, REF is no commit, no difference between REF and HEAD, a merge conflict, a job
# that cannot be replayed with stand-ins, another run is active, or not a git repository; 127 a tool is missing; 130 Ctrl-C.
set -Eeuo pipefail
set -o errtrace

# A git hook exports GIT_DIR and the like; they beat `git -C`, so every git call below would change the user's own repository.
# shellcheck disable=SC2046 # one name for each word
unset $(git rev-parse --local-env-vars 2>/dev/null) 2>/dev/null || true

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/lib/common.sh
source "${REPO_ROOT}/scripts/lib/common.sh"
# shellcheck source=scripts/lib/sha256.sh
source "${REPO_ROOT}/scripts/lib/sha256.sh"
trap 'lib_err_trap "ci-replay" "${LINENO}" "${BASH_COMMAND}" "$?"' ERR

usage() { sed -n '2,/^[^#]/{/^#/s/^# \{0,1\}//p}' "${BASH_SOURCE[0]}"; }

# The runner image: named by the first 12 characters of the Dockerfile's sha256, so a changed file is a new image. plan only
# needs the name (no container starts, nothing is pulled); run builds it when it is not there.
DOCKERFILE="${REPO_ROOT}/scripts/ci/ci-replay.Dockerfile"
REPLAY_IMAGE=""
set_replay_image() {
  [[ -n "${REPLAY_IMAGE}" ]] || REPLAY_IMAGE="ci-replay-runner:$(sha256::hash "${DOCKERFILE}" | cut -c1-12)"
}

# The event act replays: pull_request (GitHub's merge commit of base and head) or push (HEAD itself).
EVENT_NAME="pull_request"
# act's --network: host for a job with services, bridge for the others. EXTRA_ARGS: more arguments for act (run only).
NETWORK="bridge"
EXTRA_ARGS=()
UPLOAD_REFS=()
HEAD_SHA=""
BASE_SHA=""
BASE_NAME=""
TIMEOUT_SECS=""
MATRIX_VALUES=()
# --trust-head: run HEAD's changes.sh and common.sh on this computer even when they differ from the base's and from this tool's.
TRUST_HEAD=false
# --port OLD=NEW: PORT_MAPS holds the pairs.
PORT_MAPS=()
MIN_FREE_GB=10
DOCKER_ROOT=""
WATCH_PID=""
WATCH_DISK=0
KB_PER_GB=1048576
PORT_NOT_USED=()
TAKEN_JOB=""
TAKEN_SERVICE=""
TAKEN_PORT=""
# The key of the kept counters: the repository's name, or its path when origin gives none.
REPLAY_KEY=""
UNCHECKED_NOTES=()

# PORT_PY PORT-OR-RANGE PROTO: exit 1 and print the port when it is in use on 127.0.0.1 or on all addresses. A bind that fails
# for another reason (no right to the port) is no answer: for tcp the port is tried with a connect, and an answer means taken.
# Otherwise it prints the first such port and exits 3 (not checked). Exit 0: every port is free. PORT_PY free: prints a port
# that is free now.
PORT_PY='
import errno, socket, sys
if sys.argv[1] == "free":
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    print(s.getsockname()[1])
    sys.exit(0)
spec, kind = sys.argv[1], sys.argv[2]
low, _, high = spec.partition("-")
unsure = None
for port in range(int(low), int(high or low) + 1):
    failed = False
    for addr in ("127.0.0.1", "0.0.0.0"):
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM if kind == "udp" else socket.SOCK_STREAM)
        try:
            if kind == "tcp":
                s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            s.bind((addr, port))
        except OSError as e:
            if e.errno == errno.EADDRINUSE:
                print(port)
                sys.exit(1)
            failed = True
        finally: s.close()
    if failed and kind == "tcp":
        c = socket.socket()
        c.settimeout(1)
        try:
            if c.connect_ex(("127.0.0.1", port)) == 0:
                print(port)
                sys.exit(1)
        finally: c.close()
    if failed and unsure is None:
        unsure = port
if unsure is not None:
    print(unsure)
    sys.exit(3)
'

# PORT_YQ (env OLD, NEW): the host side of a service port, and 127.0.0.1:OLD / localhost:OLD in env values (workflow, job, step).
# shellcheck disable=SC2016 # yq's own ${1}
PORT_YQ='
  (.jobs.[] | select(has("services")) | .services.[] | select(has("ports")) | .ports.[] | select(tostring | test("^(([0-9.]+|\\[[0-9a-fA-F:.]*\\]):)?" + strenv(OLD) + ":[0-9]+(/(tcp|udp))?$"))) |= (tostring | sub("^((([0-9.]+|\\[[0-9a-fA-F:.]*\\]):)?)" + strenv(OLD) + ":", "${1}" + strenv(NEW) + ":"))
  | (.jobs.[] | select(has("services")) | .services.[] | select(has("ports")) | .ports.[] | select(tostring | test("^" + strenv(OLD) + "(/(tcp|udp))?$"))) |= (tostring | sub("^" + strenv(OLD), strenv(NEW) + ":" + strenv(OLD)))
  | (((select(has("env")) | .env.[]), (.jobs.[] | select(has("env")) | .env.[]), (.jobs.[] | select(has("steps")) | .steps.[] | select(has("env")) | .env.[])) | select(tag == "!!str" and test("(127\\.0\\.0\\.1|localhost):" + strenv(OLD) + "\\b"))) |= sub("(127\\.0\\.0\\.1|localhost):" + strenv(OLD) + "\\b", "${1}:" + strenv(NEW))'

# Variables that carry a token or a cloud credential. A job must never get one, so a set one stops the script.
UNSAFE_ENV=(
  GITHUB_TOKEN GH_TOKEN GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN
  GOOGLE_APPLICATION_CREDENTIALS CLOUDSDK_AUTH_ACCESS_TOKEN AZURE_CLIENT_SECRET ARM_CLIENT_SECRET CLOUDFLARE_API_TOKEN
  CLOUDFLARE_API_KEY DOCKER_AUTH_CONFIG DOCKER_PASSWORD NPM_TOKEN NODE_AUTH_TOKEN UV_PUBLISH_TOKEN VAULT_TOKEN BAO_TOKEN
)

# Jobs of ci.yml that a local replay cannot run, with the reason (shown in the plan). Each name must be a job of ci.yml, or
# CALLER/JOB of a reusable workflow it calls: a group run leaves that job out. A name the ci.yml does not have matches
# nothing: the heavy jobs live in the shared CI now, and tests/scripts/fixtures/ci-replay still holds them.
NO_TABLE=(
  "changes|answered by scripts/ci/changes.sh, not run"
  "renovate|starts the Renovate container (Docker)"
  "docs-style|starts the markdownlint container (Docker)"
  "images|builds the images with Docker"
  "kind|runs a kind cluster (Docker)"
  "local-loop|runs a kind cluster (Docker)"
  "frontend-astro/lighthouse|builds the static server's image with Docker"
  "live/live-astro|builds the static server's image with Docker"
  "ci-ok|only sums up the other jobs"
)

# The actions that talk to GitHub with the token (the plan calls their jobs partly, and a failed step of one is partial).
HOSTED_RE='github/codeql-action/[A-Za-z-]+|actions/dependency-review-action'

# The shared CI runs in its own repository: act 0.2.99 reads only ./PATH, docker:// and OWNER/REPO[/PATH]@REF, and those
# workflows use `$/` and call each other. So a job of ci.yml that calls one is not replayed: nothing is fetched and act
# never gets the call. Only a final tag vX.Y.Z or a full commit of an offered workflow is read so; infra/security/ci_hardening_lint.py holds
# the list (SHARED_WORKFLOWS), and a test compares this copy. The job id must be a plain one, or the call is refused.
SHARED_REPOSITORY="$(grep -xE '[A-Za-z0-9_-]+/[A-Za-z0-9_-]+' "${REPO_ROOT}/.github/shared-ci.txt" 2>/dev/null)" ||
  SHARED_REPOSITORY='no shared CI'
SHARED_WORKFLOWS='reusable-ci|reusable-build-sign-attest|reusable-chart-release|reusable-override-report'
SHARED_NUMBER='(0|[1-9][0-9]*)'
SHARED_CALL_RE="^${SHARED_REPOSITORY}/\\.github/workflows/(${SHARED_WORKFLOWS})\\.yml@(v${SHARED_NUMBER}\\.${SHARED_NUMBER}\\.${SHARED_NUMBER}|[0-9a-f]{40})\\z"
SHARED_REASON="not replayed: runs in pipelines"

# The jobs of the plan workflow keep these keys only; every other key is dropped.
KEEP_KEYS='["needs","if","strategy","runs-on","with","uses"]'

SCRATCH=""
TARGET_N=0
ACT_STARTED=0
REFUSAL=""
ACT_PID=""
ACT_BIN=""
REPLAY_URL=""
REPLAY_NAME=""

cleanup() {
  [[ -z "${SCRATCH}" ]] || rm -rf -- "${SCRATCH}"
}

# refuse_unsafe_env: exit 2 when a credential variable is set and not empty. It names the variable, never its value.
refuse_unsafe_env() {
  local v found=()
  for v in "${UNSAFE_ENV[@]}"; do
    [[ -z "${!v:-}" ]] || found+=("${v}")
  done
  [[ ${#found[@]} -eq 0 ]] && return 0
  fail "refusing to run with ${found[*]} set: a replayed job must never see a credential. Unset it and run again."
  exit 2
}

# make_clone HEAD_SHA BASE_SHA BASE_NAME DEST: a clone of this repository, a branch BASE_NAME at BASE_SHA, origin = the clone
# itself (so `git fetch origin SHA` works in a job), and the remote replay-github with the address of this repository's origin,
# without user name and password, for act. For a pull_request the clone is checked out at the merge commit of BASE_SHA and
# HEAD_SHA (--no-ff, a fixed made-up author), as GitHub does: github.sha is the merge commit. A conflict is exit 2. For a push
# the clone is checked out at HEAD_SHA.
make_clone() {
  local head_sha="$1" base_sha="$2" base_name="$3" dest="$4" src url
  src="$(git rev-parse --show-toplevel)"
  (
    umask 022
    git -c core.hooksPath=/dev/null clone -q --no-local --no-checkout "${src}" "${dest}"
    git -C "${dest}" fetch -q --no-tags "${src}" "${head_sha}" "${base_sha}"
    git -C "${dest}" -c core.hooksPath=/dev/null -c advice.detachedHead=false checkout -q --detach "${head_sha}"
    git -C "${dest}" branch -q -f "${base_name}" "${base_sha}"
    git -C "${dest}" remote set-url origin "${dest}"
  )
  [[ "${EVENT_NAME}" == push ]] || merge_head "${head_sha}" "${base_sha}" "${base_name}" "${dest}"
  url="$(git -C "${src}" remote get-url origin 2>/dev/null || true)"
  url="$(sed -E 's#^([A-Za-z][A-Za-z0-9+.-]*://)[^/]*@#\1#; s#^[^/:@]+@([^/:]+:)#\1#' <<<"${url}")"
  REPLAY_NAME="$(sed -E 's#/+$##; s#\.git$##; s#^[A-Za-z][A-Za-z0-9+.-]*://[^/]+/##; s#^[^/:]+:##' <<<"${url}")"
  if [[ -z "${url}" || ! "${REPLAY_NAME}" =~ ^[^/]+/[^/]+$ ]]; then
    echo "ci-replay: origin has no GitHub-style address; using https://github.com/example-org/example.git for act" >&2
    url="https://github.com/example-org/example.git"
    REPLAY_NAME="example-org/example"
    REPLAY_KEY="${src}"
  fi
  REPLAY_KEY="${REPLAY_KEY:-${REPLAY_NAME}}"
  REPLAY_URL="${url}"
  git -C "${dest}" remote add replay-github "${REPLAY_URL}"
}

# merge_head HEAD_SHA BASE_SHA BASE_NAME DEST: DEST at BASE_SHA, detached, with HEAD_SHA merged in. A conflict is exit 2, with the
# names of the files.
merge_head() {
  local head_sha="$1" base_sha="$2" base_name="$3" dest="$4" msg files
  git -C "${dest}" -c core.hooksPath=/dev/null -c advice.detachedHead=false checkout -q --detach "${base_sha}"
  if ! msg="$(
    env GIT_AUTHOR_NAME=ci-replay GIT_AUTHOR_EMAIL=ci-replay@example.org GIT_COMMITTER_NAME=ci-replay \
      GIT_COMMITTER_EMAIL=ci-replay@example.org git -C "${dest}" -c core.hooksPath=/dev/null -c commit.gpgsign=false \
      merge -q --no-ff -m "Merge ${head_sha} into ${base_sha}" "${head_sha}" 2>&1
  )"; then
    files="$(git -C "${dest}" diff --name-only --diff-filter=U | paste -sd' ' -)"
    fail "HEAD does not merge into ${base_name}${files:+: conflict in ${files}}. GitHub starts no pull request workflow for it either."
    [[ -n "${files}" ]] || echo "${msg}" >&2
    exit 2
  fi
}

# write_event HEAD_SHA BASE_SHA BASE_NAME FILE: the event, as JSON (a pull request, or a push of HEAD).
write_event() {
  jq -n --arg head "$1" --arg base "$2" --arg name "$3" --arg full "${REPLAY_NAME:-example-org/example}" --arg ev "${EVENT_NAME}" '
    if $ev == "push" then {
      ref: ("refs/heads/" + $name), before: $base, after: $head,
      repository: {full_name: $full, default_branch: $name},
      head_commit: {id: $head}
    } else {
      number: 1, action: "synchronize",
      repository: {full_name: $full, default_branch: $name},
      pull_request: {number: 1, merged: false, draft: false,
        base: {ref: $name, sha: $base}, head: {ref: "replay-head", sha: $head}}
    } end' >"$4"
}

# plain_workflow_name NAME: true when NAME is a plain file name (letters, digits, dot, dash, underscore, ending in .yml or .yaml).
# A name becomes a path in the scratch folder.
plain_workflow_name() {
  [[ "$1" =~ ^[A-Za-z0-9._-]+\.ya?ml$ && "$1" != . && "$1" != .. ]]
}

# refuse_bad_uses CI_FILE: exit 2 with the job's name when a job's `uses` is not a string, or is anything other than
# `./.github/workflows/NAME` with a plain NAME. A call of another repository (owner/repo/path@ref) is refused too, but
# for a shared one (SHARED_CALL_RE), which is added to NO_TABLE and so never reaches act.
# The file is read once, as JSON, and the status of yq and jq is looked at.
refuse_bad_uses() {
  local json bad job uses shared
  json="$(yq -o=json . "$1")" || {
    fail "yq cannot read $1"
    exit 2
  }
  shared="$(jq -r --arg re "${SHARED_CALL_RE}" '
    ((.jobs | objects) // {}) | to_entries[] | select((.value | objects | .uses | strings | test($re))
      and (.key | test("^[A-Za-z_][A-Za-z0-9_-]*\\z"))) | .key' <<<"${json}")" || {
    fail "jq cannot read the jobs of $1"
    exit 2
  }
  bad="$(jq -r --arg shared "${shared}" '
    ((.jobs | objects) // {}) | to_entries[] | select(.value | objects | has("uses")) | .key as $k | .value.uses as $u
    | select($shared | split("\n") | index([$k]) | not)
    | select(($u | type) != "string" or ($u | test("^\\./\\.github/workflows/[A-Za-z0-9._-]+\\.ya?ml$") | not))
    | $k + "\t" + ($u | tojson)' <<<"${json}")" || {
    fail "jq cannot read the jobs of $1"
    exit 2
  }
  if [[ -z "${bad}" ]]; then
    while IFS= read -r job; do
      [[ -z "${job}" ]] || NO_TABLE+=("${job}|${SHARED_REASON}")
    done <<<"${shared}"
    return 0
  fi
  IFS=$'\t' read -r job uses <<<"${bad%%$'\n'*}"
  fail "job ${job}: uses ${uses} is not a workflow file of .github/workflows (a plain name ending in .yml or .yaml); a workflow of another repository is not replayed: act would fetch it and run it unchecked"
  exit 2
}

# refuse_linked_workflows CLONE: exit 2 when .github/workflows/ci.yml, or a workflow file that it calls, is not a regular file in the
# merge commit (mode 100644 or 100755), or holds a merge key `<<` (quoted or not, at any depth): yq, jq and act read it in different
# ways, and GitHub's workflow syntax has none. A link in a pull request could point at any file of the user's computer.
refuse_linked_workflows() {
  local clone="$1" f mode names ci_text="" text count
  names=".github/workflows/ci.yml"
  while [[ -n "${names}" ]]; do
    while IFS= read -r f; do
      [[ -n "${f}" ]] || continue
      mode="$(git -C "${clone}" ls-tree HEAD -- "${f}" | cut -d' ' -f1)"
      if [[ "${mode}" != 100644 && "${mode}" != 100755 && (-n "${mode}" || -e "${clone}/${f}" || -L "${clone}/${f}") ]]; then
        fail "${f} is not a regular file in the merge commit (a link, or a folder in the way); a replay would read a file outside the clone"
        exit 2
      fi
      [[ -n "${mode}" ]] || continue
      text="$(git -C "${clone}" show "HEAD:${f}")" || {
        fail "cannot read ${f} of the merge commit"
        exit 2
      }
      count="$(yq '[.. | select(tag == "!!map") | keys | .[] | select(. == "<<")] | length' <<<"${text}")" || {
        fail "yq cannot read ${f}"
        exit 2
      }
      if [[ "${count}" != 0 ]]; then
        fail "${f} has a merge key (<<); yq, jq and act read it in different ways, and GitHub's workflow syntax has none"
        exit 2
      fi
      [[ "${f}" != .github/workflows/ci.yml ]] || ci_text="${text}"
    done <<<"${names}"
    [[ "${names}" == .github/workflows/ci.yml ]] || break
    names="$(yq -o=json . <<<"${ci_text}" | jq -r '
      [((.jobs | objects) // {}) | .[] | objects | .uses | strings | select(test("^\\./\\.github/workflows/[A-Za-z0-9._-]+\\.ya?ml$"))]
      | unique[] | ltrimstr("./")')" || {
      fail "yq or jq cannot read the jobs of .github/workflows/ci.yml"
      exit 2
    }
  done
}

# write_plan_workflow CLONE ANSWERS_FILE OUT_DIR: OUT_DIR/ci.yml and OUT_DIR/lib/.github/workflows/NAME.yml, from the clone's
# workflows, with every step emptied and the `changes` outputs set to the answers of scripts/ci/changes.sh.
write_plan_workflow() {
  local clone="$1" answers="$2" out="$3" ci f e job caller
  ci="${clone}/.github/workflows/ci.yml"
  refuse_bad_uses "${ci}"
  mkdir -p "${out}/lib/.github/workflows"
  jq -Rn '[inputs | split("=") | {(.[0]): .[1]}] | add // {}' <"${answers}" >"${out}/answers.json"
  caller="$(yq '.name' "${ci}")"
  ANSWERS_JSON="${out}/answers.json" EVENT_NAME="${EVENT_NAME}" yq \
    ".jobs |= with_entries(.value |= pick(${KEEP_KEYS}))
     | (.jobs.[] | select(has(\"uses\") | not)).steps = [{\"run\": \"true\"}]
     | del(.permissions, .concurrency, .env, .defaults)
     | .on = [strenv(EVENT_NAME)]
     | with(select(.jobs.changes); del(.jobs.changes.if) | .jobs.changes.outputs = load(strenv(ANSWERS_JSON)))" "${ci}" >"${out}/ci.yml"
  # A job that cannot be replayed keeps its condition only.
  for e in "${NO_TABLE[@]}"; do
    job="${e%%|*}"
    JOB="${job}" yq -i \
      'with(select(.jobs[strenv(JOB)]);
         del(.jobs[strenv(JOB)].strategy, .jobs[strenv(JOB)].with, .jobs[strenv(JOB)].uses)
         | .jobs[strenv(JOB)].steps = [{"run": "true"}]
         | .jobs[strenv(JOB)]["runs-on"] = "ubuntu-24.04")' "${out}/ci.yml"
  done
  while IFS= read -r f; do
    [[ -n "${f}" ]] || continue
    plain_workflow_name "${f}" || {
      fail "'${f}' is not a plain workflow file name"
      exit 2
    }
    # A job of a called workflow that calls another one has its `uses` dropped: act would read the leaf raw from the clone.
    CALLER_NAME="${caller}" yq \
      ".name = strenv(CALLER_NAME)
       | del(.permissions, .concurrency, .env, .defaults)
       | .jobs |= with_entries(.value |= pick(${KEEP_KEYS}))
       | (.jobs.[] | select(has(\"uses\")) | .[\"runs-on\"]) = \"ubuntu-24.04\"
       | del(.jobs.[].uses, .jobs.[].with)
       | .jobs.[].steps = [{\"run\": \"true\"}]" "${clone}/.github/workflows/${f}" >"${out}/lib/.github/workflows/${f}"
    FILE_NAME="${f}" yq -i \
      '(.jobs.[] | select(.uses == "./.github/workflows/" + strenv(FILE_NAME)) | .uses) = "replay/local/.github/workflows/" + strenv(FILE_NAME) + "@v0"' "${out}/ci.yml"
  done < <(yq '.jobs.[].uses | select(. != null and test("^\./\.github/workflows/"))' "${out}/ci.yml" | sed 's#^\./\.github/workflows/##' | sort -u)
}

# act_args MODE JOB EVENT_FILE CLONE SCRATCH: act's arguments, one per line. MODE is plan or run. No option turns one of these off.
# The image is built here, never pulled, so --pull=false is for both. In run mode NETWORK, EXTRA_ARGS and UPLOAD_REFS add to them.
act_args() {
  local mode="$1" job="$2" event="$3" clone="$4" scratch="$5" ref
  set_replay_image
  printf '%s\n' "${EVENT_NAME}" -C "${clone}" -W "${scratch}/wf/ci.yml" -e "${event}" --json --verbose
  printf '%s\n' --container-daemon-socket - --no-cache-server --rm --network "${NETWORK}" --remote-name replay-github
  printf '%s\n' --local-repository "replay/local@v0=${scratch}/wf/lib" -P "ubuntu-24.04=${REPLAY_IMAGE}" --pull=false
  # act maps these labels to old images of its own (node:16-buster-slim); an empty image makes it skip the job and name the label.
  printf '%s\n' -P ubuntu-latest= -P ubuntu-22.04= -P ubuntu-20.04= -P ubuntu-18.04=
  # --secret-file holds an empty GITHUB_TOKEN on purpose: without it act runs `gh auth token` and hands the user's real
  # token to the job.
  printf '%s\n' --env-file "${scratch}/env" --var-file "${scratch}/vars" --secret-file "${scratch}/secrets" --input-file "${scratch}/input"
  if [[ "${mode}" == plan ]]; then printf '%s\n' -n; fi
  if [[ "${mode}" == run ]]; then
    for ref in ${UPLOAD_REFS[@]+"${UPLOAD_REFS[@]}"}; do printf '%s\n' --local-repository "${ref}=${scratch}/upload"; done
    if [[ ${#EXTRA_ARGS[@]} -gt 0 ]]; then printf '%s\n' "${EXTRA_ARGS[@]}"; fi
  fi
  if [[ -n "${job}" ]]; then printf '%s\n' -j "${job}"; fi
}

# run_act ARG...: act with nothing of the caller's environment but HOME (a sandbox), PATH (a gh stand-in first) and DOCKER_HOST.
# It starts in an empty folder, so no .actrc, .env, .secrets, .vars or .input is read. Output and errors go to SCRATCH/act.log.
# act runs in the background and the script waits for it, so a signal reaches the script's trap at once (stop_act passes it on).
# A background child starts with SIGINT ignored; env --default-signal gives it back, or Ctrl-C and `timeout --signal=INT` do nothing.
# act handles INT and TERM only, so a closed terminal (HUP) would kill it before it removes its container: it starts with HUP ignored
# (Go keeps an ignored HUP ignored), and the script ends it with TERM when the script itself gets HUP. GNU timeout handles HUP
# itself, so its child gets the default again: the inner env, the one that starts act, ignores HUP too.
run_act() {
  local rc=0 envs=("HOME=${SCRATCH}/home" "PATH=${SCRATCH}/bin:/usr/bin:/bin")
  [[ -z "${DOCKER_HOST:-}" ]] || envs+=("DOCKER_HOST=${DOCKER_HOST}")
  local pre=()
  # --foreground: the signal goes to act only; act removes its container before it ends.
  [[ -z "${TIMEOUT_SECS}" ]] || pre=(timeout --foreground --signal=INT --kill-after=120 "${TIMEOUT_SECS}")
  env --default-signal=INT,QUIT --ignore-signal=HUP -C "${SCRATCH}/cwd" ${pre[@]+"${pre[@]}"} env -i --ignore-signal=HUP "${envs[@]}" "${ACT_BIN}" "$@" \
    </dev/null >"${SCRATCH}/act.log" 2>&1 &
  # shellcheck disable=SC2128 # $! is one number; shellcheck takes it for an array here
  ACT_PID="$!"
  if [[ "${WATCH_DISK}" == 1 ]]; then
    watch_disk "${ACT_PID}" </dev/null >/dev/null 2>&1 &
    # shellcheck disable=SC2128 # $! is one number
    WATCH_PID="$!"
  fi
  wait "${ACT_PID}" || rc=$?
  ACT_PID=""
  stop_watch
  WATCH_PID=""
  return "${rc}"
}

# free_kb PATH: the free kilobytes of the file system that holds PATH. A folder that cannot be read (Docker's, for a user who is not
# in its group) is answered by its nearest parent that can.
free_kb() {
  local p="$1" out
  while ! out="$(df -Pk -- "${p}" 2>/dev/null)"; do
    [[ "${p}" != / && "${p}" != . ]] || return 1
    p="$(dirname -- "${p}")"
  done
  awk 'NR == 2 { print $4 }' <<<"${out}"
}

# gb KB: kilobytes as GB with one decimal.
gb() {
  awk -v k="$1" 'BEGIN { printf "%.1f", k / 1048576 }'
}

# check_space: Docker's data folder needs MIN_FREE_GB, the scratch folder 2 GB. Exit 2 when not, with the place, what is free and
# what is needed; exit 1 when docker gives no data folder. Sets DOCKER_ROOT.
check_space() {
  local row label path need free
  DOCKER_ROOT="$(docker info --format '{{.DockerRootDir}}')" && [[ -n "${DOCKER_ROOT}" ]] || {
    fail "docker info gave no data folder; is the Docker daemon running?"
    exit 1
  }
  for row in "Docker's data folder|${DOCKER_ROOT}|${MIN_FREE_GB}" "the scratch folder|${SCRATCH}|2"; do
    IFS='|' read -r label path need <<<"${row}"
    free="$(free_kb "${path}")" || {
      fail "cannot read the free space of ${path}"
      exit 1
    }
    if ((free < need * KB_PER_GB)); then
      fail "${label} ${path} has $(gb "${free}") GB free; a replay needs ${need} GB there$([[ "${label}" != Docker* ]] || echo " (--min-free GB changes it)")"
      exit 2
    fi
  done
}

# watch_disk ACT_PID: runs in the background. Every 5 seconds it looks at the free space of both places. Below 1 GB it leaves a
# note in SCRATCH/disk-full, sends SIGINT to act and ends. It ends with TERM (and with act).
watch_disk() {
  local act="$1" nap="" row label path free state ppid
  # shellcheck disable=SC2046 # jobs -p names the sleep even before ${nap} is set
  trap 'kill $(jobs -p) 2>/dev/null || true; exit 0' TERM
  while kill -0 "${act}" 2>/dev/null; do
    sleep 5 &
    # shellcheck disable=SC2128 # $! is one number
    nap="$!"
    wait "${nap}" || true
    for row in "Docker's data folder|${DOCKER_ROOT}" "the scratch folder|${SCRATCH}"; do
      label="${row%%|*}"
      path="${row#*|}"
      free="$(free_kb "${path}")" || continue
      if ((free < KB_PER_GB)); then
        # act may have ended since the loop looked: it must still be a running child of the script.
        read -r state ppid _ <<<"$(sed 's/^.*) //' "/proc/${act}/stat" 2>/dev/null)"
        [[ "${ppid:-}" == "$$" && "${state:-Z}" != Z ]] || return 0
        printf 'the disk is full: %s %s has %s GB free, below 1 GB; act was stopped\n' "${label}" "${path}" "$(gb "${free}")" >"${SCRATCH}/disk-full"
        kill -INT "${act}" 2>/dev/null || true
        return 0
      fi
    done
  done
}

# stop_watch: an exit hook, and the end of run_act: ends the disk watcher with TERM and waits until it is gone.
stop_watch() {
  [[ -n "${WATCH_PID}" ]] || return 0
  kill -TERM "${WATCH_PID}" 2>/dev/null || true
  tail -s 0.05 --pid="${WATCH_PID}" -f /dev/null
}

# stop_act: an exit hook. If act still runs, it gets INT after Ctrl-C and TERM after any other stop (HUP too), and the hook waits until act has ended
# (act removes its containers itself).
stop_act() {
  local sig=TERM
  [[ -n "${ACT_PID}" ]] && kill -0 "${ACT_PID}" 2>/dev/null || return 0
  [[ "${_LIB_EXIT_RC:-}" != 130 ]] || sig=INT
  kill -s "${sig}" "${ACT_PID}" 2>/dev/null || true
  tail -s 0.1 --pid="${ACT_PID}" -f /dev/null
}

# make_sandbox VAR_FILE: the folders and files act gets (see act_args and run_act).
make_sandbox() {
  mkdir -p "${SCRATCH}/home" "${SCRATCH}/bin" "${SCRATCH}/cwd" "${SCRATCH}/wf"
  : >"${SCRATCH}/env"
  : >"${SCRATCH}/input"
  printf 'GITHUB_TOKEN=\n' >"${SCRATCH}/secrets"
  if [[ -n "$1" ]]; then cp -- "$1" "${SCRATCH}/vars"; else : >"${SCRATCH}/vars"; fi
  # The second lock against the token: act asks gh for one when it finds none.
  printf '#!/bin/sh\nexit 1\n' >"${SCRATCH}/bin/gh"
  chmod 755 "${SCRATCH}/bin/gh"
}

# The jq program that turns act's results into the table. Input: the results (--slurpfile res), the workflow files as JSON.
# shellcheck disable=SC2016 # jq's own $variables
PLAN_JQ='
def squeeze: gsub("\\s+"; " ") | sub("^ "; "") | sub(" $"; "");
def cut: squeeze | if length > 70 then .[:67] + "..." else . end;
def cond($j): ($j.if // "" | tostring) | sub("^\\$\\{\\{\\s*"; "") | sub("\\s*\\}\\}\\s*$"; "") | cut;
# What a unit reads: its job, the `with` and `secrets` of the job that calls it, and the `env` of the workflow files. Any `secrets`
# followed by . or [ counts, in any case of letters: secrets.X, the bracket forms, toJSON(secrets); a name that is not plain text
# (secrets[matrix.key]) is "secrets[...]". A step that tests env.X may be skipped without one.
def reads($u): ([$u.job, ({"with": $u.callerJob.with, "secrets": $u.callerJob.secrets}), $u.env] | [.. | strings] | join("\n")) as $t
  | ([$t | scan("(?<![A-Za-z0-9_/.-])secrets\\.([A-Za-z0-9_]+)"; "i") | "secrets." + .[0]]
     + [$t | scan("(?<![A-Za-z0-9_/.-])secrets\\[\\s*[\u0027\"]([A-Za-z0-9_]+)[\u0027\"]\\s*\\]"; "i") | "secrets." + .[0]]) as $named
  | [ ($named + (if ([$t | scan("(?<![A-Za-z0-9_/.-])secrets\\s*[.\\[]"; "i")] | length) > ($named | length) then ["secrets[...]"] else [] end)
       + [$t | scan("toJSON\\(\\s*secrets\\s*\\)"; "i") | "secrets (all)"] | unique[]),
      (if ($t | test("(?<![A-Za-z0-9_/.-])github\\.token")) then "github.token" else empty end) ];
def actions($j): ($j | tojson) | [scan($hosted)] | unique;
def why($u): [(reads($u) | if length > 0 then "reads " + join(", ") else empty end),
              (actions($u.job) | if length > 0 then "uses " + join(", ") else empty end)] | join("; ");
# What would hand the job a folder, a Docker volume or more rights than the others. Only the harmless is allowed. The options of a
# container or a service must be words `--health-NAME VALUE` or `--health-NAME=VALUE`; VALUE is a bare word of letters, digits and
# _ . / : = @ , - (not beginning with -), or a text in double or single quotes without a backslash, backtick, $ or inner quote.
# badopt gives the first word that does not fit (with its option name when that is the word before it), or null. Volumes are refused when the key is there and not empty. An expression
# is read by GitHub, not here: a whole container or service written as one fromJSON could hold anything. A plain image: ${{ ... }}
# stays allowed. A job of a called workflow that calls another workflow is refused (act would read the leaf raw from the clone).
def optitem: "--health-[A-Za-z0-9-]+(?:\\s+|=)(?:[A-Za-z0-9_./:=@,][A-Za-z0-9_./:=@,-]*|\"[^\"\\\\`$\u0027]*\"|\u0027[^\"\\\\`$\u0027]*\u0027)(?=\\s|\\z)";
def badopt($o): ($o | gsub("^\\s+"; "")) as $t
  | if $t == "" then null
    elif ($t | test("^" + optitem)) then badopt($t | sub("^" + optitem; ""))
    else ($t | split("\\s+"; null)) as $w
      | if ($w[0] | test("^--health-[A-Za-z0-9-]+$")) and ($w | length) > 1 then $w[0] + " " + $w[1] else $w[0] end end;
def expr: tostring | test("\\$\\{\\{");
def unsafe_in($path; $o): if ($o | type) == "string" then
    (if ($o | expr) and ($o | test("fromJSON"; "i")) then $path + " (an expression)" else empty end)
  elif ($o | type) == "null" then empty
  elif ($o | type) != "object" then $path + " (not a mapping or an image name)" else
  ($o.volumes as $v | if $v == null or $v == [] or $v == {} or $v == "" then empty else $path + ".volumes" end),
  (if $o.options == null then empty
   elif ($o.options | type) != "string" then $path + ".options (not a text)"
   else (badopt($o.options) as $t | if $t != null then $path + ".options (" + $t + ")" else empty end) end) end;
def unsafe($u): $u.job as $j | [unsafe_in("container"; $j.container),
  (if ($j.services | type) == "object" then ($j.services | to_entries[] | unsafe_in("services." + .key; .value)) else unsafe_in("services"; $j.services) end),
  (if $u.nested and $j.uses != null then "uses (a called workflow that calls another)" else empty end)] | join(", ");
def chosen($j): [($j.if // "" | tostring | scan("needs\\.changes\\.outputs\\.([a-z_]+)") | .[0]) | select($ans[.] == "true")] | unique;
def bymatrix: sort_by(.job | (capture("-(?<n>[0-9]+)$") // {n: "0"}) | .n | tonumber);
def own($id): [$res[] | select(.jobID == $id and (.job | split("/") | length) == 2)] | bymatrix;
def legs($caller; $id): [$res[] | select(.jobID == $id and (.job | split("/") | length) == 3 and (.job | split("/")[0]) == $caller)] | bymatrix;
# A gap in the numbering of the matrix legs of a job (unit-1, unit-3) names the leg that has no result. A missing last leg
# cannot be seen this way: nothing says how many legs there should be.
def gaps($found; $name): [$found[] | select((.matrix // {} | length) > 0) | (.job | capture("-(?<n>[0-9]+)$").n? | tonumber)] as $n
  | if ($n | length) == 0 then empty
    else range(1; ($n | max) + 1) | select(. as $i | $n | contains([$i]) | not) | "MISSING\t" + $name + ", leg " + tostring end;
def units:
  $ci.jobs | to_entries[] | . as $c
  | if (($c.value.uses // "") | startswith("./")) and ($no[$c.key] == null) and (own($c.key) | length == 0 or any(.jobResult != "skipped")) then
      $libs[$c.value.uses | split("/")[-1]].jobs | to_entries[]
      | {name: ($c.key + "/" + .key), caller: $c.key, id: .key, job: .value, nested: true, callerJob: $c.value,
         env: [$ci.env, ($libs[$c.value.uses | split("/")[-1]].env)]}
    else {name: $c.key, caller: "", id: $c.key, job: $c.value, nested: false, callerJob: $c.value, env: [$ci.env]} end;
units | . as $u
| (if $u.nested then legs($u.caller; $u.id) else own($u.id) end) as $found
| gaps($found; $u.name),
  (if ($found | length) == 0 then "MISSING\t" + $u.name
  else $found[] | . as $r
    | ($u.name + (if ($r.matrix // {} | length) > 0 then " (" + ($r.matrix | to_entries[0].value | tostring) + ")" else "" end)) as $label
    | (if $no[$u.name] != null then "" else unsafe($u) end) as $uns
    | why($u) as $w
    | if $r.jobResult == "failure" then "MISSING\t" + $label
      elif $r.jobResult == "skipped" then
        "ROW\t" + $label + "\tskipped\t" + (if ($u.job.if // null) != null then cond($u.job) else cond($u.callerJob) end)
      elif $no[$u.name] != null then "ROW\t" + $label + "\tno\t" + $no[$u.name]
      elif $uns != "" then "ROW\t" + $label + "\tno\trefused: " + $uns + " would give the job something of this computer"
      elif $w != "" then "ROW\t" + $label + "\tpartly\t" + $w
      else "ROW\t" + $label + "\tyes\t" + (chosen($u.callerJob) | if length > 0 then join(", ") else "always" end) end
      | if startswith("ROW") then . + "\t" + $u.name + "\t" + $u.caller + "\t" + $u.id + "\t" + ($r.matrix // {} | tojson) + "\t" + $uns + "\t" + $w else . end
  end)'

# unmapped_labels CI_JSON LIBS_JSON NO_JSON MISSING...: for each runs-on label that is not ubuntu-24.04 (the one image the tool maps)
# and is used by a job without a result: a line with the label and the jobs. A label that is an expression is not read.
unmapped_labels() {
  local ci_json="$1" libs="$2" no_json="$3" miss
  shift 3
  miss="$(printf '%s\n' "$@" | jq -Rn '[inputs | sub(" \\(.*\\)$"; "") | sub(", leg [0-9]+$"; "")]')"
  jq -nr --slurpfile ci "${ci_json}" --slurpfile libs "${libs}" --argjson no "${no_json}" --argjson miss "${miss}" '
    def labels($j): [$j["runs-on"]? // empty | if type == "string" then . elif type == "array" then .[] else empty end
                     | strings | select(. != "ubuntu-24.04" and (contains("${{") | not))];
    [ $ci[0].jobs | to_entries[] | . as $c
      | if ($no[$c.key] == null) and (($c.value.uses // "") | startswith("./")) then
          (($libs[0][$c.value.uses | split("/")[-1]] // {}).jobs // {}) | to_entries[] | {name: ($c.key + "/" + .key), l: labels(.value)}
        else {name: $c.key, l: labels($c.value)} end
      | select(.name as $n | $miss | index($n)) | . as $u | $u.l[] | {label: ., job: $u.name} ]
    | group_by(.label)[]
    | "runs-on " + .[0].label + " is not mapped: a replay maps ubuntu-24.04 only, so act skips every job that uses it: " + ([.[].job] | join(", "))'
}

# print_table RESULTS_FILE CLONE ANSWERS_JSON: prints the table on stdout, and the summary line. Returns 1 when a job has no result.
print_table() {
  local results="$1" clone="$2" answers="$3" f lines missing=() n_yes=0 n_partly=0 n_no=0 n_skipped=0
  local libs="${SCRATCH}/libs.json" ci_json="${SCRATCH}/ci.json" no_json line
  yq -o=json . "${clone}/.github/workflows/ci.yml" >"${ci_json}"
  : >"${SCRATCH}/lib-list"
  while IFS= read -r f; do
    [[ -n "${f}" ]] || continue
    printf '%s\n' "${clone}/.github/workflows/${f}" >>"${SCRATCH}/lib-list"
  done < <(jq -r '.jobs[].uses // empty | select(startswith("./.github/workflows/")) | split("/")[-1]' "${ci_json}" | sort -u)
  if [[ -s "${SCRATCH}/lib-list" ]]; then
    while IFS= read -r f; do
      printf '{"%s":' "$(basename "${f}")"
      yq -o=json -I=0 . "${f}"
      printf '}\n'
    done <"${SCRATCH}/lib-list" | jq -s 'add' >"${libs}"
  else
    echo '{}' >"${libs}"
  fi
  no_json="$(printf '%s\n' "${NO_TABLE[@]}" | jq -Rn '[inputs | split("|") | {(.[0]): .[1]}] | add')"
  lines="$(jq -nr --slurpfile res "${results}" --slurpfile ci "${ci_json}" --slurpfile libs "${libs}" \
    --slurpfile ans "${answers}" --argjson no "${no_json}" --arg hosted "${HOSTED_RE}" \
    '$ci[0] as $ci | $libs[0] as $libs | ($ans[0] // {}) as $ans | '"${PLAN_JQ}")" || {
      fail "jq could not build the table"
      return 1
    }
  # The jobs of the plan for `run`: name, replay, why, caller, id, label, matrix, what is refused, what makes it partly (one line
  # per leg). The last two are kept for a job that is skipped here and may run after all.
  awk -F'\t' '$1 == "ROW" { print $5 "\t" $3 "\t" $4 "\t" $6 "\t" $7 "\t" $2 "\t" $8 "\t" $9 "\t" $10 }' <<<"${lines}" >"${SCRATCH}/rows.tsv"
  {
    printf 'JOB\tREPLAY\tWHY\n'
    awk -F'\t' '$1 == "ROW" { print $2 "\t" $3 "\t" $4 }' <<<"${lines}"
  } | awk -F'\t' '{ n[NR] = $1; r[NR] = $2; w[NR] = $3; if (length($1) > a) a = length($1); if (length($2) > b) b = length($2) }
      END { for (i = 1; i <= NR; i++) printf "%-" a "s  %-" b "s  %s\n", n[i], r[i], w[i] }'
  while IFS=$'\t' read -r kind name; do
    [[ "${kind}" == MISSING ]] && missing+=("${name}")
  done <<<"${lines}"
  n_yes="$(awk -F'\t' '$1 == "ROW" && $3 == "yes"' <<<"${lines}" | wc -l)"
  n_partly="$(awk -F'\t' '$1 == "ROW" && $3 == "partly"' <<<"${lines}" | wc -l)"
  n_no="$(awk -F'\t' '$1 == "ROW" && $3 == "no"' <<<"${lines}" | wc -l)"
  n_skipped="$(awk -F'\t' '$1 == "ROW" && $3 == "skipped"' <<<"${lines}" | wc -l)"
  echo
  echo "$((n_yes + n_partly + n_no + n_skipped)) jobs: ${n_yes} yes, ${n_partly} partly, ${n_no} no, ${n_skipped} skipped"
  if [[ ${#missing[@]} -gt 0 ]]; then
    fail "act gave no result, or a failed one, for: ${missing[*]}"
    unmapped_labels "${ci_json}" "${libs}" "${no_json}" "${missing[@]}" | while IFS= read -r line; do fail "${line}"; done || true
    return 1
  fi
  return 0
}

# resolve_refs BASE_REF: HEAD_SHA, BASE_SHA and BASE_NAME, or exit 2 (not a repository, REF is no commit, no difference).
resolve_refs() {
  local base_ref="$1" ref
  git rev-parse --git-dir >/dev/null 2>&1 || {
    fail "this is not a git repository"
    exit 2
  }
  if [[ -z "${base_ref}" ]]; then
    base_ref="$(git symbolic-ref -q refs/remotes/origin/HEAD 2>/dev/null || true)"
    [[ -n "${base_ref}" ]] || base_ref="origin/main"
  fi
  HEAD_SHA="$(git rev-parse --verify --quiet 'HEAD^{commit}')" || {
    fail "HEAD is no commit"
    exit 2
  }
  BASE_SHA="$(git rev-parse --verify --quiet "${base_ref}^{commit}")" || {
    fail "${base_ref} is no commit here; pass --base REF"
    exit 2
  }
  if git diff --quiet "${BASE_SHA}" "${HEAD_SHA}"; then
    fail "no difference between ${base_ref} and HEAD: a pull request would start no job"
    exit 2
  fi
  ref="${base_ref#refs/remotes/origin/}"
  ref="${ref#origin/}"
  ref="${ref#refs/heads/}"
  git check-ref-format --branch "${ref}" >/dev/null 2>&1 && [[ ! "${ref}" =~ ^[0-9a-f]{7,40}$ ]] || ref="main"
  BASE_NAME="${ref}"

  echo "ci-replay: HEAD ${HEAD_SHA:0:12}, base ${base_ref} ${BASE_SHA:0:12}" >&2
  [[ -z "$(git status --porcelain 2>/dev/null)" ]] ||
    echo "ci-replay: warning: uncommitted changes are not in the plan; it uses what is committed at HEAD" >&2
}

# refuse_changed_scripts: exit 2 when the clone holds a scripts/ci/changes.sh or scripts/lib/common.sh that is not a regular file
# (missing, or a link in the file or in a folder of its path), or is neither the base's version nor this tool's own copy: plan runs
# them on this computer, with the user's rights. --trust-head allows another version, never a link or a missing file. The
# versions are compared by their git object ids, never by the user's working tree; an empty id is no match.
refuse_changed_scripts() {
  local f here base own part path mode parts
  for f in scripts/ci/changes.sh scripts/lib/common.sh; do
    path=""
    IFS=/ read -ra parts <<<"${f}"
    for part in "${parts[@]}"; do
      path="${path:+${path}/}${part}"
      mode="$(git -C "${SCRATCH}/clone" ls-tree HEAD -- "${path}" | cut -d' ' -f1)"
      if [[ "${mode}" == 120000 || -z "${mode}" ]] || [[ "${path}" == "${f}" && "${mode}" != 100644 && "${mode}" != 100755 ]]; then
        fail "HEAD has no regular file ${f} (it is missing, or ${path} is a link); it would run on this computer"
        exit 2
      fi
    done
    [[ "${TRUST_HEAD}" != true ]] || continue
    here="$(git -C "${SCRATCH}/clone" rev-parse --verify --quiet "HEAD:${f}" || true)"
    base="$(git -C "${SCRATCH}/clone" rev-parse --verify --quiet "${BASE_SHA}:${f}" || true)"
    own="$(git hash-object -- "${REPO_ROOT}/${f}" 2>/dev/null || true)"
    if [[ -z "${here}" || ("${here}" != "${base}" && "${here}" != "${own}") ]]; then
      fail "HEAD changes ${f}, which would run on this computer; read it, then run again with --trust-head"
      exit 2
    fi
  done
}

# prepare_replay BASE_REF VAR_FILE: everything act needs, in SCRATCH: the sandbox, the clone, the event and the answers of
# scripts/ci/changes.sh (all true for a push).
prepare_replay() {
  ACT_BIN="$(command -v act)"
  [[ "${ACT_BIN}" == /* ]] || ACT_BIN="${PWD}/${ACT_BIN}"
  resolve_refs "$1"
  SCRATCH="$(mktemp -d "${TMPDIR:-/tmp}/ci-replay.XXXXXX")"
  exit_hook_add cleanup
  exit_hook_add interrupted_note
  exit_hook_add stop_act
  exit_hook_add stop_watch
  make_sandbox "$2"
  make_clone "${HEAD_SHA}" "${BASE_SHA}" "${BASE_NAME}" "${SCRATCH}/clone"
  refuse_linked_workflows "${SCRATCH}/clone"
  write_event "${HEAD_SHA}" "${BASE_SHA}" "${BASE_NAME}" "${SCRATCH}/event.json"
  if [[ "$(yq '.jobs | has("changes")' "${SCRATCH}/clone/.github/workflows/ci.yml")" == true ]]; then
    refuse_changed_scripts
    if ! (cd "${SCRATCH}/clone" && env -i PATH="${PATH}" HOME="${SCRATCH}/home" bash scripts/ci/changes.sh "${BASE_SHA}" "${HEAD_SHA}") >"${SCRATCH}/answers"; then
      fail "scripts/ci/changes.sh of HEAD failed; the plan needs its answers"
      exit 1
    fi
    [[ "${EVENT_NAME}" != push ]] || sed -i 's/=.*$/=true/' "${SCRATCH}/answers"
  else
    : >"${SCRATCH}/answers"
    echo "ci-replay: ci.yml has no job 'changes'; scripts/ci/changes.sh is not run" >&2
  fi
}

# act_said: the last 20 lines of act's log that are no JSON object (what act says before it has a job), colours removed.
act_said() {
  jq -rR '. as $l | (try ($l | fromjson | type) catch "text") as $t | select($t != "object") | $l' <"${SCRATCH}/act.log" 2>/dev/null |
    sed -e $'s/\x1b\\[[0-9;]*[A-Za-z]//g' | grep -v '^[[:space:]]*$' | tail -n 20 || true
}

# print_act_said: those lines on stderr, after a header; nothing when there are none.
print_act_said() {
  local said
  said="$(act_said)"
  [[ -z "${said}" ]] || printf 'ci-replay: act said:\n%s\n' "${said}" >&2
}

# dry_run_plan: act's dry run over the plan workflow, then the table on stdout (and SCRATCH/rows.tsv). Exit 1 on a failure.
dry_run_plan() {
  local rc=0
  write_plan_workflow "${SCRATCH}/clone" "${SCRATCH}/answers" "${SCRATCH}/wf"
  mapfile -t ARGS < <(act_args plan "" "${SCRATCH}/event.json" "${SCRATCH}/clone" "${SCRATCH}")
  run_act "${ARGS[@]}" || rc=$?
  jq -cR 'fromjson? | select(type == "object" and has("jobResult")) | {job: (.job | sub("\\s+$"; "")), jobID, matrix: (.matrix // {}), jobResult}' \
    <"${SCRATCH}/act.log" >"${SCRATCH}/results.json"
  if [[ "${rc}" -ne 0 ]]; then
    fail "act failed (exit ${rc})"
    jq -rR 'fromjson? | select(type == "object" and .level == "error") | .msg' <"${SCRATCH}/act.log" | sort -u >&2 || true
    print_act_said
    exit 1
  fi
  print_table "${SCRATCH}/results.json" "${SCRATCH}/clone" "${SCRATCH}/wf/answers.json" || exit 1
}

cmd_plan() {
  local base_ref="" var_file=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --base)
        [[ $# -ge 2 && -n "$2" ]] || {
          fail "--base needs a value (try --help)"
          exit 2
        }
        base_ref="$2"
        shift 2
        ;;
      --var-file)
        [[ $# -ge 2 && -n "$2" ]] || {
          fail "--var-file needs a value (try --help)"
          exit 2
        }
        var_file="$2"
        shift 2
        ;;
      --trust-head)
        TRUST_HEAD=true
        shift
        ;;
      *)
        fail "unknown argument '$1' (try --help)"
        exit 2
        ;;
    esac
  done
  refuse_unsafe_env
  [[ -z "${var_file}" || -f "${var_file}" ]] || {
    fail "--var-file ${var_file}: no such file"
    exit 2
  }
  need_cmd git jq yq act
  set_replay_image
  prepare_replay "${base_ref}" "${var_file}"
  dry_run_plan
  cat >&2 <<'EOF'
ci-replay: a local replay cannot show: permissions, OIDC, concurrency, required checks, on.*.paths, and the runner's exact
tools.
EOF
}

# needs_of FILE JOB: the names in `needs:` of a job of a workflow file, one per line.
needs_of() {
  JOB="$2" yq -o=json '.jobs[strenv(JOB)].needs // []' "$1" | jq -r 'if type == "array" then .[] else . end'
}

# refuse_reads FILE JOB: returns 3 and sets REFUSAL when the job reads needs.X.outputs of a job other than `changes` (also as
# needs['X'].outputs, needs.*.outputs or toJSON(needs), which read all the jobs it needs), or downloads an artifact. Every job it
# needs is a one-step stand-in in a replay, so it would read nothing. Returns 4 when yq or jq fails: the caller may run below
# `if`, where `set -e` is off, so each call is checked here.
refuse_reads() {
  local file="$1" job="$2" others json needs artifact
  json="$(JOB="${job}" yq -o=json '.jobs[strenv(JOB)]' "${file}")" || return 4
  needs="$(needs_of "${file}" "${job}")" || return 4
  others="$(jq -r --arg needs "${needs}" '
    [.. | strings] as $s
    | ([$s[] | scan("needs\\.([A-Za-z0-9_-]+)\\.outputs") | .[0]]
       + [$s[] | scan("needs\\[\\s*[\u0027\"]([A-Za-z0-9_-]+)[\u0027\"]\\s*\\]\\.outputs") | .[0]]
       + (if any($s[]; test("needs\\.\\*\\.outputs|toJSON\\(\\s*needs\\s*\\)"; "i")) then ($needs | split("\n")) else [] end))
    | unique | map(select(. != "changes" and . != "")) | join(", ")' <<<"${json}")" || return 4
  if [[ -n "${others}" ]]; then
    REFUSAL="${job} reads needs.${others}.outputs; a replay runs the jobs it needs as one-step stand-ins, so it would read nothing. Run the group that holds them, or the job on GitHub"
    return 3
  fi
  artifact="$(jq -r 'tojson | test("actions/download-artifact")' <<<"${json}")" || return 4
  if [[ "${artifact}" == true ]]; then
    REFUSAL="${job} downloads an artifact of another job; a replay runs the jobs it needs as one-step stand-ins, so it would miss the files. Run the group that holds them, or the job on GitHub"
    return 3
  fi
  return 0
}

# add_stand_ins FILE NAME...: each job NAME of the workflow file becomes a one-step job without needs of its own.
add_stand_ins() {
  local file="$1" n
  shift
  for n in "$@"; do
    [[ -n "${n}" ]] || continue
    NEED="${n}" yq -i '.jobs[strenv(NEED)] = {"runs-on": "ubuntu-24.04", "steps": [{"run": "true"}]}' "${file}" || return 1
  done
}

# write_run_workflow CLONE ANSWERS_FILE JOB OUT_DIR: OUT_DIR/ci.yml and OUT_DIR/lib/.github/workflows/NAME.yml, from the clone's
# workflows. JOB is `repo`, `backend/lint` or `backend` (a whole reusable workflow). The chosen job keeps everything; of a
# reusable workflow only the chosen nested job stays. Every job it needs, in ci.yml and inside the reusable workflow, becomes a
# one-step stand-in without needs of its own; `changes` carries the answers. Returns 3 with REFUSAL set when the job reads the
# outputs of a job other than `changes` or downloads an artifact; 4 when a tool fails (each call is checked: the caller may run
# this below `if`, where `set -e` is off). For a whole group the nested jobs stay as they are.
write_run_workflow() {
  local clone="$1" answers="$2" job="$3" out="$4" ci src lib caller nested="" uses file needs=() has name needs_out calls
  REFUSAL=""
  ci="${clone}/.github/workflows/ci.yml"
  caller="${job%%/*}"
  [[ "${job}" != */* ]] || nested="${job#*/}"
  rm -rf -- "${out}"
  mkdir -p "${out}/lib/.github/workflows" || return 4
  jq -Rn '[inputs | split("=") | {(.[0]): .[1]}] | add // {}' <"${answers}" >"${out}/answers.json" || return 4
  has="$(CALLER="${caller}" yq '.jobs | has(strenv(CALLER))' "${ci}")" || return 4
  if [[ "${has}" != true ]]; then
    REFUSAL="ci.yml has no job ${caller}"
    return 3
  fi
  uses="$(CALLER="${caller}" yq '.jobs[strenv(CALLER)].uses // ""' "${ci}")" || return 4
  if [[ -n "${nested}" && "${uses}" != ./.github/workflows/* ]]; then
    REFUSAL="${caller} is no reusable workflow of this repository, so it has no job ${nested}"
    return 3
  fi
  refuse_reads "${ci}" "${caller}" || return $?
  needs_out="$(needs_of "${ci}" "${caller}")" || return 4
  mapfile -t needs <<<"${needs_out}"
  CALLER="${caller}" EVENT_NAME="${EVENT_NAME}" yq \
    '.jobs |= with_entries(select(.key == strenv(CALLER))) | .on = [strenv(EVENT_NAME)]' "${ci}" >"${out}/ci.yml" || return 4
  add_stand_ins "${out}/ci.yml" ${needs[@]+"${needs[@]}"} || return 4
  ANSWERS_JSON="${out}/answers.json" yq -i \
    'with(select(.jobs.changes); .jobs.changes.outputs = load(strenv(ANSWERS_JSON)))' "${out}/ci.yml" || return 4
  [[ "${uses}" == ./.github/workflows/* ]] || return 0
  file="${uses##*/}"
  plain_workflow_name "${file}" || {
    REFUSAL="${caller}: '${file}' is not a plain workflow file name"
    return 3
  }
  src="${clone}/.github/workflows/${file}"
  lib="${out}/lib/.github/workflows/${file}"
  name="$(yq '.name' "${ci}")" || return 4
  # A job of a called workflow that calls another one: act would read the leaf raw from the clone, and nothing checks it.
  calls="$(yq -o=json '.jobs // {}' "${src}" | jq -r --arg n "${nested}" '[to_entries[] | select(($n == "" or .key == $n) and (.value | objects | has("uses"))) | .key] | join(", ")')" || return 4
  if [[ -n "${calls}" ]]; then
    REFUSAL="${file}: job ${calls} calls another workflow (uses); a replay does not check or run that. Run the job on GitHub"
    return 3
  fi
  if [[ -z "${nested}" ]]; then
    CALLER_NAME="${name}" yq '.name = strenv(CALLER_NAME)' "${src}" >"${lib}" || return 4
    local e
    for e in "${NO_TABLE[@]}"; do
      [[ "${e%%|*}" == "${caller}/"* ]] || continue
      e="${e%%|*}"
      JOB="${e#*/}" yq -i 'del(.jobs[strenv(JOB)])' "${lib}" || return 4
    done
  else
    has="$(NESTED="${nested}" yq '.jobs | has(strenv(NESTED))' "${src}")" || return 4
    if [[ "${has}" != true ]]; then
      REFUSAL="${file} has no job ${nested}"
      return 3
    fi
    refuse_reads "${src}" "${nested}" || return $?
    needs_out="$(needs_of "${src}" "${nested}")" || return 4
    mapfile -t needs <<<"${needs_out}"
    CALLER_NAME="${name}" NESTED="${nested}" yq \
      '.name = strenv(CALLER_NAME) | .jobs |= with_entries(select(.key == strenv(NESTED)))' "${src}" >"${lib}" || return 4
    add_stand_ins "${lib}" ${needs[@]+"${needs[@]}"} || return 4
  fi
  CALLER="${caller}" FILE_NAME="${file}" yq -i \
    '.jobs[strenv(CALLER)].uses = "replay/local/.github/workflows/" + strenv(FILE_NAME) + "@v0"' "${out}/ci.yml" || return 4
  return 0
}

# has_services WF_DIR: true when a job of the generated workflows has `services` (it reaches them at 127.0.0.1 only with
# --network host).
has_services() {
  local f
  for f in "$1/ci.yml" "$1"/lib/.github/workflows/*.yml; do
    [[ -f "${f}" ]] || continue
    [[ "$(yq '[.jobs.[] | select(has("services"))] | length' "${f}")" == 0 ]] || return 0
  done
  return 1
}

# valid_port_pair OLD=NEW: both are port numbers from 1 to 65535.
valid_port_pair() {
  [[ "$1" =~ ^([0-9]{1,5})=([0-9]{1,5})$ ]] || return 1
  ((10#${BASH_REMATCH[1]} >= 1 && 10#${BASH_REMATCH[1]} <= 65535 && 10#${BASH_REMATCH[2]} >= 1 && 10#${BASH_REMATCH[2]} <= 65535))
}

# workflow_files WF_DIR: the generated workflow files, one per line.
workflow_files() {
  local f
  for f in "$1/ci.yml" "$1"/lib/.github/workflows/*.yml; do
    [[ -f "${f}" ]] && printf '%s\n' "${f}"
  done
  return 0
}

# service_ports WF_DIR CALLER: one line for each host port of a service: JOB, SERVICE, PORT, PROTO (tab separated). A job of a
# reusable workflow is CALLER/job. The host side of `5432`, `5432:5432`, `127.0.0.1:5432:5432`, `[::1]:5432:5432` and a range
# `5000-5002:5000-5002`, with an optional /tcp or /udp; `127.0.0.1::5432` (a random host port) gives no line. A form that is not
# read has its text as PORT (check_ports says it is not checked).
service_ports() {
  local dir="$1" caller="$2" f prefix
  while IFS= read -r f; do
    prefix=""
    [[ "${f}" == "${dir}/ci.yml" ]] || prefix="${caller}/"
    yq -o=json '.jobs // {}' "${f}" | jq -r --arg p "${prefix}" '
      to_entries[] | .key as $j | (.value.services // {}) | to_entries[] | .key as $s
      | (.value.ports // [])[] | tostring
      | (if test("/udp$") then "udp" else "tcp" end) as $proto
      | sub("/(tcp|udp)$"; "") | sub("^\\[[^\\]]*\\]:"; "") | split(":")
      | (if length <= 2 then .[0] elif length == 3 then .[1] else join(":") end) as $host
      | select($host != "")
      | [$p + $j, $s, $host, $proto] | @tsv' || return 1
  done < <(workflow_files "${dir}")
}

# check_ports WF_DIR CALLER: tries to bind each host port of a service. Returns 1 when one is taken (TAKEN_JOB, TAKEN_SERVICE,
# TAKEN_PORT say which), 4 when a tool fails. A port that could not be tried, and a form that is not read, is a line in
# UNCHECKED_NOTES, and the check goes on.
check_ports() {
  local lines job service port proto rc out low="" high=""
  UNCHECKED_NOTES=()
  lines="$(service_ports "$1" "$2")" || return 4
  while IFS=$'\t' read -r job service port proto; do
    [[ -n "${job}" ]] || continue
    low=""
    if [[ "${port}" =~ ^([0-9]{1,5})(-([0-9]{1,5}))?$ ]]; then
      low=$((10#${BASH_REMATCH[1]}))
      high=$((10#${BASH_REMATCH[3]:-${BASH_REMATCH[1]}}))
    fi
    if [[ -z "${low}" ]] || ((low < 1 || high > 65535 || low > high)); then
      UNCHECKED_NOTES+=("port ${port} of service ${service} not checked")
      continue
    fi
    rc=0
    out="$(python3 -I -c "${PORT_PY}" "${low}-${high}" "${proto}")" || rc=$?
    if [[ "${rc}" -eq 1 && -n "${out}" ]]; then
      TAKEN_JOB="${job}"
      TAKEN_SERVICE="${service}"
      TAKEN_PORT="${out}"
      return 1
    fi
    if [[ "${rc}" -eq 3 && -n "${out}" ]]; then
      UNCHECKED_NOTES+=("port ${out} of service ${service} not checked")
      continue
    fi
    [[ "${rc}" -eq 0 ]] || return 4
  done <<<"${lines}"
  return 0
}

# remap_ports WF_DIR CALLER: applies each --port OLD=NEW to the generated workflow files (the clone is never touched). A pair
# that no service uses goes to PORT_NOT_USED. Returns 3 with REFUSAL set when a run: or with: text names :OLD, 4 when a tool fails.
remap_ports() {
  local dir="$1" caller="$2" m old new f ports hits names
  PORT_NOT_USED=()
  for m in ${PORT_MAPS[@]+"${PORT_MAPS[@]}"}; do
    old="${m%%=*}"
    new="${m#*=}"
    ports="$(service_ports "${dir}" "${caller}")" || return 4
    hits="$(awk -F'\t' -v p="${old}" '$3 == p' <<<"${ports}" | wc -l)"
    if [[ "${hits}" -eq 0 ]]; then
      PORT_NOT_USED+=("${old}")
      continue
    fi
    while IFS= read -r f; do
      names="$(yq -o=json '.jobs // {}' "${f}" | jq -r --arg old "${old}" '
        ":" + $old + "\\b" as $re
        | to_entries[] | .key as $j
        | ([(.value.steps // [])[] | select(((.run // "") | test($re)) or ((.with // {}) | tojson | test($re)))
            | ((.name // .run // .uses // "?") | split("\n")[0])]
          + (if ((.value.with // {}) | tojson | test($re)) then ["job " + $j] else [] end))[]')" || return 4
      if [[ -n "${names}" ]]; then
        REFUSAL="--port ${old}=${new}: step \"$(head -n 1 <<<"${names}")\" names :${old} in run or with, so the change would be incomplete. Run the job on GitHub, or free the port"
        return 3
      fi
    done < <(workflow_files "${dir}")
    while IFS= read -r f; do
      OLD="${old}" NEW="${new}" yq -i "${PORT_YQ}" "${f}" || return 4
    done < <(workflow_files "${dir}")
    echo "ci-replay: port ${old} changed to ${new} in the generated workflow (the clone is not changed)" >&2
  done
  return 0
}

# unset_vars WF_DIR: the variables (vars.NAME) that the generated workflows read and --var-file does not set, one name per line.
# GitHub gives an unset variable as an empty text; a replay does the same, so it says which ones.
unset_vars() {
  local f name names="" files
  files="$(workflow_files "$1")" || return 1
  [[ -n "${files}" ]] || return 1
  while IFS= read -r f; do
    names+="$(yq -o=json . "${f}" | jq -r '[.. | strings | scan("(?<![A-Za-z0-9_.-])vars(?:\\.([A-Za-z0-9_]+)|\\[\u0027([A-Za-z0-9_]+)\u0027\\]|\\[\"([A-Za-z0-9_]+)\"\\])") | map(select(. != null))[0]] | unique[]')" || return 1
    names+=$'\n'
  done <<<"${files}"
  names="$(sort -u <<<"${names}")"
  while IFS= read -r name; do
    [[ -n "${name}" ]] || continue
    grep -qE "^[[:space:]]*${name}[[:space:]]*=" "${SCRATCH}/vars" || printf '%s\n' "${name}"
  done <<<"${names}"
}

# check_maps_used TARGETS: with --all, every --port OLD=NEW must name a host port of a service of a job that will run. Else exit 2,
# before the first act run.
check_maps_used() {
  local line spec published="" m
  while IFS= read -r line; do
    [[ "$(jq -r 'all(.expected[]; .replay == "no")' <<<"${line}")" != true ]] || continue
    spec="$(jq -r '.spec' <<<"${line}")"
    write_run_workflow "${SCRATCH}/clone" "${SCRATCH}/answers" "${spec}" "${SCRATCH}/wf" || continue
    published+=" $(service_ports "${SCRATCH}/wf" "${spec%%/*}" | cut -f3 | tr '\n' ' ' || true)"
  done <<<"$1"
  for m in "${PORT_MAPS[@]}"; do
    [[ " ${published} " == *" ${m%%=*} "* ]] || {
      fail "--port ${m}: no service of any job publishes port ${m%%=*}"
      exit 2
    }
  done
}

# upload_stand_in OUT_DIR: actions/upload-artifact fails against act's own server. OUT_DIR holds a local composite action with
# the same inputs: it prints each path and how many files match, uploads nothing, and fails when none match and
# if-no-files-found is `error`. UPLOAD_REFS gets every pinned version that the clone's workflows and actions name, for
# --local-repository.
upload_stand_in() {
  local out="$1" clone="${SCRATCH}/clone"
  mkdir -p "${out}"
  cat >"${out}/action.yml" <<'EOF'
name: ci-replay upload stand-in
description: Prints each path and how many files match. Uploads nothing.
inputs:
  name: {description: ignored, default: artifact}
  path: {description: the paths, one per line, required: true}
  if-no-files-found: {description: error fails when no file matches, default: warn}
  retention-days: {description: ignored, default: ''}
  compression-level: {description: ignored, default: ''}
  overwrite: {description: ignored, default: ''}
  include-hidden-files: {description: ignored, default: ''}
  archive: {description: ignored, default: ''}
runs:
  using: composite
  steps:
    - shell: bash
      env:
        PATTERNS: ${{ inputs.path }}
        MISSING: ${{ inputs.if-no-files-found }}
      run: |
        shopt -s globstar nullglob
        total=0
        while read -r p; do
          [ -n "$p" ] || continue
          case "$p" in '!'*) continue ;; esac
          n=0
          for f in $p; do
            if [ -d "$f" ]; then n=$((n + $(find "$f" -type f | wc -l))); elif [ -e "$f" ]; then n=$((n + 1)); fi
          done
          echo "ci-replay stand-in: not uploaded: $p ($n file(s))"
          total=$((total + n))
        done <<< "$PATTERNS"
        if [ "$total" -eq 0 ]; then
          if [ "$MISSING" = error ]; then echo "::error::No files were found for the path; the real upload would fail"; exit 1; fi
          echo "::warning::No files were found for the path"
        fi
EOF
  mapfile -t UPLOAD_REFS < <({ grep -rhoE 'actions/upload-artifact@[A-Za-z0-9._-]+' "${clone}/.github/workflows" "${clone}/.github/actions" 2>/dev/null || true; } | sort -u)
}

# build_image: the runner image, built once and named by the content of its Dockerfile. The build needs the network (Ubuntu's
# packages) and starts from an empty context.
build_image() {
  if docker image inspect "${REPLAY_IMAGE}" >/dev/null 2>&1; then return 0; fi
  echo "ci-replay: building ${REPLAY_IMAGE} from scripts/ci/ci-replay.Dockerfile (once; it needs the network)" >&2
  mkdir -p "${SCRATCH}/empty"
  docker build -f "${DOCKERFILE}" -t "${REPLAY_IMAGE}" "${SCRATCH}/empty" >&2 || {
    fail "docker could not build ${REPLAY_IMAGE}"
    exit 1
  }
}

# take_lock: one run at a time. act names its containers after the workflow and the job, so two runs would collide, whatever
# TMPDIR says. The library's run_lock keeps the lock in a private folder of the user ($XDG_RUNTIME_DIR, else below $HOME), never
# below TMPDIR, and refuses a symbolic link. act inherits the lock, so it holds while act works.
take_lock() {
  TMPDIR="" run_lock ci-replay
}

# left_over_note: act removes its container itself; this only says what may be left. It never touches one.
left_over_note() {
  echo "ci-replay: act removes its container itself; if one is left, its name begins with act-. Look with: docker ps -a --filter 'name=^/act-' (a real name is act-frontend-CI-ESLint-<hash>; a container of another program can begin with act- too, so look at the image: ours is ci-replay-runner)" >&2
}

# interrupted_note: after Ctrl-C (or TERM, HUP) while act ran.
interrupted_note() {
  case "${_LIB_EXIT_RC:-}" in 130 | 143 | 129) ;; *) return 0 ;; esac
  [[ "${ACT_STARTED:-0}" == 1 ]] || return 0
  echo "ci-replay: interrupted." >&2
  left_over_note
}

# units_json: the units of the plan (one per job), from SCRATCH/rows.tsv, as a JSON list. `legs` holds the labels of the matrix legs
# that a run must give a result for (after --matrix KEY:VALUE, only the legs whose matrix has that value for that key). `nlegs` and
# `matched` say how many legs there were and whether --matrix kept any.
units_json() {
  local pairs
  pairs="$(printf '%s\n' ${MATRIX_VALUES[@]+"${MATRIX_VALUES[@]}"} | jq -Rn '[inputs | select(length > 0) | capture("^(?<k>[^:]+):(?<v>.*)$")]')"
  jq -Rn --argjson pairs "${pairs}" '
    [inputs | split("\t") | {name: .[0], replay: .[1], why: .[2], caller: .[3], job_id: .[4], unsafe: .[7], partly: .[8], legs: [{label: .[5], matrix: (.[6] | fromjson)}]}]
    | reduce .[] as $r ([]; if any(.[]; .name == $r.name) then map(if .name == $r.name then .legs += $r.legs else . end) else . + [$r] end)
    | map(.name as $n | .legs |= map(select(.label != $n))
        | .nlegs = (.legs | length)
        | (.legs | map(select(. as $l | all($pairs[]; . as $p | ($l.matrix | has($p.k)) and ($l.matrix[$p.k] | if type == "string" then . else tojson end) == $p.v)))) as $m
        | .matched = (($m | length) > 0)
        | .legs |= ((if ($m | length) > 0 then $m else . end) | map(.label)))' <"${SCRATCH}/rows.tsv"
}

# with_token_steps EXPECTED_JSON WF_DIR: the expected jobs, each with token_steps (the names of its steps that read github.token or
# a secret, in env, with or run) and token_ids (the same steps by their act step id: the step's `id`, else its number in the job,
# counted from 0). A failed step among them is partial, not failed: a replay has no token. The id is what act's log carries for a
# step whose name is a long or multi-line `run`.
with_token_steps() {
  local json="$1" wf="$2" i n caller id file found
  n="$(jq length <<<"${json}")"
  for ((i = 0; i < n; i++)); do
    caller="$(jq -r ".[${i}].caller" <<<"${json}")"
    id="$(jq -r ".[${i}].job_id" <<<"${json}")"
    file="${wf}/ci.yml"
    if [[ -n "${caller}" ]]; then
      file="${wf}/lib/.github/workflows/$(CALLER="${caller}" yq '.jobs[strenv(CALLER)].uses | sub(".*/"; "") | sub("@v0$"; "")' "${wf}/ci.yml")"
    fi
    found="$(JOB="${id}" yq -o=json '.jobs[strenv(JOB)].steps // []' "${file}" |
      jq -c --arg hosted "${HOSTED_RE}" '[to_entries[] | select((.value | tojson | test("(^|[^A-Za-z0-9_/.-])secrets\\s*[.\\[]|toJSON\\(\\s*secrets\\s*\\)|github\\.token"; "i")) or ((.value.uses // "") | test($hosted)))]
        | {names: map(.value.name // .value.run // .value.uses), ids: map(.value.id // (.key | tostring))}')"
    json="$(jq -c --argjson i "${i}" --argjson f "${found}" '.[$i].token_steps = $f.names | .[$i].token_ids = $f.ids' <<<"${json}")"
  done
  printf '%s\n' "${json}"
}

# run_target SPEC EXPECTED_JSON ALL: one act run for a job (SPEC as plan prints it), its events appended to SCRATCH/events.log and
# its expected jobs to SCRATCH/target.NNN. A job that plan says it cannot replay is not run. A refused job is exit 2, or in
# --all a job that cannot be replayed.
run_target() {
  local spec="$1" expected="$2" all="$3" refused actjob rc=0 names started elapsed hint unset_names note name list=""
  refused="$(jq -r '[.[] | select((.unsafe // "") != "") | .name + ": refused: " + .unsafe + " would give the job something of this computer"] | first // empty' <<<"${expected}")"
  if [[ -n "${refused}" && "${all}" != true ]]; then
    fail "${refused}"
    exit 2
  fi
  if [[ "$(jq -r 'all(.[]; .replay == "no")' <<<"${expected}")" == true ]]; then
    printf '%s\n' "${expected}" >"${SCRATCH}/target.$(printf '%03d' "${TARGET_N}")"
    return 0
  fi
  write_run_workflow "${SCRATCH}/clone" "${SCRATCH}/answers" "${spec}" "${SCRATCH}/wf" || rc=$?
  if [[ "${rc}" -eq 4 ]]; then
    fail "could not write the workflow for ${spec}: yq or jq failed"
    exit 1
  fi
  if [[ "${rc}" -eq 0 ]]; then remap_ports "${SCRATCH}/wf" "${spec%%/*}" || rc=$?; fi
  if [[ "${rc}" -eq 4 ]]; then
    fail "could not write the workflow for ${spec}: yq or jq failed"
    exit 1
  fi
  if [[ "${rc}" -ne 0 ]]; then
    rc=0
    if [[ "${all}" != true ]]; then
      fail "${REFUSAL}"
      exit 2
    fi
    expected="$(jq -c --arg why "${REFUSAL}" 'map(.replay = "no" | .why = $why)' <<<"${expected}")"
    printf '%s\n' "${expected}" >"${SCRATCH}/target.$(printf '%03d' "${TARGET_N}")"
    return 0
  fi
  if [[ ${#PORT_NOT_USED[@]} -gt 0 && "${all}" != true ]]; then
    fail "--port ${PORT_NOT_USED[0]}: no service of ${spec} publishes port ${PORT_NOT_USED[0]}"
    exit 2
  fi
  expected="$(with_token_steps "${expected}" "${SCRATCH}/wf")"
  printf '%s\n' "${expected}" >"${SCRATCH}/target.$(printf '%03d' "${TARGET_N}")"
  rc=0
  check_ports "${SCRATCH}/wf" "${spec%%/*}" || rc=$?
  if [[ "${rc}" -eq 4 ]]; then
    fail "could not check the ports for ${spec}: yq, jq or python3 failed"
    exit 1
  fi
  if [[ "${rc}" -eq 1 ]]; then
    hint="$(python3 -I -c "${PORT_PY}" free)" || hint=""
    names="$(jq -c '[.[].name]' <<<"${expected}")"
    jq -nc --argjson t "${names}" --arg job "${TAKEN_JOB}" --arg svc "${TAKEN_SERVICE}" --arg port "${TAKEN_PORT}" --arg hint "${hint}" \
      '{replay: "port-taken", targets: $t, job: $job, service: $svc, port: ($port | tonumber), hint: (if $hint == "" then "" else "--port " + $port + "=" + $hint end)}' \
      >>"${SCRATCH}/events.log"
    echo "ci-replay: ${spec}: port ${TAKEN_PORT} of service ${TAKEN_SERVICE} is taken; act is not started" >&2
    return 0
  fi
  if [[ ${#UNCHECKED_NOTES[@]} -gt 0 ]]; then
    jq -nc --argjson t "$(jq -c '[.[].name]' <<<"${expected}")" '{replay: "port-unchecked", targets: $t, notes: $ARGS.positional}' \
      --args "${UNCHECKED_NOTES[@]}" >>"${SCRATCH}/events.log"
    printf 'ci-replay: %s: %s\n' "${spec}" "${UNCHECKED_NOTES[@]}" >&2
  fi
  unset_names="$(unset_vars "${SCRATCH}/wf")" || {
    fail "could not read the variables of ${spec}: yq or jq failed"
    exit 1
  }
  if [[ -n "${unset_names}" ]]; then
    while IFS= read -r name; do list+="${list:+, }vars.${name}"; done <<<"${unset_names}"
    note="reads ${list} that --var-file does not set (empty here)"
    jq -nc --argjson t "$(jq -c '[.[].name]' <<<"${expected}")" --arg n "${note}" '{replay: "vars-unset", targets: $t, notes: [$n]}' >>"${SCRATCH}/events.log"
    printf 'ci-replay: %s: %s\n' "${spec}" "${note}" >&2
  fi
  upload_stand_in "${SCRATCH}/upload"
  NETWORK=bridge
  ! has_services "${SCRATCH}/wf" || NETWORK=host
  actjob="$(jq -r '.[0] | if .caller != "" then .caller else .job_id end' <<<"${expected}")"
  mapfile -t ARGS < <(act_args run "${actjob}" "${SCRATCH}/event.json" "${SCRATCH}/clone" "${SCRATCH}")
  echo "ci-replay: running ${spec} (network ${NETWORK})" >&2
  ACT_STARTED=1
  started="${SECONDS}"
  jq -nc --argjson t "$(jq -c '[.[].name]' <<<"${expected}")" '{replay: "start", targets: $t}' >>"${SCRATCH}/events.log"
  [[ -z "${DOCKER_ROOT}" ]] || WATCH_DISK=1
  run_act "${ARGS[@]}" || rc=$?
  WATCH_DISK=0
  elapsed=$((SECONDS - started))
  cat "${SCRATCH}/act.log" >>"${SCRATCH}/events.log"
  names="$(jq -c '[.[].name]' <<<"${expected}")"
  # 124 is the limit; 137 is timeout's kill after the limit. 137 sooner is a kill from outside (the kernel, often for memory).
  if [[ -s "${SCRATCH}/disk-full" ]]; then
    jq -nc --argjson t "${names}" --rawfile r "${SCRATCH}/disk-full" '{replay: "disk-full", targets: $t, reason: ($r | rtrimstr("\n"))}' >>"${SCRATCH}/events.log"
    cat "${SCRATCH}/disk-full" >&2
    rm -f "${SCRATCH}/disk-full"
    left_over_note
  elif [[ "${rc}" -eq 124 || ("${rc}" -eq 137 && "${elapsed}" -ge "${TIMEOUT_SECS}") ]]; then
    jq -nc --argjson t "${names}" '{replay: "timeout", targets: $t}' >>"${SCRATCH}/events.log"
    echo "ci-replay: ${spec}: the timeout came; act was stopped" >&2
    left_over_note
  elif [[ "${rc}" -ne 0 ]]; then
    jq -nc --argjson t "${names}" --argjson c "${rc}" --argjson s "$(act_said | jq -Rsc 'split("\n") | map(select(. != ""))')" \
      '{replay: "act-exit", code: $c, targets: $t, says: $s}' >>"${SCRATCH}/events.log"
    echo "ci-replay: ${spec}: act ended with exit ${rc}" >&2
    jq -rR 'fromjson? | select(type == "object" and .level == "error") | .msg' <"${SCRATCH}/act.log" | sort -u >&2 || true
    print_act_said
  fi
}

cmd_run() {
  local base_ref="" var_file="" job="" all=false accept=false out="" minutes=60 matrix targets line spec expected skipped_why
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --all)
        all=true
        shift
        ;;
      --accept-counts)
        accept=true
        shift
        ;;
      --trust-head)
        TRUST_HEAD=true
        shift
        ;;
      --base | --var-file | --matrix | --event | --timeout | --out | --port | --min-free)
        [[ $# -ge 2 && -n "$2" ]] || {
          fail "$1 needs a value (try --help)"
          exit 2
        }
        case "$1" in
          --base) base_ref="$2" ;;
          --var-file) var_file="$2" ;;
          --matrix) matrix="$2" ;;
          --event) EVENT_NAME="$2" ;;
          --timeout) minutes="$2" ;;
          --out) out="$2" ;;
          --min-free)
            [[ "$2" =~ ^[1-9][0-9]{0,4}$ ]] || {
              fail "--min-free needs a whole number of GB, not '$2'"
              exit 2
            }
            MIN_FREE_GB="$2"
            ;;
          --port)
            valid_port_pair "$2" || {
              fail "--port needs OLD=NEW, two port numbers from 1 to 65535, not '$2'"
              exit 2
            }
            PORT_MAPS+=("$2")
            ;;
        esac
        if [[ "$1" == --matrix ]]; then
          [[ "${matrix}" =~ ^[^:]+:.+$ ]] || {
            fail "--matrix needs KEY:VALUE, not '${matrix}'"
            exit 2
          }
          EXTRA_ARGS+=(--matrix "${matrix}")
          MATRIX_VALUES+=("${matrix}")
        fi
        shift 2
        ;;
      -*)
        fail "unknown argument '$1' (try --help)"
        exit 2
        ;;
      *)
        [[ -z "${job}" ]] || {
          fail "one JOB only, or --all (try --help)"
          exit 2
        }
        job="$1"
        shift
        ;;
    esac
  done
  if [[ "${all}" == true && -n "${job}" ]] || [[ "${all}" != true && -z "${job}" ]]; then
    fail "run needs a JOB or --all, not both (try --help)"
    exit 2
  fi
  [[ "${EVENT_NAME}" == pull_request || "${EVENT_NAME}" == push ]] || {
    fail "--event is pull_request or push, not '${EVENT_NAME}'"
    exit 2
  }
  [[ "${minutes}" =~ ^[1-9][0-9]{0,5}$ ]] || {
    fail "--timeout needs a whole number of minutes, not '${minutes}'"
    exit 2
  }
  refuse_unsafe_env
  [[ -z "${var_file}" || -f "${var_file}" ]] || {
    fail "--var-file ${var_file}: no such file"
    exit 2
  }
  if [[ -n "${out}" && -d "${out}" && -n "$(ls -A -- "${out}")" ]]; then
    fail "--out ${out} is not empty; old logs must not stand beside new results. Use a new folder."
    exit 2
  fi
  need_cmd git jq yq act docker flock timeout python3
  set_replay_image
  take_lock
  prepare_replay "${base_ref}" "${var_file}"
  dry_run_plan >/dev/null
  TIMEOUT_SECS=$((minutes * 60))
  units_json >"${SCRATCH}/units.json"
  targets="$(jq -c --arg job "${job}" --argjson all "${all}" '
    if $all then [.[] | select(.replay == "yes" or .replay == "partly" or (.replay == "no" and .name != "changes" and .name != "ci-ok")) | {spec: .name, expected: [.]}]
    elif any(.[]; .name == $job) then [.[] | select(.name == $job) | {spec: .name, expected: [.]}]
    else [{spec: $job, expected: [.[] | select(.caller == $job)]} | select(.expected | length > 0)] end | .[]' "${SCRATCH}/units.json")"
  if [[ -z "${targets}" ]]; then
    if [[ "${all}" == true ]]; then
      fail "the plan has no job to run"
    else
      skipped_why="$(jq -r --arg c "${job%%/*}" '[.[] | select(.name == $c and .replay == "skipped") | .why] | first // empty' "${SCRATCH}/units.json")"
      if [[ -n "${skipped_why}" ]]; then
        fail "${job%%/*} is skipped for this change (condition: ${skipped_why}), so there is nothing to run for '${job}'. --event push runs it"
      else
        fail "no job '${job}' in the plan. The jobs are: $(jq -r '[.[].name] | join(", ")' "${SCRATCH}/units.json")"
      fi
    fi
    exit 2
  fi
  if [[ "${all}" != true && ${#MATRIX_VALUES[@]} -gt 0 ]] &&
    jq -es 'any(.[]; any(.expected[]; .nlegs > 0)) and (any(.[]; any(.expected[]; .matched)) | not)' <<<"${targets}" >/dev/null; then
    fail "--matrix ${MATRIX_VALUES[*]}: no matrix leg of ${job} has that key and value"
    exit 2
  fi
  if [[ -z "${out}" ]]; then
    mkdir -p "${XDG_STATE_HOME:-${HOME}/.local/state}/ci-replay"
    out="$(mktemp -d "${XDG_STATE_HOME:-${HOME}/.local/state}/ci-replay/run.XXXXXX")"
  else
    mkdir -p "${out}"
  fi
  : >"${SCRATCH}/events.log"
  TARGET_N=0
  if [[ "${all}" == true && ${#PORT_MAPS[@]} -gt 0 ]]; then check_maps_used "${targets}"; fi
  if jq -es 'any(.[].expected[]; .replay != "no")' <<<"${targets}" >/dev/null; then
    check_space
    build_image
  fi
  while IFS= read -r line; do
    spec="$(jq -r '.spec' <<<"${line}")"
    expected="$(jq -c '.expected' <<<"${line}")"
    TARGET_N=$((TARGET_N + 1))
    run_target "${spec}" "${expected}" "${all}"
  done <<<"${targets}"
  jq -s 'add | map(del(.nlegs, .matched, .unsafe))' "${SCRATCH}"/target.* >"${SCRATCH}/expected.json"
  local rc=0
  local count_args=(--counts-file "${XDG_STATE_HOME:-${HOME}/.local/state}/ci-replay/counts.json" --repo "${REPLAY_KEY}")
  [[ "${accept}" != true ]] || count_args+=(--accept-counts)
  python3 -I "${REPO_ROOT}/scripts/ci/replay_results.py" --log "${SCRATCH}/events.log" --expected "${SCRATCH}/expected.json" --out "${out}" "${count_args[@]}" || rc=$?
  echo "ci-replay: the report (results.json and one log per job) is in ${out}" >&2
  if grep -q 'ci-replay stand-in: not uploaded' "${SCRATCH}/events.log"; then
    echo "ci-replay: note: actions/upload-artifact is a stand-in here; the paths were checked and nothing was uploaded" >&2
  fi
  if [[ "${rc}" -ne 0 ]]; then
    echo "ci-replay: not every job passed. Only passed and skipped are green; partial means a part of the job was not replayed." >&2
  fi
  cat >&2 <<'EOF'
ci-replay: a local replay cannot show: permissions, OIDC, concurrency, required checks, on.*.paths, and the runner's exact
tools. The image is a close copy of GitHub's, not GitHub's.
EOF
  exit "${rc}"
}

main() {
  # parse_common_flags takes these and nothing here reads them; a replay must not start when the user asked for a dry run.
  local arg
  for arg in "$@"; do
    case "${arg}" in
      --) break ;;
      --dry-run | --yes | -q | --quiet)
        fail "unknown option '${arg}': ci-replay.sh has no such mode (try --help)"
        exit 2
        ;;
      *) ;;
    esac
  done
  parse_common_flags "$@"
  set -- "${LIB_ARGS[@]+"${LIB_ARGS[@]}"}"
  case "${1:-}" in
    plan)
      shift
      cmd_plan "$@"
      ;;
    run)
      shift
      cmd_run "$@"
      ;;
    *)
      fail "usage: ci-replay.sh plan|run ... (try --help)"
      exit 2
      ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
