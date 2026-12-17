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

# The octal mode of a path (GNU stat, else BSD stat).
_mode() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }

@test "the output dir is mode 750, never world-writable" {
  run bash "$SCRIPT" "$OUT" "$BATS_TEST_TMPDIR"
  [ "$status" -eq 0 ]
  [ "$(_mode "$OUT/dast")" = "750" ]
}

@test "an output dir left at 777 by an older run is tightened to 750" {
  mkdir -p "$OUT/dast"
  chmod 777 "$OUT/dast"
  run bash "$SCRIPT" "$OUT" "$BATS_TEST_TMPDIR"
  [ "$status" -eq 0 ]
  [ "$(_mode "$OUT/dast")" = "750" ]
}

@test "the script no longer opens the dir with a+rwx" {
  run ! grep -Eq 'chmod[[:space:]]+(a\+rwx|777|0777)' "$SCRIPT"
}

@test "ZAP runs as the caller's uid:gid" {
  run bash "$SCRIPT" "$OUT" "$BATS_TEST_TMPDIR"
  [ "$status" -eq 0 ]
  stub_called "--user $(id -u):$(id -g) "
  stub_called "-e HOME=/tmp "
}

@test "the target app is published on 127.0.0.1 only" {
  run bash "$SCRIPT" "$OUT" "$BATS_TEST_TMPDIR"
  [ "$status" -eq 0 ]
  stub_called "docker run -d --name dast-target -p 127.0.0.1:8000:8000 demo:1"
}

@test "DAST_PORT only changes the host side of the published port" {
  DAST_PORT=9123 run bash "$SCRIPT" "$OUT" "$BATS_TEST_TMPDIR"
  [ "$status" -eq 0 ]
  stub_called "-p 127.0.0.1:9123:8000 demo:1"
}

@test "control: a path registered with the library is removed on a normal exit" {
  MARK="$BATS_TEST_TMPDIR/marker"
  : > "$MARK"
  run bash -c 'source "$1/_helpers.sh"; lib_cleanup_register "$2"' _ "$(dirname "$SCRIPT")$([[ "$SCRIPT" == */local/* ]] && echo /..)" "$MARK"
  [ "$status" -eq 0 ]
  [ ! -e "$MARK" ]
}

@test "the EXIT teardown joins the library's cleanup registry: a registered path is removed" {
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
  [ ! -e "$MARK" ]
  stub_called "docker rm -f dast-target"
}

@test "the app container is removed when ZAP fails with a tool error" {
  stub docker '
case "$1" in
  info) exit 0 ;;
  run) for a in "$@"; do [ "$a" = --rm ] && exit 3; done; exit 0 ;;
esac'
  run bash "$SCRIPT" "$OUT" "$BATS_TEST_TMPDIR"
  [ "$status" -eq 1 ]
  stub_called "docker rm -f dast-target"
}

@test "the app container is removed on TERM, and the exit code is 143" {
  stub docker '
case "$1" in
  info) exit 0 ;;
  run) for a in "$@"; do [ "$a" = --rm ] && kill -TERM "$PPID"; done; exit 0 ;;
esac'
  run bash "$SCRIPT" "$OUT" "$BATS_TEST_TMPDIR"
  [ "$status" -eq 143 ]
  stub_called "docker rm -f dast-target"
}
