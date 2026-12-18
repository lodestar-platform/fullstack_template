#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# pg-client-lib.bats — the snippet the backup and restore-check CronJobs source
# (charts/<chart>/files/pg-client-lib.sh): user and database from files, a libpq password file
# with the password's `\` and `:` escaped, mode 0600, and a named failure for each thing that can go
# wrong. An empty password is refused with a message (an empty entry would only fail later, in psql, as
# a login error). Run by POSIX sh (dash or bash here; busybox in the Pod).
# -----------------------------------------------------------------------------
# shellcheck disable=SC2016 # the `$1` in each `sh -c '. "$1"'` is the inner shell's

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

# A sed that writes part of its output and then fails, to prove a half-written file never gets the name.
fake_failing_sed() {
  mkdir -p "$D/bin"
  printf '#!/bin/sh\nprintf "half"\nexit 1\n' > "$D/bin/sed"
  chmod +x "$D/bin/sed"
}

@test "a leftover file with mode 644 ends as mode 0600 with the new content" {
  printf 'old' > "$PGPASSFILE"
  chmod 644 "$PGPASSFILE"
  run sh -c '. "$1"' _ "$SNIPPET"
  [ "$status" -eq 0 ]
  [ "$(stat -c %a "$PGPASSFILE")" = "600" ]
  [ "$(wc -c < "$PGPASSFILE")" -eq 25 ]
  [ "$(find "$D" -maxdepth 1 -name 'pgpass*' | wc -l)" -eq 1 ]
}

@test "a failing sed leaves the old password file as it was, and no other file" {
  printf 'old' > "$PGPASSFILE"
  chmod 644 "$PGPASSFILE"
  fake_failing_sed
  before=$(find "$D" -maxdepth 1 -not -name bin | sort)
  run env PATH="$D/bin:$PATH" sh -c '. "$1"' _ "$SNIPPET"
  [ "$status" -eq 1 ]
  [[ "$output" == *"cannot write the password file $PGPASSFILE"* ]]
  [ "$(cat "$PGPASSFILE")" = "old" ]
  [ "$(stat -c %a "$PGPASSFILE")" = "644" ]
  [ "$(find "$D" -maxdepth 1 -not -name bin | sort)" = "$before" ]
}

@test "a failing sed with no old file leaves no file at the name or beside it" {
  fake_failing_sed
  run env PATH="$D/bin:$PATH" sh -c '. "$1"' _ "$SNIPPET"
  [ "$status" -eq 1 ]
  [ ! -e "$PGPASSFILE" ]
  [ "$(find "$D" -maxdepth 1 -name 'pgpass*' | wc -l)" -eq 0 ]
}

@test "a write error (full disk) leaves the old file as it was and no other file" {
  [ -w /dev/full ] || skip "no /dev/full"
  mkdir "$D/p"
  printf 'old' > "$D/p/pgpass"
  mkdir -p "$D/bin"
  printf '#!/bin/sh\nn="${1%%XXXXXX}full"\nln -s /dev/full "$n"\nprintf "%%s" "$n"\n' > "$D/bin/mktemp"
  chmod +x "$D/bin/mktemp"
  run env PATH="$D/bin:$PATH" PGPASSFILE="$D/p/pgpass" sh -c '. "$1"' _ "$SNIPPET"
  [ "$status" -eq 1 ]
  [[ "$output" == *"cannot write the password file $D/p/pgpass"* ]]
  [ "$(cat "$D/p/pgpass")" = "old" ]
  [ "$(ls -A "$D/p")" = "pgpass" ]
}

@test "a link at the name is replaced, and its target is unchanged" {
  printf 'target' > "$D/target"
  chmod 644 "$D/target"
  ln -s "$D/target" "$PGPASSFILE"
  run sh -c '. "$1"' _ "$SNIPPET"
  [ "$status" -eq 0 ]
  [ ! -L "$PGPASSFILE" ]
  [ "$(stat -c %a "$PGPASSFILE")" = "600" ]
  [ "$(cat "$D/target")" = "target" ]
  [ "$(stat -c %a "$D/target")" = "644" ]
}

@test "a directory at the name is refused, and nothing is put inside it" {
  mkdir "$PGPASSFILE"
  run sh -c '. "$1"' _ "$SNIPPET"
  [ "$status" -eq 1 ]
  [[ "$output" == *"cannot write the password file $PGPASSFILE"* ]]
  [ -z "$(ls -A "$PGPASSFILE")" ]
}

@test "no output carries the password, on success or on a failure" {
  printf '%s' 'SENTINELpw9' > "$D/password"
  run sh -c '. "$1"; echo "$?"' _ "$SNIPPET"
  [[ "$output" != *SENTINEL* ]]
  fake_failing_sed
  run env PATH="$D/bin:$PATH" sh -c '. "$1"' _ "$SNIPPET"
  [ "$status" -eq 1 ]
  [[ "$output" != *SENTINEL* ]]
  mkdir -p "$D/dir"
  run env PGPASSFILE="$D/dir" sh -c '. "$1"' _ "$SNIPPET"
  [[ "$output" != *SENTINEL* ]]
}

@test "the sourcing shell keeps no new variable on a failure either" {
  mkdir "$PGPASSFILE"
  run sh -c '. "$1"; printf "%s|%s|%s" "${_cred-unset}" "${_v-unset}" "${_new-unset}"' _ "$SNIPPET"
  [[ "$output" == *"unset|unset|unset" ]]
}

@test "busybox sh behaves the same (when installed)" {
  command -v busybox > /dev/null || skip "busybox is not installed"
  printf 'old' > "$PGPASSFILE"
  chmod 644 "$PGPASSFILE"
  run busybox sh -c '. "$1" || exit 1' _ "$SNIPPET"
  [ "$status" -eq 0 ]
  [ "$(stat -c %a "$PGPASSFILE")" = "600" ]
  [ "$(wc -c < "$PGPASSFILE")" -eq 25 ]
}
