#!/usr/bin/env bash
# your-service-name — adaptable service template (see wiki/getting-started.md)
# ===========================================================================
# kind-up.sh — create (or reuse, or delete) the local kind cluster `fst`
# ===========================================================================
# The cluster is always named fst and its kubeconfig is always .local/kind/kubeconfig: every kind call
# passes --name fst and --kubeconfig, so nothing writes ~/.kube/config, and no call lists or touches
# another cluster. The node image is pinned by digest in tools/kind-nodes.tsv, one row per leg.
# `make kind-up` and `make kind-down` run it; scripts/kind-deploy.sh deploys into it.
#
# Usage: kind-up.sh [--node floor|newest] [--delete]
#   --node LEG   the node image of that leg (default floor: the chart's kubeVersion floor)
#   --delete     delete fst and .local/kind instead
# Files: .local/kind (scripts/lib/kind.sh; only FST_KIND_DIR, under .local/, overrides it). The pinned
#      kind comes first on PATH (make and CI put .tools/bin there).
# Writes: the cluster fst (a kind node container), .local/kind/kubeconfig (and .part), mode 600; --delete
#      removes them. The run banner and the step table go to stderr; stdout is the "kind-up: ..." lines only.
# Exit codes: 0 ok; 1 failure (a different node image already runs), or bash older than 4 (macOS's own
#      bash 3.2: the shared library needs bash 4); 2 usage or unknown leg; 127 kind missing (the shell's
#      "command not found"). A missing docker is not checked here: `docker inspect` failing reads as "no
#      cluster", and kind create then fails with its own exit code. 130 / 143 / 129 stopped by INT / TERM / HUP.
# ===========================================================================
set -Eeuo pipefail
set -o errtrace
if ((BASH_VERSINFO[0] < 4)); then
  echo "kind-up.sh: needs bash 4 or newer, this is bash $BASH_VERSION (on macOS: brew install bash, then run it with that bash)" >&2
  exit 1
fi

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=/dev/null
source "$REPO_ROOT/scripts/lib/common.sh"
trap 'lib_err_trap "kind-up" "${LINENO}" "${BASH_COMMAND}" "$?"' ERR
# shellcheck source=/dev/null
source "$REPO_ROOT/scripts/lib/kind.sh"
KUBECONFIG_FILE="$KIND_DIR/kubeconfig"

usage() { sed -n '/^# Usage:/,/^# Files:/s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"; }

leg_image() { awk -F'\t' -v leg="$1" '!/^#/ && $1 == leg {print $3}' "$REPO_ROOT/tools/kind-nodes.tsv"; }

ORIG_ARGS=("$@")   # the run banner shows the command as typed
leg=floor delete=false
while [[ $# -gt 0 ]]; do
  case "$1" in
    --node)
      # A value is a word that is present, not empty and does not start with "-"; the text is never printed.
      [[ $# -ge 2 && -n "$2" && "$2" != -* ]] || LIB_EXIT=2 die "--node needs a value (the word after it is not printed)"
      # Checked here, for every --node and with --delete too: the run banner shows the command as typed.
      [[ -n "$(leg_image "$2")" ]] || LIB_EXIT=2 die "no such leg in tools/kind-nodes.tsv (floor or newest; the text given is not printed)"
      leg="$2"; shift 2 ;;
    --delete) delete=true; shift ;;
    -h|--help) usage; exit 0 ;;
    *)
      # Only an option's name is printed, up to the first "=": any other text may be a value, or half of one.
      [[ "${1%%=*}" =~ ^(--[A-Za-z0-9-]+|-[A-Za-z])$ ]] || LIB_EXIT=2 die "unexpected argument (its text is not printed; try --help)"
      LIB_EXIT=2 die "unknown option '${1%%=*}' (try --help)" ;;
  esac
done

exit_hook_add true   # the registry first, so the step table's hook is not the first registration
# TERM and HUP: the library traps them, and bash runs a trap only after the foreground child (kind, helm) ends,
# which can be minutes. The default action ends this script at once, still runs the EXIT hooks, and the caller
# sees 143 or 129. INT keeps the library's trap.
trap - TERM HUP
if [[ "$delete" == true ]]; then
  run_banner "kind-up" "cluster=$CLUSTER" -- ${ORIG_ARGS[@]+"${ORIG_ARGS[@]}"}
  step_begin "delete cluster $CLUSTER"
  kind delete cluster --name "$CLUSTER" --kubeconfig "$KUBECONFIG_FILE"
  step_end
  step_begin "remove the kind files"
  # Only the files the scripts create, then the directory if nothing else is in it.
  for file in "${KIND_FILES[@]}"; do rm -f "$KIND_DIR/$file"; done
  if [[ -d "$KIND_DIR" ]] && ! rmdir "$KIND_DIR" 2>/dev/null; then
    echo "kind-up: left $KIND_DIR: it holds files the kind scripts did not create"
  fi
  step_end
  echo "kind-up: deleted $CLUSTER"
  exit 0
fi

image="$(leg_image "$leg")"
[[ -n "$image" ]] || die "no image for the $leg leg in tools/kind-nodes.tsv"
run_banner "kind-up" "cluster=$CLUSTER leg=$leg" -- ${ORIG_ARGS[@]+"${ORIG_ARGS[@]}"}
# The kubeconfig is a credential: nothing the script creates from here on is readable by others (the
# only files are the kubeconfig and its .part). One written by an older run with a wider mode is tightened.
umask 077
mkdir -p "$KIND_DIR"
for file in "$KUBECONFIG_FILE" "$KUBECONFIG_FILE.part"; do [[ ! -e "$file" ]] || chmod 600 "$file"; done
# The node container of fst, by its exact name: is the cluster there, and on which image?
if current="$(docker inspect --format '{{.Config.Image}}' "$CLUSTER-control-plane" 2>/dev/null)"; then
  [[ "$current" == "$image" ]] ||
    die "$CLUSTER already runs $current, not the $leg image $image: run make kind-down first"
  echo "kind-up: reusing $CLUSTER ($leg, $image)"
  step_begin "reuse $CLUSTER: rewrite its kubeconfig"
  kind get kubeconfig --name "$CLUSTER" > "$KUBECONFIG_FILE.part"
  mv "$KUBECONFIG_FILE.part" "$KUBECONFIG_FILE"
  step_end
else
  step_begin "create cluster $CLUSTER"
  kind create cluster --name "$CLUSTER" --kubeconfig "$KUBECONFIG_FILE" --image "$image" --wait 300s
  step_end
fi
chmod 600 "$KUBECONFIG_FILE"
echo "kind-up: $CLUSTER is up; KUBECONFIG=$KUBECONFIG_FILE"
