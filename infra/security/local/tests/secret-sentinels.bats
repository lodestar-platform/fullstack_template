#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# secret-sentinels.bats — infra/security/local/devsec.sh: a value in .env.local (read through safe_load_env)
# never shows in the output, in a file the run writes, or in the arguments of a tool it starts.
#
# Every credential-like key of .env.local holds a SENTINEL-<KEY>-... value, so a failure names the key. The
# registry and the repository slug are build coordinates that bootstrap prints on purpose; they hold plain
# values here. devsec.sh runs from a copy of its tree (it reads .env.local beside itself), with a stub git.
# -----------------------------------------------------------------------------

bats_require_minimum_version 1.5.0

KEYS="REGISTRY_PASSWORD GITHUB_TOKEN COSIGN_PASSWORD SCANNER_API_KEY"

setup() {
  SRC_ROOT="$(cd "$BATS_TEST_DIRNAME/../../../.." && pwd)"
  TREE="$BATS_TEST_TMPDIR/tree"
  SANDBOX="$BATS_TEST_TMPDIR/sandbox"
  STUB_LOG="$BATS_TEST_TMPDIR/stub-argv.log"
  mkdir -p "$TREE/infra/security/local" "$SANDBOX/tmp" "$BATS_TEST_TMPDIR/bin"
  cp "$SRC_ROOT/infra/security/_helpers.sh" "$TREE/infra/security/"
  cp "$SRC_ROOT/infra/security/local/devsec.sh" "$TREE/infra/security/local/"
  cp -r "$SRC_ROOT/infra/security/local/lib" "$TREE/infra/security/local/"
  SCRIPT="$TREE/infra/security/local/devsec.sh"
  : > "$STUB_LOG"
  local k
  {
    printf '# credentials of the scan runner\n'
    printf 'REGISTRY=registry.example.test\nGITHUB_REPOSITORY=acme/service\n'
    for k in $KEYS; do printf '%s=SENTINEL-%s-4f2a\n' "$k" "$k"; done
    printf 'export QUOTED_TOKEN="SENTINEL-QUOTED_TOKEN-4f2a"\n'
  } > "$TREE/infra/security/local/.env.local"
  KEYS_ALL="$KEYS QUOTED_TOKEN"
  # A stub git (the one tool devsec.sh starts in bootstrap) that logs its arguments.
  cat > "$BATS_TEST_TMPDIR/bin/git" <<'STUB'
#!/usr/bin/env bash
echo "git $*" >> "$STUB_LOG"
[[ -z "${STUB_GIT_FAILS:-}" ]] || { echo "fatal: not a git repository" >&2; exit 1; }
case "$1" in
  config) echo https://github.com/acme/service.git ;;
  *) echo abc123def456 ;;
esac
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/git"
  export STUB_LOG TMPDIR="$SANDBOX/tmp" NO_COLOR=1 LIB_TS=0
  export DEVSEC_TOOLS_BIN="$BATS_TEST_TMPDIR/repo-tools-bin" TOOLS_DEST="$BATS_TEST_TMPDIR/dest"
  export GITHUB_STEP_SUMMARY="$SANDBOX/summary.md" GITHUB_OUTPUT="$SANDBOX/output" GITHUB_ENV="$SANDBOX/env"
  : > "$GITHUB_STEP_SUMMARY"; : > "$GITHUB_OUTPUT"; : > "$GITHUB_ENV"
  PATH="$BATS_TEST_TMPDIR/bin:/usr/bin:/bin"
  export PATH
}

# sentinel KEY: the made-up value of one key.
sentinel() { case "$1" in QUOTED_TOKEN) echo "SENTINEL-QUOTED_TOKEN-4f2a" ;; *) echo "SENTINEL-$1-4f2a" ;; esac; }

# leaks KEY...: print every place where the value of a key shows (stdout, stderr, a file under the sandbox or the
# copied tree, the GitHub files, the argv log of the stub git); status 1 when there is one.
leaks() {
  local k v hit=0
  for k in "$@"; do
    v="$(sentinel "$k")"
    if [[ "$output" == *"$v"* ]]; then echo "LEAK $k in stdout" >&2; hit=1; fi
    if [[ "${stderr:-}" == *"$v"* ]]; then echo "LEAK $k in stderr" >&2; hit=1; fi
    if grep -rlF -e "$v" "$SANDBOX" | grep -q .; then echo "LEAK $k in a file under the sandbox" >&2; hit=1; fi
    if grep -rlF --exclude=.env.local -e "$v" "$TREE" | grep -q .; then echo "LEAK $k in a file under the copied tree" >&2; hit=1; fi
    if grep -qF -- "$v" "$STUB_LOG"; then echo "LEAK $k in the argv of a stand-in" >&2; hit=1; fi
  done
  return "$hit"
}

# loaded: devsec.sh really reads every key of .env.local (so a missing leak is not a missing read).
loaded() {
  local k out
  for k in $KEYS_ALL; do
    out="$(bash -c 'source "$1"; load_local_env "$2"; printf "%s" "${LOCAL_ENV[$3]-}"' _ "$SCRIPT" "$TREE/infra/security/local/.env.local" "$k")"
    [ "$out" = "$(sentinel "$k")" ]
  done
}

@test "the search finds a value in stdout, stderr, a file, the copied tree and an argv log" {
  output="x $(sentinel GITHUB_TOKEN) y" stderr="" run ! leaks GITHUB_TOKEN
  output="" stderr="e $(sentinel GITHUB_TOKEN)" run ! leaks GITHUB_TOKEN
  output="" stderr=""
  printf '%s\n' "$(sentinel GITHUB_TOKEN)" > "$SANDBOX/a.log"
  run ! leaks GITHUB_TOKEN
  rm "$SANDBOX/a.log"
  printf '%s\n' "$(sentinel GITHUB_TOKEN)" > "$TREE/a.log"
  run ! leaks GITHUB_TOKEN
  rm "$TREE/a.log"
  echo "git $(sentinel GITHUB_TOKEN)" >> "$STUB_LOG"
  run ! leaks GITHUB_TOKEN
}

@test "safe_load_env reads every key of .env.local" {
  loaded
}

@test "bootstrap prints the build coordinates and no credential" {
  run --separate-stderr bash "$SCRIPT" bootstrap
  [ "$status" -eq 0 ]
  [[ "$output" == *"registry:        registry.example.test"* ]]
  [[ "$output" == *"project:         acme/service"* ]]
  loaded
  # shellcheck disable=SC2086 # one word per key
  leaks $KEYS_ALL
}

@test "bootstrap with DEVSEC_VERBOSE=1 shows no credential" {
  DEVSEC_VERBOSE=1 run --separate-stderr bash "$SCRIPT" bootstrap
  [ "$status" -eq 0 ]
  [[ "$output" == *"registry:        registry.example.test"* ]]
  loaded
  # shellcheck disable=SC2086 # one word per key
  leaks $KEYS_ALL
}

@test "bootstrap with DRY_RUN=true shows no credential" {
  DRY_RUN=true run --separate-stderr bash "$SCRIPT" bootstrap
  [ "$status" -eq 0 ]
  [[ "$output" == *"registry:        registry.example.test"* ]]
  loaded
  # shellcheck disable=SC2086 # one word per key
  leaks $KEYS_ALL
}

@test "bootstrap shows no credential when git fails" {
  STUB_GIT_FAILS=1 run --separate-stderr bash "$SCRIPT" bootstrap
  [ "$status" -eq 0 ]
  grep -q "^git " "$STUB_LOG"
  [[ "$output" == *"registry:        registry.example.test"* ]]
  loaded
  # shellcheck disable=SC2086 # one word per key
  leaks $KEYS_ALL
}

@test "a refused clean (no yes, no terminal) shows no credential" {
  mkdir -p "$TREE/output/security" && : > "$TREE/output/security/scan.json"
  run --separate-stderr bash "$SCRIPT" clean < /dev/null
  [ "$status" -eq 2 ]
  [[ "$output$stderr" == *"registry:        registry.example.test"* ]]
  loaded
  # shellcheck disable=SC2086 # one word per key
  leaks $KEYS_ALL
}

@test "an unknown subcommand, after .env.local is in the tree, shows no credential" {
  run --separate-stderr bash "$SCRIPT" nonsense
  [ "$status" -ne 0 ]
  [[ "$stderr$output" == *"unknown subcommand: nonsense"* ]]
  loaded
  # shellcheck disable=SC2086 # one word per key
  leaks $KEYS_ALL
}
