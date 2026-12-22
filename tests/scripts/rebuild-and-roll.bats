#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# rebuild-and-roll.bats — the in-container commands of scripts/rebuild-and-roll.sh,
# against stub docker and kubectl that record their arguments (one per line).
# No image is built and no cluster is contacted.
# -----------------------------------------------------------------------------

bats_require_minimum_version 1.5.0

setup() {
  SCRIPT="$(dirname "$BATS_TEST_DIRNAME")/../scripts/rebuild-and-roll.sh"
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  for tool in docker kubectl; do
    cat > "$BATS_TEST_TMPDIR/bin/$tool" <<'STUB'
#!/usr/bin/env bash
name="$(basename "$0")"
if [[ "$name $1" == "kubectl exec" && -n "${STUB_EXEC_FAIL:-}" ]]; then exit 1; fi
if [[ "$name $1 $2" == "kubectl get pod" ]]; then echo pod-x; exit 0; fi
{ echo "== $name"; printf '%s\n' "$@"; } >> "$STUB_LOG"
STUB
    chmod +x "$BATS_TEST_TMPDIR/bin/$tool"
  done
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
  export STUB_LOG="$BATS_TEST_TMPDIR/args.log"
}

@test "the backend health probe is the venv Python, passed to kubectl exec as separate words" {
  run bash "$SCRIPT" --no-docker-env --no-build --no-verify --no-roll --only backend
  [ "$status" -eq 0 ]
  exec_args="$(sed -n '/^== kubectl/,$p' "$STUB_LOG" | sed -n '/^--$/,$p' | tail -n +2)"
  [ "$(sed -n 1p <<<"$exec_args")" = "/app/.venv/bin/python" ]
  [ "$(sed -n 2p <<<"$exec_args")" = "-c" ]
  [ "$(sed -n 3p <<<"$exec_args")" = "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8000/api/v1/health', timeout=5)" ]
  [ "$(wc -l <<<"$exec_args")" -eq 3 ]
}

@test "the backend image is verified with the venv Python (the image has no shell)" {
  run bash "$SCRIPT" --no-docker-env --no-build --no-roll --no-health --only backend
  [ "$status" -eq 0 ]
  grep -qx -- "--entrypoint" "$STUB_LOG"
  grep -qx "/app/.venv/bin/python" "$STUB_LOG"
  grep -qx -- "-c" "$STUB_LOG"
  run grep -qx "sh" "$STUB_LOG"
  [ "$status" -ne 0 ]
}

@test "the dry run shows the Python verify command for the backend" {
  run bash "$SCRIPT" --dry-run --no-docker-env --only backend
  [ "$status" -eq 0 ]
  [[ "$output" == *"--entrypoint /app/.venv/bin/python your-service-name-backend:dev -c import "* ]]
}

@test "the frontend image is still verified with its own interpreter, passed with -e" {
  run bash "$SCRIPT" --dry-run --no-docker-env --only frontend
  [ "$status" -eq 0 ]
  [[ "$output" == *"--entrypoint /nodejs/bin/node your-service-name-frontend:dev -e "* ]]
}

# The rollout timeout and the health interval take DEPLOY_..._SECONDS names; the old ones
# (ROLLOUT_TIMEOUT, HEALTH_INTERVAL) still work for one minor release, with one warning.
@test "DEPLOY_ROLLOUT_TIMEOUT_SECONDS sets the rollout wait, with no warning" {
  DEPLOY_ROLLOUT_TIMEOUT_SECONDS=33 run --separate-stderr bash "$SCRIPT" --dry-run --no-docker-env --only backend
  [ "$status" -eq 0 ]
  [[ "$output" == *"--timeout=33s"* ]]
  [[ "$stderr" != *"is deprecated"* ]]
}

@test "the old ROLLOUT_TIMEOUT alone still works, with one warning to use DEPLOY_ROLLOUT_TIMEOUT_SECONDS" {
  ROLLOUT_TIMEOUT=33 run --separate-stderr bash "$SCRIPT" --dry-run --no-docker-env --only backend
  [ "$status" -eq 0 ]
  [[ "$output" == *"--timeout=33s"* ]]
  [ "$(grep -c '⚠ .*ROLLOUT_TIMEOUT is deprecated and goes at the next minor release: use DEPLOY_ROLLOUT_TIMEOUT_SECONDS' <<<"$stderr")" -eq 1 ]
}

@test "with both ROLLOUT_TIMEOUT and DEPLOY_ROLLOUT_TIMEOUT_SECONDS set, the new one wins and nothing warns" {
  ROLLOUT_TIMEOUT=99 DEPLOY_ROLLOUT_TIMEOUT_SECONDS=33 run --separate-stderr bash "$SCRIPT" --dry-run --no-docker-env --only backend
  [ "$status" -eq 0 ]
  [[ "$output" == *"--timeout=33s"* ]]
  [[ "$stderr" != *"is deprecated"* ]]
}

# _interval_run — a failing health probe with a recording sleep: two tries, so two waits of the interval.
_interval_run() {
  printf '#!/usr/bin/env bash\necho "$*" >> "%s/sleep.argv"\n' "$BATS_TEST_TMPDIR" > "$BATS_TEST_TMPDIR/bin/sleep"
  chmod +x "$BATS_TEST_TMPDIR/bin/sleep"
  STUB_EXEC_FAIL=1 HEALTH_RETRIES=2 run --separate-stderr bash "$SCRIPT" --no-docker-env --no-build --no-verify --no-roll --only backend
  [ "$(sort -u "$BATS_TEST_TMPDIR/sleep.argv")" = "7" ]
}

@test "DEPLOY_HEALTH_INTERVAL_SECONDS is the wait between health tries, with no warning" {
  DEPLOY_HEALTH_INTERVAL_SECONDS=7 _interval_run
  [[ "$stderr" != *"is deprecated"* ]]
}

@test "the old HEALTH_INTERVAL alone still works, with one warning to use DEPLOY_HEALTH_INTERVAL_SECONDS" {
  HEALTH_INTERVAL=7 _interval_run
  [ "$(grep -c '⚠ .*HEALTH_INTERVAL is deprecated and goes at the next minor release: use DEPLOY_HEALTH_INTERVAL_SECONDS' <<<"$stderr")" -eq 1 ]
}

@test "with both HEALTH_INTERVAL and DEPLOY_HEALTH_INTERVAL_SECONDS set, the new one wins and nothing warns" {
  HEALTH_INTERVAL=9 DEPLOY_HEALTH_INTERVAL_SECONDS=7 _interval_run
  [[ "$stderr" != *"is deprecated"* ]]
}

@test "--env with a values file that has no image tag still runs (an empty tag is not an error)" {
  printf '#!/usr/bin/env bash\necho ""\n' > "$BATS_TEST_TMPDIR/bin/yq"
  chmod +x "$BATS_TEST_TMPDIR/bin/yq"
  run bash "$SCRIPT" --env dev --namespace stub-ns --no-docker-env --no-build --no-verify --no-roll --only backend
  [ "$status" -eq 0 ]
}

@test "--only with an unknown step name: an error naming it and the valid keys on stderr, exit 2" {
  run --separate-stderr bash "$SCRIPT" --dry-run --no-docker-env --only backend,nosuch
  [ "$status" -eq 2 ]
  [[ "$stderr" == *"❌ unknown step nosuch; valid: "* ]]
  [[ "$stderr" =~ valid:\ [a-z]+(,[a-z]+)*$ ]]
}

@test "--only with an empty name exits 2 with its own message" {
  run --separate-stderr bash "$SCRIPT" --dry-run --no-docker-env --only ,
  [ "$status" -eq 2 ]
  [[ "$stderr" == *"empty step name in --only; valid: "* ]]
}

@test "--only backend, (one trailing comma) still works and runs only backend" {
  run bash "$SCRIPT" --dry-run --no-docker-env --only backend,
  [ "$status" -eq 0 ]
  [[ "$output" == *"skip frontend (not in --only)"* ]]
}

@test "the curl health probe skips a proxy for this machine, and only for it" {
  probe="$(bash -c 'die() { exit 1; }; eval "$(sed -n "/^build_probe() {/,/^}/p" "$1")"; build_probe curl 8000 /health' _ "$SCRIPT")"
  [[ "$probe" == "curl -fsS --noproxy '*' --max-time 5 'http://127.0.0.1:8000/health'" ]]
}
