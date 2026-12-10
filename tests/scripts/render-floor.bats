#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# render-floor.sh — a render with fewer `kind:` documents than the floor fails, with a clear message.
# -----------------------------------------------------------------------------

setup() {
  SCRIPT="$(dirname "$BATS_TEST_DIRNAME")/../scripts/ci/render-floor.sh"
}

@test "an empty render (0 documents) fails below any floor" {
  run bash -c "printf '' | bash '$SCRIPT' 1"
  [ "$status" -eq 1 ]
  [[ "$output" == *"has 0 resources, below the floor of 1"* ]]
}

@test "a render under the floor fails and names the render" {
  run bash -c "printf 'kind: A\n---\nkind: B\n' | bash '$SCRIPT' 3 'default values'"
  [ "$status" -eq 1 ]
  [[ "$output" == *"default values has 2 resources, below the floor of 3"* ]]
}

@test "a render at the floor passes" {
  run bash -c "printf 'kind: A\n---\nkind: B\n' | bash '$SCRIPT' 2"
  [ "$status" -eq 0 ]
}

@test "indented kind: lines (a field of a resource) are not counted" {
  run bash -c "printf 'kind: A\nspec:\n  kind: B\n' | bash '$SCRIPT' 2"
  [ "$status" -eq 1 ]
}

@test "no floor given: usage error" {
  run bash "$SCRIPT" </dev/null
  [ "$status" -eq 2 ]
}
