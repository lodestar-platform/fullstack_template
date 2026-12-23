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
  SNIPPET="$(dirname "${BATS_TEST_DIRNAME}")/../charts/app/files/pg-client-lib.sh"
  D="${BATS_TEST_TMPDIR}"
  printf '%s' 'app_user' >"${D}/username"
  printf '%s' 'app_db' >"${D}/database"
  printf '%s' 'p:a\ss:w\\rd' >"${D}/password"
  export DB_USER_FILE="${D}/username" DB_NAME_FILE="${D}/database" DB_PASSWORD_FILE="${D}/password"
  export PGPASSFILE="${D}/pgpass"
}

@test "user and database come from their files, and are exported" {
  run sh -c '. "$1" && env | grep -E "^(DB_USER|DB_NAME)="' _ "${SNIPPET}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"DB_USER=app_user"* ]]
  [[ "${output}" == *"DB_NAME=app_db"* ]]
}

@test "the password file holds the escaped password, byte for byte, and is mode 0600" {
  run sh -c '. "$1"' _ "${SNIPPET}"
  [ "${status}" -eq 0 ]
  [ "$(od -An -tx1 "${PGPASSFILE}" | tr -d ' \n')" = "2a3a2a3a2a3a2a3a705c3a615c5c73735c3a775c5c5c5c7264" ]
  [ "$(wc -c <"${PGPASSFILE}")" -eq 25 ]
  [ "$(stat -c %a "${PGPASSFILE}")" = "600" ]
}

@test "a password with a trailing newline keeps exactly one newline" {
  printf 'abc\n' >"${D}/password"
  run sh -c '. "$1"' _ "${SNIPPET}"
  [ "${status}" -eq 0 ]
  [ "$(od -An -tx1 "${PGPASSFILE}" | tr -d ' \n')" = "2a3a2a3a2a3a2a3a6162630a" ]
}

@test "a password without a trailing newline gets none added" {
  printf 'abc' >"${D}/password"
  run sh -c '. "$1"' _ "${SNIPPET}"
  [ "${status}" -eq 0 ]
  [ "$(wc -c <"${PGPASSFILE}")" -eq 11 ]
}

@test "the password is not in the environment" {
  run sh -c '. "$1" && env' _ "${SNIPPET}"
  [ "${status}" -eq 0 ]
  [[ "${output}" != *"p:a"* ]]
  [[ "${output}" == *"PGPASSFILE=${PGPASSFILE}"* ]]
}

@test "a looser umask still gives mode 0600" {
  run sh -c 'umask 000; . "$1"' _ "${SNIPPET}"
  [ "${status}" -eq 0 ]
  [ "$(stat -c %a "${PGPASSFILE}")" = "600" ]
}

@test "a missing *_FILE variable stops with its name" {
  unset DB_PASSWORD_FILE
  run sh -c '. "$1"' _ "${SNIPPET}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"DB_PASSWORD_FILE is not set"* ]]
}

@test "an empty password is refused, naming the file" {
  : >"${D}/password"
  run sh -c '. "$1"' _ "${SNIPPET}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"DB_PASSWORD_FILE (${D}/password) is empty"* ]]
  [ ! -e "${PGPASSFILE}" ]
}

@test "an empty user is refused, naming the file" {
  : >"${D}/username"
  run sh -c '. "$1"' _ "${SNIPPET}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"DB_USER_FILE (${D}/username) is empty"* ]]
}

@test "a missing file is refused, naming it and not its content" {
  rm "${D}/database"
  run sh -c '. "$1"' _ "${SNIPPET}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"cannot read DB_NAME_FILE (${D}/database)"* ]]
}

@test "an unreadable password file is refused, naming it and not its content" {
  [ "$(id -u)" -ne 0 ] || skip "root reads any file"
  chmod 000 "${D}/password"
  run sh -c '. "$1"' _ "${SNIPPET}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"cannot read DB_PASSWORD_FILE (${D}/password)"* ]]
  [[ "${output}" != *"p:a"* ]]
}

@test "an unwritable password file location is refused, naming it" {
  # shellcheck disable=SC2016 # $1 is the inner shell's
  run env PGPASSFILE="${D}/no-such-dir/pgpass" sh -c '. "$1"' _ "${SNIPPET}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"cannot write the password file ${D}/no-such-dir/pgpass"* ]]
}

@test "a caller that writes '. file || exit 1' stops on a failure" {
  : >"${D}/password"
  run sh -c '. "$1" || exit 1; echo continued' _ "${SNIPPET}"
  [ "${status}" -eq 1 ]
  [[ "${output}" != *continued* ]]
}

@test "the script the chart ships (rendered, after quote) behaves the same" {
  command -v helm >/dev/null || skip "helm is not installed"
  command -v yq >/dev/null || skip "yq is not installed"
  export HELM_CONFIG_HOME="${D}/h/config" HELM_CACHE_HOME="${D}/h/cache" HELM_DATA_HOME="${D}/h/data"
  chart="$(dirname "${SNIPPET}")/.."
  helm template svc "${chart}" -f "${chart}/ci/identity.yaml" --set postgresql.enabled=true,postgresql.backup.enabled=true \
    -s templates/pg-client-lib-configmap.yaml >"${D}/cm.yaml"
  yq '.data["pg-client-lib.sh"]' "${D}/cm.yaml" >"${D}/rendered.sh"
  run sh -c '. "$1"' _ "${D}/rendered.sh"
  [ "${status}" -eq 0 ]
  [ "$(od -An -tx1 "${PGPASSFILE}" | tr -d ' \n')" = "2a3a2a3a2a3a2a3a705c3a615c5c73735c3a775c5c5c5c7264" ]
  [ "$(stat -c %a "${PGPASSFILE}")" = "600" ]
  [ "$(sed -n '/^pg_client_lib_read_cred/,$p' "${SNIPPET}")" = "$(sed -n '/^pg_client_lib_read_cred/,$p' "${D}/rendered.sh")" ]
}

@test "the sourcing shell keeps no helper variable, so the password is in no shell variable" {
  run sh -c '. "$1" && printf "%s|%s" "${_cred-unset}" "${_v-unset}"' _ "${SNIPPET}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "unset|unset" ]
}

# The shells the cases below run under: sh, and busybox's sh (the Pod's) when busybox is installed.
# A symlink named sh makes busybox start as its shell applet.
shells() {
  SHELLS="sh"
  if command -v busybox >/dev/null; then
    mkdir -p "${D}/bb"
    ln -sf "$(command -v busybox)" "${D}/bb/sh"
    SHELLS="sh ${D}/bb/sh"
  fi
}

# Stand-ins are shell functions put in front of the sourced file: every shell prefers a function to
# a program, while busybox's sh prefers its own sed and mktemp applets to one found through PATH.
# A sed that writes part of its output and then fails, to prove a half-written file never gets the name.
fake_failing_sed() { STUB='sed() { printf half; return 1; }; '; }

# A sed that writes a part of its output and returns 0, as a write to a full disk can end.
fake_short_sed() { STUB='sed() { printf x; }; '; }

# A mktemp whose new file is a link to /dev/full, so every write to it fails.
fake_full_disk_mktemp() { STUB='mktemp() { _f="${1%XXXXXX}full"; ln -s /dev/full "$_f" && printf %s "$_f"; }; '; }

@test "a leftover file with mode 644 ends as mode 0600 with the new content" {
  shells
  for sh in ${SHELLS}; do
    printf 'old' >"${PGPASSFILE}"
    chmod 644 "${PGPASSFILE}"
    run "${sh}" -c '. "$1"' _ "${SNIPPET}"
    [ "${status}" -eq 0 ]
    [ "$(stat -c %a "${PGPASSFILE}")" = "600" ]
    [ "$(wc -c <"${PGPASSFILE}")" -eq 25 ]
    [ "$(find "${D}" -maxdepth 1 -name 'pgpass*' | wc -l)" -eq 1 ]
  done
}

@test "a failing sed leaves the old password file as it was, and no other file" {
  shells
  fake_failing_sed
  for sh in ${SHELLS}; do
    printf 'old' >"${PGPASSFILE}"
    chmod 644 "${PGPASSFILE}"
    before=$(find "${D}" -maxdepth 1 -not -name bb | sort)
    run "${sh}" -c "${STUB}"'. "$1"' _ "${SNIPPET}"
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"cannot write the password file ${PGPASSFILE}"* ]]
    [ "$(cat "${PGPASSFILE}")" = "old" ]
    [ "$(stat -c %a "${PGPASSFILE}")" = "644" ]
    [ "$(find "${D}" -maxdepth 1 -not -name bb | sort)" = "${before}" ]
  done
}

@test "a failing sed with no old file leaves no file at the name or beside it" {
  shells
  fake_failing_sed
  for sh in ${SHELLS}; do
    run "${sh}" -c "${STUB}"'. "$1"' _ "${SNIPPET}"
    [ "${status}" -eq 1 ]
    [ ! -e "${PGPASSFILE}" ]
    [ "$(find "${D}" -maxdepth 1 -name 'pgpass*' | wc -l)" -eq 0 ]
  done
}

@test "a write error (full disk) leaves the old file as it was and no other file" {
  [ -w /dev/full ] || skip "no /dev/full"
  shells
  fake_full_disk_mktemp
  mkdir "${D}/p"
  for sh in ${SHELLS}; do
    printf 'old' >"${D}/p/pgpass"
    run env PGPASSFILE="${D}/p/pgpass" "${sh}" -c "${STUB}"'. "$1"' _ "${SNIPPET}"
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"cannot write the password file ${D}/p/pgpass"* ]]
    [ "$(cat "${D}/p/pgpass")" = "old" ]
    [ "$(ls -A "${D}/p")" = "pgpass" ]
  done
}

@test "a write that fails without an error (a short file) is a failure, with sizes only" {
  shells
  fake_short_sed
  printf '%s' 'SENTINELpw9' >"${D}/password"
  for sh in ${SHELLS}; do
    printf 'old' >"${PGPASSFILE}"
    run "${sh}" -c "${STUB}"'. "$1"' _ "${SNIPPET}"
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"has 9 bytes, not 19"* ]]
    [[ "${output}" == *"cannot write the password file ${PGPASSFILE}"* ]]
    [[ "${output}" != *SENTINEL* ]]
    [ "$(cat "${PGPASSFILE}")" = "old" ]
    [ "$(find "${D}" -maxdepth 1 -name 'pgpass*' | wc -l)" -eq 1 ]
  done
}

# A sed that gives the right output but one byte short.
fake_one_byte_short_sed() { STUB='sed() { command sed "$@" | head -c -1; }; '; }

@test "the size check is exact: a password with several : and \ passes, one byte short is refused" {
  shells
  for sh in ${SHELLS}; do
    for tail in "" $'\n'; do
      printf 'a::b\\\\c:d\\%s' "${tail}" >"${D}/password"
      want=$(($(wc -c <"${D}/password") + $(tr -cd '\\:' <"${D}/password" | wc -c) + 8))
      rm -f "${PGPASSFILE}"
      run "${sh}" -c '. "$1"' _ "${SNIPPET}"
      [ "${status}" -eq 0 ]
      [ "$(wc -c <"${PGPASSFILE}")" -eq "${want}" ]
      fake_one_byte_short_sed
      printf 'old' >"${PGPASSFILE}"
      run "${sh}" -c "${STUB}"'. "$1"' _ "${SNIPPET}"
      [ "${status}" -eq 1 ]
      [[ "${output}" == *"has $((want - 1)) bytes, not ${want}"* ]]
      [ "$(cat "${PGPASSFILE}")" = "old" ]
    done
  done
}

@test "a link at the name is replaced, and its target is unchanged" {
  shells
  printf 'target' >"${D}/target"
  chmod 644 "${D}/target"
  for sh in ${SHELLS}; do
    ln -sf "${D}/target" "${PGPASSFILE}"
    run "${sh}" -c '. "$1"' _ "${SNIPPET}"
    [ "${status}" -eq 0 ]
    [ ! -L "${PGPASSFILE}" ]
    [ "$(stat -c %a "${PGPASSFILE}")" = "600" ]
    [ "$(cat "${D}/target")" = "target" ]
    [ "$(stat -c %a "${D}/target")" = "644" ]
  done
}

@test "a directory at the name is refused, and nothing is put inside it" {
  shells
  mkdir "${PGPASSFILE}"
  for sh in ${SHELLS}; do
    run "${sh}" -c '. "$1"' _ "${SNIPPET}"
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"cannot write the password file ${PGPASSFILE}"* ]]
    [ -z "$(ls -A "${PGPASSFILE}")" ]
  done
}

@test "a missing folder is refused, and mktemp's own reason is shown" {
  shells
  for sh in ${SHELLS}; do
    run env PGPASSFILE="${D}/no-such-dir/pgpass" "${sh}" -c '. "$1"' _ "${SNIPPET}"
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"mktemp: "*"cannot write the password file ${D}/no-such-dir/pgpass"* ]]
    [[ "${output}" != *"p:a"* ]]
  done
}

@test "no output carries the password, on success or on a failure" {
  shells
  printf '%s' 'SENTINELpw9' >"${D}/password"
  for sh in ${SHELLS}; do
    run "${sh}" -c '. "$1"; echo "$?"' _ "${SNIPPET}"
    [[ "${output}" != *SENTINEL* ]]
    fake_failing_sed
    run "${sh}" -c "${STUB}"'. "$1"' _ "${SNIPPET}"
    [ "${status}" -eq 1 ]
    [[ "${output}" != *SENTINEL* ]]
    mkdir -p "${D}/dir"
    run env PGPASSFILE="${D}/dir" "${sh}" -c '. "$1"' _ "${SNIPPET}"
    [[ "${output}" != *SENTINEL* ]]
  done
}

@test "after a failure the sourcing shell has none of the helper variables" {
  shells
  for sh in ${SHELLS}; do
    for which in password username database nopassvar pgpass_dir pgpass_missing_dir short_write; do
      setup
      rm -rf "${D}"/pgpass*
      STUB=''
      case "${which}" in
        password) : >"${D}/password" ;;
        username) : >"${D}/username" ;;
        database) rm "${D}/database" ;;
        nopassvar) unset DB_PASSWORD_FILE ;;
        pgpass_dir) mkdir "${PGPASSFILE}" ;;
        pgpass_missing_dir) PGPASSFILE="${D}/no-such-dir/pgpass" ;;
        short_write) fake_short_sed ;;
      esac
      run env PGPASSFILE="${PGPASSFILE}" "${sh}" -c "${STUB}"'. "$1"; _r=$?; printf "%s|%s|%s|%s|%s|%s" "${_cred-unset}" "${_v-unset}" "${_new-unset}" "${_size-unset}" "${_want-unset}" "$_r"' _ "${SNIPPET}"
      [[ "${output}" == *"unset|unset|unset|unset|unset|1" ]]
      [[ "${which}" != short_write || "${output}" == *"has 9 bytes"* ]]
    done
  done
}

@test "busybox is installed, so the cases above ran under its sh too" {
  command -v busybox >/dev/null || skip "busybox is not installed: the cases above ran under the host's sh only, not the Pod's"
}
