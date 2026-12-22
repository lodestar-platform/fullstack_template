# shellcheck shell=sh
# -----------------------------------------------------------------------------
# pg-client-lib.sh — sourced (`. file`) by the backup and the restore-check CronJobs (mounted from
# the <fullname>-pg-client-lib ConfigMap), POSIX sh for the client image's busybox.
# Reads the database's credentials from the mounted Secret files and sets, for libpq and the script:
#   DB_USER, DB_NAME  from the files named by DB_USER_FILE and DB_NAME_FILE;
#   PGPASSFILE        a password file (default /tmp/.pgpass), from the file named by DB_PASSWORD_FILE.
#                     It is written to a new private file beside it (mktemp, mode 600) and moved to the
#                     name only when the write worked: a half-written file never gets the final name, and
#                     a failure leaves what was there.
#                     The password never goes through argv or the environment.
# Why a file of our own: a Secret volume is group-readable (fsGroup), and libpq ignores a password
# file with group or world access. In the entry, `\` and `:` are escaped.
# Fails (return 1, so the caller must write `. file || exit 1`: errexit is ignored on the left of `||`)
# with a message naming the variable and the file, never its content: a missing variable, an unreadable
# or empty file (an empty password is refused here, not left to fail later as a login error), an
# unwritable PGPASSFILE.
# -----------------------------------------------------------------------------

# pg_client_lib_read_cred NAME FILE: prints the file's content, or says why it cannot.
pg_client_lib_read_cred() {
  [ -r "$2" ] || {
    echo "db-credentials: cannot read $1 ($2)" >&2; return 1
  }
  _cred=$(cat "$2") || {
    echo "db-credentials: cannot read $1 ($2)" >&2; return 1
  }
  [ -n "${_cred}" ] || {
    echo "db-credentials: $1 ($2) is empty" >&2; return 1
  }
  printf '%s' "${_cred}"
}

for _v in DB_USER_FILE DB_NAME_FILE DB_PASSWORD_FILE; do
  eval "[ -n \"\${${_v}:-}\" ]" || {
    echo "db-credentials: ${_v} is not set" >&2
    unset _v; return 1
  }
done
: "${DB_USER_FILE?set by the CronJob}" "${DB_NAME_FILE?set by the CronJob}" "${DB_PASSWORD_FILE?set by the CronJob}"
DB_USER=$(pg_client_lib_read_cred DB_USER_FILE "${DB_USER_FILE}") || {
  unset _cred _v; return 1
}
DB_NAME=$(pg_client_lib_read_cred DB_NAME_FILE "${DB_NAME_FILE}") || {
  unset _cred _v; return 1
}
pg_client_lib_read_cred DB_PASSWORD_FILE "${DB_PASSWORD_FILE}" >/dev/null || {
  unset _cred _v; return 1
}
PGPASSFILE="${PGPASSFILE:-/tmp/.pgpass}"
# pg_client_lib_write_pgpass: writes the entry to a new file beside PGPASSFILE, then moves it over the name.
pg_client_lib_write_pgpass() {
  [ ! -d "${PGPASSFILE}" ] || return 1 # mv would put the file inside it
  _new=$(mktemp "${PGPASSFILE}.XXXXXX") || return 1
  if { printf '*:*:*:*:' && sed 's/[\\:]/\\&/g' "${DB_PASSWORD_FILE}"; } >"${_new}"; then
    # The entry is the 8-byte prefix, the password and one more byte for each `\` or `:` in it. Another
    # size means a write that failed without an error (a full disk): a failure like the others.
    _size=$(wc -c <"${_new}")
    _want=$({
      cat "${DB_PASSWORD_FILE}"
      tr -cd '\\:' <"${DB_PASSWORD_FILE}"
    } | wc -c)
    if [ "${_size}" -eq $((_want + 8)) ]; then
      mv -f "${_new}" "${PGPASSFILE}" && return 0
    else
      echo "db-credentials: the new password file has ${_size} bytes, not $((_want + 8))" >&2
    fi
  fi
  rm -f "${_new}"
  return 1
}
pg_client_lib_write_pgpass ||
  {
    echo "db-credentials: cannot write the password file ${PGPASSFILE}" >&2
    unset _cred _v _new _size _want; return 1
  }
export DB_USER DB_NAME PGPASSFILE
unset _cred _v _new _size _want # the password must not stay in a variable of the sourcing shell
