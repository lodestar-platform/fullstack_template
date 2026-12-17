#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# run-backend.sh in a throwaway tree with a stub python: it works from any directory, binds 127.0.0.1 unless
# --host (or BACKEND_HOST) says otherwise, and passes the bind address to the serve module. No venv, no network.
# -----------------------------------------------------------------------------

bats_require_minimum_version 1.5.0

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  T="$BATS_TEST_TMPDIR/tree"
  mkdir -p "$T/.venv/bin" "$BATS_TEST_TMPDIR/bin" "$BATS_TEST_TMPDIR/elsewhere"
  cp "$ROOT/run-backend.sh" "$T/"
  : > "$T/.venv/.deps_installed"
  : > "$T/.venv/bin/activate"
  export LOG="$BATS_TEST_TMPDIR/py.log"
  : > "$LOG"
  printf '#!/usr/bin/env bash\nprintf "%%s|%%s|%%s|%%s\\n" "$PWD" "$*" "${BACKEND_BIND-}" "${BACKEND_PORT-}" >> "$LOG"\n' > "$BATS_TEST_TMPDIR/bin/python"
  chmod +x "$BATS_TEST_TMPDIR/bin/python"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
  printf '#!/usr/bin/env bash\nexit 99\n' > "$BATS_TEST_TMPDIR/bin/uv"   # a run that wrongly bootstraps fails, it never installs
  chmod +x "$BATS_TEST_TMPDIR/bin/uv"
  unset BACKEND_HOST BACKEND_BIND
  cd "$BATS_TEST_TMPDIR/elsewhere"
}

@test "it works from another directory: .env and the python calls resolve from the repository root" {
  printf 'BACKEND_PORT=4321\n' > "$T/.env"
  run bash "$T/run-backend.sh"
  [ "$status" -eq 0 ]
  [ "$(wc -l < "$LOG")" -eq 2 ]
  [[ "$(tail -1 "$LOG")" == "$T|-m your_service_name.backend.serve|"*"|4321" ]]
}

@test "it binds 127.0.0.1 by default" {
  run bash "$T/run-backend.sh"
  [ "$status" -eq 0 ]
  [[ "$(tail -1 "$LOG")" == *"|127.0.0.1|"* ]]
}

@test "--host sets the bind address, in both spellings" {
  run bash "$T/run-backend.sh" --host fx-host-a
  [[ "$(tail -1 "$LOG")" == *"|fx-host-a|"* ]]
  run bash "$T/run-backend.sh" --host=fx-host-b
  [[ "$(tail -1 "$LOG")" == *"|fx-host-b|"* ]]
}

@test "BACKEND_HOST from the environment or .env still sets the bind address, and --host wins over it" {
  BACKEND_HOST=fx-env-host run bash "$T/run-backend.sh"
  [[ "$(tail -1 "$LOG")" == *"|fx-env-host|"* ]]
  printf 'BACKEND_HOST=fx-dotenv-host\n' > "$T/.env"
  run bash "$T/run-backend.sh"
  [[ "$(tail -1 "$LOG")" == *"|fx-dotenv-host|"* ]]
  BACKEND_HOST=fx-env-host run bash "$T/run-backend.sh" --host fx-flag-host
  [[ "$(tail -1 "$LOG")" == *"|fx-flag-host|"* ]]
}

@test "--host with no value exits 2 before anything runs" {
  run --separate-stderr bash "$T/run-backend.sh" --host
  [ "$status" -eq 2 ]
  [[ "$stderr" == *"--host needs a value"* ]]
  [ ! -s "$LOG" ]
}
