#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# scan-dast-pins.bats -- characterization tests (T1c, "tests" tag) that pin today's
# known weaknesses in infra/security/local/scan-dast.sh (infra B9, B12), so the T2g
# fix shows as a red test to update. scan-dast.bats pins the verdicts and the
# teardown; this file adds only the output dir mode, the published port and the
# EXIT trap. A stub docker answers the app start and the ZAP run; a stub curl is
# the health probe. No docker, no network, no wait (the app is healthy at once).
# -----------------------------------------------------------------------------

# shellcheck disable=SC2016 # stub bodies and fixtures are single-quoted on purpose
bats_require_minimum_version 1.5.0

load ../../../../tests/scripts/lib/stubs

setup() {
  SCRIPT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)/scan-dast.sh"
  stubs_init
  export LIB_TS=0 NO_COLOR=1
  stub_nosleep
  OUT="$BATS_TEST_TMPDIR/out"
  mkdir -p "$OUT"
  export DAST_TARGET_IMAGE="demo:1" SECURITY_DAST_HEALTH_DELAY_SECONDS=0
  unset DAST_PORT DAST_TARGET_RUNNING DAST_ZAP_CONTAINER
  stub curl
  # docker: info and the app start succeed; the ZAP run writes an empty report named by -J into the -v source dir.
  stub docker '
case "$1" in
  info) exit 0 ;;
  run)
    src=""; json=""
    for ((i = 1; i <= $#; i++)); do
      case "${!i}" in -v) j=$((i + 1)); src="${!j%%:*}" ;; -J) j=$((i + 1)); json="${!j}" ;; esac
    done
    [[ -n "$json" ]] && printf "{\"site\":[]}" > "$src/$json"
    exit 0 ;;
esac'
}

@test "the output dir is left world-writable (mode 777)" { # bug: fixed in T2g (infra B12: mode 0750)
  run bash "$SCRIPT" "$OUT" "$BATS_TEST_TMPDIR"
  [ "$status" -eq 0 ]
  [ "$(stat -c %a "$OUT/dast")" = "777" ]
}

@test "the target app is published on all interfaces" { # bug: fixed in T2g (infra B12: 127.0.0.1 only)
  run bash "$SCRIPT" "$OUT" "$BATS_TEST_TMPDIR"
  [ "$status" -eq 0 ]
  stub_called "docker run -d --name dast-target -p 8000:8000 demo:1"
}

@test "DAST_PORT only changes the host side of the published port" {
  DAST_PORT=9123 run bash "$SCRIPT" "$OUT" "$BATS_TEST_TMPDIR"
  [ "$status" -eq 0 ]
  stub_called "-p 9123:8000 demo:1"
}

@test "control: a path registered with the library is removed on a normal exit" {
  MARK="$BATS_TEST_TMPDIR/marker"
  : > "$MARK"
  run bash -c 'source "$1/_helpers.sh"; lib_cleanup_register "$2"' _ "$(dirname "$SCRIPT")$([[ "$SCRIPT" == */local/* ]] && echo /..)" "$MARK"
  [ "$status" -eq 0 ]
  [ ! -e "$MARK" ]
}

@test "the EXIT trap replaces the library's cleanup registry: a registered path survives" { # bug: fixed in T2g (infra B9)
  # A copy of the script with one line added after the library is sourced registers a marker the way a
  # library caller would; the original stays untouched.
  C="$BATS_TEST_TMPDIR/copy"
  mkdir -p "$C/local"
  SEC="$(dirname "$SCRIPT")/.."
  ln -s "$SEC/_helpers.sh" "$C/_helpers.sh"
  ln -s "$SEC/config.yaml" "$C/config.yaml"
  MARK="$BATS_TEST_TMPDIR/marker"
  : > "$MARK"
  sed "s#^trap 'trap_err' ERR\$#&\nlib_cleanup_register \"$MARK\"#" "$SCRIPT" > "$C/local/scan-dast.sh"
  grep -q "lib_cleanup_register" "$C/local/scan-dast.sh"
  run bash "$C/local/scan-dast.sh" "$OUT" "$BATS_TEST_TMPDIR"
  [ "$status" -eq 0 ]
  [ -e "$MARK" ]
}
