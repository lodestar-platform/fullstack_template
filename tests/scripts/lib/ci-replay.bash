# ci-replay.bash — the stand-ins and helpers that ci-replay.bats and ci-replay-past-mistakes.bats share (load lib/ci-replay).
# A stand-in `act` and `docker` on the PATH record what they get and print fixture logs (fixtures/ci-replay); the real act and
# Docker are never called. Each test builds its own throwaway repository from fixtures/ci-replay/workflows and this
# tree's changes.sh. The fixtures are a ci.yml with jobs of every kind (path filters, matrices, services, reusable
# workflows); this tree's own ci.yml hands those checks to the shared CI, which a replay does not run.

# shellcheck disable=SC2154,SC2030,SC2031,SC2016,SC2034 # $output, $stderr and $status are bats's, set by run
setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  SCRIPT="${REPO_ROOT}/scripts/ci-replay.sh"
  FIX="${BATS_TEST_DIRNAME}/fixtures/ci-replay"
  export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.org GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.org
  export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
  export TMPDIR="${BATS_TEST_TMPDIR}/tmp"
  mkdir -p "${TMPDIR}" "${BATS_TEST_TMPDIR}/bin" "${BATS_TEST_TMPDIR}/rec" "${BATS_TEST_TMPDIR}/home"
  REC="${BATS_TEST_TMPDIR}/rec"
  IMAGE="ci-replay-runner:$(sha256sum "${REPO_ROOT}/scripts/ci/ci-replay.Dockerfile" | cut -c1-12)"
  WORK="${BATS_TEST_TMPDIR}/work"
  TOOLS="${REPO_ROOT}/.tools/bin"
  [[ -x "${TOOLS}/yq" ]] || TOOLS="$(dirname "$(command -v yq)")"
  PATH="${BATS_TEST_TMPDIR}/bin:${TOOLS}:${PATH}"
  export HOME="${BATS_TEST_TMPDIR}/home"
  export XDG_RUNTIME_DIR="${BATS_TEST_TMPDIR}/xdg"
  mkdir -m 700 "${XDG_RUNTIME_DIR}"
  make_source src/app.py
}

# release_ports: ends the processes that hold ports (hold_port).
release_ports() {
  # shellcheck disable=SC2086 # a list of process ids
  [[ -z "${HOLD_PIDS:-}" ]] || kill ${HOLD_PIDS} 2>/dev/null || true
  HOLD_PIDS=""
}

teardown() {
  release_ports
}

# make_source PATH...: a repository with the fixture workflows, this tree's changes.sh and library; BASE is the first commit, HEAD adds the paths.
make_source() {
  local p
  mkdir -p "${WORK}/.github" "${WORK}/scripts/ci"
  cp -r "${FIX}/workflows" "${WORK}/.github/"
  # The real jobs use port 5432; a test must not depend on that port being free on this computer.
  PGPORT="$(free_port)"
  sed -i "s/5432:5432/${PGPORT}:${PGPORT}/; s/@127.0.0.1:5432/@127.0.0.1:${PGPORT}/" "${WORK}/.github/workflows/reusable-backend.yml"
  cp -r "${REPO_ROOT}/scripts/lib" "${WORK}/scripts/"
  cp "${REPO_ROOT}/scripts/ci/changes.sh" "${WORK}/scripts/ci/"
  git -C "${WORK}" init -q -b main
  git -C "${WORK}" config commit.gpgsign false
  # EARLIER=N: N commits before the base, for a test that needs a long history.
  for ((p = 1; p <= ${EARLIER:-0}; p++)); do
    printf '%s\n' "${p}" >"${WORK}/earlier.txt"
    git -C "${WORK}" add earlier.txt
    git -C "${WORK}" commit -q -m "earlier ${p}"
  done
  printf 'one\n' >"${WORK}/README.txt"
  git -C "${WORK}" add .
  git -C "${WORK}" commit -q -m base
  BASE="$(git -C "${WORK}" rev-parse HEAD)"
  git -C "${WORK}" update-ref refs/remotes/origin/main "${BASE}"
  git -C "${WORK}" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
  for p in "$@"; do
    mkdir -p "${WORK}/$(dirname "${p}")"
    printf 'content of %s\n' "${p}" >"${WORK}/${p}"
  done
  git -C "${WORK}" add .
  git -C "${WORK}" commit -q -m head
  HEAD_SHA="$(git -C "${WORK}" rev-parse HEAD)"
}

# make_act FIXTURE [EXIT] [SOURCE_MOVE]: the stand-in act. It records what it got in ${REC} and prints the fixture. Everything it
# needs is written into it, because act runs with an empty environment.
make_act() {
  cat >"${BATS_TEST_TMPDIR}/bin/act" <<EOF
#!/bin/bash
rec='${REC}'
printf '%s\n' "\$@" >"\${rec}/args"
env >"\${rec}/env"
pwd >"\${rec}/pwd"
ls -A . >"\${rec}/cwd-files"
ls -A "\${HOME}" >"\${rec}/home-files"
command -v gh >"\${rec}/gh"
gh
echo \$? >"\${rec}/gh.rc"
prev=""
for a in "\$@"; do
  case "\${prev}" in
    -W) cp "\${a}" "\${rec}/ci.yml"; cp -r "\$(dirname "\${a}")" "\${rec}/wf"; scratch="\$(dirname "\$(dirname "\${a}")")" ;;
    --secret-file) cp "\${a}" "\${rec}/secrets" ;;
    --var-file) cp "\${a}" "\${rec}/vars" ;;
    --env-file) cp "\${a}" "\${rec}/envfile" ;;
    --input-file) cp "\${a}" "\${rec}/input" ;;
    -e) cp "\${a}" "\${rec}/event.json" ;;
    -C) clone="\${a}" ;;
  esac
  prev="\${a}"
done
git -C "\${clone}" remote -v >"\${rec}/remotes"
ls -A "\${clone}" >"\${rec}/clone-files"
git -C "\${clone}" rev-parse HEAD >"\${rec}/clone-head"
git -C "\${clone}" log -1 --format='%P' >"\${rec}/clone-parents"
git -C "\${clone}" log -1 --format='%an %ae' >"\${rec}/clone-author"
git -C "\${clone}" branch --format='%(refname:short) %(objectname)' >"\${rec}/clone-branches"
if [[ -n '${3:-}' ]]; then mv '${3:-}' '${3:-}.gone'; fi
git -C "\${clone}" fetch -q --depth=1 origin '${BASE}' '${HEAD_SHA}' >"\${rec}/fetch.out" 2>&1
echo \$? >"\${rec}/fetch.rc"
grep -rlE '${LEAK_RE:-secretpw}' "\${scratch}" >"\${rec}/leaks" 2>/dev/null
if [[ -n '${4:-}' ]]; then kill -INT "\$(cat '${4:-}')"; sleep 1; fi
cat '${1}'
exit ${2:-0}
EOF
  chmod +x "${BATS_TEST_TMPDIR}/bin/act"
}

# free_port: a port that is free now, on 127.0.0.1.
free_port() {
  python3 -I -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'
}

# hold_port PORT [tcp|udp] [ADDRESS]: a process of the test that holds the port until the test ends.
hold_port() {
  local fifo="${BATS_TEST_TMPDIR}/hold.$1.$2" pid
  rm -f -- "${fifo}"
  mkfifo "${fifo}"
  python3 -I -c '
import signal, socket, sys
port, kind, addr, ready = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM if kind == "udp" else socket.SOCK_STREAM)
s.bind((addr, port))
if kind == "tcp": s.listen()
open(ready, "w").write("ready\n")
while True: signal.pause()
' "$1" "${2:-tcp}" "${3:-127.0.0.1}" "${fifo}" >/dev/null 2>&1 3>&- &
  pid=$!
  HOLD_PIDS="${HOLD_PIDS:-} ${pid}"
  read -r <"${fifo}"
}

plan() {
  cd "${WORK}" || return 1
  run --separate-stderr bash "${SCRIPT}" plan "$@"
}

# make_docker: a stand-in docker. `image inspect` fails until `build` has run; every call is recorded.
make_docker() {
  {
    printf '#!/bin/bash\nrec=%q\n' "${REC}"
    cat <<'EOF'
echo "$*" >>"${rec}/docker.calls"
if [[ "$1" == info ]]; then
  [[ ! -e "${rec}/info.fail" ]] || exit 1
  mkdir -p "${rec}/dockerroot"
  echo "${rec}/dockerroot"
  exit 0
fi
if [[ "$1 $2" == "image inspect" ]]; then [[ -e "${rec}/image.built" ]]; exit $?; fi
if [[ "$1" == build ]]; then
  for a in "$@"; do ctx="${a}"; done
  ls -A "${ctx}" >"${rec}/build-context"
  touch "${rec}/image.built"
  exit 0
fi
exit 1
EOF
  } >"${BATS_TEST_TMPDIR}/bin/docker"
  chmod +x "${BATS_TEST_TMPDIR}/bin/docker"
  make_df
}

# make_df: a stand-in df. The free space (KB) of Docker's data folder is in ${REC}/free.docker, that of any other place in
# ${REC}/free.scratch; both are large while the file is missing.
make_df() {
  {
    printf '#!/bin/bash\nrec=%q\n' "${REC}"
    cat <<'EOF'
for a in "$@"; do p="${a}"; done
case "${p}" in "${rec}/dockerroot"*) f=docker ;; *) f=scratch ;; esac
kb=1000000000
[[ ! -f "${rec}/free.${f}" ]] || kb="$(<"${rec}/free.${f}")"
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\nstub 1 1 %s 1%% /\n' "${kb}"
EOF
  } >"${BATS_TEST_TMPDIR}/bin/df"
  chmod +x "${BATS_TEST_TMPDIR}/bin/df"
}

# make_fast_sleep: a stand-in sleep that waits 0.2 s (or the seconds in ${REC}/sleep.secs) and records its own process id and its parent's, so a test can see that no
# helper is left.
make_fast_sleep() {
  {
    printf '#!/bin/bash\nrec=%q\n' "${REC}"
    cat <<'EOF'
echo "$$ ${PPID}" >>"${rec}/sleep.pids"
exec /usr/bin/sleep "$(cat "${rec}/sleep.secs" 2>/dev/null || echo 0.2)"
EOF
  } >"${BATS_TEST_TMPDIR}/bin/sleep"
  chmod +x "${BATS_TEST_TMPDIR}/bin/sleep"
}

# no_helper_left: none of the processes that the stand-in sleep saw is alive. A zombie has ended: in a container without an
# init process (a replayed job) nobody collects it, and kill -0 still finds it.
no_helper_left() {
  local pid state
  [[ -s "${REC}/sleep.pids" ]] || {
    echo "the helper never slept"
    return 1
  }
  for pid in $(tr -s ' ' '\n' <"${REC}/sleep.pids" | sort -u); do
    kill -0 "${pid}" 2>/dev/null || continue
    state="$(ps -o stat= -p "${pid}" | tr -d ' ')" || true
    [[ -z "${state}" || "${state}" == Z* ]] || {
      echo "process ${pid} is still alive (${state})"
      return 1
    }
  done
}

# make_run_act PLAN_FIXTURE [EXIT]: a stand-in act. With -n it prints the plan fixture. Otherwise it records what it got in
# ${REC}/run.N/ (args, env, the workflow files, the event, the clone's HEAD and parents), sources ${REC}/hook when there is one,
# and prints ${REC}/fixture.JOB when there is one for the -j job; else one success for every job of the chosen unit that is
# no stand-in (a failure for the ids in ${REC}/fail-ids).
make_run_act() {
  {
    printf '#!/bin/bash\nrec=%q\nplanfix=%q\nexit_code=%q\ntools=%q\n' "${REC}" "$1" "${2:-0}" "${PATH}"
    cat <<'EOF'
for a in "$@"; do [[ "${a}" == -n ]] && { cat "${planfix}"; exit 0; }; done
n=$(($(find "${rec}" -maxdepth 1 -name 'run.*' | wc -l) + 1))
d="${rec}/run.${n}"
mkdir -p "${d}"
printf '%s\n' "$@" >"${d}/args"
env >"${d}/env"
prev=""
job=""
clone=""
for a in "$@"; do
  case "${prev}" in
    -W) cp -r "$(dirname "${a}")" "${d}/wf" ;;
    -C) clone="${a}" ;;
    -e) cp "${a}" "${d}/event.json" ;;
    -j) job="${a}" ;;
  esac
  prev="${a}"
done
git -C "${clone}" rev-parse HEAD >"${d}/clone-head"
git -C "${clone}" log -1 --format=%P >"${d}/clone-parents"
git -C "${clone}" log -1 --format='%an %ae' >"${d}/clone-author"
export PATH="${tools}"
if [[ -f "${rec}/hook" ]]; then source "${rec}/hook"; fi
if [[ -f "${rec}/fixture.${job}" ]]; then cat "${rec}/fixture.${job}"; exit "${exit_code}"; fi
emit1() {
  if [[ -n "${4:-}" ]]; then
    printf '{"job":"%s","jobID":"%s","matrix":{},"jobResult":"success"}\n' "$1" "$2"
  elif grep -qx "$2" "${rec}/fail-ids" 2>/dev/null; then
    printf '{"job":"%s","jobID":"%s","matrix":%s,"step":"boom","stepResult":"failure","level":"info","msg":"x"}\n' "$1" "$2" "$3"
    printf '{"job":"%s","jobID":"%s","matrix":%s,"step":"boom","level":"error","msg":"exitcode '"'"'3'"'"': failure"}\n' "$1" "$2" "$3"
    printf '{"job":"%s","jobID":"%s","matrix":%s,"jobResult":"failure"}\n' "$1" "$2" "$3"
  elif grep -qx "$2" "${rec}/noresult-ids" 2>/dev/null; then
    printf '{"job":"%s","jobID":"%s","matrix":%s,"level":"info","msg":"started"}\n' "$1" "$2" "$3"
  else
    printf '{"job":"%s","jobID":"%s","matrix":%s,"jobResult":"success"}\n' "$1" "$2" "$3"
  fi
}
# emit NAME ID FILE: the events of a real job. A job with a matrix gets one leg for each value of its first list (only the value
# of --matrix when there is one, none of ${rec}/drop-legs), as act's names and keys have them.
emit() {
  local key v n=0 want="" prev="" a
  key="$(yq ".jobs[\"$2\"].strategy.matrix | to_entries | .[0] | select(.value | tag == \"!!seq\") | .key" "$3" 2>/dev/null)"
  if [[ -z "${key}" ]]; then emit1 "$1" "$2" '{}'; return; fi
  for a in "${runargs[@]}"; do
    [[ "${prev}" == --matrix ]] && want="${a#*:}"
    prev="${a}"
  done
  while IFS= read -r v; do
    n=$((n + 1))
    [[ -z "${want}" || "${want}" == "${v}" ]] || continue
    ! grep -qx "${v}" "${rec}/drop-legs" 2>/dev/null || continue
    emit1 "$1-${n}" "$2" "$(jq -nc --arg k "${key}" --arg v "${v}" '{($k): $v}')"
  done < <(yq ".jobs[\"$2\"].strategy.matrix[\"${key}\"][]" "$3")
}
# stand_ins FILE PREFIX: the jobs of a workflow file that are one-step stand-ins; act reports them as it does the real jobs.
stand_ins() {
  for id in $(yq '.jobs | to_entries | .[] | select((.value.steps | length) == 1 and .value.steps[0].run == "true" and (.value | has("uses") | not)) | .key' "$1"); do
    emit1 "$2/${id}" "${id}" '{}' standin
  done
}
runargs=("$@")
stand_ins "${d}/wf/ci.yml" CI
if [[ "$(yq ".jobs[\"${job}\"] | has(\"uses\")" "${d}/wf/ci.yml")" == true ]]; then
  f="$(yq ".jobs[\"${job}\"].uses" "${d}/wf/ci.yml")"
  f="${f##*/}"
  f="${f%@v0}"
  lib="${d}/wf/lib/.github/workflows/${f}"
  stand_ins "${lib}" "${job}/CI"
  for id in $(yq '.jobs | to_entries | .[] | select((.value.steps | length) != 1 or .value.steps[0].run != "true") | .key' "${lib}"); do
    emit "${job}/CI/${id}" "${id}" "${lib}"
  done
else
  emit "CI/${job}" "${job}" "${d}/wf/ci.yml"
fi
exit "${exit_code}"
EOF
  } >"${BATS_TEST_TMPDIR}/bin/act"
  chmod +x "${BATS_TEST_TMPDIR}/bin/act"
}

# runj ARGS...: run, with the report in ${BATS_TEST_TMPDIR}/out
runj() {
  cd "${WORK}" || return 1
  rm -rf "${BATS_TEST_TMPDIR}/out"
  run --separate-stderr bash "${SCRIPT}" run "$@" --out "${BATS_TEST_TMPDIR}/out"
}

# commit_workflow EXPR: change reusable-backend.yml with a yq expression and commit it as HEAD.
commit_workflow() {
  yq -i "$1" "${WORK}/.github/workflows/reusable-backend.yml"
  git -C "${WORK}" commit -q -am "change the workflow"
  HEAD_SHA="$(git -C "${WORK}" rev-parse HEAD)"
}

# as_job FIXTURE JOB ID: a fixture log of Task-style real runs, with its job renamed to a job of ci.yml
as_job() {
  sed -E "s#\"job\": \"fixture2?/[a-z]+\"#\"job\": \"CI/$2\"#; s#\"jobID\": \"[a-z]+\"#\"jobID\": \"$2\"#" "${FIX}/run-$1.json" >"${REC}/fixture.$2"
}

# counted JOB [LINE]: act's events for a successful job, with one line of output when there is one.
counted() {
  {
    [[ -z "${2:-}" ]] || printf '{"job":"CI/%s","jobID":"%s","matrix":{},"step":"s","raw_output":true,"msg":"%s\\n"}\n' "$1" "$1" "$2"
    printf '{"job":"CI/%s","jobID":"%s","matrix":{},"jobResult":"success"}\n' "$1" "$1"
  } >"${REC}/fixture.$1"
}
