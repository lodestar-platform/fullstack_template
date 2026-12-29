#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# upgrade-proof.bats — scripts/ci/upgrade-proof.sh, run whole against a small stand-in repository and stubs of
# kind, docker, kubectl and helm that keep the rows in files. It proves the script's order, its row checks and
# that it removes only the cluster it made. The proof itself needs a real cluster: the script is that run.
# -----------------------------------------------------------------------------

bats_require_minimum_version 1.5.0

setup() {
  export GITHUB_STEP_SUMMARY="${BATS_TEST_TMPDIR}/summary"
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  R="${BATS_TEST_TMPDIR}/repo"
  B="${BATS_TEST_TMPDIR}/bin"
  export LOG="${BATS_TEST_TMPDIR}/calls.log" STATE="${BATS_TEST_TMPDIR}/state"
  export TMPDIR="${BATS_TEST_TMPDIR}/tmp"
  export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
  export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.test GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.test
  unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE PYTHON
  mkdir -p "${B}" "${STATE}" "${TMPDIR}"
  : >"${LOG}"
  stubs
  fake_repo
  export PATH="${B}:${PATH}"
}

teardown() { hang_end; }

# put FILE — a file of the stand-in repository, from stdin.
put() {
  mkdir -p "$(dirname "${R}/$1")"
  cat >"${R}/$1"
}

# Two releases of a template: the old one is adopted by renaming, the new one has charts/app and src/app.
fake_repo() {
  mkdir -p "${R}/scripts/ci" "${R}/scripts/lib" "${R}/infra/adapt" "${R}/tools" "${R}/.tools/bin" "${R}/.venv/bin"
  cp "${REPO_ROOT}/scripts/ci/upgrade-proof.sh" "${R}/scripts/ci/"
  cp "${REPO_ROOT}"/scripts/lib/*.sh "${R}/scripts/lib/"
  cp "${REPO_ROOT}/infra/adapt/upgrade-merge.sh" "${R}/infra/adapt/"
  cp "${REPO_ROOT}/tools/kind-nodes.tsv" "${R}/tools/"
  put .venv/bin/ruff <<'STUB'
#!/usr/bin/env bash
STUB
  put .venv/bin/python <<'STUB'
#!/usr/bin/env bash
echo '{"include":[{"id":"backend"},{"id":"frontend"}]}'
STUB
  put scripts/ci/build-image.sh <<'STUB'
#!/usr/bin/env bash
echo "build $2 in $PWD" >>"$LOG"
STUB
  cp "${B}/helm" "${R}/.tools/bin/helm"
  mkdir -p "${R}/.tools/helm-plugins"
  chmod +x "${R}"/.venv/bin/* "${R}"/.tools/bin/*
  put infra/adapt/adopt.conf <<'EOF2'
SERVICE_NAME="your_service_name"
DOMAIN="your-domain.example"
REGISTRY="registry.your-domain.example"
EOF2
  put infra/adapt/replace_service_name.py <<<"# the old adoption renames"
  put infra/adapt/adopt.sh <<'STUB'
#!/usr/bin/env bash
set -e
mv charts/your-service-name charts/myservice
mv src/your_service_name src/myservice
echo "name: myservice" >project.yaml
echo v4.9.0 >.template-version
STUB
  put charts/your-service-name/values.yaml <<'EOF2'
postgresql:
  clientImage: {repository: postgres, digest: "sha256:0"}
  auth: {user: app, database: app}
config:
  API_VERSION: v1
EOF2
  put charts/your-service-name/values.local.yaml <<'EOF2'
environment: local
# one
# two
config:
  ENV: development
EOF2
  put .release-please-manifest.json <<<'{".": "4.9.0"}'
  put src/your_service_name/backend/settings.py <<<'SETTINGS = "of the old release, long enough to be followed"'
  put scripts/k8s-env.sh <<'STUB'
#!/usr/bin/env bash
# k8s-env.sh apply: remembers which side runs in the namespace.
release="" ns="" side=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --release) release="$2"; shift ;;
    --namespace) ns="$2"; shift ;;
    --values) side="${side:-$(grep -o 'tag: [a-z]*' "$2" | head -n 1 | cut -c6-)}"; shift ;;
  esac
  shift
done
echo "k8s-env $side $release $ns" >>"$LOG"
if [[ "$side" == new && "$release" == shop ]] && ! grep -q '^fullnameOverride:' charts/app/values.local.yaml; then
  [[ -z "${STUB_NO_GUARD:-}" ]] || { echo new >"$STATE/side-$ns"; exit 0; }
  echo "this deploy would lose StatefulSet shop-myservice-postgresql; nothing deployed" >&2
  echo "To keep what runs today, set in each deployed environment's values.<env>.yaml (not in values.preview.yaml, whose releases share a namespace, nor in values.yaml, which previews read too): fullnameOverride: shop-myservice, nameOverride: myservice, serviceAccount.name: myservice" >&2
  exit 1
fi
[[ "$side" != new || "$release" != shop ]] || cp charts/app/values.local.yaml "$STATE/shop-values"
# The new side's bootstrap adds a NetworkPolicy of its own, which no rollback removes.
[[ "$side" != new ]] || : >"$STATE/boot-$ns"
echo "$side" >"$STATE/side-$ns"
# A faulty upgrade: a row changes, the count stays.
[[ "${STUB_CHANGE_ROW:-}" != "$side" || ! -f "$STATE/rows-$ns" ]] || sed -i 's/beta/BETA/' "$STATE/rows-$ns"
STUB
  put scripts/db-backup.sh <<'STUB'
#!/usr/bin/env bash
dest=""
while [[ $# -gt 0 ]]; do
  [[ "$1" != --dest ]] || dest="$2"
  shift
done
echo "db-backup $DEPLOY_RELEASE" >>"$LOG"
mkdir -p "$dest"
sed 's/.*/INSERT INTO public.upgrade_proof VALUES (&);/' "$STATE/rows-$DEPLOY_RELEASE-production" | gzip >"$dest/dump.sql.gz"
STUB
  git -C "${R}" init -q -b main
  printf '.tools\n.venv\n' >"${R}/.git/info/exclude"
  git -C "${R}" add -A
  git -C "${R}" commit -qm old
  OLD="$(git -C "${R}" rev-parse HEAD)"
  git -C "${R}" mv charts/your-service-name charts/app
  git -C "${R}" mv src/your_service_name src/app
  git -C "${R}" rm -q infra/adapt/replace_service_name.py
  put infra/adapt/adopt.sh <<'STUB'
#!/usr/bin/env bash
echo "name: myservice" >project.yaml
echo v5.0.0 >.template-version
STUB
  put .release-please-manifest.json <<<'{".": "7.0.0"}'
  git -C "${R}" add -A
  git -C "${R}" commit -qm new
}

# The 7.x releases and after them a thin chart at HEAD: v7.1.0 is the last with the full one.
sevens_then_thin() {
  git -C "${R}" tag v7.0.0
  put charts/app/values.cluster.yaml.example <<<"# of 7.1.0"
  git -C "${R}" add -A
  git -C "${R}" commit -qm seven-one
  git -C "${R}" tag v7.1.0
  put charts/app/charts/app-lib-0.0.0.tgz <<<"stand-in"
  git -C "${R}" add -A
  git -C "${R}" commit -qm thin
}

stubs() {
  cat >"${B}/kubectl" <<'STUB'
#!/usr/bin/env bash
args="$*" ns="" prev=""
for a in "$@"; do
  [[ "$prev" != -n ]] || ns="$a"
  prev="$a"
done
app="${ns%-db}" last="${!#}"
echo "kubectl $args" | head -n 1 >>"$LOG"
case "$args" in
  *"version -o json"*) echo '{"serverVersion":{"minor":"34"}}' ;;
  *pg_dump*) sed 's/.*/INSERT INTO public.upgrade_proof VALUES (&);/' "$STATE/rows-$app" ;;
  *dropdb*) rm -f "$STATE/rows-$app" ;;
  *"exec -i "*) sed -n 's/^INSERT INTO public.upgrade_proof VALUES (\(.*\));$/\1/p' | sed "${STUB_RESTORE_SED:-}" >"$STATE/rows-$app" ;;
  *"INSERT INTO upgrade_proof"*)
    r="${last#*alpha }"
    printf '1|alpha %s\n2|beta\n3|gamma\n' "${r%%\'*}" >"$STATE/rows-$app" ;;
  *"SELECT id, note"*) cat "$STATE/rows-$app" ;;
  *"get namespaces -o name"*) echo "namespace/myservice-prod" ;;
  *"get namespace "*) printf '%s=uid\n' "$5" ;;
  *"get pvc -o jsonpath"*) echo "pv-$app" ;;
  *"get pv "*) echo "$args" | sed 's/.*get pv \([^ ]*\).*/\1=uid/' ;;
  *"get deployment,"*)
    echo "deployment.apps/app"
    [[ ! -f "$STATE/boot-${ns%-db}" ]] || echo "networkpolicy.networking.k8s.io/default-deny" ;;
  *"get configmap -o json"*) echo '{"items":[{"data":{"UPGRADE_PROOF_MARK":"mine"}}]}' ;;
  *"-o jsonpath={.spec.template.spec.containers[0].image}"*) echo "kind-x/backend:$(cat "$STATE/side-$ns")" ;;
esac
STUB
  cat >"${B}/helm" <<'STUB'
#!/usr/bin/env bash
echo "helm $*" >>"$LOG"
prev="" ns=""
for a in "$@"; do
  [[ "$prev" != -n ]] || ns="$a"
  prev="$a"
done
[[ "$*" != *" rollback "* ]] || echo old >"$STATE/side-$ns"
STUB
  cat >"${B}/kind" <<'STUB'
#!/usr/bin/env bash
echo "kind $*" >>"$LOG"
case "$1 $2" in
  "get clusters") printf '%s\n' ${STUB_CLUSTERS:-lab} ;;
  "create cluster")
    if [[ -n "${HANG:-}" ]]; then echo $$ >"$HANG.child"; : >"$HANG"; exec sleep 300; fi
    exit "${STUB_CREATE_RC:-0}" ;;
esac
STUB
  # shellcheck disable=SC2016 # expanded by the stub, not here
  printf '#!/usr/bin/env bash\necho "docker $*" >>"$LOG"\n' >"${B}/docker"
  local floor
  floor="$(awk -F'\t' '!/^#/ && $1 == "floor" {print $2}' "${REPO_ROOT}/tools/kind-nodes.tsv")"
  cp "${B}/kubectl" "${B}/${floor}"
  chmod +x "${B}"/*
}

proof() { run --separate-stderr bash "${R}/scripts/ci/upgrade-proof.sh" "$@"; }
deletes() { grep -c '^kind delete cluster' "${LOG}" || true; }
own_cluster_removed() {
  [[ "$(deletes)" == 1 ]] || return 1
  grep -q "^kind delete cluster --name proof --kubeconfig ${TMPDIR}/upgrade-proof\." "${LOG}" || return 1
  [[ -z "$(ls -A "${TMPDIR}")" ]]
}

hang_end() {
  [ -z "${SCRIPT_PID:-}" ] || kill -KILL "${SCRIPT_PID}" 2>/dev/null || true
  SCRIPT_PID=""
  if [ -f "${HANG:-/nonexistent}.child" ]; then
    kill -KILL "$(cat "${HANG}.child")" 2>/dev/null || true
    rm -f "${HANG}.child"
  fi
}

@test "help needs nothing; a missing name, a bad name or an unknown option exits 2 before any call" {
  proof --help
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"Usage: scripts/ci/upgrade-proof.sh CLUSTER"* ]]
  proof
  [ "${status}" -eq 2 ]
  proof "Not_A_Name"
  [ "${status}" -eq 2 ]
  proof proof --force
  [ "${status}" -eq 2 ]
  proof proof --old -x
  [ "${status}" -eq 2 ]
  [ ! -s "${LOG}" ]
}

@test "a cluster that exists is refused and left alone" {
  export STUB_CLUSTERS="lab proof"
  proof proof --old "${OLD}"
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"a kind cluster proof exists"* ]]
  run ! grep -qE '^kind (create|delete)' "${LOG}"
}

@test "the whole proof: the three parts run on its own cluster, which it removes" {
  proof proof --old "${OLD}"
  echo "${output}" "${stderr}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"the same rows after the rollback"* ]]
  [[ "${output}" == *"the same rows after the upgrade with the old names"* ]]
  [[ "${output}" == *"the same rows in prod without the old release"* ]]
  own_cluster_removed
  # The values the refused upgrade printed were set as printed.
  grep -qx 'fullnameOverride: shop-myservice' "${STATE}/shop-values"
  grep -qx 'nameOverride: myservice' "${STATE}/shop-values"
  grep -qx '  name: myservice' "${STATE}/shop-values"
  grep -qx 'db-backup myservice' "${LOG}"
  grep -q '^helm .* rollback myservice -n myservice-local' "${LOG}"
  grep -q '^kubectl .* delete namespace myservice-production myservice-production-db' "${LOG}"
}

@test "without --old the proof starts at the newest 7.x tag and runs part 1 alone" {
  sevens_then_thin
  proof proof
  echo "${output}" "${stderr}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"==> adopt $(git -C "${R}" rev-parse v7.1.0 | cut -c1-12) as myservice"* ]]
  [[ "${output}" == *"the same rows after the second upgrade"* ]]
  [[ "${output}" == *"done: "* ]]
  run ! grep -qE 'db-backup|k8s-env .* shop ' "${LOG}"
  own_cluster_removed
}

@test "without a 7.x tag and without --old the proof stops before any call" {
  proof proof
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"no 7.x tag here"* ]]
  [ ! -s "${LOG}" ]
}

@test "an older start than 7.0.0 for a thin chart stops with upgrade-merge's refusal, before a cluster" {
  sevens_then_thin
  proof proof --old "${OLD}"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"older than 7.0.0: nothing was changed"* ]]
  run ! grep -q '^kind create' "${LOG}"
}

@test "a row whose content changed in the upgrade fails the run, though the count is the same" {
  export STUB_CHANGE_ROW=new
  proof proof --old "${OLD}"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"the rows differ after the upgrade"* ]]
  own_cluster_removed
}

@test "a restore that changes a row fails the run before the old release is removed" {
  export STUB_RESTORE_SED='s/gamma/GAMMA/'
  proof proof --old "${OLD}"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"prod does not hold the same data"* ]]
  run ! grep -q 'delete namespace myservice-production' "${LOG}"
  own_cluster_removed
}

@test "an upgrade of a release with another name that does not stop fails the run" {
  export STUB_NO_GUARD=1
  proof proof --old "${OLD}"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"did not stop"* ]]
  own_cluster_removed
}

@test "a failed cluster create removes what it left, by its name" {
  export STUB_CREATE_RC=7
  proof proof --old "${OLD}"
  [ "${status}" -eq 7 ]
  own_cluster_removed
}

@test "TERM during the run removes the cluster" {
  export HANG="${BATS_TEST_TMPDIR}/hang"
  bash "${R}/scripts/ci/upgrade-proof.sh" proof --old "${OLD}" >"${BATS_TEST_TMPDIR}/out" 2>&1 3>&- &
  SCRIPT_PID=$!
  for _ in $(seq 300); do
    [ -e "${HANG}" ] && break
    sleep 0.1
  done
  [ -e "${HANG}" ]
  kill -TERM "${SCRIPT_PID}"
  rc=0
  wait "${SCRIPT_PID}" || rc=$?
  SCRIPT_PID=""
  [ "${rc}" -eq 143 ]
  own_cluster_removed
}
