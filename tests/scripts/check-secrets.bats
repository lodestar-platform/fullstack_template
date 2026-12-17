#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# check-secrets.bats — scripts/ci/check-secrets.sh in a temp directory of secret templates: placeholders pass, real
# values fail, what is skipped. Known bugs and the value-in-the-log exposure are pinned with "# bug: fixed in T2x";
# the SENTINEL test shows today's leak and flips in T2a2.
# -----------------------------------------------------------------------------

# shellcheck disable=SC2016 # fixture text is single-quoted on purpose
bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  SCRIPT="$REPO_ROOT/scripts/ci/check-secrets.sh"
  W="$BATS_TEST_TMPDIR/work"
  mkdir -p "$W"
  cd "$W" || return 1
}

secret() { # PATH, then the stringData lines on stdin
  mkdir -p "$(dirname "$1")"
  { printf 'apiVersion: v1\nkind: Secret\nstringData:\n'; cat; } > "$1"
}

@test "no secret file: skipped, exit 0" {
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"No secret files found. Skipping check."* ]]
}

@test "placeholders, empty values and comments pass" {
  secret charts/x/secret.yaml <<'YAML'
  # a comment with realvalue1
  PASSWORD: REPLACE_WITH_PASSWORD
  TOKEN: "REPLACE_WITH_TOKEN"
  EMPTY:
YAML
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Checking: ./charts/x/secret.yaml"* ]]
  [[ "$output" == *"All secret templates contain only placeholder values."* ]]
}

@test "a real value fails with exit 1, naming the file and the placeholder rule" {
  secret charts/x/secret.yaml <<'YAML'
  PASSWORD: hunter2value
YAML
  run bash "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"ERROR: Real value detected in ./charts/x/secret.yaml:"* ]]
  [[ "$output" == *"Secrets must use placeholder pattern: REPLACE_WITH_*"* ]]
  [[ "$output" == *"Secret validation FAILED. Real values detected in secret templates."* ]]
}

@test "a quoted real value fails too" {
  secret secret.yml <<'YAML'
  KEY: "abc123"
YAML
  run bash "$SCRIPT"
  [ "$status" -eq 1 ]
}

@test "every file is checked: a failure in one does not hide the others" {
  secret a/secret.yaml <<'YAML'
  K: realone1
YAML
  secret b/secret.yaml <<'YAML'
  K: realtwo2
YAML
  run bash "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Real value detected in ./a/secret.yaml"* ]]
  [[ "$output" == *"Real value detected in ./b/secret.yaml"* ]]
}

@test "lines after the next top-level key are not read" {
  { printf 'stringData:\n  K: REPLACE_WITH_X\nmetadata:\n  name: realname\n'; } > secret.yaml
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
}

@test "a path with spaces is handled" {
  secret "dir with space/secret.yaml" <<'YAML'
  K: realvalue9
YAML
  run bash "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Real value detected in ./dir with space/secret.yaml"* ]]
}

@test "VCS and build-cache directories are pruned" {
  for d in .git node_modules .venv .ruff_cache .pytest_cache .mypy_cache; do
    secret "$d/secret.yaml" <<'YAML'
  K: realvalue9
YAML
  done
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"No secret files found."* ]]
}

@test "a real value is never printed, nor its key: the file and line are (SENTINEL)" {
  secret charts/x/secret.yaml <<'YAML'
  PASSWORD: SENTINEL-real-value-77
YAML
  run bash "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" != *"SENTINEL"* ]]
  [[ "$output" != *"PASSWORD"* ]]
  [[ "$output" == *"./charts/x/secret.yaml:4: (value hidden)"* ]]
}

@test "a line inside a multi-line value: nothing of it is printed (SENTINEL)" {
  secret secret.yaml <<'YAML'
  TOKEN: |
    SENTINEL_live_4eC39Hq:extra
YAML
  run bash "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" != *"SENTINEL"* ]]
  [[ "$output" == *"./secret.yaml:5: (value hidden)"* ]]
}

@test "a quoted value that runs onto a line at the key indent: nothing of it is printed (SENTINEL)" {
  secret secret.yaml <<'YAML'
  A: "line1
  SENTINELword:foo"
YAML
  run bash "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" != *"SENTINEL"* ]]
}

@test "a key that is not a plain name is not printed either: file and line only (SENTINEL)" {
  secret secret.yaml <<'YAML'
  "SENTINEL-key=SENTINEL-value": SENTINEL-real-value-78
YAML
  run bash "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" != *"SENTINEL"* ]]
  [[ "$output" == *"./secret.yaml:4: (value hidden)"* ]]
}

@test "bug: values starting with + \$ ! { are not checked (false negatives; fixed in T2a3)" {
  secret secret.yaml <<'YAML'
  A: +realvalue
  B: $realvalue
  C: !realvalue
  D: {realvalue}
YAML
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
}

@test "bug: a real value under data: is not checked, only stringData: (fixed in T2a3)" {
  printf 'apiVersion: v1\nkind: Secret\ndata:\n  K: cmVhbHZhbHVl\n' > secret.yaml
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
}

@test "bug: only files named secret.yaml and secret.yml are scanned (fixed in T2a3)" {
  secret charts/x/secrets.yaml <<'YAML'
  K: realvalue9
YAML
  secret charts/x/db-secret.yaml <<'YAML'
  K: realvalue9
YAML
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"No secret files found."* ]]
}

@test "bug: a find failure (an unreadable directory) is swallowed, and the check passes (fixed in T2a3)" {
  secret charts/x/secret.yaml <<'YAML'
  K: realvalue9
YAML
  # a find that fails (what an unreadable directory does), whoever runs the test
  mkdir -p "$BATS_TEST_TMPDIR/fbin"
  printf '#!/usr/bin/env bash\necho "find: cannot read" >&2\nexit 1\n' > "$BATS_TEST_TMPDIR/fbin/find"
  chmod +x "$BATS_TEST_TMPDIR/fbin/find"
  PATH="$BATS_TEST_TMPDIR/fbin:$PATH" run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"No secret files found. Skipping check."* ]]
}
