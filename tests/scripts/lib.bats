#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# lib.bats — scripts/lib/common.sh sourced directly: logging (streams, colour, timestamps), die, the ERR reporter,
# banners, pre-flight checks, run/run_sh and confirm, the .env loader, masking, the Helm namespace helpers and
# lib_wait. Each case runs in its own bash with the library sourced; nothing here reaches a tool but stubs.
# -----------------------------------------------------------------------------

# shellcheck disable=SC2030,SC2031 # each @test is its own subshell; the exports are meant to stay inside it
# shellcheck disable=SC2016 # stub bodies and library snippets are single-quoted on purpose: the stub or the child bash expands them
bats_require_minimum_version 1.5.0

load lib/stubs

# The release is the name in project.yaml, an adopter's own in a copy; the stubs read it too.
PROJECT="$(sed -n 's/^name: *\([A-Za-z0-9._-]*\).*/\1/p' "${BATS_TEST_DIRNAME}/../../project.yaml")"
export PROJECT

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  LIB="${REPO_ROOT}/scripts/lib/common.sh"
  export LIB
  # The lock directory is named after the project.
  PROJECT="$(sed -n 's/^name: //p' "${REPO_ROOT}/project.yaml")"
  stubs_init
  stub_id_nonroot
  export NO_COLOR=1 LIB_TS=0
  export LC_ALL=C.UTF-8
  unset GITHUB_ACTIONS GITHUB_STEP_SUMMARY
  unset DEPLOY_REQUEST_TIMEOUT_SECONDS
  unset DRY_RUN HELM_RELEASE DEPLOY_RELEASE LIB_ASSUME_YES LIB_SERVICES_YAML LIB_CHART_DIR _LIB_SOURCED
}

# libs CODE... — as lib, under the strict mode scripts use: set -Eeuo pipefail and a trap on ERR.
libs() { bash -c 'set -Eeuo pipefail; lib=$1; code=$2; shift 2; source "$lib"; trap "echo ERR-TRAP >&2" ERR; eval "$code"' _ "${LIB}" "$@"; }

# lib CODE... — run bash code with the library sourced.
lib() { bash -c 'lib=$1; code=$2; shift 2; source "$lib"; eval "$code"' _ "${LIB}" "$@"; }

@test "bash older than 4 gets one clear line and exit 2, before anything else in the library runs" {
  # BASH_VERSINFO is read-only, so a copy of the library with a threshold no bash meets stands in for bash 3.2.
  sed 's/-lt 4 \]/-lt 99 ]/' "${LIB}" > "${BATS_TEST_TMPDIR}/common-bash3.sh"
  run --separate-stderr bash -c 'source "$1"; echo not-reached' tool.sh "${BATS_TEST_TMPDIR}/common-bash3.sh"
  [ "${status}" -eq 2 ]
  [ -z "${output}" ]
  [[ "${stderr}" == "tool.sh: needs bash 4 or newer, this is bash "*"brew install bash, then run it with that bash)" ]]
  [ "$(wc -l <<<"${stderr}")" -eq 1 ]
  # a shell that has no BASH_VERSION (zsh) must not leave the version empty
  run --separate-stderr bash -c 'BASH_VERSION=; source "$1"' tool.sh "${BATS_TEST_TMPDIR}/common-bash3.sh"
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == "tool.sh: needs bash 4 or newer, this is a shell that is not bash (on macOS"* ]]
}

@test "sourcing twice is idempotent and sourcing defines nothing on stdout" {
  run lib 'source "$LIB"; source "$LIB"; echo ok'
  [ "${status}" -eq 0 ]
  [ "${output}" = "ok" ]
}

@test "the paths resolve from the library's own location, and LIB_SERVICES_YAML / LIB_CHART_DIR can be overridden" {
  run lib 'echo "$LIB_DIR|$LIB_REPO_ROOT|$LIB_SERVICES_YAML|$LIB_CHART_DIR"'
  [[ "${output}" == "${REPO_ROOT}/scripts|${REPO_ROOT}|${REPO_ROOT}/scripts/services.yaml|${REPO_ROOT}/charts/"* ]]
  LIB_SERVICES_YAML=/x/s.yaml LIB_CHART_DIR=/x/c run lib 'echo "$LIB_SERVICES_YAML|$LIB_CHART_DIR"'
  [ "${output}" = "/x/s.yaml|/x/c" ]
}

@test "log_step, log_info, log_meta and log_ok print their glyph on stdout" {
  run --separate-stderr lib 'log_step a; log_info b; log_meta c; log_ok d'
  [ "${status}" -eq 0 ]
  [ "${output}" = $'▶  a\nℹ  b\n▸  c\n✅ d' ]
  [ -z "${stderr}" ]
}

@test "log_warn and log_err print on stderr only" {
  run --separate-stderr lib 'log_warn w; log_err e'
  [ -z "${output}" ]
  [ "${stderr}" = $'⚠  w\n❌ e' ]
}

@test "NO_COLOR, a pipe or a dumb terminal gives no escape codes" {
  run lib 'log_ok x'
  [[ "${output}" != *$'\033'* ]]
  NO_COLOR='' TERM=xterm run lib 'log_ok x'
  [[ "${output}" != *$'\033'* ]]
}

@test "LIB_TS=1 puts HH:MM:SSZ before the glyph and LIB_TS=0 does not" {
  LIB_TS=1 run lib 'log_info x'
  [[ "${output}" =~ ^[0-9]{2}:[0-9]{2}:[0-9]{2}Z\ ℹ\ \ x$ ]]
  LIB_TS=0 run lib 'log_info x'
  [ "${output}" = "ℹ  x" ]
}

@test "die counts a LIB_EXIT of 0, or one that is no whole number from 1 to 255, as 1" {
  local x
  for x in 0 abc "" 256 -1 1.5 007 " 3"; do
    LIB_EXIT="${x}" run lib 'die boom'
    [ "${status}" -eq 1 ] || { echo "LIB_EXIT='${x}' gave ${status}"; return 1; }
  done
  LIB_EXIT=255 run lib 'die boom'
  [ "${status}" -eq 255 ]
}

@test "a LIB_EXIT of 0, 256 or a word never makes a refusal exit 0: the caller's own default stands" {
  local x
  for x in 0 256 abc; do
    LIB_EXIT="${x}" run lib 'die boom'
    [ "${status}" -eq 1 ] || { echo "die with LIB_EXIT=${x} gave ${status}"; return 1; }
    LIB_EXIT="${x}" DEPLOY_REQUEST_TIMEOUT_SECONDS=bad run lib 'need_request_limit'
    [ "${status}" -eq 2 ] || { echo "need_request_limit with LIB_EXIT=${x} gave ${status}"; return 1; }
    LIB_EXIT="${x}" run -127 lib 'need_cmd fx-no-such-a'
    [ "${status}" -eq 127 ] || { echo "need_cmd with LIB_EXIT=${x} gave ${status}"; return 1; }
    LIB_EXIT="${x}" run lib 'declare -A ENVV=(); require_env_keys A'
    [ "${status}" -eq 2 ] || { echo "require_env_keys with LIB_EXIT=${x} gave ${status}"; return 1; }
  done
}

@test "die logs on stderr and exits 1, or with LIB_EXIT" {
  run --separate-stderr lib 'die boom'
  [ "${status}" -eq 1 ]
  [ "${stderr}" = "❌ boom" ]
  LIB_EXIT=7 run lib 'die boom'
  [ "${status}" -eq 7 ]
}

@test "lib_err_trap reports script, line, exit code and command, with defaults for missing fields" {
  run lib 'lib_err_trap s 12 "false x" 3'
  [ "${output}" = "❌ failed at s:12 (exit 3): false x" ]
  run lib 'lib_err_trap'
  [ "${output}" = "❌ failed at <script>:? (exit 0): <unknown>" ]
}

@test "lib_err_trap names the first frame outside the library and the wrapper's expanded, quoted, redacted argv" {
  cat > "${BATS_TEST_TMPDIR}/scr.sh" <<'EOS'
set -Eeuo pipefail
source "$LIB"
trap 'lib_err_trap "scr" "${LINENO}" "${BASH_COMMAND}" "$?"' ERR
redact_add hunter22
set +e
run false "a b" hunter22
run false
false
EOS
  run --separate-stderr bash "${BATS_TEST_TMPDIR}/scr.sh"
  [[ "${stderr}" == *"failed at scr:6 (exit 1): false a\\ b ***"* ]]
  [[ "${stderr}" == *"failed at scr:7 (exit 1): false"* ]]
  [[ "${stderr}" == *"failed at scr:8 (exit 1): false"* ]]
  [[ "${stderr}" != *'"$@"'* ]]
  [[ "${stderr}" != *hunter22* ]]
}

# fixture BODY... — a script at $BATS_TEST_TMPDIR/fx/scripts/x.sh with its own copy of the library, the strict header and the
# ERR trap exactly as scripts/k8s-env.sh installs them; BODY lines follow (the first is line 8).
fixture() {
  mkdir -p "${BATS_TEST_TMPDIR}/fx/scripts/lib"
  cp "${LIB}" "${BATS_TEST_TMPDIR}/fx/scripts/lib/common.sh"
  {
    printf '%s\n' '#!/usr/bin/env bash' 'set -Eeuo pipefail' 'set -o errtrace' '' \
      'source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"' \
      "trap 'lib_err_trap \"x\" \"\${LINENO}\" \"\${BASH_COMMAND}\" \"\$?\"' ERR" ''
    printf '%s\n' "$@"
  } > "${BATS_TEST_TMPDIR}/fx/scripts/x.sh"
  chmod +x "${BATS_TEST_TMPDIR}/fx/scripts/x.sh"
}

@test "lib_err_trap finds the caller's frame however the script was started: ./path, bash path, absolute path" {
  fixture 'run false'
  cd "${BATS_TEST_TMPDIR}/fx"
  run --separate-stderr ./scripts/x.sh
  [ "${stderr}" = "❌ failed at x:8 (exit 1): false" ]
  run --separate-stderr bash scripts/x.sh
  [ "${stderr}" = "❌ failed at x:8 (exit 1): false" ]
  run --separate-stderr "${BATS_TEST_TMPDIR}/fx/scripts/x.sh"
  [ "${stderr}" = "❌ failed at x:8 (exit 1): false" ]
}

@test "lib_err_trap keeps the caller's frame after the script cds elsewhere (started by a relative path)" {
  fixture 'cd /' 'run false'
  cd "${BATS_TEST_TMPDIR}/fx/scripts"
  run --separate-stderr ./x.sh
  [ "${stderr}" = "❌ failed at x:9 (exit 1): false" ]
}

@test "lib_err_trap: run fn, where fn's own run succeeds and fn then fails, never reports \"\$@\"" {
  fixture 'set +e' 'fn() { run true; false; }' 'run fn'
  run --separate-stderr "${BATS_TEST_TMPDIR}/fx/scripts/x.sh"
  [[ "${stderr}" == *"failed at x:9 (exit 1): false"* ]]
  [[ "${stderr}" == *"failed at x:10 (exit 1): false"* ]]
  [[ "${stderr}" != *'"$@"'* ]]
}

@test "lib_err_trap redacts each wrapper argument before quoting: a value with a space, !, \$, & and * is masked" {
  fixture "redact_add 'pa ss!w\$o&r*d'" "run false 'pa ss!w\$o&r*d' keep"
  run --separate-stderr "${BATS_TEST_TMPDIR}/fx/scripts/x.sh"
  [ "${stderr}" = "❌ failed at x:9 (exit 1): false *** keep" ]
}

@test "lib_err_trap does not print a stale wrapper argv, and run_sh prints its argv, not bash -c \"\$*\"" {
  fixture 'set +e' 'w() { "$@"; }' 'run true' 'w false' 'run false aa; w false' "run_sh 'exit 3'"
  run --separate-stderr "${BATS_TEST_TMPDIR}/fx/scripts/x.sh"
  [[ "${stderr}" == *'(exit 1): "$@"'* ]]
  [[ "${stderr}" == *"failed at x:13 (exit 3): bash -c exit\\ 3"* ]]
  [[ "${stderr}" != *'(exit 1): true'* ]]
  [[ "${stderr}" != *'bash -c "$*"'* ]]
  [[ "${stderr}" == *"failed at x:11 (exit 1): \"\$@\""* ]]
  [[ "${stderr}" == *"failed at x:12 (exit 1): false aa"* ]]
}

@test "line stamps are UTC HH:MM:SSZ" {
  LIB_TS=1 run lib 'log_info hi'
  [[ "${output}" =~ ^[0-9]{2}:[0-9]{2}:[0-9]{2}Z\ ℹ ]]
}

@test "lib_now is a UTC ISO-8601 stamp and lib_clock is HH:MM:SS" {
  run lib 'lib_now'
  [[ "${output}" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]
  run lib 'lib_clock'
  [[ "${output}" =~ ^[0-9]{2}:[0-9]{2}:[0-9]{2}$ ]]
}

@test "lib_banner frames a title with a 60-wide bar; a subtitle adds a line and the time" {
  bar="$(printf '━%.0s' $(seq 1 60))"
  run lib 'lib_banner T'
  [ "${output}" = $'┏━ T '"${bar}"$'\n┗'"${bar}" ]
  run lib 'lib_banner T sub'
  [ "${lines[0]}" = "┏━ T ${bar}" ]
  [ "${lines[1]}" = "┃ sub" ]
  [[ "${lines[2]}" =~ ^┗${bar}\ [0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]
}

@test "lib_sep pads the label to the banner width" {
  run lib 'lib_sep abc'
  [ "${output}" = "━━━ abc $(printf '━%.0s' $(seq 1 53))" ]
}

@test "need_cmd passes for present commands and names every missing one" {
  run lib 'need_cmd bash sed'
  [ "${status}" -eq 0 ]
  run -127 lib 'need_cmd bash fx-no-such-a fx-no-such-b'
  [ "${lines[0]}" = "❌ missing required command(s): fx-no-such-a fx-no-such-b" ]
  [ "${#lines[@]}" -eq 2 ]
  [[ "${lines[1]}" == *"scripts/tools.sh install <name>"*"package manager"* ]]
}

@test "need_cmd honours LIB_EXIT, and exits 127 when it is unset" {
  LIB_EXIT=3 run lib 'need_cmd fx-no-such-a'
  [ "${status}" -eq 3 ]
  run -127 lib 'unset LIB_EXIT; need_cmd fx-no-such-a'
  local x
  for x in 0 256 abc; do
    LIB_EXIT="${x}" run -127 lib 'need_cmd fx-no-such-a'
    [ "${status}" -eq 127 ] || { echo "LIB_EXIT=${x} gave ${status}"; return 1; }
    [ "${lines[0]}" = "❌ missing required command(s): fx-no-such-a" ]
    [[ "${lines[1]}" == *"package manager"* ]]
  done
}

@test "require_env_keys honours LIB_EXIT, and exits 2 when it is unset" {
  LIB_EXIT=3 run lib 'declare -A ENVV=(); require_env_keys A'
  [ "${status}" -eq 3 ]
  run lib 'unset LIB_EXIT; declare -A ENVV=(); require_env_keys A'
  [ "${status}" -eq 2 ]
}

@test "refuse_arg prints an option's name when it has the form of one, never any other text; always exit 2" {
  run lib 'refuse_arg --bogus=SECRET'
  [ "${status}" -eq 2 ]
  [ "${output}" = "❌ unknown option '--bogus' (try --help)" ]
  run lib 'refuse_arg -x'
  [ "${output}" = "❌ unknown option '-x' (try --help)" ]
  for w in SECRET "--bad word=SECRET" -xy "" "x=--opt"; do
    run lib 'refuse_arg "$1"' "${w}"
    [ "${status}" -eq 2 ]
    [ "${output}" = "❌ unexpected argument (its text is not printed; try --help)" ]
  done
  local x
  for x in 5 0 abc; do LIB_EXIT=${x} run lib 'refuse_arg --bogus'; [ "${status}" -eq 2 ]; done
}

@test "need_label accepts a DNS-1123 label and refuses anything else without printing it; always exit 2" {
  run lib 'need_label release my-app-1; echo ok'
  [ "${output}" = ok ]
  for w in "" My_App -x x- "a,b=SECRET" "$(printf 'a%.0s' {1..64})"; do
    run lib 'need_label --env "$1"' "${w}"
    [ "${status}" -eq 2 ]
    [ "${output}" = "❌ --env must be a DNS-1123 label (lowercase letters, digits and -, at most 63; the text given is not printed)" ]
  done
  local x
  for x in 5 0 abc; do LIB_EXIT=${x} run lib 'need_label x BAD'; [ "${status}" -eq 2 ]; done
}

# A kubectl that answers like an API server: the version document.
stub_kube_answer() { stub kubectl 'echo "{\"gitVersion\":\"v1.30.0\"}"'; }

@test "require_kube makes one bounded request: get --raw /version with the limit, never cluster-info" {
  stub_kube_answer
  stub timeout 'shift 4; exec "$@"'   # logs its own arguments; the real one runs the same way
  run lib 'unset DEPLOY_REQUEST_TIMEOUT_SECONDS; require_kube'
  [ "${status}" -eq 0 ]
  [ "$(cat "${STUB_LOG}")" = "timeout --foreground -k 5 1 true
timeout --foreground -k 5 35 kubectl --request-timeout=30s get --raw /version
kubectl --request-timeout=30s get --raw /version" ]   # the probe, then the call
  : > "${STUB_LOG}"
  DEPLOY_REQUEST_TIMEOUT_SECONDS=7 run lib 'require_kube'
  [ "${status}" -eq 0 ]
  [ "$(sed -n 2p "${STUB_LOG}")" = "timeout --foreground -k 5 12 kubectl --request-timeout=7s get --raw /version" ]
}

@test "require_kube without timeout on PATH calls kubectl as before" {
  stub_kube_answer
  stubs_path_without timeout
  run bash -c 'source "$1"; require_kube; echo passed' _ "${LIB}"
  [ "${status}" -eq 0 ]
  [ "${output}" = passed ]
  [ "$(cat "${STUB_LOG}")" = "kubectl --request-timeout=30s get --raw /version" ]
}

@test "require_kube with a timeout that has no --foreground (BusyBox) still passes against a healthy cluster" {
  stub_kube_answer
  stub timeout 'echo "timeout: unrecognized option: foreground" >&2; exit 125'
  run lib 'require_kube; echo passed'
  [ "${status}" -eq 0 ]
  [ "${output}" = passed ]
  [ "$(tail -n1 "${STUB_LOG}")" = "kubectl --request-timeout=30s get --raw /version" ]
}

@test "require_kube keeps the guard when the probe of timeout itself times out (124)" {
  stub_kube_answer
  stub timeout 'if [[ "$*" == *" true" ]]; then exit 124; fi; shift 4; exec "$@"'
  run lib 'require_kube; echo passed'
  [ "${status}" -eq 0 ]
  [ "${output}" = passed ]
  grep -qx "timeout --foreground -k 5 35 kubectl --request-timeout=30s get --raw /version" "${STUB_LOG}"
}

@test "require_kube ends after the limit plus 5 seconds when kubectl sits in a sign-in that ignores its limit and its input" {
  stub kubectl 'exec sleep 60'
  SECONDS=0
  DEPLOY_REQUEST_TIMEOUT_SECONDS=1 run lib 'require_kube'
  [ "${status}" -eq 1 ]
  [ "${SECONDS}" -le 10 ]
  [[ "${output}" == *"did not answer within 1 seconds or refused the request (a sign-in that needs you also ends here)"* ]]
}

@test "require_kube refuses an answer that is no Kubernetes version document, and never prints it" {
  local body
  for body in ok "<html>MARK-91c2</html>" ""; do
    stub kubectl 'printf %s "$STUB_BODY"'
    STUB_BODY="${body}" run lib 'require_kube'
    [ "${status}" -eq 1 ]
    [[ "${output}" == "❌ the address answers but is no Kubernetes API (no gitVersion in the answer); run kubectl get --raw /version to see what answers. Is the right context set?" ]]
  done
}

@test "require_kube does not use cluster-info, and says what to run when the cluster does not answer" {
  stub kubectl 'case "$*" in *cluster-info*) echo "{\"gitVersion\":\"v1\"}"; exit 0 ;; esac; echo "Unable to connect to the server: dial tcp 192.0.2.9:6443 (fx-secret)" >&2; exit 1'
  DEPLOY_REQUEST_TIMEOUT_SECONDS=9 run lib 'require_kube'
  [ "${status}" -eq 1 ]
  [[ "${output}" == "❌ the Kubernetes cluster did not answer within 9 seconds or refused the request (a sign-in that needs you also ends here); run kubectl get --raw /version to see why. Are credentials/context set?" ]]
  [[ "${output}" != *192.0.2.9* && "${output}" != *fx-secret* ]]
  [ "$(wc -l < "${STUB_LOG}")" -eq 1 ]   # one call, and the stub asked for no cluster-info
  stubs_path_without kubectl
  run -127 bash -c 'source "$1"; require_kube' _ "${LIB}"
  [ "${lines[0]}" = "❌ missing required command(s): kubectl" ]
}

@test "require_kube never waits for input: a kubectl that asks a question gets an empty stdin" {
  stub kubectl 'read -r _ || exit 1; exit 0'
  mkfifo "${BATS_TEST_TMPDIR}/silent"
  exec 7<>"${BATS_TEST_TMPDIR}/silent"
  run timeout 10 bash -c 'source "$1"; require_kube' _ "${LIB}" <&7
  exec 7<&-
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"did not answer within 30 seconds"* ]]
}

@test "require_kube refuses a bad request limit before any kubectl call" {
  stub kubectl 'exit 0'
  local v
  for v in abc "" -1 0 1.5 08; do
    DEPLOY_REQUEST_TIMEOUT_SECONDS="${v}" run lib 'require_kube'
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"DEPLOY_REQUEST_TIMEOUT_SECONDS must be a positive whole number of seconds"* ]]
    [ ! -s "${STUB_LOG}" ]
  done
}

@test "need_request_limit: default 30 when unset, the value kept, the text printed or not, LIB_EXIT honoured" {
  run lib 'unset DEPLOY_REQUEST_TIMEOUT_SECONDS; need_request_limit; echo "$DEPLOY_REQUEST_TIMEOUT_SECONDS"'
  [ "${status}" -eq 0 ]; [ "${output}" = 30 ]
  DEPLOY_REQUEST_TIMEOUT_SECONDS=12 run lib 'need_request_limit; echo "$DEPLOY_REQUEST_TIMEOUT_SECONDS"'
  [ "${output}" = 12 ]
  DEPLOY_REQUEST_TIMEOUT_SECONDS=zz run lib 'need_request_limit'
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"(no leading zero), not 'zz'; unset it for the default 30" ]]
  DEPLOY_REQUEST_TIMEOUT_SECONDS=zz run lib 'need_request_limit --no-text'
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"(no leading zero; the text given is not printed); unset it for the default 30" ]]
  [[ "${output}" != *zz* ]]
  DEPLOY_REQUEST_TIMEOUT_SECONDS=zz LIB_EXIT=5 run lib 'need_request_limit'
  [ "${status}" -eq 5 ]
}

@test "assert_non_root passes for a user and refuses root" {
  run lib 'assert_non_root'
  [ "${status}" -eq 0 ]
  STUB_UID=0 run lib 'assert_non_root'
  [ "${status}" -eq 1 ]
  [ "${output}" = "❌ refusing to run as root (drop privileges or use a user account)" ]
}

@test "run executes the command, and under DRY_RUN=true prints it and executes nothing" {
  run lib 'run printf "%s|" a b'
  [ "${output}" = "a|b|" ]
  DRY_RUN=true run lib 'run touch "$1"' "${BATS_TEST_TMPDIR}/t"
  [[ "${output}" == "⇢ touch "* ]]
  [ ! -e "${BATS_TEST_TMPDIR}/t" ]
}

@test "run passes a failing command's status through" {
  run lib 'run false'
  [ "${status}" -eq 1 ]
}

@test "run_sh runs a shell snippet, and under DRY_RUN=true prints it" {
  run lib 'run_sh "echo a; echo b"'
  [ "${output}" = $'a\nb' ]
  DRY_RUN=true run lib 'run_sh "echo a; echo b"'
  [ "${output}" = "⇢ echo a; echo b" ]
}

@test "confirm: dry-run returns 0 after saying so, LIB_ASSUME_YES returns 0 silently" {
  DRY_RUN=true run lib 'confirm "go?"'
  [ "${status}" -eq 0 ]
  [ "${output}" = "⇢ (dry-run) would confirm: go?" ]
  LIB_ASSUME_YES=true run lib 'confirm "go?"'
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
}

# answer TEXT — a file standing in for /dev/tty (the test-only seam LIB_TEST_ONLY_TTY_DEVICE).
answer() { printf '%s\n' "$1" > "${BATS_TEST_TMPDIR}/tty"; export LIB_TEST_ONLY_TTY_DEVICE="${BATS_TEST_TMPDIR}/tty"; }

@test "confirm reads the answer from the terminal: y and yes (any case) return 0, anything else 1" {
  answer YES
  run lib 'confirm "go?"'
  [ "${status}" -eq 0 ]
  answer y
  run lib 'confirm "go?"'
  [ "${status}" -eq 0 ]
  answer n
  run lib 'confirm "go?"'
  [ "${status}" -eq 1 ]
  answer ""
  run lib 'confirm "go?"'
  [ "${status}" -eq 1 ]
}

@test "confirm writes its prompt to the terminal device, so 2>/dev/null still shows it" {
  answer n
  run lib 'confirm "really go?" 2>/dev/null'
  [ "${status}" -eq 1 ]
  grep -q "really go? \[y/N\]" "${LIB_TEST_ONLY_TTY_DEVICE}"
}

@test "confirm ignores stdin and stderr: piping y does not answer it" {
  answer n
  run bash -c 'exec 2< <(echo y); echo y | { source "$1"; confirm "go?"; }' _ "${LIB}"
  [ "${status}" -eq 1 ]
}

@test "confirm returns 2 when there is no terminal and no yes, and says so" {
  command -v setsid >/dev/null || skip "setsid is missing"
  unset LIB_TEST_ONLY_TTY_DEVICE
  run setsid -w bash -c 'echo y | { source "$1"; confirm "go?"; }' _ "${LIB}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"no terminal to confirm on"* ]]
  LIB_TEST_ONLY_TTY_DEVICE="${BATS_TEST_TMPDIR}/absent" run lib 'confirm "go?"'
  [ "${status}" -eq 2 ]
}

@test "confirm with a yes needs no terminal" {
  command -v setsid >/dev/null || skip "setsid is missing"
  LIB_ASSUME_YES=true run setsid -w bash -c 'source "$1"; confirm "go?"' _ "${LIB}"
  [ "${status}" -eq 0 ]
}

@test "exit_hook_add: hooks run once, last registered first, and EXIT keeps the script's status" {
  run lib 'exit_hook_add "echo one"; exit_hook_add "echo two"; exit 7'
  [ "${status}" -eq 7 ]
  [ "${output}" = $'two\none' ]
}

@test "exit_hook_add: a function name works, hooks run on a normal end with status 0" {
  run lib 'h() { echo fn; }; exit_hook_add h'
  [ "${status}" -eq 0 ]
  [ "${output}" = "fn" ]
}

@test "exit_hook_add: a failing hook does not stop the later ones or change the status" {
  run lib 'exit_hook_add "echo last"; exit_hook_add "false"; exit_hook_add "echo first"; set -e; exit 3'
  [ "${status}" -eq 3 ]
  [ "${output}" = $'first\nlast' ]
}

@test "exit_hook_add: under set -Eeuo pipefail, a hook that exits, dies or reads an unbound variable does not skip the later ones" {
  run libs 'exit_hook_add "echo c"; exit_hook_add "echo \$nope"; exit_hook_add "exit 9"; exit_hook_add "die boom"; exit_hook_add "echo a"; exit 5'
  [ "${status}" -eq 5 ]
  [[ "${output}" == *a* && "${output}" == *c* ]]
}

@test "exit_hook_add: hooks keep set -u: an unbound variable stops only that hook, and a harmless later one still runs" {
  run libs 'exit_hook_add "echo later"; exit_hook_add "printf %s \"\$work\"/probe; echo not-here"; exit_hook_add "echo earlier"; exit 0'
  [ "${status}" -eq 0 ]
  [[ "${output}" == *earlier* && "${output}" == *later* && "${output}" != *not-here* ]]
}

@test "exit_hook_add: a signal ignored at entry is not a trap to refuse (nohup, a background start); a real trap still is" {
  run bash -c 'trap "" HUP; exec bash -c "source \"\$1\"; exit_hook_add true; echo ok" _ "$1"' _ "${LIB}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "ok" ]
  run bash -c 'trap "" INT; exec bash -c "source \"\$1\"; exit_hook_add true; echo ok" _ "$1"' _ "${LIB}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "ok" ]
  run lib "trap 'echo mine' EXIT; exit_hook_add true"
  [ "${status}" -eq 2 ]
}

@test "exit_hook_add: a command a hook starts does not inherit the ignored INT" {
  run lib 'exit_hook_add "sh -c \"kill -INT \\\$\\\$; echo survived\""; exit 0'
  [ "${status}" -eq 0 ]
  [[ "${output}" != *survived* ]]
}

@test "exit_hook_add: an unbound variable in a string hook (a function-local, out of scope at exit) stops only that hook; the later hooks run" {
  run libs 'f() { local d=/nonexistent; exit_hook_add "echo \"gone:\$d\""; }; exit_hook_add "echo later"; f; exit 0'
  [ "${status}" -eq 0 ]
  [[ "${output}" == *later* ]]
}

@test "exit_hook_add: more than one argument is stored as an argv, so a path with a space survives" {
  mkdir "${BATS_TEST_TMPDIR}/a b"
  run libs 'exit_hook_add rmdir "$1"; exit 0' "${BATS_TEST_TMPDIR}/a b"
  [ "${status}" -eq 0 ]
  [ ! -e "${BATS_TEST_TMPDIR}/a b" ]
}

@test "exit_hook_add refuses when EXIT, INT, TERM or HUP already holds a trap, and names it" {
  for sig in EXIT INT TERM HUP; do
    run --separate-stderr lib "trap 'echo mine' ${sig}; exit_hook_add true; echo not-reached"
    [ "${status}" -eq 2 ]
    [[ "${stderr}" == *"exit_hook_add: ${sig} already has a trap; register cleanup with exit_hook_add instead (S51)"* ]]
    [[ "${output}" != *not-reached* ]]
  done
}

@test "exit_hook_add: a second signal during the hooks neither skips a hook nor changes the status" {
  run lib 'exit_hook_add "echo second"; exit_hook_add "kill -INT \$\$; kill -TERM \$\$; echo first"; exit 4'
  [ "${status}" -eq 4 ]
  [ "${output}" = $'first\nsecond' ]
}

@test "exit_hook_add: no trap is installed before the first hook" {
  run lib 'trap -p EXIT'
  [ -z "${output}" ]
}

@test "exit_hook_add: INT, TERM and HUP run the hooks once and exit 130, 143, 129" {
  run lib 'exit_hook_add "echo bye"; kill -INT $$'
  [ "${status}" -eq 130 ]
  [ "${output}" = "bye" ]
  run lib 'exit_hook_add "echo bye"; kill -TERM $$'
  [ "${status}" -eq 143 ]
  [ "${output}" = "bye" ]
  run lib 'exit_hook_add "echo bye"; kill -HUP $$'
  [ "${status}" -eq 129 ]
  [ "${output}" = "bye" ]
}

@test "redact_stream replaces literally: regex metacharacters, slash, ampersand, line start and end" {
  run lib 'redact_add "a.b*c[d]"; redact_add "x/y&z\\1"; redact_add "^\$end"
printf "%s\n" "a.b*c[d] mid" "tail x/y&z\\1" "axbbc[d] ^\$end" | redact_stream'
  [ "${status}" -eq 0 ]
  [ "${lines[0]}" = "*** mid" ]
  [ "${lines[1]}" = "tail ***" ]
  [ "${lines[2]}" = "axbbc[d] ***" ]
}

@test "redact_add: empty is silent success; a short single-line value warns with the minimum, never the value, and returns 1" {
  run --separate-stderr lib 'redact_add ""'
  [ "${status}" -eq 0 ]
  [ -z "${stderr}" ]
  run --separate-stderr lib 'redact_add "xq7"'
  [ "${status}" -eq 1 ]
  [[ "${stderr}" == *"4"* ]]
  [[ "${stderr}" != *xq7* ]]
  [ -z "${output}" ]
}

@test "redact_add: a multi-line value registers each long-enough line and skips the short ones" {
  run lib 'redact_add $'"'"'longline1
ab
longline2'"'"'; echo "ab longline1 longline2" | redact_stream'
  [ "${status}" -eq 0 ]
  [ "${output}" = "ab *** ***" ]
}

@test "redact_stream: a digit-edged value does not match inside a longer number (10.0.0.1 leaves 10.0.0.11)" {
  run lib 'redact_add 10.0.0.1; printf "%s\n" "ip 10.0.0.1 and 10.0.0.11 and x10.0.0.1y 110.0.0.1" | redact_stream'
  [ "${output}" = "ip *** and 10.0.0.11 and x***y 110.0.0.1" ]
}

@test "redact_stream: the longest value wins, and a missing final newline stays missing" {
  run lib 'redact_add secret; redact_add secretlonger; printf "a secretlonger b\nsecret" | redact_stream | od -An -c | tr -d " \n"'
  [ "${output}" = 'a***b\n***' ]
}

@test "redact_stream: a 200 KB single line finishes in reasonable time and is masked" {
  run timeout 30 bash -c 'source "$1"; redact_add needle42; l="$(head -c 100000 /dev/zero | tr "\0" a)needle42$(head -c 100000 /dev/zero | tr "\0" b)needle42"; printf "%s\n" "$l" | redact_stream | { read -r r; echo "${#r}"; case "$r" in *needle*) echo LEAK;; esac; }' _ "${LIB}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "200006" ]
}

@test "redact_stream handles overlapping values and repeats, and a last line without newline" {
  run lib 'redact_add abcde; redact_add cdefg; redact_add abcdef
printf "abcdefg and abcde abcde" | redact_stream'
  [ "${output}" = "*** and *** ***" ]
}

@test "redact_stream passes clean text unchanged, and a value never reaches a helper's argv" {
  run lib 'redact_add s3cr3t; sed() { echo "SED CALLED" >&2; }; awk() { echo "AWK CALLED" >&2; }; echo "plain s3cr3t" | redact_stream'
  [ "${output}" = "plain ***" ]
}

@test "run_redacted redacts stdout and stderr separately and keeps the exit status" {
  run --separate-stderr lib 'redact_add hunter22; run_redacted bash -c "echo out hunter22; echo err hunter22 >&2; exit 5"'
  [ "${status}" -eq 5 ]
  [ "${output}" = "out ***" ]
  [ "${stderr}" = "err ***" ]
}

@test "run_redacted returns 0 for a passing command, and leaves pipefail as it found it" {
  run lib 'redact_add hunter22; run_redacted echo hunter22; echo "rc=$?"; shopt -qo pipefail && echo on || echo off'
  [ "${lines[0]}" = "***" ]
  [ "${lines[1]}" = "rc=0" ]
  [ "${lines[2]}" = "off" ]
}

@test "load_env_file: KEY=VALUE, export, quotes, CRLF, comments, blank lines; values are never executed" {
  printf '# c\n\nA=1\nexport B="two words"\nC='"'"'q'"'"'\r\nD=has#hash\nE=$(touch %s/pwned)\nF=\n' "${BATS_TEST_TMPDIR}" > "${BATS_TEST_TMPDIR}/e"
  run lib 'declare -A ENVV; load_env_file "$1"; for k in A B C D E F; do printf "%s=[%s]\n" "$k" "${ENVV[$k]-unset}"; done' "${BATS_TEST_TMPDIR}/e"
  [ "${status}" -eq 0 ]
  [ "${lines[0]}" = "A=[1]" ]
  [ "${lines[1]}" = "B=[two words]" ]
  [ "${lines[2]}" = "C=[q]" ]
  [ "${lines[3]}" = "D=[has#hash]" ]
  [ "${lines[4]}" = "E=[\$(touch ${BATS_TEST_TMPDIR}/pwned)]" ]
  [ "${lines[5]}" = "F=[]" ]
  [ ! -e "${BATS_TEST_TMPDIR}/pwned" ]
}

@test "load_env_file warns on malformed lines and invalid keys, keeps going, and fills a named array" {
  printf 'nope\n1BAD=x\nOK=y\n' > "${BATS_TEST_TMPDIR}/e"
  run --separate-stderr lib 'declare -A MINE; load_env_file "$1" MINE; echo "${MINE[OK]} ${#MINE[@]}"' "${BATS_TEST_TMPDIR}/e"
  [ "${status}" -eq 0 ]
  [ "${output}" = "y 1" ]
  [[ "${stderr}" == *"⚠  skipping malformed line ${BATS_TEST_TMPDIR}/e:1"* ]]
  [[ "${stderr}" == *"⚠  skipping invalid key ${BATS_TEST_TMPDIR}/e:2 (its text is not printed)"* ]]
}

@test "load_env_file does not print the text of a line whose key is invalid: it can be a pasted URL (SENTINEL)" {
  printf 'postgresql://app:marble-pw@db/app?sslmode=require\nOK=y\n' > "${BATS_TEST_TMPDIR}/e"
  run --separate-stderr lib 'declare -A ENVV; load_env_file "$1"; echo "${ENVV[OK]}"' "${BATS_TEST_TMPDIR}/e"
  [ "${status}" -eq 0 ]
  [ "${output}" = "y" ]
  [[ "${stderr}" == *"skipping invalid key ${BATS_TEST_TMPDIR}/e:1 "* && "${stderr}" != *marble* ]]
}

@test "the live questions of confirm and confirm_break_glass hide a registered value too (SENTINEL)" {
  local q="${BATS_TEST_TMPDIR}/q" b="${BATS_TEST_TMPDIR}/b"
  printf 'y\n' > "${q}"; printf 'wipe-db\n' > "${b}"
  LIB_TEST_ONLY_TTY_DEVICE="${q}" run lib 'redact_add quartz-pass; confirm "push to https://app:quartz-pass@reg/x?"'
  [ "${status}" -eq 0 ]
  [[ "$(<"${q}")" == *"push to https://app:***@reg/x?"* && "$(<"${q}")" != *quartz* ]]
  LIB_TEST_ONLY_TTY_DEVICE="${b}" run lib 'redact_add quartz-pass; confirm_break_glass wipe-db "host quartz-pass"'
  [ "${status}" -eq 0 ]
  [[ "$(<"${b}")" == *"host ***"* && "$(<"${b}")" != *quartz* ]]
}

@test "a dry run of run, run_sh and confirm hides a registered value in what it prints (SENTINEL)" {
  run lib 'redact_add quartz-pass; DRY_RUN=true; run echo "push https://app:quartz-pass@reg/x"; run_sh "echo quartz-pass"; confirm "send quartz-pass?"'
  [ "${status}" -eq 0 ]
  [ "$(grep -c '⇢' <<<"${output}")" -eq 3 ]
  [[ "${output}" != *quartz* && "${output}" == *"push https://app:***@reg/x"* ]]
}

@test "load_env_file on a missing file exits 1" {
  run lib 'declare -A ENVV; load_env_file /fx/none'
  [ "${status}" -eq 1 ]
  [ "${output}" = "❌ env file not found: /fx/none" ]
}

@test "load_env_file registers the values of secret-named keys, so the library's own output hides them (SENTINEL)" {
  cat > "${BATS_TEST_TMPDIR}/e" <<'ENVF'
DB_PASSWORD=zephyr-quartz-pass
export API_TOKEN="falcon-amber-token"
APP_SECRET_KEY=otter-velvet-key
SENTRY_DSN=https://pubkeyalpha@sentry.example.test/9
DATABASE_URL=postgresql://app:marble-lantern-pw@db.example.test:5432/app
CACHE_URL=redis://cache.example.test:6379
ENVF
  run --separate-stderr lib '
    declare -A ENVV; load_env_file "$1"
    warn_line "a ${ENVV[DB_PASSWORD]} b ${ENVV[API_TOKEN]} c ${ENVV[APP_SECRET_KEY]} d ${ENVV[SENTRY_DSN]} e ${ENVV[DATABASE_URL]} f ${ENVV[CACHE_URL]}"
    printf "%s %s\n" "${ENVV[DB_PASSWORD]}" "${ENVV[API_TOKEN]}" | redact_stream' "${BATS_TEST_TMPDIR}/e"
  [ "${status}" -eq 0 ]
  for v in zephyr-quartz-pass falcon-amber-token otter-velvet-key marble-lantern-pw 'https://pubkeyalpha@sentry.example.test/9'; do
    [[ "${output}${stderr}" != *"${v}"* ]]
  done
  [[ "${output}" == "*** ***" ]]
  [[ "${stderr}" == *"f redis://cache.example.test:6379"* ]]   # a URL with no user information stays readable
}

@test "load_env_file leaves ports, host names and true readable, and says nothing about a short secret" {
  printf 'PORT=5432\nDB_HOST=db.example.test\nDEBUG=true\nAPI_TOKEN=ab\nPASSIVE_MODE=zephyr-quartz\nPOSTGRES_PASSWORD_FILE=/run/secrets/pgpass\n' > "${BATS_TEST_TMPDIR}/e"
  run --separate-stderr lib '
    declare -A ENVV; load_env_file "$1"; rc=$?
    warn_line "port ${ENVV[PORT]} host ${ENVV[DB_HOST]} debug ${ENVV[DEBUG]} short ${ENVV[API_TOKEN]} mode ${ENVV[PASSIVE_MODE]} file ${ENVV[POSTGRES_PASSWORD_FILE]}"
    echo "rc=$rc"' "${BATS_TEST_TMPDIR}/e"
  [ "${status}" -eq 0 ]
  [ "${output}" = "rc=0" ]
  [ "$(wc -l <<<"${stderr}")" -eq 1 ]   # only the log line above: no warning for the short value
  [[ "${stderr}" == *"port 5432 host db.example.test debug true short ab mode zephyr-quartz file /run/secrets/pgpass"* ]]
}

# url_registered URL — what redact_add_url registers, one value per line, sorted.
url_registered() { lib 'redact_add_url "$1"; printf "%s\n" "${_LIB_REDACT_VALUES[@]}" | LC_ALL=C sort' "$1"; }

@test "redact_add_url registers the passwords a URL carries, as written and URL-decoded" {
  run url_registered 'postgresql+asyncpg://app:aB3/xY9quartz@db/app'
  [ "${output}" = 'aB3/xY9quartz' ]
  run url_registered 'postgresql://app:zephyr@quartz@db/app'
  [ "${output}" = $'zephyr\nzephyr@quartz' ]
  run url_registered 'postgresql+asyncpg://:quartz-pass@db/app'
  [ "${output}" = 'quartz-pass' ]
  run url_registered 'postgresql+asyncpg://app@db:5432/app?password=quartz-pass'
  [ "${output}" = 'quartz-pass' ]
  run url_registered 'postgresql://app:ab\cquartz%2Fx@db/app'
  [ "${output}" = 'ab\cquartz%2Fx'$'\n''ab\cquartz/x' ]
  run url_registered 'https://host.example.test:8443/a@b'
  [ -z "${output}" ]
  run url_registered 'postgresql://db:5432/app'
  [ -z "${output}" ]
}

@test "redact_add_url: http and https cut the user information at / ? #, other schemes do not; a token user name; the query parameters" {
  run url_registered 'https://app:quartz-pw@host.example.test/a@b'
  [ "${output}" = 'quartz-pw' ]
  run url_registered 'https://abcdefghijklmnopqrstuvwx@host.example.test/a'
  [ "${output}" = 'abcdefghijklmnopqrstuvwx' ]
  run url_registered 'https://shortuser@host.example.test/a'
  [ -z "${output}" ]
  run url_registered 'https://abcdefghijklmnopqrstuvwx:@host.example.test/a'
  [ "${output}" = 'abcdefghijklmnopqrstuvwx' ]
  run url_registered 'git+https://abcdefghijklmnopqrstuvwx:@host.example.test/a'
  [ "${output}" = 'abcdefghijklmnopqrstuvwx' ]
  run url_registered 'postgresql://app@db/app?password=abcd#quartz'
  [ "${output}" = 'abcd#quartz' ]
  run url_registered 'https://app@host.example.test/a?password=abcd#quartz'
  [ "${output}" = 'abcd' ]
  run --separate-stderr url_registered 'postgresql://app:100%quartz%21x@db/app'
  [ "${output}" = $'100%quartz!x\n100%quartz%21x' ]
  [ -z "${stderr}" ]
  for v in 'abquartz%' 'abquartz%z' 'abquartz%2'; do
    run --separate-stderr url_registered "postgresql://app:${v}@db/app"
    [ "${output}" = "${v}" ]
    [ -z "${stderr}" ]
  done
  run url_registered 'postgresql://app@db/app?sslpassword=sslquartz&PWD=pwdquartz&passwd=pass%41quartz&user=app&x=nopass'
  [ "${output}" = $'pass%41quartz\npassAquartz\npwdquartz\nsslquartz' ]
  run url_registered 'postgresql://app:abc@db/app'
  [ -z "${output}" ]
  run url_registered 'not a url'
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
}

@test "mask_conn hides every form of password: no user name, a raw @ or /, the query parameters; an ordinary URL is as before" {
  run lib 'mask_conn "$1"' 'postgresql+asyncpg://app:pw-quartz@db:5432/app'
  [ "${output}" = 'postgresql+asyncpg://app:****@db:5432/app' ]
  run lib 'mask_conn "$1"' 'postgresql+asyncpg://app:aB3/xY9quartz@db/app'
  [ "${output}" = 'postgresql+asyncpg://app:****@db/app' ]
  run lib 'mask_conn "$1"' 'postgresql://app:zephyr@quartz@db/app'
  [ "${output}" = 'postgresql://app:****@db/app' ]
  run lib 'mask_conn "$1"' 'postgresql+asyncpg://:quartz-pass@db/app'
  [ "${output}" = 'postgresql+asyncpg://:****@db/app' ]
  run lib 'mask_conn "$1"' 'postgresql+asyncpg://app@db:5432/app?password=quartz-pass&sslmode=require&SSLPassword=other-pass'
  [ "${output}" = 'postgresql+asyncpg://app@db:5432/app?password=****&sslmode=require&SSLPassword=****' ]
  run lib 'mask_conn "$1"' 'postgresql://db:5432/app'
  [ "${output}" = 'postgresql://db:5432/app' ]
  run lib 'mask_conn "$1"' 'postgresql+asyncpg://app@tenant:quartz-pass@db/app'
  [ "${output}" = 'postgresql+asyncpg://app@tenant:****@db/app' ]
  run lib 'mask_conn "$1"' 'postgresql+asyncpg://db:5432/app?user=app&password=zephyr@quartz'
  [ "${output}" = 'postgresql+asyncpg://db:5432/app?user=app&password=****' ]
  run lib 'mask_conn "$1"' 'postgresql+asyncpg://app@db/app?password=abcd#quartz'
  [ "${output}" = 'postgresql+asyncpg://app@db/app?password=****' ]
  run lib 'mask_conn "$1"' 'postgresql+asyncpg://app@db/app?password=ab quartz'
  [ "${output}" = 'postgresql+asyncpg://app@db/app?password=****' ]
  run lib 'mask_conn "$1"' 'postgresql+asyncpg://app@db/app?password=ab&sslmode=require'
  [ "${output}" = 'postgresql+asyncpg://app@db/app?password=****&sslmode=require' ]
}

@test "load_env_file: a URL value registers its passwords whatever the key, and the key rules, exclusions and OTLP headers hold" {
  cat > "${BATS_TEST_TMPDIR}/e" <<'ENVF'
DATABASE_DSN=postgresql://app:marble-pw@db.example.test/app
RATE_LIMIT_STORAGE=redis://:pw-marble@host.example.test
DATABASE_URI=postgresql://app:aB3/xY9lantern@db.example.test/app
OPENAI_APIKEY=amber-apikey-text
OTEL_EXPORTER_OTLP_HEADERS=authorization=Bearer marble-token,x-team=velvet-team,x-b=Basic%20bearer-pct
CORS_ALLOW_CREDENTIALS=true
ACCESS_TOKEN_EXPIRE_MINUTES=1440
SECRETS_DIR=/run/secrets/app
SECRET_STORE_NAME=my-store
API_KEY_HEADER=X-API-Key
CORS_ALLOW_HEADERS=Content-Type
ENVF
  run --separate-stderr lib '
    declare -A ENVV; load_env_file "$1"
    for k in DATABASE_DSN RATE_LIMIT_STORAGE DATABASE_URI OPENAI_APIKEY OTEL_EXPORTER_OTLP_HEADERS; do warn_line "hidden ${ENVV[$k]}"; done
    printf "%s\n" "p1 marble-pw" "p2 pw-marble" "p3 aB3/xY9lantern" "t1 marble-token" "t2 velvet-team" "t3 bearer-pct" | redact_stream
    for k in CORS_ALLOW_CREDENTIALS ACCESS_TOKEN_EXPIRE_MINUTES SECRETS_DIR SECRET_STORE_NAME API_KEY_HEADER CORS_ALLOW_HEADERS; do warn_line "kept ${ENVV[$k]}"; done' "${BATS_TEST_TMPDIR}/e"
  [ "${status}" -eq 0 ]
  for v in marble-pw pw-marble aB3/xY9lantern amber-apikey-text marble-token velvet-team bearer-pct 'postgresql://app:marble-pw@db.example.test/app'; do
    [[ "${output}${stderr}" != *"${v}"* ]]
  done
  [[ "${output}" == *"p1 ***"*"p2 ***"*"p3 ***"*"t1 ***"*"t2 ***"*"t3 ***"* ]]
  for v in true 1440 /run/secrets/app my-store X-API-Key Content-Type; do
    [[ "${stderr}" == *"kept ${v}"* ]]
  done
}

@test "log_step, log_info, log_meta, log_ok, log_warn, log_err and die hide registered values, keep their stream and exit code (SENTINEL)" {
  run --separate-stderr lib 'redact_add zephyr-quartz-pass
    log_step "a zephyr-quartz-pass"; log_info "b zephyr-quartz-pass"; log_meta "c zephyr-quartz-pass"; log_ok "d zephyr-quartz-pass"
    log_warn "e zephyr-quartz-pass"; log_err "f zephyr-quartz-pass"; LIB_EXIT=7 die "g zephyr-quartz-pass"'
  [ "${status}" -eq 7 ]
  [[ "${output}${stderr}" != *zephyr* ]]
  [[ "${output}" == *"▶  a ***"*"ℹ  b ***"*"▸  c ***"*"✅ d ***"* ]]
  [[ "${stderr}" == *"⚠  e ***"*"❌ f ***"*"❌ g ***"* ]]
}

@test "the log functions print as before when nothing is registered" {
  run --separate-stderr lib 'log_step "a b"; log_warn "c d"'
  [ "${output}" = "▶  a b" ]
  [ "${stderr}" = "⚠  c d" ]
}

@test "env_get returns the value, or nothing for an unset key" {
  run lib 'declare -A ENVV=([K]=v); echo "[$(env_get K)][$(env_get X)]"'
  [ "${output}" = "[v][]" ]
}

@test "require_env_keys exits 2 for an empty key, and for only the second key missing" {
  run lib 'declare -A ENVV=([A]=1 [B]=); require_env_keys A B'
  [ "${status}" -eq 2 ]
  [ "${output}" = "❌ env file is missing required key(s): B" ]
  run lib 'declare -A ENVV=([A]=1); require_env_keys A B'
  [ "${status}" -eq 2 ]
  [ "${output}" = "❌ env file is missing required key(s): B" ]
}

@test "require_env_keys checks its second key too (it took it for the array name and skipped it)" {
  run lib 'declare -A ENVV=([A]=1 [E]=); require_env_keys A E Z'
  [ "${status}" -eq 2 ]
  [ "${output}" = "❌ env file is missing required key(s): E Z" ]
  run lib 'declare -A ENVV=([A]=1 [B]=2); require_env_keys A B'
  [ "${status}" -eq 0 ]
  run lib 'declare -A ENVV=([A]=1); require_env_keys A ENVV'
  [ "${status}" -eq 2 ]
  [ "${output}" = "❌ env file is missing required key(s): ENVV" ]
}

@test "need_tool passes for present tools, and names every missing one with the fix, exit 127" {
  run lib 'need_tool bash sed'
  [ "${status}" -eq 0 ]
  run -127 lib 'need_tool bash fx-no-such-a fx-no-such-b'
  [ "${output}" = "✗ missing tool(s): fx-no-such-a fx-no-such-b; run make tools" ]
}

@test "need_env passes when every variable is set, and names ALL the missing or empty ones, exit 2, no value" {
  FX_A=SENTINEL-one FX_B=SENTINEL-two run lib 'need_env FX_A FX_B'
  [ "${status}" -eq 0 ]
  FX_A=SENTINEL-one FX_E='' run lib 'need_env FX_A FX_E FX_Z'
  [ "${status}" -eq 2 ]
  [ "${output}" = "✗ missing required variable(s): FX_E FX_Z; set them in the environment" ]
  [[ "${output}" != *SENTINEL* ]]
}

@test "need_env refuses a name that is not a variable name, exit 2" {
  run lib 'need_env "a b"'
  [ "${status}" -eq 2 ]
  [ "${output}" = "✗ need_env: 'a b' is not a variable name; pass names like MY_TOKEN" ]
  run lib 'need_env '\''x[$(touch "$BATS_TEST_TMPDIR/pwned")]'\'
  [ "${status}" -eq 2 ]
  [ ! -e "${BATS_TEST_TMPDIR}/pwned" ]
}

@test "need_env is not fooled by its own local names" {
  run lib 'need_env key missing'
  [ "${status}" -eq 2 ]
  [ "${output}" = "✗ missing required variable(s): key missing; set them in the environment" ]
  run lib 'unset A missing; need_env A missing'
  [ "${output}" = "✗ missing required variable(s): A missing; set them in the environment" ]
}

@test "require_env_keys reads ENVV, not the environment, and exits 2" {
  FX_A=1 run lib 'declare -A ENVV=(); require_env_keys FX_A'
  [ "${status}" -eq 2 ]
  [ "${output}" = "❌ env file is missing required key(s): FX_A" ]
}

@test "need_file passes for a readable file, and names each problem path repo-relative, exit 2" {
  f="${BATS_TEST_TMPDIR}/in.txt"; : >"${f}"
  run lib "need_file '${f}'"
  [ "${status}" -eq 0 ]
  run lib "need_file '${f}' '${BATS_TEST_TMPDIR}/none' '${BATS_TEST_TMPDIR}'"
  [ "${status}" -eq 2 ]
  [[ "${lines[0]}" == "✗ file not found: ${BATS_TEST_TMPDIR}/none; check the path" ]]
  [[ "${lines[1]}" == "✗ not a regular file: ${BATS_TEST_TMPDIR}; pass a file, not a directory or device" ]]
  run lib 'need_file "$LIB_REPO_ROOT/scripts/fx-none"'
  [ "${output}" = "✗ file not found: scripts/fx-none; check the path" ]
}

@test "need_file refuses an unreadable file" {
  [ "$(id -u)" -ne 0 ] || skip "root reads everything"
  f="${BATS_TEST_TMPDIR}/in.txt"; : >"${f}"; chmod 000 "${f}"
  run lib "need_file '${f}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == "✗ file not readable: ${f}; run chmod u+r ${f}" ]]
}

@test "need_secret_file passes a 600 file owned by the user, and never prints its content" {
  chmod 700 "${BATS_TEST_TMPDIR}"   # a 775 parent (umask 002) would add a warning to the output
  f="${BATS_TEST_TMPDIR}/s.env"; printf 'SENTINEL-secret\n' >"${f}"; chmod 600 "${f}"
  run lib "need_secret_file '${f}'"
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
  chmod 400 "${f}"
  run lib "need_secret_file '${f}'"
  [ "${status}" -eq 0 ]
}

@test "need_secret_file refuses group/world access, execute, setuid, a symlink, a directory, a missing file; exit 2, no content" {
  chmod 700 "${BATS_TEST_TMPDIR}"   # a 775 parent (umask 002) would add a warning to the output
  f="${BATS_TEST_TMPDIR}/s.env"; printf 'SENTINEL-secret\n' >"${f}"
  for m in 640 604 644 700 4600 2600; do
    chmod "${m}" "${f}"
    run lib "need_secret_file '${f}'"
    [ "${status}" -eq 2 ]
    [ "${output}" = "✗ secret file mode is ${m}, want 600 or stricter: ${f}; run chmod 600 ${f}" ]
    [[ "${output}" != *SENTINEL* ]]
  done
  chmod 600 "${f}"; ln -s "${f}" "${BATS_TEST_TMPDIR}/link"
  run lib "need_secret_file '${BATS_TEST_TMPDIR}/link'"
  [ "${status}" -eq 2 ]
  [ "${output}" = "✗ secret file is a symlink: ${BATS_TEST_TMPDIR}/link; use the real file" ]
  run lib "need_secret_file '${BATS_TEST_TMPDIR}'"
  [ "${status}" -eq 2 ]
  [ "${output}" = "✗ secret file is not a regular file: ${BATS_TEST_TMPDIR}; pass the file, not a directory or device" ]
  run lib "need_secret_file '${BATS_TEST_TMPDIR}/none'"
  [ "${status}" -eq 2 ]
  [ "${output}" = "✗ secret file not found: ${BATS_TEST_TMPDIR}/none; create it (mode 600)" ]
  run lib 'need_secret_file'
  [ "${status}" -eq 2 ]
}

@test "need_secret_file checks every path and quotes a path with a space in the fix" {
  chmod 700 "${BATS_TEST_TMPDIR}"   # a 775 parent (umask 002) would add a warning to the output
  ok="${BATS_TEST_TMPDIR}/ok.env"; bad="${BATS_TEST_TMPDIR}/my file.env"; : >"${ok}"; : >"${bad}"; chmod 600 "${ok}"; chmod 644 "${bad}"
  run lib "need_secret_file '${ok}' '${bad}' '${BATS_TEST_TMPDIR}/none'"
  [ "${status}" -eq 2 ]
  [ "${#lines[@]}" -eq 2 ]
  [ "${lines[0]}" = "✗ secret file mode is 644, want 600 or stricter: ${bad}; run chmod 600 ${bad// /\\ }" ]
  [[ "${lines[1]}" == "✗ secret file not found: "* ]]
}

@test "need_secret_file refuses a world-writable parent, allows a sticky one, warns on a group-writable one" {
  d="${BATS_TEST_TMPDIR}/d"; mkdir "${d}"; f="${d}/s.env"; : >"${f}"; chmod 600 "${f}"
  chmod 755 "${d}"
  run lib "need_secret_file '${f}'"
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
  chmod 775 "${d}"; m="$(stat -c %a "${d}")"   # 2775 where the temp directory is setgid
  run lib "need_secret_file '${f}'"
  [ "${status}" -eq 0 ]
  [ "${output}" = "⚠ directory of the secret file is group-writable (mode ${m}): ${d}; run chmod g-w ${d}" ]
  chmod 777 "${d}"; m="$(stat -c %a "${d}")"
  run lib "need_secret_file '${f}'"
  [ "${status}" -eq 2 ]
  [ "${output}" = "✗ directory of the secret file is writable by everyone (mode ${m}): ${d}; run chmod o-w ${d}" ]
  chmod 1777 "${d}"
  run lib "need_secret_file '${f}'"
  [ "${status}" -eq 0 ]
}

@test "need_secret_file ignores an exported CDPATH when it resolves the parent" {
  d="${BATS_TEST_TMPDIR}/d"; mkdir "${d}"; chmod 755 "${d}"; f="${d}/s.env"; : >"${f}"; chmod 600 "${f}"
  CDPATH="${BATS_TEST_TMPDIR}" run lib "cd '${BATS_TEST_TMPDIR}' && need_secret_file d/s.env"
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
}

@test "need_secret_file shows a home directory with a space as ~ in the quoted fix" {
  h="${BATS_TEST_TMPDIR}/home dir"; mkdir "${h}"; chmod 700 "${h}"; f="${h}/my s.env"; : >"${f}"; chmod 644 "${f}"
  HOME="${h}" run lib "need_secret_file '${f}'"
  [ "${status}" -eq 2 ]
  [ "${output}" = "✗ secret file mode is 644, want 600 or stricter: ~/my s.env; run chmod 600 ~/my\\ s.env" ]
}

@test "need_secret_file refuses a file or a directory owned by someone else" {
  f="${BATS_TEST_TMPDIR}/s.env"; : >"${f}"; chmod 600 "${f}"
  stub stat 'if [[ $1 == -c ]]; then echo "4242 600"; else exit 1; fi'
  run lib "need_secret_file '${f}'"
  [ "${status}" -eq 2 ]
  [ "${lines[0]}" = "✗ secret file is not owned by you: ${f}; run chown to your user on ${f}" ]
  [[ "${lines[1]}" == "✗ directory of the secret file is owned by someone else: "* ]]
}

@test "need_secret_file falls back to the BSD stat -f form when stat -c is rejected" {
  f="${BATS_TEST_TMPDIR}/s.env"; : >"${f}"
  stub stat '[[ $1 == -c ]] && exit 1; [[ $1 == -f && $2 == "%u %Mp%Lp" ]] || exit 1; echo "$EUID ${FX_BSD_MODE:-0600}"'
  run lib "need_secret_file '${f}'"
  [ "${status}" -eq 0 ]
  FX_BSD_MODE=4600 run lib "need_secret_file '${f}'"
  [ "${status}" -eq 2 ]
  [[ "${lines[0]}" == "✗ secret file mode is 4600, want 600 or stricter: "* ]]
  FX_BSD_MODE=0640 run lib "need_secret_file '${f}'"
  [ "${status}" -eq 2 ]
}

@test "refuse_root passes for a user and refuses root with exit 2; assert_non_root keeps exit 1" {
  run lib 'refuse_root'
  [ "${status}" -eq 0 ]
  STUB_UID=0 run lib 'refuse_root'
  [ "${status}" -eq 2 ]
  [ "${output}" = "✗ refusing to run as root; use a user account" ]
  STUB_UID=0 run lib 'assert_non_root'
  [ "${status}" -eq 1 ]
}

@test "mask keeps two characters of a value longer than four, and hides short and empty ones" {
  run lib 'mask hunter2'
  [ "${output}" = "hu****" ]
  run lib 'mask abcd'
  [ "${output}" = "****" ]
  run lib 'mask ""'
  [ "${output}" = "****" ]
}

@test "mask_conn hides the password of a URL and leaves other strings alone" {
  run lib 'mask_conn "postgresql://u:p@h:5432/db"'
  [ "${output}" = "postgresql://u:****@h:5432/db" ]
  run lib 'mask_conn "no url here"'
  [ "${output}" = "no url here" ]
}

@test "lib_helm_ns builds the app and db namespaces from DEPLOY_RELEASE and the env" {
  run lib 'lib_helm_ns app dev; lib_helm_ns db dev'
  [[ "${lines[0]}" == *-dev ]]
  [ "${lines[1]}" = "${lines[0]}-db" ]
  DEPLOY_RELEASE=demo run lib 'lib_helm_ns app dev; lib_helm_ns db dev'
  [ "${output}" = $'demo-dev\ndemo-dev-db' ]
  DEPLOY_RELEASE=acme run lib 'lib_helm_ns app qa; lib_helm_ns db qa'
  [ "${output}" = $'acme-qa\nacme-qa-db' ]
}

@test "lib_deprecate_env: an old name alone is used and warns once on stderr" {
  HELM_RELEASE=old run --separate-stderr lib 'echo "${DEPLOY_RELEASE}"; lib_helm_ns app dev; bash -c "echo \${DEPLOY_RELEASE}"'
  [ "${status}" -eq 0 ]
  [ "${output}" = $'old\nold-dev\nold' ]
  [[ "${stderr}" == *"⚠"*"HELM_RELEASE is deprecated and goes at the next minor release: use DEPLOY_RELEASE" ]]
  [ "$(grep -c '⚠' <<<"${stderr}")" -eq 1 ]
}

@test "lib_deprecate_env: a new name alone works without a warning" {
  DEPLOY_RELEASE=new run --separate-stderr lib 'lib_helm_ns app dev'
  [ "${output}" = "new-dev" ]
  [ -z "${stderr}" ]
}

@test "lib_deprecate_env: with both set the new name wins and nothing is said" {
  HELM_RELEASE=old DEPLOY_RELEASE=new run --separate-stderr lib 'lib_helm_ns app dev'
  [ "${output}" = "new-dev" ]
  [ -z "${stderr}" ]
}

@test "lib_deprecate_env: with neither set the default stands, silently" {
  run --separate-stderr lib 'lib_helm_ns app dev'
  [ "${output}" = "${PROJECT}-dev" ]
  [ -z "${stderr}" ]
}

@test "lib_deprecate_env: an empty new name counts as unset" {
  HELM_RELEASE=old DEPLOY_RELEASE='' run --separate-stderr lib 'lib_helm_ns app dev'
  [ "${output}" = "old-dev" ]
  [[ "${stderr}" == *"HELM_RELEASE is deprecated"* ]]
}

@test "lib_deprecate_env takes any pair of names" {
  OLD_X=1 run --separate-stderr lib 'lib_deprecate_env OLD_X NEW_X; echo "$NEW_X"'
  [ "${output}" = "1" ]
  [[ "${stderr}" == *"OLD_X is deprecated and goes at the next minor release: use NEW_X" ]]
}

@test "lib_helm_ns rejects a missing environment and an unknown role" {
  run lib 'lib_helm_ns app'
  [ "${status}" -eq 1 ]
  [ "${output}" = "❌ lib_helm_ns: environment required (call: lib_helm_ns app|db <env>)" ]
  run lib 'lib_helm_ns web dev'
  [ "${status}" -eq 1 ]
  [ "${output}" = "❌ lib_helm_ns: role must be 'app' or 'db', got 'web'" ]
}

@test "lib_helm_values_file returns the chart's per-env file and exits 1 for a missing env or file" {
  chart="$(lib 'echo "$LIB_CHART_DIR"')"
  run lib 'lib_helm_values_file dev'
  [ "${output}" = "${chart}/values.dev.yaml" ]
  run lib 'lib_helm_values_file'
  [ "${status}" -eq 1 ]
  [ "${output}" = "❌ lib_helm_values_file: environment required" ]
  run lib 'lib_helm_values_file nosuch'
  [ "${status}" -eq 1 ]
  [ "${output}" = "❌ values file not found: ${chart}/values.nosuch.yaml (env 'nosuch')" ]
}

@test "lib_wait returns 0 as soon as the check passes, and 1 after the last try" {
  run lib 'lib_wait "thing" 3 0 true'
  [ "${status}" -eq 0 ]
  [ "${output}" = "✅ thing (after 1 check(s))" ]
  run lib 'n=0; ok() { n=$((n+1)); [ "$n" -ge 2 ]; }; lib_wait "thing" 3 0 ok'
  [ "${output}" = "✅ thing (after 2 check(s))" ]
  run lib 'lib_wait "thing" 2 0 false'
  [ "${status}" -eq 1 ]
  [ "${output}" = "❌ thing — gave up after 0s" ]
}

# --- output helpers (S20-S28): ok / fail / warn_line, groups, run_banner, the step table -------------------------

@test "ok prints ✓ on stderr; fail and warn_line print ✗ and ⚠ on stderr; stdout stays empty" {
  export LANG=C.UTF-8 LC_ALL=C.UTF-8
  run --separate-stderr lib 'ok a; fail b; warn_line c'
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
  [ "${stderr}" = $'✓ a\n✗ b\n⚠ c' ]
}

@test "the glyphs fall back to ASCII with LIB_ASCII=1 or a non-UTF-8 locale" {
  LIB_ASCII=1 LC_ALL=C.UTF-8 run --separate-stderr lib 'ok a; fail b; warn_line c'
  [ "${stderr}" = $'ok a\nx b\n! c' ]
  LC_ALL=C run --separate-stderr lib 'ok a; fail b; warn_line c'
  [ "${stderr}" = $'ok a\nx b\n! c' ]
}

@test "under Actions fail and warn_line add ::error:: and ::warning:: annotations; elsewhere none" {
  export LC_ALL=C.UTF-8
  GITHUB_ACTIONS=true run --separate-stderr lib 'fail broken; warn_line careful'
  [ "${stderr}" = $'✗ broken\n::error::broken\n⚠ careful\n::warning::careful' ]
  GITHUB_ACTIONS='' run --separate-stderr lib 'fail broken'
  [[ "${stderr}" != *"::"* ]]
}

@test "annotation text is escaped (% CR LF) and a message cannot start a workflow command" {
  export LC_ALL=C.UTF-8
  GITHUB_ACTIONS=true run --separate-stderr lib 'fail $'"'"'100% a::b\r\n::set-output name=x::y'"'"
  [[ "${stderr}" == *"::error::100%25 a::b%0D%0A::set-output name=x::y"* ]]
  # every printed line that is not the annotation itself starts with the glyph or an indent, never "::"
  while IFS= read -r l; do [[ "${l}" == "::error::"* || "${l}" != "::"* ]]; done <<<"${stderr}"
  [[ "${stderr}" == *$'\n  ::set-output'* ]]
}

@test "group_start and group_end print ::group:: and ::endgroup:: under Actions, a plain header otherwise" {
  GITHUB_ACTIONS=true run --separate-stderr lib 'group_start "Build x"; group_end'
  [ "${stderr}" = $'::group::Build x\n::endgroup::' ]
  GITHUB_ACTIONS='' run --separate-stderr lib 'group_start "Build x"; group_end'
  [ "${stderr}" = "== Build x ==" ]
}

@test "run_banner names what runs, target, revision, UTC time, command and run id; masks and strips the repo and home" {
  export LIB_TS=1 LIB_RUN_ID=rid-1 LIB_MAKE_TARGET=status
  run --separate-stderr lib 'redact_add SENTINEL-bannerkey; run_banner "Status check" env=dev -- --check "a b" SENTINEL-bannerkey "$LIB_REPO_ROOT/x/y" "$HOME/z"'
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
  [[ "${stderr}" == "Status check"$'\n'* ]]
  [[ "${stderr}" == *"  target  env=dev"* ]]
  [[ "${stderr}" == *"  rev     "* ]]
  [[ "${stderr}" =~ time\ +[0-9]{2}:[0-9]{2}:[0-9]{2}Z ]]
  [[ "${stderr}" == *"command make status → "*" --check a\\ b ***"* ]]
  [[ "${stderr}" == *" x/y "* ]]
  [[ "${stderr}" == *" ~/z"* ]]
  [[ "${stderr}" == *"  run id  rid-1"* ]]
  [[ "${stderr}" != *SENTINEL-bannerkey* ]]
  [[ "${stderr}" != *"${REPO_ROOT}"* && "${stderr}" != *"${HOME}/"* ]]
}

# need_script — the TTY tests need script(1): skip locally, but fail under CI so they can never be skipped silently.
need_script() {
  command -v script >/dev/null && return 0
  if [ -n "${CI:-}" ]; then echo "script(1) is missing under CI" >&2; return 1; fi
  skip "script(1) not available"
}

@test "run_banner is a ::group:: under Actions and a framed box of at most 60 columns on a TTY" {
  export LIB_RUN_ID=rid-1
  GITHUB_ACTIONS=true run --separate-stderr lib 'run_banner W t -- a'
  [[ "${stderr}" == "::group::W"$'\n'*$'\n'"::endgroup::" ]]
  need_script
  unset NO_COLOR
  run script -qec "TERM=xterm LC_ALL=C.UTF-8 bash -c 'source \"${LIB}\"; run_banner W t -- a' 2>&1 >/dev/null" /dev/null
  [[ "${output}" == *"┏"* && "${output}" == *"┃"* && "${output}" == *"┗"* ]]
  while IFS= read -r l; do l="${l%$'\r'}"; l="$(printf '%s' "${l}" | sed $'s/\033\\[[0-9;]*m//g')"; [ "${#l}" -le 60 ]; done <<<"${output}"
  long="$(printf 'z%.0s' $(seq 1 120))"
  run script -qec "TERM=xterm LC_ALL=C.UTF-8 bash -c 'source \"${LIB}\"; run_banner W t -- ${long}' 2>&1 >/dev/null" /dev/null
  all="$(printf '%s' "${output}" | sed $'s/\033\\[[0-9;]*m//g' | tr -d '\r\n ┃')"
  [[ "${all}" == *"${long}"* ]]
}

@test "summary prints a step table with a failed step, and the closing line, once at exit through the hook registry" {
  export LC_ALL=C.UTF-8
  run --separate-stderr lib 'step_begin build; step_end 0; step_begin "push $HOME/img"; step_end 3'
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"step"*"result"*"time"* ]]
  [[ "${stderr}" =~ build\ +✓\ +[0-9]+s ]]
  [[ "${stderr}" =~ push\ ~/img\ +✗\ \(exit\ 3\)\ +[0-9]+s ]]
  [[ "${stderr}" == *"✗ 1 of 2 step(s) failed"* ]]
  [ "$(grep -c 'result' <<<"${stderr}")" -eq 1 ]
}

@test "summary counts a step left open at exit as failed, and an explicit call prints only once" {
  export LC_ALL=C.UTF-8
  run --separate-stderr lib 'step_begin a; step_end 0; step_begin b; summary; summary'
  [ "$(grep -c 'result' <<<"${stderr}")" -eq 1 ]
  [[ "${stderr}" =~ b\ +✗\ \(exit\ \?\) ]]
}

@test "summary appends a markdown table to GITHUB_STEP_SUMMARY once under Actions, and not elsewhere" {
  export LC_ALL=C.UTF-8 GITHUB_STEP_SUMMARY="${BATS_TEST_TMPDIR}/sum.md"
  GITHUB_ACTIONS=true run lib 'step_begin build; step_end 0; step_begin push; step_end 1'
  [ "${status}" -eq 0 ]
  [ "$(grep -c '^| step | result | time |' "${GITHUB_STEP_SUMMARY}")" -eq 1 ]
  grep -qE '^\| build \| ✓ \| [0-9]+s \|$' "${GITHUB_STEP_SUMMARY}"
  grep -qE '^\| push \| ✗ \(exit 1\) \| [0-9]+s \|$' "${GITHUB_STEP_SUMMARY}"
  rm "${GITHUB_STEP_SUMMARY}"
  GITHUB_ACTIONS='' run lib 'step_begin build; step_end 0'
  [ ! -e "${GITHUB_STEP_SUMMARY}" ]
}

@test "step_begin refuses a second open step and step_end refuses with none open" {
  run lib 'step_begin a; step_begin b'
  [ "${status}" -eq 1 ]
  run lib 'step_end 0'
  [ "${status}" -eq 1 ]
}

@test "run_banner masks each argument before quoting it, so a secret with a space or $ leaks no part" {
  run --separate-stderr lib 'redact_add "pa ss\$word"; run_banner W t -- "pa ss\$word" "x-pa ss\$word-y"'
  [ "${status}" -eq 0 ]
  [[ "${stderr}" != *"pa"*"ss"*"word"* ]]
  [[ "${stderr}" == *"command "*" *** x-***-y"* ]]
}

@test "the closing line of summary is ✗ with the exit code when the script fails, even if every step passed" {
  export LC_ALL=C.UTF-8
  run --separate-stderr libs 'step_begin a; step_end 0; die x'
  [ "${status}" -eq 1 ]
  [[ "${stderr}" =~ a\ +✓ ]]
  [[ "${stderr}" == *"✗ script exited 1 (0 of 1 step(s) failed)"* ]]
  [[ "${stderr}" != *"✓ 1 step(s)"* ]]
}

@test "summary takes the exit code as an argument: a non-zero one fails the closing line" {
  export LC_ALL=C.UTF-8
  run --separate-stderr lib 'step_begin a; step_end 0; summary 3'
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"✗ script exited 3 (0 of 1 step(s) failed)"* ]]
  [ "$(grep -c 'result' <<<"${stderr}")" -eq 1 ]
}

# need_default_pipe — skip where the child cannot be given the default SIGPIPE while this shell has it ignored
# (GitHub's runner): the test would pass without proving anything.
need_default_pipe() {
  env --default-signal=PIPE true 2>/dev/null && return 0
  [ -z "$(bash -c 'trap -p PIPE')" ] || skip "SIGPIPE is ignored here and env has no --default-signal"
}

@test "a closed pipe on stderr inside summary does not turn exit 0 into 141, and the PIPE trap is as it was" {
  # The child starts with the default SIGPIPE where env can set it: GitHub's runner starts jobs with it ignored,
  # and then the 141 could not happen here at all.
  need_default_pipe
  printf '%s\n' 'source "$1"; before="$(trap -p PIPE)"; step_begin a; step_end 0; sleep 0.3; summary; [ "$before" = "$(trap -p PIPE)" ] && echo same > "$2"; exit 0' > "${BATS_TEST_TMPDIR}/pipe.sh"
  run bash -c 'sig=(); env --default-signal=PIPE true 2>/dev/null && sig=(env --default-signal=PIPE)
    "${sig[@]}" bash "$2" "$1" "$3" 2>&1 >/dev/null | true; echo "rc=${PIPESTATUS[0]}"' _ "${LIB}" "${BATS_TEST_TMPDIR}/pipe.sh" "${BATS_TEST_TMPDIR}/trap.out"
  [ "${output}" = "rc=0" ]
  [ "$(cat "${BATS_TEST_TMPDIR}/trap.out")" = same ]
}

@test "summary puts back a caller's own PIPE trap, and a PIPE that was ignored" {
  # started with the default SIGPIPE: a signal that was ignored at entry (GitHub's runner) cannot be trapped
  need_default_pipe
  printf '%s\n' 'source "$1"; eval "$2"; before="$(trap -p PIPE)"; step_begin a; step_end 0; summary 2>/dev/null' \
    '[ "$before" = "$(trap -p PIPE)" ] && echo "$before"' > "${BATS_TEST_TMPDIR}/trap.sh"
  local sig=()
  env --default-signal=PIPE true 2>/dev/null && sig=(env --default-signal=PIPE)
  run "${sig[@]}" bash "${BATS_TEST_TMPDIR}/trap.sh" "${LIB}" 'trap "echo mine" PIPE'
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"echo mine"* ]]
  run "${sig[@]}" bash "${BATS_TEST_TMPDIR}/trap.sh" "${LIB}" 'trap "" PIPE'
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"trap -- '' SIGPIPE"* ]]
}

@test "a TERM after a passed step ends with a ✗ closing line naming 143" {
  export LC_ALL=C.UTF-8
  run --separate-stderr lib 'step_begin a; step_end 0; kill -TERM $$; sleep 1'
  [ "${status}" -eq 143 ]
  [[ "${stderr}" == *"✗ script exited 143"* ]]
}

@test "a hand-called summary mid-script falls back to the step results" {
  export LC_ALL=C.UTF-8
  run --separate-stderr lib 'step_begin a; step_end 0; summary'
  [[ "${stderr}" == *"✓ 1 step(s)"* ]]
}

@test "ok, fail and warn_line mask registered secrets and strip the home directory" {
  export LC_ALL=C.UTF-8 GITHUB_ACTIONS=true
  run --separate-stderr lib 'redact_add SENTINEL-linekey; fail "bad SENTINEL-linekey $HOME/a"; ok "$HOME/b"; warn_line "SENTINEL-linekey"'
  [[ "${stderr}" != *SENTINEL-linekey* && "${stderr}" != *"${HOME}/"* ]]
  [[ "${stderr}" == *"::error::bad *** ~/a"* ]]
}

@test "the home directory is replaced only at a path boundary" {
  run --separate-stderr lib 'HOME=/srv/u; ok "/srv/u2/x /srv/u/y /srv/u"'
  [ "${stderr}" = "✓ /srv/u2/x ~/y ~" ]
}

@test "summary escapes markdown in step names and prints nothing when the summary file cannot be opened" {
  export LC_ALL=C.UTF-8 GITHUB_ACTIONS=true GITHUB_STEP_SUMMARY="${BATS_TEST_TMPDIR}/s.md"
  N='a|b`c<d>e\f' run lib 'step_begin "$N"; step_end 0'
  grep -qF '| a\|b\`c\<d\>e\\f |' "${GITHUB_STEP_SUMMARY}"
  run --separate-stderr lib 'GITHUB_STEP_SUMMARY=/nonexistent/dir/x; step_begin a; step_end 0'
  [[ "${stderr}" != *"nonexistent"* ]]
}

@test "a title longer than the box wraps and no line overflows 60 columns" {
  need_script
  unset NO_COLOR
  long="$(printf 'T%.0s' $(seq 1 130))"
  run script -qec "TERM=xterm LC_ALL=C.UTF-8 bash -c 'source \"${LIB}\"; run_banner ${long} t -- a' 2>&1 >/dev/null" /dev/null
  while IFS= read -r l; do l="${l%$'\r'}"; l="$(printf '%s' "${l}" | sed $'s/\033\\[[0-9;]*m//g')"; [ "${#l}" -le 60 ]; done <<<"${output}"
  all="$(printf '%s' "${output}" | sed $'s/\033\\[[0-9;]*m//g' | tr -d '\r\n ┃┏━')"
  [[ "${all}" == *"${long}"* ]]
}

@test "the home directory is replaced before punctuation, quotes and newlines, not before a name character" {
  run --separate-stderr lib 'HOME=/srv/u; ok "/srv/u: \"/srv/u\" (/srv/u) /srv/u.bak /srv/u2 /srv/u-x"$'"'"'\n'"'"'"/srv/u"'
  [[ "${stderr}" == *'~: "~" (~) /srv/u.bak /srv/u2 /srv/u-x'* ]]
  [[ "${stderr}" == *$'\n  ~' ]]
}

@test "_lib_qpath leaves a path that is HOME itself as a bare ~" {
  run lib 'HOME=/srv/u; _lib_qpath /srv/u; printf "%s" "$REPLY"'
  [ "${output}" = "~" ]
  run lib 'HOME=/srv/u; _lib_qpath "/srv/u/a b"; printf "%s" "$REPLY"'
  # shellcheck disable=SC2088  # the literal text ~/ is what _lib_qpath must print
  [ "${output}" = '~/a\ b' ]
}

@test "parse_common_flags consumes the common flags, keeps the rest in order, leaves -n and unknown flags" {
  run lib 'parse_common_flags a -q --dry-run -n ns --yes --zzz b; echo "$DRY_RUN $LIB_ASSUME_YES $LIB_QUIET|${LIB_ARGS[*]}"'
  [ "${status}" -eq 0 ]
  [ "${output}" = "true true true|a -n ns --zzz b" ]
  run lib 'parse_common_flags --quiet; echo "$LIB_QUIET|${#LIB_ARGS[@]}"'
  [ "${output}" = "true|0" ]
  run lib 'parse_common_flags --verbose; echo "$LIB_VERBOSE"'
  [ "${output}" = "true" ]
}

@test "run_read: off by default it runs the command, prints nothing and opens no extra descriptor" {
  run --separate-stderr lib 'x=$(run_read printf "%s" data); echo "$x"; [[ -z "${_LIB_VFD:-}" ]] && echo nofd'
  [ "${status}" -eq 0 ]
  [ "${output}" = $'data\nnofd' ]
  [ -z "${stderr}" ]
}

@test "run_read: --verbose prints a hollow-triangle line, %q-quoted, on stderr; stdout stays data" {
  run --separate-stderr lib 'parse_common_flags --verbose; x=$(run_read printf "%s" "a b"); echo "[$x]"'
  [ "${status}" -eq 0 ]
  [ "${output}" = "[a b]" ]
  [ "${stderr}" = '▷ printf %s a\ b' ]
  run --separate-stderr lib 'parse_common_flags -v; run_read true'
  [ "${stderr}" = '▷ true' ]
}

@test "run_read: the line reaches the person past 2>/dev/null and is not in text captured with 2>&1" {
  LIB_VERBOSE=true run --separate-stderr lib 'run_read echo hi 2>/dev/null; y=$(run_read echo cap 2>&1); echo "[$y]"'
  [ "${output}" = $'hi\n[cap]' ]
  [ "${stderr}" = $'▷ echo hi\n▷ echo cap' ]
}

@test "run_read: exit status and stdin pass through, in a pipe and in an if" {
  LIB_VERBOSE=true run --separate-stderr lib 'echo in | run_read cat; run_read false || echo "rc=$?"; if run_read test 1 -eq 2; then echo yes; else echo no; fi'
  [ "${output}" = $'in\nrc=1\nno' ]
}

@test "run_read: a registered value shows as ***, home is shortened" {
  LIB_VERBOSE=true run --separate-stderr lib 'redact_add hunter22; run_read echo pw=hunter22 "$HOME/x" >/dev/null'
  [[ "${stderr}" == *"pw=***"* ]]
  [[ "${stderr}" != *hunter22* ]]
  [[ "${stderr}" == *'~/x'* ]]
}

@test "run_read: a dry run still reads" {
  LIB_VERBOSE=true run --separate-stderr lib 'DRY_RUN=true; run_read echo real'
  [ "${output}" = "real" ]
  [ "${stderr}" = "▷ echo real" ]
}

@test "run_read: the value after --set, --set-string, --set-json, --set-literal shows only up to its first =, then ***" {
  LIB_VERBOSE=true run --separate-stderr lib 'run_read echo --set a=SENTINEL --set-string b=SENTINEL --set-json c={\"k\":\"SENTINEL\"} --set-literal d=SENTINEL >/dev/null'
  [ "${stderr}" = '▷ echo --set a=*** --set-string b=*** --set-json c=*** --set-literal d=***' ]
}

@test "run_read: the one-word --set=... forms are masked the same way" {
  LIB_VERBOSE=true run --separate-stderr lib 'run_read echo --set=a=SENTINEL --set-string=b=SENTINEL --set-json=c=SENTINEL --set-literal=d=SENTINEL >/dev/null'
  [ "${stderr}" = '▷ echo --set=a=*** --set-string=b=*** --set-json=c=*** --set-literal=d=***' ]
}

@test "run_read: a --set list gets one ***, a value with a space is masked whole, and the command gets it unchanged" {
  LIB_VERBOSE=true run --separate-stderr lib 'run_read printf "[%s]" --set a=1,b=SENTINEL --set "p=two words SENTINEL"'
  [ "${output}" = '[--set][a=1,b=SENTINEL][--set][p=two words SENTINEL]' ]
  [ "${stderr}" = '▷ printf \[%s\] --set a=*** --set p=***' ]
}

@test "common.sh sourced twice opens no second descriptor" {
  LIB_VERBOSE=true run bash -c 'source "$1"; one=$(ls /proc/self/fd | wc -l); source "$1"; two=$(ls /proc/self/fd | wc -l); echo "$one $two"' _ "${LIB}"
  [ "${status}" -eq 0 ]
  [ "${output% *}" = "${output#* }" ]
}

@test "a closed stderr does not end a set -e script under LIB_VERBOSE=true" {
  LIB_VERBOSE=true run bash -c 'exec 2>&-; set -e; source "$1"; run_read echo ok; echo after' _ "${LIB}"
  [ "${status}" -eq 0 ]
  [ "${output}" = $'ok\nafter' ]
}

@test "make V=1 exports LIB_VERBOSE to the recipes; without V it stays unset" {
  run env -u LIB_VERBOSE make -s -C "${REPO_ROOT}" V=1 --eval 'stub-show: ; @echo "[$$LIB_VERBOSE]"' stub-show
  [ "${output}" = "[true]" ]
  run env -u LIB_VERBOSE make -s -C "${REPO_ROOT}" --eval 'stub-show: ; @echo "[$$LIB_VERBOSE]"' stub-show
  [ "${output}" = "[]" ]
}

@test "parse_common_flags: -- ends parsing and is dropped; -h calls usage and exits 0" {
  run lib 'parse_common_flags x -- --yes --dry-run -h; echo "${LIB_ASSUME_YES:-false} ${DRY_RUN:-unset}|${LIB_ARGS[*]}"'
  [ "${output}" = "false unset|x --yes --dry-run -h" ]
  run lib 'usage() { echo USAGE-TEXT; }; parse_common_flags -h; echo not-reached'
  [ "${status}" -eq 0 ]
  [ "${output}" = "USAGE-TEXT" ]
  run lib 'usage() { echo USAGE-TEXT; }; parse_common_flags --help'
  [ "${output}" = "USAGE-TEXT" ]
}

@test "confirm_break_glass: no terminal and no override returns 2, and --yes does not answer it" {
  export LIB_TEST_ONLY_TTY_DEVICE="${BATS_TEST_TMPDIR}/absent"
  run --separate-stderr lib 'LIB_ASSUME_YES=true; confirm_break_glass wipe-db "drops the data"'
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"wipe-db"* && "${stderr}" == *"LIB_BREAK_GLASS=wipe-db"* ]]
  run lib 'confirm_break_glass wipe-db'
  [ "${status}" -eq 2 ]
}

@test "confirm_break_glass: the exact operation name is accepted, a wrong phrase or yes is refused" {
  answer wipe-db
  run lib 'confirm_break_glass wipe-db "drops the data"'
  [ "${status}" -eq 0 ]
  grep -q "type wipe-db to proceed" "${LIB_TEST_ONLY_TTY_DEVICE}"
  grep -q "drops the data" "${LIB_TEST_ONLY_TTY_DEVICE}"
  answer YES
  run lib 'confirm_break_glass wipe-db'
  [ "${status}" -eq 1 ]
  answer y
  run lib 'LIB_ASSUME_YES=true; confirm_break_glass wipe-db'
  [ "${status}" -eq 1 ]
}

@test "confirm_break_glass: LIB_BREAK_GLASS must equal the name; dry-run passes; a real terminal works" {
  export LIB_TEST_ONLY_TTY_DEVICE="${BATS_TEST_TMPDIR}/absent"
  LIB_BREAK_GLASS=wipe-db run lib 'confirm_break_glass wipe-db'
  [ "${status}" -eq 0 ]
  LIB_BREAK_GLASS=1 run lib 'confirm_break_glass wipe-db'
  [ "${status}" -eq 2 ]
  run lib 'DRY_RUN=true; confirm_break_glass wipe-db'
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"dry-run"* ]]
  unset LIB_TEST_ONLY_TTY_DEVICE
  need_script
  # The answer comes from the terminal, never from the piped stdin. script(1) runs the string with $SHELL, or sh
  # when it is unset: plain POSIX (a pipe, not <<<) feeds the piped stdin; the <<< line is typed on the terminal.
  # Type a whole line, not just an end of file: one that arrives before `read -e` changes the terminal's mode
  # is lost, and the read never ends. The timeout turns any such hang into a failure.
  run timeout -k 2 20 script -qec "printf wipe-db | bash -c 'source \"${LIB}\"; confirm_break_glass wipe-db; echo rc=\$?'" /dev/null <<<"no"
  [[ "${output}" == *"rc=1"* ]]
  run timeout -k 2 20 script -qec "printf no | bash -c 'source \"${LIB}\"; confirm_break_glass wipe-db; echo rc=\$?'" /dev/null <<<"wipe-db"
  [[ "${output}" == *"rc=0"* ]]
}

# locked CODE — a script that sources the library with a private lock directory and runs CODE.
locked() { env -u TMPDIR -u HOME XDG_RUNTIME_DIR="${BATS_TEST_TMPDIR}/run" bash -c 'mkdir -p "$XDG_RUNTIME_DIR"; chmod 700 "$XDG_RUNTIME_DIR"; source "$1"; eval "$2"' _ "${LIB}" "$1"; }

@test "run_lock: a second holder is refused with exit 2 naming the first pid and command" {
  run --separate-stderr locked 'run_lock t1; echo "me=$$"; ( run_lock t1 ); echo "second=$?"'
  me="${output#me=}"; me="${me%%$'\n'*}"
  [[ "${output}" == *"second=2"* ]]
  [[ "${stderr}" == *"another run holds lock 't1' (pid ${me}, "* ]]
  [[ "$(stat -c %a "${BATS_TEST_TMPDIR}/run/${PROJECT}-locks")" =~ ^2?700$ ]]   # 2700 where the temp directory is setgid
}

@test "run_lock: released at exit, and on TERM (exit 143), and the holder line stays (information only)" {
  run locked 'run_lock t2'
  [ "${status}" -eq 0 ]
  [ -s "${BATS_TEST_TMPDIR}/run/${PROJECT}-locks/t2.lock" ]   # the holder line stays: information only
  run locked 'run_lock t2; echo got'
  [ "${output}" = "got" ]
  run locked 'run_lock t3; kill -TERM $$; sleep 5'
  [ "${status}" -eq 143 ]
  run locked 'run_lock t3; echo again'
  [ "${output}" = "again" ]
}

@test "run_lock refuses a symlinked lock file, a symlinked directory and a bad name" {
  d="${BATS_TEST_TMPDIR}/run/${PROJECT}-locks"
  mkdir -p "${d}"; chmod 700 "${d}"; ln -s "${BATS_TEST_TMPDIR}/victim" "${d}/t4.lock"
  run --separate-stderr locked 'run_lock t4'
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"symlink"* ]]
  [ ! -e "${BATS_TEST_TMPDIR}/victim" ]
  # a symlinked directory is resolved physically; this target is mode 775, so it is refused (no fallback here)
  local run_dir="${BATS_TEST_TMPDIR}/run"
  rm -rf "${run_dir}"; mkdir -p "${BATS_TEST_TMPDIR}/elsewhere" "${run_dir}"; chmod 700 "${run_dir}"
  chmod 775 "${BATS_TEST_TMPDIR}/elsewhere"
  ln -s "${BATS_TEST_TMPDIR}/elsewhere" "${d}"
  run --separate-stderr locked 'run_lock t5'
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"not 700"* && "${stderr}" == *"no safe lock directory"* ]]
  run locked 'run_lock "../x"'
  [ "${status}" -eq 2 ]
}

@test "run_lock names its directory after project.yaml, and app when there is no readable name" {
  tree="${BATS_TEST_TMPDIR}/tree"
  mkdir -p "${tree}/scripts/lib"; cp "${LIB}" "${tree}/scripts/lib/common.sh"
  printf 'name: acme\n' >"${tree}/project.yaml"
  LIB="${tree}/scripts/lib/common.sh" run locked 'run_lock a'
  [ "${status}" -eq 0 ]
  [ -f "${BATS_TEST_TMPDIR}/run/acme-locks/a.lock" ]
  rm "${tree}/project.yaml"
  LIB="${tree}/scripts/lib/common.sh" run locked 'run_lock b'
  [ "${status}" -eq 0 ]
  [ -f "${BATS_TEST_TMPDIR}/run/app-locks/b.lock" ]
}

@test "run_lock exits 127 without flock" {
  run -127 bash -c 'PATH="$BATS_TEST_TMPDIR/empty"; mkdir -p "$PATH"; source "$LIB"; run_lock x'
  [[ "${output}" == *"flock"* ]]
}

@test "retry: succeeds on the 2nd try, logs the attempt, sleeps with doubling delay" {
  export LIB_RETRY_SLEEP=echo
  run --separate-stderr lib 'f() { [[ -e "$1" ]] && return 0; : >"$1"; return 1; }; retry -n 3 -d 2 -- f "$1"' "${BATS_TEST_TMPDIR}/flag"
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"attempt 1/3 failed (exit 1); retrying in 2s"* ]]
  [[ "${output}" == "2" ]]
}

@test "retry: gives up after N attempts with the last exit code; delay doubles" {
  export LIB_RETRY_SLEEP=echo
  run --separate-stderr lib 'retry -n 3 -d 1 -- bash -c "exit 7"'
  [ "${status}" -eq 7 ]
  [ "${output}" = $'1\n2' ]
  [[ "${stderr}" == *"attempt 3/3 failed (exit 7); giving up"* ]]
}

@test "retry does not retry exit 2 or a signal exit (130), and rejects misuse" {
  export LIB_RETRY_SLEEP=:
  run --separate-stderr lib 'retry -n 5 -- bash -c "echo x >>$1; exit 2"' "${BATS_TEST_TMPDIR}/c2"
  [ "${status}" -eq 2 ]
  [ "$(wc -l <"${BATS_TEST_TMPDIR}/c2")" -eq 1 ]
  run --separate-stderr lib 'retry -n 5 -- bash -c "echo x >>$1; exit 130"' "${BATS_TEST_TMPDIR}/c130"
  [ "${status}" -eq 130 ]
  [ "$(wc -l <"${BATS_TEST_TMPDIR}/c130")" -eq 1 ]
  run lib 'retry -n 0 -- true'
  [ "${status}" -eq 2 ]
  run lib 'retry -n 2 true'
  [ "${status}" -eq 2 ]
}

@test "parse_common_flags: --quiet with --verbose, in either order, is misuse (exit 2)" {
  run --separate-stderr lib 'parse_common_flags -q --verbose'
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"--quiet"*"--verbose"* ]]
  run lib 'parse_common_flags --verbose --quiet'
  [ "${status}" -eq 2 ]
}

@test "parse_common_flags -h falls back to print_usage, then to a header message" {
  run lib 'print_usage() { echo PRINT-USAGE; }; parse_common_flags -h'
  [ "${status}" -eq 0 ]
  [ "${output}" = "PRINT-USAGE" ]
  run lib 'usage() { echo U; }; print_usage() { echo P; }; parse_common_flags -h'
  [ "${output}" = "U" ]
  run lib 'parse_common_flags -h'
  [[ "${output}" == *"script header"* ]]
}

@test "retry: -n, -d and -t without a value are misuse and do not loop" {
  for f in -n -d -t; do
    run timeout 5 bash -c 'source "$LIB"; retry "$1"' _ "${f}"
    [ "${status}" -eq 2 ]
    run timeout 5 bash -c 'source "$LIB"; retry -n 2 "$1"' _ "${f}"
    [ "${status}" -eq 2 ]
  done
}

@test "retry masks a registered secret in its warning, before quoting" {
  export LIB_RETRY_SLEEP=:
  run --separate-stderr lib 'redact_add "Tok3n!x"; retry -n 2 -- bash -c "exit 1" "https://h/?t=Tok3n!x"'
  [ "${status}" -eq 1 ]
  [[ "${stderr}" != *"Tok3n"* ]]
  [[ "${stderr}" == *"***"* ]]
}

@test "retry -t: a timed-out command is retried and returns 124 after N attempts" {
  export LIB_RETRY_SLEEP=:
  run --separate-stderr lib 'retry -n 2 -t 1 -- sleep 5'
  [ "${status}" -eq 124 ]
  [[ "${stderr}" == *"attempt 1/2"* && "${stderr}" == *"attempt 2/2 failed (exit 124)"* ]]
}

@test "retry does not retry 126 or 127, and -t with no timeout(1) is a clear 127 up front" {
  export LIB_RETRY_SLEEP=:
  for c in 126 127; do
    : >"${BATS_TEST_TMPDIR}/n${c}"
    run -"${c}" lib 'retry -n 5 -- bash -c "echo x >>$1; exit $2"' "${BATS_TEST_TMPDIR}/n${c}" "${c}"
    [ "${status}" -eq "${c}" ]
    [ "$(wc -l <"${BATS_TEST_TMPDIR}/n${c}")" -eq 1 ]
  done
  run -127 bash -c 'PATH="$BATS_TEST_TMPDIR/empty2"; mkdir -p "$PATH"; source "$LIB"; retry -n 3 -t 1 -- true'
  [[ "${output}" == *"timeout"* ]]
}

@test "retry: 70 attempts with a growing delay never overflows the delay, and ends with the last code" {
  export LIB_RETRY_SLEEP=echo
  run lib 'retry -n 70 -d 1 -- bash -c "exit 9" 2>/dev/null'
  [ "${status}" -eq 9 ]
  [ "$(printf '%s\n' "${lines[@]}" | sort -n | tail -1)" -eq 300 ]
  [ "$(printf '%s\n' "${lines[@]}" | sort -n | head -1)" -eq 1 ]
  run lib 'retry -n 70 -d 0 -- bash -c "exit 9" 2>/dev/null'
  [ "${status}" -eq 9 ]
}

@test "confirm_break_glass masks the operation, the reason and the dry-run line, and flags the test hook" {
  answer 'sec-op'
  run --separate-stderr lib 'redact_add "SecretValue1"; HOME=/srv/u; confirm_break_glass sec-op "drop SecretValue1 in /srv/u/data"'
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"test hook"* ]]
  grep -q "drop \*\*\* in ~/data" "${LIB_TEST_ONLY_TTY_DEVICE}"
  run ! grep -q SecretValue1 "${LIB_TEST_ONLY_TTY_DEVICE}"
  run lib 'redact_add "SecretValue1"; DRY_RUN=true; confirm_break_glass SecretValue1-op'
  [[ "${output}" != *SecretValue1* ]]
}

@test "run_lock: a lock still held by a child of an exited holder names the dead pid and gives the fuser hint" {
  export XDG_RUNTIME_DIR="${BATS_TEST_TMPDIR}/run"; mkdir -p "${XDG_RUNTIME_DIR}"; chmod 700 "${XDG_RUNTIME_DIR}"
  run bash -c 'source "$LIB"; run_lock t6; sleep 4 >/dev/null 2>&1 & disown; echo "$$"'
  holder="${output}"
  run --separate-stderr bash -c 'source "$LIB"; run_lock t6'
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"pid ${holder}"* ]]
  [[ "${stderr}" == *"child"* && "${stderr}" == *"fuser -v"* ]]
  [[ "${stderr}" != *"unknown"* ]]
}

# stat_foreign SUFFIX — a stat stub in $BATS_TEST_TMPDIR/sbin reporting owner 4242 for any path ending in SUFFIX.
stat_foreign() {
  mkdir -p "${BATS_TEST_TMPDIR}/sbin"
  printf '#!/bin/sh\nfor a; do l="$a"; done\ncase "$l" in *%s) echo "4242 755"; exit 0;; esac\nexec /usr/bin/stat "$@"\n' "$1" >"${BATS_TEST_TMPDIR}/sbin/stat"
  chmod +x "${BATS_TEST_TMPDIR}/sbin/stat"
}

@test "run_lock: without XDG_RUNTIME_DIR it uses TMPDIR, else HOME/.cache; a loose directory mode is refused; missing flock says util-linux" {
  export HOME="${BATS_TEST_TMPDIR}/home" TMPDIR="${BATS_TEST_TMPDIR}/tmpd"; mkdir -p "${HOME}" "${TMPDIR}"; chmod 755 "${TMPDIR}"   # a 775 parent (umask 002) is skipped
  run env -u XDG_RUNTIME_DIR bash -c 'source "$LIB"; run_lock t7'
  [ "${status}" -eq 0 ]
  [ -f "${TMPDIR}/${PROJECT}-locks/t7.lock" ]
  run env -u XDG_RUNTIME_DIR -u TMPDIR bash -c 'source "$LIB"; run_lock t7'
  [ "${status}" -eq 0 ]
  [ -f "${HOME}/.cache/${PROJECT}/locks/t7.lock" ]
  export XDG_RUNTIME_DIR="${BATS_TEST_TMPDIR}/run2"; mkdir -p "${XDG_RUNTIME_DIR}/${PROJECT}-locks"; chmod 770 "${XDG_RUNTIME_DIR}/${PROJECT}-locks"
  run --separate-stderr env -u TMPDIR -u HOME bash -c 'source "$LIB"; run_lock t8'
  [ "${status}" -eq 2 ]
  [[ "${stderr}" =~ mode\ 2?770,\ not\ 700\;\ run\ chmod\ 700 ]]   # 2770 where the temp directory is setgid
  run -127 --separate-stderr bash -c 'PATH="$BATS_TEST_TMPDIR/empty3"; mkdir -p "$PATH"; source "$LIB"; run_lock x'
  [[ "${stderr}" == *"util-linux"* ]]
}

@test "run_lock asks the shell who runs it, not id: it works when id reports another user" {
  # setup stubs id as user 1000; on GitHub's runners the real user is 1001, and every lock directory was refused
  export STUB_UID=$((EUID + 1))
  [ "$(id -u)" = "${STUB_UID}" ]
  run --separate-stderr locked 'run_lock t13; echo got'
  [ "${status}" -eq 0 ]
  [ "${output}" = got ]
  [ -z "${stderr}" ]
}

@test "run_lock: a parent that group or others can write is skipped unless sticky; 755 and 1777 work" {
  local mode
  for mode in 755 1777 775 777 2770; do
    rm -rf "${BATS_TEST_TMPDIR}/p"; mkdir "${BATS_TEST_TMPDIR}/p"; chmod "${mode}" "${BATS_TEST_TMPDIR}/p"
    run --separate-stderr env -u TMPDIR -u HOME XDG_RUNTIME_DIR="${BATS_TEST_TMPDIR}/p" bash -c 'source "$LIB"; run_lock t14; echo got'
    case "${mode}" in
      755|1777) [ "${status}" -eq 0 ]; [ "${output}" = got ] ;;
      *) [ "${status}" -eq 2 ]; [[ "${stderr}" == *"can be written by group or others"* ]] ;;
    esac
  done
}

@test "run_lock: a lock directory with the setgid bit works (2700); group rights with that bit are still refused" {
  # a directory made under a setgid parent inherits the bit, and chmod 700 keeps it; set here directly, so that the test
  # does not depend on the machine's temp directory. /usr/bin/id: setup stubs id.
  d="${BATS_TEST_TMPDIR}/run/${PROJECT}-locks"
  mkdir -p "${d}"; chgrp "$(/usr/bin/id -g)" "${d}"; chmod 2700 "${d}"
  [ "$(stat -c %a "${d}")" = 2700 ]   # else this test proves nothing
  run --separate-stderr locked 'run_lock t12; echo got'
  [ "${status}" -eq 0 ]
  [ "${output}" = got ]
  chmod 2770 "${d}"
  run --separate-stderr locked 'run_lock t12'
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"mode 2770, not 700; run chmod 700"* ]]
}

@test "run_lock: a TMPDIR written as tmp//x whose parent belongs to another user is skipped, and the next candidate works" {
  export HOME="${BATS_TEST_TMPDIR}/home"; mkdir -p "${HOME}" "${BATS_TEST_TMPDIR}/tmpd/x"
  stat_foreign "/x"
  run --separate-stderr env -u XDG_RUNTIME_DIR TMPDIR="${BATS_TEST_TMPDIR}/tmpd//x" PATH="${BATS_TEST_TMPDIR}/sbin:${PATH}" bash -c 'source "$LIB"; run_lock t9'
  [ "${status}" -eq 0 ]
  [[ "${stderr}" == *"lock directory skipped"*"not yours"* ]]
  [ -f "${HOME}/.cache/${PROJECT}/locks/t9.lock" ]
}

@test "run_lock: ~/.cache as a symlink into a directory whose real parent is another user's is skipped; all skipped is exit 2" {
  export HOME="${BATS_TEST_TMPDIR}/home"; mkdir -p "${HOME}" "${BATS_TEST_TMPDIR}/other/${PROJECT}"
  ln -s "${BATS_TEST_TMPDIR}/other" "${HOME}/.cache"
  stat_foreign "/other/${PROJECT}"
  run --separate-stderr env -u XDG_RUNTIME_DIR -u TMPDIR PATH="${BATS_TEST_TMPDIR}/sbin:${PATH}" bash -c 'source "$LIB"; run_lock t10'
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"parent is not yours"* && "${stderr}" == *"no safe lock directory"* ]]
}

@test "run_lock: the holder line "PID command" is written into the lock file" {
  run locked "run_lock t11; cat \"\$XDG_RUNTIME_DIR/${PROJECT}-locks/t11.lock\""
  [ "${status}" -eq 0 ]
  [[ "${output}" =~ ^[0-9]+\  ]]
}

@test "run_lock: two runs in a row leave exactly one holder line, naming the second run, and a contender names it" {
  run locked 'run_lock t12; echo "$$"'
  [ "${status}" -eq 0 ]
  first="${output}"
  run --separate-stderr locked 'run_lock t12; echo "$$"; f="$XDG_RUNTIME_DIR/'"${PROJECT}"'-locks/t12.lock"; wc -l <"$f"; cat "$f"; ( run_lock t12 )'
  [ "${status}" -eq 2 ]
  second="${lines[0]}"
  [ "${second}" != "${first}" ]
  [ "${lines[1]}" -eq 1 ]
  [[ "${lines[2]}" == "${second} "* ]]
  [[ "${stderr}" == *"another run holds lock 't12' (pid ${second}, _); wait"* ]]
  [ "$(wc -c <"${BATS_TEST_TMPDIR}/run/${PROJECT}-locks/t12.lock")" -eq 256 ]
  # Stand-in for BSD behaviour (not emulable on Linux, where /dev/fd/N reopens with O_TRUNC):
  # run_lock never writes via /dev/fd and never opens the lock path with >, >> or >|.
  run bash -c 'source "$LIB"; declare -f run_lock'
  bad='(^|[^<])(>|>>|>[|]) *"(\$\{file\}|/dev/fd/)'
  [[ ! "${output}" =~ ${bad} ]]
  [[ "${output}" == *'<> "${file}"'* ]]
}

@test "run_lock: a lock file replaced right after flock is refused with exit 2 and nothing is written" {
  run --separate-stderr locked 'f="$XDG_RUNTIME_DIR/'"${PROJECT}"'-locks/t13.lock"
    flock() { command flock "$@" || return; mv "$f" "$f.old"; : >"$f"; }
    run_lock t13'
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"lock file changed while opening"* ]]
  [ ! -s "${BATS_TEST_TMPDIR}/run/${PROJECT}-locks/t13.lock" ]
  [ ! -s "${BATS_TEST_TMPDIR}/run/${PROJECT}-locks/t13.lock.old" ]
}

@test "retry arms nothing and refuses nothing when the script has its own EXIT, INT, TERM or HUP trap" {
  run bash -c 'source "$LIB"; trap "rm -f x" EXIT; retry -- true; echo rc=$?'
  [ "${status}" -eq 0 ]
  [ "${output}" = "rc=0" ]
  run bash -c 'source "$LIB"; trap "echo t" INT; retry -n 2 -- true; trap -p INT'
  [ "${status}" -eq 0 ]
  [[ "${output}" == "trap -- 'echo t' "*INT ]]
  run bash -c 'source "$LIB"; trap "echo bye" EXIT; out=$(retry -- echo hi); echo "$out"'
  [ "${status}" -eq 0 ]
  [ "${output}" = $'hi\nbye' ]
}

@test "retry: an INT during attempt 1 ends the script (130) even when CMD traps INT and exits 1" {
  export LIB_RETRY_SLEEP=:
  : >"${BATS_TEST_TMPDIR}/att"
  run bash -c 'source "$LIB"; retry -n 3 -- bash -c "trap \"exit 1\" INT; echo x >>$1; kill -INT $$; sleep 1; exit 1"' _ "${BATS_TEST_TMPDIR}/att"
  [ "${status}" -eq 130 ]
  [ "$(wc -l <"${BATS_TEST_TMPDIR}/att")" -eq 1 ]
}

# ---- project.yaml: the project's name (lib_project_name) --------------------------------------------------------
# project TEXT... — writes TEXT (printf format) as a project.yaml of the test's own; its path is in $P.
project() {
  P="${BATS_TEST_TMPDIR}/project.yaml"
  # shellcheck disable=SC2059 # the format is the file's text
  printf -- "$1" >"${P}"
}

@test "lib_project_name prints the name, from a bare, quoted, commented or CRLF line" {
  local text
  for text in 'name: acme-orders\n' 'name: "acme-orders"\n' "name: 'acme-orders'\n" \
    '# comment\n\nname: acme-orders # after\n' 'name: "acme-orders"  # after\r\n' '# c\r\nname: acme-orders\r\n' 'name: acme-orders'; do
    project "${text}"
    run --separate-stderr lib 'lib_project_name "$1"' "${P}"
    [ "${status}" -eq 0 ]
    [ "${output}" = "acme-orders" ]
    [ -z "${stderr}" ]
  done
}

@test "lib_project_name reads the repository's project.yaml when no file is given" {
  run lib 'lib_project_name'
  [ "${status}" -eq 0 ]
  [ "${output}" = "$(sed -n 's/^name: *//p' "${REPO_ROOT}/project.yaml")" ]
}

@test "a missing or malformed name stops with exit 2, and the message names the file" {
  local text long
  long="a$(printf '%041d' 0)"
  for text in '' '# only a comment\n' 'name:\n' 'name:acme\n' '  name: acme\n' 'name: acme\nname: acme\n' \
    'name: acme\nowner: me\n' 'title: acme\n' 'name: "acme\n' "name: 'acme\"\n" 'name: a b\n' 'name: acme#x\n' \
    'name: Acme\n' 'name: acme_orders\n' 'name: 1acme\n' 'name: -acme\n' 'name: acme-\n' 'name: ""\n' 'name: a.b\n' \
    '---\nname: acme\n' "name: ${long}\n"; do
    project "${text}"
    run --separate-stderr libs 'x="$(lib_project_name "$1")" || exit; echo "not-reached $x"' "${P}"
    [ "${status}" -eq 2 ]
    [ -z "${output}" ]
    [[ "${stderr}" == *"${P}"* ]]
  done
  run --separate-stderr lib 'lib_project_name "$1"' "${BATS_TEST_TMPDIR}/none.yaml"
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"${BATS_TEST_TMPDIR}/none.yaml"* ]]
}

@test "a name has at most 41 characters: <name>-postgresql is a StatefulSet's name (52)" {
  local n
  n="a$(printf '%040d' 0)"
  project "name: ${n}\n"
  run lib 'lib_project_name "$1"' "${P}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "${n}" ]
}

# name_tree CHART — a tree of the test's own with the library and a chart called CHART; $T is its root, $LIB its library.
name_tree() {
  T="${BATS_TEST_TMPDIR}/tree"
  mkdir -p "${T}/scripts" "${T}/charts/app"
  cp -R "${REPO_ROOT}/scripts/lib" "${T}/scripts/"
  printf 'apiVersion: v2\nname: %s # the chart\ndependencies:\n  - name: other\n' "$1" >"${T}/charts/app/Chart.yaml"
  export LIB="${T}/scripts/lib/common.sh"
}

@test "lib_chart_name prints the name of the chart, and exits 2 naming the file when it cannot" {
  name_tree zeta-billing
  run lib 'lib_chart_name'
  [ "${status}" -eq 0 ]
  [ "${output}" = zeta-billing ]
  printf 'name: "quoted-one"\r\n' >"${T}/charts/app/Chart.yaml"
  run lib 'lib_chart_name'
  [ "${output}" = quoted-one ]
  local text
  for text in 'version: 1\n' 'name:\n' '  name: indented\n'; do
    # shellcheck disable=SC2059 # the format is the file's text
    printf "${text}" >"${T}/charts/app/Chart.yaml"
    run --separate-stderr lib 'lib_chart_name'
    [ "${status}" -eq 2 ]
    [[ "${stderr}" == *"${T}/charts/app/Chart.yaml"* ]]
  done
  rm "${T}/charts/app/Chart.yaml"
  run --separate-stderr lib 'lib_chart_name'
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"Chart.yaml"* ]]
}

# chart_commit DIR... — commits a repository at $T whose charts are the folders DIR under charts/.
chart_commit() {
  local d
  rm -rf "${T}/charts"
  for d in "$@"; do
    mkdir -p "${T}/charts/${d}"
    printf 'name: %s\n' "${d}" >"${T}/charts/${d}/Chart.yaml"
  done
  [[ -d "${T}/.git" ]] || git -c init.defaultBranch=main init -q "${T}"
  git -C "${T}" add -A charts
  GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 git -C "${T}" -c user.name=t -c user.email=t@example.test \
    -c commit.gpgsign=false commit -q -m "$*"
}

@test "lib_chart_of_commit finds an older commit's chart under charts/app or under its former folder" {
  name_tree app
  local dir out
  for dir in app former-name; do
    chart_commit "${dir}"
    rm -rf "${T}/charts" # the commit is read, not the working tree
    out="${BATS_TEST_TMPDIR}/out-${dir}"
    mkdir -p "${out}"
    run lib 'lib_chart_of_commit HEAD "$1"' "${out}"
    [ "${status}" -eq 0 ]
    [ "${output}" = "${out}/charts/${dir}" ]
    grep -qx "name: ${dir}" "${output}/Chart.yaml"
  done
}

@test "lib_chart_dir_in takes charts/app beside another chart, and exits 2 when it cannot tell which one" {
  name_tree app
  mkdir -p "${T}/charts/other"
  : >"${T}/charts/other/Chart.yaml"
  run lib 'lib_chart_dir_in "$1"' "${T}"
  [ "${output}" = "${T}/charts/app" ]
  rm "${T}/charts/app/Chart.yaml"
  mkdir -p "${T}/charts/third"
  : >"${T}/charts/third/Chart.yaml"
  run --separate-stderr lib 'lib_chart_dir_in "$1"' "${T}"
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"${T}/charts"* ]]
  rm -rf "${T}/charts"
  run --separate-stderr lib 'lib_chart_dir_in "$1"' "${T}"
  [ "${status}" -eq 2 ]
  [ -z "${output}" ]
}

@test "lib_chart_of_commit fails for a commit without a chart" {
  name_tree app
  chart_commit app
  GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 git -C "${T}" -c user.name=t -c user.email=t@example.test \
    -c commit.gpgsign=false commit -q --allow-empty -m empty
  git -C "${T}" rm -rq charts
  GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 git -C "${T}" -c user.name=t -c user.email=t@example.test \
    -c commit.gpgsign=false commit -q -m gone
  mkdir -p "${BATS_TEST_TMPDIR}/out"
  run --separate-stderr lib 'lib_chart_of_commit HEAD "$1"' "${BATS_TEST_TMPDIR}/out"
  [ "${status}" -ne 0 ]
  [ -z "${output}" ]
}

@test "an adopted tree whose project.yaml still holds the template's placeholder stops with exit 2" {
  name_tree app
  local placeholder call
  placeholder="your-""service-name"
  printf 'name: %s\n' "${placeholder}" >"${T}/project.yaml"
  run lib 'lib_release_from_project' # the template itself: no record of an adoption
  [ "${status}" -eq 0 ]
  [ "${output}" = "${placeholder}" ]
  echo v5.0.0 >"${T}/.template-version"
  for call in 'lib_default_release' 'x="$(lib_helm_ns app dev)"' 'x="$(lib_release_from_project)"' 'x="$(lib_release_fullname dev)"'; do
    run --separate-stderr libs "${call}; echo not-reached"
    [ "${status}" -eq 2 ]
    [ -z "${output}" ]
    [[ "${stderr}" == *"${T}/project.yaml"* && "${stderr}" == *"${placeholder}"* ]]
    [[ "${stderr}" == *"name of the running release"* && "${stderr}" == *DEPLOY_RELEASE* && "${stderr}" == *SERVICE_NAME* ]]
  done
  DEPLOY_RELEASE="${placeholder}" run lib 'lib_default_release; lib_helm_ns app dev'
  [ "${status}" -eq 0 ]
  [ "${output}" = "${placeholder}-dev" ]
  printf 'name: zeta\n' >"${T}/project.yaml"
  run lib 'lib_release_from_project'
  [ "${status}" -eq 0 ]
  [ "${output}" = zeta ]
}

# values FILE TEXT — a values file of the test tree's chart (printf format).
values() {
  # shellcheck disable=SC2059 # the format is the file's text
  printf -- "$2" >"${T}/charts/app/$1"
}

@test "lib_release_fullname is fullnameOverride of the environment's values, else of values.yaml, else the release" {
  name_tree app
  export DEPLOY_RELEASE=shop
  values values.yaml 'fullnameOverride: ""\nnested:\n  fullnameOverride: no\n'
  run lib 'lib_release_fullname; lib_release_fullname dev'
  [ "${output}" = $'shop\nshop' ]
  values values.yaml 'fullnameOverride: base-name # why\n'
  values values.qa.yaml 'fullnameOverride: "qa-name"\r\n'
  values values.prod.yaml "fullnameOverride: ''\n" # empty in the environment's file: the release again
  run lib 'lib_release_fullname dev; lib_release_fullname qa; lib_release_fullname prod'
  [ "${status}" -eq 0 ]
  [ "${output}" = $'base-name\nqa-name\nshop' ]
  values values.yaml "fullnameOverride: a$(printf '%061d' 0)-tail\n" # cut at 63, then one - dropped, as the chart does
  run lib 'lib_release_fullname'
  [ "${output}" = "a$(printf '%061d' 0)" ]
  values values.yaml 'fullnameOverride: &x name\n'
  run --separate-stderr lib 'lib_release_fullname'
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"values.yaml"* ]]
}

@test "lib_expand_names fills {release} and {fullname}, and reads nothing for a text without them" {
  name_tree app
  run lib 'lib_expand_names "plain text" dev'
  [ "${status}" -eq 0 ]
  [ "${output}" = "plain text" ]
  values values.dev.yaml 'fullnameOverride: old\n'
  DEPLOY_RELEASE=shop run lib 'lib_expand_names "{release} {fullname}-backend {fullname}" dev'
  [ "${output}" = "shop old-backend old" ]
}

@test "DEPLOY_RELEASE wins without reading the file; without it the file gives the release" {
  name_tree file
  DEPLOY_RELEASE=acme run --separate-stderr lib 'lib_helm_ns app dev; lib_default_release; echo "$DEPLOY_RELEASE"'
  [ "${status}" -eq 0 ]
  [ "${output}" = $'acme-dev\nacme' ]
  [ -z "${stderr}" ]
  run --separate-stderr libs 'x="$(lib_helm_ns app dev)"; echo "not-reached $x"'
  [ "${status}" -eq 2 ]
  [[ "${stderr}" == *"${T}/project.yaml"* ]]
  printf 'name: from-file\n' >"${T}/project.yaml"
  run lib 'lib_helm_ns db qa; lib_default_release; echo "$DEPLOY_RELEASE"'
  [ "${status}" -eq 0 ]
  [ "${output}" = $'from-file-qa-db\nfrom-file' ]
}
