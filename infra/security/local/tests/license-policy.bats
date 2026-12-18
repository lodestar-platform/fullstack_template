#!/usr/bin/env bats
# license-policy.bats — devsec.sh resolves the license policy the way CI uses it:
# env GRANT_CONFIG > config license.policy_file (null/"" = unset) > infra/security/grant.yaml
# > none (-L + warning). A set-but-missing policy exits 2. The scanner is a stub that
# records its arguments; devsec.sh runs from a copy of infra/security so the repo root
# (and its grant.yaml) is under the test's control.

bats_require_minimum_version 1.5.0

setup() {
  export LC_ALL=C
  unset GITHUB_ACTIONS GITHUB_STEP_SUMMARY GRANT_CONFIG
  R="$BATS_TEST_TMPDIR/repo"
  mkdir -p "$R/infra" "$BATS_TEST_TMPDIR/bin"
  cp -R "$(dirname "$BATS_TEST_DIRNAME")/.." "$R/infra/security"
  rm -rf "$R/infra/security/grant.yaml"
  SCRIPT="$R/infra/security/local/devsec.sh"
  cat > "$BATS_TEST_TMPDIR/bin/scan-licenses.sh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" > "$ARGS_LOG"
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/scan-licenses.sh"
  export ARGS_LOG="$BATS_TEST_TMPDIR/args.log"
  export LICENSE_SCAN_SH="$BATS_TEST_TMPDIR/bin/scan-licenses.sh"
  export DEVSEC_TOOLS_BIN="$BATS_TEST_TMPDIR/repo-tools-bin" TOOLS_DEST="$BATS_TEST_TMPDIR/dest"
  export SEC_OUTPUT_DIR="$BATS_TEST_TMPDIR/out"
  export CONFIG_FILE="$BATS_TEST_TMPDIR/config.yaml"
  : > "$CONFIG_FILE"
  PATH="${DEVSEC_TEST_CORE_PATH:-/usr/bin:/bin}:$PATH"
  command -v yq >/dev/null || skip "yq not available"
}

@test "no config key and a grant.yaml in the repo: -c that file" {
  : > "$R/infra/security/grant.yaml"
  run --separate-stderr bash "$SCRIPT" license
  [ "$status" -eq 0 ]
  grep -q -- "-c $R/infra/security/grant.yaml" "$ARGS_LOG"
}

@test "no config key and no grant.yaml: -L and a warning" {
  run --separate-stderr bash "$SCRIPT" license
  [ "$status" -eq 0 ]
  grep -q -- ' -L' "$ARGS_LOG"
  [[ "$stderr" == *"no license policy (license.policy_file unset, no infra/security/grant.yaml): listing licenses only"* ]]
}

@test "license.policy_file: null is unset" {
  : > "$R/infra/security/grant.yaml"
  printf 'license:\n  policy_file: null\n' > "$CONFIG_FILE"
  run --separate-stderr bash "$SCRIPT" license
  [ "$status" -eq 0 ]
  grep -q -- "-c $R/infra/security/grant.yaml" "$ARGS_LOG"
}

@test "a configured policy that is not a file exits 2 and the scanner is not called" {
  printf 'license:\n  policy_file: nope.yaml\n' > "$CONFIG_FILE"
  run --separate-stderr bash "$SCRIPT" license
  [ "$status" -eq 2 ]
  [[ "$stderr" == *"license policy not found: $R/nope.yaml (license.policy_file or GRANT_CONFIG)"* ]]
  [ ! -e "$ARGS_LOG" ]
}

@test "GRANT_CONFIG env wins over the config" {
  : > "$BATS_TEST_TMPDIR/mine.yaml"
  printf 'license:\n  policy_file: nope.yaml\n' > "$CONFIG_FILE"
  GRANT_CONFIG="$BATS_TEST_TMPDIR/mine.yaml" run --separate-stderr bash "$SCRIPT" license
  [ "$status" -eq 0 ]
  grep -q -- "-c $BATS_TEST_TMPDIR/mine.yaml" "$ARGS_LOG"
}
