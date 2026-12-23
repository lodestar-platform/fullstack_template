#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# secrets.bats — scripts/secrets.sh against a stub kubectl: the root guard, flags, namespace resolution, the
# masked dry run (a value is never printed), --required, show and delete. Known bugs are pinned with
# "# bug: fixed in T2x". Only throwaway values ("fx-...") are used.
# -----------------------------------------------------------------------------

# shellcheck disable=SC2016,SC2030,SC2031 # stub bodies are single-quoted on purpose; STUB_* exports are per test
bats_require_minimum_version 1.5.0

load lib/stubs

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  SCRIPT="${REPO_ROOT}/scripts/secrets.sh"
  stubs_init
  stub_id_nonroot
  export NO_COLOR=1 LIB_TS=0
  unset DRY_RUN LIB_ASSUME_YES LIB_BREAK_GLASS STUB_UID
  export DEPLOY_RELEASE=demo
  SEC="demo-secret" # the release's full name, as the chart names it
  SVC="${BATS_TEST_TMPDIR}/services.yaml"
  printf 'namespace: fx-app\nservices: []\n' >"${SVC}"
  export LIB_SERVICES_YAML="${SVC}"
  ENVF="${BATS_TEST_TMPDIR}/fx.env"
  printf '# a comment\nexport DB_USER=fxuser\nDB_PASSWORD="fx-pass-1234"\n\nTOKEN=fx-token-5678\n' >"${ENVF}"
  # kubectl, as the script uses it:
  #   "get secret -o jsonpath" (show) prints STUB_SECRET_DATA (json, default two keys); STUB_GET_FAIL fails it.
  #   "get secret -o json" (update's look) prints the Secret STUB_SECRET_OBJ; with none set it says NotFound.
  #   STUB_GET_ERR makes that look fail with the given text instead (forbidden, no answer).
  #   "create -f -" and "patch secret" decode the JSON on stdin into got/KEY, byte for byte, and keep it as
  #   got/create.json or got/patch.json, so a test can check what kubectl received. Their argv is in $STUB_LOG.
  #   "config current-context" prints STUB_CONTEXT (default fx-context).
  #   STUB_CREATE_ERR makes create fail with that text; STUB_PATCH_ERR does the same for patch.
  #   STUB_WRITE_FAIL / STUB_WRITE_WARN make a write fail with a value-bearing dump, or warn.
  GOT="${BATS_TEST_TMPDIR}/got"
  STUB_DECODE="${BATS_TEST_TMPDIR}/decode.py"
  export STUB_DECODE
  printf '%s\n' 'import base64, json, sys' \
    'for k, v in (json.load(open(sys.argv[1])).get("data") or {}).items():' \
    '    open(sys.argv[2] + "/" + k, "wb").write(base64.b64decode(v))' >"${STUB_DECODE}"
  #   "get secret -o json" after a failed create (STUB_CREATE_ERR) prints STUB_SECRET_AFTER, the Secret that appeared.
  #   STUB_SIGNIN makes the look print a sign-in line, then wait (5 s at most) for a word on the fifo STUB_GO_FIFO.
  #   base64 and tr are real, except with STUB_B64=fail (exit 1), STUB_B64=cut (only the first 4 characters),
  #   STUB_TR_FAIL (exit 1).
  stub base64 '
case "${STUB_B64:-}" in
  fail) cat > /dev/null; exit 1 ;;
  cut) env PATH=/usr/bin:/bin base64 "$@" | head -c 4 ;;
  *) exec env PATH=/usr/bin:/bin base64 "$@" ;;
esac'
  stub tr '[[ -z "${STUB_TR_FAIL:-}" ]] || exit 1; exec env PATH=/usr/bin:/bin tr "$@"'
  stub kubectl '
write_stub() {
  got="$(dirname "$STUB_LOG")/got"; mkdir -p "$got"
  cat > "$got/$1.json"
  python3 "$STUB_DECODE" "$got/$1.json" "$got"
  [[ -z "${STUB_WRITE_WARN:-}" ]] || printf "Warning: fx-warning from the API server\n" >&2
  if [[ -n "${STUB_WRITE_FAIL:-}" ]]; then
    # the shape of kubectl apply'"'"'s patch error: a one-line JSON dump that holds a value base64-encoded
    printf "error: error when applying patch:\n{\"data\":{\"TOKEN\":\"%s\"}}\nto:\n" "$(printf %s fx-token-5678 | base64)" >&2
    printf "Name: \"fx\", Namespace: \"ns1\"\nan echo of fx-token-5678 here\nfor: \"STDIN\": secrets \"fx\" is forbidden: cannot patch\n" >&2
    exit 1
  fi
}
case " $* " in
  *" config current-context "*)
    [[ -z "${STUB_NO_CONTEXT:-}" ]] || exit 1
    if [[ -n "${STUB_CONTEXT_THEN:-}" && -e "$(dirname "$STUB_LOG")/context.seen" ]]; then printf "%s\n" "$STUB_CONTEXT_THEN"
    else : > "$(dirname "$STUB_LOG")/context.seen"; printf "%s\n" "${STUB_CONTEXT-fx-context}"; fi ;;
  *" get --raw /version "*)
    [[ -z "${STUB_NO_CONTEXT:-}${STUB_NO_CLUSTER:-}" ]] || exit 1
    printf "{\"gitVersion\":\"v1\"}\n" ;;
  *" get secret "*" -o json "*)
    if [[ -n "${STUB_SIGNIN:-}" ]]; then
      printf "To sign in, use the code fx-device-code\n" >&2
      read -r -t 5 _ <> "$STUB_GO_FIFO" || { printf "timed out waiting for the sign-in line to show\n" >&2; exit 1; }
    fi
    if [[ -n "${STUB_SECRET_AFTER:-}" && -z "${STUB_AFTER_GONE:-}" && -e "$(dirname "$STUB_LOG")/got/create.failed" ]]; then printf "%s" "$STUB_SECRET_AFTER"; exit 0; fi
    if [[ -n "${STUB_GET_ERR:-}" ]]; then printf "%s\n" "$STUB_GET_ERR" >&2; exit 1; fi
    if [[ -z "${STUB_SECRET_OBJ:-}" ]]; then printf "Error from server (NotFound): secrets \"fx\" not found\n" >&2; exit 1; fi
    printf "%s" "$STUB_SECRET_OBJ" ;;
  *" get deployments "*) printf "%b" "${STUB_DEPLOY_SECRETS:-}" ;;
  *" get secret "*) [[ -z "${STUB_GET_FAIL:-}" ]] && printf "%s" "${STUB_SECRET_DATA-{\"A\":\"ZmFrZQ==\",\"B\":\"ZmFrZQ==\"}}" ;;
  *" create "*" -f - "*)
    if [[ -n "${STUB_CREATE_ERR:-}" ]]; then cat > /dev/null; mkdir -p "$(dirname "$STUB_LOG")/got"; : > "$(dirname "$STUB_LOG")/got/create.failed"; printf "%s\n" "$STUB_CREATE_ERR" >&2; exit 1; fi
    write_stub create ;;
  *" patch secret "*)
    if [[ -n "${STUB_PATCH_ERR:-}" ]]; then cat > /dev/null; printf "%s\n" "$STUB_PATCH_ERR" >&2; exit 1; fi
    write_stub patch ;;
esac'
}

@test "--help prints the usage and exits 0 before the root guard" {
  STUB_UID=0 run bash "${SCRIPT}" --help
  [ "${status}" -eq 0 ]
  [[ "${output}" == "Usage: secrets.sh [action] [options]"* ]]
  [[ "${output}" == *"./scripts/secrets.sh delete --env dev"* ]]
  [[ "${output}" == *"LIB_BREAK_GLASS=secrets-delete"* ]]
  run ! grep -q "^kubectl" "${STUB_LOG}"
}

@test "an unknown option exits 2 and names it; an unknown word exits 2 and is not printed" {
  run bash "${SCRIPT}" --bogus
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"❌ unknown option '--bogus' (try --help)"* ]]
  run bash "${SCRIPT}" fx-nosuch-action
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"unexpected argument"* && "${output}" != *"fx-nosuch-action"* ]]
  run ! grep -q "^kubectl" "${STUB_LOG}"
}

@test "an option without its value or with an empty one exits 2, names the option and never calls kubectl" {
  local o
  for o in -e -n -s -f --key --required; do
    run bash "${SCRIPT}" update "${o}"
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"${o} needs a value"* ]]
    run bash "${SCRIPT}" update "${o}" ''
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"${o} needs a value"* ]]
  done
  run ! grep -q "^kubectl" "${STUB_LOG}"
}

@test "a value that looks like an option is refused, so the next option's value is not taken: its text is not printed" {
  run bash "${SCRIPT}" update --key --dry-run
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"--key needs a value"* ]]
}

@test "a namespace that is no DNS-1123 label and a Secret name that is no subdomain exit 2 before kubectl, text unprinted" {
  local bad
  for bad in Bad_Name 'a b' "$(printf 'a%.0s' $(seq 1 64))"; do
    run bash "${SCRIPT}" show -n "${bad}"
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"--namespace must be a DNS-1123 label"* && "${output}" != *"Bad_Name"* ]]
  done
  for bad in Bad_Name 'a b' .a a. a..b "$(printf 'a%.0s' $(seq 1 254))"; do
    run bash "${SCRIPT}" show -n ns1 -s "${bad}"
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"--secret must be a DNS-1123 subdomain"* && "${output}" != *"Bad_Name"* ]]
  done
  run bash "${SCRIPT}" show -n ns1 -e Bad_Name
  [ "${status}" -eq 2 ]
  run ! grep -q "^kubectl" "${STUB_LOG}"
  run bash "${SCRIPT}" show -n ns1 -s tls.fx-a.b
  [ "${status}" -eq 0 ]
}

@test "as root it refuses before any kubectl call" {
  STUB_UID=0 run bash "${SCRIPT}" show -n ns1
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"❌ refusing to run as root (drop privileges or use a user account)"* ]]
  run ! grep -q "^kubectl" "${STUB_LOG}"
}

@test "the namespace comes from --namespace, --env, DEPLOY_RELEASE or services.yaml, in that order" {
  run bash "${SCRIPT}" show -e dev -n explicit
  [[ "${output}" == *"ns=explicit "* ]]
  DEPLOY_RELEASE=acme run bash "${SCRIPT}" show -e qa
  [[ "${output}" == *"ns=acme-qa "* ]]
  run bash "${SCRIPT}" show
  [[ "${output}" == *"ns=fx-app "* ]]
  printf 'services: []\n' >"${SVC}"
  run bash "${SCRIPT}" show
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"❌ no namespace: pass --namespace or --env"* ]]
}

@test "update --dry-run with --key prints masked values and writes nothing" {
  run bash "${SCRIPT}" update -n ns1 --key DB_PASSWORD=fx-secret-value --dry-run
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"ns=ns1  secret=${SEC}  keys=1"* ]]
  [[ "${output}" == *"DB_PASSWORD -> ****"* ]]
  [[ "${output}" != *"fx****"* ]]
  [[ "${output}" == *"dry-run: the Secret ${SEC} does not exist in ns1: it would be created with DB_PASSWORD"* ]]
  [[ "${output}" == *"⚠  --key: the value is visible to other processes; use -f FILE"* ]]
  [[ "${output}" == *"⚠  dry-run: nothing was written"* ]]
  [[ "${output}" != *"fx-secret-value"* ]]
  run ! grep -qE "^kubectl (create|patch)" "${STUB_LOG}"
}

@test "update --dry-run -f reads an .env file (export, quotes, comments) and masks every value" {
  run bash "${SCRIPT}" update -n ns1 -s my-secret -f "${ENVF}" --dry-run
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"secret=my-secret  keys=3"* ]]
  [[ "${output}" == *"DB_USER -> ****"* ]]
  [[ "${output}" == *"DB_PASSWORD -> ****"* ]]
  [[ "${output}" == *"TOKEN -> ****"* ]]
  [[ "${output}" != *"fx****"* ]]
  for v in fxuser fx-pass-1234 fx-token-5678; do [[ "${output}" != *"${v}"* ]]; done
}

@test "update: --key and --from merge, and the --key value beats the file's, as documented" {
  run bash "${SCRIPT}" update -n ns1 -f "${ENVF}" --key TOKEN=fx-cli-9999 --key EXTRA=fx-extra
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"keys=4"* ]]
  [ "$(cat "${GOT}/TOKEN")" = "fx-cli-9999" ]
  [ "$(cat "${GOT}/EXTRA")" = "fx-extra" ]
  [ "$(cat "${GOT}/DB_USER")" = "fxuser" ]
}

@test "update --required refuses to write when a key is missing" {
  run bash "${SCRIPT}" update -n ns1 -f "${ENVF}" --required DB_USER,NOPE,ALSO_NOPE --dry-run
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"❌ missing required secret key(s): NOPE ALSO_NOPE"* ]]
  run bash "${SCRIPT}" update -n ns1 -f "${ENVF}" --required DB_USER,TOKEN --dry-run
  [ "${status}" -eq 0 ]
}

@test "update rejects a --key without '=' and a key that is not an identifier with exit 2" {
  run bash "${SCRIPT}" update -n ns1 --key fx-pasted-value --dry-run
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"❌ --key #1 expects KEY=VALUE and has no '='"* ]]
  [[ "${output}" != *"fx-pasted-value"* ]]
  run bash "${SCRIPT}" update -n ns1 --key A=fx-a --key 1bad=x --dry-run
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"❌ --key #2: the key must be a letter or _, then letters, digits or _"* ]]
  run bash "${SCRIPT}" update -n ns1 --key 'postgres://app:fx-pw@db/app?sslmode=require' --dry-run
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"❌ --key #1: the key must be"* ]]
  [[ "${output}" != *"fx-pw"* ]]
}

@test "update -f with a missing file exits 1" {
  run bash "${SCRIPT}" update -n ns1 -f "${BATS_TEST_TMPDIR}/absent.env" --dry-run
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"❌ env file not found: ${BATS_TEST_TMPDIR}/absent.env"* ]]
}

@test "update creates a Secret that does not exist: the values go in on stdin, never in an argv or the output" {
  run bash "${SCRIPT}" update -n ns1 -f "${ENVF}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"✅ secret ${SEC} updated (3 keys)"* ]]
  grep -q "^kubectl -n ns1 get secret ${SEC} -o json" "${STUB_LOG}"
  grep -q "^kubectl create -n ns1 -f -" "${STUB_LOG}"
  [[ "${output}" != *"kept"* ]]
  run ! grep -q "^kubectl patch" "${STUB_LOG}"
  [ "$(cat "${GOT}/DB_USER")" = "fxuser" ]
  [ "$(cat "${GOT}/DB_PASSWORD")" = "fx-pass-1234" ]
  [ "$(cat "${GOT}/TOKEN")" = "fx-token-5678" ]
  out="${output}"
  for v in fxuser fx-pass-1234 fx-token-5678; do
    [[ "${out}" != *"${v}"* ]]
    run ! grep -qF -- "${v}" "${STUB_LOG}"
  done
}

@test "without --secret the Secret is named by the fullnameOverride of the environment's values, else the release" {
  local chart="${BATS_TEST_TMPDIR}/chart"
  mkdir -p "${chart}"
  printf 'fullnameOverride: ""\n' >"${chart}/values.yaml"
  printf 'fullnameOverride: kept-name\n' >"${chart}/values.qa.yaml"
  LIB_CHART_DIR="${chart}" run bash "${SCRIPT}" update --env qa --key A=b --dry-run
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"secret=kept-name-secret "* ]]
  LIB_CHART_DIR="${chart}" run bash "${SCRIPT}" update --env dev --key A=b --dry-run
  [[ "${output}" == *"secret=demo-secret "* ]]
}

@test "creating a Secret warns when the namespace's Deployments read another, naming it and no data" {
  export STUB_DEPLOY_SECRETS='old-secret\n\nold-db\nold-secret\n'
  local extra
  for extra in "" --dry-run; do
    run bash "${SCRIPT}" update -n ns1 --key DB_USER=fx-user ${extra}
    [ "${status}" -eq 0 ]
    [[ "${output}" == *"no Deployment of ns1 reads ${SEC}: they read old-db, old-secret"* ]]
    [[ "${output}" == *"--secret"* ]]
    [[ "${output}" != *"fx-user"* ]]
  done
  export STUB_DEPLOY_SECRETS="old-db\n${SEC}\n" # one of them reads it: nothing to say
  run bash "${SCRIPT}" update -n ns1 --key DB_USER=fx-user
  [[ "${output}" != *"no Deployment of"* ]]
  export STUB_DEPLOY_SECRETS='old-secret\n' STUB_SECRET_OBJ='{"data":{}}' # it exists already: a patch, no warning
  run bash "${SCRIPT}" update -n ns1 --key DB_USER=fx-user
  [[ "${output}" != *"no Deployment of"* ]]
}

@test "update --key on an existing Secret patches only the given keys and keeps the others" {
  export STUB_SECRET_OBJ='{"metadata":{"name":"fx"},"data":{"A":"ZmFrZQ==","B":"ZmFrZQ==","C":"ZmFrZQ=="}}'
  run --separate-stderr bash "${SCRIPT}" update -n ns1 --key A=fx-new-a --key D=fx-new-d
  [ "${status}" -eq 0 ]
  err="${stderr}" out="${output}"
  [[ "${err}" == *"kept 2 other key(s): B, C"* ]]
  grep -q "^kubectl patch secret ${SEC} -n ns1 --type=merge --patch-file=/dev/stdin" "${STUB_LOG}"
  run ! grep -q "^kubectl create" "${STUB_LOG}"
  [ "$(cat "${GOT}/A")" = "fx-new-a" ]
  [ "$(cat "${GOT}/D")" = "fx-new-d" ]
  [ "$(find "${GOT}" -type f ! -name '*.json' | wc -l)" -eq 2 ]
  run ! grep -qF -- "fx-new" "${STUB_LOG}"
  [[ "${out}${err}" != *"fx-new"* ]]
}

@test "update -f on an existing Secret patches only the keys of the file and keeps the others" {
  export STUB_SECRET_OBJ='{"metadata":{"name":"fx"},"data":{"DB_USER":"ZmFrZQ==","KEEP_ME":"ZmFrZQ=="}}'
  run bash "${SCRIPT}" update -n ns1 -f "${ENVF}"
  [ "${status}" -eq 0 ]
  grep -q "^kubectl patch secret ${SEC} -n ns1 --type=merge" "${STUB_LOG}"
  [ "$(cat "${GOT}/DB_USER")" = "fxuser" ]
  [ "$(cat "${GOT}/TOKEN")" = "fx-token-5678" ]
  [ "$(find "${GOT}" -type f ! -name '*.json' | wc -l)" -eq 3 ]
  [[ "${output}" == *"kept 1 other key(s): KEEP_ME"* ]]
}

@test "the patch removes the last-applied note, which holds old values; a create carries none" {
  export STUB_SECRET_OBJ='{"metadata":{"name":"fx"},"data":{"A":"ZmFrZQ=="}}'
  run bash "${SCRIPT}" update -n ns1 --key B=fx-b
  [ "${status}" -eq 0 ]
  run python3 -c 'import json,sys; o=json.load(open(sys.argv[1])); a=o["metadata"]["annotations"]; assert a == {"kubectl.kubernetes.io/last-applied-configuration": None}, a; assert list(o["data"]) == ["B"]' "${GOT}/patch.json"
  [ "${status}" -eq 0 ]
  unset STUB_SECRET_OBJ
  run bash "${SCRIPT}" update -n ns1 --key B=fx-b
  [ "${status}" -eq 0 ]
  run ! grep -q "annotations" "${GOT}/create.json"
}

@test "a Secret that appears between the look and the create is looked at again, then patched, once" {
  export STUB_SECRET_AFTER='{"metadata":{"name":"fx","labels":{"app.kubernetes.io/managed-by":"fx-helm"}},"data":{"X":"ZmFrZQ==","Y":"ZmFrZQ=="}}'
  STUB_CREATE_ERR='Error from server (AlreadyExists): error when creating "STDIN": secrets "fx" already exists' \
    run bash "${SCRIPT}" update -n ns1 --key B=fx-b
  [ "${status}" -eq 0 ]
  [ "$(grep -c "^kubectl create" "${STUB_LOG}")" -eq 1 ]
  [ "$(grep -c "^kubectl patch" "${STUB_LOG}")" -eq 1 ]
  [ "$(grep -c "get secret" "${STUB_LOG}")" -eq 2 ]
  [ "$(cat "${GOT}/B")" = "fx-b" ]
  [[ "${output}" == *"✅ secret ${SEC} updated (1 keys)"* ]]
  [[ "${output}" == *"kept 2 other key(s): X, Y"* ]]
  [[ "${output}" == *"fx-helm"*"the next deploy or sync can overwrite this"* ]]
}

@test "the race where the Secret is deleted again before the second look says so and writes nothing" {
  export STUB_SECRET_AFTER='{"metadata":{"name":"fx"},"data":{"X":"ZmFrZQ=="}}'
  STUB_AFTER_GONE=1 STUB_CREATE_ERR='Error from server (AlreadyExists): secrets "fx" already exists' \
    run bash "${SCRIPT}" update -n ns1 --key B=fx-b
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"was deleted again in the meantime"*"run the command once more"* ]]
  run ! grep -q "^kubectl patch" "${STUB_LOG}"
}

@test "the race followed by a failing patch ends with exit 1 and no success line" {
  export STUB_SECRET_AFTER='{"metadata":{"name":"fx"},"data":{"X":"ZmFrZQ=="}}'
  STUB_CREATE_ERR='Error from server (AlreadyExists): secrets "fx" already exists' \
    STUB_PATCH_ERR='Error from server (Forbidden): secrets "fx" is forbidden: cannot patch' \
    run bash "${SCRIPT}" update -n ns1 --key B=fx-b
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"❌ failed to write secret ${SEC}"* ]]
  [[ "${output}" != *"updated"* ]]
}

@test "a base64 that fails, is cut off, or a tr that fails: exit 1, the key is named, kubectl never writes" {
  local mode
  for mode in STUB_B64=fail STUB_B64=cut STUB_TR_FAIL=1; do
    : >"${STUB_LOG}"
    env "${mode}" bash "${SCRIPT}" update -n ns1 --key DB_PASSWORD=fx-pass-1234 >"${BATS_TEST_TMPDIR}/out" 2>&1 && status=0 || status=$?
    [ "${status}" -eq 1 ]
    grep -q "DB_PASSWORD" "${BATS_TEST_TMPDIR}/out"
    run ! grep -q "updated" "${BATS_TEST_TMPDIR}/out"
    run ! grep -qE "^kubectl (create|patch|-n ns1 get)" "${STUB_LOG}"
    run ! grep -q "fx-pass-1234" "${BATS_TEST_TMPDIR}/out"
  done
}

@test "a missing base64, tr, python3 or kubectl ends with exit 127 and no kubectl call" {
  local t orig="${PATH}"
  for t in base64 tr python3 kubectl; do
    PATH="${orig}"
    stubs_path_without "${t}"
    run -127 bash "${SCRIPT}" update -n ns1 --key A=fx-a
    [[ "${output}" == *"missing tool(s): ${t}"* ]]
    run ! grep -q "^kubectl" "${STUB_LOG}"
  done
}

@test "a sign-in line that kubectl prints during the look shows before kubectl ends" {
  local fifo="${BATS_TEST_TMPDIR}/go" seen="${BATS_TEST_TMPDIR}/seen"
  mkfifo "${fifo}"
  export STUB_SIGNIN=1 STUB_GO_FIFO="${fifo}"
  run timeout 20 bash -c 'bash "$1" update -n ns1 --key A=fx-a 2>&1 >/dev/null | while IFS= read -r l; do printf "%s\n" "$l" >> "$2"; case "$l" in *fx-device-code*) printf "go\n" > "$3" ;; esac; done; exit "${PIPESTATUS[0]}"' _ "${SCRIPT}" "${seen}" "${fifo}"
  [ "${status}" -eq 0 ]
  grep -q "fx-device-code" "${seen}"
  run ! grep -q "timed out" "${seen}"
  run ! grep -q "NotFound" "${seen}"
}

@test "only the API's NotFound line means the Secret is missing" {
  STUB_GET_ERR='error: the credential plugin failed (NotFound) for this user' run bash "${SCRIPT}" update -n ns1 --key A=fx-a
  [ "${status}" -eq 1 ]
  run ! grep -qE "^kubectl (create|patch)" "${STUB_LOG}"
}

@test "a Secret with no data, a TLS Secret, and odd bytes in values are patched byte for byte" {
  export STUB_SECRET_OBJ='{"metadata":{"name":"fx"}}'
  run bash "${SCRIPT}" update -n ns1 --key 'Q=fx"a\b\\c'
  [ "${status}" -eq 0 ]
  [ "$(cat "${GOT}/Q")" = 'fx"a\b\\c' ]
  export STUB_SECRET_OBJ='{"metadata":{"name":"fx"},"type":"kubernetes.io/tls","data":{"tls.crt":"ZmFrZQ==","tls.key":"ZmFrZQ=="}}'
  run bash "${SCRIPT}" update -n ns1 --key A=fx-a
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"kept 2 other key(s): tls.crt, tls.key"* ]]
  printf 'BIN=\xff\xfe\x80fx\n' >"${BATS_TEST_TMPDIR}/bin.env"
  printf '\xff\xfe\x80fx' >"${BATS_TEST_TMPDIR}/want-bin"
  run bash "${SCRIPT}" update -n ns1 -f "${BATS_TEST_TMPDIR}/bin.env"
  [ "${status}" -eq 0 ]
  cmp "${BATS_TEST_TMPDIR}/want-bin" "${GOT}/BIN"
}

@test "a look that fails for another reason than NotFound ends with exit 1, kubectl's reason, and no write" {
  STUB_GET_ERR='Error from server (Forbidden): secrets "fx" is forbidden: User "fx-user" cannot get resource "secrets"' \
    run bash "${SCRIPT}" update -n ns1 --key B=fx-b
  [ "${status}" -eq 1 ]
  [[ "${output}" == *'secrets "fx" is forbidden: User "fx-user" cannot get resource "secrets"'* ]]
  [ "$(grep -c 'is forbidden' <<<"${output}")" -eq 1 ]
  [[ "${output}" != *"fx-b"* ]]
  run ! grep -qE "^kubectl (create|patch)" "${STUB_LOG}"
}

@test "a Secret that another tool owns gets a warning with the owner's name" {
  export STUB_SECRET_OBJ='{"metadata":{"name":"fx","labels":{"app.kubernetes.io/managed-by":"fx-helm"}},"data":{"A":"ZmFrZQ=="}}'
  run bash "${SCRIPT}" update -n ns1 --key B=fx-b
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"fx-helm"*"the next deploy or sync can overwrite this"* ]]
  export STUB_SECRET_OBJ='{"metadata":{"name":"fx","ownerReferences":[{"kind":"ExternalSecret","name":"fx-eso"}]},"data":{"A":"ZmFrZQ=="}}'
  run bash "${SCRIPT}" update -n ns1 --key B=fx-b
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"ExternalSecret/fx-eso"*"the next deploy or sync can overwrite this"* ]]
  export STUB_SECRET_OBJ='{"metadata":{"name":"fx","labels":{"app.kubernetes.io/managed-by":""}},"data":{"A":"ZmFrZQ=="}}'
  run bash "${SCRIPT}" update -n ns1 --key B=fx-b
  [[ "${output}" != *"overwrite"* ]]
}

@test "an immutable Secret ends with the API's reason and exit 1" {
  export STUB_SECRET_OBJ='{"metadata":{"name":"fx"},"immutable":true,"data":{"A":"ZmFrZQ=="}}'
  STUB_PATCH_ERR='The Secret "fx" is invalid: data: Forbidden: field is immutable when `immutable` is set' \
    run bash "${SCRIPT}" update -n ns1 --key A=fx-a
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"field is immutable when"* ]]
  [[ "${output}" == *"❌ failed to write secret ${SEC}"* ]]
}

@test "update --dry-run on an existing Secret says what it would change, add and keep, and writes nothing" {
  export STUB_SECRET_OBJ='{"metadata":{"name":"fx"},"data":{"A":"ZmFrZQ==","B":"ZmFrZQ==","C":"ZmFrZQ=="}}'
  run bash "${SCRIPT}" update -n ns1 --key A=fx-new-a --key D=fx-new-d --dry-run
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"dry-run: would change: A"* ]]
  [[ "${output}" == *"dry-run: would add: D"* ]]
  [[ "${output}" == *"dry-run: would keep: B, C"* ]]
  [[ "${output}" == *"dry-run: nothing was written"* ]]
  [[ "${output}" != *"fx-new"* ]]
  run ! grep -qE "^kubectl (create|patch)" "${STUB_LOG}"
}

@test "update --dry-run that cannot read the Secret says so and still exits 0" {
  STUB_GET_ERR='Error from server (Forbidden): secrets "fx" is forbidden: cannot get' \
    run bash "${SCRIPT}" update -n ns1 --key A=fx-a --dry-run
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"dry-run: could not read the Secret"* ]]
  [ "$(grep -c "is forbidden" <<<"${output}")" -eq 1 ]
  [[ "${output}" == *"dry-run: nothing was written"* ]]
  run ! grep -qE "^kubectl (create|patch)" "${STUB_LOG}"
}

@test "update keeps every value byte for byte: spaces, '=', '#', a leading space, newlines, empty, over 64 KiB" {
  local want="${BATS_TEST_TMPDIR}/want" big
  mkdir -p "${want}"
  big="$(head -c 70000 /dev/zero | tr '\0' x)"
  printf 'fx a b' >"${want}/SP"
  printf 'fx=1#2' >"${want}/EQ"
  printf ' fx-lead' >"${want}/LEAD"
  printf 'fx-line1\nfx-line2' >"${want}/ML"
  printf 'fx-tail\n' >"${want}/TN"
  : >"${want}/EMPTY"
  printf 'fx-%s' "${big}" >"${want}/BIG"
  run bash "${SCRIPT}" update -n ns1 --key 'SP=fx a b' --key 'EQ=fx=1#2' --key 'LEAD= fx-lead' \
    --key $'ML=fx-line1\nfx-line2' --key $'TN=fx-tail\n' --key 'EMPTY=' --key "BIG=fx-${big}"
  [ "${status}" -eq 0 ]
  for k in SP EQ LEAD ML TN EMPTY BIG; do cmp "${want}/${k}" "${GOT}/${k}"; done
  run ! grep -qE 'fx a b|fx=1#2|fx-lead|fx-line|fx-tail|fx-xxxx' "${STUB_LOG}"
  export STUB_SECRET_OBJ='{"metadata":{"name":"fx"},"data":{"OLD":"ZmFrZQ=="}}'
  rm -rf "${GOT}"
  run bash "${SCRIPT}" update -n ns1 --key 'SP=fx a b' --key 'EQ=fx=1#2' --key 'LEAD= fx-lead' \
    --key $'ML=fx-line1\nfx-line2' --key $'TN=fx-tail\n' --key 'EMPTY=' --key "BIG=fx-${big}"
  [ "${status}" -eq 0 ]
  for k in SP EQ LEAD ML TN EMPTY BIG; do cmp "${want}/${k}" "${GOT}/${k}"; done
}

@test "DRY_RUN=true in the environment still means a dry run" {
  DRY_RUN=true run bash "${SCRIPT}" update -n ns1 -f "${ENVF}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"⚠  dry-run: nothing was written"* ]]
  run ! grep -qE "^kubectl (create|patch)" "${STUB_LOG}"
}

@test "update exits 1 when kubectl fails to write, shows kubectl's reason and withholds the lines that hold a value" {
  STUB_WRITE_FAIL=1 run bash "${SCRIPT}" update -n ns1 -f "${ENVF}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *'for: "STDIN": secrets "fx" is forbidden: cannot patch'* ]]
  [[ "${output}" == *"⚠  2 line(s) of kubectl's output withheld: they can hold a value"* ]]
  [[ "${output}" == *"❌ failed to write secret ${SEC}"* ]]
  [[ "${output}" != *"$(printf %s fx-token-5678 | base64)"* ]]
  for v in fxuser fx-pass-1234 fx-token-5678; do [[ "${output}" != *"${v}"* ]]; done
  [[ "${output}" != *"failed at"* ]]
}

@test "a write error with a value in base64 inside a text line is withheld, counted, and ends with exit 1" {
  local b64 line
  b64="$(printf %s fx-pass-1234 | base64)"
  line="The request is invalid: patch: Invalid value: \"map[data:map[DB_PASSWORD:${b64}]]\""
  STUB_CREATE_ERR="${line}" run bash "${SCRIPT}" update -n ns1 -f "${ENVF}"
  [ "${status}" -eq 1 ]
  [[ "${output}" != *"${b64}"* && "${output}" != *"fx-pass-1234"* ]]
  [[ "${output}" == *"1 line(s) of kubectl's output withheld"* ]]
  export STUB_SECRET_OBJ='{"metadata":{"name":"fx"},"data":{"A":"ZmFrZQ=="}}'
  STUB_PATCH_ERR="${line}" run bash "${SCRIPT}" update -n ns1 -f "${ENVF}"
  [ "${status}" -eq 1 ]
  [[ "${output}" != *"${b64}"* && "${output}" != *"fx-pass-1234"* ]]
  [[ "${output}" == *"1 line(s) of kubectl's output withheld"* ]]
}

@test "the base64 form of a short value is withheld too" {
  local line b64
  b64="$(printf %s 123 | base64)"
  line="Invalid value: \"map[data:map[PIN:${b64}]]\""
  STUB_CREATE_ERR="${line}" run bash "${SCRIPT}" update -n ns1 --key PIN=123
  [ "${status}" -eq 1 ]
  [[ "${output}" != *"MTIz"* ]]
  [[ "${output}" == *"1 line(s) of kubectl's output withheld"* ]]
}

@test "update shows kubectl's warnings as it runs, and a value under 4 characters withholds nothing" {
  STUB_WRITE_WARN=1 run bash "${SCRIPT}" update -n ns1 -f "${ENVF}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"Warning: fx-warning from the API server"* ]]
  [[ "${output}" == *"✅ secret ${SEC} updated (3 keys)"* ]]
  STUB_WRITE_FAIL=1 run bash "${SCRIPT}" update -n ns1 -f "${ENVF}" --key DEBUG=1
  [ "${status}" -eq 1 ]
  [[ "${output}" == *'Name: "fx", Namespace: "ns1"'* ]]
  [[ "${output}" == *"⚠  2 line(s) of kubectl's output withheld"* ]]
}

@test "a real update refuses the .env.example fallback and an empty set of keys; a dry run only warns" {
  local tree="${BATS_TEST_TMPDIR}/tree"
  mkdir -p "${tree}/scripts"
  cp -R "${REPO_ROOT}/scripts/lib" "${tree}/scripts/"
  cp "${SCRIPT}" "${tree}/scripts/secrets.sh"
  mkdir -p "${tree}/charts/app"
  cp "${REPO_ROOT}/charts/app/Chart.yaml" "${tree}/charts/app/"
  printf 'DB_PASSWORD=fx-change-me\n' >"${tree}/.env.example"
  run bash "${tree}/scripts/secrets.sh" update -n ns1
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"❌ no .env: .env.example holds placeholders and is never written to a cluster; pass -f FILE"* ]]
  run bash "${tree}/scripts/secrets.sh" update -n ns1 --dry-run
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"⚠  no .env: reading .env.example, whose values are placeholders; a real update refuses it"* ]]
  : >"${BATS_TEST_TMPDIR}/empty.env"
  run bash "${SCRIPT}" update -n ns1 -f "${BATS_TEST_TMPDIR}/empty.env"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"❌ no keys to write: an update with no keys changes nothing"* ]]
  run bash "${SCRIPT}" update -n ns1 -f "${BATS_TEST_TMPDIR}/empty.env" --dry-run
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"⚠  no keys to write"* ]]
  run ! grep -qE "^kubectl (create|patch)" "${STUB_LOG}"
}

@test "show lists the key names with a mask and never the values" {
  run bash "${SCRIPT}" show -n ns1
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"✅ keys present in ${SEC}:"* ]]
  [[ "${output}" == *"- A -> ****"* ]]
  [[ "${output}" == *"- B -> ****"* ]]
  [[ "${output}" != *"ZmFrZQ"* ]]
  grep -q "get secret ${SEC} -o jsonpath={.data} --request-timeout=30s" "${STUB_LOG}"
  stub_called "kubectl -n ns1 get secret ${SEC} -o jsonpath={.data}"
}

@test "show on a missing Secret exits 1 and points at update" {
  stub kubectl 'case " $* " in *" get secret "*) echo "Error from server (NotFound): secrets \"gone\" not found" >&2; exit 1 ;; esac'
  run bash "${SCRIPT}" show -n ns1 -s gone
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"❌ secret gone not found in ns1 (create it with: secrets.sh update)"* ]]
}

@test "show on a Secret with no keys exits 1" {
  STUB_SECRET_DATA='{}' run bash "${SCRIPT}" show -n ns1
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"❌ secret ${SEC} has no keys (or could not be parsed)"* ]]
}

@test "delete --dry-run confirms nothing and deletes nothing" {
  run bash "${SCRIPT}" delete -n ns1 --dry-run
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"(dry-run) would require break-glass consent: secrets-delete"* ]]
  [[ "${output}" == *"⇢ kubectl delete secret ${SEC} -n ns1"* ]]
  [[ "${output}" == *"dry-run: would delete secret ${SEC} from ns1; nothing was deleted"* ]]
  [[ "${output}" != *"deleted"*"✅"* && "${output}" != *"✅ secret"* ]]
  run ! grep -q "^kubectl delete" "${STUB_LOG}"
}

@test "delete with the right LIB_BREAK_GLASS and --yes deletes the Secret, with no terminal" {
  command -v setsid >/dev/null || skip "setsid is missing"
  LIB_BREAK_GLASS=secrets-delete run setsid -w bash "${SCRIPT}" delete -n ns1 -s fx-s --yes
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"✅ secret fx-s deleted"* ]]
  [ "$(grep -c "^kubectl delete" "${STUB_LOG}")" -eq 1 ]
  stub_called "kubectl delete secret fx-s -n ns1"
}

@test "delete --yes alone, with no terminal, exits 2, names LIB_BREAK_GLASS=secrets-delete and deletes nothing" {
  command -v setsid >/dev/null || skip "setsid is missing"
  run --separate-stderr setsid -w bash "${SCRIPT}" delete -n ns1 --yes
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"LIB_BREAK_GLASS=secrets-delete"* ]]
  run ! grep -q "^kubectl delete" "${STUB_LOG}"
}

@test "LIB_BREAK_GLASS with 1, true or the other script's name does not consent" {
  command -v setsid >/dev/null || skip "setsid is missing"
  local v
  for v in 1 true k8s-delete; do
    LIB_BREAK_GLASS="${v}" run setsid -w bash "${SCRIPT}" delete -n ns1 --yes
    [ "${status}" -eq 2 ]
  done
  run ! grep -q "^kubectl delete" "${STUB_LOG}"
}

@test "the typed operation name on the terminal deletes; yes typed deletes nothing and exits 0" {
  local tty="${BATS_TEST_TMPDIR}/tty"
  printf 'secrets-delete\n' >"${tty}"
  LIB_TEST_ONLY_TTY_DEVICE="${tty}" run bash "${SCRIPT}" delete -n ns1
  [ "${status}" -eq 0 ]
  [ "$(grep -c "^kubectl delete" "${STUB_LOG}")" -eq 1 ]
  : >"${STUB_LOG}"
  printf 'yes\n' >"${tty}"
  LIB_TEST_ONLY_TTY_DEVICE="${tty}" run bash "${SCRIPT}" delete -n ns1 --yes
  [ "${status}" -eq 0 ]
  run ! grep -q "^kubectl delete" "${STUB_LOG}"
}

@test "--yes on a terminal prints one line saying it does not answer, then the question names context, namespace and Secret" {
  local tty="${BATS_TEST_TMPDIR}/tty"
  printf 'n\n' >"${tty}"
  LIB_TEST_ONLY_TTY_DEVICE="${tty}" run --separate-stderr bash "${SCRIPT}" delete -n ns1 -s sec1 --yes
  [ "${status}" -eq 0 ]
  [ "$(grep -c -- "--yes does not answer" <<<"${stderr}")" -eq 1 ]
  grep -q "context fx-context" "${tty}"
  grep -q "ns1" "${tty}"
  grep -q "sec1" "${tty}"
  grep -q "type secrets-delete to proceed" "${tty}"
  run ! grep -q "^kubectl delete" "${STUB_LOG}"
}

@test "the question shows no Secret value" {
  local tty="${BATS_TEST_TMPDIR}/tty"
  printf 'n\n' >"${tty}"
  STUB_SECRET_DATA='{"K":"SENTINEL"}' LIB_TEST_ONLY_TTY_DEVICE="${tty}" run bash "${SCRIPT}" delete -n ns1
  [ "${status}" -eq 0 ]
  grep -q "type secrets-delete to proceed" "${tty}"
  [[ "${output}" != *SENTINEL* ]]
  run ! grep -q SENTINEL "${tty}"
}

@test "delete names the context it read once, in the question, the log and the kubectl call, though the current context changes" {
  command -v setsid >/dev/null || skip "setsid is missing"
  STUB_CONTEXT=dev STUB_CONTEXT_THEN=prod LIB_BREAK_GLASS=secrets-delete run setsid -w bash "${SCRIPT}" delete -n ns1 -s fx-s --yes
  [ "${status}" -eq 0 ]
  grep -q "^kubectl delete secret fx-s -n ns1 --context dev$" "${STUB_LOG}"
  [[ "${output}" == *"kubectl delete secret fx-s -n ns1 --context dev"* && "${output}" == *"context=dev"* ]]
  [[ "${output}" != *prod* ]]
}

@test "delete with no current context or a cluster that does not answer stops before the question" {
  local tty="${BATS_TEST_TMPDIR}/tty" v
  printf 'secrets-delete\n' >"${tty}"
  for v in STUB_NO_CONTEXT STUB_NO_CLUSTER; do
    env "${v}=1" LIB_TEST_ONLY_TTY_DEVICE="${tty}" bash "${SCRIPT}" delete -n ns1 >"${BATS_TEST_TMPDIR}/out" 2>&1 && return 1
    grep -q "Kubernetes cluster did not answer" "${BATS_TEST_TMPDIR}/out"
    run ! grep -q "to proceed" "${BATS_TEST_TMPDIR}/out"
  done
  run ! grep -q "^kubectl delete" "${STUB_LOG}"
  [ "$(cat "${tty}")" = "secrets-delete" ]
}

@test "delete --dry-run with no context leaves the context flag out" {
  STUB_NO_CONTEXT=1 run bash "${SCRIPT}" delete -n ns1 --dry-run
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"kubectl delete secret ${SEC} -n ns1"* && "${output}" != *"--context"* ]]
}

@test "delete --dry-run with no terminal exits 0 and calls no delete" {
  command -v setsid >/dev/null || skip "setsid is missing"
  run setsid -w bash "${SCRIPT}" delete -n ns1 --dry-run
  [ "${status}" -eq 0 ]
  run ! grep -q "^kubectl delete" "${STUB_LOG}"
}

@test "a bad namespace or a missing kubectl stops before the delete question" {
  local tty="${BATS_TEST_TMPDIR}/tty"
  printf 'secrets-delete\n' >"${tty}"
  LIB_TEST_ONLY_TTY_DEVICE="${tty}" run bash "${SCRIPT}" delete -n Bad_NS
  [ "${status}" -eq 2 ]
  [[ "${output}" != *"IRREVERSIBLE"* ]]
  local orig="${PATH}"
  stubs_path_without kubectl
  LIB_TEST_ONLY_TTY_DEVICE="${tty}" run -127 bash "${SCRIPT}" delete -n ns1
  PATH="${orig}"
  [[ "${output}" != *"IRREVERSIBLE"* ]]
  [ "$(cat "${tty}")" = "secrets-delete" ]
}

@test "delete answered no (not a terminal) aborts with exit 0 and deletes nothing" {
  LIB_TEST_ONLY_TTY_DEVICE=/dev/null run bash "${SCRIPT}" delete -n ns1
  [ "${status}" -eq 0 ]
  run ! grep -q "^kubectl delete" "${STUB_LOG}"
}

# ---- T2j2: exit codes of delete and of signals ----------------------------------------------------
# A kubectl that signals its parent (the script) and then lingers, so the script gets the signal while blocked in it.
stub_kubectl_signals() {
  stub kubectl 'case " $* " in *" get --raw /version "*) printf "{\"gitVersion\":\"v1\"}\n" ;; *" delete secret "*) kill -s "$STUB_SIG" "$PPID"; sleep 1 ;; esac'
}

@test "INT exits 130, TERM 143 and HUP 129, while the script is blocked in kubectl" {
  stub_kubectl_signals
  STUB_SIG=INT LIB_BREAK_GLASS=secrets-delete run bash "${SCRIPT}" delete -n ns1 --yes
  [ "${status}" -eq 130 ]
  STUB_SIG=TERM LIB_BREAK_GLASS=secrets-delete run bash "${SCRIPT}" delete -n ns1 --yes
  [ "${status}" -eq 143 ]
  STUB_SIG=HUP LIB_BREAK_GLASS=secrets-delete run bash "${SCRIPT}" delete -n ns1 --yes
  [ "${status}" -eq 129 ]
}

@test "show names the cause when the read fails for a reason other than not found, on one capped line" {
  stub kubectl 'case " $* " in *" get secret "*) printf "Error from server (Forbidden): secrets is forbidden\n%s\n" "$(printf "x%.0s" $(seq 1 400))" >&2; exit 1 ;; esac'
  run bash "${SCRIPT}" show -n ns1 -s sec1
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"❌ could not read secret sec1 in ns1: Error from server (Forbidden): secrets is forbidden xxx"*"…" ]]
  [ "${#lines[@]}" -le 6 ]
  [[ "${output}" != *"not found in ns1"* ]]
}

@test "show keeps the not-found message when the cluster says NotFound" {
  stub kubectl 'case " $* " in *" get secret "*) echo "Error from server (NotFound): secrets \"sec1\" not found" >&2; exit 1 ;; esac'
  run bash "${SCRIPT}" show -n ns1 -s sec1
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"❌ secret sec1 not found in ns1 (create it with: secrets.sh update)"* ]]
}

@test "show: no answer at all (an empty message) is not called not found" {
  stub kubectl 'case " $* " in *" get secret "*) exit 1 ;; esac'
  run bash "${SCRIPT}" show -n ns1 -s sec1
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"could not read secret sec1 in ns1"* ]]
  [[ "${output}" != *"not found in ns1"* ]]
}

@test "show: a plugin that is not found, a timeout and a refusal are not called not found" {
  local m
  for m in 'error: exec plugin: executable fx-login not found in $PATH' 'Unable to connect to the server: net/http: request canceled (Client.Timeout exceeded)' 'error: You must be logged in to the server (Unauthorized)'; do
    STUB_MSG="${m}" stub kubectl 'case " $* " in *" get secret "*) printf "%s\n" "$STUB_MSG" >&2; exit 1 ;; esac'
    STUB_MSG="${m}" run bash "${SCRIPT}" show -n ns1 -s sec1
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"could not read secret sec1 in ns1: "* ]]
    [[ "${output}" != *"not found in ns1"* ]]
  done
}

@test "the look and the show carry the request limit; a bad limit exits 2 before any kubectl call" {
  run bash "${SCRIPT}" update -n ns1 --key A=fx-a
  [ "${status}" -eq 0 ]
  grep -qE "^kubectl -n ns1 get secret ${SEC} -o json .*--request-timeout=30s" "${STUB_LOG}"
  DEPLOY_REQUEST_TIMEOUT_SECONDS=7 run bash "${SCRIPT}" show -n ns1
  grep -q "get secret ${SEC} -o jsonpath={.data} --request-timeout=7s" "${STUB_LOG}"
  : >"${STUB_LOG}"
  DEPLOY_REQUEST_TIMEOUT_SECONDS=0 run bash "${SCRIPT}" show -n ns1
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"DEPLOY_REQUEST_TIMEOUT_SECONDS"* ]]
  run ! grep -q "^kubectl" "${STUB_LOG}"
}

@test "a write carries no request limit (only the reads do)" {
  run bash "${SCRIPT}" update -n ns1 --key A=fx-a
  [ "${status}" -eq 0 ]
  [ "$(grep -cE '^kubectl (create|patch|delete)' "${STUB_LOG}")" -eq 1 ]
  [ "$(grep -E '^kubectl (create|patch|delete)' "${STUB_LOG}" | grep -c 'request-timeout' || true)" -eq 0 ]
}

@test "the mask shows nothing of a value: not its first characters, not its length" {
  run bash "${SCRIPT}" update -n ns1 --key LONGV=fx-long-secret-value-1234 --key SHORTV=ab --key ONE=z --dry-run
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"LONGV -> ****"* && "${output}" == *"SHORTV -> ****"* && "${output}" == *"ONE -> ****"* ]]
  [[ "${output}" != *"fx****"* && "${output}" != *"ab****"* && "${output}" != *"z****"* ]]
}

@test "an empty value is written, with a warning that names the key and never a value" {
  run bash "${SCRIPT}" update -n ns1 --key EMPTY= --key FULL=fx-full-value
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"⚠  the value of EMPTY is empty: it is written as an empty value"* ]]
  [[ "${output}" != *"FULL is empty"* ]]
  [ -e "${GOT}/EMPTY" ] && [ ! -s "${GOT}/EMPTY" ]
  printf 'FROMFILE=\nOTHER=fx-o\n' >"${BATS_TEST_TMPDIR}/e.env"
  run bash "${SCRIPT}" update -n ns1 -f "${BATS_TEST_TMPDIR}/e.env" --dry-run
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"the value of FROMFILE is empty"* ]]
}

@test "the banner names the kube context, the namespace and the Secret, in a dry run too, and nothing of the kubeconfig" {
  local cmd
  for cmd in "update --key A=fx-a" "update --key A=fx-a --dry-run" "show" "delete" "delete --dry-run"; do
    # shellcheck disable=SC2086
    LIB_BREAK_GLASS=secrets-delete run bash "${SCRIPT}" ${cmd} -n ns1 -s sec1
    [ "${status}" -eq 0 ]
    [[ "${output}" == *"context=fx-context"*"ns=ns1"*"secret=sec1"* ]]
  done
  STUB_CONTEXT='' run bash "${SCRIPT}" show -n ns1
  [[ "${output}" == *"context=unknown"* ]]
  run ! grep -qE "config view|--minify|server" "${STUB_LOG}"
}

@test "a signal during the look removes the script's own temporary files" {
  mkdir -p "${BATS_TEST_TMPDIR}/tmpd"
  stub kubectl 'case " $* " in
  *" get secret "*" -o json "*)
    p=$PPID
    while q="$(awk "{print \$4}" "/proc/$p/stat")"; tr "\0" " " < "/proc/$q/cmdline" | grep -q "secrets.sh"; do p=$q; done
    kill -s TERM "$p"; sleep 1 ;;
esac'
  TMPDIR="${BATS_TEST_TMPDIR}/tmpd" run bash "${SCRIPT}" update -n ns1 --key A=fx-a
  [ "${status}" -eq 143 ]
  [ -z "$(ls -A "${BATS_TEST_TMPDIR}/tmpd")" ]
}

@test "--verbose shows the kubectl reads as ▷ lines on stderr; stdout is the same without it" {
  export LIB_TS=0 # no clock times (the banner's own is replaced below): the two runs may fall into different seconds
  run --separate-stderr bash "${SCRIPT}" show -n ns1
  [ "${status}" -eq 0 ]
  plain_out="$(sed -E 's/[0-9-]{10}T[0-9:]{8}Z/TIME/g' <<<"${output}")"
  [[ "${stderr}" != *"▷"* ]]
  run --separate-stderr bash "${SCRIPT}" show -n ns1 --verbose
  [ "${status}" -eq 0 ]
  [ "$(sed -E 's/[0-9-]{10}T[0-9:]{8}Z/TIME/g' <<<"${output}")" = "${plain_out}" ]
  [[ "${stderr}" == *"▷ kubectl -n ns1 get secret ${SEC} -o jsonpath=\{.data\} "* ]]
  [[ "${stderr}" != *"ZmFrZQ"* ]]
}

@test "a release called shop gets its own Secret, and --help says so" {
  DEPLOY_RELEASE=shop run bash "${SCRIPT}" update --env dev --key DB_USER=x --dry-run
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"ns=shop-dev  secret=shop-secret "* ]]
  run bash "${SCRIPT}" --help
  [[ "${output}" == *"default: <fullname>-secret"* ]]
}

@test "without --env a fullnameOverride in any values.<env>.yaml stops before any call: --env or --secret says which" {
  local chart="${BATS_TEST_TMPDIR}/chart" action
  mkdir -p "${chart}"
  printf 'fullnameOverride: ""\n' >"${chart}/values.yaml"
  printf 'fullnameOverride: kept-name\n' >"${chart}/values.production.yaml"
  for action in "delete -n ns1 --yes" "update -n ns1 --key A=b" "show -n ns1"; do
    # shellcheck disable=SC2086 # the words of one command line
    LIB_BREAK_GLASS=secrets-delete LIB_CHART_DIR="${chart}" run bash "${SCRIPT}" ${action}
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"values.production.yaml sets fullnameOverride"*"--env"*"--secret"* ]]
    run ! grep -q "^kubectl" "${STUB_LOG}"
  done
  LIB_CHART_DIR="${chart}" run bash "${SCRIPT}" update -n ns1 -s named --key A=b --dry-run
  [ "${status}" -eq 0 ]
  LIB_CHART_DIR="${chart}" run bash "${SCRIPT}" update -n ns1 --env qa --key A=b --dry-run
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"secret=demo-secret "* ]]
}
