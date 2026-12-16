# stubs.bash — one shared setup for bats files that must reach only stubs (load lib/stubs).
#
#   stubs_init           call from setup(). Makes $STUB_BIN first on PATH, with a "deny" stub for every tool
#                        that could reach a cluster, a registry, a database or the network: an unstubbed call
#                        logs itself and exits 97, it never runs the real tool.
#   stub NAME 'BODY'     replace NAME with a stub: it logs "NAME ARGS" to $STUB_LOG, then runs BODY (bash).
#   stub_id_nonroot      stub id so root-guarded scripts pass in a root container ("id -u" prints 1000).
#   stub_calls           print the log; stub_called TEXT: succeeds when a logged line contains TEXT.

STUB_DENIED="kubectl helm docker podman curl wget pg_dump psql gh kind ssh scp sudo aws gcloud tofu terraform"

stub() {
  printf '%s\n' '#!/usr/bin/env bash' "echo \"$1 \$*\" >> \"\$STUB_LOG\"" "${2:-:}" > "$STUB_BIN/$1"
  chmod +x "$STUB_BIN/$1"
}

stubs_init() {
  STUB_BIN="$BATS_TEST_TMPDIR/stubbin"
  export STUB_LOG="$BATS_TEST_TMPDIR/stub-calls.log"
  mkdir -p "$STUB_BIN"
  : > "$STUB_LOG"
  local t
  for t in $STUB_DENIED; do
    stub "$t" 'echo "unstubbed call to '"$t"'" >&2; exit 97'
  done
  PATH="$STUB_BIN:$PATH"
  export PATH
}

stub_id_nonroot() {
  # shellcheck disable=SC2016 # the stub body is expanded by the stub, not here
  stub id 'if [[ "${1:-}" == "-u" ]]; then echo "${STUB_UID:-1000}"; else echo "uid=${STUB_UID:-1000}(tester)"; fi'
}

stub_calls() { cat "$STUB_LOG"; }

stub_called() { grep -qF -- "$1" "$STUB_LOG"; }
