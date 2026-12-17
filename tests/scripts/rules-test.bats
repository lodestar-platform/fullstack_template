#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# rules-test.bats — scripts/ci/rules-test.sh against stub helm, yq and promtool and a temp chart directory: the
# tool and test-file checks, the helm and promtool argv per monitoring flavour, the failure paths, the clean-up.
# -----------------------------------------------------------------------------

# shellcheck disable=SC2016 # stub bodies are single-quoted on purpose
bats_require_minimum_version 1.5.0

load lib/stubs

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  SCRIPT="$REPO_ROOT/scripts/ci/rules-test.sh"
  stubs_init
  stub helm '[[ -z "${STUB_HELM_FAIL:-}" ]] || exit 1; echo "kind: PrometheusRule"'
  # yq: the group count is $STUB_GROUPS (default 2); every other call prints a rule-file stand-in
  stub yq 'if [[ "$*" == *"groups | length"* ]]; then echo "${STUB_GROUPS:-2}"; else echo "groups: []"; fi'
  stub promtool '[[ "$*" != "${STUB_PROMTOOL_FAIL:-no match}"* ]] || exit 3'
  export TMPDIR="$BATS_TEST_TMPDIR/tmp"
  mkdir -p "$TMPDIR"
  CHART="$BATS_TEST_TMPDIR/chart"
  mkdir -p "$CHART/tests/rules/gmp"
  : > "$CHART/tests/rules/a.test.yaml"
  : > "$CHART/tests/rules/gmp/g.test.yaml"
  export CHART
}

@test "a missing tool is named with the install hint, exit 1" {
  stubs_path_without promtool
  run bash "$SCRIPT"
  [ "$status" -eq 1 ]
  [ "$output" = "rules-test: promtool is required (scripts/tools.sh install helm4 promtool yq)" ]
}

@test "a chart without rule unit tests is refused, naming the directory" {
  rm "$CHART"/tests/rules/a.test.yaml
  run bash "$SCRIPT"
  [ "$status" -eq 1 ]
  [ "$output" = "rules-test: no rule unit tests in $CHART/tests/rules" ]
  run ! stub_called "helm"
}

@test "both flavours are rendered, checked and unit-tested, and the runs are counted" {
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "rules-test: the rules of both flavours pass promtool check and 3 unit-test file runs" ]
  stub_called "helm template svc $CHART -n app --set monitoring.prometheusRule=true --set monitoring.alerts.certificateExpiry.enabled=true"
  stub_called "--set monitoring.flavour=gmp --set monitoring.gmp.clusterRules.enabled=true"
  [ "$(grep -c '^helm template' "$STUB_LOG")" -eq 2 ]
  [ "$(grep -c '^promtool check rules ' "$STUB_LOG")" -eq 2 ]
  grep -q '^promtool test rules ./a.test.yaml$' "$STUB_LOG"
  grep -q '^promtool test rules ./a.test.yaml ./g.test.yaml$' "$STUB_LOG"
  [[ "$output" == *"== prometheus-operator: promtool check rules"* ]]
  [[ "$output" == *"== gmp: promtool test rules"* ]]
}

@test "the work directory is removed on exit" {
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ -z "$(ls -A "$TMPDIR")" ]
}

@test "a failed render names the flavour, exit 1" {
  STUB_HELM_FAIL=1 run bash "$SCRIPT"
  [ "$status" -eq 1 ]
  [ "$output" = "rules-test: prometheus-operator: the render failed" ]
  [ -z "$(ls -A "$TMPDIR")" ]
}

@test "a render with no rule group is refused" {
  STUB_GROUPS=0 run bash "$SCRIPT"
  [ "$status" -eq 1 ]
  [ "$output" = "rules-test: prometheus-operator: the render holds no rule group" ]
  run ! stub_called "promtool"
}

@test "a promtool failure is the verdict, with its own status, before the next flavour" {
  STUB_PROMTOOL_FAIL="check rules" run bash "$SCRIPT"
  [ "$status" -eq 3 ]
  [ "$(grep -c '^helm template' "$STUB_LOG")" -eq 1 ]
}
