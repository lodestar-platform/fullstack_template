#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# deploy-verify.bats — scripts/ci/deploy-verify.sh against a stub kubectl.
#
# The stub answers from environment variables, so no cluster is ever contacted.
# Each of the 5 checks has a passing and a failing case, plus a digest mismatch
# and missing inputs.
# -----------------------------------------------------------------------------

bats_require_minimum_version 1.5.0

D_BACKEND="sha256:$(printf 'a%.0s' {1..64})"
D_FRONTEND="sha256:$(printf 'b%.0s' {1..64})"
D_OTHER="sha256:$(printf 'c%.0s' {1..64})"

setup() {
  SCRIPT="$(dirname "${BATS_TEST_DIRNAME}")/../scripts/ci/deploy-verify.sh"
  mkdir -p "${BATS_TEST_TMPDIR}/bin"
  cat >"${BATS_TEST_TMPDIR}/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
# Stub kubectl: dispatch on the arguments, answer from STUB_* variables.
args="$*"
echo "$args" >> "${STUB_LOG:-/dev/null}"
comp() { sed -n 's/.*app.kubernetes.io\/component=\([a-z-]*\).*/\1/p' <<<"$args"; }
case "$args" in
  *"get secret"*jsonpath*) printf '%s\n' "${STUB_REVISIONS-3|deployed}" ;;
  *"get secret"*) printf '%s\n' "${STUB_RELEASE-secret/sh.helm.release.v1.rel.v3}" ;;
  *"get job"*)
    [[ -z "${STUB_JOB_HANG-}" ]] || exec /bin/sleep 30
    [[ -z "${STUB_KUBECTL_FAIL-}" ]] || { echo "connection refused" >&2; exit 1; }
    if [[ -n "${STUB_JOBS-}" ]]; then printf 'job-r1|%s\n' "$STUB_JOBS"
    else echo 'Error from server (NotFound): jobs.batch "job-r1" not found' >&2; exit 1; fi ;;
  *"get pods"*"!batch.kubernetes.io/job-name"*)
    # Check 3: name|phase|deletionTimestamp|Ready|init containers|containers|status reason|PodScheduled|component.
    # A line with fewer fields is completed here: Ready True, nothing else. When a live Pod is listed, the Pods
    # the other checks list by default (pod-backend, pod-frontend, p1) are there too, unless STUB_ONLY_PODS is set.
    # STUB_READY_AFTER=N: every Running Pod is not Ready for the first N lists.
    n="$(cat "${STUB_COUNT:-/dev/null}" 2>/dev/null || echo 0)"; echo $((n + 1)) > "${STUB_COUNT:-/dev/null}"
    list="${STUB_PODS-}"
    # STUB_PODS_LATER: what the lists from the STUB_LATER_AFTER-th on show.
    if [[ -n "${STUB_PODS_LATER-}" && "$n" -ge "${STUB_LATER_AFTER:-1}" ]]; then list="$STUB_PODS_LATER"; fi
    if [[ -z "${STUB_ONLY_PODS-}" ]] && grep -qE '^[^|]+\|[^|]*\|(\||$)' <<<"$list"; then
      list+=$'\npod-backend|Running|\npod-frontend|Running|\np1|Running|'
    fi
    printf '%s\n' "$list" | awk -F'|' -v OFS='|' -v n="$n" -v after="${STUB_READY_AFTER-}" \
      '{ for (i = NF + 1; i <= 9; i++) $i = (i == 4 ? "True" : ""); if (after != "" && n < after && $2 == "Running") $4 = "False"; print }' ;;
  *"get pods"*containerStatuses*)
    c="$(comp)"; c="${c//-/_}"; v="STUB_IMAGES_${c^^}"
    printf '%s\n' "${!v-}" ;;
  *"get pods"*) c="$(comp)"; n="${c//-/_}"; v="STUB_PODNAMES_${n^^}"; printf '%s\n' "${!v-pod-$c|}" ;;
  *"get pod "*)
    # The API's answer for one Pod: STUB_GONE names are not found, STUB_DELETING names are being deleted.
    pod="$(sed -n 's/.* get pod \([^ ]*\) .*/\1/p' <<<"$args")"
    case " ${STUB_GONE-} " in *" $pod "*) exit 0 ;; esac
    case " ${STUB_DELETING-} " in *" $pod "*) printf '2026-01-01T00:00:00Z|%s\n' "$pod"; exit 0 ;; esac
    printf '|%s\n' "$pod" ;;
  *port-forward*)
    # Each forwarded pod gets the next local port; curl reads the table to know the pod.
    pod="$(sed -n 's/.*port-forward pod\/\([^ ]*\) .*/\1/p' <<<"$args")"
    port=$((41000 + $(wc -l < "$STUB_PORTS")))
    echo "$pod $port $$" >> "$STUB_PORTS"
    echo "Forwarding from 127.0.0.1:$port -> ${args##*:}"
    exec sleep 30 ;;
  *) echo "stub kubectl: unexpected: $args" >&2; exit 99 ;;
esac
STUB
  cat >"${BATS_TEST_TMPDIR}/bin/helm" <<'STUB'
#!/usr/bin/env bash
[[ -z "${STUB_HELM_HANG-}" ]] || exec /bin/sleep 30
[[ -z "${STUB_NO_RELEASE-}" ]] || { echo "Error: release: not found" >&2; exit 1; }
printf -- '---\nkind: Job\nmetadata:\n  name: job-r1\n  labels:\n    app.kubernetes.io/component: migration\n'
[[ -n "${STUB_NO_FRONTEND-}" ]] || printf -- '---\nkind: Deployment\nmetadata:\n  name: rel-frontend\n  labels:\n    app.kubernetes.io/component: frontend\n'
STUB
  cat >"${BATS_TEST_TMPDIR}/bin/curl" <<'STUB'
#!/usr/bin/env bash
# Stub curl: the status code comes from the forwarded pod (STUB_HTTP_<code>="pod ..."), else 200.
echo "curl $*" >> "${STUB_LOG:-/dev/null}"
port="$(sed -n 's/.*127\.0\.0\.1:\([0-9]*\).*/\1/p' <<<"${*: -1}")"
pod="$(awk -v p="$port" '$2 == p {print $1}' "$STUB_PORTS")"
[[ -z "${STUB_CURL_HANG-}" ]] || { touch "$STUB_CURL_HANG"; sleep 2; }
case " ${STUB_HTTP_500-} " in *" $pod "*) printf 500; exit 0 ;; esac
case " ${STUB_HTTP_302-} " in *" $pod "*) printf 302; exit 0 ;; esac
case " ${STUB_HTTP_DOWN-} " in *" $pod "*) printf 000; exit 7 ;; esac
printf 200
STUB
  chmod +x "${BATS_TEST_TMPDIR}/bin/kubectl" "${BATS_TEST_TMPDIR}/bin/helm" "${BATS_TEST_TMPDIR}/bin/curl"
  export STUB_PORTS="${BATS_TEST_TMPDIR}/ports"
  : >"${STUB_PORTS}"
  export PATH="${BATS_TEST_TMPDIR}/bin:${PATH}"
  export STUB_LOG="${BATS_TEST_TMPDIR}/kubectl.log"
  export STUB_COUNT="${BATS_TEST_TMPDIR}/pod-lists"
  export READY_WAIT_SECONDS=0 # a test that waits for Ready sets it
  export STUB_JOBS="1||"
  export STUB_PODS=$'p1|Running|\np2|Running|'
  export STUB_IMAGES_BACKEND="p1||registry/img@${D_BACKEND} "
  export STUB_IMAGES_FRONTEND="p1||registry/img@${D_FRONTEND} "
  export RELEASE=rel NAMESPACE=rel-dev SERVICE_NAME=svc
  export BACKEND_IMAGE_DIGEST="${D_BACKEND}" FRONTEND_IMAGE_DIGEST="${D_FRONTEND}"
}

TWO_BACKENDS=$'p1|Running|\npod-backend-1|Running|\npod-backend-2|Running|'

# fake_sleep — a sleep that returns at once and counts its calls in $BATS_TEST_TMPDIR/sleeps.
fake_sleep() {
  # shellcheck disable=SC2016 # the stub text is literal
  printf '%s\n' '#!/usr/bin/env bash' 'echo "$*" >> "$BATS_TEST_TMPDIR/sleeps"' >"${BATS_TEST_TMPDIR}/bin/sleep"
  chmod +x "${BATS_TEST_TMPDIR}/bin/sleep"
  : >"${BATS_TEST_TMPDIR}/sleeps"
}
# one_second_sleeps — how many `sleep 1` calls the run made (the wait for Ready).
one_second_sleeps() { grep -cx 1 "${BATS_TEST_TMPDIR}/sleeps" || true; }

# ends_soon PID: a stopped run stops its port-forward and does not wait for it, so on a busy machine it ends a moment
# later. A process that ended and that nobody collected yet (state Z) is stopped too.
ends_soon() {
  local state
  for _ in $(seq 1 100); do
    state="$(ps -o stat= -p "$1" || true)"
    [[ -n "${state}" && "${state}" != Z* ]] || return 0
    sleep 0.05
  done
  return 1
}

@test "all five checks pass" {
  run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  for n in 1 2 3 4 5; do [[ "${output}" == *"== Check ${n}:"* ]]; done
  [[ "${output}" == *"all checks passed"* ]]
}

@test "flags override the environment" {
  run bash "${SCRIPT}" --release other --namespace other-ns --name other
  [ "${status}" -eq 0 ]
  grep -q -- "-n other-ns" "${STUB_LOG}"
  grep -q "owner=helm,name=other,status=deployed" "${STUB_LOG}"
}

@test "check 1 fails when no deployed release secret exists" {
  STUB_RELEASE="" run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"ERROR: release rel is not deployed"* ]]
}

@test "check 2 passes when the migration job was already cleaned up" {
  STUB_JOBS="" run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"no migration job"* ]]
}

@test "check 2 fails when the migration job did not succeed" {
  STUB_JOBS="||" run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"ERROR: migration job did not complete"* ]]
}

@test "check 2 fails on a migration job that failed (failed count, no succeeded)" {
  STUB_JOBS="|1|" run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"ERROR: migration job failed"* ]]
}

@test "check 2 reads the job named in the release manifest" {
  run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  grep -q "get job job-r1" "${STUB_LOG}"
}

@test "check 2 fails clearly when kubectl itself fails, instead of aborting" {
  STUB_KUBECTL_FAIL=1 run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"ERROR: migration job lookup failed"* ]]
}

@test "check 2 fails when the release manifest cannot be read" {
  STUB_NO_RELEASE=1 run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"ERROR: migration job lookup failed"* ]]
}

@test "check 2 fails on a job with the Failed condition" {
  STUB_JOBS="|4|True" run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"ERROR: migration job failed"* ]]
}

@test "check 2 accepts a job that succeeded after a failed attempt" {
  STUB_JOBS="1|1|" run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
}

@test "check 3 fails when a pod is not running" {
  STUB_PODS=$'p1|Running|\np2|CrashLoopBackOff|' run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"ERROR: not all pods are Running"* ]]
}

@test "check 3 fails when there are no pods" {
  STUB_PODS="" run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"ERROR: not all pods are Running"* ]]
}

@test "check 3 accepts a completed pod" {
  STUB_PODS=$'p1|Running|\nmig|Succeeded|' run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
}

@test "check 4 fails on a digest mismatch" {
  STUB_IMAGES_FRONTEND="p1||registry/img@sha256:$(printf 'd%.0s' {1..64}) " run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"ERROR: frontend pod p1 digest mismatch"* ]]
}

@test "check 4 fails when one of several pods runs the old digest" {
  STUB_IMAGES_BACKEND=$'p1||registry/img@'"${D_BACKEND}"$' \np2||registry/img@sha256:'"$(printf 'e%.0s' {1..64})" run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"backend pod p2 digest mismatch"* ]]
}

@test "check 4 fails when a component has no pods" {
  STUB_IMAGES_FRONTEND="" run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"ERROR: no frontend pods found"* ]]
}

@test "check 5 fails when the backend health route fails" {
  STUB_HTTP_500="pod-backend" run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"ERROR: backend health failed"* ]]
}

@test "check 5 creates the port-forward's log before kubectl starts: the wait never reads a missing file" {
  # The shell opens a background command's log in the child, so a busy machine could read it too early.
  # The DEBUG trap looks at the moment the forward is started, before that child exists.
  export STUB_SEEN="${BATS_TEST_TMPDIR}/seen"
  : >"${STUB_SEEN}"
  cat >"${BATS_TEST_TMPDIR}/debug.sh" <<'TRAP'
set -T
trap 'case "$BASH_COMMAND" in *port-forward*) if [[ -n "${log-}" ]]; then if [[ -e "$log" ]]; then echo there; else echo missing; fi >> "$STUB_SEEN"; fi ;; esac' DEBUG
TRAP
  BASH_ENV="${BATS_TEST_TMPDIR}/debug.sh" run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ "$(sort "${STUB_SEEN}" | uniq -c | tr -s ' ')" = " 2 there" ]
}

@test "check 5 fails when the frontend health route fails" {
  STUB_HTTP_500="pod-frontend" run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"ERROR: frontend health failed"* ]]
}

@test "check 5 treats a 3xx as unhealthy and a route that does not answer as unhealthy" {
  STUB_HTTP_302="pod-frontend" run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"ERROR: frontend health failed"* ]]
  STUB_HTTP_DOWN="pod-backend" run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"ERROR: backend health failed"* ]]
}

@test "check 5 asks each pod over a port-forward, never with exec, and follows no redirect" {
  run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  grep -q "^-n rel-dev port-forward pod/pod-backend :8000$" "${STUB_LOG}"
  grep -q "^-n rel-dev port-forward pod/pod-frontend :3000$" "${STUB_LOG}"
  grep -q "^curl .*--max-time 5 http://127.0.0.1:41000/api/v1/health$" "${STUB_LOG}"
  grep -q "^curl .*--max-time 5 http://127.0.0.1:41001/$" "${STUB_LOG}"
  run grep -Eq "(^| )exec |^curl .*(-L|--location)( |$)" "${STUB_LOG}"
  [ "${status}" -ne 0 ]
}

@test "check 5 stops each port-forward after its check" {
  run timeout 20 bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ "$(wc -l <"${STUB_PORTS}")" -eq 2 ]
  while read -r _ _ pid; do
    run kill -0 "${pid}"
    [ "${status}" -ne 0 ]
  done <"${STUB_PORTS}"
}

@test "a missing release is a usage error" {
  unset RELEASE
  run bash "${SCRIPT}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"RELEASE"* ]]
}

@test "a missing namespace is a usage error" {
  unset NAMESPACE
  run bash "${SCRIPT}"
  [ "${status}" -eq 2 ]
}

@test "a missing expected digest is a usage error" {
  unset FRONTEND_IMAGE_DIGEST
  run bash "${SCRIPT}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"FRONTEND_IMAGE_DIGEST"* ]]
}

@test "a malformed expected digest is a usage error" {
  BACKEND_IMAGE_DIGEST="latest" run bash "${SCRIPT}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"BACKEND_IMAGE_DIGEST"* ]]
}

@test "an unknown flag is a usage error" {
  run bash "${SCRIPT}" --bogus
  [ "${status}" -eq 2 ]
}

@test "kubectl is never asked for anything but reads and port-forward" {
  run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  run grep -E " (apply|delete|patch|create|replace|edit|scale|rollout|exec) " "${STUB_LOG}"
  [ "${status}" -eq 1 ]
}

@test "terminating pods are ignored: an old draining pod passes check 4 and check 5 skips it" {
  STUB_PODS=$'new|Running|\nold|Running|2026-01-01T00:00:00Z'
  STUB_IMAGES_BACKEND=$'new||registry/img@'"${D_BACKEND}"$' \nold|2026-01-01T00:00:00Z|registry/img@sha256:'"$(printf 'e%.0s' {1..64})"' '
  STUB_PODNAMES_BACKEND=$'old|2026-01-01T00:00:00Z\nnew|'
  STUB_HTTP_500="old"
  export STUB_PODS STUB_IMAGES_BACKEND STUB_PODNAMES_BACKEND STUB_HTTP_500
  run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  grep -q "port-forward pod/new :8000" "${STUB_LOG}"
  run grep -q "port-forward pod/old" "${STUB_LOG}"
  [ "${status}" -ne 0 ]
}

@test "only terminating pods left is a failure" {
  STUB_PODS="old|Running|2026-01-01T00:00:00Z"
  run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"none found"* ]]
}

@test "a hyphenated component uses a sanitised digest variable" {
  export COMPONENTS="backend web-ui" WEB_UI_IMAGE_DIGEST="${D_OTHER}"
  export STUB_IMAGES_WEB_UI="p1||registry/img@${D_OTHER} "
  run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
}

@test "check 4 passes a multi-container pod where only the app container has the expected digest" {
  STUB_IMAGES_BACKEND="p1||registry/sidecar@sha256:$(printf 'f%.0s' {1..64}) registry/img@${D_BACKEND} " run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
}

@test "check 4 fails a multi-container pod where no container has the expected digest" {
  STUB_IMAGES_BACKEND="p1||registry/sidecar@sha256:$(printf 'f%.0s' {1..64}) registry/img@sha256:$(printf 'e%.0s' {1..64}) " run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"backend pod p1 digest mismatch"* ]]
}

@test "check 4 accepts a docker-pullable imageID" {
  STUB_IMAGES_BACKEND="p1||docker-pullable://registry/img@${D_BACKEND} " run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
}

@test "check 4 fails a docker-pullable imageID with another digest" {
  STUB_IMAGES_BACKEND="p1||docker-pullable://registry/img@sha256:$(printf 'e%.0s' {1..64}) " run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"backend pod p1 digest mismatch"* ]]
}

@test "a run stopped during a health check stops its port-forward too" {
  for sig in TERM INT; do
    : >"${STUB_PORTS}"
    export STUB_CURL_HANG="${BATS_TEST_TMPDIR}/curl-started"
    rm -f "${STUB_CURL_HANG}"
    # A background job starts with SIGINT ignored, which a trap can't undo; env restores the default,
    # as a step's foreground shell has it.
    env --default-signal=INT bash "${SCRIPT}" >"${BATS_TEST_TMPDIR}/out" 2>&1 &
    pid=$!
    for _ in $(seq 1 100); do
      [ -e "${STUB_CURL_HANG}" ] && break
      sleep 0.05
    done
    [ -e "${STUB_CURL_HANG}" ]
    kill "-${sig}" "${pid}"
    rc=0
    wait "${pid}" || rc=$?
    [ "${rc}" -ne 0 ]
    read -r _ _ pf <"${STUB_PORTS}"
    ends_soon "${pf}"
  done
}

@test "check 3 leaves out Job Pods: an earlier revision's Failed migration Pod does not fail it" {
  run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  grep -qF -- "get pods -l app.kubernetes.io/name=svc,app.kubernetes.io/instance=rel,!batch.kubernetes.io/job-name -o jsonpath" "${STUB_LOG}"
}

@test "checks 3 to 5 select this release's Pods only: another release in the namespace is never seen" {
  run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  pods="$(grep -E '(^| )get pods ' "${STUB_LOG}")"
  [ "$(wc -l <<<"${pods}")" -ge 5 ]
  run grep -v -- '-l [^ ]*app.kubernetes.io/instance=rel[,! ]' <<<"${pods}"
  [ -z "${output}" ]
}

@test "check 5 keeps its port-forward log in a private directory and removes it on exit" {
  export TMPDIR="${BATS_TEST_TMPDIR}/tmp"
  mkdir -p "${TMPDIR}"
  cat >"${BATS_TEST_TMPDIR}/bin/curl" <<'STUB'
#!/usr/bin/env bash
find "$TMPDIR" -mindepth 1 -maxdepth 1 -type d -printf '%m\n' >> "$BATS_TEST_TMPDIR/modes"
printf 200
STUB
  run timeout 20 bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  grep -qx 700 "${BATS_TEST_TMPDIR}/modes"
  [ -z "$(ls -A "${TMPDIR}")" ]
}

@test "check 5 waits PF_WAIT_SECONDS (default 30) for the forward to print its port" {
  cat >"${BATS_TEST_TMPDIR}/bin/sleep" <<'STUB'
#!/usr/bin/env bash
echo x >> "$BATS_TEST_TMPDIR/sleeps"
STUB
  chmod +x "${BATS_TEST_TMPDIR}/bin/sleep"
  # a forward that stays up and never prints its line
  # shellcheck disable=SC2016 # the stub text is literal
  sed -i 's|^    echo "Forwarding from|    [[ -n "${STUB_SILENT-}" ]] \|\| echo "Forwarding from|; s|exec sleep 30|exec /bin/sleep 30|' "${BATS_TEST_TMPDIR}/bin/kubectl"
  STUB_SILENT=1 run timeout 20 bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [ "$(wc -l <"${BATS_TEST_TMPDIR}/sleeps")" -eq 150 ]
  rm "${BATS_TEST_TMPDIR}/sleeps"
  STUB_SILENT=1 PF_WAIT_SECONDS=2 run timeout 20 bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [ "$(wc -l <"${BATS_TEST_TMPDIR}/sleeps")" -eq 10 ]
}

@test "PF_WAIT_SECONDS=08 is 8 seconds, not an octal error; 0 and junk are usage errors" {
  cat >"${BATS_TEST_TMPDIR}/bin/sleep" <<'STUB'
#!/usr/bin/env bash
echo x >> "$BATS_TEST_TMPDIR/sleeps"
STUB
  chmod +x "${BATS_TEST_TMPDIR}/bin/sleep"
  # shellcheck disable=SC2016 # the stub text is literal
  sed -i 's|^    echo "Forwarding from|    [[ -n "${STUB_SILENT-}" ]] \|\| echo "Forwarding from|; s|exec sleep 30|exec /bin/sleep 30|' "${BATS_TEST_TMPDIR}/bin/kubectl"
  STUB_SILENT=1 PF_WAIT_SECONDS=08 run timeout 20 bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [ "$(wc -l <"${BATS_TEST_TMPDIR}/sleeps")" -eq 40 ]
  PF_WAIT_SECONDS=0 run bash "${SCRIPT}"
  [ "${status}" -eq 2 ]
  PF_WAIT_SECONDS=x run bash "${SCRIPT}"
  [ "${status}" -eq 2 ]
}

@test "PF_WAIT_TRIES still works as a deprecated alias (0.2 s a try, rounded up to whole seconds); PF_WAIT_SECONDS wins" {
  cat >"${BATS_TEST_TMPDIR}/bin/sleep" <<'STUB'
#!/usr/bin/env bash
echo x >> "$BATS_TEST_TMPDIR/sleeps"
STUB
  chmod +x "${BATS_TEST_TMPDIR}/bin/sleep"
  # shellcheck disable=SC2016 # the stub text is literal
  sed -i 's|^    echo "Forwarding from|    [[ -n "${STUB_SILENT-}" ]] \|\| echo "Forwarding from|; s|exec sleep 30|exec /bin/sleep 30|' "${BATS_TEST_TMPDIR}/bin/kubectl"
  STUB_SILENT=1 PF_WAIT_TRIES=11 run --separate-stderr timeout 20 bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"⚠ PF_WAIT_TRIES is deprecated"*"PF_WAIT_SECONDS"* ]]
  [ "$(wc -l <"${BATS_TEST_TMPDIR}/sleeps")" -eq 15 ]
  rm "${BATS_TEST_TMPDIR}/sleeps"
  STUB_SILENT=1 PF_WAIT_TRIES=500 PF_WAIT_SECONDS=1 run --separate-stderr timeout 20 bash "${SCRIPT}"
  [[ "${stderr}" == *"⚠ PF_WAIT_TRIES is deprecated"* ]]
  [ "$(wc -l <"${BATS_TEST_TMPDIR}/sleeps")" -eq 5 ]
  PF_WAIT_TRIES=x run bash "${SCRIPT}"
  [ "${status}" -eq 2 ]
}

# ---- check 1: the newest revision ----

@test "check 1 fails when the newest revision failed, although the one before is still deployed" {
  STUB_REVISIONS=$'1|deployed\n2|failed' run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"ERROR:"*"revision 2"*"failed"* ]]
}

@test "check 1 fails on an upgrade that never ended (pending-upgrade) and on a rollback that is under way" {
  STUB_REVISIONS=$'1|deployed\n2|pending-upgrade' run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"revision 2"*"pending-upgrade"* ]]
  STUB_REVISIONS=$'1|superseded\n2|deployed\n3|pending-rollback' run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"revision 3"*"pending-rollback"* ]]
}

@test "check 1 takes revision 10 as newer than 9, in any order of the list" {
  STUB_REVISIONS=$'9|superseded\n10|deployed' run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  STUB_REVISIONS=$'10|deployed\n9|superseded' run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  STUB_REVISIONS=$'9|deployed\n10|failed' run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"revision 10"* ]]
}

@test "check 1 passes when the newest revision is deployed and the older ones are superseded" {
  STUB_REVISIONS=$'1|superseded\n2|superseded\n3|deployed' run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
}

@test "check 1 reads the labels of the release Secrets and never their data" {
  run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  grep -q "get secret -l owner=helm,name=rel -o jsonpath=.*labels.version.*labels.status" "${STUB_LOG}"
  run grep -E "get secret.* -o (yaml|json|go-template|custom-columns)( |$)|\.data" "${STUB_LOG}"
  [ "${status}" -eq 1 ]
}

@test "check 1 fails on a revision label that is not a number" {
  STUB_REVISIONS=$'x|deployed' run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"ERROR:"* ]]
}

# ---- check 3: crash loops and Ready ----

@test "check 3 fails at once on a container in CrashLoopBackOff, naming the Pod, the container and the restarts" {
  fake_sleep
  STUB_PODS=$'p1|Running|\np2|Running||False||app:CrashLoopBackOff:7' run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"ERROR:"*"p2"*"app"*"CrashLoopBackOff"*"7"* ]]
  [ "$(one_second_sleeps)" -eq 0 ]
}

@test "check 3 fails on an init container in CrashLoopBackOff" {
  STUB_PODS=$'p1|Pending||False|migrate:CrashLoopBackOff:3|' run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"p1"*"migrate"*"CrashLoopBackOff"*"3"* ]]
}

@test "check 3 does not take another waiting reason for a crash loop, and a Running Pod with one is not Ready" {
  fake_sleep
  STUB_PODS=$'p1|Running||False||app:ContainerCreating:0' READY_WAIT_SECONDS=0 run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"not Ready"*"p1"* ]]
}

@test "check 3 fails on a Running Pod that is not Ready and names it, without waiting when READY_WAIT_SECONDS=0" {
  fake_sleep
  STUB_PODS=$'p1|Running|\np2|Running||False' READY_WAIT_SECONDS=0 run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"ERROR:"*"not Ready"*"p2"* ]]
  [[ "${output}" == *"(not Ready: p2;"* ]]
  [ "$(one_second_sleeps)" -eq 0 ]
}

@test "check 3 treats a Pod without a Ready condition as not Ready" {
  STUB_PODS=$'p1|Running||' READY_WAIT_SECONDS=0 run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"not Ready"*"p1"* ]]
}

@test "check 3 waits for Ready and passes when the Pods become Ready" {
  STUB_READY_AFTER=2 READY_WAIT_SECONDS=10 run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ "$(cat "${STUB_COUNT}")" -eq 3 ]
}

@test "check 3 gives up after READY_WAIT_SECONDS of real time and names the Pods that are not Ready" {
  start="$(date +%s)"
  STUB_PODS=$'p1|Running|\np2|Running||False' READY_WAIT_SECONDS=2 run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [ "$(($(date +%s) - start))" -ge 2 ]
  [[ "${output}" == *"not all pods are Ready after 2s (not Ready: p2;"* ]]
}

@test "the wait counts real time, not the sleeps: a sleep that returns at once does not shorten it" {
  fake_sleep
  start="$(date +%s)"
  STUB_PODS=$'p1|Running||False' READY_WAIT_SECONDS=2 run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [ "$(($(date +%s) - start))" -ge 2 ]
}

@test "READY_WAIT_SECONDS defaults to 60: the usage names it, and a run waits longer than a few seconds" {
  run bash "${SCRIPT}" --help
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"READY_WAIT_SECONDS (60)"* ]]
  unset READY_WAIT_SECONDS
  STUB_PODS=$'p1|Running||False' run timeout 3 bash "${SCRIPT}"
  [ "${status}" -eq 124 ]
}

@test "READY_WAIT_SECONDS=08 is 8, not an octal error; junk, a sign and an empty value are usage errors" {
  READY_WAIT_SECONDS=08 run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  for v in x -1 1.5 ""; do
    READY_WAIT_SECONDS="${v}" run bash "${SCRIPT}"
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"READY_WAIT_SECONDS"* ]]
  done
}

@test "check 3 stops waiting at once when a Pod turns into a crash loop" {
  fake_sleep
  STUB_PODS=$'p1|Running||False||app:CrashLoopBackOff:2' READY_WAIT_SECONDS=30 run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [ "$(one_second_sleeps)" -eq 0 ]
}

@test "check 3 needs no Ready from a Pod that succeeded" {
  STUB_PODS=$'p1|Running|\nmig|Succeeded||False' READY_WAIT_SECONDS=0 run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
}

@test "check 3 ignores a draining Pod that is not Ready" {
  STUB_PODS=$'p1|Running|\nold|Running|2026-01-01T00:00:00Z|False' READY_WAIT_SECONDS=0 run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
}

# ---- check 5: every Pod, no proxy ----

@test "check 5 asks every live Pod of a component, one after the other, and prints the component once" {
  STUB_PODS="${TWO_BACKENDS}" STUB_PODNAMES_BACKEND=$'pod-backend-1|\npod-backend-2|\nold|2026-01-01T00:00:00Z' run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ "$(grep -c "^backend health: OK$" <<<"${output}")" -eq 1 ]
  [ "$(grep -c "^frontend health: OK$" <<<"${output}")" -eq 1 ]
  grep -q "port-forward pod/pod-backend-1 :8000" "${STUB_LOG}"
  grep -q "port-forward pod/pod-backend-2 :8000" "${STUB_LOG}"
  run grep -q "port-forward pod/old" "${STUB_LOG}"
  [ "${status}" -ne 0 ]
}

@test "check 5 fails when the second Pod answers 500 and names that Pod" {
  STUB_PODS="${TWO_BACKENDS}" STUB_PODNAMES_BACKEND=$'pod-backend-1|\npod-backend-2|' STUB_HTTP_500="pod-backend-2" run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"ERROR: backend health failed"*"pod-backend-2"* ]]
  [[ "${output}" != *"backend health: OK"* ]]
}

@test "check 5 fails when the first Pod answers 500 and does not ask the second" {
  STUB_PODS="${TWO_BACKENDS}" STUB_PODNAMES_BACKEND=$'pod-backend-1|\npod-backend-2|' STUB_HTTP_500="pod-backend-1" run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"pod-backend-1"* ]]
}

@test "check 5 skips a Pod that is gone when the API says so, if another Pod answered" {
  STUB_PODS="${TWO_BACKENDS}" STUB_PODNAMES_BACKEND=$'pod-backend-1|\npod-backend-2|' STUB_HTTP_DOWN="pod-backend-2" STUB_GONE="pod-backend-2" run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"pod-backend-2"*"gone"* ]]
  [[ "${output}" == *"backend health: OK"* ]]
}

@test "check 5 skips a Pod that is being deleted when the API says so" {
  STUB_PODS="${TWO_BACKENDS}" STUB_PODNAMES_BACKEND=$'pod-backend-1|\npod-backend-2|' STUB_HTTP_DOWN="pod-backend-1" STUB_DELETING="pod-backend-1" run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
}

@test "check 5 fails when every Pod of a component went away: at least one must have answered" {
  STUB_PODS="${TWO_BACKENDS}" STUB_PODNAMES_BACKEND=$'pod-backend-1|\npod-backend-2|' STUB_HTTP_DOWN="pod-backend-1 pod-backend-2" STUB_GONE="pod-backend-1 pod-backend-2" run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"ERROR:"*"backend"*"answered"* ]]
}

@test "check 5 fails on a Pod that does not answer and still exists" {
  STUB_PODS="${TWO_BACKENDS}" STUB_PODNAMES_BACKEND=$'pod-backend-1|\npod-backend-2|' STUB_HTTP_DOWN="pod-backend-2" run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"pod-backend-2"* ]]
}

@test "check 5 asks curl to ignore every proxy" {
  run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  grep -q "^curl .*--noproxy [*] --max-time 5 " "${STUB_LOG}"
}

@test "check 5 asks only the components of the list that have a health route, and says which were not asked" {
  COMPONENTS="backend web-ui" WEB_UI_IMAGE_DIGEST="${D_OTHER}" STUB_IMAGES_WEB_UI="p1||registry/img@${D_OTHER} " run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"not asked"*"web-ui"*"frontend"* ]]
  run grep -q "port-forward pod/pod-frontend" "${STUB_LOG}"
  [ "${status}" -ne 0 ]
}

@test "--components backend asks the backend only" {
  run bash "${SCRIPT}" --components backend
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"not asked"*"frontend"* ]]
  grep -q "port-forward pod/pod-backend" "${STUB_LOG}"
  run grep -q "port-forward pod/pod-frontend" "${STUB_LOG}"
  [ "${status}" -ne 0 ]
}

@test "a release whose manifest has no frontend is checked on the backend alone, with no COMPONENTS and no FRONTEND_KIND" {
  unset FRONTEND_IMAGE_DIGEST STUB_IMAGES_FRONTEND COMPONENTS FRONTEND_KIND
  STUB_NO_FRONTEND=1 run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"all checks passed"* ]]
  grep -q "port-forward pod/pod-backend" "${STUB_LOG}"
  run grep -q "component=frontend" "${STUB_LOG}"
  [ "${status}" -ne 0 ]
}

@test "a release whose manifest has a frontend is still checked on both components" {
  unset COMPONENTS FRONTEND_KIND
  run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  grep -q "port-forward pod/pod-backend" "${STUB_LOG}"
  grep -q "port-forward pod/pod-frontend" "${STUB_LOG}"
  unset FRONTEND_IMAGE_DIGEST
  run bash "${SCRIPT}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"FRONTEND_IMAGE_DIGEST is required"* ]]
}

@test "FRONTEND_KIND=none gives the backend alone without asking the manifest" {
  unset FRONTEND_IMAGE_DIGEST STUB_IMAGES_FRONTEND COMPONENTS
  FRONTEND_KIND=none run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  run grep -q "component=frontend" "${STUB_LOG}"
  [ "${status}" -ne 0 ]
}

# ---- inputs ----

@test "COMPONENTS of blanks only is a usage error" {
  COMPONENTS="  " run bash "${SCRIPT}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"COMPONENTS"* ]]
}

@test "a component must be a lower-case DNS label" {
  for c in Back_end -x x- "a.b" 'a/b'; do
    COMPONENTS="backend ${c}" run bash "${SCRIPT}"
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"component"* ]]
  done
}

@test "COMPONENTS is split on blanks only: a pattern is never expanded against the files here" {
  mkdir "${BATS_TEST_TMPDIR}/here"
  cd "${BATS_TEST_TMPDIR}/here"
  : >backend
  : >frontend
  COMPONENTS='*' run bash "${SCRIPT}"
  [ "${status}" -eq 2 ]
}

@test "BACKEND_PORT and FRONTEND_PORT are numbers from 1 to 65535" {
  for v in 0 65536 abc -1 "8 0" 999999999999999999999; do
    BACKEND_PORT="${v}" run bash "${SCRIPT}"
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"BACKEND_PORT"* ]]
    FRONTEND_PORT="${v}" run bash "${SCRIPT}"
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"FRONTEND_PORT"* ]]
  done
  BACKEND_PORT=65535 FRONTEND_PORT=1 run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  grep -q "port-forward pod/pod-backend :65535" "${STUB_LOG}"
}

@test "API_VERSION is v and a number, with an optional suffix" {
  for v in "../v1" "v" "1" "v1/x" "V1" "v1 x" "v1?x"; do
    API_VERSION="${v}" run bash "${SCRIPT}"
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"API_VERSION"* ]]
  done
  API_VERSION=v2beta1 run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  grep -q "http://127.0.0.1:41000/api/v2beta1/health" "${STUB_LOG}"
}

@test "an option without a value, or with an empty one, is a usage error (2)" {
  for opt in --release --namespace --name --components; do
    run bash "${SCRIPT}" "${opt}"
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"${opt}"* ]]
    run bash "${SCRIPT}" "${opt}" ""
    [ "${status}" -eq 2 ]
  done
}

@test "a usage error prints the usage after the message; --help prints it and exits 0" {
  run --separate-stderr bash "${SCRIPT}" --bogus
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"unknown argument: --bogus"* ]]
  [[ "${stderr}" == *"Usage:"* ]]
  [ -z "${output}" ]
  for h in -h --help; do
    run --separate-stderr bash "${SCRIPT}" "${h}"
    [ "${status}" -eq 0 ]
    [[ "${output}" == *"Usage:"*"--release"* ]]
    [ -z "${stderr}" ]
  done
}

@test "a missing tool is exit 127 and one line names all the missing tools" {
  mkdir -p "${BATS_TEST_TMPDIR}/tools"
  for t in bash env awk sed sort mktemp dirname cat date grep rm id kill sleep tr head tail printf; do
    [ ! -e "/usr/bin/${t}" ] || ln -sf "/usr/bin/${t}" "${BATS_TEST_TMPDIR}/tools/${t}"
  done
  cp "${BATS_TEST_TMPDIR}/bin/curl" "${BATS_TEST_TMPDIR}/tools/"
  PATH="${BATS_TEST_TMPDIR}/tools" run -127 bash "${SCRIPT}"
  [[ "${output}" == *"missing tool"*"kubectl"*"helm"* ]]
}

@test "short kubectl calls carry the request limit, the port-forward never does" {
  run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  run grep -E ' get (secret|pods?) ' "${STUB_LOG}"
  [[ "${output}" == *"--request-timeout=30s"* ]]
  run grep -E ' get (secret|pods?) ' "${STUB_LOG}"
  run grep -v -- '--request-timeout=30s' <<<"${output}"
  [ "${status}" -eq 1 ]
  run grep -E 'port-forward.*request-timeout|request-timeout.*port-forward' "${STUB_LOG}"
  [ "${status}" -eq 1 ]
  DEPLOY_REQUEST_TIMEOUT_SECONDS=7 run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  grep -q -- "--request-timeout=7s get secret" "${STUB_LOG}"
}

@test "DEPLOY_REQUEST_TIMEOUT_SECONDS must be a positive whole number" {
  for v in 0 x -3 05 ""; do
    DEPLOY_REQUEST_TIMEOUT_SECONDS="${v}" run bash "${SCRIPT}"
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"DEPLOY_REQUEST_TIMEOUT_SECONDS"* ]]
  done
}

@test "what deploy-env.sh passes (RELEASE, NAMESPACE, COMPONENTS of ids, --name) is accepted" {
  COMPONENTS="backend frontend" run bash "${SCRIPT}" --name svc
  [ "${status}" -eq 0 ]
  COMPONENTS="" run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
}

# ---- signals and the library ----

@test "INT and TERM during a health check end the run with 130 and 143 and remove the port-forward and its folder" {
  tmp="${BATS_TEST_TMPDIR}/tmp"
  hang="${BATS_TEST_TMPDIR}/curl-started-2"
  mkdir -p "${tmp}"
  for pair in INT:130 TERM:143; do
    sig="${pair%%:*}" want="${pair##*:}"
    : >"${STUB_PORTS}"
    rm -f "${hang}"
    TMPDIR="${tmp}" STUB_CURL_HANG="${hang}" env --default-signal=INT bash "${SCRIPT}" >"${BATS_TEST_TMPDIR}/out" 2>&1 &
    pid=$!
    for _ in $(seq 1 100); do
      [ -e "${hang}" ] && break
      sleep 0.05
    done
    [ -e "${hang}" ]
    kill "-${sig}" "${pid}"
    rc=0
    wait "${pid}" || rc=$?
    [ "${rc}" -eq "${want}" ]
    read -r _ _ pf <"${STUB_PORTS}"
    ends_soon "${pf}"
    [ -z "$(ls -A "${tmp}")" ]
  done
}

# ---- fix round 1 ----

@test "COMPONENTS on several lines or with tabs: every component is checked" {
  local web="p1||registry/img@${D_BACKEND} "
  WEB_UI_IMAGE_DIGEST="${D_OTHER}" STUB_IMAGES_WEB_UI="${web}" COMPONENTS=$'backend\nweb-ui' run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"web-ui pod p1 digest mismatch"* ]]
  WEB_UI_IMAGE_DIGEST="${D_OTHER}" STUB_IMAGES_WEB_UI="${web}" COMPONENTS=$'backend\tweb-ui' run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"web-ui pod p1 digest mismatch"* ]]
  COMPONENTS=$'backend\n\n  frontend\n' run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
}

@test "checks 4 and 5 judge the Pods check 3 saw Ready; a Pod that appears later is named once and not judged" {
  STUB_IMAGES_BACKEND=$'p1||registry/img@'"${D_BACKEND}"$' \nlate-1||registry/img@'"${D_OTHER}"' ' \
    STUB_PODNAMES_BACKEND=$'pod-backend|\nlate-1|' STUB_HTTP_500="late-1" run --separate-stderr bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ "$(grep -v "^::" <<<"${stderr}" | grep -c "late-1")" -eq 1 ] # not the Actions annotation of the same line
  [[ "${stderr}" == *"late-1"*"not judged"* ]]
  run grep -q "port-forward pod/late-1" "${STUB_LOG}"
  [ "${status}" -ne 0 ]
}

@test "a component with only late Pods has no Pod to judge: checks 4 and 5 fail" {
  STUB_IMAGES_FRONTEND="late-1||registry/img@${D_FRONTEND} " run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"no frontend pods found"* ]]
  STUB_PODNAMES_FRONTEND="late-1|" run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"no frontend pod to check"* ]]
}

@test "a Ready Pod of check 3 that is gone from the list of check 4 is skipped" {
  STUB_PODS=$'p1|Running|\np2|Running|' STUB_IMAGES_BACKEND="p1||registry/img@${D_BACKEND} " run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
}

@test "a Failed Pod the cluster removed does not count (one warning names it); any other Failed Pod fails" {
  local reason
  for reason in Evicted Terminated NodeShutdown NodeLost NodeAffinity Preempting Shutdown; do
    STUB_PODS="$(printf 'p1|Running|\np9|Failed|||||%s' "${reason}")" run --separate-stderr bash "${SCRIPT}"
    [ "${status}" -eq 0 ] || {
      echo "failed for ${reason}" >&2
      false
    }
    [ "$(grep -v "^::" <<<"${stderr}" | grep -c "p9")" -eq 1 ]
  done
  STUB_PODS=$'p1|Running|\np9|Failed|||||Error' run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"p9 is Failed"*"Error"* ]]
  STUB_PODS=$'p1|Running|\np9|Failed' run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
}

@test "a Succeeded Pod does not count" {
  STUB_ONLY_PODS=1 STUB_PODS=$'mig|Succeeded|' run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"none found"* ]]
}

@test "a Pending Pod is waited for, and when it never starts the run fails with the reason of its container" {
  start="$(date +%s)"
  STUB_PODS=$'p1|Running|\np3|Pending||False||app:ImagePullBackOff:0' READY_WAIT_SECONDS=2 run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [ "$(($(date +%s) - start))" -ge 2 ]
  [[ "${output}" == *"p3 is Pending"*"ImagePullBackOff"* ]]
}

@test "a Pod of an unknown phase is not ready yet: it is waited for" {
  STUB_PODS=$'p1|Running|\np3|Unknown|' READY_WAIT_SECONDS=1 run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"p3 is Unknown"* ]]
}

@test "a Pod that is Pending only for want of a node is a warning when its component has a Ready Pod" {
  STUB_PODS=$'p1|Running||True|||||backend\np3|Pending||False||||False|backend' READY_WAIT_SECONDS=1 run --separate-stderr bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"p3"* ]]
  STUB_PODS=$'p1|Running||True|||||backend\np3|Pending||False||||False|frontend' READY_WAIT_SECONDS=1 run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"p3 is Pending"* ]]
}

@test "a Pending Pod that is scheduled but cannot start fails, also when its component has a Ready Pod" {
  STUB_PODS=$'p1|Running||True|||||backend\np3|Pending||False||app:ImagePullBackOff:0||True|backend' READY_WAIT_SECONDS=1 run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"ImagePullBackOff"* ]]
}

@test "a Pod that is healthy in the first list and in a crash loop in a later one fails the loop" {
  STUB_PODS=$'p1|Running||False' STUB_PODS_LATER=$'p1|Running||False||app:CrashLoopBackOff:3' STUB_LATER_AFTER=1 READY_WAIT_SECONDS=10 run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"p1"*"CrashLoopBackOff"*"3"* ]]
}

@test "check 2 ends with the question that got no answer when kubectl get job never answers" {
  start="$(date +%s)"
  STUB_JOB_HANG=1 DEPLOY_REQUEST_TIMEOUT_SECONDS=1 run timeout 20 bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [ "$(($(date +%s) - start))" -lt 15 ]
  [[ "${output}" == *"no answer to kubectl get job"* ]]
}

@test "check 2 ends with the question that got no answer when helm get manifest never answers" {
  start="$(date +%s)"
  STUB_HELM_HANG=1 DEPLOY_REQUEST_TIMEOUT_SECONDS=1 run timeout 20 bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [ "$(($(date +%s) - start))" -lt 15 ]
  [[ "${output}" == *"no answer to helm get manifest rel"* ]]
}

@test "the last line names the components that were asked no health route" {
  COMPONENTS="backend web-ui" WEB_UI_IMAGE_DIGEST="${D_OTHER}" STUB_IMAGES_WEB_UI="p1||registry/img@${D_OTHER} " run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ "${lines[-1]}" = "== Verification complete: all checks passed; no health route asked for: web-ui ==" ]
  run bash "${SCRIPT}"
  [ "${lines[-1]}" = "== Verification complete: all checks passed ==" ]
}

@test "a list without backend and frontend passes and says so on the last line" {
  COMPONENTS="worker" WORKER_IMAGE_DIGEST="${D_OTHER}" STUB_IMAGES_WORKER="p1||registry/img@${D_OTHER} " run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [[ "${lines[-1]}" == *"no health route asked for: worker"* ]]
}

@test "warnings go to stderr, the progress lines stay on stdout" {
  COMPONENTS="backend web-ui" WEB_UI_IMAGE_DIGEST="${D_OTHER}" STUB_IMAGES_WEB_UI="p1||registry/img@${D_OTHER} " run --separate-stderr bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"health not asked"* ]]
  [[ "${output}" != *"health not asked"* ]]
  [[ "${output}" == *"backend health: OK"* ]]
  STUB_PODS=$'p1|Running|\np9|Failed|||||Evicted' run --separate-stderr bash "${SCRIPT}"
  [[ "${stderr}" == *"p9"* ]]
  [[ "${output}" != *"p9"* ]]
}

# ---- fix round 2 ----

# A Pod of the backend that is still in its start, next to a Ready one: fields name|phase|deleting|Ready|inits|containers|reason|scheduled|component.
READY_B=$'p1|Running||True|||||backend'

@test "an extra Pod that has its node and is still starting is a warning while its component has a Ready Pod" {
  local pod
  for pod in \
    $'p3|Pending||False||app:ContainerCreating:0:false:false||True|backend' \
    $'p3|Pending||False||app::0:false:false||True|backend' \
    $'p3|Pending||False|init:PodInitializing:0|app:PodInitializing:0:false:false||True|backend' \
    $'p3|Pending||False|cloud-sql-proxy::0|app:PodInitializing:0:false:false||True|backend' \
    $'p3|Running||False||app::0:false:false||True|backend' \
    $'p3|Running||False||app::0:true:true sidecar::0:false:false||True|backend'; do
    STUB_PODS="${READY_B}"$'\n'"${pod}" READY_WAIT_SECONDS=1 run --separate-stderr bash "${SCRIPT}"
    [ "${status}" -eq 0 ] || {
      echo "failed for: ${pod}" >&2
      false
    }
    [[ "${stderr}" == *"p3"*"still starting"* ]]
  done
}

@test "a Pod that is not in its start still fails, with the reason it gives" {
  local pod
  for pod in \
    $'p3|Pending||False||app:ImagePullBackOff:0:false:false||True|backend' \
    $'p3|Pending||False||app:ErrImagePull:0:false:false||True|backend' \
    $'p3|Pending||False||app:CreateContainerConfigError:0:false:false||True|backend' \
    $'p3|Running||False||app:CrashLoopBackOff:2:false:false||True|backend' \
    $'p3|Running||False||app::1:false:false||True|backend' \
    $'p3|Running||False||app::0:false:true||True|backend' \
    $'p3|Running||False||app::0||True|backend' \
    $'p3|Running||False|init::2|app::0:false:false||True|backend' \
    $'p3|Pending||False|cloud-sql-proxy::1|app:PodInitializing:0:false:false||True|backend' \
    $'p3|Pending||False||app:ContainerCreating:0:false:false side::1:false:false||True|backend' \
    $'p3|Pending||False||app:ContainerCreating:0:false:false init:ImagePullBackOff:0:false:false||True|backend'; do
    STUB_PODS="${READY_B}"$'\n'"${pod}" READY_WAIT_SECONDS=1 run bash "${SCRIPT}"
    [ "${status}" -eq 1 ] || {
      echo "passed for: ${pod}" >&2
      false
    }
  done
}

@test "a Pod that is still starting fails when its component has no Ready Pod" {
  STUB_PODS=$'p3|Pending||False||app:ContainerCreating:0:false:false||True|backend' READY_WAIT_SECONDS=1 run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  STUB_PODS="${READY_B}"$'\np3|Running||False||app::0:false:false||True|frontend' READY_WAIT_SECONDS=1 run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
}

@test "Pods the checks leave out (evicted, Succeeded, without a node, still starting) are not judged in checks 4 and 5" {
  local pod
  for pod in \
    $'p9|Failed|||||Evicted' \
    $'p9|Succeeded|' \
    $'p9|Pending||False||||False|backend' \
    $'p9|Running||False||app::0:false:false||True|backend'; do
    STUB_ONLY_PODS=1 STUB_PODS="${READY_B}"$'\n'"${pod}" READY_WAIT_SECONDS=1 \
      STUB_IMAGES_BACKEND=$'p1||registry/img@'"${D_BACKEND}"$' \np9||registry/img@'"${D_OTHER}"' ' \
      STUB_PODNAMES_BACKEND=$'p1|\np9|' STUB_HTTP_500="p9" run --separate-stderr bash "${SCRIPT}" --components backend
    [ "${status}" -eq 0 ] || {
      echo "failed for: ${pod}: ${output} ${stderr}" >&2
      false
    }
    run grep -q "port-forward pod/p9" "${STUB_LOG}"
    [ "${status}" -ne 0 ]
    [[ "${stderr}" != *"appeared after check 3"* ]]
  done
}

@test "a Failed Pod the kubelet refused (OutOf..., UnexpectedAdmissionError) does not count" {
  local reason
  for reason in OutOfcpu OutOfmemory OutOfpods OutOfephemeral-storage UnexpectedAdmissionError; do
    STUB_PODS="$(printf 'p1|Running|\np9|Failed|||||%s' "${reason}")" run --separate-stderr bash "${SCRIPT}"
    [ "${status}" -eq 0 ] || {
      echo "failed for ${reason}" >&2
      false
    }
    [ "$(grep -v "^::" <<<"${stderr}" | grep -c "p9")" -eq 1 ]
  done
  STUB_PODS=$'p1|Running|\np9|Failed|||||OutOfTune2' run bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  STUB_PODS=$'p1|Running|\np9|Failed|||||Outofcpu' run bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
}
