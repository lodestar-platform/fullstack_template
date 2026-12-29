#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# k8s-env.bats — `scripts/k8s-env.sh apply` against stub kubectl and helm. The chart creates no
# namespace (namespaces.create=false), so apply first applies the admin bootstrap, then installs.
# An upgrade that would delete a release's Namespace, Role or RoleBinding is refused. No cluster is contacted.
# -----------------------------------------------------------------------------

bats_require_minimum_version 1.5.0

# The release is the name in project.yaml, an adopter's own in a copy; the stubs read it too.
PROJECT="$(sed -n 's/^name: *\([A-Za-z0-9._-]*\).*/\1/p' "${BATS_TEST_DIRNAME}/../../project.yaml")"
export PROJECT

setup() {
  ORIG_PATH="${PATH}"
  export GITHUB_STEP_SUMMARY="${BATS_TEST_TMPDIR}/summary" # a stubbed run must never write the job summary
  SCRIPT="$(dirname "${BATS_TEST_DIRNAME}")/../scripts/k8s-env.sh"
  B="${BATS_TEST_TMPDIR}/bin"
  mkdir -p "${B}"
  export LOG="${BATS_TEST_TMPDIR}/calls.log" STATE="${BATS_TEST_TMPDIR}/state"
  : >"${LOG}"
  cat >"${B}/helm" <<'STUB'
#!/usr/bin/env bash
{ printf 'helm'; printf ' %q' "$@"; echo; } >> "$LOG"
# STUB_SWITCH: the first render after the question is when "someone" switches the current context.
if [[ -n "${STUB_SWITCH-}" ]]; then
  [[ "$1 ${2-}" != "template bootstrap" ]] || echo "current-context: other-ctx" > "$STUB_KUBECONFIG"
  [[ "$1" != upgrade ]] || echo "helm upgrade -> $("$STUB_SWITCH")" >> "$LOG.ctx"
fi
case "$1 ${2-}" in
  "get manifest" | template\ * | upgrade\ * | status\ * | history\ * | uninstall\ *) ;;
  *) echo "stub helm: unexpected: $*" >&2; exit 99 ;;
esac
# The stateful guard's render (template --is-upgrade): STUB_NEW, a manifest of its own; STUB_RENDER_ERR, its
# failure; STUB_RENDER_TERM, the script is interrupted during it.
guard=""; [[ "$1" != template || "$*" != *--is-upgrade* ]] || guard=1
# STUB_KEEP_VALUES: what the guard's render and the upgrade read from each --values file of the caller.
if [[ -n "${STUB_KEEP_VALUES-}" && ( -n "$guard" || "$1" == upgrade ) ]]; then
  who="$1" prev=""
  for a in "$@"; do
    [[ "$prev" != -f || "$a" == */values.*.yaml ]] || printf '%s: %s\n' "$who" "$(cat "$a")" >> "$LOG.values"
    prev="$a"
  done
fi
if [[ -n "$guard" ]]; then
  [[ -z "${STUB_RENDER_TERM-}" ]] || { kill -TERM "$PPID"; exit 0; }
  [[ -z "${STUB_RENDER_ERR-}" ]] || { echo "Error: $STUB_RENDER_ERR" >&2; exit 1; }
  printf '%s\n' "${STUB_NEW-${STUB_MANIFEST-}}"; exit 0
fi
# A failing or interrupted install; the failure text carries what helm echoes of its input.
[[ -z "${STUB_UPGRADE_FAIL-}" || "$1" != upgrade ]] || { echo "Error: INSTALLATION FAILED: ${STUB_UPGRADE_FAIL}" >&2; exit 7; }
# fd 1 and 2 as the script got them: a pipe in between would be a filter on helm's output.
[[ "$1" != upgrade ]] || [[ ! -p /dev/fd/1 && ! -p /dev/fd/2 ]] || echo pipe > "$LOG.pipe"
# Waits for an INT sent to its process group, then finishes its own handler (a cancel), as helm does.
if [[ -n "${STUB_UPGRADE_WAIT-}" && "$1" == upgrade ]]; then
  trap 'echo "helm: cancelling"; sleep 0.3; echo done > "$LOG.cancelled"; exit 130' INT
  : > "$LOG.ready"
  for ((i = 0; i < 200; i++)); do sleep 0.1; done  # bounded: about 20 s, if the test's python dies
fi
# The bootstrap's render.
[[ "$1 $2" != "template bootstrap" ]] || echo "kind: Namespace # rendered"
# The app chart renders whole: the bootstrap picks the app's Role, RoleBinding and, for preview, ServiceAccount.
if [[ "$1" == template && "$2" != bootstrap ]]; then
  printf -- '---\nkind: %s\nmetadata:\n  name: %s\n' Role x-role ServiceAccount x RoleBinding x-binding
  printf 'subjects:\n  - kind: ServiceAccount\n    name: x\n'
fi
if [[ "$1" == history ]]; then
  [[ -z "${STUB_GET_FAIL-}" ]] || { echo "Error: Kubernetes cluster unreachable" >&2; exit 1; }
  [[ -n "${STUB_MANIFEST-}" ]] || { echo "Error: release: not found" >&2; exit 1; }
  one='[{"revision": 1, "status": "deployed"}]'
  echo "${STUB_HISTORY:-$one}"
fi
if [[ "$1 $2" == "get manifest" ]]; then
  [[ -z "${STUB_GET_FAIL-}${STUB_MANIFEST_FAIL-}" ]] || { echo "Error: Kubernetes cluster unreachable" >&2; exit 1; }
  [[ -n "${STUB_MANIFEST-}" ]] || { echo "Error: release: not found" >&2; exit 1; }
  # With STUB_DEPLOYED_REV only that revision holds the manifest.
  if [[ -n "${STUB_DEPLOYED_REV-}" && "$*" != *"--revision $STUB_DEPLOYED_REV"* ]]; then echo "kind: Deployment"; exit 0; fi
  printf '%s\n' "$STUB_MANIFEST"
  # A large release: far more than one pipe buffer (64 KiB) after the Namespace.
  [[ -z "${STUB_BIG-}" ]] || yes "# a long stored manifest line, written after the Namespace" | head -n 20000
fi
STUB
  cat >"${B}/kubectl" <<'STUB'
#!/usr/bin/env bash
echo "kubectl $*" >> "$LOG"
# STUB_SWITCH: the context each write and wait goes to, as kubectl picks it: the first file of KUBECONFIG with one.
if [[ -n "${STUB_SWITCH-}" ]]; then
  case " $* " in
    *" config current-context "*) "$STUB_SWITCH"; exit 0 ;;
    *" apply "* | *" rollout "* | *" wait "*) echo "kubectl $* -> $("$STUB_SWITCH")" >> "$LOG.ctx" ;;
  esac
fi
[[ "$*" != *"apply -f -" ]] || sed 's/^/stdin: /' >> "$LOG"
case "$*" in *" --raw /version"*) echo '{"gitVersion":"v1.30.0"}'; exit 0 ;; esac
[[ "$1" != --context ]] || shift 2
[[ "$1" != -n ]] || shift 2
case "$1 $2" in
  "config current-context") echo stub-ctx ;;
  "get namespace") # the status pre-check; STUB_NS_ERR is kubectl's own error text for a failed check
    [[ -z "${STUB_NS_ERR-}" ]] || { echo "$STUB_NS_ERR" >&2; exit 1; }
    [[ -z "${STUB_NS_MISSING-}" ]] || { echo "Error from server (NotFound): namespaces \"$3\" not found" >&2; exit 1; }
    echo "namespace/$3" ;;
  "get deployment"|"get pod"|"get service") [[ -z "${STUB_NS_MISSING-}" ]] || echo "No resources found in ns namespace." >&2 ;;
  "rollout status") [[ -z "${STUB_NS_MISSING-}" ]] || { echo "Error from server (NotFound): deployments.apps \"x\" not found" >&2; exit 1; } ;;
esac
STUB
  chmod +x "${B}"/*
  export PATH="${B}:${PATH}" LIB_TS=0 NO_COLOR=1
  unset LIB_BREAK_GLASS
  # The stub context is not a local one, so apply asks; most tests are about what follows the answer.
  export LIB_ASSUME_YES=true
  # A stored Namespace document, named as Helm stores it: what only an older chart's release holds.
  NS_DOC=$'---\nkind: Namespace\nmetadata:\n  name: svc-dev'
}

# refused_unseen RULE ARGS... — ARGS are a misuse: exit 2, RULE on stderr, no SENTINEL, no kubectl or helm call.
refused_unseen() {
  local rule="$1"; shift
  : >"${LOG}"
  run --separate-stderr bash "${SCRIPT}" "$@"
  [ "${status}" -eq 2 ] || {
    echo "exit ${status}: $*"; return 1
  }
  [[ "${output}${stderr}" != *SENTINEL* ]] || {
    echo "printed: $*"; return 1
  }
  [[ "${stderr}" == *"${rule}"* ]] || {
    echo "message: $* -> ${stderr}"; return 1
  }
  [ ! -s "${LOG}" ] || {
    echo "called a tool: $*"; return 1
  }
}

@test "apply pipes the bootstrap into kubectl before the chart, and the chart creates no namespace" {
  run bash "${SCRIPT}" apply --env qa --release svc --no-wait
  [ "${status}" -eq 0 ]
  boot="$(grep -n "^helm template bootstrap" "${LOG}" | cut -d: -f1)"
  applied="$(grep -n "^kubectl apply -f -$" "${LOG}" | cut -d: -f1)"
  upgrade="$(grep -n "^helm upgrade --install svc" "${LOG}" | cut -d: -f1)"
  [ -n "${boot}" ]
  [ -n "${applied}" ]
  [ -n "${upgrade}" ]
  # The render and the apply are one pipeline, so only the install has to come after both.
  ((boot < upgrade && applied < upgrade))
  grep -qx "stdin: kind: Namespace # rendered" "${LOG}"
  grep "^helm template bootstrap" "${LOG}" | grep -q "values.qa.yaml --set-string tenant.release=svc --set-string tenant.namespace=svc-qa"
  run ! grep -q -- "--create-namespace" "${LOG}"
}

@test "an explicit namespace reaches the bootstrap and the chart alike" {
  run bash "${SCRIPT}" apply --env dev --namespace team-a --no-wait
  [ "${status}" -eq 0 ]
  grep "^helm template bootstrap" "${LOG}" | grep -q -- "--set-string tenant.namespace=team-a"
  grep "^helm upgrade" "${LOG}" | grep -q -- "-n team-a"
}

@test "a failed bootstrap apply stops before the chart is installed" {
  # shellcheck disable=SC2016 # expanded by the stub, not here
  printf '%s\n' '#!/usr/bin/env bash' 'echo "kubectl $*" >> "$LOG"' \
    'case "$*" in *" --raw /version"*) echo "{\"gitVersion\":\"v1.30.0\"}"; exit 0 ;; esac' '[[ "$1" != apply ]] || exit 1' >"${B}/kubectl"
  run bash "${SCRIPT}" apply --env dev --no-wait
  [ "${status}" -ne 0 ]
  grep -q "^kubectl apply -f -" "${LOG}" # it got as far as the bootstrap apply, which is what failed
  run ! grep -q "^helm upgrade" "${LOG}"
}

@test "dry-run prints the bootstrap and the install, and runs neither" {
  run bash "${SCRIPT}" apply --env dev --dry-run --no-wait
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"k8s-bootstrap.sh dev --release ${PROJECT} --namespace ${PROJECT}-dev | kubectl apply -f -"* ]]
  [[ "${output}" == *"helm upgrade --install"* ]]
  run ! grep -q "apply\|upgrade" "${LOG}"
}

@test "apply --env local sets edge.mode=tunnel for helm only, and says there is no route" {
  run bash "${SCRIPT}" apply --env local --release svc --no-wait
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"port-forward"* ]]
  grep "^helm upgrade --install svc" "${LOG}" | grep -q -- "--set edge.mode=tunnel"
  run ! grep -q "^helm template.*edge.mode" "${LOG}"
}

@test "apply for another environment sets no edge.mode" {
  run bash "${SCRIPT}" apply --env dev --release svc --no-wait
  [ "${status}" -eq 0 ]
  run ! grep -q "edge.mode" "${LOG}"
}

@test "apply --env local: a caller's --set edge.mode comes after ours, so it wins" {
  run bash "${SCRIPT}" apply --env local --release svc --no-wait --set edge.mode=ingress
  [ "${status}" -eq 0 ]
  grep "^helm upgrade --install svc" "${LOG}" | grep -q -- "--set edge.mode=tunnel --set edge.mode=ingress"
}

# obj KIND NAME [NAMESPACE] [keep] — one document of a manifest; "keep" adds Helm's resource-policy.
obj() {
  printf -- '---\nkind: %s\nmetadata:\n  name: %s\n' "$1" "$2"
  [[ -z "${3-}" ]] || printf '  namespace: %s\n' "$3"
  [[ -z "${4-}" ]] || printf '  annotations:\n    helm.sh/resource-policy: keep\n'
}

# real_render ARGS... — the chart itself, rendered by the real helm for the release svc in svc-dev.
real_render() {
  local root="${BATS_TEST_DIRNAME}/../.."
  PATH="${ORIG_PATH}" helm template svc "${root}/charts/app" -n svc-dev -f "${root}/charts/app/values.local.yaml" "$@"
}

# yq_fails_on_keep — a yq that is the pinned one, but fails when asked for the resource policy.
yq_fails_on_keep() {
  local real
  real="$(PATH="${ORIG_PATH}" command -v yq)"
  # shellcheck disable=SC2016 # expanded by the stub
  printf '#!/usr/bin/env bash\n[[ "$*" != *resource-policy* ]] || exit 1\nexec "%s" "$@"\n' "${real}" >"${B}/yq"
  chmod +x "${B}/yq"
}

# refused [OBJECTS] — the run stopped, naming the objects, and called nothing that changes the cluster.
refused() {
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"release svc in svc-dev: this upgrade would delete ${1-Namespace svc-dev} (no resource-policy keep"*"update to the latest 4.x first"*"scripts/migrate-to-bootstrap.sh"*"nothing was changed"* ]]
  run ! grep -Eq '^helm (upgrade|uninstall|rollback|template bootstrap)|^kubectl .*(apply|label|annotate|create|delete|patch)' "${LOG}"
}

# passed — the run went on to the one upgrade.
passed() {
  [ "${status}" -eq 0 ]
  [ "$(grep -c "^helm upgrade" "${LOG}")" -eq 1 ]
}

# gate OLD NEW — apply, with that stored manifest and that render of the upgrade.
gate() {
  : >"${LOG}"
  STUB_MANIFEST="$1" STUB_NEW="$2" run bash "${SCRIPT}" apply --env dev --release svc --no-wait
}

@test "a release without the bootstrap is refused before any change, and the message names 4.x" {
  local kind old
  for kind in Namespace Role RoleBinding; do
    old="$(obj "${kind}" old)"
    gate "${old}" "kind: Deployment"
    refused "${kind} old"
    gate "${old//$'\n'/$'\r\n'}" "kind: Deployment"
    refused "${kind} old"
  done
}

@test "an object with resource-policy keep, or one the upgrade renders, does not stop it" {
  local kind
  for kind in Namespace Role RoleBinding; do
    gate "$(obj "${kind}" old "" keep)" "kind: Deployment"
    passed
    gate "$(obj "${kind}" old)" "$(obj "${kind}" old)"
    passed
  done
  # No namespace is the release's: the same object as one that names it.
  gate "$(obj Role old)" "$(obj Role old svc-dev)"
  passed
}

@test "the same name in another namespace is another object" {
  gate "$(obj Role old)" "$(obj Role old other)"
  refused "Role old"
}

@test "a keep on one object does not count for another, and only the unkept one is named" {
  gate "$(obj Role old; obj Role kept "" keep; obj RoleBinding old)" "kind: Deployment"
  refused "Role old, RoleBinding old"
}

@test "the chart's own single-tenant release passes, kept on or switched off; without keep it is refused" {
  local old
  old="$(real_render --set namespaces.create=true,rbac.create=true)"
  gate "${old}" "${old}"
  passed
  gate "${old}" "$(real_render)"
  passed
  gate "$(sed '/helm.sh\/resource-policy: keep/d' <<<"${old}")" "$(real_render)"
  refused "Namespace svc-dev, Namespace svc-dev-db, Role svc-role, RoleBinding svc-binding"
}

@test "a render that cannot be classified, or a yq that fails, stops apply" {
  gate "$(obj Role old)" $'"kind": Role'
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"cannot classify the new render"*"nothing was changed"* ]]
  run ! grep -Eq '^(helm upgrade|kubectl apply)' "${LOG}"
  yq_fails_on_keep
  gate "$(obj Role old "" keep)" "kind: Deployment"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"cannot tell whether"*"nothing was changed"* ]]
  run ! grep -Eq '^(helm upgrade|kubectl apply)' "${LOG}"
}

@test "a stored manifest larger than a pipe buffer is still refused" {
  STUB_BIG=1 STUB_MANIFEST="${NS_DOC}" STUB_NEW="kind: Deployment" run bash "${SCRIPT}" apply --env dev --release svc --no-wait
  refused
}

@test "a new or bootstrapped release gets the bootstrap and one upgrade" {
  for manifest in "" $'---\nkind: Deployment'; do
    : >"${LOG}"
    STUB_MANIFEST="${manifest}" run bash "${SCRIPT}" apply --env dev --release svc --no-wait
    [ "${status}" -eq 0 ]
    grep -q "^kubectl apply -f -$" "${LOG}"
    [ "$(grep -c "^helm upgrade" "${LOG}")" -eq 1 ]
  done
}

@test "the upgrade keeps 5 revisions of Helm history, as the deploy does" {
  run bash "${SCRIPT}" apply --env dev --release svc --no-wait
  [ "${status}" -eq 0 ]
  grep -q "^helm upgrade .*--history-max 5" "${LOG}"
}

@test "a failed release lookup or manifest read is an error, not a release with the bootstrap" {
  local fail
  for fail in STUB_GET_FAIL STUB_MANIFEST_FAIL; do
    : >"${LOG}"
    run env "${fail}=1" STUB_MANIFEST="${NS_DOC}" bash "${SCRIPT}" apply --env dev --release svc --no-wait
    [ "${status}" -ne 0 ]
    [[ "${output}" == *"cluster unreachable"* ]]
    run ! grep -Eq '^(helm upgrade|kubectl apply)' "${LOG}"
  done
}

@test "a dry run needs no cluster: it skips the release lookup and prints the commands" {
  STUB_GET_FAIL=1 run bash "${SCRIPT}" apply --env dev --release svc --dry-run --no-wait
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"k8s-bootstrap.sh dev --release svc"*"| kubectl apply -f -"* ]]
  run ! grep -q "get manifest" "${LOG}"
}

@test "the gate reads the deployed revision, not a later failed one" {
  # Revision 3 failed and lacks the Namespace; revision 2, the deployed one, still holds it.
  STUB_HISTORY='[{"revision": 2, "status": "deployed"}, {"revision": 3, "status": "failed"}]' STUB_DEPLOYED_REV=2 \
    STUB_MANIFEST="${NS_DOC}" STUB_NEW="kind: Deployment" run bash "${SCRIPT}" apply --env dev --release svc --no-wait
  grep -q "^helm get manifest svc -n svc-dev --revision 2$" "${LOG}"
  refused
}

@test "a release that was never deployed is read at its last revision" {
  STUB_HISTORY='[{"revision": 1, "status": "failed"}]' STUB_MANIFEST="${NS_DOC}" STUB_NEW="kind: Deployment" \
    run bash "${SCRIPT}" apply --env dev --release svc --no-wait
  grep -q "^helm get manifest svc -n svc-dev --revision 1$" "${LOG}"
  refused
  : >"${LOG}"
  STUB_HISTORY='[{"revision": 1, "status": "failed"}]' STUB_MANIFEST=$'---\nkind: Deployment' \
    run bash "${SCRIPT}" apply --env dev --release svc --no-wait
  [ "${status}" -eq 0 ]
  [ "$(grep -c "^helm upgrade" "${LOG}")" -eq 1 ]
}

@test "the release gate refuses a yq that is not the pinned one" {
  real="$(command -v yq)"
  # shellcheck disable=SC2016 # expanded by the stub
  printf '#!/usr/bin/env bash\n[[ "$1" != --version ]] || { echo "yq (https://github.com/mikefarah/yq/) version v4.0.0"; exit 0; }\nexec "%s" "$@"\n' "${real}" >"${B}/yq"
  chmod +x "${B}/yq"
  STUB_MANIFEST="${NS_DOC}" run bash "${SCRIPT}" apply --env dev --release svc --no-wait
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"not the pinned"* ]]
  run ! grep -q "^helm upgrade" "${LOG}"
}

@test "a stored manifest the gate cannot classify is refused, not upgraded" {
  STUB_MANIFEST=$'---\n"kind": Namespace\nmetadata:\n  name: svc-dev' run bash "${SCRIPT}" apply --env dev --release svc --no-wait
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"cannot classify"* ]]
  run ! grep -q "^helm upgrade" "${LOG}"
}

# The rollout wait takes DEPLOY_ROLLOUT_TIMEOUT_SECONDS; the old ROLLOUT_TIMEOUT still works for one
# minor release, with one warning.
@test "DEPLOY_ROLLOUT_TIMEOUT_SECONDS sets the rollout wait, with no warning" {
  DEPLOY_ROLLOUT_TIMEOUT_SECONDS=33 run --separate-stderr bash "${SCRIPT}" apply --env dev --dry-run
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"--timeout=33s"* ]]
  [[ "${stderr}" != *"is deprecated"* ]]
}

@test "the old ROLLOUT_TIMEOUT alone still works, with one warning to use DEPLOY_ROLLOUT_TIMEOUT_SECONDS" {
  ROLLOUT_TIMEOUT=33 run --separate-stderr bash "${SCRIPT}" apply --env dev --dry-run
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"--timeout=33s"* ]]
  [ "$(grep -c '⚠ .*ROLLOUT_TIMEOUT is deprecated and goes at the next minor release: use DEPLOY_ROLLOUT_TIMEOUT_SECONDS' <<<"${stderr}")" -eq 1 ]
}

@test "with both ROLLOUT_TIMEOUT and DEPLOY_ROLLOUT_TIMEOUT_SECONDS set, the new one wins and nothing warns" {
  ROLLOUT_TIMEOUT=99 DEPLOY_ROLLOUT_TIMEOUT_SECONDS=33 run --separate-stderr bash "${SCRIPT}" apply --env dev --dry-run
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"--timeout=33s"* ]]
  [[ "${stderr}" != *"is deprecated"* ]]
}

@test "delete declined at the terminal exits 0 and uninstalls nothing" {
  LIB_TEST_ONLY_TTY_DEVICE=/dev/null run bash "${SCRIPT}" delete --env qa --release svc
  [ "${status}" -eq 0 ]
  run ! grep -q "^helm uninstall" "${LOG}"
}

@test "delete with LIB_BREAK_GLASS=k8s-delete and --yes uninstalls the release, with no terminal" {
  command -v setsid >/dev/null || skip "setsid is missing"
  LIB_BREAK_GLASS=k8s-delete run setsid -w bash "${SCRIPT}" delete --env qa --release svc --yes
  [ "${status}" -eq 0 ]
  [ "$(grep -c "^helm uninstall" "${LOG}")" -eq 1 ]
  grep -q "^helm uninstall svc -n svc-qa" "${LOG}"
}

@test "LIB_BREAK_GLASS with 1, true or the other script's name does not consent" {
  command -v setsid >/dev/null || skip "setsid is missing"
  local v
  for v in 1 true secrets-delete; do
    LIB_BREAK_GLASS="${v}" run setsid -w bash "${SCRIPT}" delete --env qa --release svc --yes
    [ "${status}" -eq 2 ]
  done
  run ! grep -q "^helm uninstall" "${LOG}"
}

@test "the typed operation name on the terminal uninstalls; yes typed uninstalls nothing and exits 0" {
  local tty="${BATS_TEST_TMPDIR}/tty"
  printf 'k8s-delete\n' >"${tty}"
  LIB_TEST_ONLY_TTY_DEVICE="${tty}" run bash "${SCRIPT}" delete --env qa --release svc
  [ "${status}" -eq 0 ]
  [ "$(grep -c "^helm uninstall" "${LOG}")" -eq 1 ]
  : >"${LOG}"
  printf 'yes\n' >"${tty}"
  LIB_TEST_ONLY_TTY_DEVICE="${tty}" run bash "${SCRIPT}" delete --env qa --release svc --yes
  [ "${status}" -eq 0 ]
  run ! grep -q "^helm uninstall" "${LOG}"
}

@test "--yes on a terminal prints one line saying it does not answer, then asks" {
  local tty="${BATS_TEST_TMPDIR}/tty"
  printf 'n\n' >"${tty}"
  LIB_TEST_ONLY_TTY_DEVICE="${tty}" run --separate-stderr bash "${SCRIPT}" delete --env qa --release svc --yes
  [ "${status}" -eq 0 ]
  [ "$(grep -c -- "--yes does not answer" <<<"${stderr}")" -eq 1 ]
  grep -q "type k8s-delete to proceed" "${tty}"
  run ! grep -q "^helm uninstall" "${LOG}"
}

@test "delete --dry-run with no terminal exits 0 and uninstalls nothing" {
  command -v setsid >/dev/null || skip "setsid is missing"
  run setsid -w bash "${SCRIPT}" delete --env qa --release svc --dry-run
  [ "${status}" -eq 0 ]
  run ! grep -q "^helm uninstall" "${LOG}"
}

@test "a bad release stops before the delete question" {
  local tty="${BATS_TEST_TMPDIR}/tty"
  printf 'k8s-delete\n' >"${tty}"
  LIB_TEST_ONLY_TTY_DEVICE="${tty}" run bash "${SCRIPT}" delete --env qa --release Bad_Rel
  [ "${status}" -eq 2 ]
  [[ "${output}" != *"IRREVERSIBLE"* ]]
  [ "$(cat "${tty}")" = "k8s-delete" ]
}

@test "delete names the context it read once, in the question, the log and the helm call, though the current context changes" {
  # shellcheck disable=SC2016 # expanded by the stub, not here
  printf '%s\n' '#!/usr/bin/env bash' 'echo "kubectl $*" >> "$LOG"' \
    'case "$*" in *" --raw /version"*) echo "{\"gitVersion\":\"v1\"}" ;; *"config current-context"*)' \
    '  if [[ -e "$STATE.seen" ]]; then echo prod; else : > "$STATE.seen"; echo dev; fi ;; esac' >"${B}/kubectl"
  LIB_BREAK_GLASS=k8s-delete run bash "${SCRIPT}" delete --env qa --release svc
  [ "${status}" -eq 0 ]
  grep -q "^helm uninstall svc -n svc-qa --kube-context dev$" "${LOG}"
  [[ "${output}" == *"helm uninstall svc -n svc-qa --kube-context dev"* ]]
  [[ "${output}" == *"kubectl delete namespace svc-qa svc-qa-db --context dev"* ]]
  [[ "${output}" != *prod* ]]
}

@test "delete in a dry run with no context leaves the context flag out" {
  # shellcheck disable=SC2016 # expanded by the stub, not here
  printf '#!/usr/bin/env bash\ncase "$*" in *"config current-context"*) exit 1 ;; esac\n' >"${B}/kubectl"
  run bash "${SCRIPT}" delete --env qa --release svc --dry-run
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"helm uninstall svc -n svc-qa"* ]]
  [[ "${output}" != *"--kube-context"* && "${output}" != *"--context"* ]]
}

@test "an unknown --env stops before the delete question" {
  local tty="${BATS_TEST_TMPDIR}/tty"
  printf 'k8s-delete\n' >"${tty}"
  LIB_TEST_ONLY_TTY_DEVICE="${tty}" run bash "${SCRIPT}" delete --env nosuchenv --release svc
  [ "${status}" -eq 2 ]
  [[ "${output}" != *"to proceed"* ]]
  run ! grep -q "^helm uninstall" "${LOG}"
  [ "$(cat "${tty}")" = "k8s-delete" ]
}

@test "no helm on the PATH stops before the delete question" {
  local tty="${BATS_TEST_TMPDIR}/tty" d p="" nohelm="${BATS_TEST_TMPDIR}/nohelm"
  printf 'k8s-delete\n' >"${tty}"
  rm -f "${B}/helm"
  # every PATH folder that holds a helm is replaced by symlinks to its other files
  while IFS= read -r d; do
    if [ -e "${d}/helm" ]; then
      mkdir -p "${nohelm}${d}"
      find "${d}" -maxdepth 1 -type f -o -maxdepth 1 -type l | while IFS= read -r f; do
        [ "${f##*/}" = helm ] || ln -sf "${f}" "${nohelm}${d}/"
      done
      d="${nohelm}${d}"
    fi
    p="${p}:${d}"
  done < <(tr ':' '\n' <<<"${PATH}")
  PATH="${p#:}" LIB_TEST_ONLY_TTY_DEVICE="${tty}" run -127 bash "${SCRIPT}" delete --env qa --release svc
  [[ "${output}" == *"helm"* ]]
  [[ "${output}" != *"to proceed"* ]]
  run ! grep -q "^helm uninstall" "${LOG}"
  [ "$(cat "${tty}")" = "k8s-delete" ]
}

# ---- T2k1: status on an empty environment, and the exit codes of the refusals --------------------
@test "status with the namespace missing warns, makes no get or rollout call and exits 0" {
  STUB_NS_MISSING=1 run --separate-stderr bash "${SCRIPT}" status --env qa --release svc
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"⚠  namespace svc-qa does not exist: nothing is deployed to qa (deploy with make k8s-deploy)"* ]]
  run ! grep -q "^kubectl -n svc-qa get \|rollout" "${LOG}"
}

@test "status: an error from the namespace check that is not NotFound fails (exit 1) and shows kubectl's cause" {
  for err in 'Error from server (Forbidden): namespaces "svc-qa" is forbidden: User "x" cannot get resource' \
    'Unable to connect to the server: dial tcp 10.0.0.1:443: i/o timeout' \
    'error: no context exists with the name: "gone"'; do
    : >"${LOG}"
    STUB_NS_ERR="${err}" run --separate-stderr bash "${SCRIPT}" status --env qa --release svc
    [ "${status}" -eq 1 ]
    [[ "${stderr}" == *"${err}"* ]]
    [[ "${stderr}" != *"does not exist"* ]]
    run ! grep -q "rollout" "${LOG}"
  done
}

@test "status with an existing namespace still runs the three gets and the rollouts" {
  run bash "${SCRIPT}" status --env qa --release svc
  [ "${status}" -eq 0 ]
  [ "$(grep -c "^kubectl -n svc-qa get " "${LOG}")" -eq 3 ]
  grep -q "^kubectl -n svc-qa rollout status" "${LOG}"
}

@test "--only with an unknown step name: an error with the valid keys on stderr, not the text given, exit 2" {
  run --separate-stderr bash "${SCRIPT}" status --env qa --release svc --only backend,nosuch
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"❌ unknown step in --only (the text given is not printed); valid: "* ]]
  [[ "${output}${stderr}" != *nosuch* ]]
  [[ "${stderr}" =~ valid:\ [a-z]+(,[a-z]+)*$ ]]
  run ! grep -q "^kubectl -n" "${LOG}"
}

@test "delete with no terminal exits 2 naming LIB_BREAK_GLASS=k8s-delete (--yes does not cover it), and uninstalls nothing" {
  command -v setsid >/dev/null || skip "setsid is missing"
  run --separate-stderr setsid -w bash "${SCRIPT}" delete --env qa --release svc --yes
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"LIB_BREAK_GLASS=k8s-delete"* ]]
  run ! grep -q "^helm uninstall" "${LOG}"
}

@test "delete with LIB_ASSUME_YES=true and no terminal still uninstalls nothing" {
  command -v setsid >/dev/null || skip "setsid is missing"
  LIB_ASSUME_YES=true run setsid -w bash "${SCRIPT}" delete --env qa --release svc
  [ "${status}" -eq 2 ]
  run ! grep -q "^helm uninstall" "${LOG}"
}

@test "a bad DEPLOY_REQUEST_TIMEOUT_SECONDS is refused before any call, and its text is never printed" {
  DEPLOY_REQUEST_TIMEOUT_SECONDS=SENTINEL refused_unseen "DEPLOY_REQUEST_TIMEOUT_SECONDS must be a positive whole number of seconds" status --env qa --release svc
}

@test "--only is checked before the cluster: with no reachable cluster an unknown name exits 2, not 1" {
  # shellcheck disable=SC2016 # expanded by the stub, not here
  printf '#!/usr/bin/env bash\ncase "$*" in *"get --raw"*) exit 1 ;; esac\n' >"${B}/kubectl"
  run --separate-stderr bash "${SCRIPT}" status --env qa --release svc --only nosuch
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"unknown step in --only "*"; valid: "* ]]
}

@test "--only with an empty name exits 2 with its own message" {
  for v in "," "backend,,frontend" ",backend" " "; do
    run --separate-stderr bash "${SCRIPT}" status --env qa --release svc --only "${v}"
    [ "${status}" -eq 2 ]
    [[ "${stderr}" == *"empty step name in --only; valid: "* ]]
  done
}

@test "--only backend, (one trailing comma) still works and runs only backend" {
  run bash "${SCRIPT}" status --env qa --release svc --only backend,
  [ "${status}" -eq 0 ]
  [ "$(grep -c "rollout status" "${LOG}")" -eq 1 ]
}

# ---- TSV: the values of --set are never printed by the script (a password may be one) -------------
@test "--set values: apply shows the key and ***, and helm still gets the whole value" {
  run bash "${SCRIPT}" apply --env dev --release svc --no-wait --set 'secrets.dbPassword=SENTINEL pw*x' --set a=1,b=2 --set flag
  [ "${status}" -eq 0 ]
  [[ "${output}" != *SENTINEL* && "${output}" != *"pw*x"* ]]
  [[ "${output}" == *"helm upgrade --install svc "*"--set secrets.dbPassword=*** --set a=*** --set *** -n svc-dev"* ]]
  grep -qF -- 'upgrade --install svc ' "${LOG}"
  grep -qF -- '--set secrets.dbPassword=SENTINEL\ pw\*x --set a=1\,b=2 --set flag -n svc-dev' "${LOG}"
}

@test "--set values: a dry run shows key=*** for each helm value flag and runs nothing" {
  STUB_MANIFEST="${NS_DOC}" run bash "${SCRIPT}" apply --env dev --release svc --no-wait --dry-run --set secrets.dbPassword=SENTINEL-pw --set a=1,b=2
  [ "${status}" -eq 0 ]
  [[ "${output}" != *SENTINEL-pw* ]]
  [[ "${output}" != *"a=1,b=2"* ]]
  [ "$(grep -c -- "--set secrets.dbPassword=\*\*\* --set a=\*\*\*" <<<"${output}")" -ge 1 ]
  run ! grep -q "^helm upgrade" "${LOG}"
}

@test "--set values: a failing helm keeps its exit code and its own text, and the failure line names the command without the value" {
  STUB_UPGRADE_FAIL="attempt 1 of 3, production, info" run bash "${SCRIPT}" apply --env dev --release svc --no-wait --set secrets.dbPassword=SENTINEL-pw
  [ "${status}" -eq 7 ]
  [[ "${output}" != *SENTINEL-pw* ]]
  [[ "${output}" == *"INSTALLATION FAILED: attempt 1 of 3, production, info"* ]]
  [[ "${output}" == *"helm upgrade failed (exit 7): helm upgrade --install svc "*"--set secrets.dbPassword=***"* ]]
}

@test "--set values: helm gets the script's own stdout and stderr, not a pipe" {
  rc=0
  bash "${SCRIPT}" apply --env dev --release svc --no-wait --set a=bcde >"${BATS_TEST_TMPDIR}/out" 2>"${BATS_TEST_TMPDIR}/err" || rc=$?
  [ "${rc}" -eq 0 ]
  [ ! -e "${LOG}.pipe" ]
}

@test "--set values: an INT to the process group lets helm finish its cancel; the exit code is helm's 130" {
  out="${BATS_TEST_TMPDIR}/out"
  rc="$(STUB_UPGRADE_WAIT=1 SCRIPT="${SCRIPT}" OUT="${out}" python3 -I - <<'PY'
import os, signal, subprocess, sys, time
env = os.environ
p = subprocess.Popen(["bash", env["SCRIPT"], "apply", "--env", "dev", "--release", "svc", "--no-wait",
                      "--set", "secrets.dbPassword=SENTINEL-pw"],
                     stdout=open(env["OUT"], "w"), stderr=subprocess.STDOUT, start_new_session=True)
try:
    for _ in range(300):
        if os.path.exists(env["LOG"] + ".ready"):
            break
        time.sleep(0.1)
    os.killpg(p.pid, signal.SIGINT)
    print(p.wait(timeout=30))
except Exception as e:
    print("error", e)
finally:
    try:
        os.killpg(p.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
PY
  )"
  [ -e "${LOG}.cancelled" ]
  [ "${rc}" -eq 130 ]
  [[ "$(cat "${out}")" != *SENTINEL-pw* ]]
}

@test "--set values: helm's own words (production, info) are not filtered, and a short value is hidden in the command" {
  STUB_UPGRADE_FAIL="attempt 1 of true, production, info" run bash "${SCRIPT}" apply --env dev --release svc --no-wait --set n=1 --set on=true --set mode=production
  [ "${status}" -eq 7 ]
  [[ "${output}" == *"INSTALLATION FAILED: attempt 1 of true, production, info"* ]]
  [[ "${output}" == *"--set n=*** --set on=*** --set mode=***"* ]]
}

@test "an option written --set=KEY=VALUE is refused naming only the option, and says the form" {
  run bash "${SCRIPT}" apply --env dev --set=secrets.dbPassword=SENTINEL-pw
  [ "${status}" -eq 2 ]
  [[ "${output}" != *SENTINEL-pw* ]]
  [[ "${output}" == *"Unknown option: --set "*"--set KEY=VALUE"* ]]
}

@test "a stray word is refused without its text (it may be half of an unquoted value)" {
  run bash "${SCRIPT}" apply --env dev --set a=b SENTINEL-pw
  [ "${status}" -eq 2 ]
  [[ "${output}" != *SENTINEL-pw* ]]
  [[ "${output}" == *"unexpected argument"* ]]
}

@test "a second word that starts with - is not printed as an option unless it has the form of one" {
  run bash "${SCRIPT}" apply --env dev --set k=abc -x9Q
  [ "${status}" -eq 2 ]
  [[ "${output}" != *x9Q* ]]
  [[ "${output}" == *"unexpected argument"* ]]
  run bash "${SCRIPT}" apply --env dev --bogus-opt=abc
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"Unknown option: --bogus-opt "* && "${output}" != *abc* ]]
}

@test "--help says the script never prints VALUE and that helm's own error can" {
  run bash "${SCRIPT}" --help
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"never prints VALUE"*"helm's own error for a malformed --set can"* ]]
}

# ---- TSV: an option whose value was forgotten takes the next word; that word is never printed ------
# option_names FILE — the option names in FILE's parse loop, read from its case patterns: --foo), -f|--foo) and
# --foo=*). An option added later is covered by the tests below without a change here.
option_names() {
  sed -n '/^while \[\[ \$# -gt 0 \]\]/,/^done/p' "$1" | grep -oE -- '--?[A-Za-z][A-Za-z0-9-]*(=\*)? ?[|)]' | tr -d '=*|) ' | sort -u
}

@test "the reader of the option names finds every form of a case pattern, --foo=*) too" {
  # shellcheck disable=SC2016 # the text of a script
  printf '%s\n' 'while [[ $# -gt 0 ]]; do' '  case "$1" in' '    -a|--one) x ;;' '    --two=*) x ;;' \
    '    --three|--three=*) x ;;' '  esac' 'done' '    --outside) x ;;' >"${BATS_TEST_TMPDIR}/loop.sh"
  [ "$(option_names "${BATS_TEST_TMPDIR}/loop.sh" | xargs)" = "$(printf '%s\n' -a --one --three --two | sort | xargs)" ]
}

@test "every option of the script: the word after it is never printed, and a missing value is refused first" {
  opts="$(option_names "${SCRIPT}")"
  [ "$(wc -l <<<"${opts}")" -ge 16 ]
  bad=()
  for o in ${opts}; do
    case "${o}" in
      -h | --help | --no-wait | --dry-run | -y | --yes | -v | --verbose) takes=no ;;
      *) takes=yes ;;
    esac
    run --separate-stderr bash "${SCRIPT}" apply --env dev "${o}=secrets.pw=SENTINEL-hunter"
    [[ "${output}${stderr}" != *SENTINEL* ]] || bad+=("printed: ${o}=")
    # The option as the last word, and an empty value (--set takes any word, an empty one too).
    if [[ "${takes}" == yes ]]; then
      for last in none empty; do
        [[ "${last}${o}" != empty--set ]] || continue
        words=("${o}")
        [[ "${last}" == none ]] || words+=("")
        : >"${LOG}"
        run --separate-stderr bash "${SCRIPT}" apply --env dev --dry-run "${words[@]}"
        [ "${status}" -eq 2 ] || bad+=("exit ${status}: ${o}, ${last}")
        [[ "${stderr}" == *"${o} needs a value (the word after it is not printed)"* ]] || bad+=("message: ${o}, ${last}")
        [ ! -s "${LOG}" ] || bad+=("called a tool: ${o}, ${last}")
      done
    fi
    for extra in "--no-wait" "--dry-run"; do
      for form in "--set=secrets.pw=SENTINEL-hunter" "--set secrets.pw=SENTINEL-hunter"; do
        : >"${LOG}"
        # shellcheck disable=SC2086 # $form is two words on purpose
        run --separate-stderr bash "${SCRIPT}" apply --env dev --release svc "${extra}" "${o}" ${form}
        if [[ "${output}${stderr}" == *SENTINEL* ]]; then bad+=("printed: ${o} ${extra} ${form}"); fi
        case "${o}" in --set | --set-string | --set-json | --set-file) continue ;; esac
        if [[ "${takes}" == yes ]]; then
          [ "${status}" -eq 2 ] || bad+=("exit ${status}: ${o} ${extra}")
          [[ "${stderr}" == *"${o} needs a value (the word after it is not printed)"* ]] || bad+=("message: ${o} ${extra}")
          [ ! -s "${LOG}" ] || bad+=("called a tool: ${o} ${extra}")
        fi
      done
    done
  done
  printf '%s\n' "${bad[@]}" >&3 || true
  [ "${#bad[@]}" -eq 0 ]
}

@test "a bad --release is refused by its rule, never with the text, for every action" {
  for action in apply delete status wait; do
    refused_unseen "--release (or DEPLOY_RELEASE) must be a DNS-1123 label" "${action}" --yes --release secrets.pw=SENTINEL
    refused_unseen "--release (or DEPLOY_RELEASE) must be a DNS-1123 label" "${action}" --dry-run --release secrets.pw=SENTINEL
  done
}

@test "a bad --namespace is refused by its rule, never with the text, for every action" {
  for action in apply delete status wait; do
    refused_unseen "--namespace must be a DNS-1123 label" "${action}" --yes -n secrets.pw=SENTINEL
    refused_unseen "--namespace must be a DNS-1123 label" "${action}" --dry-run --namespace secrets.pw=SENTINEL
  done
}

@test "a bad --only step, --env or --timeout is refused by its rule, never with the text" {
  for extra in --yes --dry-run; do
    refused_unseen "unknown step in --only" apply "${extra}" --only secrets.pw=SENTINEL
    refused_unseen "--env must be a DNS-1123 label" apply "${extra}" --env secrets.pw=SENTINEL
    refused_unseen "--timeout (or DEPLOY_ROLLOUT_TIMEOUT_SECONDS) must be a whole number" apply "${extra}" --timeout secrets.pw=SENTINEL
  done
}

@test "a bad release or timeout from the environment is refused without its text too" {
  DEPLOY_RELEASE=secrets.pw=SENTINEL refused_unseen "--release (or DEPLOY_RELEASE)" apply --dry-run
  HELM_RELEASE=secrets.pw=SENTINEL refused_unseen "--release (or DEPLOY_RELEASE)" apply --dry-run
  DEPLOY_ROLLOUT_TIMEOUT_SECONDS=secrets.pw=SENTINEL refused_unseen "DEPLOY_ROLLOUT_TIMEOUT_SECONDS" apply --dry-run
}

@test "a release and a namespace have at most 63 characters" {
  n63="$(printf 'a%.0s' {1..63})"
  run bash "${SCRIPT}" apply --dry-run --release "${n63}" --namespace "${n63}"
  [ "${status}" -eq 0 ]
  refused_unseen "--release " apply --dry-run --release "${n63}a"
  refused_unseen "--namespace " apply --dry-run --namespace "${n63}a"
}

@test "--env takes any environment with a values file: preview works" {
  run bash "${SCRIPT}" apply --env preview --release svc --no-wait
  [ "${status}" -eq 0 ]
  grep -q "^helm upgrade --install svc .*/values.preview.yaml .*-n svc-preview" "${LOG}"
}

@test "an environment without a values file is refused with the ones that have one, not with its text" {
  refused_unseen "unknown environment in --env" apply --env hunter2 --dry-run
  [[ "${output}${stderr}" != *hunter2* ]]
  for e in dev local preview prod qa; do [[ " ${stderr##*have a values file: } " == *" ${e}"[,\ ]* ]]; done
}

@test "an adopter's own environment is taken; values.secret.yaml is not an environment, in the list or as --env" {
  root="${BATS_TEST_TMPDIR}/copy"
  mkdir -p "${root}/charts"
  cp -R "$(dirname "${SCRIPT}")" "${root}/scripts"
  cp -R "$(dirname "${SCRIPT}")/../charts/app" "${root}/charts/"
  : >"${root}/charts/app/values.staging.yaml"
  : >"${root}/charts/app/values.secret.yaml"
  run bash "${root}/scripts/k8s-env.sh" status --env staging --release svc
  [ "${status}" -eq 0 ]
  grep -q "^kubectl -n svc-staging get " "${LOG}"
  SCRIPT="${root}/scripts/k8s-env.sh" refused_unseen "unknown environment in --env" status --env secret --release svc
  [[ " ${stderr##*have a values file: } " == *" staging "* && "${stderr##*have a values file: }" != *secret* ]]
}

@test "--help says which environments apply takes and which the other actions take" {
  run bash "${SCRIPT}" --help
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"apply takes local, dev, qa,"*"prod and preview"*"status, wait and delete take every environment"* ]]
}

@test "--values with a word that is not a file: refused first, and a KEY=VALUE is never printed" {
  for extra in --yes --dry-run; do
    refused_unseen "--values takes a values file; give a single value with --set KEY=VALUE (the text given is not printed)" \
      apply "${extra}" --values secrets.pw=SENTINEL
    refused_unseen "--values: not a file: /nonexistent/extra.yaml" apply "${extra}" --values /nonexistent/extra.yaml
    refused_unseen "--values: not a file: ${BATS_TEST_TMPDIR}" apply "${extra}" --values "${BATS_TEST_TMPDIR}"
  done
}

@test "--values takes a pipe, so that decrypted values need no file on the disk" {
  run bash "${SCRIPT}" apply --env dev --release svc --no-wait --values <(printf 'x: 1\n')
  [ "${status}" -eq 0 ]
  grep -qE "^helm upgrade --install svc .*-f /dev/fd/[0-9]+ " "${LOG}"
}

@test "--values takes an existing file with = in its name, and a relative path" {
  cd "${BATS_TEST_TMPDIR}"
  printf 'x: 1\n' >a=b.yaml
  run bash "${SCRIPT}" apply --env dev --release svc --no-wait --values a=b.yaml
  [ "${status}" -eq 0 ]
  grep -q "^helm upgrade --install svc .*-f a=b.yaml " "${LOG}"
}

# ---- the shell standard: tools, the reader of services.yaml, the context, the request limit ----------------------
load lib/stubs

@test "a missing tool exits 127 and names it, with no cluster call" {
  local t
  for t in helm kubectl; do
    : >"${LOG}"
    # shellcheck disable=SC2034 # read by stubs_path_without in lib/stubs.bash
    (
      STUB_BIN="${B}"
      stubs_path_without "${t}"
      ln -sf "$(PATH="${ORIG_PATH}" command -v yq)" "${BATS_TEST_TMPDIR}/curated-path/yq"
      run -127 --separate-stderr bash "${SCRIPT}" status --env qa --release svc
      [ "${status}" -eq 127 ] && [[ "${stderr}" == *"missing tool(s): ${t}"* ]]
    ) || return 1
    [ ! -s "${LOG}" ]
  done
}

@test "a services.yaml that breaks half-way is an error with the parser's reason, not a shorter list of services" {
  local svc="${BATS_TEST_TMPDIR}/services.yaml"
  printf 'namespace: svc-qa\nservices:\n  - key: backend\n    workload: be\n  - just-a-word\n' >"${svc}"
  LIB_SERVICES_YAML="${svc}" run --separate-stderr bash "${SCRIPT}" status --env qa --release svc
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"cannot read ${svc}: "*"AttributeError"* ]]
  [[ "${stderr}" != *"Traceback"* ]]
  run ! grep -qE "^(kubectl|helm) " "${LOG}"
  printf 'services: [\n' >"${svc}"
  LIB_SERVICES_YAML="${svc}" run --separate-stderr bash "${SCRIPT}" status --env qa --release svc
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"cannot read ${svc}: "* && "${stderr}" != *"no services defined"* ]]
}

@test "the banner of every action names the kube context, the release and the namespace, in a dry run too" {
  local a
  for a in "apply --no-wait" "apply --dry-run" "wait" "status" "status --dry-run" "delete" "delete --dry-run"; do
    # shellcheck disable=SC2086
    LIB_BREAK_GLASS=k8s-delete run bash "${SCRIPT}" ${a} --env qa --release svc
    [ "${status}" -eq 0 ]
    [[ "${output}" == *"context=stub-ctx"*"ns=svc-qa"* ]]
    [[ "${output}" != *"stub.invalid"* ]]
  done
  LIB_BREAK_GLASS=k8s-delete run bash "${SCRIPT}" delete --yes --env qa --release svc
  [[ "${output}" == *"release=svc"* ]]
}

@test "the context is 'unknown' when kubectl has none" {
  # shellcheck disable=SC2016 # expanded by the stub, not here
  printf '#!/usr/bin/env bash\ncase "$*" in *"config current-context"*) exit 1 ;; *"--raw /version"*) echo "{\\"gitVersion\\":\\"v1\\"}" ;; esac\n' >"${B}/kubectl"
  run bash "${SCRIPT}" status --env qa --release svc
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"context=unknown"* ]]
}

@test "delete asks its break-glass question with the context named, and a decline is exit 0 with nothing uninstalled" {
  local tty="${BATS_TEST_TMPDIR}/tty"
  printf 'n\n' >"${tty}"
  LIB_TEST_ONLY_TTY_DEVICE="${tty}" run bash "${SCRIPT}" delete --env qa --release svc
  [ "${status}" -eq 0 ]
  grep -q "context stub-ctx" "${tty}"
  grep -q "svc-qa" "${tty}"
  run ! grep -q "^helm uninstall" "${LOG}"
}

@test "the short reads of status carry the request limit; the rollout wait does not" {
  run bash "${SCRIPT}" status --env qa --release svc
  [ "${status}" -eq 0 ]
  [ "$(grep -cE "^kubectl (.* )?get .*--request-timeout=30s" "${LOG}")" -eq 4 ]
  run ! grep -q "rollout status.*request-timeout" "${LOG}"
  : >"${LOG}"
  DEPLOY_REQUEST_TIMEOUT_SECONDS=9 run bash "${SCRIPT}" status --env qa --release svc
  grep -q "get namespace svc-qa -o name --request-timeout=9s" "${LOG}"
  run bash "${SCRIPT}" status --env qa --release svc --dry-run
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"kubectl -n svc-qa get deployment"* ]]
}

@test "a bad DEPLOY_REQUEST_TIMEOUT_SECONDS is refused in a dry run too" {
  DEPLOY_REQUEST_TIMEOUT_SECONDS=SENTINEL refused_unseen "DEPLOY_REQUEST_TIMEOUT_SECONDS must be a positive whole number of seconds" status --env qa --release svc --dry-run
}

@test "the help and the header say that a --set value is visible to other processes, and name --values for a secret" {
  run bash "${SCRIPT}" --help
  [[ "${output}" == *"--set"*"visible to other processes"*"--values"* ]]
  [[ "${output}" == *"sops exec-file"* ]]
  run grep -c "visible to other processes" "${SCRIPT}"
  [ "${output}" -ge 2 ]
}

@test "a warning of the Python reader changes nothing: its stderr is not part of the list of services" {
  local svc="${BATS_TEST_TMPDIR}/services.yaml" real
  printf 'namespace: svc-qa\nservices:\n  - key: backend\n    workload: be\n' >"${svc}"
  real="$(PATH="${ORIG_PATH}" command -v python3)"
  printf '#!/usr/bin/env bash\necho "fx-warning: stray" >&2\nexec "%s" "$@"\n' "${real}" >"${B}/python3"
  chmod +x "${B}/python3"
  LIB_SERVICES_YAML="${svc}" PYTHONWARNINGS=default run --separate-stderr bash "${SCRIPT}" status --env qa --release svc --only nosuch
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"valid: backend"* ]]
  [[ "${output}${stderr}" != *"fx-warning"* ]]
}

@test "--verbose shows the kubectl reads as ▷ lines on stderr; stdout is the same without it" {
  export LIB_TS=0 # no clock times (the banner's own is replaced below): the two runs may fall into different seconds
  run --separate-stderr bash "${SCRIPT}" status --env qa --release svc
  [ "${status}" -eq 0 ]
  plain_out="$(sed -E 's/[0-9-]{10}T[0-9:]{8}Z/TIME/g' <<<"${output}")"
  [[ "${stderr}" != *"▷"* ]]
  run --separate-stderr bash "${SCRIPT}" status --env qa --release svc -v
  [ "${status}" -eq 0 ]
  [ "$(sed -E 's/[0-9-]{10}T[0-9:]{8}Z/TIME/g' <<<"${output}")" = "${plain_out}" ]
  [[ "${stderr}" == *"▷ kubectl get namespace svc-qa "* || "${stderr}" == *"▷ kubectl get namespace svc-qa"* ]]
  [[ "${stderr}" == *"▷ kubectl config current-context"* ]]
}

# ---- the stateful guard: apply stops before it would replace the database ---------------------

# db NAME: a stored StatefulSet of that name.
db() { printf -- '---\napiVersion: apps/v1\nkind: StatefulSet\nmetadata:\n  name: %s\n  namespace: svc-dev-db\nspec:\n  volumeClaimTemplates:\n    - metadata:\n        name: data' "$1"; }
apply() { run bash "${SCRIPT}" apply --env dev --release svc --no-wait "$@"; }
unchanged() { run ! grep -Eq '^(helm (upgrade|template bootstrap)|kubectl apply)' "${LOG}"; }

@test "a renamed StatefulSet stops apply before the bootstrap apply and helm upgrade" {
  STUB_MANIFEST="$(db svc-postgresql)" STUB_NEW="$(db svc-app-postgresql)" apply
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"would lose StatefulSet svc-postgresql (namespace svc-dev-db)"* ]]
  [[ "${output}" == *"StatefulSets of the new manifest: svc-app-postgresql"* ]]
  [[ "${output}" == *"fullnameOverride"* ]]
  [[ "${output}" != *"::error::"* ]]
  unchanged
}

@test "apply renders what helm upgrade gets, and nothing lost goes on" {
  STUB_MANIFEST="$(db svc-postgresql)" apply --set a=1
  [ "${status}" -eq 0 ]
  render="$(grep -- '^helm template svc .*--is-upgrade' "${LOG}")"
  [[ "${render}" == *"values.dev.yaml --set a=1 -n svc-dev --is-upgrade" ]]
  grep -q '^helm upgrade --install svc .*values.dev.yaml .*--set a=1 -n svc-dev$' "${LOG}"
}

@test "ALLOW_STATEFUL_REMOVAL lets apply remove the named object, and only that name" {
  ALLOW_STATEFUL_REMOVAL=svc-postgresql STUB_MANIFEST="$(db svc-postgresql)" STUB_NEW="kind: Deployment" apply
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"allowed by ALLOW_STATEFUL_REMOVAL: StatefulSet svc-postgresql"* ]]
  grep -q '^helm upgrade' "${LOG}"
  : >"${LOG}"
  ALLOW_STATEFUL_REMOVAL=svc STUB_MANIFEST="$(db svc-postgresql)" STUB_NEW="kind: Deployment" apply
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"ALLOW_STATEFUL_REMOVAL names svc, which this deploy does not remove"* ]]
  unchanged
}

@test "ALLOW_SERVICE_ACCOUNT_CHANGE lets apply change the account to that name only" {
  local sa=$'---\nkind: Deployment\nmetadata:\n  name: svc-backend\nspec:\n  template:\n    spec:\n      serviceAccountName: '
  ALLOW_SERVICE_ACCOUNT_CHANGE=new-sa STUB_MANIFEST="${sa}old-sa" STUB_NEW="${sa}new-sa" apply
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"allowed by ALLOW_SERVICE_ACCOUNT_CHANGE: Deployment svc-backend"* ]]
  grep -q '^helm upgrade' "${LOG}"
  : >"${LOG}"
  ALLOW_SERVICE_ACCOUNT_CHANGE=other-sa STUB_MANIFEST="${sa}old-sa" STUB_NEW="${sa}new-sa" apply
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"ALLOW_SERVICE_ACCOUNT_CHANGE names other-sa"* ]]
  unchanged
  ALLOW_SERVICE_ACCOUNT_CHANGE='a,b' apply
  [ "${status}" -eq 2 ]
}

@test "the first install passes the guard, but not with an unused name in ALLOW_STATEFUL_REMOVAL" {
  apply
  [ "${status}" -eq 0 ]
  grep -q '^helm upgrade --install svc' "${LOG}"
  run ! grep -Eq 'get manifest|--is-upgrade' "${LOG}"
  : >"${LOG}"
  ALLOW_STATEFUL_REMOVAL=svc-old apply
  [ "${status}" -eq 1 ]
  unchanged
}

@test "a malformed ALLOW_STATEFUL_REMOVAL exits 2 before any tool is asked; other actions ignore it" {
  ALLOW_STATEFUL_REMOVAL='svc-*' apply
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"ALLOW_STATEFUL_REMOVAL must be"* ]]
  [ ! -s "${LOG}" ]
  ALLOW_STATEFUL_REMOVAL='svc-*' run bash "${SCRIPT}" status --env dev --release svc
  [ "${status}" -eq 0 ]
}

@test "apply stops when the stored manifest cannot be read" {
  STUB_MANIFEST="$(db svc-postgresql)" STUB_MANIFEST_FAIL=1 apply
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"could not read release svc in svc-dev"* ]]
  unchanged
}

@test "a failed render stops apply, names the command to run and never prints helm's message" {
  STUB_MANIFEST="$(db svc-postgresql)" STUB_RENDER_ERR="password 'SENTINEL-value' does not match pattern" \
    apply --set secrets.dbPassword=SENTINEL-set
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"cannot render svc"*"helm template svc "*"--set secrets.dbPassword=*** "*"--is-upgrade"* ]]
  [[ "${output}" != *SENTINEL* ]]
  unchanged
}

@test "a signal during the guard removes its private folder" {
  export TMPDIR="${BATS_TEST_TMPDIR}/tmp"
  mkdir "${TMPDIR}"
  STUB_MANIFEST="$(db svc-postgresql)" STUB_RENDER_TERM=1 apply
  [ "${status}" -eq 143 ]
  grep -q -- '--is-upgrade' "${LOG}"
  [ -z "$(find "${TMPDIR}" -mindepth 1)" ]
  unchanged
}

@test "a piped --values file reaches the guard's render and helm upgrade whole" {
  STUB_KEEP_VALUES=1 STUB_MANIFEST="$(db svc-postgresql)" run bash -c \
    'exec bash "$1" apply --env dev --release svc --no-wait --values <(printf "a: piped\nb: 2\n")' _ "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ "$(cat "${LOG}.values")" = "$(printf 'template: a: piped\nb: 2\nupgrade: a: piped\nb: 2')" ]
}

@test "a piped --values file reaches the upgrade of a first install too" {
  STUB_KEEP_VALUES=1 run bash -c \
    'exec bash "$1" apply --env dev --release svc --no-wait --values <(echo "a: piped")' _ "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ "$(cat "${LOG}.values")" = "upgrade: a: piped" ]
}

@test "apply and wait ask for the release's own Deployments, as the shipped services.yaml names them" {
  run bash "${SCRIPT}" apply --env qa --release shop
  [ "${status}" -eq 0 ]
  grep -q "^kubectl -n shop-qa rollout status deployment/shop-backend " "${LOG}"
  : >"${LOG}"
  run bash "${SCRIPT}" wait --env qa --release shop
  [ "${status}" -eq 0 ]
  grep -q "^kubectl -n shop-qa rollout status deployment/shop-frontend " "${LOG}"
}

# ---- The question before the first write on a context that is not local ------------------------

# writes — the calls that change the cluster.
writes() { grep -E '^(kubectl apply|helm upgrade)' "${LOG}" || true; }

@test "apply on a context that is not local, with no terminal and no --yes, exits 2 and writes nothing" {
  unset LIB_ASSUME_YES
  LIB_TEST_ONLY_TTY_DEVICE="${BATS_TEST_TMPDIR}/no-such-tty" run bash "${SCRIPT}" apply --env qa --release svc --no-wait
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"pass --yes"* ]]
  [ -z "$(writes)" ]
}

@test "apply asks with the context and the environment: no stops before any write, yes and --yes apply" {
  unset LIB_ASSUME_YES
  local tty="${BATS_TEST_TMPDIR}/tty"
  printf 'n\n' >"${tty}"
  LIB_TEST_ONLY_TTY_DEVICE="${tty}" run bash "${SCRIPT}" apply --env qa --release svc --no-wait
  [ "${status}" -eq 1 ]
  grep -q "context stub-ctx is not a local cluster: apply env qa (release svc) to namespace svc-qa?" "${tty}"
  [ -z "$(writes)" ]
  printf 'y\n' >"${tty}"
  LIB_TEST_ONLY_TTY_DEVICE="${tty}" run bash "${SCRIPT}" apply --env qa --release svc --no-wait
  [ "${status}" -eq 0 ]
  [ -n "$(writes)" ]
  : >"${LOG}"
  LIB_TEST_ONLY_TTY_DEVICE="${BATS_TEST_TMPDIR}/no-such-tty" run bash "${SCRIPT}" apply --env qa --release svc --no-wait --yes
  [ "${status}" -eq 0 ]
  [ -n "$(writes)" ]
}

@test "apply on a local context asks nothing" {
  unset LIB_ASSUME_YES
  sed -i.bak 's/echo stub-ctx ;;/echo kind-stub ;;/' "${BATS_TEST_TMPDIR}/bin/kubectl"
  LIB_TEST_ONLY_TTY_DEVICE="${BATS_TEST_TMPDIR}/no-such-tty" run bash "${SCRIPT}" apply --env local --release svc --no-wait
  [ "${status}" -eq 0 ]
  [ -n "$(writes)" ]
}

@test "a current context switched after the question moves no call of apply" {
  export STUB_KUBECONFIG="${BATS_TEST_TMPDIR}/kubeconfig" STUB_SWITCH="${B}/current"
  export KUBECONFIG="${STUB_KUBECONFIG}"
  echo "current-context: stub-ctx" >"${STUB_KUBECONFIG}"
  printf '%s\n' '#!/usr/bin/env bash' 'IFS=:' 'for f in $KUBECONFIG; do sed -n '"'"'s/^current-context: "\{0,1\}\([^"]*\)"\{0,1\}$/\1/p'"'"' "$f" | grep . && exit; done' >"${B}/current"
  chmod +x "${B}/current"
  run bash "${SCRIPT}" apply --env qa --release svc
  [ "${status}" -eq 0 ]
  grep -q "current-context: other-ctx" "${STUB_KUBECONFIG}" # the switch did happen
  grep -q "^helm upgrade -> stub-ctx$" "${LOG}.ctx"
  grep -q "^kubectl apply -f - -> stub-ctx$" "${LOG}.ctx"
  grep -q "rollout status .* -> stub-ctx$" "${LOG}.ctx"
  run ! grep -v -- "-> stub-ctx$" "${LOG}.ctx"
}
