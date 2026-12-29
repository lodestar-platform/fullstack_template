#!/usr/bin/env bash
# upgrade-proof.sh — the upgrade of wiki/upgrade-to-v5.md, run with data on a kind cluster of its own.
#
# It clones this repository into a temp folder, adopts the old release as myservice with a change of its own, and
# merges the new one with infra/adapt/upgrade-merge.sh, as the guide says. Then, on a new kind cluster:
#   1. the running release: install the old one, write rows, upgrade, helm rollback, upgrade again; the same rows,
#      the same volume and no object left over each time;
#   2. a release with another name: the upgrade must stop, and the values it prints must make it pass;
#   3. production to prod: dump the old database, restore it into prod, compare the rows, remove the old one.
# It installs with --env local (values.local.yaml) in the namespaces named: the data and the names are proved,
# not a production's values. Uncommitted changes of this repository are NOT in the new release.
# It deletes only the cluster and the image tags that this run made.
#
# Usage: scripts/ci/upgrade-proof.sh CLUSTER [--old REF] [--new REF]
#        scripts/ci/upgrade-proof.sh -h|--help
#   CLUSTER     the name of the kind cluster to make; one that exists is refused
#   --old REF   the release to upgrade from (default: the newest 7.x tag, the last with the full chart). A 4.x one
#               runs all three parts; from 5.0 on nothing is renamed, so only part 1 runs.
#   --new REF   the release to upgrade to (default: HEAD)
#
# Needs: docker, kind, helm, kubectl, yq, jq, git, gzip; this repository's .tools and .venv (the adoption of the old
# release renders and formats with them); network access for the image builds.
# Exit codes: 0 every check passed; 1 a check or a step failed; 2 wrong arguments or a refusal; 127 a tool is missing;
# 130, 143 or 129 after INT, TERM or HUP (the cluster is removed first). A failing command's own status otherwise.
set -Eeuo pipefail
set -o errtrace

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=/dev/null
source "${REPO_ROOT}/scripts/lib/common.sh"
trap 'lib_err_trap "upgrade-proof" "${LINENO}" "${BASH_COMMAND}" "$?"' ERR
# shellcheck source=/dev/null
source "${REPO_ROOT}/scripts/lib/kind.sh"
# shellcheck source=/dev/null
source "${REPO_ROOT}/scripts/lib/kind-release.sh"
: "${KIND_ROOT?set by lib/kind.sh}"

usage() { sed -n '2,/^set -/{/^#/s/^# \{0,1\}//p}' "${BASH_SOURCE[0]}"; }

ORIG_ARGS=("$@")
cluster="" old="" new=HEAD
while [[ $# -gt 0 ]]; do
  case "$1" in
    --old | --new)
      [[ $# -ge 2 && "$2" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ ]] || LIB_EXIT=2 die "$1 needs a commit or ref (the text given is not printed)"
      if [[ "$1" == --old ]]; then old="$2"; else new="$2"; fi
      shift 2
      ;;
    -h | --help)
      usage; exit 0
      ;;
    -*) refuse_arg "$1" ;;
    *)
      [[ -z "${cluster}" ]] || refuse_arg "$1"
      cluster="$1"; shift
      ;;
  esac
done
[[ -n "${cluster}" ]] || LIB_EXIT=2 die "name the kind cluster to make: upgrade-proof.sh CLUSTER"
need_label CLUSTER "${cluster}"
need_tool git docker kind helm kubectl yq jq gzip
[[ -x "${REPO_ROOT}/.venv/bin/ruff" && -d "${REPO_ROOT}/.tools" ]] ||
  LIB_EXIT=2 die "this repository needs its .tools and .venv: make tools, uv sync"
if [[ -z "${old}" ]]; then
  old="$(cd "${REPO_ROOT}" && bash infra/adapt/upgrade-merge.sh --last-full refs/tags)"
  [[ -n "${old}" ]] || LIB_EXIT=2 die "no 7.x tag here: fetch the tags (git fetch --tags), or give --old"
fi
old="$(git -C "${REPO_ROOT}" rev-parse --verify --quiet "${old}^{commit}")" || LIB_EXIT=2 die "--old is not a commit here"
new="$(git -C "${REPO_ROOT}" rev-parse --verify --quiet "${new}^{commit}")" || LIB_EXIT=2 die "--new is not a commit here"

# The one cluster this run makes: never one that is there already.
CLUSTER="${cluster}"
CONTEXT="kind-${cluster}"
clusters="$(kind get clusters)" || die "kind does not answer; is docker running?"
! grep -qxF -- "${CLUSTER}" <<<"${clusters}" || LIB_EXIT=2 die "a kind cluster ${CLUSTER} exists; this run makes its own, so choose another name"

# ---- Cleanup: only what this run made --------------------------------------
WORK="" made=false
built=()
cleanup() {
  local rc="${_LIB_EXIT_RC:-0}" ref
  trap '' INT TERM HUP # a second Ctrl-C must not stop the removal
  if [[ "${made}" == true ]]; then
    if ((rc != 0)); then
      echo "upgrade-proof: the cluster's state before it is removed:" >&2
      kubectl --context "${CONTEXT}" get pods -A --request-timeout=10s >&2 || true
      kubectl --context "${CONTEXT}" get events -A --sort-by=.lastTimestamp --request-timeout=10s 2>/dev/null | tail -n 30 >&2 || true
    fi
    echo "upgrade-proof: deleting the cluster ${CLUSTER}" >&2
    kind delete cluster --name "${CLUSTER}" --kubeconfig "${KUBECONFIG}" >/dev/null 2>&1 ||
      warn_line "could not delete the cluster; run: kind delete cluster --name ${CLUSTER}"
  fi
  # A tag is left only when the run stopped between the build and the load.
  for ref in ${built[@]+"${built[@]}"}; do docker image rm "${ref}" >/dev/null 2>&1 || true; done
  [[ -z "${WORK}" ]] || rm -rf -- "${WORK}"
}
exit_hook_add cleanup
# As in kind-deploy.sh: the default action ends the script at once, and the EXIT hooks still run.
trap - TERM HUP

WORK="$(mktemp -d "${TMPDIR:-/tmp}/upgrade-proof.XXXXXX")"
mkdir -p "${WORK}/bin"
# Nothing of the caller's deploy settings or cluster reaches the steps.
for name in $(compgen -e | grep -E '^(DEPLOY_|HELM_|ALLOW_)' || true); do unset "${name}"; done
unset LIB_CHART_DIR LIB_BREAK_GLASS DRY_RUN
# The images are built by the default builder, not by one the caller has selected.
export KUBECONFIG="${WORK}/kubeconfig" BUILDX_BUILDER=default
export GIT_AUTHOR_NAME=upgrade-proof GIT_AUTHOR_EMAIL=upgrade-proof@example.test
export GIT_COMMITTER_NAME=upgrade-proof GIT_COMMITTER_EMAIL=upgrade-proof@example.test
export PATH="${WORK}/bin:${REPO_ROOT}/.tools/bin:${REPO_ROOT}/.venv/bin:${PATH}"
run_banner "upgrade-proof" "cluster=${CLUSTER}  old=${old:0:12}  new=${new:0:12}" -- ${ORIG_ARGS[@]+"${ORIG_ARGS[@]}"}

step_open=false
step() { # title, table name
  if [[ "${step_open}" == true ]]; then step_end; fi
  step_begin "$2"
  step_open=true
  printf '\n==> %s\n' "$1"
}
ok() { echo "ok   $*"; }

# ---- The adopter's project, as the guide has it ----------------------------
project="${WORK}/project"
old_tree="${WORK}/old"
# pgit: git in the project, without the caller's hooks or signing.
pgit() { git -C "${project}" -c core.hooksPath=/dev/null -c commit.gpgsign=false "$@"; }
link_tools() { # tree: the pinned tools and the venv, ignored by git
  [[ -e "$1/.tools" ]] || ln -s "${REPO_ROOT}/.tools" "$1/.tools"
  [[ -e "$1/.venv" ]] || ln -s "${REPO_ROOT}/.venv" "$1/.venv"
}

step "adopt ${old:0:12} as myservice, with changes of its own" "adopt"
git clone --quiet --no-checkout "${REPO_ROOT}" "${project}"
pgit checkout --quiet -B main "${old}"
printf '.tools\n.venv\n' >>"${project}/.git/info/exclude"
link_tools "${project}"
sed -i -e 's|^SERVICE_NAME=.*|SERVICE_NAME="myservice"|' -e 's|^DOMAIN=.*|DOMAIN="acme.example"|' \
  -e 's|^REGISTRY=.*|REGISTRY="ghcr.io/acme/myservice"|' "${project}/infra/adapt/adopt.conf"
(cd "${project}" && RUFF="${REPO_ROOT}/.venv/bin/ruff" bash infra/adapt/adopt.sh)
pgit add -A
pgit commit --quiet -m "chore: adopt the template"
# A 4.x adoption renames the chart and the package. Later ones rename nothing, and their change goes into
# values.local.yaml: in values.yaml the config block beside it moved to the library, and the two would conflict.
renamed=false chart=charts/app package=app mark=values.local.yaml
if [[ -d "${project}/charts/myservice" ]]; then
  renamed=true chart=charts/myservice package=myservice mark=values.yaml
fi
sed -i '0,/^config:$/s//config:\n  UPGRADE_PROOF_MARK: "mine"/' "${project}/${chart}/${mark}"
grep -q 'UPGRADE_PROOF_MARK: "mine"' "${project}/${chart}/${mark}" || die "could not make the change of its own in ${mark}"
printf '"""A module of the project\x27s own."""\n\nPRICE = 1\n' >"${project}/src/${package}/backend/prices.py"
pgit add -A
pgit commit --quiet -m "feat: our own changes"
pgit worktree add --quiet --detach "${old_tree}" HEAD
link_tools "${old_tree}"

step "merge ${new:0:12} as the guide says" "merge"
pgit show "${new}:infra/adapt/upgrade-merge.sh" >"${WORK}/upgrade-merge.sh"
(cd "${project}" && bash "${WORK}/upgrade-merge.sh" --old "${old}" --new "${new}")
pgit switch --quiet -c template-upgrade
pgit merge --quiet -s ours --no-edit template-base
pgit merge --quiet --no-edit template-vendor || true
unmerged="$(pgit diff --name-only --diff-filter=U)"
if [[ "${renamed}" == true ]]; then
  [[ "${unmerged}" == src/app/backend/prices.py ]] ||
    die "the merge should leave only src/app/backend/prices.py to confirm; unmerged: ${unmerged:-nothing}"
  pgit add src/app
  pgit commit --quiet --no-edit
else
  [[ -z "${unmerged}" ]] || die "the merge should leave nothing to resolve; unmerged: ${unmerged}"
fi
[[ -f "${project}/src/app/backend/prices.py" ]] || die "the project's own module is gone"
grep -q 'UPGRADE_PROOF_MARK: "mine"' "${project}/charts/app/${mark}" || die "the project's own value is gone"
grep -qx 'name: myservice' "${project}/project.yaml" || die "project.yaml does not name myservice"
ok "the merge is done; the project's changes and its name are there"

# ---- The cluster and the images --------------------------------------------
step "create the kind cluster ${CLUSTER}" "cluster"
node="$(awk -F'\t' '!/^#/ && $1 == "floor" {print $3}' "${REPO_ROOT}/tools/kind-nodes.tsv")"
[[ -n "${node}" ]] || die "no floor node image in tools/kind-nodes.tsv"
made=true
kind create cluster --name "${CLUSTER}" --kubeconfig "${KUBECONFIG}" --image "${node}" --wait 5m
server="$(kubectl --context "${CONTEXT}" version -o json | jq -r '.serverVersion.minor' | tr -cd '0-9')"
pin="$(kind::kubectl_pin "${server}")"
[[ -n "${pin}" ]] || die "no pinned kubectl for a 1.${server} server (tools/kind-nodes.tsv)"
ln -s "$(command -v "${pin}")" "${WORK}/bin/kubectl"

step "build and load the images of both releases" "images"
python="${PYTHON:-${REPO_ROOT}/.venv/bin/python}"
for side in old new; do
  tree="${old_tree}"
  [[ "${side}" == old ]] || tree="${project}"
  sha="$(git -C "${tree}" rev-parse HEAD)"
  matrix="$(GITHUB_REF_NAME=local GITHUB_REF_TYPE=branch GITHUB_SHA="${sha}" GITHUB_REPOSITORY_OWNER=local \
    GITHUB_REPOSITORY=local/local BUILD_ARM64=false "${python}" "${REPO_ROOT}/.github/scripts/container_matrix.py" \
    --matrix --config "${tree}/.github/container-images.yml" --root "${tree}" | sed -n 1p)"
  values="images:"
  for id in backend frontend; do
    entry="$(ID="${id}" jq -c '.include[] | select(.id == env.ID)' <<<"${matrix}")"
    [[ -n "${entry}" ]] || die "no image ${id} in the ${side} tree"
    ref="kind-${CLUSTER}/${id}:${side}"
    built+=("${ref}")
    SOURCE_URL=https://example.invalid/local/kind VCS_REF="${sha}" VCS_BRANCH="${side}" \
      kind_release::load_image "${tree}" "${entry}" "${ref}"
    values+=$'\n'"  ${id}: {registry: \"\", repository: kind-${CLUSTER}/${id}, tag: ${side}}"
  done
  printf '%s\n' "${values}" >"${WORK}/images-${side}.yaml"
done
ok "images built and loaded"

# ---- Helpers on the release ------------------------------------------------
kc() { kubectl --context "${CONTEXT}" "$@"; }
kcs() { kc "$@" --request-timeout=30s; }
RELEASE="" NAMESPACE="" fullname="" CHART=""
# on RELEASE ENVIRONMENT FULLNAME: the release the next calls mean.
on() {
  RELEASE="$1" NAMESPACE="$1-$2" fullname="$3"
  CHART="${old_tree}/${chart}"
}
secrets_file() { # one password per database, made once, kept out of the output
  local file="${WORK}/secrets-${NAMESPACE}.yaml"
  [[ -f "${file}" ]] || (
    umask 077
    printf 'secrets:\n  dbPassword: "%s"\n  statsPass: "%s"\n' \
      "$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')" "$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')" >"${file}"
  )
  printf '%s\n' "${file}"
}
# deploy SIDE — the guide's command, from that side's tree. 4.x waits for <chart name>-backend, a name a release
# called otherwise does not have, so the old side only applies; settled waits for both.
deploy() {
  local tree="${old_tree}" secrets
  local -a wait=(--no-wait)
  [[ "$1" == old ]] || tree="${project}" wait=()
  secrets="$(secrets_file)"
  (cd "${tree}" && bash scripts/k8s-env.sh apply --env local --release "${RELEASE}" --namespace "${NAMESPACE}" \
    --values "${WORK}/images-$1.yaml" --values "${secrets}" --timeout 600 ${wait[@]+"${wait[@]}"})
}
settled() { # the database answers again, the migration is done and the backend is rolled out
  kc -n "${NAMESPACE}-db" rollout status "statefulset/${fullname}-postgresql" --timeout=600s >/dev/null
  kc -n "${NAMESPACE}" wait --for=condition=complete job -l app.kubernetes.io/component=migration --timeout=600s >/dev/null
  kc -n "${NAMESPACE}" rollout status "deployment/${fullname}-backend" --timeout=600s >/dev/null
}
runs() { # SIDE: the backend runs that side's image
  local image
  image="$(kcs -n "${NAMESPACE}" get "deployment/${fullname}-backend" -o jsonpath='{.spec.template.spec.containers[0].image}')"
  [[ "${image}" == *":$1" ]] || die "the backend of ${NAMESPACE} runs ${image}, not the $1 image"
}
write_rows() {
  kind_release::psql "CREATE TABLE upgrade_proof (id serial PRIMARY KEY, note text); INSERT INTO upgrade_proof (note) VALUES ('alpha ${RELEASE}'), ('beta'), ('gamma')"
}
rows() { kind_release::psql "SELECT id, note FROM upgrade_proof ORDER BY id"; }
want=""
same_rows() { # when
  local now
  now="$(rows)"
  [[ "${now}" == "${want}" ]] || die "the rows differ $1 in ${NAMESPACE}: wrote [${want//$'\n'/, }], read [${now//$'\n'/, }]"
  ok "the same rows $1"
}
kept() { # every namespace and volume of BEFORE is still there, by uid
  local now
  now="$(kind_release::uids)"
  ! grep -vxF -f <(printf '%s\n' "${now}") <<<"$1" || die "a namespace or volume (above) of ${NAMESPACE} was replaced"
}
# The objects of both namespaces, without Helm's own records and the bootstrap's default-deny, which the new release's
# bootstrap adds and no rollback removes.
objects() {
  local ns
  for ns in "${NAMESPACE}" "${NAMESPACE}-db"; do
    kcs -n "${ns}" get deployment,statefulset,service,configmap,secret,serviceaccount,pvc,networkpolicy,hpa,pdb,cronjob,role,rolebinding -o name |
      grep -v -e '^secret/sh\.helm\.' -e '^networkpolicy\.networking\.k8s\.io/default-deny$' | sed "s|^|${ns} |" | sort
  done
}
no_leftover() { # BEFORE, when
  local now
  now="$(objects)"
  [[ "${now}" == "$1" ]] || {
    diff <(printf '%s\n' "$1") <(printf '%s\n' "${now}") >&2 || true
    die "the objects of ${NAMESPACE} differ $2 (above)"
  }
}
remove_release() {
  helm --kube-context "${CONTEXT}" uninstall "${RELEASE}" -n "${NAMESPACE}" --wait
  kc delete namespace "${NAMESPACE}" "${NAMESPACE}-db"
}

# ---- 1. The running release ------------------------------------------------
on myservice local myservice
step "install the old release, write rows" "old release"
deploy old
settled
runs old
write_rows
want="$(rows)"
[[ "${want}" == *"alpha ${RELEASE}"*beta*gamma* ]] || die "the rows written cannot be read back"
volumes="$(kind_release::uids)"
before="$(objects)"

step "upgrade to the new release" "upgrade"
deploy new
settled
runs new
same_rows "after the upgrade"
kept "${volumes}"
kcs -n "${NAMESPACE}" get configmap -o json | jq -e '[.items[].data.UPGRADE_PROOF_MARK] | index("mine")' >/dev/null ||
  die "the project's own value is in no ConfigMap of the new release"
after="$(objects)"

step "helm rollback" "rollback"
helm --kube-context "${CONTEXT}" rollback "${RELEASE}" -n "${NAMESPACE}" --server-side=true --force-conflicts --wait --timeout 9m
settled
runs old
same_rows "after the rollback"
kept "${volumes}"
no_leftover "${before}" "after the rollback"

step "upgrade once more" "upgrade again"
deploy new
settled
runs new
same_rows "after the second upgrade"
kept "${volumes}"
no_leftover "${after}" "after the second upgrade"
ok "one database volume, no object left over"
remove_release

# Parts 2 and 3 prove the move off a renamed 4.x chart; from 5.0 on the names and environments stay.
if [[ "${renamed}" != true ]]; then
  step_end
  printf '\n==> %s\n' "done: ${old:0:12} to ${new:0:12}, with the same rows everywhere"
  exit 0
fi

# ---- 2. A release with another name ----------------------------------------
on shop local shop-myservice
step "a release called shop: the upgrade stops and says why" "other name stops"
deploy old
settled
write_rows
want="$(rows)"
volumes="$(kind_release::uids)"
rc=0
deploy new >"${WORK}/guard.log" 2>&1 || rc=$?
cat "${WORK}/guard.log"
((rc != 0)) || die "the upgrade of the release shop did not stop"
grep -q 'would lose StatefulSet' "${WORK}/guard.log" || die "the upgrade failed, but not by the check for the database"
runs old
same_rows "after the refused upgrade"

step "set the values it prints, and upgrade" "other name passes"
keep="$(sed -n 's/^To keep what runs today, .*previews read too): //p' "${WORK}/guard.log")"
[[ -n "${keep}" ]] || die "the message prints no values to set"
while IFS= read -r item; do
  item="${item# }"
  key="${item%%: *}" value="${item#*: }"
  [[ "${value}" =~ ^[a-z0-9-]+$ ]] || die "cannot read the value the message prints for ${key}"
  case "${key}" in
    nameOverride | fullnameOverride) printf '%s: %s\n' "${key}" "${value}" ;;
    serviceAccount.name) printf 'serviceAccount:\n  name: %s\n' "${value}" ;;
    *) die "the message prints a value this script does not know: ${key}" ;;
  esac >>"${project}/charts/app/values.local.yaml"
done < <(tr ',' '\n' <<<"${keep}")
deploy new
settled
runs new
same_rows "after the upgrade with the old names"
kept "${volumes}"
pgit checkout --quiet -- charts/app/values.local.yaml
remove_release

# ---- 3. production to prod -------------------------------------------------
on myservice production myservice
step "a release in production, with rows" "production"
deploy old
settled
write_rows
want="$(rows)"

# The commands of the guide, step 6.
step "stop the writes and dump the old database" "dump"
kc -n "${RELEASE}-production" scale "deployment/${fullname}-backend" --replicas=0
kc -n "${RELEASE}-production" wait --for=delete pod -l app.kubernetes.io/component=backend --timeout=300s
image="$(yq '.postgresql.clientImage | .repository + "@" + .digest' "${CHART}/values.yaml")"
(cd "${old_tree}" && DEPLOY_RELEASE="${RELEASE}" bash scripts/db-backup.sh --env production --dest "${WORK}/dumps" --fetch-image "${image}")
dumps=("${WORK}"/dumps/*.sql.gz)
[[ ${#dumps[@]} -eq 1 && -s "${dumps[0]}" ]] || die "db-backup.sh left no single dump"

step "deploy prod and restore the dump into it" "restore"
on myservice prod myservice
deploy new
settled
kc -n "${RELEASE}-prod" scale "deployment/${fullname}-backend" --replicas=0
kc -n "${RELEASE}-prod" wait --for=delete pod -l app.kubernetes.io/component=backend --timeout=300s
# shellcheck disable=SC2016 # the Pod's shell expands it
kc -n "${RELEASE}-prod-db" exec "${fullname}-postgresql-0" -- sh -c \
  'u=$(cat /run/secrets/postgres/POSTGRES_USER) && d=$(cat /run/secrets/postgres/POSTGRES_DB) && dropdb -U "$u" --force "$d" && createdb -U "$u" "$d"'
# shellcheck disable=SC2016
gunzip -c "${dumps[0]}" | kc -n "${RELEASE}-prod-db" exec -i "${fullname}-postgresql-0" -- sh -c \
  'u=$(cat /run/secrets/postgres/POSTGRES_USER) && d=$(cat /run/secrets/postgres/POSTGRES_DB) && psql -v ON_ERROR_STOP=1 -q -U "$u" -d "$d"' >/dev/null

step "compare the rows" "compare"
for env in production prod; do
  # shellcheck disable=SC2016
  kc -n "${RELEASE}-${env}-db" exec "${fullname}-postgresql-0" -- sh -c \
    'u=$(cat /run/secrets/postgres/POSTGRES_USER) && d=$(cat /run/secrets/postgres/POSTGRES_DB) && pg_dump --data-only --inserts -U "$u" "$d"' |
    grep -vE '^(--|SET |SELECT |\\)' | LC_ALL=C sort >"${WORK}/rows-${env}.txt"
done
grep -q "alpha ${RELEASE}" "${WORK}/rows-production.txt" || die "the dump of the old database holds none of the rows"
diff "${WORK}/rows-production.txt" "${WORK}/rows-prod.txt" || die "prod does not hold the same data as production (above)"
same_rows "in prod"
kc -n "${RELEASE}-prod" scale "deployment/${fullname}-backend" --replicas=1
deploy new
settled
runs new
same_rows "in prod after its deploy"

step "the old release can still come back, then remove it" "remove production"
kc -n "${RELEASE}-production" scale "deployment/${fullname}-backend" --replicas=1
kc -n "${RELEASE}-production" rollout status "deployment/${fullname}-backend" --timeout=600s
on myservice production myservice
same_rows "in the old database"
remove_release
on myservice prod myservice
same_rows "in prod without the old release"
left="$(kcs get namespaces -o name)"
! grep -q -- '-production' <<<"${left}" || die "a namespace of production is left"
step_end
printf '\n==> %s\n' "done: ${old:0:12} to ${new:0:12}, with the same rows everywhere"
