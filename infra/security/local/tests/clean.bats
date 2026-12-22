#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# clean.bats — unit tests for devsec.sh's `clean` subcommand (local):
# cmd_clean removes ONLY the regenerable local security artifacts — the scan
# output dir (SEC_OUTPUT_DIR, made absolute so it is cwd-independent) and the
# stray repo-root scan.env — never source, .env.local, or the Docker images; it
# is idempotent, dry-run-aware, and REFUSES an empty / "/" / repo-root target
# rather than let a mis-resolved `rm -rf` widen.
#
# cmd_clean mutates the filesystem, so — like tool-provisioning/-scan-env.bats — we
# drive it via `run bash -c` in a subprocess with a controlled PATH: a stub `git`
# on PATH lets _bootstrap's derive_ci_env/resolve_registry succeed without
# touching the real repo, and each case points REPO_ROOT + SEC_OUTPUT_DIR at a
# throwaway temp dir so the rm -rf can only ever hit scratch state. REPO_ROOT is
# set AFTER `source` (devsec.sh assigns it unconditionally from the script
# location), and SEC_OUTPUT_DIR is absolute, so the removal is cwd-independent
# and resolves against REPO_ROOT, not the caller's cwd. Each case runs in its own
# `bash -c`, so module state never bleeds.
# -----------------------------------------------------------------------------

setup() {
  # $BATS_TEST_DIRNAME is this file's dir (.../tests); devsec.sh is its parent.
  # Absolute path, no "..", so devsec.sh's own dirname(dirname(BASH_SOURCE[0]))
  # helper-resolution lands in infra/security/ (not in tests/).
  SCRIPT="$(dirname "${BATS_TEST_DIRNAME}")/devsec.sh"
  # Isolation: the executed devsec.sh puts these dirs first on PATH; never the ambient repo .tools/bin.
  export DEVSEC_TOOLS_BIN="${BATS_TEST_TMPDIR}/repo-tools-bin" TOOLS_DEST="${BATS_TEST_TMPDIR}/dest"
}

# _setup_git — put a stub `git` on PATH (prepended, so coreutils stays reachable)
# returning fixed values, so cmd_clean's _bootstrap (derive_ci_env, resolve_*)
# succeeds without reading the real repo. cmd_clean asserts nothing about these
# values, so any deterministic answer is fine.
_setup_git() {
  mkdir -p "${BATS_TEST_TMPDIR}/bin"
  cat >"${BATS_TEST_TMPDIR}/bin/git" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  config) echo https://github.com/acme/service-template.git ;;
  *)      echo abc123def456 ;;
esac
EOF
  chmod +x "${BATS_TEST_TMPDIR}/bin/git"
  export PATH="${BATS_TEST_TMPDIR}/bin:${PATH}"
}

# _make_fake_repo — write a throwaway "repo" under the temp dir: a scan output
# tree (sec/{grype,sbom} with files) and a source-like dir whose contents must
# NEVER be deleted. Prints the repo root path.
_make_fake_repo() {
  local root="${BATS_TEST_TMPDIR}/repo"
  mkdir -p "${root}/sec/grype" "${root}/sec/sbom" "${root}/src"
  echo out >"${root}/sec/grype/summary.txt"
  echo json >"${root}/sec/sbom/index.json"
  echo keep >"${root}/src/keep.txt"
  printf '%s' "${root}"
}

@test "clean removes the scan output dir and the stray repo-root scan.env" {
  _setup_git
  root="$(_make_fake_repo)"
  echo "IMAGE=x" >"${root}/scan.env" # stray repo-root scan.env
  run bash -c "
    source '${SCRIPT}' >/dev/null 2>&1
    REPO_ROOT='${root}' SEC_OUTPUT_DIR='${root}/sec' DRY_RUN=false cmd_clean --yes
  "
  [ "${status}" -eq 0 ]
  [ ! -e "${root}/sec" ]                     # scan output tree gone
  [ ! -e "${root}/scan.env" ]                # stray scan.env gone
  [ -e "${root}/src/keep.txt" ]              # source untouched
  [[ "${output}" == *"removed 2 path(s)"* ]] # both targets reported
}

@test "clean --dry-run previews removals and deletes nothing" {
  _setup_git
  root="$(_make_fake_repo)"
  echo "IMAGE=x" >"${root}/scan.env"
  run bash -c "
    source '${SCRIPT}' >/dev/null 2>&1
    REPO_ROOT='${root}' SEC_OUTPUT_DIR='${root}/sec' DRY_RUN=true cmd_clean
  "
  [ "${status}" -eq 0 ]
  [ -e "${root}/sec" ]      # still present
  [ -e "${root}/scan.env" ] # still present
  [[ "${output}" == *"would-remove"* ]]
  [[ "${output}" == *"dry-run: would remove 2 path(s)"* ]]
}

@test "clean on an empty slate reports already-clean and succeeds" {
  _setup_git
  root="${BATS_TEST_TMPDIR}/repo"
  mkdir -p "${root}/src"
  echo keep >"${root}/src/keep.txt"
  run bash -c "
    source '${SCRIPT}' >/dev/null 2>&1
    REPO_ROOT='${root}' SEC_OUTPUT_DIR='${root}/sec' DRY_RUN=false cmd_clean --yes
  "
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"already clean"* ]]
  [ -e "${root}/src/keep.txt" ]
}

@test "clean removes a stray repo-root scan.env even when the output dir is absent" {
  _setup_git
  root="${BATS_TEST_TMPDIR}/repo"
  mkdir -p "${root}/src"
  echo keep >"${root}/src/keep.txt"
  echo "IMAGE=x" >"${root}/scan.env"
  run bash -c "
    source '${SCRIPT}' >/dev/null 2>&1
    REPO_ROOT='${root}' SEC_OUTPUT_DIR='${root}/sec' DRY_RUN=false cmd_clean --yes
  "
  [ "${status}" -eq 0 ]
  [ ! -e "${root}/scan.env" ] # stray removed
  [ -e "${root}/src/keep.txt" ]
  [[ "${output}" == *"removed 1 path(s)"* ]] # only the scan.env target
}

@test "clean refuses when the output dir resolves to the repo root (guard)" {
  _setup_git
  root="$(_make_fake_repo)"
  # SEC_OUTPUT_DIR == REPO_ROOT: sec_dir becomes the repo root itself, which the
  # guard must refuse rather than `rm -rf` it — the defense against a mis-resolved
  # removal widening far past the scan artifacts.
  run bash -c "
    source '${SCRIPT}' >/dev/null 2>&1
    REPO_ROOT='${root}' SEC_OUTPUT_DIR='${root}' DRY_RUN=false cmd_clean --yes
  "
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"refusing to clean unsafe path"* ]]
  [ -d "${root}" ]                       # repo root NOT deleted
  [ -e "${root}/src/keep.txt" ]          # nor its contents
  [ -e "${root}/sec/grype/summary.txt" ] # scan artifacts never reached rm
}

@test "clean is cwd-independent: a same-named dir in the cwd is not touched" {
  _setup_git
  root="$(_make_fake_repo)"
  decoy="${BATS_TEST_TMPDIR}/cwd"
  mkdir -p "${decoy}/sec"
  echo decoy >"${decoy}/sec/file"
  run bash -c "
    source '${SCRIPT}' >/dev/null 2>&1
    cd '${decoy}'
    REPO_ROOT='${root}' SEC_OUTPUT_DIR='${root}/sec' DRY_RUN=false cmd_clean --yes
  "
  [ "${status}" -eq 0 ]
  [ ! -e "${root}/sec" ]     # the absolute target removed
  [ -e "${decoy}/sec/file" ] # the cwd decoy (same name) survives
}

# --- T2f3: clean confirms, and refuses an output dir outside the repo ---

# _run_clean ROOT DIR [ARGS...] — run cmd_clean for the fake repo at ROOT with no stdin/stderr TTY.
_run_clean() {
  local rt="$1" dir="$2"; shift 2
  run bash -c "
    source '${SCRIPT}' >/dev/null 2>&1
    REPO_ROOT='${rt}' SEC_OUTPUT_DIR='${dir}' DRY_RUN=\"\${DRY_RUN:-false}\" cmd_clean $* < /dev/null
  "
}

@test "clean without a TTY and without --yes exits 2 naming --yes and removes nothing" {
  _setup_git
  root="$(_make_fake_repo)"
  _run_clean "${root}" "${root}/sec"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"✗"*"--yes"* ]]
  [ -e "${root}/sec/grype/summary.txt" ]
}

@test "clean --yes removes the output dir; -y does too" {
  _setup_git
  root="$(_make_fake_repo)"
  _run_clean "${root}" "${root}/sec" -y
  [ "${status}" -eq 0 ]
  [ ! -e "${root}/sec" ]
}

@test "clean under DRY_RUN needs no yes and removes nothing" {
  _setup_git
  root="$(_make_fake_repo)"
  DRY_RUN=true _run_clean "${root}" "${root}/sec"
  [ "${status}" -eq 0 ]
  [ -e "${root}/sec/grype/summary.txt" ]
  [[ "${output}" == *"would-remove"* ]]
}

@test "clean with nothing present exits 0 without asking" {
  _setup_git
  root="${BATS_TEST_TMPDIR}/repo"
  mkdir -p "${root}"
  _run_clean "${root}" "${root}/sec"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"already clean"* ]]
}

@test "clean refuses an absolute output dir outside the repo (exit 2, DEVSEC_CLEAN_OUTSIDE=1)" {
  _setup_git
  root="$(_make_fake_repo)"
  outside="${BATS_TEST_TMPDIR}/elsewhere"
  mkdir -p "${outside}/deep"
  echo precious >"${outside}/deep/file"
  _run_clean "${root}" "${outside}" --yes
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"DEVSEC_CLEAN_OUTSIDE=1"* ]]
  [ -e "${outside}/deep/file" ]
}

@test "clean refuses an output dir that leaves the repo through .." {
  _setup_git
  root="$(_make_fake_repo)"
  outside="${BATS_TEST_TMPDIR}/elsewhere"
  mkdir -p "${outside}"
  echo precious >"${outside}/file"
  _run_clean "${root}" "${root}/sec/../../elsewhere" --yes
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"DEVSEC_CLEAN_OUTSIDE=1"* ]]
  [ -e "${outside}/file" ]
}

@test "clean refuses an output dir that is a symlink out of the repo" {
  _setup_git
  root="$(_make_fake_repo)"
  outside="${BATS_TEST_TMPDIR}/elsewhere"
  mkdir -p "${outside}"
  echo precious >"${outside}/file"
  ln -s "${outside}" "${root}/link"
  _run_clean "${root}" "${root}/link" --yes
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"DEVSEC_CLEAN_OUTSIDE=1"* ]]
  [ -e "${outside}/file" ]
}

@test "clean treats a sibling dir sharing the repo path as a prefix as outside" {
  _setup_git
  root="$(_make_fake_repo)"
  sibling="${root}-other"
  mkdir -p "${sibling}"
  echo precious >"${sibling}/file"
  _run_clean "${root}" "${sibling}" --yes
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"DEVSEC_CLEAN_OUTSIDE=1"* ]]
  [ -e "${sibling}/file" ]
}

@test "clean with DEVSEC_CLEAN_OUTSIDE=1 and --yes removes an outside dir" {
  _setup_git
  root="$(_make_fake_repo)"
  outside="${BATS_TEST_TMPDIR}/elsewhere"
  mkdir -p "${outside}/deep"
  echo x >"${outside}/deep/file"
  DEVSEC_CLEAN_OUTSIDE=1 _run_clean "${root}" "${outside}" --yes
  [ "${status}" -eq 0 ]
  [ ! -e "${outside}" ]
  [ -e "${root}/src/keep.txt" ]
}

@test "clean with DEVSEC_CLEAN_OUTSIDE=1 still needs the confirmation" {
  _setup_git
  root="$(_make_fake_repo)"
  outside="${BATS_TEST_TMPDIR}/elsewhere"
  mkdir -p "${outside}"
  echo x >"${outside}/file"
  DEVSEC_CLEAN_OUTSIDE=1 _run_clean "${root}" "${outside}"
  [ "${status}" -eq 2 ]
  [ -e "${outside}/file" ]
}
