#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# kind-up.bats — scripts/kind-up.sh against stub kind and docker that record their arguments: it creates,
# reuses or deletes the cluster fst only, always with --name fst and its own kubeconfig, and never lists
# clusters.
# -----------------------------------------------------------------------------

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  SCRIPT="$REPO_ROOT/scripts/kind-up.sh"
  B="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$B"
  export LOG="$BATS_TEST_TMPDIR/calls.log"
  : > "$LOG"
  # The only override the scripts accept, and only under the repository's .local/.
  mkdir -p "$REPO_ROOT/.local"
  KIND_DIR="$(mktemp -d "$REPO_ROOT/.local/bats-kind.XXXXXX")"
  export FST_KIND_DIR="$KIND_DIR"
  # docker inspect answers for fst-control-plane with STUB_NODE_IMAGE (empty: no such container).
  cat > "$B/docker" <<'STUB'
#!/usr/bin/env bash
echo "docker $*" >> "$LOG"
if [[ "$1" == inspect && -n "${STUB_NODE_IMAGE:-}" ]]; then echo "$STUB_NODE_IMAGE"; exit 0; fi
exit 1
STUB
  cat > "$B/kind" <<'STUB'
#!/usr/bin/env bash
echo "kind $*" >> "$LOG"
[[ -z "${STUB_KIND_FAIL-}" ]] || exit "$STUB_KIND_FAIL"
[[ -z "${STUB_KIND_TERM-}" ]] || kill -TERM "$(cat "$STUB_KIND_TERM")"
mode() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }
echo "umask $(umask)" >> "$LOG"
if [[ "$1 $2" == "create cluster" && -e "$6" ]]; then echo "before $(mode "$6")" >> "$LOG"; fi
if [[ "$*" == "get kubeconfig --name fst" && -e "$FST_KIND_DIR/kubeconfig.part" ]]; then echo "before $(mode "$FST_KIND_DIR/kubeconfig.part")" >> "$LOG"; fi
if [[ "$*" == "get kubeconfig --name fst" ]]; then echo "apiVersion: v1"; fi
if [[ "$1 $2" == "create cluster" ]]; then : > "$6"; fi
STUB
  chmod +x "$B"/*
  export PATH="$B:$PATH"
  FLOOR="$(awk -F'\t' '$1 == "floor" {print $3}' "$REPO_ROOT/tools/kind-nodes.tsv")"
  NEWEST="$(awk -F'\t' '$1 == "newest" {print $3}' "$REPO_ROOT/tools/kind-nodes.tsv")"
}

teardown() {
  rm -rf "$KIND_DIR"
  rmdir "$REPO_ROOT/.local" 2>/dev/null || true
}

@test "it creates fst with the floor node image and its own kubeconfig" {
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qx "kind create cluster --name fst --kubeconfig $KIND_DIR/kubeconfig --image $FLOOR --wait 300s" "$LOG"
}

@test "--node newest uses the newest pinned node image" {
  run bash "$SCRIPT" --node newest
  [ "$status" -eq 0 ]
  grep -qx "kind create cluster --name fst --kubeconfig $KIND_DIR/kubeconfig --image $NEWEST --wait 300s" "$LOG"
}

@test "an existing fst on the same node image is reused, and its kubeconfig rewritten" {
  STUB_NODE_IMAGE="$FLOOR" run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"reusing"* ]]
  run ! grep -q "kind create" "$LOG"
  grep -qx "kind get kubeconfig --name fst" "$LOG"
  [ "$(cat "$KIND_DIR/kubeconfig")" = "apiVersion: v1" ]
}

@test "an existing fst on another node image is refused, not recreated" {
  STUB_NODE_IMAGE="kindest/node:v1.0.0" run bash "$SCRIPT"
  [ "$status" -ne 0 ]
  [[ "$output" == *"make kind-down"* ]]
  run ! grep -q "kind create" "$LOG"
}

@test "--delete deletes fst only, with its kubeconfig, and removes the files it knows" {
  : > "$KIND_DIR/kubeconfig"
  : > "$KIND_DIR/values.yaml"
  run bash "$SCRIPT" --delete
  [ "$status" -eq 0 ]
  grep -qx "kind delete cluster --name fst --kubeconfig $KIND_DIR/kubeconfig" "$LOG"
  [ ! -e "$KIND_DIR" ]
}

@test "--delete leaves any file it did not create, and says so" {
  : > "$KIND_DIR/kubeconfig"
  : > "$KIND_DIR/notes.txt"
  run bash "$SCRIPT" --delete
  [ "$status" -eq 0 ]
  [ ! -e "$KIND_DIR/kubeconfig" ]
  [ -f "$KIND_DIR/notes.txt" ]
  [[ "$output" == *"left $KIND_DIR"* ]]
}

@test "an exported KIND_DIR is ignored: nothing is written to or deleted from it" {
  other="$BATS_TEST_TMPDIR/someone-elses-kind"
  mkdir -p "$other" && : > "$other/kubeconfig" && : > "$other/values.yaml"
  KIND_DIR="$other" run bash "$SCRIPT"
  grep -qx "kind create cluster --name fst --kubeconfig $FST_KIND_DIR/kubeconfig --image $FLOOR --wait 300s" "$LOG"
  KIND_DIR="$other" run bash "$SCRIPT" --delete
  [ -f "$other/kubeconfig" ]
  [ -f "$other/values.yaml" ]
  run ! grep -q "$other" "$LOG"
}

@test "an override outside the repository's .local/ is refused before anything runs" {
  for dir in "$BATS_TEST_TMPDIR/kind" "$REPO_ROOT/.local/../outside" "$REPO_ROOT/.local"; do
    FST_KIND_DIR="$dir" run bash "$SCRIPT" --delete
    [ "$status" -eq 2 ]
    [[ "$output" == *".local/"* ]]
  done
  [ -z "$(cat "$LOG")" ]
}

@test "no call ever lists clusters or names another one" {
  for args in "" "--node newest" "--delete"; do
    # shellcheck disable=SC2086 # the words are the arguments
    run bash "$SCRIPT" $args
    # shellcheck disable=SC2086 # the words are the arguments
    STUB_NODE_IMAGE="$FLOOR" run bash "$SCRIPT" $args
  done
  run ! grep -q "get clusters" "$LOG"
  while read -r line; do
    [[ "$line" != kind\ create* && "$line" != kind\ delete* ]] || [[ "$line" == *"--name fst --kubeconfig $KIND_DIR/kubeconfig"* ]]
  done < "$LOG"
  run ! grep -Eq "^docker (ps|stop|rm|system|container prune|image prune)" "$LOG"
}

@test "an unknown leg or option is refused before anything runs" {
  run bash "$SCRIPT" --node oldest
  [ "$status" -eq 2 ]
  run bash "$SCRIPT" --name lab
  [ "$status" -eq 2 ]
  [ -z "$(cat "$LOG")" ]
}

mode() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }

@test "a fresh run under umask 022 writes the kubeconfig under umask 077 and leaves it 600" {
  umask 022
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qx "umask 0077" "$LOG"
  [ "$(mode "$KIND_DIR/kubeconfig")" = 600 ]
}

@test "a reused cluster's kubeconfig is written under umask 077 and ends 600, a 644 .part tightened first" {
  umask 022
  : > "$KIND_DIR/kubeconfig.part"; chmod 644 "$KIND_DIR/kubeconfig.part"
  STUB_NODE_IMAGE="$FLOOR" run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qx "umask 0077" "$LOG"
  grep -qx "before 600" "$LOG"
  [ "$(mode "$KIND_DIR/kubeconfig")" = 600 ]
}

@test "an existing 644 kubeconfig is tightened to 600 before kind touches it" {
  : > "$KIND_DIR/kubeconfig"; chmod 644 "$KIND_DIR/kubeconfig"
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qx "before 600" "$LOG"
  [ "$(mode "$KIND_DIR/kubeconfig")" = 600 ]
}

@test "a KIND_DIR the script creates is 700" {
  rmdir "$KIND_DIR"
  umask 022
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(mode "$KIND_DIR")" = 700 ]
}

@test "--help prints the usage on stdout and exits 0 with no tool on PATH" {
  PATH="/usr/bin:/bin" run --separate-stderr bash "$SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ "$output" == "Usage: kind-up.sh"* ]]
  [ -z "$stderr" ]
}

@test "a missing --node value, an unknown leg and an unknown option exit 2 with their old text" {
  run bash "$SCRIPT" --node
  [ "$status" -eq 2 ]
  [[ "$output" == *"--node needs a leg"* ]]
  run bash "$SCRIPT" --node oldest
  [ "$status" -eq 2 ]
  [[ "$output" == *"no leg 'oldest' in tools/kind-nodes.tsv (floor or newest)"* ]]
  run bash "$SCRIPT" --name lab
  [ "$status" -eq 2 ]
  [[ "$output" == *"unknown option '--name' (try --help)"* ]]
  [ -z "$(cat "$LOG")" ]
}

@test "a node image mismatch exits 1 with its message" {
  STUB_NODE_IMAGE="kindest/node:v1.0.0" run bash "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"fst already runs kindest/node:v1.0.0, not the floor image $FLOOR: run make kind-down first"* ]]
}

@test "stdout is the kind-up lines only; the banner and the step table go to stderr" {
  run --separate-stderr bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$output" = "kind-up: fst is up; KUBECONFIG=$KIND_DIR/kubeconfig" ]
  [[ "$stderr" == *"kind-up"* && "$stderr" == *"cluster=fst leg=floor"* ]]
  [[ "$stderr" == *"create cluster fst"* && "$stderr" == *"1 step(s)"* ]]
  run --separate-stderr bash "$SCRIPT" --delete
  [ "$status" -eq 0 ]
  [ "$output" = "kind-up: deleted fst" ]
  [[ "$stderr" == *"delete cluster fst"* && "$stderr" == *"2 step(s)"* ]]
}

@test "a failing kind keeps its exit code, names the line, and fails the step" {
  STUB_KIND_FAIL=7 run bash "$SCRIPT"
  [ "$status" -eq 7 ]
  [[ "$output" == *"failed at kind-up:"*"(exit 7): kind create cluster"* ]]
  [[ "$output" == *"create cluster fst"*"(exit"* ]]
}

@test "the step table prints exactly once, on success, on a failure and on a TERM" {
  headers() { grep -cE '^step +result +time' <<<"$1" || true; }
  run --separate-stderr bash "$SCRIPT"
  [ "$(headers "$stderr")" -eq 1 ]
  STUB_KIND_FAIL=7 run --separate-stderr bash "$SCRIPT"
  [ "$(headers "$stderr")" -eq 1 ]
  # shellcheck disable=SC2016 # expanded by the inner bash: its own pid is what the stub signals
  STUB_KIND_TERM="$BATS_TEST_TMPDIR/pid" run --separate-stderr bash -c 'echo $$ > "$STUB_KIND_TERM"; exec bash "$0"' "$SCRIPT"
  [ "$status" -eq 143 ]
  [ "$(headers "$stderr")" -eq 1 ]
}
