#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# pg-client-lib.bats — the snippet the backup and restore-check CronJobs source
# (charts/<chart>/files/pg-client-lib.sh): user and database from files, a libpq password file
# with the password's `\` and `:` escaped, mode 0600, and a named failure for each thing that can go
# wrong. An empty password is refused with a message (an empty entry would only fail later, in psql, as
# a login error). Run by POSIX sh (dash or bash here; busybox in the Pod).
# -----------------------------------------------------------------------------

setup() {
  SNIPPET="$(dirname "$BATS_TEST_DIRNAME")/../charts/your-service-name/files/pg-client-lib.sh"
  D="$BATS_TEST_TMPDIR"
  printf '%s' 'app_user' > "$D/username"
  printf '%s' 'app_db' > "$D/database"
  printf '%s' 'p:a\ss:w\\rd' > "$D/password"
  export DB_USER_FILE="$D/username" DB_NAME_FILE="$D/database" DB_PASSWORD_FILE="$D/password"
  export PGPASSFILE="$D/pgpass"
}

@test "user and database come from their files, and are exported" {
  run sh -c '. "$1" && env | grep -E "^(DB_USER|DB_NAME)="' _ "$SNIPPET"
  [ "$status" -eq 0 ]
  [[ "$output" == *"DB_USER=app_user"* ]]
  [[ "$output" == *"DB_NAME=app_db"* ]]
}

@test "the password file holds the escaped password, byte for byte, and is mode 0600" {
  run sh -c '. "$1"' _ "$SNIPPET"
  [ "$status" -eq 0 ]
  [ "$(od -An -tx1 "$PGPASSFILE" | tr -d ' \n')" = "2a3a2a3a2a3a2a3a705c3a615c5c73735c3a775c5c5c5c7264" ]
  [ "$(wc -c < "$PGPASSFILE")" -eq 25 ]
  [ "$(stat -c %a "$PGPASSFILE")" = "600" ]
}

@test "a password with a trailing newline keeps exactly one newline" {
  printf 'abc\n' > "$D/password"
  run sh -c '. "$1"' _ "$SNIPPET"
  [ "$status" -eq 0 ]
  [ "$(od -An -tx1 "$PGPASSFILE" | tr -d ' \n')" = "2a3a2a3a2a3a2a3a6162630a" ]
}

@test "a password without a trailing newline gets none added" {
  printf 'abc' > "$D/password"
  run sh -c '. "$1"' _ "$SNIPPET"
  [ "$status" -eq 0 ]
  [ "$(wc -c < "$PGPASSFILE")" -eq 11 ]
}

@test "the password is not in the environment" {
  run sh -c '. "$1" && env' _ "$SNIPPET"
  [ "$status" -eq 0 ]
  [[ "$output" != *"p:a"* ]]
  [[ "$output" == *"PGPASSFILE=$PGPASSFILE"* ]]
}

@test "a looser umask still gives mode 0600" {
  run sh -c 'umask 000; . "$1"' _ "$SNIPPET"
  [ "$status" -eq 0 ]
  [ "$(stat -c %a "$PGPASSFILE")" = "600" ]
}

@test "a missing *_FILE variable stops with its name" {
  unset DB_PASSWORD_FILE
  run sh -c '. "$1"' _ "$SNIPPET"
  [ "$status" -eq 1 ]
  [[ "$output" == *"DB_PASSWORD_FILE is not set"* ]]
}

@test "an empty password is refused, naming the file" {
  : > "$D/password"
  run sh -c '. "$1"' _ "$SNIPPET"
  [ "$status" -eq 1 ]
  [[ "$output" == *"DB_PASSWORD_FILE ($D/password) is empty"* ]]
  [ ! -e "$PGPASSFILE" ]
}

@test "an empty user is refused, naming the file" {
  : > "$D/username"
  run sh -c '. "$1"' _ "$SNIPPET"
  [ "$status" -eq 1 ]
  [[ "$output" == *"DB_USER_FILE ($D/username) is empty"* ]]
}

@test "a missing file is refused, naming it and not its content" {
  rm "$D/database"
  run sh -c '. "$1"' _ "$SNIPPET"
  [ "$status" -eq 1 ]
  [[ "$output" == *"cannot read DB_NAME_FILE ($D/database)"* ]]
}

@test "an unreadable password file is refused, naming it and not its content" {
  [ "$(id -u)" -ne 0 ] || skip "root reads any file"
  chmod 000 "$D/password"
  run sh -c '. "$1"' _ "$SNIPPET"
  [ "$status" -eq 1 ]
  [[ "$output" == *"cannot read DB_PASSWORD_FILE ($D/password)"* ]]
  [[ "$output" != *"p:a"* ]]
}

@test "an unwritable password file location is refused, naming it" {
  # shellcheck disable=SC2016 # $1 is the inner shell's
  run env PGPASSFILE="$D/no-such-dir/pgpass" sh -c '. "$1"' _ "$SNIPPET"
  [ "$status" -eq 1 ]
  [[ "$output" == *"cannot write the password file $D/no-such-dir/pgpass"* ]]
}

@test "a caller that writes '. file || exit 1' stops on a failure" {
  : > "$D/password"
  run sh -c '. "$1" || exit 1; echo continued' _ "$SNIPPET"
  [ "$status" -eq 1 ]
  [[ "$output" != *continued* ]]
}

@test "the script the chart ships (rendered, after quote) behaves the same" {
  command -v helm > /dev/null || skip "helm is not installed"
  command -v yq > /dev/null || skip "yq is not installed"
  export HELM_CONFIG_HOME="$D/h/config" HELM_CACHE_HOME="$D/h/cache" HELM_DATA_HOME="$D/h/data"
  chart="$(dirname "$SNIPPET")/.."
  helm template svc "$chart" --set postgresql.enabled=true,postgresql.backup.enabled=true \
    -s templates/pg-client-lib-configmap.yaml > "$D/cm.yaml"
  yq '.data["pg-client-lib.sh"]' "$D/cm.yaml" > "$D/rendered.sh"
  run sh -c '. "$1"' _ "$D/rendered.sh"
  [ "$status" -eq 0 ]
  [ "$(od -An -tx1 "$PGPASSFILE" | tr -d ' \n')" = "2a3a2a3a2a3a2a3a705c3a615c5c73735c3a775c5c5c5c7264" ]
  [ "$(stat -c %a "$PGPASSFILE")" = "600" ]
  [ "$(sed -n '/^pg_client_lib_read_cred/,$p' "$SNIPPET")" = "$(sed -n '/^pg_client_lib_read_cred/,$p' "$D/rendered.sh")" ]
}

@test "the sourcing shell keeps no helper variable, so the password is in no shell variable" {
  run sh -c '. "$1" && printf "%s|%s" "${_cred-unset}" "${_v-unset}"' _ "$SNIPPET"
  [ "$status" -eq 0 ]
  [ "$output" = "unset|unset" ]
}
