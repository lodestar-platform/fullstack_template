#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# check-secrets.bats — scripts/ci/check-secrets.sh in a temp directory of secret templates: placeholders pass, real
# values fail, what is skipped. Known bugs and the value-in-the-log exposure were pinned with "# bug: fixed in T2x";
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

@test "a value is real whatever its first character: + \$ ! { - _ . @" {
  secret secret.yaml <<'YAML'
  A: +realvalue
  B: $realvalue
  C: !realvalue
  D: {realvalue}
  E: -realvalue
  F: _realvalue
  G: .realvalue
  H: "@realvalue"
YAML
  run bash "$SCRIPT"
  [ "$status" -eq 1 ]
  for n in 4 5 6 7 8 9 10 11; do
    [[ "$output" == *"./secret.yaml:$n: (value hidden)"* ]]
  done
}

@test "a real value under data: is checked too" {
  printf 'apiVersion: v1\nkind: Secret\ndata:\n  K: cmVhbHZhbHVl\n' > secret.yaml
  run bash "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"./secret.yaml:4: (value hidden)"* ]]
}

@test "every *secret*.yaml and *secret*.yml is scanned, in any letter case" {
  for f in charts/x/secrets.yaml charts/x/db-secret.yaml charts/x/DB-Secret.YML; do
    secret "$f" <<'YAML'
  K: realvalue9
YAML
  done
  run bash "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"./charts/x/secrets.yaml:4: (value hidden)"* ]]
  [[ "$output" == *"./charts/x/db-secret.yaml:4: (value hidden)"* ]]
  [[ "$output" == *"./charts/x/DB-Secret.YML:4: (value hidden)"* ]]
}

@test "a find failure (an unreadable directory) fails the check, with find's message" {
  secret charts/x/secret.yaml <<'YAML'
  K: realvalue9
YAML
  # a find that fails (what an unreadable directory does), whoever runs the test
  mkdir -p "$BATS_TEST_TMPDIR/fbin"
  printf '#!/usr/bin/env bash\necho "find: cannot read" >&2\nexit 1\n' > "$BATS_TEST_TMPDIR/fbin/find"
  chmod +x "$BATS_TEST_TMPDIR/fbin/find"
  PATH="$BATS_TEST_TMPDIR/fbin:$PATH" run bash "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error::check-secrets: find failed (exit 1), so not every file was checked: find: cannot read"* ]]
  [[ "$output" != *"No secret files found"* ]]
}

@test "a document of another kind is skipped, also next to a Secret in the same file" {
  mkdir -p charts/x
  printf 'apiVersion: v1\nkind: ConfigMap\ndata:\n  K: plainvalue\n---\napiVersion: v1\nkind: Secret\nstringData:\n  P: REPLACE_WITH_P\n' > charts/x/db-secret.yaml
  printf 'apiVersion: external-secrets.io/v1\nkind: ExternalSecret\ndata:\n  K: plainvalue\n---\nkind: Secret\nstringData:\n  P: realvalue\n' > charts/x/externalsecret.yaml
  run bash "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"./charts/x/externalsecret.yaml:8: (value hidden)"* ]]
  [[ "$output" != *"externalsecret.yaml:4:"* ]]
  [[ "$output" != *"db-secret.yaml:4:"* ]]
}

@test "Helm template values pass: whole or inside a value, quoted, control and comment lines" {
  secret secret.yaml <<'YAML'
  {{- /* a note: with a colon */}}
  {{- if .Values.x }}
  A: {{ .Values.a | quote }}
  B: "{{ .Values.b }}"
  {{- end }}
  C: postgres://{{ .Values.user }}@db
  {{ $k }}: {{ $v | b64enc }}
YAML
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
}

@test "a block scalar's lines are its value: a placeholder or template passes, text fails (SENTINEL)" {
  secret secret.yaml <<'YAML'
  OK: |
    REPLACE_WITH_CERT
  CFG: |-
    {{- toYaml .Values.cfg | nindent 4 }}
  BAD: |
    SENTINEL-line-one
YAML
  run bash "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"./secret.yaml:9: (value hidden)"* ]]
  [[ "$output" != *"SENTINEL"* ]]
  [[ "$output" != *"secret.yaml:5:"* ]]
  [[ "$output" != *"secret.yaml:7:"* ]]
}

@test "null, ~, empty values and a placeholder followed by a comment pass" {
  secret secret.yaml <<'YAML'
  A: null
  B: ~
  C:
  D: REPLACE_WITH_D # set by the adopter
  E: ""
  F: ''
YAML
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
}

@test "a flow mapping with values is checked; an empty one passes" {
  printf 'kind: Secret\nstringData: {K: realvalue}\n' > secret.yaml
  printf 'kind: Secret\ndata: {}\n' > other-secret.yaml
  run bash "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"./secret.yaml:2: (value hidden)"* ]]
  [[ "$output" != *"other-secret.yaml:2:"* ]]
}

@test "node_modules and .venv are pruned at any depth" {
  for d in frontend/node_modules/pkg services/api/.venv/lib; do
    secret "$d/secret.yaml" <<'YAML'
  K: realvalue9
YAML
  done
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"No secret files found."* ]]
}

@test "an unreadable file fails the check, naming it" {
  [ "$(id -u)" -ne 0 ] || skip "root reads any file"
  secret secret.yaml <<'YAML'
  K: REPLACE_WITH_K
YAML
  chmod 000 secret.yaml
  run bash "$SCRIPT"
  chmod 600 secret.yaml
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error::check-secrets: cannot read ./secret.yaml"* ]]
  [[ "$output" != *"All secret templates contain only placeholder values."* ]]
}

@test "a quoted value ends at its first closing quote: a comment cannot make it pass" {
  secret secret.yaml <<'YAML'
  K: "hunter2" # see "{{ x }}"
  L: 'hunter3' # see '{{ y }}'
YAML
  run bash "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"./secret.yaml:4: (value hidden)"* ]]
  [[ "$output" == *"./secret.yaml:5: (value hidden)"* ]]
}

@test "a placeholder is one REPLACE_WITH_ word: text after it is a real value" {
  secret secret.yaml <<'YAML'
  OK: REPLACE_WITH_DB-PASSWORD.v2
  BAD: REPLACE_WITH_X realsecret
YAML
  run bash "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"./secret.yaml:5: (value hidden)"* ]]
  [[ "$output" != *"secret.yaml:4:"* ]]
}
