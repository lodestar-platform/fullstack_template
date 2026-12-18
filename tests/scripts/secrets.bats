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
  stub kubectl '
case " $* " in
  *" get secret "*) [[ -z "${STUB_GET_FAIL:-}" ]] && printf "%s" "${STUB_SECRET_DATA-{\"A\":\"ZmFrZQ==\",\"B\":\"ZmFrZQ==\"}}" ;;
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
  [[ "$output" == *"--from-literal=DB_PASSWORD=fx****"* ]]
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

@test "update --dry-run: --key and --from merge, and the file's value beats the --key (the code comment says the opposite) (bug: fixed in T2j)" {
  run bash "$SCRIPT" update -n ns1 -f "$ENVF" --key TOKEN=ab --key EXTRA=fx-extra --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"keys=4"* ]]
  [[ "$output" == *"TOKEN -> fx****"* ]]
}

@test "update --required refuses to write when a key is missing" {
  run bash "$SCRIPT" update -n ns1 -f "$ENVF" --required DB_USER,NOPE,ALSO_NOPE --dry-run
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌ missing required secret key(s): NOPE ALSO_NOPE"* ]]
  run bash "$SCRIPT" update -n ns1 -f "$ENVF" --required DB_USER,TOKEN --dry-run
  [ "$status" -eq 0 ]
}

@test "update rejects a --key without '=' and a key that is not an identifier" {
  run bash "$SCRIPT" update -n ns1 --key novalue --dry-run
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌ --key expects KEY=VALUE, got: novalue"* ]]
  run bash "$SCRIPT" update -n ns1 --key 1bad=x --dry-run
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌ invalid key in --key: 1bad"* ]]
}

@test "update -f with a missing file exits 1" {
  run bash "$SCRIPT" update -n ns1 -f "$BATS_TEST_TMPDIR/absent.env" --dry-run
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌ env file not found: $BATS_TEST_TMPDIR/absent.env"* ]]
}

@test "bug: update without --dry-run dies on 'DRY_RUN: unbound variable' before writing (fixed in T2j)" {
  run bash "$SCRIPT" update -n ns1 --key A=fx-value
  [ "$status" -eq 1 ]
  [[ "$output" == *"DRY_RUN: unbound variable"* ]]
  run ! grep -q "^kubectl" "$STUB_LOG"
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

@test "show names the cause when the read fails for a reason other than not found, on one capped line" {
  stub kubectl 'case " $* " in *" get secret "*) printf "Error from server (Forbidden): secrets is forbidden\n%s\n" "$(printf "x%.0s" $(seq 1 400))" >&2; exit 1 ;; esac'
  run bash "$SCRIPT" show -n ns1 -s sec1
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌ could not read secret sec1 in ns1: Error from server (Forbidden): secrets is forbidden xxx"*"…" ]]
  [ "${#lines[@]}" -le 6 ]
  [[ "$output" != *"not found in ns1"* ]]
}

@test "show keeps the not-found message when the cluster says NotFound" {
  stub kubectl 'case " $* " in *" get secret "*) echo "Error from server (NotFound): secrets \"sec1\" not found" >&2; exit 1 ;; esac'
  run bash "$SCRIPT" show -n ns1 -s sec1
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌ secret sec1 not found in ns1 (create it with: secrets.sh update)"* ]]
}
