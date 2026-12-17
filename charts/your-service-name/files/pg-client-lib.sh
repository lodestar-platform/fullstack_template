# shellcheck shell=sh
# -----------------------------------------------------------------------------
# pg-client-lib.sh — sourced (`. file`) by the backup and the restore-check CronJobs (mounted from
# the <fullname>-pg-client-lib ConfigMap), POSIX sh for the client image's busybox.
# Reads the database's credentials from the mounted Secret files and sets, for libpq and the script:
#   DB_USER, DB_NAME  from the files named by DB_USER_FILE and DB_NAME_FILE;
#   PGPASSFILE        a password file written under umask 077 (default /tmp/.pgpass), from the file
#                     named by DB_PASSWORD_FILE. The password never goes through argv or the environment.
# Why a file of our own: a Secret volume is group-readable (fsGroup), and libpq ignores a password
# file with group or world access. In the entry, `\` and `:` are escaped.
# Fails (return 1, so the caller must write `. file || exit 1`: errexit is ignored on the left of `||`)
# with a message naming the variable and the file, never its content: a missing variable, an unreadable
# or empty file (an empty password is refused here, not left to fail later as a login error), an
# unwritable PGPASSFILE.
# -----------------------------------------------------------------------------

# pg_client_lib_read_cred NAME FILE: prints the file's content, or says why it cannot.
pg_client_lib_read_cred() {
  [ -r "$2" ] || { echo "db-credentials: cannot read $1 ($2)" >&2; return 1; }
  _cred=$(cat "$2") || { echo "db-credentials: cannot read $1 ($2)" >&2; return 1; }
  [ -n "$_cred" ] || { echo "db-credentials: $1 ($2) is empty" >&2; return 1; }
  printf '%s' "$_cred"
}

for _v in DB_USER_FILE DB_NAME_FILE DB_PASSWORD_FILE; do
  eval "[ -n \"\${$_v:-}\" ]" || { echo "db-credentials: $_v is not set" >&2; return 1; }
done
DB_USER=$(pg_client_lib_read_cred DB_USER_FILE "$DB_USER_FILE") || return 1
DB_NAME=$(pg_client_lib_read_cred DB_NAME_FILE "$DB_NAME_FILE") || return 1
pg_client_lib_read_cred DB_PASSWORD_FILE "$DB_PASSWORD_FILE" > /dev/null || return 1
PGPASSFILE="${PGPASSFILE:-/tmp/.pgpass}"
(umask 077 && { printf '*:*:*:*:' && sed 's/[\\:]/\\&/g' "$DB_PASSWORD_FILE"; } > "$PGPASSFILE") ||
  { echo "db-credentials: cannot write the password file $PGPASSFILE" >&2; return 1; }
export DB_USER DB_NAME PGPASSFILE
unset _cred _v   # the password must not stay in a variable of the sourcing shell
