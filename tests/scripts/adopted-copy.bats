#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# adopted-copy.bats — scripts/ci/adopted-copy.sh on a small stand-in tree: it copies what a fresh
# clone would see (a tracked file deleted from disk is left out), keeps modes, and refuses to run
# without the ruff and helm the adoption needs. adopt-e2e.bats runs it on this repository.
# -----------------------------------------------------------------------------

bats_require_minimum_version 1.5.0

setup() {
  REPO="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  S="$BATS_TEST_TMPDIR/src"
  D="$BATS_TEST_TMPDIR/copy"
  mkdir -p "$S/infra/adapt" "$S/bin" "$S/.venv/bin" "$S/.tools/bin" "$S/.tools/helm-plugins"
  printf '/.venv/\n/.tools/\n.adapt-backup/\n' > "$S/.gitignore"
  # adopt.sh's stand-in: records the ruff it was given.
  # shellcheck disable=SC2016 # expanded by the stub, not here
  printf '#!/bin/sh\necho "RUFF=$RUFF" > adopt.ran\necho "Adoption complete"\n' > "$S/infra/adapt/adopt.sh"
  printf 'one\n' > "$S/kept.txt"
  # Listed last (git lists the untracked files, then the tracked ones in order), so the copy loop's
  # last test is on a file that is gone.
  printf 'two\n' > "$S/zz-gone.txt"
  printf '#!/bin/sh\n' > "$S/bin/run.sh"
  chmod 755 "$S/bin/run.sh"
  printf '#!/bin/sh\n' > "$S/.venv/bin/ruff"
  printf '#!/bin/sh\n' > "$S/.tools/bin/helm"
  chmod +x "$S/.venv/bin/ruff" "$S/.tools/bin/helm"
  git -C "$S" init -q
  git -C "$S" add -A
  git -C "$S" -c user.name=t -c user.email=t@example.test commit -qm t
  rm "$S/zz-gone.txt"
  printf 'three\n' > "$S/untracked.txt"
}

copy() { (cd "$S" && bash "$REPO/scripts/ci/adopted-copy.sh" "$D"); }

@test "the copy holds what a fresh clone would see, with modes, and leaves out a deleted tracked file" {
  run copy
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ -f "$D/kept.txt" ] && [ -f "$D/untracked.txt" ]
  [ ! -e "$D/zz-gone.txt" ]
  [ -x "$D/bin/run.sh" ]
  [ "$(cat "$D/adopt.ran")" = "RUFF=$S/.venv/bin/ruff" ]
  [ "$(git -C "$D" log --format=%s | tr '\n' ' ')" = "adopted template " ]
}

@test "without this tree's ruff it refuses to run and copies nothing" {
  rm "$S/.venv/bin/ruff"
  run copy
  [ "$status" -eq 2 ]
  [[ "$output" == *"no ruff at $S/.venv/bin/ruff"* ]]
  [ ! -e "$D" ]
}

@test "without the pinned helm and plugin it refuses to run and copies nothing" {
  rm -r "$S/.tools/helm-plugins"
  run copy
  [ "$status" -eq 2 ]
  [[ "$output" == *"no pinned helm and plugin"* ]]
  [ ! -e "$D" ]
}

@test "the last line on stdout is 'adopted-copy: DEST' and nothing else goes there after it" {
  run --separate-stderr copy
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "adopted-copy: $D" ]
}

@test "-h and --help print the usage on stdout, no destination is exit 2, an extra argument is exit 2" {
  run --separate-stderr bash "$REPO/scripts/ci/adopted-copy.sh" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"adopted-copy.sh DEST"* ]]
  run bash "$REPO/scripts/ci/adopted-copy.sh" -h
  [ "$status" -eq 0 ]
  run --separate-stderr bash "$REPO/scripts/ci/adopted-copy.sh"
  [ "$status" -eq 2 ]
  [[ "$stderr" == *"usage"* ]]
  run bash "$REPO/scripts/ci/adopted-copy.sh" "$D" "$D.two"
  [ "$status" -eq 2 ]
}

@test "a destination that is not empty is exit 2" {
  mkdir -p "$D"
  : > "$D/file"
  run copy
  [ "$status" -eq 2 ]
  [[ "$output" == *"is not empty"* ]]
}

@test "a destination folder that cannot be read is an error, not an empty folder" {
  [ "$(id -u)" -ne 0 ] || skip "root reads any folder"
  mkdir -p "$D"
  chmod 000 "$D"
  run copy
  chmod 755 "$D"
  [ "$status" -eq 1 ]
  [[ "$output" == *"cannot read $D"* ]]
  [ ! -e "$D/kept.txt" ]
}

@test "the two commits do not depend on the user's git settings" {
  H="$BATS_TEST_TMPDIR/home"
  mkdir -p "$H/hooks" "$H/tpl/hooks"
  for hook in pre-commit commit-msg; do
    printf '#!/bin/sh\ntouch "%s/hook-ran"\nexit 1\n' "$H" > "$H/hooks/$hook"
    printf '#!/bin/sh\ntouch "%s/hook-ran"\nexit 1\n' "$H" > "$H/tpl/hooks/$hook"
  done
  chmod +x "$H"/hooks/* "$H"/tpl/hooks/*
  printf '[commit]\n\tgpgsign = true\n[gpg]\n\tprogram = false\n[core]\n\thooksPath = %s/hooks\n[init]\n\ttemplateDir = %s/tpl\n[user]\n\tname = Someone Else\n\temail = else@example.test\n' "$H" "$H" > "$H/.gitconfig"
  # shellcheck disable=SC2016 # the inner shell expands them
  run env HOME="$H" GIT_CONFIG_GLOBAL="$H/.gitconfig" GIT_AUTHOR_NAME=Other GIT_COMMITTER_NAME=Other \
    GIT_AUTHOR_EMAIL=other@example.test GIT_COMMITTER_EMAIL=other@example.test \
    bash -c 'cd "$1" && bash "$2/scripts/ci/adopted-copy.sh" "$3"' _ "$S" "$REPO" "$D"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ ! -e "$H/hook-ran" ]
  run git -C "$D" log --format='%an <%ae>|%cn <%ce>|%G?'
  [ "${lines[0]}" = "adopted-copy <adopted-copy@example.test>|adopted-copy <adopted-copy@example.test>|N" ]
  [ "${lines[1]}" = "${lines[0]}" ]
}

@test "after a failure the half-made copy stays, and stderr says where and that the next run needs an empty folder" {
  printf '#!/bin/sh\nexit 1\n' > "$S/infra/adapt/adopt.sh"
  run --separate-stderr copy
  [ "$status" -eq 1 ]
  [ -f "$D/kept.txt" ]
  [[ "$stderr" == *"$D"* && "$stderr" == *"empty"* ]]
  [ "$output" = "" ]
}

@test "a refusal before the copy starts leaves no half-made copy and no such message" {
  rm "$S/.venv/bin/ruff"
  run --separate-stderr copy
  [ "$status" -eq 2 ]
  [[ "$stderr" != *"half"* ]]
}
