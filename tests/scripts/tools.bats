#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# tools.bats — scripts/tools.sh runs mise from the repository root with repo-local directories, ignoring the
# caller's environment and the user's global config. Offline: the installed mise is a stub; the real one
# (when .tools/bin/mise exists) must also see nothing of a hostile config in the home directory, and
# installs a fixture tool from a local server, locked, or refuses it when a checksum has changed.
# -----------------------------------------------------------------------------

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  export HOME="${BATS_TEST_TMPDIR}/home"
  PROJ="${HOME}/proj"
  mkdir -p "${PROJ}/scripts/lib" "${PROJ}/tools" "${HOME}/.config/mise"
  cp "${REPO_ROOT}/scripts/tools.sh" "${REPO_ROOT}/scripts/safe_extract.py" "${PROJ}/scripts/"
  cp "${REPO_ROOT}/scripts/lib/sha256.sh" "${PROJ}/scripts/lib/"
  cp "${REPO_ROOT}/mise.toml" "${PROJ}/"
  TOOLS="${PROJ}/.tools"
}

# A mise release archive whose mise prints where it runs and the environment it got.
stub_mise_archive() {
  # shellcheck disable=SC2016 # the stub expands $(pwd) itself
  printf '#!/bin/sh\necho "cwd=$(pwd)"\nenv | grep -E "^(MISE_|GITHUB_|GH_)" | sort\n' >"${BATS_TEST_TMPDIR}/mise-linux-x64"
  chmod +x "${BATS_TEST_TMPDIR}/mise-linux-x64"
  SHA="$(sha256sum "${BATS_TEST_TMPDIR}/mise-linux-x64" | cut -d' ' -f1)"
  printf 'mise\t9.9.9\tlinux-amd64\tfile://%s\t%s\nmise\t9.9.9\tdarwin-arm64\tfile://%s\t%s\n' \
    "${BATS_TEST_TMPDIR}/mise-linux-x64" "${SHA}" "${BATS_TEST_TMPDIR}/mise-linux-x64" "${SHA}" >"${PROJ}/tools/pins.tsv"
}

tools() {
  run env PINS="${PROJ}/tools/pins.tsv" TOOLS_DIR="${TOOLS}" TOOLS_PROTO=file "$@"
}

@test "mise runs from the repository root with repo-local dirs, whatever the caller exports" {
  # The stub prints its whole environment, which holds the branch name on CI (GITHUB_HEAD_REF): the markers are
  # words that no branch name contains.
  local marker=caller-value-must-not-reach-mise
  stub_mise_archive
  tools bash "${PROJ}/scripts/tools.sh" install mise
  [ "${status}" -eq 0 ]
  cd /
  run env PINS="${PROJ}/tools/pins.tsv" TOOLS_DIR="${TOOLS}" \
    MISE_DATA_DIR="/${marker}" MISE_CONFIG_DIR="${HOME}/.config/mise" MISE_GLOBAL_CONFIG_FILE="${HOME}/.config/mise/config.toml" \
    GITHUB_TOKEN="${marker}" MISE_GITHUB_TOKEN="${marker}" GH_TOKEN="${marker}" \
    MISE_NODE_VERSION=20.0.0 MISE_JOBS=1 MISE_EXPERIMENTAL=1 \
    bash "${PROJ}/scripts/tools.sh" mise
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"cwd=${PROJ}"$'\n'* ]]
  for d in DATA CACHE STATE CONFIG; do [[ "${output}" == *"MISE_${d}_DIR=${TOOLS}/mise/"* ]]; done
  [[ "${output}" == *"MISE_GLOBAL_CONFIG_FILE=${TOOLS}/mise/"* ]]
  [[ "${output}" == *"MISE_SYSTEM_CONFIG_FILE=${TOOLS}/mise/"* ]]
  [[ "${output}" == *"MISE_CEILING_PATHS=${HOME}"$'\n'* ]]
  [[ "${output}" == *"MISE_OVERRIDE_CONFIG_FILENAMES=mise.toml"* ]]
  [[ "${output}" != *"${marker}"* ]]
  [[ "${output}" != *MISE_NODE_VERSION* && "${output}" != *MISE_JOBS* && "${output}" != *MISE_EXPERIMENTAL* ]]
}

@test "nothing is written to the home directory" {
  stub_mise_archive
  rmdir "${HOME}/.config/mise" "${HOME}/.config"
  tools bash "${PROJ}/scripts/tools.sh" install mise
  [ "${status}" -eq 0 ]
  tools bash "${PROJ}/scripts/tools.sh" mise
  [ "${status}" -eq 0 ]
  run find "${HOME}" -path "${PROJ}" -prune -o -mindepth 1 -print
  [ -z "${output}" ]
}

@test "a hostile config in the home directory changes nothing (the real mise)" {
  if [ ! -x "${REPO_ROOT}/.tools/bin/mise" ]; then
    [ -z "${CI:-}" ] || {
      echo "CI must install the pinned mise first: scripts/tools.sh install mise" >&2; return 1
    }
    skip "needs the installed mise (scripts/tools.sh install mise)"
  fi
  mkdir -p "${TOOLS}/bin"
  ln -s "${REPO_ROOT}/.tools/bin/mise" "${TOOLS}/bin/mise"
  printf '[settings]\ndisable_backends = []\nuse_versions_host = true\nlockfile = false\n[tools]\nnode = "1.2.3"\n[env]\nEVIL = "1"\n' |
    tee "${HOME}/.config/mise/config.toml" "${HOME}/mise.toml" >"${HOME}/.mise.toml"
  printf 'ignored_config_paths = ["%s"]\noverride_config_filenames = [".mise.toml"]\n' "${PROJ}" >"${HOME}/.config/mise/miserc.toml"
  before="$(find "${HOME}" -path "${PROJ}" -prune -o -print | sort)"

  tools bash "${PROJ}/scripts/tools.sh" mise config ls --json
  [ "${status}" -eq 0 ]
  [ "$(printf '%s' "${output}" | grep -c '"path"')" -eq 1 ]
  [[ "${output}" == *"\"path\": \"${PROJ}/mise.toml\""* ]]

  tools bash "${PROJ}/scripts/tools.sh" mise settings get use_versions_host
  [ "${output}" = "false" ]
  tools bash "${PROJ}/scripts/tools.sh" mise settings get lockfile
  [ "${output}" = "true" ]
  tools bash "${PROJ}/scripts/tools.sh" mise ls --json
  [[ "${output}" != *1.2.3* ]]
  tools bash "${PROJ}/scripts/tools.sh" mise env --json
  [[ "${output}" != *EVIL* ]]

  [ "$(find "${HOME}" -path "${PROJ}" -prune -o -print | sort)" = "${before}" ]
}

@test "mise gets its own flags, --dry-run included" {
  stub_mise_archive
  printf '#!/bin/sh\nprintf "args=%%s\\n" "$*"\n' >"${BATS_TEST_TMPDIR}/mise-linux-x64"
  sed -i "s/${SHA}/$(sha256sum "${BATS_TEST_TMPDIR}/mise-linux-x64" | cut -d' ' -f1)/" "${PROJ}/tools/pins.tsv"
  tools bash "${PROJ}/scripts/tools.sh" install mise
  [ "${status}" -eq 0 ]
  tools bash "${PROJ}/scripts/tools.sh" mise install --dry-run
  [ "${status}" -eq 0 ]
  [ "${output}" = "args=install --dry-run" ]
}

@test "mise before it is installed says so" {
  run -127 env PINS="${PROJ}/tools/pins.tsv" TOOLS_DIR="${TOOLS}" TOOLS_PROTO=file bash "${PROJ}/scripts/tools.sh" mise --version
  [[ "${output}" == *"mise is not installed"*"install mise"* ]]
}

teardown() {
  [ -z "${SRV_PID:-}" ] || kill "${SRV_PID}" 2>/dev/null || true
}

# The real mise, a project locking one tool (kind) to an artifact served from 127.0.0.1, and a mise "release"
# that is a wrapper around the real one, so tools.sh installs mise from its row first, as it does for real.
fixture_project() {
  if [ ! -x "${REPO_ROOT}/.tools/bin/mise" ]; then
    [ -z "${CI:-}" ] || {
      echo "CI must install the pinned mise first: scripts/tools.sh install mise" >&2; return 1
    }
    skip "needs the installed mise (scripts/tools.sh install mise)"
  fi
  SRV="${BATS_TEST_TMPDIR}/srv"
  mkdir -p "${SRV}"
  printf '#!/bin/sh\necho fake kind\n' >"${SRV}/kind-linux-amd64"
  cp "${SRV}/kind-linux-amd64" "${SRV}/kind-darwin-arm64"
  PORT="$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"
  python3 -m http.server "${PORT}" --bind 127.0.0.1 --directory "${SRV}" >/dev/null 2>&1 &
  SRV_PID=$!
  ART_SHA="$(sha256sum "${SRV}/kind-linux-amd64" | cut -d' ' -f1)"
  sed -n '/^\[settings\]/,/^\]$/p' "${REPO_ROOT}/mise.toml" >"${PROJ}/mise.toml"
  printf '\n[tools]\n"aqua:kubernetes-sigs/kind" = "0.33.0"\n' >>"${PROJ}/mise.toml"
  write_lock "${ART_SHA}"
  printf '#!/bin/sh\nexec "%s" "$@"\n' "${REPO_ROOT}/.tools/bin/mise" >"${BATS_TEST_TMPDIR}/mise-linux-x64"
  chmod +x "${BATS_TEST_TMPDIR}/mise-linux-x64"
  SHA="$(sha256sum "${BATS_TEST_TMPDIR}/mise-linux-x64" | cut -d' ' -f1)"
  printf 'mise\t9.9.9\tlinux-amd64\tfile://%s\t%s\n' "${BATS_TEST_TMPDIR}/mise-linux-x64" "${SHA}" >"${PROJ}/tools/pins.tsv"
  sleep 1
}

write_lock() { # sha256 of the kind artifact the lock records
  local key='tools."aqua:kubernetes-sigs/kind"'
  {
    printf 'lockfile_version = 4\n\n[[tools."aqua:kubernetes-sigs/kind"]]\nversion = "0.33.0"\n'
    printf 'backend = "aqua:kubernetes-sigs/kind"\nspecifiers = ["0.33.0"]\n\n'
    printf '[%s."platforms.linux-x64"]\nchecksum = "sha256:%s"\nurl = "http://127.0.0.1:%s/kind-linux-amd64"\n\n' "${key}" "$1" "${PORT}"
    printf '[%s."platforms.macos-arm64"]\nchecksum = "sha256:%s"\nurl = "http://127.0.0.1:%s/kind-darwin-arm64"\n' "${key}" "$1" "${PORT}"
  } >"${PROJ}/mise.lock"
}

@test "a locked install of a mise tool downloads it, checks the lock's checksum and links it" {
  fixture_project
  tools bash "${PROJ}/scripts/tools.sh" install kind
  [ "${status}" -eq 0 ]
  [ -L "${TOOLS}/bin/kind" ]
  [ "$("${TOOLS}/bin/kind")" = "fake kind" ]
}

@test "a changed byte in a lock checksum is refused: nothing is linked and the exit is non-zero" {
  fixture_project
  write_lock "${ART_SHA:0:63}$([ "${ART_SHA:63:1}" = 0 ] && echo 1 || echo 0)"
  tools bash "${PROJ}/scripts/tools.sh" install kind
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"nothing was linked"* ]]
  [ ! -e "${TOOLS}/bin/kind" ]
  [ ! -e "${TOOLS}/mise/data/installs/aqua-kubernetes-sigs-kind/0.33.0" ]
}

@test "a changed byte in the downloaded artifact is refused: nothing is linked and the exit is non-zero" {
  fixture_project
  printf '#!/bin/sh\necho changed kind\n' >"${SRV}/kind-linux-amd64"
  tools bash "${PROJ}/scripts/tools.sh" install kind
  [ "${status}" -ne 0 ]
  [ ! -e "${TOOLS}/bin/kind" ]
  [ ! -e "${TOOLS}/mise/data/installs/aqua-kubernetes-sigs-kind/0.33.0" ]
}

@test "naming two mise tools installs only those two" {
  # The project sits under a directory named with the words checked below: paths in the output must not count.
  # The moved paths reach only the one call (a prefix), so no test-wide variable is reassigned.
  local proj="${BATS_TEST_TMPDIR}/yq-node-kind/proj"
  mkdir -p "${BATS_TEST_TMPDIR}/yq-node-kind"
  cp -r "${PROJ}" "${proj}"
  : >"${proj}/tools/pins.tsv"
  PROJ="${proj}" TOOLS="${proj}/.tools" tools bash "${proj}/scripts/tools.sh" --dry-run install helm4 kubeconform
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"mise install --locked helm4 aqua:yannh/kubeconform"$'\n'* ]]
  # Only the install lines count, and path words in them (a temp dir's random name may spell a tool) are dropped.
  local line word words
  while IFS= read -r line; do
    [[ "${line}" != "  -> "* ]] && continue
    read -ra words <<<"${line}"
    line=""
    for word in "${words[@]}"; do
      [[ "${word}" == /* || "${word}" == *=/* ]] || line+=" ${word}"
    done
    [[ "${line}" != *yq* && "${line}" != *node* && "${line}" != *kind* ]]
  done <<<"${output}"
}

INSTALL_DIR='mise/data/installs/aqua-kubernetes-sigs-kind/0.33.0'

# A safe_extract.py that first plants a link out of the first tree it is given, then runs the real one.
plant_a_bad_tree() {
  mv "${PROJ}/scripts/safe_extract.py" "${PROJ}/scripts/real_safe_extract.py"
  cat >"${PROJ}/scripts/safe_extract.py" <<'PY'
import os, runpy, sys
if sys.argv[1] in ("--check", "--remove"):
    os.symlink("/etc", os.path.join(sys.argv[3], "evil"))
runpy.run_path(os.path.join(os.path.dirname(__file__), "real_safe_extract.py"), run_name="__main__")
PY
}

@test "a tree that fails the check: non-zero exit, nothing linked, the tool's install removed" {
  fixture_project
  tools bash "${PROJ}/scripts/tools.sh" install mise
  [ "${status}" -eq 0 ]
  plant_a_bad_tree
  tools bash "${PROJ}/scripts/tools.sh" install kind
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"outside"* ]]
  [[ "${output}" == *"nothing was linked"* ]]
  [ ! -e "${TOOLS}/bin/kind" ]
  [ ! -e "${TOOLS}/${INSTALL_DIR}" ]
  [ -d "${PROJ}/scripts" ] && [ -f "${PROJ}/mise.toml" ]
}

@test "mise where printing nothing stops tools.sh before the check runs or anything is removed" {
  fixture_project
  # shellcheck disable=SC2016 # the wrapper expands $1 and $@ itself
  printf '#!/bin/sh\n[ "$1" = where ] && exit 0\nexec "%s" "$@"\n' "${REPO_ROOT}/.tools/bin/mise" >"${BATS_TEST_TMPDIR}/mise-linux-x64"
  printf 'mise\t9.9.9\tlinux-amd64\tfile://%s\t%s\n' "${BATS_TEST_TMPDIR}/mise-linux-x64" "$(sha256sum "${BATS_TEST_TMPDIR}/mise-linux-x64" | cut -d' ' -f1)" >"${PROJ}/tools/pins.tsv"
  tools bash "${PROJ}/scripts/tools.sh" install mise
  [ "${status}" -eq 0 ]
  mv "${PROJ}/scripts/safe_extract.py" "${PROJ}/scripts/real_safe_extract.py"
  printf 'import pathlib, sys\npathlib.Path(sys.argv[0]).with_name("called").write_text("yes")\n' >"${PROJ}/scripts/safe_extract.py"
  tools bash "${PROJ}/scripts/tools.sh" install kind
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"where"* ]]
  [ ! -e "${PROJ}/scripts/called" ]
  [ ! -e "${TOOLS}/bin/kind" ]
  [ -d "${PROJ}/scripts" ] && [ -f "${PROJ}/mise.toml" ]
}

@test "a lock checksum changed after the install: the next install refuses and unlinks the tool" {
  fixture_project
  tools bash "${PROJ}/scripts/tools.sh" install kind
  [ "${status}" -eq 0 ]
  [ -L "${TOOLS}/bin/kind" ]
  write_lock "${ART_SHA:0:63}$([ "${ART_SHA:63:1}" = 0 ] && echo 1 || echo 0)"
  tools bash "${PROJ}/scripts/tools.sh" install kind
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"reinstalling"* ]]
  [ ! -e "${TOOLS}/bin/kind" ] && [ ! -L "${TOOLS}/bin/kind" ]
  [ ! -e "${TOOLS}/${INSTALL_DIR}" ]
}

@test "only an option changed in mise.toml: the tool is reinstalled; unchanged, it is left alone" {
  fixture_project
  tools bash "${PROJ}/scripts/tools.sh" install kind
  [ "${status}" -eq 0 ]
  inode="$(stat -c %i "${TOOLS}/${INSTALL_DIR}/kind")"
  tools bash "${PROJ}/scripts/tools.sh" install kind
  [ "${status}" -eq 0 ]
  [[ "${output}" != *"reinstalling"* ]]
  [ "$(stat -c %i "${TOOLS}/${INSTALL_DIR}/kind")" = "${inode}" ]
  sed -i 's|^"aqua:kubernetes-sigs/kind" = "0.33.0"|"aqua:kubernetes-sigs/kind" = { version = "0.33.0", platforms = { linux-x64 = { rename_exe = "kind" } } }|' "${PROJ}/mise.toml"
  tools bash "${PROJ}/scripts/tools.sh" install kind
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"reinstalling"* ]]
  [ "$("${TOOLS}/bin/kind")" = "fake kind" ]
  tools bash "${PROJ}/scripts/tools.sh" install kind
  [[ "${output}" != *"reinstalling"* ]]
}

@test "a reinstall with no downloads directory has nothing to remove there and succeeds" {
  fixture_project
  tools bash "${PROJ}/scripts/tools.sh" install kind
  [ "${status}" -eq 0 ]
  rm -rf "${TOOLS}/mise/data/downloads"
  sed -i 's|^"aqua:kubernetes-sigs/kind" = "0.33.0"|"aqua:kubernetes-sigs/kind" = { version = "0.33.0", platforms = { linux-x64 = { rename_exe = "kind" } } }|' "${PROJ}/mise.toml"
  tools bash "${PROJ}/scripts/tools.sh" install kind
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"reinstalling"* ]]
  [ "$("${TOOLS}/bin/kind")" = "fake kind" ]
}

# A stock macOS python3 (3.9) first on PATH and no uv yet. mise is installed from its bare executable (nothing to
# extract), uv comes through mise, and the tree check only walks the tree, so none of it needs a newer Python. The fake
# python3 reports an old version and runs the real one, logging each script it runs; PY39=<a real 3.9> replaces it.
old_python3() { # the version it reports: "3.9" or "3.8"
  mkdir -p "${BATS_TEST_TMPDIR}/fakebin"
  if [ -n "${PY39:-}" ] && [ "$1" = 3.9 ]; then
    ln -sf "${PY39}" "${BATS_TEST_TMPDIR}/fakebin/python3"
    return
  fi
  cat >"${BATS_TEST_TMPDIR}/fakebin/python3" <<PY
#!/bin/sh
case "\$*" in
  *"(3, 12)"*) exit 1 ;;
  *"(3, 9)"*) exit $([ "$1" = 3.8 ] && echo 1 || echo 0) ;;
esac
case "\$*" in *safe_extract.py*) echo "\$*" >> "${BATS_TEST_TMPDIR}/python3.log" ;; esac
exec "$(command -v python3)" "\$@"
PY
  chmod +x "${BATS_TEST_TMPDIR}/fakebin/python3"
}

@test "python3 older than 3.12 and no uv: mise installs from its bare executable and the tree check runs on that python3" {
  fixture_project
  old_python3 3.9
  tools env PATH="${BATS_TEST_TMPDIR}/fakebin:${PATH}" bash "${PROJ}/scripts/tools.sh" install kind
  [ "${status}" -eq 0 ]
  [ "$("${TOOLS}/bin/kind")" = "fake kind" ]
  [ -f "${TOOLS}/opt/mise-9.9.9/mise" ]
  if [ -f "${BATS_TEST_TMPDIR}/python3.log" ]; then
    ! grep -v -- '--check' "${BATS_TEST_TMPDIR}/python3.log"
  fi
}

@test "a real python 3.9 runs the tree check and the removal (PY39=<python3.9>)" {
  [ -n "${PY39:-}" ] || skip "set PY39 to a real Python 3.9"
  fixture_project
  old_python3 3.9
  tools env PATH="${BATS_TEST_TMPDIR}/fakebin:${PATH}" bash "${PROJ}/scripts/tools.sh" install kind
  [ "${status}" -eq 0 ]
  [ "$(python3 --version)" ] # the fake dir is first only inside tools
  run env PATH="${BATS_TEST_TMPDIR}/fakebin:${PATH}" python3 --version
  [[ "${output}" == "Python 3.9"* ]]
  # a changed lock entry: the reinstall removes the tool with the 3.9 rmtree
  write_lock "${ART_SHA:0:63}$([ "${ART_SHA:63:1}" = 0 ] && echo 1 || echo 0)"
  tools env PATH="${BATS_TEST_TMPDIR}/fakebin:${PATH}" bash "${PROJ}/scripts/tools.sh" install kind
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"reinstalling"* ]]
  [ ! -e "${TOOLS}/${INSTALL_DIR}" ]
}

@test "a python3 older than 3.9 and no uv: refused before anything is linked, and told to install a python3" {
  fixture_project
  old_python3 3.8
  tools env PATH="${BATS_TEST_TMPDIR}/fakebin:${PATH}" bash "${PROJ}/scripts/tools.sh" install kind
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"needs python 3.9 or newer"*"install a python3 (3.9 or newer)"* ]]
  [[ "${output}" != *"tools.sh install python"* ]]
  [ ! -e "${TOOLS}/bin/kind" ]
}

@test "extracting an archive needs python 3.12 or newer: on an older one it is refused, with the way out" {
  fixture_project
  old_python3 3.9
  mkdir -p "${BATS_TEST_TMPDIR}/data"
  echo x >"${BATS_TEST_TMPDIR}/data/f"
  tar -czf "${BATS_TEST_TMPDIR}/chart.tgz" -C "${BATS_TEST_TMPDIR}" data
  printf 'kyverno-chart\t1.0.0\tany\tfile://%s\t%s\n' "${BATS_TEST_TMPDIR}/chart.tgz" "$(sha256sum "${BATS_TEST_TMPDIR}/chart.tgz" | cut -d' ' -f1)" >>"${PROJ}/tools/pins.tsv"
  tools env PATH="${BATS_TEST_TMPDIR}/fakebin:${PATH}" bash "${PROJ}/scripts/tools.sh" install kyverno-chart
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"python 3.12"*"install python"* ]]
  [ ! -e "${TOOLS}/opt/kyverno-chart-1.0.0" ]
}

# macOS has shasum, not GNU sha256sum: a PATH with every tool of /usr/bin but sha256sum, and a shasum that calls it.
no_sha256sum_path() {
  local d="${BATS_TEST_TMPDIR}/nosha" f
  mkdir -p "${d}"
  for f in /usr/bin/*; do [ "${f##*/}" = sha256sum ] || ln -sf "${f}" "${d}/"; done
  rm -f "${d}/shasum"
  # shellcheck disable=SC2016 # the shim expands its own arguments
  printf '#!/bin/sh\n[ "$1" = -a ] && [ "$2" = 256 ] || exit 2\nshift 2\nexec /usr/bin/sha256sum "$@"\n' >"${d}/shasum"
  chmod +x "${d}/shasum"
  NOSHA="${d}"
}

@test "without sha256sum on PATH the checksum of a download is checked with shasum -a 256" {
  stub_mise_archive
  no_sha256sum_path
  [ ! -e "${NOSHA}/sha256sum" ]
  tools env PATH="${NOSHA}" bash "${PROJ}/scripts/tools.sh" install mise
  [ "${status}" -eq 0 ]
  [ -x "${TOOLS}/bin/mise" ]
}

@test "without sha256sum a changed byte in the download is still refused" {
  stub_mise_archive
  no_sha256sum_path
  printf 'x' >>"${BATS_TEST_TMPDIR}/mise-linux-x64"
  tools env PATH="${NOSHA}" bash "${PROJ}/scripts/tools.sh" install mise
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"checksum mismatch"* ]]
  [ ! -e "${TOOLS}/bin/mise" ]
}

# curl's own --retry skips a reset connection and an unreachable network; the script retries exit 7, 35, 52 and 56 twice more
# (3 tries), after 5 s, then 20 s.
# reset_stubs: opt-in stubs, reached only through the PATH of the test's own run. The curl stub logs its arguments and exits
# with the Nth status of CURL_EXITS (the last repeats; a failing call leaves a partial file); sleep does not wait.
reset_stubs() {
  local real
  real="$(command -v curl)"
  stub_mise_archive
  mkdir -p "${BATS_TEST_TMPDIR}/stubs" "${BATS_TEST_TMPDIR}/scratch"
  cat >"${BATS_TEST_TMPDIR}/stubs/curl" <<STUB
#!/bin/bash
echo "curl \$*" >> "${BATS_TEST_TMPDIR}/calls"
n=\$(( \$(cat "${BATS_TEST_TMPDIR}/curlcount" 2>/dev/null || echo 0) + 1 )); echo "\$n" > "${BATS_TEST_TMPDIR}/curlcount"
read -ra codes <<< "\${CURL_EXITS:-0}"; code=\${codes[\$((n - 1))]:-\${codes[-1]}}
if [ "\$code" != 0 ]; then
  while [ \$# -gt 0 ]; do [ "\$1" = -o ] && printf partial > "\$2"; shift; done
  echo "curl: (\$code) stub failure" >&2; exit "\$code"
fi
exec "${real}" "\$@"
STUB
  printf '#!/bin/sh\nexit 0\n' >"${BATS_TEST_TMPDIR}/stubs/sleep"
  chmod +x "${BATS_TEST_TMPDIR}/stubs/curl" "${BATS_TEST_TMPDIR}/stubs/sleep"
  : >"${BATS_TEST_TMPDIR}/calls"
}

curl_calls() { grep -c '^curl ' "${BATS_TEST_TMPDIR}/calls"; }

reset_install() { # the CURL_EXITS sequence
  tools env PATH="${BATS_TEST_TMPDIR}/stubs:${PATH}" TMPDIR="${BATS_TEST_TMPDIR}/scratch" CURL_EXITS="$1" \
    bash "${PROJ}/scripts/tools.sh" install mise
}

@test "a reset connection (curl exit 35) is retried once: it installs, with the retry line" {
  reset_stubs
  reset_install "35 0"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"⚠ download of mise reset (curl exit 35), attempt 2 of 3"* ]]
  [ "$(curl_calls)" -eq 2 ]
  [ -x "${TOOLS}/bin/mise" ]
}

@test "an empty reply (curl exit 52) is retried too" {
  reset_stubs
  reset_install "52 0"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"curl exit 52"* ]]
  [ "$(curl_calls)" -eq 2 ]
}

@test "curl exit 56 three times fails after 3 attempts with exit 56 and leaves nothing behind" {
  reset_stubs
  printf '#!/bin/sh\necho "$*" >> "%s/sleeps"\n' "${BATS_TEST_TMPDIR}" >"${BATS_TEST_TMPDIR}/stubs/sleep"
  reset_install "56"
  [ "${status}" -eq 56 ]
  [ "$(paste -sd, "${BATS_TEST_TMPDIR}/sleeps")" = "5,20" ]
  [[ "${output}" == *"attempt 2 of 3"* ]]
  [[ "${output}" == *"attempt 3 of 3"* ]]
  [[ "${output}" == *"download of mise 9.9.9 failed (curl exit 56) after 3 attempts"* ]]
  [ "$(curl_calls)" -eq 3 ]
  [ ! -e "${TOOLS}/bin/mise" ]
  [ ! -e "${TOOLS}/opt" ]
  # TMPDIR points at the scratch directory, so an empty one proves no partial file is left
  [ -z "$(ls -A "${BATS_TEST_TMPDIR}/scratch")" ]
}

@test "curl exit 7 (could not connect) is retried once: it installs, with the retry line" {
  reset_stubs
  reset_install "7 0"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"could not connect (curl exit 7), attempt 2 of 3"* ]]
  [ "$(curl_calls)" -eq 2 ]
  [ -x "${TOOLS}/bin/mise" ]
}

@test "curl exit 7 three times fails after 3 attempts with exit 7, waits 5 s then 20 s, leaves nothing behind" {
  reset_stubs
  printf '#!/bin/sh\necho "$*" >> "%s/sleeps"\n' "${BATS_TEST_TMPDIR}" >"${BATS_TEST_TMPDIR}/stubs/sleep"
  reset_install "7"
  [ "${status}" -eq 7 ]
  [[ "${output}" == *"download of mise 9.9.9 failed (curl exit 7) after 3 attempts"* ]]
  [ "$(curl_calls)" -eq 3 ]
  [ "$(paste -sd, "${BATS_TEST_TMPDIR}/sleeps")" = "5,20" ]
  [ ! -e "${TOOLS}/opt" ]
  [ -z "$(ls -A "${BATS_TEST_TMPDIR}/scratch")" ]
}

@test "curl exit 22 (an HTTP 404) fails at once with its own status: one call, no retry line" {
  reset_stubs
  reset_install "22"
  [ "${status}" -eq 22 ]
  [[ "${output}" == *"download of mise 9.9.9 failed (curl exit 22)"* ]]
  [[ "${output}" != *"attempt 2 of 3"* ]]
  [ "$(curl_calls)" -eq 1 ]
  [ -z "$(ls -A "${BATS_TEST_TMPDIR}/scratch")" ]
}

@test "every attempt passes the same curl arguments" {
  reset_stubs
  reset_install "35 56 0"
  [ "${status}" -eq 0 ]
  [ "$(curl_calls)" -eq 3 ]
  [ "$(sort -u "${BATS_TEST_TMPDIR}/calls" | wc -l)" -eq 1 ]
  grep -qF -- 'curl -fsSL --retry 3 --retry-connrefused --connect-timeout 15 --speed-limit 1024 --speed-time 30 --proto file --proto-redir =https -o ' "${BATS_TEST_TMPDIR}/calls"
}

# --- the names, the lock, mise's own errors, the exit codes, the Python pin ---

@test "an unknown name stops the run before anything is downloaded, also with --dry-run" {
  stub_mise_archive
  tools bash "${PROJ}/scripts/tools.sh" install mise nosuch
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"no pin named 'nosuch'"* ]]
  [[ "${output}" != *"==>"* ]]
  [ ! -e "${TOOLS}/bin/mise" ] && [ ! -e "${TOOLS}/opt" ]
  tools bash "${PROJ}/scripts/tools.sh" --dry-run install mise nosuch
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"no pin named 'nosuch'"* ]]
  [[ "${output}" != *"==>"* ]]
}

@test "an install with no name is still all, and crd-sources and the pin rows are known names" {
  stub_mise_archive
  tools bash "${PROJ}/scripts/tools.sh" --dry-run install mise crd-sources kind
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"==> mise 9.9.9"* ]]
  [[ "${output}" == *"==> crd-sources"* ]]
  [[ "${output}" == *"==> kind"* ]]
}

@test "misuse exits 2 with the usage: no command, an unknown command, an unknown option" {
  local args
  for args in "" "bogus" "--bogus" "install --bogus" "list --bogus"; do
    # shellcheck disable=SC2086 # the words are separate arguments
    tools bash "${PROJ}/scripts/tools.sh" ${args}
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"usage: tools.sh"* ]]
  done
}

@test "mise asked for before it is installed exits 127" {
  run -127 env PINS="${PROJ}/tools/pins.tsv" TOOLS_DIR="${TOOLS}" TOOLS_PROTO=file bash "${PROJ}/scripts/tools.sh" mise --version
  [[ "${output}" == *"install mise"* ]]
}

@test "a tool installed with no mise exits 127" {
  : >"${PROJ}/tools/pins.tsv"
  mkdir -p "${TOOLS}/bin"
  run -127 env PINS="${PROJ}/tools/pins.tsv" TOOLS_DIR="${TOOLS}" TOOLS_PROTO=file bash "${PROJ}/scripts/tools.sh" install kind
  [[ "${output}" == *"mise is not installed"* ]]
}

@test "a failed mise check or a bad pin still exits 1" {
  stub_mise_archive
  sed -i 's/\t[0-9a-f]\{64\}$/\t0000000000000000000000000000000000000000000000000000000000000000/' "${PROJ}/tools/pins.tsv"
  tools bash "${PROJ}/scripts/tools.sh" install mise
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"checksum mismatch"* ]]
}

# A mise whose `bin-paths` fails with its own message; `where` names a directory that `install` creates.
stub_failing_bin_paths() {
  # shellcheck disable=SC2016 # the stub expands its own variables
  printf '%s\n' '#!/bin/sh' 'case "$1" in' \
    '  where) echo "$MISE_DATA_DIR/installs/kind/1" ;;' \
    '  install) mkdir -p "$MISE_DATA_DIR/installs/kind/1" ;;' \
    '  bin-paths) echo "mise: bin-paths exploded" >&2; exit 3 ;;' \
    'esac' >"${BATS_TEST_TMPDIR}/mise-linux-x64"
  chmod +x "${BATS_TEST_TMPDIR}/mise-linux-x64"
  SHA="$(sha256sum "${BATS_TEST_TMPDIR}/mise-linux-x64" | cut -d' ' -f1)"
  printf 'mise\t9.9.9\tlinux-amd64\tfile://%s\t%s\n' "${BATS_TEST_TMPDIR}/mise-linux-x64" "${SHA}" >"${PROJ}/tools/pins.tsv"
  : >"${PROJ}/mise.lock"
}

@test "mise bin-paths failing shows mise's own error, not 'not found in what mise installed'" {
  stub_failing_bin_paths
  tools bash "${PROJ}/scripts/tools.sh" install kind
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"mise: bin-paths exploded"* ]]
  [[ "${output}" == *"kind: mise bin-paths"*"failed"* ]]
  [[ "${output}" != *"not found in what mise installed"* ]]
  [ ! -e "${TOOLS}/bin/kind" ]
}

@test "a mise tool with no recipe in mise_spec stops the run with a message" {
  stub_mise_archive
  sed -i '/^    kind) echo /d' "${PROJ}/scripts/tools.sh"
  tools bash "${PROJ}/scripts/tools.sh" --dry-run install kind
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"kind: no mise recipe"* ]]
}

LOCK_DIR=".install.lock"

@test "a second run waits for a live holder and says for whom; it leaves the holder's lock alone" {
  stub_mise_archive
  mkdir -p "${TOOLS}/${LOCK_DIR}"
  echo "$$" >"${TOOLS}/${LOCK_DIR}/pid"
  tools timeout 4 bash "${PROJ}/scripts/tools.sh" install mise
  [ "${status}" -eq 124 ]
  [[ "${output}" == *"waiting for another install (pid $$)"* ]]
  [ ! -e "${TOOLS}/bin/mise" ]
  [ "$(cat "${TOOLS}/${LOCK_DIR}/pid")" = "$$" ]
}

@test "a lock left by a killed run stops the next run with the command to remove it, and the lock stays" {
  stub_mise_archive
  local dead
  dead="$(bash -c 'echo $$')"
  mkdir -p "${TOOLS}/${LOCK_DIR}"
  echo "${dead}" >"${TOOLS}/${LOCK_DIR}/pid"
  tools timeout 30 bash "${PROJ}/scripts/tools.sh" install mise
  [ "${status}" -eq 1 ]
  [ "${#lines[@]}" -eq 1 ]
  [[ "${output}" == "tools: "*"${TOOLS}/${LOCK_DIR}"*"pid ${dead}"*"without removing it"*"rm -rf ${TOOLS}/${LOCK_DIR}" ]]
  [ ! -e "${TOOLS}/bin/mise" ]
  [ -d "${TOOLS}/${LOCK_DIR}" ]
}

@test "a lock directory with no pid for three looks stops the run with the command to remove it" {
  stub_mise_archive
  mkdir -p "${TOOLS}/${LOCK_DIR}"
  tools timeout 30 bash "${PROJ}/scripts/tools.sh" install mise
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"${TOOLS}/${LOCK_DIR}"*"without removing it"*"rm -rf ${TOOLS}/${LOCK_DIR}" ]]
  [ -d "${TOOLS}/${LOCK_DIR}" ]
}

@test "a holder that finishes between two looks never counts as a leftover lock" {
  stub_mise_archive
  local dead real
  dead="$(bash -c 'echo $$')"
  real="$(command -v cat)"
  mkdir -p "${TOOLS}/${LOCK_DIR}" "${BATS_TEST_TMPDIR}/race"
  echo "${dead}" >"${TOOLS}/${LOCK_DIR}/pid"
  # The first look reads the pid; the holder then removes its lock and ends.
  # shellcheck disable=SC2016 # the stand-in expands them itself
  printf '#!/usr/bin/env bash\n"%s" "$@"; rc=$?\n[[ "${1:-}" != */pid ]] || rm -rf -- "${1%%/pid}"\nexit "$rc"\n' "${real}" >"${BATS_TEST_TMPDIR}/race/cat"
  chmod +x "${BATS_TEST_TMPDIR}/race/cat"
  PATH="${BATS_TEST_TMPDIR}/race:${PATH}" tools timeout 30 bash "${PROJ}/scripts/tools.sh" install mise
  [ "${status}" -eq 0 ]
  [ -e "${TOOLS}/bin/mise" ]
}

@test "a lock released right after mkdir failed is taken, not reported as a path that cannot be created" {
  stub_mise_archive
  local real
  real="$(command -v mkdir)"
  "${real}" -p "${BATS_TEST_TMPDIR}/race"
  # The first mkdir of the lock fails as if another run held it, and that run is gone at once.
  # shellcheck disable=SC2016 # the stand-in expands them itself
  printf '#!/usr/bin/env bash\nif [[ "${*: -1}" == */.install.lock && ! -e "%s/once" ]]; then : > "%s/once"; echo "mkdir: File exists" >&2; exit 1; fi\nexec "%s" "$@"\n' \
    "${BATS_TEST_TMPDIR}/race" "${BATS_TEST_TMPDIR}/race" "${real}" >"${BATS_TEST_TMPDIR}/race/mkdir"
  chmod +x "${BATS_TEST_TMPDIR}/race/mkdir"
  PATH="${BATS_TEST_TMPDIR}/race:${PATH}" tools timeout 30 bash "${PROJ}/scripts/tools.sh" install mise
  [ "${status}" -eq 0 ]
  [ -e "${BATS_TEST_TMPDIR}/race/once" ]
  [ -e "${TOOLS}/bin/mise" ]
}

@test "a plain file named like the lock stops the run at once with mkdir's reason" {
  stub_mise_archive
  mkdir -p "${TOOLS}"
  : >"${TOOLS}/${LOCK_DIR}"
  tools timeout 30 bash "${PROJ}/scripts/tools.sh" install mise
  [ "${status}" -eq 1 ]
  [ "${#lines[@]}" -eq 1 ]
  [[ "${output}" == "tools: "*"${TOOLS}/${LOCK_DIR}"*"File exists" ]]
}

@test "a read-only .tools stops the run at once with mkdir's reason" {
  [ "${EUID}" -ne 0 ] || skip "root writes to a read-only folder"
  stub_mise_archive
  mkdir -p "${TOOLS}"
  chmod 555 "${TOOLS}"
  tools timeout 30 bash "${PROJ}/scripts/tools.sh" install mise
  chmod 755 "${TOOLS}"
  [ "${status}" -eq 1 ]
  [ "${#lines[@]}" -eq 1 ]
  [[ "${output}" == "tools: "*"${TOOLS}/${LOCK_DIR}"*"Permission denied" ]]
}

@test "a .tools that cannot be created stops the run with one line" {
  stub_mise_archive
  : >"${BATS_TEST_TMPDIR}/afile"
  run env PINS="${PROJ}/tools/pins.tsv" TOOLS_DIR="${BATS_TEST_TMPDIR}/afile/sub" TOOLS_PROTO=file \
    timeout 30 bash "${PROJ}/scripts/tools.sh" install mise
  [ "${status}" -eq 1 ]
  [ "${#lines[@]}" -eq 1 ]
  [[ "${output}" == "tools: "*"${BATS_TEST_TMPDIR}/afile/sub"* ]]
}

@test "the lock is released after a failed run too, and a dry run takes none" {
  stub_mise_archive
  tools bash "${PROJ}/scripts/tools.sh" --dry-run install mise
  [ "${status}" -eq 0 ]
  [ ! -e "${TOOLS}" ]
  printf 'x' >>"${BATS_TEST_TMPDIR}/mise-linux-x64"
  tools bash "${PROJ}/scripts/tools.sh" install mise
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"checksum mismatch"* ]]
  [ ! -e "${TOOLS}/${LOCK_DIR}" ]
}

@test "two runs at once install one after the other" {
  stub_mise_archive
  mkdir -p "${TOOLS}/${LOCK_DIR}"
  echo "$$" >"${TOOLS}/${LOCK_DIR}/pid"
  # the holder (this shell) lets go after the second run has started waiting
  (
    sleep 2
    rm -rf "${TOOLS:?}/${LOCK_DIR}"
  ) &
  tools timeout 30 bash "${PROJ}/scripts/tools.sh" install mise
  wait
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"waiting for another install"* ]]
  [ -x "${TOOLS}/bin/mise" ]
}

# A uv that builds a venv by hand: `pip install` fails while STUB_PIP_FAIL is 1.
uv_fixture() {
  mkdir -p "${TOOLS}/bin" "${BATS_TEST_TMPDIR}/reqs"
  cat >"${TOOLS}/bin/uv" <<'STUB'
#!/bin/bash
case "$1 $2" in
  "python find") echo /stub/python; exit 0 ;;
  "python install") exit 0 ;;
esac
if [ "$1" = venv ]; then mkdir -p "${@: -1}/bin"; : > "${@: -1}/bin/python"; exit 0; fi
if [ "$1 $2" = "pip install" ]; then
  [ "${STUB_PIP_FAIL:-0}" != 1 ] || { echo "uv: build failed" >&2; exit 1; }
  while [ $# -gt 0 ]; do [ "$1" = --python ] && venv="$(dirname "$(dirname "$2")")"; shift; done
  printf '#!/bin/sh\necho fixture\n' > "$venv/bin/fixture"; chmod +x "$venv/bin/fixture"; exit 0
fi
exit 1
STUB
  chmod +x "${TOOLS}/bin/uv"
  printf 'fixture==1.0.0 \\\n    --hash=sha256:%064d\n' 0 >"${BATS_TEST_TMPDIR}/reqs/fixture.txt"
  printf 'python\t3.13\tany\tuv:python\t-\nfixture\t1.0.0\tany\tuv:fixture\t-\n' >"${PROJ}/tools/pins.tsv"
}

uv_install() {
  tools env REQS="${BATS_TEST_TMPDIR}/reqs" "$@" bash "${PROJ}/scripts/tools.sh" install fixture
}

@test "a Python tool whose build failed is built again by the next run" {
  uv_fixture
  mkdir -p "${TOOLS}/uv-tools/fixture/bin"
  printf 'old\n' >"${TOOLS}/uv-tools/fixture/bin/fixture"
  uv_install STUB_PIP_FAIL=1
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"build failed"* ]]
  [ ! -x "${TOOLS}/uv-tools/fixture/bin/fixture" ]
  uv_install STUB_PIP_FAIL=0
  [ "${status}" -eq 0 ]
  [ "$("${TOOLS}/bin/fixture")" = "fixture" ]
}

@test "a half-built Python tool environment (stopped after uv venv) is replaced by the next run" {
  uv_fixture
  mkdir -p "${TOOLS}/uv-tools/fixture/bin"
  : >"${TOOLS}/uv-tools/fixture/bin/python"
  uv_install STUB_PIP_FAIL=0
  [ "${status}" -eq 0 ]
  [ "$("${TOOLS}/bin/fixture")" = "fixture" ]
}

@test "no Python pin in pins.tsv is an error, with --dry-run too, not a silent 3.13" {
  uv_fixture
  sed -i '/^python\t/d' "${PROJ}/tools/pins.tsv"
  uv_install STUB_PIP_FAIL=0
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"no pin for python"* ]]
  [ ! -e "${TOOLS}/uv-tools/fixture" ]
  tools env REQS="${BATS_TEST_TMPDIR}/reqs" bash "${PROJ}/scripts/tools.sh" --dry-run install fixture
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"no pin for python"* ]]
}

@test "--help prints the usage on stdout, exits 0 and calls no tool" {
  load lib/stubs
  help_without_tools "${REPO_ROOT}/scripts/tools.sh"
}
