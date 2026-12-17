#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# hook-run.bats — scripts/ci/hook-run.sh in a throwaway git repo: the PATH order, the exec, the hints for a
# missing tool. The system PATH is curated (stubs_path_without), so no real ruff or pnpm is reachable.
# -----------------------------------------------------------------------------

# shellcheck disable=SC2016 # stub bodies and child commands are single-quoted on purpose
bats_require_minimum_version 1.5.0

load lib/stubs

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  SCRIPT="$REPO_ROOT/scripts/ci/hook-run.sh"
  stubs_init
  GIT="$(command -v git)" LN="$(command -v ln)" CHMOD="$(command -v chmod)"
  stubs_path_without ruff pnpm
  # git is not among the curated system tools: link the real one in (PATH holds nothing else, so use the ln captured above)
  "$LN" -s "$GIT" "$BATS_TEST_TMPDIR/curated-path/git"
  export GIT_CEILING_DIRECTORIES="$BATS_TEST_TMPDIR"
  R="$BATS_TEST_TMPDIR/repo"
  mkdir -p "$R"
  git -C "$R" init -q
  R="$(cd "$R" && pwd -P)"
  cd "$R" || return 1
}

mktool() { # DIR NAME OUTPUT
  mkdir -p "$1"
  printf '#!/usr/bin/env bash\necho "%s $*"\n' "$3" > "$1/$2"
  "$CHMOD" +x "$1/$2"
}

@test "no tool argument fails with the usage text" {
  run bash "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"usage: hook-run.sh TOOL CMD..."* ]]
}

@test "a missing tool says how to get it, exit 1" {
  run bash "$SCRIPT" nosuchtool nosuchtool --version
  [ "$status" -eq 1 ]
  [ "$output" = "hook: nosuchtool not found; run: scripts/tools.sh install nosuchtool" ]
}

@test "a missing ruff points at make python-install-dev" {
  run bash "$SCRIPT" ruff ruff check
  [ "$status" -eq 1 ]
  [ "$output" = "hook: ruff not found; run: make python-install-dev" ]
}

@test "a missing pnpm points at the node and pnpm install" {
  run bash "$SCRIPT" pnpm pnpm lint
  [ "$status" -eq 1 ]
  [[ "$output" == "hook: pnpm not found; run: scripts/tools.sh install node pnpm, then pnpm --dir frontend install --frozen-lockfile" ]]
}

@test "the project venv comes first, then .tools/bin, then the caller's PATH" {
  mktool "$BATS_TEST_TMPDIR/curated-path" mytool "from-path"
  run bash "$SCRIPT" mytool mytool a
  [ "$output" = "from-path a" ]
  mktool "$R/.tools/bin" mytool "from-tools"
  run bash "$SCRIPT" mytool mytool a
  [ "$output" = "from-tools a" ]
  mktool "$R/.venv/bin" mytool "from-venv"
  run bash "$SCRIPT" mytool mytool a
  [ "$output" = "from-venv a" ]
}

@test "the command runs with its arguments, and its exit status is the hook's" {
  run bash "$SCRIPT" sh sh -c 'exit 7'
  [ "$status" -eq 7 ]
  run bash "$SCRIPT" sh sh -c 'echo "$1|$2"' _ "two words" b
  [ "$status" -eq 0 ]
  [ "$output" = "two words|b" ]
}

@test "the TOOL is looked up, but the command that runs is CMD (they may differ)" {
  mktool "$R/.tools/bin" mytool "tool"
  run bash "$SCRIPT" mytool sh -c 'echo ran'
  [ "$output" = "ran" ]
}

@test "it runs from the repo root, and pnpm's state goes under .tools, never HOME" {
  mkdir -p "$R/sub/dir"
  cd "$R/sub/dir"
  run bash "$SCRIPT" sh sh -c 'echo "$PWD"; echo "$XDG_STATE_HOME"'
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "$R" ]
  [ "${lines[1]}" = "$R/.tools/pnpm/state" ]
}

# bug: fixed in T2i: outside a git tree the hook still runs in the current directory (bash before 5.3: cd "" succeeds)
@test "outside a git tree: git's message, and the hook still runs on bash before 5.3 (bug, T2i)" {
  d="$BATS_TEST_TMPDIR/plain"
  mkdir -p "$d"
  cd "$d" || return 1
  v="$(bash -c 'echo $(( BASH_VERSINFO[0]*100 + BASH_VERSINFO[1] ))')"
  run bash "$SCRIPT" sh sh -c 'echo ran'
  [[ "$output" == *"not a git repository"* ]]
  if (( v < 503 )); then
    [ "$status" -eq 0 ]
    [[ "$output" == *"ran"* ]]
  else
    [ "$status" -ne 0 ]
    [[ "$output" != *"ran"* ]]
  fi
}
