#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# secret-sentinels.bats — scripts/secrets.sh, scripts/k8s-bootstrap.sh, scripts/ci/deploy-env.sh,
# scripts/ci/nested-actions-check.sh and scripts/github-settings.sh: every secret source holds a SENTINEL-<name>-...
# value, and no output, file or argument list of a stand-in tool shows it. A failure names the source.
#
# A value may be where the script needs it: in a header file (mode 600, gone afterwards) or in a file made for
# --from-file. Each test also proves the stand-in saw the value (evidence files in $EVID), so a script that never
# read it cannot pass. The stand-ins log their arguments to $STUB_LOG; their stdin goes to $STDIN_DIR.
# -----------------------------------------------------------------------------

# shellcheck disable=SC2016,SC2046,SC2030,SC2031 # run and the helpers share $output and $stderr; stub bodies are single-quoted on purpose; values are words without spaces
bats_require_minimum_version 1.5.0

load lib/stubs

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  stubs_init
  stub_id_nonroot
  SANDBOX="${BATS_TEST_TMPDIR}/sandbox" # everything a script may write: TMPDIR, work, backup and GitHub files
  EVID="${BATS_TEST_TMPDIR}/evidence"   # what the stand-ins saw (it holds the sentinels on purpose)
  SRC="${BATS_TEST_TMPDIR}/src"         # the secret sources (env files)
  STDIN_DIR="${BATS_TEST_TMPDIR}/stdin"
  mkdir -p "${SANDBOX}/tmp" "${SANDBOX}/work" "${EVID}" "${SRC}" "${STDIN_DIR}"
  export SANDBOX EVID STDIN_DIR TMPDIR="${SANDBOX}/tmp" NO_COLOR=1 LIB_TS=0
  export GITHUB_STEP_SUMMARY="${SANDBOX}/summary.md" GITHUB_OUTPUT="${SANDBOX}/output" GITHUB_ENV="${SANDBOX}/env"
  : >"${GITHUB_STEP_SUMMARY}"
  : >"${GITHUB_OUTPUT}"
  : >"${GITHUB_ENV}"
  export HOME="${BATS_TEST_TMPDIR}/home"
  mkdir -p "${HOME}"
  unset DRY_RUN LIB_ASSUME_YES STUB_UID LIB_VERBOSE
}

# sentinel NAME: the made-up value of a source.
sentinel() { printf 'SENTINEL-%s-9c1e' "$1"; }

# forms VALUE: the plain value and its base64 text (Kubernetes Secrets carry base64), one per line. The base64 text
# is cut to the part that does not depend on what comes before or after the value: it is made at each of the three
# alignments inside a base64 stream, without the first group when the value is shifted, and without the last group.
forms() {
  local v="$1" p pad
  printf '%s\n' "${v}"
  for p in 0 1 2; do
    pad="$(printf 'A%.0s' $(seq 1 "${p}"))"
    [[ "${p}" -eq 0 ]] && pad=""
    printf '%s' "${pad}${v}" | base64 -w0 | { if [[ "${p}" -eq 0 ]]; then cat; else cut -c5-; fi; } | sed 's/.\{4\}$//'
    echo
  done
}

# leaks VALUE...: print every place a value shows, plain or as base64 (stdout, stderr, a file under the sandbox, stdin
# of a stand-in); status 1 when there is one. leaks_argv does the same for the arguments of every stand-in.
# leaks reads $output and $stderr of the last `run`: call it before any other `run`.
# The stdin of kubectl create and patch (secrets.sh) holds base64 on purpose: that stand-in keeps it in $EVID, which is not searched.
leaks() {
  local v f hit=0
  [[ $# -gt 0 ]] || {
    echo "leaks: no value to search for" >&2; return 2
  }
  for v in "$@"; do
    while IFS= read -r f; do
      [[ -n "${f}" ]] || continue
      if [[ "${output}" == *"${f}"* ]]; then
        echo "LEAK ${v} in stdout" >&2
        hit=1
      fi
      if [[ "${stderr:-}" == *"${f}"* ]]; then
        echo "LEAK ${v} in stderr" >&2
        hit=1
      fi
      if grep -rlF -e "${f}" "${SANDBOX}" | grep -q .; then
        echo "LEAK ${v} in a file under the sandbox (log, work, GitHub files)" >&2
        hit=1
      fi
      if grep -rlF -e "${f}" "${STDIN_DIR}" | grep -q .; then
        echo "LEAK ${v} on the stdin of a stand-in" >&2
        hit=1
      fi
    done < <(forms "${v}")
  done
  return "${hit}"
}
leaks_argv() {
  local v f hit=0
  [[ $# -gt 0 ]] || {
    echo "leaks_argv: no value to search for" >&2; return 2
  }
  for v in "$@"; do
    while IFS= read -r f; do
      [[ -n "${f}" ]] || continue
      if grep -qF -e "${f}" "${STUB_LOG}"; then
        echo "LEAK ${v} in the argv of a stand-in" >&2
        hit=1
      fi
    done < <(forms "${v}")
  done
  return "${hit}"
}

# saw FILE VALUE: the stand-in recorded the value in its evidence file.
saw() { grep -qF -e "$2" "${EVID}/$1"; }

@test "the search finds a value in stdout, stderr, a sandbox file, a stdin file and an argv log" {
  v="$(sentinel X)"
  output="a ${v}" stderr="" run ! leaks "${v}"
  output="" stderr="a ${v}" run ! leaks "${v}"
  output="" stderr=""
  echo "${v}" >"${SANDBOX}/work/f.log"
  run ! leaks "${v}"
  rm "${SANDBOX}/work/f.log"
  echo "${v}" >"${STDIN_DIR}/1"
  run ! leaks "${v}"
  rm "${STDIN_DIR}/1"
  output="" stderr=""
  leaks "${v}"
  echo "kubectl --x=${v}" >>"${STUB_LOG}"
  run ! leaks_argv "${v}"
}

@test "the search finds the base64 form of a value, at any alignment, in stdout, a file and an argv log" {
  v="$(sentinel X)"
  for p in "" "a" "ab"; do
    b="$(printf '%s' "${p}${v} tail" | base64 -w0)"
    output="x ${b}" stderr="" run ! leaks "${v}"
    output="" stderr=""
    echo "${b}" >"${SANDBOX}/work/f.log"
    run ! leaks "${v}"
    rm "${SANDBOX}/work/f.log"
    : >"${STUB_LOG}"
    echo "kubectl --x=${b}" >>"${STUB_LOG}"
    run ! leaks_argv "${v}"
  done
}

# ---------------------------------------------------------------------------------------------------------------
# scripts/secrets.sh: the .env file (-f, or .env in the repository root) and --key pairs
# What holds: kubectl's arguments never hold a value. The script looks at the Secret (get secret), then sends one
# JSON document with base64 values on the stdin of create (Secret missing) or patch (Secret there). A dry run only
# looks. A `--key` without `=` is refused and its text is not printed.
# ---------------------------------------------------------------------------------------------------------------

secrets_init() {
  SCRIPT="${REPO_ROOT}/scripts/secrets.sh"
  SECRET_KEYS="DB_PASSWORD API_TOKEN SIGNING_KEY"
  # DRY_RUN=false: a real update dies on an unset DRY_RUN today (a known bug, pinned in secrets.bats).
  export DRY_RUN=false DEPLOY_RELEASE=demo LIB_SERVICES_YAML="${SRC}/services.yaml"
  printf 'namespace: fx-app\nservices: []\n' >"${LIB_SERVICES_YAML}"
  ENVF="${SRC}/secrets.env"
  {
    printf '# secrets\n'
    for k in ${SECRET_KEYS}; do printf '%s=%s\n' "${k}" "$(sentinel "${k}")"; done
  } >"${ENVF}"
  # kubectl: one line per call in kubectl.seen. "get secret" says NotFound, or prints STUB_SECRET_JSON. create and
  # patch keep their stdin in kubectl.stdin (not searched); with STUB_KUBECTL_FAILS they fail and echo that stdin,
  # as a real API error can. Any other call exits 99.
  stub kubectl '
[[ "$*" != "config current-context" ]] || { echo fx-context; exit 0; }
echo "$*" >> "$EVID/kubectl.seen"
case " $* " in
  *" get secret "*)
    [[ -z "${STUB_SECRET_JSON:-}" ]] || { printf "%s" "$STUB_SECRET_JSON"; exit 0; }
    echo "Error from server (NotFound): secrets \"fx\" not found" >&2; exit 1 ;;
  *" create "*|*" patch "*)
    doc="$(cat)"; printf "%s\n" "$doc" >> "$EVID/kubectl.stdin"
    [[ -z "${STUB_KUBECTL_FAILS:-}" ]] || { echo "Error: forbidden: $doc" >&2; exit 1; } ;;
  *) echo "unexpected kubectl call: $*" >&2; exit 99 ;;
esac'
}

secret_values() {
  local k
  for k in ${SECRET_KEYS}; do
    sentinel "${k}"
    echo
  done
}

secrets_proof_dry() { # every key was read: the masked line names it
  local k
  for k in ${SECRET_KEYS}; do [[ "${output}" == *"${k} -> ****"* ]]; done
  [[ "${output}" != *"SE****"* ]]
}

# sent_is KEY VALUE...: the one document on kubectl's stdin has exactly these keys, each the base64 of its value.
sent_is() {
  [ "$(wc -l <"${EVID}/kubectl.stdin")" -eq 1 ]
  python3 -I -c '
import base64, json, sys
data = json.load(open(sys.argv[1]))["data"]
want = dict(zip(sys.argv[2::2], sys.argv[3::2]))
assert set(data) == set(want), (sorted(data), sorted(want))
for k, v in want.items():
    assert base64.b64decode(data[k]).decode() == v, k
' "${EVID}/kubectl.stdin" "$@"
}

# every key of SECRET_KEYS with its sentinel, for sent_is
sent_all() {
  local k
  for k in ${SECRET_KEYS}; do printf '%s\n%s\n' "${k}" "$(sentinel "${k}")"; done
}

@test "secrets.sh update -f, the Secret does not exist: created from stdin, no value in the output, a file or an argument" {
  secrets_init
  run --separate-stderr bash "${SCRIPT}" update -n ns1 -f "${ENVF}"
  [ "${status}" -eq 0 ]
  [ "$(grep -c '^create ' "${EVID}/kubectl.seen")" -eq 1 ]
  mapfile -t kv < <(sent_all)
  sent_is "${kv[@]}"
  leaks $(secret_values)
  leaks_argv $(secret_values)
  run ! grep -qE '^(patch|apply|delete) ' "${EVID}/kubectl.seen"
}

@test "secrets.sh update -f, the Secret exists with another key: patched from stdin, the other key stays unseen" {
  secrets_init
  old="$(sentinel OLD_KEEP)"
  json="{\"metadata\":{\"name\":\"fx\"},\"data\":{\"OLD_KEEP\":\"$(printf '%s' "${old}" | base64 -w0)\"}}"
  STUB_SECRET_JSON="${json}" run --separate-stderr bash "${SCRIPT}" update -n ns1 -f "${ENVF}"
  [ "${status}" -eq 0 ]
  [ "$(grep -c '^patch ' "${EVID}/kubectl.seen")" -eq 1 ]
  mapfile -t kv < <(sent_all)
  sent_is "${kv[@]}"
  leaks $(secret_values) "${old}"
  leaks_argv $(secret_values) "${old}"
  run ! grep -qE '^(create|apply|delete) ' "${EVID}/kubectl.seen"
}

@test "secrets.sh update -f --dry-run (and LIB_VERBOSE): only the two reads, nothing on stdin, no value anywhere" {
  secrets_init
  LIB_VERBOSE=true run --separate-stderr bash "${SCRIPT}" update -n ns1 -f "${ENVF}" --dry-run
  [ "${status}" -eq 0 ]
  secrets_proof_dry
  # the Secret, and, as it is missing, the names of the Secrets the Deployments read
  [ "$(wc -l <"${EVID}/kubectl.seen")" -eq 2 ]
  grep -q '^-n ns1 get secret ' "${EVID}/kubectl.seen"
  grep -q '^-n ns1 get deployments ' "${EVID}/kubectl.seen"
  [ ! -e "${EVID}/kubectl.stdin" ]
  leaks $(secret_values)
  leaks_argv $(secret_values)
}

@test "secrets.sh update --key --dry-run: no value anywhere" {
  secrets_init
  run --separate-stderr bash "${SCRIPT}" update -n ns1 --dry-run \
    --key "DB_PASSWORD=$(sentinel DB_PASSWORD)" --key "API_TOKEN=$(sentinel API_TOKEN)" --key "SIGNING_KEY=$(sentinel SIGNING_KEY)"
  [ "${status}" -eq 0 ]
  secrets_proof_dry
  [ ! -e "${EVID}/kubectl.stdin" ]
  leaks $(secret_values)
  leaks_argv $(secret_values)
}

@test "secrets.sh update --key: created from stdin, no value in the output, a file or an argument" {
  secrets_init
  run --separate-stderr bash "${SCRIPT}" update -n ns1 --key "DB_PASSWORD=$(sentinel DB_PASSWORD)"
  [ "${status}" -eq 0 ]
  [ "$(grep -c '^create ' "${EVID}/kubectl.seen")" -eq 1 ]
  sent_is DB_PASSWORD "$(sentinel DB_PASSWORD)"
  leaks "$(sentinel DB_PASSWORD)"
  leaks_argv "$(sentinel DB_PASSWORD)"
}

@test "secrets.sh update --key without '=': refused, the text is not printed" {
  secrets_init
  run --separate-stderr bash "${SCRIPT}" update -n ns1 --key "$(sentinel X)"
  [ "${status}" -eq 2 ]
  [[ "${output}${stderr}" == *"--key #1 expects KEY=VALUE"* ]]
  [ ! -e "${EVID}/kubectl.seen" ]
  leaks "$(sentinel X)"
  leaks_argv "$(sentinel X)"
}

@test "secrets.sh with the .env of the repository root (a copy of the tree): no value in the output or a file" {
  secrets_init
  mkdir -p "${BATS_TEST_TMPDIR}/repo/scripts"
  cp "${SCRIPT}" "${BATS_TEST_TMPDIR}/repo/scripts/"
  cp -R "${REPO_ROOT}/scripts/lib" "${BATS_TEST_TMPDIR}/repo/scripts/"
  mkdir -p "${BATS_TEST_TMPDIR}/repo/charts/app"
  cp "${REPO_ROOT}/charts/app/Chart.yaml" "${BATS_TEST_TMPDIR}/repo/charts/app/"
  cp "${ENVF}" "${BATS_TEST_TMPDIR}/repo/.env"
  run --separate-stderr bash "${BATS_TEST_TMPDIR}/repo/scripts/secrets.sh" update -n ns1 --dry-run
  [ "${status}" -eq 0 ]
  secrets_proof_dry
  leaks $(secret_values)
  leaks_argv $(secret_values)
}

@test "secrets.sh when kubectl fails and echoes the document: the error is shown, no value is" {
  secrets_init
  STUB_KUBECTL_FAILS=1 run --separate-stderr bash "${SCRIPT}" update -n ns1 -f "${ENVF}"
  [ "${status}" -eq 1 ]
  [[ "${output}${stderr}" == *"failed to write secret"* ]]
  # the stand-in did receive the document and echo it
  sent_is $(sent_all)
  leaks $(secret_values)
  leaks_argv $(secret_values)
}

# ---------------------------------------------------------------------------------------------------------------
# scripts/k8s-bootstrap.sh --create-secrets: a password from /dev/urandom through od, then --from-file
# ---------------------------------------------------------------------------------------------------------------

# The made-up od prints one known hex value per call: the password, then the stats password (48 hex digits each).
PW_HEX=a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718
ST_HEX=f0e1d2c3b4a5968778695a4b3c2d1e0ff0e1d2c3b4a59687

bootstrap_init() {
  SCRIPT="${REPO_ROOT}/scripts/k8s-bootstrap.sh"
  printf '%s\n' '#!/usr/bin/env bash' 'echo "od $*" >> "$STUB_LOG"' \
    'n="$(cat "$EVID/od.count" 2>/dev/null || echo 0)"; echo $((n + 1)) > "$EVID/od.count"' \
    'if [[ "$n" -eq 0 ]]; then echo " a1 b2 c3 d4 e5 f6 07 18 29 3a 4b 5c 6d 7e 8f 90 a1 b2 c3 d4 e5 f6 07 18"; else echo " f0 e1 d2 c3 b4 a5 96 87 78 69 5a 4b 3c 2d 1e 0f f0 e1 d2 c3 b4 a5 96 87"; fi' >"${STUB_BIN}/od"
  chmod +x "${STUB_BIN}/od"
  # kubectl: nothing exists; create keeps each --from-file as evidence (mode and content) and may fail for the database namespace.
  stub kubectl '
case " $* " in
  *" create secret "*)
    for a in "$@"; do
      [[ "$a" == --from-file=* ]] || continue
      f="${a#*=}"; f="${f#*=}"
      echo "mode $(stat -c %a "$f") ${a%%=*}" >> "$EVID/kubectl.files"; cat "$f" >> "$EVID/kubectl.files"; echo >> "$EVID/kubectl.files"
    done
    [[ -z "${STUB_KUBECTL_DB_FAILS:-}" || "$*" != *-preview-db* ]] || { echo "Error: namespaces not found" >&2; exit 1 ;} ;;
esac'
}

@test "k8s-bootstrap.sh --create-secrets: no password in the output, a file or the arguments; the files are mode 600 and gone" {
  bootstrap_init
  run --separate-stderr bash "${SCRIPT}" preview --create-secrets
  [ "${status}" -eq 0 ]
  [[ "${output}" == "k8s-bootstrap: created "* ]]
  saw kubectl.files "${PW_HEX}"
  saw kubectl.files "${ST_HEX}"
  [ "$(grep -o '^mode [0-9]*' "${EVID}/kubectl.files" | sort -u)" = "mode 600" ]
  [ -z "$(find "${SANDBOX}/tmp" -mindepth 1)" ]
  leaks "${PW_HEX}" "${ST_HEX}"
  leaks_argv "${PW_HEX}" "${ST_HEX}"
}

@test "k8s-bootstrap.sh --create-secrets when the second create fails: no password anywhere, the files are gone" {
  bootstrap_init
  STUB_KUBECTL_DB_FAILS=1 run --separate-stderr bash "${SCRIPT}" preview --create-secrets
  [ "${status}" -eq 2 ]
  [[ "${stderr}${output}" == *"cannot create "* ]]
  saw kubectl.files "${PW_HEX}"
  [ -z "$(find "${SANDBOX}/tmp" -mindepth 1)" ]
  leaks "${PW_HEX}" "${ST_HEX}"
  leaks_argv "${PW_HEX}" "${ST_HEX}"
}

# ---------------------------------------------------------------------------------------------------------------
# scripts/ci/deploy-env.sh: CF_ACCESS_CLIENT_SECRET, written to a header file
# ---------------------------------------------------------------------------------------------------------------

deploy_init() {
  SCRIPT="${REPO_ROOT}/scripts/ci/deploy-env.sh"
  D="sha256:$(printf 'a%.0s' {1..64})"
  CF_SECRET="$(sentinel CF_ACCESS_CLIENT_SECRET)"
  local b="${STUB_BIN}"
  cat >"${b}/helm" <<'STUB'
#!/usr/bin/env bash
echo "helm $*" >> "$STUB_LOG"
case "$1" in
  history) [[ "$*" == *--max* ]] && exit 0; echo "$STUB_HISTORY" ;;
  upgrade | rollback) exit 0 ;;
  get) [[ "$2" == manifest ]] || { echo "stub helm: unexpected: $*" >&2; exit 99; } ;;
  template) for c in backend frontend; do
    printf -- '---\nkind: Deployment\nmetadata:\n  name: svc-%s\n  labels:\n    app.kubernetes.io/name: svc-chart\n    app.kubernetes.io/instance: %s\n    app.kubernetes.io/component: %s\nspec:\n  template:\n    spec:\n      containers:\n        - name: %s\n          image: ghcr.io/o/r/%s:t1\n' "$c" "$2" "$c" "$c" "$c"
  done
    # the backend Service: deploy-env.sh takes the object names from it
    printf -- '---\nkind: Service\nmetadata:\n  name: %s-backend\n  labels:\n    app.kubernetes.io/component: backend\n' "$2" ;;
  *) echo "stub helm: unexpected: $*" >&2; exit 99 ;;
esac
STUB
  cat >"${b}/kubectl" <<'STUB'
#!/usr/bin/env bash
echo "kubectl $*" >> "$STUB_LOG"
case "$*" in
  *port-forward*) exec sleep 30 ;;
esac
STUB
  # curl: the anonymous GHCR pull answers 200; a call with -H @FILE (the Access header file) records the file's
  # mode and lines as evidence, and fails when STUB_CURL_FAILS is set.
  cat >"${b}/curl" <<'STUB'
#!/usr/bin/env bash
echo "curl $*" >> "$STUB_LOG"
argv="$*" hdr=""
while (($#)); do [[ "$1" == -H && "$2" == @* ]] && hdr="${2#@}"; shift; done
if [[ -n "$hdr" ]]; then
  { echo "mode $(stat -c %a "$hdr")"; cat "$hdr"; } >> "$EVID/curl.hdr"
  [[ -z "${STUB_CURL_FAILS:-}" ]] || { echo "curl: (22) The requested URL returned error: 403" >&2; exit 22; }
fi
case "$argv" in
  *"https://ghcr.io/token?"*) echo '{"token":"anon"}' ;;
  *"https://ghcr.io/v2/"*) printf 200 ;;
esac
STUB
  cat >"${BATS_TEST_TMPDIR}/matrix.sh" <<'STUB'
#!/usr/bin/env bash
echo "matrix $*" >> "$STUB_LOG"
ids="${@: -1}"; out=""
for i in ${ids//,/ }; do out+="{\"id\":\"$i\",\"repository\":\"ghcr.io/o/r/$i\"},"; done
echo "{\"include\":[${out%,}]}"
STUB
  cat >"${BATS_TEST_TMPDIR}/verify.sh" <<'STUB'
#!/usr/bin/env bash
echo "verify $*" >> "$STUB_LOG"
STUB
  # smoke: the public run (with --header-file) records the file's mode and lines, and fails when STUB_SMOKE_FAILS is set.
  cat >"${BATS_TEST_TMPDIR}/smoke.sh" <<'STUB'
#!/usr/bin/env bash
echo "smoke $*" >> "$STUB_LOG"
while (($#)); do
  if [[ "$1" == --header-file ]]; then
    { echo "mode $(stat -c %a "$2")"; cat "$2"; } >> "$EVID/smoke.hdr"
    [[ -z "${STUB_SMOKE_FAILS:-}" ]] || { echo "smoke: HTTP 403 from the edge" >&2; exit 1; }
  fi
  shift
done
STUB
  chmod +x "${b}"/* "${BATS_TEST_TMPDIR}"/*.sh
  export MATRIX_CMD="${BATS_TEST_TMPDIR}/matrix.sh" VERIFY_SCRIPT="${BATS_TEST_TMPDIR}/verify.sh" SMOKE_SCRIPT="${BATS_TEST_TMPDIR}/smoke.sh"
  export WORK_DIR="${SANDBOX}/work" SMOKE_WAIT_TRIES=1 SMOKE_WAIT_SLEEP=0
  export SERVICE_NAME=svc DEPLOY_ENV=preview PREVIEW_PR=7 PREVIEW_DOMAIN=preview.example.org PREVIEW_URL_PUBLIC=true
  export CHART_DIR=charts/x DEPLOY_TIMEOUT=5m IMAGE_TAG=t1 DEPLOY_IMAGES=backend,frontend BACKEND_PORT=8000 API_VERSION=v1
  export DIGESTS="{\"BACKEND_IMAGE_DIGEST\":\"${D}\",\"FRONTEND_IMAGE_DIGEST\":\"${D}\"}"
  export STUB_HISTORY='[{"revision":2,"status":"deployed"}]'
  CF_ID="$(sentinel CF_ACCESS_CLIENT_ID)"
  CF_ACCESS_CLIENT_ID="${CF_ID}"
  export CF_ACCESS_CLIENT_ID CF_ACCESS_CLIENT_SECRET="${CF_SECRET}"
}

deploy_proof() { # the header file reached curl and the smoke test, mode 600, and is gone
  saw curl.hdr "${CF_SECRET}"
  saw smoke.hdr "${CF_SECRET}"
  [ "$(grep -o '^mode [0-9]*' "${EVID}/curl.hdr" | sort -u)" = "mode 600" ]
  [ "$(grep -o '^mode [0-9]*' "${EVID}/smoke.hdr" | sort -u)" = "mode 600" ]
  [ -z "$(find "${WORK_DIR}" -name 'access-headers.*')" ]
}

@test "deploy-env.sh preview with the Access token: no secret in the output, a file, the GitHub files or an argument" {
  deploy_init
  run --separate-stderr bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  grep -q "^url=https://svc-pr-7.preview.example.org" "${GITHUB_OUTPUT}"
  deploy_proof
  leaks "${CF_SECRET}" "${CF_ID}"
  leaks_argv "${CF_SECRET}" "${CF_ID}"
}

@test "deploy-env.sh DEPLOY_RENDER_ONLY stops before any call: no header file is made, no stand-in sees the secret" {
  deploy_init
  DEPLOY_RENDER_ONLY="${SANDBOX}/work/render.yaml" run --separate-stderr bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == "Rendered svc-pr-7 for preview"* ]]
  [ ! -e "${EVID}/curl.hdr" ]
  [ ! -e "${EVID}/smoke.hdr" ]
  [ -z "$(find "${WORK_DIR}" -name 'access-headers.*')" ]
  ! grep -qF -e "${CF_SECRET}" "${STUB_LOG}" "${EVID}"/* 2>/dev/null || false
  leaks "${CF_SECRET}" "${CF_ID}"
  leaks_argv "${CF_SECRET}" "${CF_ID}"
}

@test "deploy-env.sh when the public smoke fails and rolls back: no secret anywhere, the header file is gone" {
  deploy_init
  STUB_CURL_FAILS=1 STUB_SMOKE_FAILS=1 run --separate-stderr bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  grep -q "^helm rollback svc-pr-7 2 " "${STUB_LOG}"
  deploy_proof
  leaks "${CF_SECRET}" "${CF_ID}"
  leaks_argv "${CF_SECRET}" "${CF_ID}"
}

# ---------------------------------------------------------------------------------------------------------------
# scripts/ci/nested-actions-check.sh: GITHUB_TOKEN, written to a header file
# ---------------------------------------------------------------------------------------------------------------

nested_init() {
  SCRIPT="${REPO_ROOT}/scripts/ci/nested-actions-check.sh"
  GH_SECRET="$(sentinel GITHUB_TOKEN)"
  FX="${BATS_TEST_TMPDIR}/fx"
  T="${BATS_TEST_TMPDIR}/tree"
  mkdir -p "${FX}/actions/attest-build-provenance" "${FX}/actions/attest" "${T}/.github/workflows"
  local a=1111111111111111111111111111111111111111 b=2222222222222222222222222222222222222222
  printf 'jobs:\n  a:\n    steps:\n      - uses: actions/attest-build-provenance@%s # v1\n' "${a}" >"${T}/.github/workflows/w.yml"
  printf 'runs:\n  using: composite\n  steps:\n    - uses: actions/attest@%s\n' "${b}" >"${FX}/actions/attest-build-provenance/action.yml"
  printf 'runs: {using: node24, main: index.js}\n' >"${FX}/actions/attest/action.yml"
  # curl serves raw.githubusercontent.com from the fixtures; a call with -H @FILE records the file's mode and lines.
  cat >"${STUB_BIN}/curl" <<'STUB'
#!/usr/bin/env bash
echo "curl $*" >> "$STUB_LOG"
out="" url="" hdr=""
while (($#)); do
  case "$1" in -o) out="$2"; shift ;; -H) [[ "$2" == @* ]] && hdr="${2#@}"; shift ;; https://*) url="$1" ;; esac
  shift
done
[[ -z "$hdr" ]] || { echo "mode $(stat -c %a "$hdr")"; cat "$hdr"; } >> "$EVID/curl.hdr"
[[ -z "${STUB_CURL_FAILS:-}" ]] || { echo "curl: (7) Failed to connect" >&2; exit 1; }
[[ "$url" =~ ^https://raw.githubusercontent.com/([^/]+)/([^/]+)/[^/]+/(.*)$ ]] || exit 2
f="$NESTED_FX/${BASH_REMATCH[1]}/${BASH_REMATCH[2]}/${BASH_REMATCH[3]}"
if [[ -f "$f" ]]; then cp "$f" "$out"; printf 200; else printf 404; fi
STUB
  chmod +x "${STUB_BIN}/curl"
  export NESTED_FX="${FX}" NESTED_ACTIONS_ROOT="${T}" GITHUB_TOKEN="${GH_SECRET}"
  unset NESTED_ACTIONS_FIXTURES
}

@test "nested-actions-check.sh: the token is in no output, file or argument; its header file is mode 600 and gone" {
  nested_init
  run --separate-stderr bash "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"all 1 pinned actions"* ]]
  saw curl.hdr "${GH_SECRET}"
  [ "$(grep -o '^mode [0-9]*' "${EVID}/curl.hdr" | sort -u)" = "mode 600" ]
  [ -z "$(find "${SANDBOX}/tmp" -mindepth 1)" ]
  leaks "${GH_SECRET}"
  leaks_argv "${GH_SECRET}"
}

@test "nested-actions-check.sh when curl fails: the token is in no output, file or argument; the header file is gone" {
  nested_init
  STUB_CURL_FAILS=1 run --separate-stderr bash "${SCRIPT}"
  [ "${status}" -eq 1 ]
  saw curl.hdr "${GH_SECRET}"
  [ "$(grep -o '^mode [0-9]*' "${EVID}/curl.hdr" | sort -u)" = "mode 600" ]
  [ -z "$(find "${SANDBOX}/tmp" -mindepth 1)" ]
  leaks "${GH_SECRET}"
  leaks_argv "${GH_SECRET}"
}

# ---------------------------------------------------------------------------------------------------------------
# scripts/github-settings.sh: RELEASE_APP_PRIVATE_KEY, CLOUDFLARE_API_TOKEN, ANTHROPIC_KEY (and GITHUB_TOKEN for gh)
# The script never reads the first three: it only prints their names, as a list of secrets to set by hand. The tests
# show the names are printed, the values are not, and that gh gets only GITHUB_TOKEN from the environment.
# What they cannot prove: github-settings.sh never reads those three values (it names them only), so these tests show
# only that nothing prints them, not that the script would hide a value it read.
# ---------------------------------------------------------------------------------------------------------------

settings_init() {
  SCRIPT="${REPO_ROOT}/scripts/github-settings.sh"
  SETTINGS_NAMES="RELEASE_APP_PRIVATE_KEY CLOUDFLARE_API_TOKEN ANTHROPIC_KEY"
  local n
  for n in ${SETTINGS_NAMES} GITHUB_TOKEN; do export "${n}=$(sentinel "${n}")"; done
  export XDG_STATE_HOME="${SANDBOX}/xdg"
  printf 'RELEASE_APP_ID=12345\nDEPLOY_ENABLED=true\nSERVICE_NAME=demo\n' >"${SRC}/vars.env"
  # gh: logs its arguments, keeps the stdin body in $STDIN_DIR, notes whether GITHUB_TOKEN reached it, answers GETs
  # with plain JSON, and refuses every write when STUB_GH_FAILS is set.
  cat >"${STUB_BIN}/gh" <<'STUB'
#!/usr/bin/env bash
echo "gh $*" >> "$STUB_LOG"
[[ -z "${GITHUB_TOKEN:-}" ]] || echo "GITHUB_TOKEN $GITHUB_TOKEN" >> "$EVID/gh.env"
args=("$@"); method=GET
[[ "$*" != *"--input -"* ]] || cat > "$STDIN_DIR/body.$$.$RANDOM"
while (($#)); do [[ "$1" == "-X" ]] && method="$2"; shift; done
for path in "${args[@]}"; do [[ "$path" == /* ]] && break; done
path="${path%%\?*}"
if [[ "$method" != GET && -n "${STUB_GH_FAILS:-}" ]]; then echo "gh: Validation Failed (HTTP 422)" >&2; exit 1; fi
[[ "$method" == GET ]] || exit 0
case "$path" in
  /users/*) echo '{"id":4242,"login":"o","type":"User"}' ;;
  /user/*) echo '{"id":7,"login":"alice"}' ;;
  /apps/github-actions) echo '{"id":15368,"slug":"github-actions"}' ;;
  /repos/o/r) echo '{"private":false,"default_branch":"main"}' ;;
  */environments/prod) echo '{"protection_rules":[{"type":"required_reviewers","reviewers":[{"reviewer":{"login":"o"}}]}]}' ;;
  */actions/runners) echo '{"total_count":0,"runners":[]}' ;;
  */variables/* | */labels/* | */pages) echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;;
  *) echo '{}' ;;
esac
STUB
  chmod +x "${STUB_BIN}/gh"
}

settings_values() { for n in ${SETTINGS_NAMES} GITHUB_TOKEN; do
  sentinel "${n}"
  echo
done; }

settings_check() {
  local v
  # the list of secrets to set by hand is printed with names only
  [[ " $* " == *" nonames "* ]] || for n in ${SETTINGS_NAMES}; do [[ "${output}${stderr}" == *"${n}"* ]]; done
  [[ " $* " == *" nogh "* ]] || saw gh.env "$(sentinel GITHUB_TOKEN)"
  while read -r v; do
    [[ -z "${v}" ]] || {
      leaks "${v}"
      leaks_argv "${v}"
    }
  done < <(settings_values)
}

@test "github-settings.sh dry run: no secret in the output, a file or an argument" {
  settings_init
  run --separate-stderr bash "${SCRIPT}" --repo o/r --vars-file "${SRC}/vars.env"
  [ "${status}" -eq 0 ]
  [ ! -e "${EVID}/gh.env" ] # a plain dry run makes no call
  settings_check nogh
}

@test "github-settings.sh --dry-run --diff: no secret in the output, a file or an argument" {
  settings_init
  run --separate-stderr bash "${SCRIPT}" --repo o/r --vars-file "${SRC}/vars.env" --dry-run --diff
  [ "${status}" -eq 0 ]
  grep -q "^gh api " "${STUB_LOG}"
  settings_check
}

@test "github-settings.sh --apply: no secret in the output, a backup, a file, the stdin of gh or an argument" {
  settings_init
  run --separate-stderr bash "${SCRIPT}" --repo o/r --vars-file "${SRC}/vars.env" --apply --backup-dir "${SANDBOX}/backups"
  [ "${status}" -eq 0 ]
  grep -q "^gh api -X " "${STUB_LOG}"
  settings_check
}

@test "github-settings.sh --apply when gh refuses every write: no secret in the output, a file or an argument" {
  settings_init
  STUB_GH_FAILS=1 run --separate-stderr bash "${SCRIPT}" --repo o/r --vars-file "${SRC}/vars.env" --apply --backup-dir "${SANDBOX}/backups"
  [ "${status}" -ne 0 ]
  [[ "${output}${stderr}" == *"failed"* ]]
  settings_check nonames
}
