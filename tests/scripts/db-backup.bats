#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# db-backup.bats — scripts/db-backup.sh against a stub kubectl: flags, namespace resolution, the dry run, and
# the trigger -> wait -> fetch -> clean-up path, success and failure. Known bugs are pinned with "# bug: fixed in T2x".
# -----------------------------------------------------------------------------

# shellcheck disable=SC2016 # stub bodies and library snippets are single-quoted on purpose: the stub or the child bash expands them
bats_require_minimum_version 1.5.0

load lib/stubs

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  SCRIPT="$ROOT/scripts/db-backup.sh"
  stubs_init
  stub_id_nonroot
  export NO_COLOR=1 LIB_TS=0
  unset DRY_RUN HELM_RELEASE LIB_ASSUME_YES STUB_FAIL_ON
  DEST="$BATS_TEST_TMPDIR/dumps"
  SVC="$BATS_TEST_TMPDIR/services.yaml"
  printf 'namespace: fx-app\nservices: []\n' > "$SVC"
  export LIB_SERVICES_YAML="$SVC"
  # kubectl: every call succeeds, except one whose arguments contain $STUB_FAIL_ON. A dump exists on the PVC
  # unless STUB_NO_DUMP is set; "cp" writes it into the destination directory (the last argument).
  stub kubectl '
if [[ -n "${STUB_FAIL_ON:-}" && "$*" == *"$STUB_FAIL_ON"* ]]; then echo "stub: forced failure" >&2; exit 1; fi
case " $* " in
  *" sh -c "*) [[ -n "${STUB_NO_DUMP:-}" ]] || echo /backup/db-1.sql.gz ;;
  *" exec "*) echo db-1.sql.gz ;;
  *" cp "*) [[ -n "${STUB_NO_COPY:-}" ]] || { for last; do :; done; : > "${last}db-1.sql.gz"; } ;;
esac'
}

@test "--help prints the usage and exits 0 before any kubectl call" {
  run bash "$SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ "$output" == "Usage: db-backup.sh [options]"* ]]
  [[ "$output" == *"--no-cleanup      keep the one-shot Job + fetch pod for debugging"* ]]
  [ ! -s "$STUB_LOG" ]
}

@test "an unknown option exits 1 and names it" {
  run bash "$SCRIPT" --bogus
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌ Unknown option: --bogus (try --help)"* ]]
  [ ! -s "$STUB_LOG" ]
}

@test "without kubectl on PATH it stops with the missing-command message" {
  run env PATH="/usr/bin:/bin" bash "$SCRIPT" --env dev --dry-run
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌ missing required command(s): kubectl"* ]]
}

@test "--dry-run --env resolves the db namespace, prints each command and runs nothing" {
  run bash "$SCRIPT" --env dev --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"ns=your-service-name-dev-db  cronjob=your-service-name-pg-backup  job=your-service-name-pg-backup-ondemand-"* ]]
  [[ "$output" =~ ⇢\ kubectl\ create\ job\ -n\ your-service-name-dev-db\ your-service-name-pg-backup-ondemand-[0-9]{8}-[0-9]{6}\ --from=cronjob/your-service-name-pg-backup ]]
  [[ "$output" =~ ⇢\ kubectl\ wait\ -n\ your-service-name-dev-db\ --for=condition=complete\ job/[^\ ]+\ --timeout=300s ]]
  [[ "$output" == *"⚠  dry-run: would mount your-service-name-pg-backup-pvc in backup-fetch-"* ]]
  [[ "$output" == *"to ./backups, then clean up"* ]]
  [ ! -s "$STUB_LOG" ]
}

@test "--namespace wins over --env, and the flags reach the commands" {
  run bash "$SCRIPT" --env dev -n fx-db --cronjob cj --pvc pv --timeout 7 --dest "$DEST" --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" =~ create\ job\ -n\ fx-db\ cj-ondemand-.*--from=cronjob/cj ]]
  [[ "$output" == *"--timeout=7s"* ]]
  [[ "$output" == *"would mount pv in backup-fetch-"* ]]
  [ ! -d "$DEST" ]
}

@test "HELM_RELEASE sets the release part of the namespace" {
  HELM_RELEASE=acme run bash "$SCRIPT" --env qa --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"ns=acme-qa-db"* ]]
}

@test "without --env or --namespace the services.yaml namespace gets the -db suffix" {
  run bash "$SCRIPT" --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"ns=fx-app-db "* ]]
  printf 'namespace: fx-x-db\n' > "$SVC"
  run bash "$SCRIPT" --dry-run
  [[ "$output" == *"ns=fx-x-db "* ]]
}

@test "no namespace anywhere stops with the no-namespace message" {
  printf 'services: []\n' > "$SVC"
  run bash "$SCRIPT" --dry-run
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌ no namespace: pass --namespace or --env"* ]]
}

@test "success: creates the Job, waits, fetches the newest dump, then deletes the fetch pod and the Job" {
  run bash "$SCRIPT" -n fx-db --dest "$DEST"
  [ "$status" -eq 0 ]
  [ -f "$DEST/db-1.sql.gz" ]
  [[ "$output" == *"✅ backup job complete"* ]]
  [[ "$output" == *"✅ backup saved to $DEST/db-1.sql.gz"* ]]
  [[ "$output" == *"Job + fetch pod removed (--no-cleanup to keep them)"* ]]
  stub_called "kubectl create job -n fx-db your-service-name-pg-backup-ondemand-"
  stub_called "kubectl run backup-fetch-"
  stub_called "--image=busybox:1.36 --restart=Never"
  stub_called "kubectl cp -n fx-db backup-fetch-"
  [ "$(grep -c '^kubectl delete pod -n fx-db backup-fetch-' "$STUB_LOG")" -eq 1 ]
  [ "$(grep -c '^kubectl delete job -n fx-db your-service-name-pg-backup-ondemand-' "$STUB_LOG")" -eq 1 ]
}

@test "the fetch pod gets the PVC, the mount path and the image from the flags" {
  run bash "$SCRIPT" -n fx-db --dest "$DEST" --pvc my-pvc --mount /data --fetch-image img:9
  [ "$status" -eq 0 ]
  stub_called '"claimName":"my-pvc"'
  stub_called '"mountPath":"/data"'
  stub_called '--image=img:9'
  stub_called "ls -1t /data/*.sql.gz /data/*.dump"
}

@test "--no-cleanup keeps the Job and the fetch pod" {
  run bash "$SCRIPT" -n fx-db --dest "$DEST" --no-cleanup
  [ -f "$DEST/db-1.sql.gz" ]
  [[ "$output" == *"✅ db-backup complete → $DEST/db-1.sql.gz"* ]]
  run ! grep -q "^kubectl delete" "$STUB_LOG"
}

@test "bug: --no-cleanup exits 1 after a successful backup (fixed in T2e4)" {
  run bash "$SCRIPT" -n fx-db --dest "$DEST" --no-cleanup
  [ "$status" -eq 1 ]
  [[ "$output" == *"✅ db-backup complete → $DEST/db-1.sql.gz"* ]]
}

@test "a Job that does not complete exits 1, keeps the evidence and deletes nothing" {
  STUB_FAIL_ON="wait -n" run bash "$SCRIPT" -n fx-db --dest "$DEST"
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌ backup job"*"did not complete — inspect with:"* ]]
  [[ "$output" == *"kubectl -n fx-db logs job/your-service-name-pg-backup-ondemand-"* ]]
  [[ "$output" == *"❌ backup job failed"* ]]
  [[ "$output" == *"⚠  kept Job/fetch pod for debugging: your-service-name-pg-backup-ondemand-"* ]]
  run ! grep -q "^kubectl delete" "$STUB_LOG"
  [ ! -d "$DEST" ]
}

@test "a PVC with no dump exits 1 and keeps the fetch pod" {
  STUB_NO_DUMP=1 run bash "$SCRIPT" -n fx-db --dest "$DEST"
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌ no backup file found in /backup (check the job ran)"* ]]
  [[ "$output" == *"kept Job/fetch pod for debugging"* ]]
  run ! grep -q "^kubectl delete" "$STUB_LOG"
}

@test "a copy that leaves no file exits 1 with the copy-failed message" {
  STUB_NO_COPY=1 run bash "$SCRIPT" -n fx-db --dest "$DEST"
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌ copy failed"* ]]
  run ! grep -q "^kubectl delete" "$STUB_LOG"
}
