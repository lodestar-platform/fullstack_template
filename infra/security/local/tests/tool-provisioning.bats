#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# tool-provisioning.bats — unit tests for devsec.sh's tool provisioning:
# the REQUIRED_TOOLS set, the pinned LOCAL_TOOL_VERSIONS map, and cmd_tools
# (report present / install the missing through the pinned, SHA-256-verifying
# tools-install.sh — never curl|bash — honouring DRY_RUN, and gating non-zero
# when a required tool is still missing).
#
# TDD: written first and run RED (`tools` is wired to _not_implemented, so the
# install is never invoked and the exit code is wrong), then GREEN once
# cmd_tools lands. cmd_tools mutates the system, so — unlike the pure
# functions — we drive it via `bash "$SCRIPT" tools` in a subprocess with a
# controlled PATH: a stub tools-install.sh on PATH RECORDS its argv (so the test
# never downloads), and stub "present" bins stand in for the real tools so a
# test can make exactly the tool under test "missing". Each case gets a fresh
# temp bin dir, so module state and PATH never bleed between cases.
# -----------------------------------------------------------------------------

setup() {
  # $BATS_TEST_DIRNAME is this file's dir (.../tests); devsec.sh is its parent.
  # Absolute path, no "..", so devsec.sh's own dirname(dirname(BASH_SOURCE[0]))
  # helper-resolution lands in infra/security/ (not in tests/).
  SCRIPT="$(dirname "${BATS_TEST_DIRNAME}")/devsec.sh"
  # Source of truth for pinned versions: infra/security/config.yaml, read the
  # SAME way cmd_tools does. CFG_GRYPE is the grype pin the test expects the
  # install to use — derived, never hardcoded, so the test tracks config.yaml
  # and cannot drift from it. (setup runs on the ambient PATH, so the real yq
  # resolves here even though it is shadowed inside the per-test stub PATH.)
  CONFIG_FILE="$(dirname "$(dirname "${SCRIPT}")")/config.yaml"
  CFG_GRYPE="$(yq -r '.tools.grype' "${CONFIG_FILE}" 2>/dev/null)"
  [[ -n "${CFG_GRYPE}" ]] || die "test setup: could not read .tools.grype from ${CONFIG_FILE}"
}

# _setup_tools PRESENT... — make the named REQUIRED_TOOLS "present" (executable
# stubs in a fresh temp bin dir) and every other required tool "missing".
# Always installs a stub tools-install.sh that APPENDS its argv to install.log
# and never downloads. Exports PATH (so the subprocess sees the stubs) and
# TOOLS_INSTALLER (so cmd_tools invokes the recorder, not the real downloader).
# A tool is "missing" iff it is neither stubbed here nor on CORE_PATH.
_setup_tools() {
  local present=("$@") tool bindir="${BATS_TEST_TMPDIR}/bin"
  mkdir -p "${bindir}"
  : >"${BATS_TEST_TMPDIR}/install.log"
  for tool in syft grype grant cosign jq yq docker git; do
    if [[ " ${present[*]-} " == *" ${tool} "* ]]; then
      if [[ "${tool}" == "yq" ]]; then
        # yq is actually executed by _tool_version to read config.yaml. Report the
        # real .tools.grype pin from config.yaml (baked in, so no PATH recursion)
        # — this exercises cmd_tools' CONFIG-FIRST path (the source of truth),
        # rather than forcing the LOCAL_TOOL_VERSIONS fallback with a hardcoded
        # version. The filter arg is ignored: only grype's pin is ever consumed
        # here (grype is the only missing+installable tool these tests exercise).
        cat >"${bindir}/${tool}" <<EOF
#!/usr/bin/env bash
printf '%s\n' "${CFG_GRYPE}"
EOF
      else
        cat >"${bindir}/${tool}" <<EOF
#!/usr/bin/env bash
echo "${tool}-stub"
EOF
      fi
      chmod +x "${bindir}/${tool}"
    fi
  done
  # Stub recorder: log the argv we were called with; NEVER download anything.
  cat >"${bindir}/tools-install.sh" <<'EOF'
#!/usr/bin/env bash
printf 'tools-install.sh %s\n' "$*" >> "$BATS_TEST_TMPDIR/install.log"
# Like the real installer, place an executable at $3/$1 (so the post-install check
# passes); NOPLACE=1 reports success without placing the binary.
if [[ -z "${NOPLACE:-}" ]]; then
  mkdir -p "$3"
  printf '#!/usr/bin/env bash\n' > "$3/$1"
  chmod +x "$3/$1"
fi
EOF
  chmod +x "${bindir}/tools-install.sh"
  # Stub for scripts/tools.sh: log "tools.sh <args>", create the tool in DEVSEC_TOOLS_BIN.
  cat >"${bindir}/repo-tools.sh" <<'EOF'
#!/usr/bin/env bash
printf 'tools.sh %s\n' "$*" >> "$BATS_TEST_TMPDIR/install.log"
mkdir -p "$DEVSEC_TOOLS_BIN"
printf '#!/usr/bin/env bash\n' > "$DEVSEC_TOOLS_BIN/$2"
chmod +x "$DEVSEC_TOOLS_BIN/$2"
EOF
  chmod +x "${bindir}/repo-tools.sh"
  # Isolation: never read the ambient repo .tools/bin or write outside the temp dir.
  export DEVSEC_TOOLS_BIN="${BATS_TEST_TMPDIR}/repo-tools-bin"
  export TOOLS_DEST="${BATS_TEST_TMPDIR}/dest"
  mkdir -p "${DEVSEC_TOOLS_BIN}"
  # A host jq/yq/git/docker in /usr/bin would count as present: base PATH is a dir of
  # symlinks to /usr/bin minus the eight required tools, so only the stubs exist.
  local core="${BATS_TEST_TMPDIR}/core"
  mkdir -p "${core}"
  find /usr/bin -maxdepth 1 \( -type f -o -type l \) \
    ! \( -name syft -o -name grype -o -name grant -o -name cosign -o -name jq \
    -o -name yq -o -name docker -o -name git \) -exec ln -sf -t "${core}" {} +
  export PATH="${bindir}:${core}"
  export TOOLS_INSTALLER="${bindir}/tools-install.sh"
  export DEVSEC_REPO_TOOLS="${bindir}/repo-tools.sh"
}

# RED anchor: with cmd_tools not yet implemented, `tools` dispatches to
# _not_implemented and exits 2, so no install is recorded and the exit code is
# non-zero — both assertions below fail until cmd_tools lands.

@test "cmd_tools installs a missing pinned tool via tools-install.sh" {
  # grype missing; every other required tool present (so only grype installs).
  _setup_tools syft grant cosign jq yq docker git
  run bash "${SCRIPT}" tools
  # The recorder logged exactly one install: grype at its CONFIG pin (the source
  # of truth) into TOOLS_DEST. CFG_GRYPE is read from
  # config.yaml in setup, so this asserts the config-first resolution, not a
  # hardcoded version.
  [ "${status}" -eq 0 ]
  [ "$(cat "${BATS_TEST_TMPDIR}/install.log")" = "tools-install.sh grype ${CFG_GRYPE} ${BATS_TEST_TMPDIR}/dest" ]
}

@test "cmd_tools lists all required tools as present when installed" {
  _setup_tools syft grype grant cosign jq yq docker git
  run bash "${SCRIPT}" tools
  # Exit 0 and nothing was installed.
  [ "${status}" -eq 0 ]
  [ ! -s "${BATS_TEST_TMPDIR}/install.log" ]
}

@test "TOOLS_DEST defaults to the repo's .tools/bin" {
  local root
  root="$(cd "${BATS_TEST_DIRNAME}/../../../.." && pwd)"
  # shellcheck disable=SC2016  # $1 and $TOOLS_DEST expand in the inner shell
  run env -u TOOLS_DEST -u DEVSEC_TOOLS_BIN bash -c 'source "$1" && printf "%s" "$TOOLS_DEST"' _ "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "${root}/.tools/bin" ]
}

@test "sourcing devsec.sh leaves PATH unchanged" {
  _setup_tools syft grype grant cosign jq yq docker git
  run bash -c 'before="$PATH"; source "$1"; [[ "$PATH" == "$before" ]]' _ "${SCRIPT}"
  [ "${status}" -eq 0 ]
}

@test "executing devsec.sh puts TOOLS_DEST and the repo tool dir first on PATH" {
  _setup_tools syft grype grant cosign jq yq docker git
  mkdir -p "${TOOLS_DEST}"
  # Tools stubbed only in those two dirs must be found by the executed script.
  rm "${BATS_TEST_TMPDIR}/bin/syft" "${BATS_TEST_TMPDIR}/bin/grant"
  printf '#!/usr/bin/env bash\n' >"${TOOLS_DEST}/syft"
  chmod +x "${TOOLS_DEST}/syft"
  printf '#!/usr/bin/env bash\n' >"${DEVSEC_TOOLS_BIN}/grant"
  chmod +x "${DEVSEC_TOOLS_BIN}/grant"
  run bash "${SCRIPT}" tools
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"present  syft -> ${TOOLS_DEST}/syft"* ]]
  [[ "${output}" == *"present  grant -> ${DEVSEC_TOOLS_BIN}/grant"* ]]
  [ ! -s "${BATS_TEST_TMPDIR}/install.log" ]
}

@test "cmd_tools installs a missing yq through scripts/tools.sh" {
  _setup_tools syft grype grant cosign jq docker git
  run bash "${SCRIPT}" tools
  [ "${status}" -eq 0 ]
  [ "$(cat "${BATS_TEST_TMPDIR}/install.log")" = "tools.sh install yq" ]
}

@test "cmd_tools installs a missing jq through scripts/tools.sh" {
  _setup_tools syft grype grant cosign yq docker git
  run bash "${SCRIPT}" tools
  [ "${status}" -eq 0 ]
  [ "$(cat "${BATS_TEST_TMPDIR}/install.log")" = "tools.sh install jq" ]
}

@test "cmd_tools stops before installing when TOOLS_DEST is not writable" {
  [[ ${EUID} -eq 0 ]] && skip "root ignores directory modes"
  _setup_tools syft grant cosign jq yq docker git
  mkdir -p "${TOOLS_DEST}"
  chmod 0555 "${TOOLS_DEST}"
  run bash "${SCRIPT}" tools
  chmod 0755 "${TOOLS_DEST}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"cannot write to ${TOOLS_DEST} — unset TOOLS_DEST to install into the repo's .tools/bin (no sudo needed), or set it to a directory you can write to"* ]]
  [ ! -s "${BATS_TEST_TMPDIR}/install.log" ]
}

@test "cmd_tools dry run warns about an unwritable TOOLS_DEST and installs nothing" {
  [[ ${EUID} -eq 0 ]] && skip "root ignores directory modes"
  _setup_tools syft grant cosign jq yq docker git
  mkdir -p "${TOOLS_DEST}"
  chmod 0555 "${TOOLS_DEST}"
  DRY_RUN=true run bash "${SCRIPT}" tools
  chmod 0755 "${TOOLS_DEST}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"dry-run: cannot write to"* ]]
  [ ! -s "${BATS_TEST_TMPDIR}/install.log" ]
}

@test "_tools_dest_writable accepts a missing directory under a writable parent and refuses one under a read-only parent" {
  [[ ${EUID} -eq 0 ]] && skip "root ignores directory modes"
  mkdir -p "${BATS_TEST_TMPDIR}/rw" "${BATS_TEST_TMPDIR}/ro"
  chmod 0555 "${BATS_TEST_TMPDIR}/ro"
  run bash -c 'source "$1"; _tools_dest_writable "$2"' _ "${SCRIPT}" "${BATS_TEST_TMPDIR}/rw/new/deeper"
  local ok=${status}
  run bash -c 'source "$1"; _tools_dest_writable "$2"' _ "${SCRIPT}" "${BATS_TEST_TMPDIR}/ro/new"
  local bad=${status}
  chmod 0755 "${BATS_TEST_TMPDIR}/ro"
  [ "${ok}" -eq 0 ]
  [ "${bad}" -ne 0 ]
}

@test "cmd_tools fails when an installer reports success but the tool is still missing" {
  _setup_tools syft grant cosign jq yq docker git
  NOPLACE=1 run bash "${SCRIPT}" tools
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"required tool(s) still missing: grype"* ]]
}

@test "cmd_tools installs a missing yq before a missing grype, so grype's pin comes from config.yaml" {
  _setup_tools syft grant cosign jq docker git
  # Sentinel yq: only this test uses it, so the LOCAL_TOOL_VERSIONS fallback cannot pass by accident.
  cat >"${BATS_TEST_TMPDIR}/bin/repo-tools.sh" <<'EOF'
#!/usr/bin/env bash
printf 'tools.sh %s\n' "$*" >> "$BATS_TEST_TMPDIR/install.log"
mkdir -p "$DEVSEC_TOOLS_BIN"
printf '#!/usr/bin/env bash\nprintf "%%s\\n" v9.9.9-config\n' > "$DEVSEC_TOOLS_BIN/$2"
chmod +x "$DEVSEC_TOOLS_BIN/$2"
EOF
  run bash "${SCRIPT}" tools
  [ "${status}" -eq 0 ]
  [ "$(sed -n 1p "${BATS_TEST_TMPDIR}/install.log")" = "tools.sh install yq" ]
  [ "$(sed -n 2p "${BATS_TEST_TMPDIR}/install.log")" = "tools-install.sh grype v9.9.9-config ${BATS_TEST_TMPDIR}/dest" ]
}

@test "a relative TOOLS_DEST is made absolute from the current directory" {
  _setup_tools syft grant cosign jq yq docker git
  cd "${BATS_TEST_TMPDIR}"
  TOOLS_DEST=rel/dest run bash "${SCRIPT}" tools
  [ "${status}" -eq 0 ]
  [ "$(cat "${BATS_TEST_TMPDIR}/install.log")" = "tools-install.sh grype ${CFG_GRYPE} ${BATS_TEST_TMPDIR}/rel/dest" ]
}
