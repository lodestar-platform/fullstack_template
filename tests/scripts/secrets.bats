#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# secrets.bats — scripts/secrets.sh against a stub kubectl: the root guard, flags, namespace resolution, the
# masked dry run (a value is never printed), --required, show and delete. Known bugs are pinned with
# "# bug: fixed in T2x". Only throwaway values ("fx-...") are used.
# -----------------------------------------------------------------------------

# shellcheck disable=SC2016 # stub bodies and library snippets are single-quoted on purpose: the stub or the child bash expands them
bats_require_minimum_version 1.5.0

load lib/stubs

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  SCRIPT="$REPO_ROOT/scripts/secrets.sh"
  stubs_init
  stub_id_nonroot
  export NO_COLOR=1 LIB_TS=0
  unset DRY_RUN LIB_ASSUME_YES STUB_UID
  export DEPLOY_RELEASE=demo
  SEC="$(sed -n 's/^SECRET_NAME="\(.*\)"$/\1/p' "$SCRIPT")"
  SVC="$BATS_TEST_TMPDIR/services.yaml"
  printf 'namespace: fx-app\nservices: []\n' > "$SVC"
  export LIB_SERVICES_YAML="$SVC"
  ENVF="$BATS_TEST_TMPDIR/fx.env"
  printf '# a comment\nexport DB_USER=fxuser\nDB_PASSWORD="fx-pass-1234"\n\nTOKEN=fx-token-5678\n' > "$ENVF"
  # kubectl: "get secret" prints STUB_SECRET_DATA (json, default two keys) and fails when STUB_GET_FAIL is set.
  # "create secret generic" copies each --from-file=KEY=PATH to got/KEY, byte for byte, so a test can check
  # what kubectl received; its argv is in $STUB_LOG. "apply -f -" fails when STUB_APPLY_FAIL is set.
  GOT="$BATS_TEST_TMPDIR/got"
  stub kubectl '
case " $* " in
  *" get secret "*) [[ -z "${STUB_GET_FAIL:-}" ]] && printf "%s" "${STUB_SECRET_DATA-{\"A\":\"ZmFrZQ==\",\"B\":\"ZmFrZQ==\"}}" ;;
  *" create secret generic "*)
    got="$(dirname "$STUB_LOG")/got"; mkdir -p "$got"
    for a in "$@"; do
      case "$a" in --from-file=*) kp="${a#--from-file=}"; cat "${kp#*=}" > "$got/${kp%%=*}" ;; esac
    done
    printf "kind: Secret\n" ;;
  *" apply -f - "*) cat > /dev/null; [[ -z "${STUB_APPLY_FAIL:-}" ]] ;;
esac'
}

@test "--help prints the usage and exits 0 before the root guard" {
  STUB_UID=0 run bash "$SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ "$output" == "Usage: secrets.sh [action] [options]"* ]]
  [[ "$output" == *"./scripts/secrets.sh delete --env dev --yes"* ]]
  run ! grep -q "^kubectl" "$STUB_LOG"
}

@test "an unknown option exits 1 and names it" {
  run bash "$SCRIPT" --bogus
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌ Unknown option: --bogus (try --help)"* ]]
}

@test "as root it refuses before any kubectl call" {
  STUB_UID=0 run bash "$SCRIPT" show -n ns1
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌ refusing to run as root (drop privileges or use a user account)"* ]]
  run ! grep -q "^kubectl" "$STUB_LOG"
}

@test "the namespace comes from --namespace, --env, DEPLOY_RELEASE or services.yaml, in that order" {
  run bash "$SCRIPT" show -e dev -n explicit
  [[ "$output" == *"ns=explicit "* ]]
  DEPLOY_RELEASE=acme run bash "$SCRIPT" show -e qa
  [[ "$output" == *"ns=acme-qa "* ]]
  run bash "$SCRIPT" show
  [[ "$output" == *"ns=fx-app "* ]]
  printf 'services: []\n' > "$SVC"
  run bash "$SCRIPT" show
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌ no namespace: pass --namespace or --env"* ]]
}

@test "update --dry-run with --key prints masked values and writes nothing" {
  run bash "$SCRIPT" update -n ns1 --key DB_PASSWORD=fx-secret-value --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"ns=ns1  secret=${SEC}  keys=1"* ]]
  [[ "$output" == *"DB_PASSWORD -> fx****"* ]]
  [[ "$output" == *"kubectl create secret generic ${SEC} -n ns1"* ]]
  [[ "$output" == *"--from-file=DB_PASSWORD=<pipe>"* ]]
  [[ "$output" == *"⚠  --key: the value is visible to other processes; use -f FILE"* ]]
  [[ "$output" == *"⚠  dry-run: nothing was written"* ]]
  [[ "$output" != *"fx-secret-value"* ]]
  run ! grep -q "^kubectl" "$STUB_LOG"
}

@test "update --dry-run -f reads an .env file (export, quotes, comments) and masks every value" {
  run bash "$SCRIPT" update -n ns1 -s my-secret -f "$ENVF" --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"secret=my-secret  keys=3"* ]]
  [[ "$output" == *"DB_USER -> fx****"* ]]
  [[ "$output" == *"DB_PASSWORD -> fx****"* ]]
  [[ "$output" == *"TOKEN -> fx****"* ]]
  for v in fxuser fx-pass-1234 fx-token-5678; do [[ "$output" != *"$v"* ]]; done
}

@test "update: --key and --from merge, and the --key value beats the file's, as documented" {
  run bash "$SCRIPT" update -n ns1 -f "$ENVF" --key TOKEN=fx-cli-9999 --key EXTRA=fx-extra
  [ "$status" -eq 0 ]
  [[ "$output" == *"keys=4"* ]]
  [ "$(cat "$GOT/TOKEN")" = "fx-cli-9999" ]
  [ "$(cat "$GOT/EXTRA")" = "fx-extra" ]
  [ "$(cat "$GOT/DB_USER")" = "fxuser" ]
}

@test "update --required refuses to write when a key is missing" {
  run bash "$SCRIPT" update -n ns1 -f "$ENVF" --required DB_USER,NOPE,ALSO_NOPE --dry-run
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌ missing required secret key(s): NOPE ALSO_NOPE"* ]]
  run bash "$SCRIPT" update -n ns1 -f "$ENVF" --required DB_USER,TOKEN --dry-run
  [ "$status" -eq 0 ]
}

@test "update rejects a --key without '=' and a key that is not an identifier" {
  run bash "$SCRIPT" update -n ns1 --key fx-pasted-value --dry-run
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌ --key expects KEY=VALUE; got an argument with no '='"* ]]
  [[ "$output" != *"fx-pasted-value"* ]]
  run bash "$SCRIPT" update -n ns1 --key 1bad=x --dry-run
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌ invalid key in --key: 1bad"* ]]
}

@test "update -f with a missing file exits 1" {
  run bash "$SCRIPT" update -n ns1 -f "$BATS_TEST_TMPDIR/absent.env" --dry-run
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌ env file not found: $BATS_TEST_TMPDIR/absent.env"* ]]
}

@test "update writes the Secret: each value reaches kubectl on a pipe, never in its argv or the output" {
  run bash "$SCRIPT" update -n ns1 -f "$ENVF"
  [ "$status" -eq 0 ]
  [[ "$output" == *"✅ secret ${SEC} updated (3 keys)"* ]]
  grep -q "^kubectl create secret generic ${SEC} -n ns1 .*--from-file=DB_PASSWORD=/dev/fd/[0-9]" "$STUB_LOG"
  grep -q "^kubectl apply -f -" "$STUB_LOG"
  [ "$(cat "$GOT/DB_USER")" = "fxuser" ]
  [ "$(cat "$GOT/DB_PASSWORD")" = "fx-pass-1234" ]
  [ "$(cat "$GOT/TOKEN")" = "fx-token-5678" ]
  out="$output"
  for v in fxuser fx-pass-1234 fx-token-5678; do
    [[ "$out" != *"$v"* ]]
    run ! grep -qF -- "$v" "$STUB_LOG"
  done
}

@test "update keeps every value byte for byte: spaces, '=', '#', a leading space, a newline, an empty value" {
  run bash "$SCRIPT" update -n ns1 --key 'SP=fx a b' --key 'EQ=fx=1#2' --key 'LEAD= fx-lead' \
    --key "$(printf 'ML=fx-line1\nfx-line2')" --key 'EMPTY='
  [ "$status" -eq 0 ]
  [ "$(cat "$GOT/SP")" = "fx a b" ]
  [ "$(cat "$GOT/EQ")" = "fx=1#2" ]
  [ "$(cat "$GOT/LEAD")" = " fx-lead" ]
  [ "$(cat "$GOT/ML")" = "$(printf 'fx-line1\nfx-line2')" ]
  [ -f "$GOT/EMPTY" ] && [ ! -s "$GOT/EMPTY" ]
  run ! grep -qE 'fx a b|fx=1#2|fx-lead|fx-line' "$STUB_LOG"
}

@test "DRY_RUN=true in the environment still means a dry run" {
  DRY_RUN=true run bash "$SCRIPT" update -n ns1 -f "$ENVF"
  [ "$status" -eq 0 ]
  [[ "$output" == *"⚠  dry-run: nothing was written"* ]]
  run ! grep -q "^kubectl" "$STUB_LOG"
}

@test "update exits 1 when kubectl apply fails, and prints no value" {
  STUB_APPLY_FAIL=1 run bash "$SCRIPT" update -n ns1 -f "$ENVF"
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌ failed to write secret ${SEC}"* ]]
  for v in fxuser fx-pass-1234 fx-token-5678; do [[ "$output" != *"$v"* ]]; done
}

@test "show lists the key names with a mask and never the values" {
  run bash "$SCRIPT" show -n ns1
  [ "$status" -eq 0 ]
  [[ "$output" == *"✅ keys present in ${SEC}:"* ]]
  [[ "$output" == *"- A -> ****"* ]]
  [[ "$output" == *"- B -> ****"* ]]
  [[ "$output" != *"ZmFrZQ"* ]]
  stub_called "kubectl -n ns1 get secret ${SEC} -o jsonpath={.data}"
}

@test "show on a missing Secret exits 1 and points at update" {
  STUB_GET_FAIL=1 run bash "$SCRIPT" show -n ns1 -s gone
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌ secret gone not found in ns1 (create it with: secrets.sh update)"* ]]
}

@test "show on a Secret with no keys exits 1" {
  STUB_SECRET_DATA='{}' run bash "$SCRIPT" show -n ns1
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌ secret ${SEC} has no keys (or could not be parsed)"* ]]
}

@test "delete --dry-run confirms nothing and deletes nothing" {
  run bash "$SCRIPT" delete -n ns1 --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"(dry-run) would confirm: delete secret ${SEC} from ns1?"* ]]
  [[ "$output" == *"⇢ kubectl delete secret ${SEC} -n ns1"* ]]
  run ! grep -q "^kubectl" "$STUB_LOG"
}

@test "delete --yes skips the prompt and deletes the Secret" {
  run bash "$SCRIPT" delete -n ns1 -s fx-s --yes
  [ "$status" -eq 0 ]
  [[ "$output" == *"✅ secret fx-s deleted"* ]]
  stub_called "kubectl delete secret fx-s -n ns1"
}

@test "delete answered no (not a terminal) aborts with exit 0 and deletes nothing" {
  LIB_TEST_ONLY_TTY_DEVICE=/dev/null run bash "$SCRIPT" delete -n ns1
  [ "$status" -eq 0 ]
  run ! grep -q "^kubectl delete" "$STUB_LOG"
}

@test "delete with no terminal and no --yes exits 0 as before and deletes nothing" {
  command -v setsid >/dev/null || skip "setsid is missing"
  run setsid -w bash "$SCRIPT" delete -n ns1
  [ "$status" -eq 0 ]
  run ! grep -q "^kubectl delete" "$STUB_LOG"
}
