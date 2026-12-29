# Shell scripts: rules and libraries

For the person who writes or changes a shell script in this repository: the rules every script follows, how to start a new one, what the exit codes mean, and what the two shared libraries offer. To run a script, read [`scripts/README.md`](../scripts/README.md) instead.

Two tests keep this page true. `tests/scripts/shell-standard.bats` checks the scripts against the rules. `tests/scripts/test_scripts_page.py` checks that this page names the rules, the deviations and the library functions that exist.

## Rules

Each script the template owns is listed in `tests/scripts/shell-standard.bats` (`OWNED_RUN` for scripts that are run, `OWNED_LIB` for libraries that are sourced).

| Id | The rule | Checked by |
|---|---|---|
| S01 | A script that is run starts with `#!/usr/bin/env bash` and is executable in git. A library is not executable and says in its header that it is sourced. | the conformance test |
| S02 | The leading comment block, or what `--help` prints, names Usage and Exit codes. | the conformance test |
| S03 | `set -Eeuo pipefail` is the first command, after the guard that re-runs the script under bash. | the conformance test |
| S04 | One library per folder, sourced by a path relative to the script. Scripts never source each other. | review |
| S10 | `--help` exits 0 and calls no tool. | the conformance test |
| S11 | The common flags (`--help`, `--dry-run`, `--yes`, `--quiet`, `--verbose`) are read by `parse_common_flags`. | review |
| S12 | No `getopt` call (`getopts` is fine). | the conformance test |
| S40 | A `source` line names a library `.sh` file, never an env file. | the conformance test |
| S51 | Cleanup goes through `exit_hook_add`, never through the script's own EXIT, INT, TERM or HUP trap. | review; `exit_hook_add` refuses a second trap |
| S54 | Every `curl` call has `--max-time`, or `--connect-timeout` with `--speed-time` for a big download. | the conformance test |
| S80 | Every upper-case variable a script reads is assigned in that file, or declared there with `: "${NAME?set by …}"`: after the `source` line when a library sets it, after the check when the workflow or the Pod does. | the conformance test |
| S81 | `shfmt -i 2 -ci` changes nothing in the script, and a plain variable is written `${name}`. | `make shell-lint` |
| S82 | A bats or pytest file under `tests/` names the script. | the conformance test |
| S91 | A deviation comment names the rule and gives a reason on the same line. | the conformance test |
| S92 | A library does not share its file name with a script in the folder of a script that sources it. | the conformance test |
| S95 | `-v` / `--verbose` (and `V=1` on make targets) shows each `kubectl` or `helm` read as a `▷ CMD` line on stderr, through `run_read`; it is off by default. `--verbose` with `--quiet` is a usage error (exit 2). A read that must stay bare carries a `# S95: reason` comment. | the conformance test, over the ten scripts with reads |
| S96 | `wait` names the processes it waits for (`wait "${pids[@]}"`). In bash 5.3 a `wait` without them can spin forever when a signal has just ended another `wait`. | the conformance test |

The conformance test also runs each rule on a bad and a good fixture, so a rule that never fails is seen.

### Deviations

A rule that does not fit gets one comment in the script: `# standard SNN: the reason`. The test counts these comments. Use one only when the script must differ for a real reason.

| Script | Id | Reason |
|---|---|---|
| `scripts/ci/deploy-env.sh` | S51 | The subshell of the checks does not run the cleanup registry, so it stops its own port-forward. |
| `scripts/ci/image-checks.sh` | S03 | A test sources the file and it must change no shell option. |
| `scripts/ci/retry.sh` | S03 | It runs the command and must reach its own retry and exit-status code after a failure, so it runs without `-e`. |
| `scripts/db-backup.sh` | S51 | It keeps its own INT, TERM and EXIT traps to name the failing step, remove a half-copied dump and keep the codes 130 and 143. |
| `scripts/docker/debian-fixes.sh` | S04 | It is copied alone into a bare image stage, so it sources no library. |
| `scripts/e2e.sh` | S51 | Its INT and TERM trap exits 130 for both and keeps the "interrupted" message; the library's EXIT hooks still run. |

## Writing a script

1. Copy `scripts/skeleton.sh` to a new name (an area word, then a verb) and delete what you do not need. It shows each convention once: the header with Usage and Exit codes, `source` of `lib/common.sh` (it refuses a bash older than 4), `parse_common_flags`, `need_tool`, `run`, `confirm`, a temp folder removed through `exit_hook_add`, and a `curl` call with `--max-time` and `--connect-timeout`.
2. Add the file to `OWNED_RUN` (or `OWNED_LIB` for a library that is sourced, never run) at the top of `tests/scripts/shell-standard.bats`, give it a bats file that names it, and make it executable in git (a library is not).
3. Run `bats tests/scripts/shell-standard.bats`. It prints one line per fault as `path:line: what is wrong`. Fix the script.
4. A rule that does not fit gets a comment on one line, `# standard SNN: the reason`, in the script, and a row in the deviations table above. The test counts these comments (`# deviations: N`); a comment without a reason fails. Use it only when the script must differ for a real reason (a checker that collects findings runs without `-e`; a file that tests source must change no option), never to skip work.

The house style behind the skeleton:

- `source …/lib/common.sh`; `set -Eeuo pipefail`; an ERR trap naming the script.
- Log through `log_*`, frame phases with `lib_banner` / `lib_sep`.
- Support `--dry-run`: route mutating commands through `run` / `run_sh`.
- Resolve the namespace through the standard precedence; never hard-code it.
- Never print a secret whole; refuse root for anything that handles secrets.
- Read structure from `services.yaml`; resolve the namespace and tag of an environment from the chart's values file through `lib/common.sh`; keep values out of code.

## Exit codes

| Code | Meaning here |
|---|---|
| 0 | Done. Also `--help` and `--dry-run`. |
| 1 | The work failed, or the user declined a question. `die` exits 1 unless `LIB_EXIT` says otherwise. |
| 2 | Wrong use or a refusal: an unknown option, a missing variable or file, no terminal for a question, running as root where that is refused. |
| 127 | A required tool is missing (the shell's "command not found"). |
| 129, 130, 143 | The script ended on HUP, INT or TERM. The cleanup registry runs its hooks first. |

A wrapped tool's own code passes through: `run` and `retry` return the code of the command they ran, and `retry` stops at once on 2, 126, 127 and 128 or more. `make` turns any failed recipe into 2, so a target never shows the script's own code.

## The general library

`scripts/lib/common.sh` is sourced, never run. It refuses a bash older than 4 with one line and exit 2. Source it twice and the second time does nothing. Public functions have no leading underscore. An exit code in the last column is the code a call ends the script with when it refuses; `LIB_EXIT` replaces a refusal code where the comment above the function says so.

### Output

| Function | What it does | Refuses with |
|---|---|---|
| `lib_now` | Prints the UTC time as `YYYY-MM-DDTHH:MM:SSZ`. | none |
| `lib_clock` | Prints the local time as `HH:MM:SS`. | none |
| `log_step`, `log_info`, `log_meta`, `log_ok` | A timestamped line on stdout (▶ ℹ ▸ ✅). Registered secrets print as `***`. | none |
| `log_warn`, `log_err` | The same on stderr (⚠ ❌). | none |
| `die MSG` | Prints MSG with `log_err`, then exits. | 1 (`LIB_EXIT` if it is 1 to 255) |
| `lib_err_trap NAME LINE CMD RC` | The ERR-trap reporter: names the script, the first line outside `scripts/lib`, and the failing command (redacted). | none |
| `lib_banner TITLE [SUBTITLE]` | A framed header on stdout. | none |
| `lib_sep LABEL` | A divider line that opens a phase. | none |
| `ok MSG` | A green ✓ line on stderr (ASCII with `LIB_ASCII=1` or a locale that is not UTF-8). | none |
| `fail MSG` | A red ✗ line on stderr, and an `::error::` annotation under Actions. It reports only and does not exit. | none |
| `warn_line MSG` | A yellow ⚠ line on stderr, and a `::warning::` annotation under Actions. | none |
| `group_start TITLE`, `group_end` | A section: `::group::` and `::endgroup::` under Actions, else a `== TITLE ==` header. | none |
| `run_banner WHAT [TARGET [-- ARGV...]]` | The run banner of a mutating script, on stderr: what runs, the target, the git revision, the UTC time, the command as run (as `make TARGET → …` when `LIB_MAKE_TARGET` is set) and the run id. | none |
| `step_begin NAME`, `step_end [RC]` | Time one step at a time. The first `step_begin` registers `summary` at exit. | 1 (a second begin, or an end with no begin) |
| `summary [RC]` | Prints the step table on stderr once, and appends it to `$GITHUB_STEP_SUMMARY` under Actions. It returns 0 and does not change the script's status. | none |
| `lib_oneline TEXT` | TEXT on one line: whitespace runs become one space, capped at 300 characters plus `…`. | none |

### Guards

| Function | What it does | Refuses with |
|---|---|---|
| `need_cmd CMD...` | Every command must exist; the message names all that are missing. | 127 |
| `need_tool NAME...` | Every tool must be on PATH; one ✗ line names all that are missing and says `make tools`. | 127 |
| `need_env KEY...` | Every variable is set and non-empty; one ✗ line names the missing ones, never a value. | 2 |
| `need_file PATH...` | Every path is an existing, readable regular file (a symlink to one is fine). | 2 |
| `need_secret_file PATH...` | Every path is a regular file, not a symlink, yours, mode 600 or stricter, in a parent folder that is yours or root's. It never reads the content. | 2 |
| `refuse_root` | A ✗ line when the user is root. Call it from a script, not at load. | 2 |
| `assert_non_root` | The older form of `refuse_root`, with a ❌ message. | 1 |
| `refuse_arg ARG` | Refuses a command-line word. It prints the word only when it has the form of an option (up to the first `=`). | 2 |
| `need_label NAME VALUE` | VALUE must be a DNS-1123 label. The message names NAME and never the refused value. | 2 |
| `lib_refuse_old_env ENV` | Stops when ENV is `production`, the name `prod` had before 5.0. The message names `prod` and the upgrade guide. | 2 |

### Flags and questions

| Function | What it does | Refuses with |
|---|---|---|
| `parse_common_flags "$@"` | Takes `-h`, `--help`, `-q`, `--quiet`, `-v`, `--verbose`, `--dry-run` and `--yes`, and leaves every other argument in `LIB_ARGS` (`--` ends parsing; `-n` and `-y` are never taken). `--help` calls the script's `usage` and exits 0. | 2 (`--quiet` with `--verbose`) |
| `run CMD...` | Runs CMD; under `--dry-run` it prints `⇢ CMD` and runs nothing. It returns CMD's status. | none |
| `run_sh SNIPPET` | The same for a shell snippet run with `bash -c`. | none |
| `run_read CMD...` | Runs a read (`kubectl get`, `helm status`, ...) and returns its status; stdout, stderr and stdin pass through. With `LIB_VERBOSE=true` it first prints `▷ CMD` (quoted, masked, home shortened) on a copy of the script's own stderr, so a `2>/dev/null` or `2>&1` on the call neither hides the line nor captures it. A dry run still reads. Not for changes: those go through `run`. | none |
| `lib_show_read CMD...` | Only the `▷ CMD` line of `run_read`, for a read that is started by `exec` or in the background. | none |
| `lib_pick_objects SOURCE KIND NAME...` | Of a `helm template` output on stdin, prints the object of each KIND and NAME pair (a NAME that starts with `*` is an ending) under `# Source: SOURCE`. Returns 1 and prints nothing unless each is found exactly once. | none |
| `lib_verbose_on` | What a script's own `-v` / `--verbose` does: exports `LIB_VERBOSE=true` and opens the stderr copy. | none |
| `is_local_context NAME` | True for a kube context of a cluster on this machine: minikube, `kind-*`, docker-desktop, rancher-desktop, `k3d-*`, colima. | 1 (any other context) |
| `pin_kube_context NAME DIR` | Keeps every later kubectl and helm, also of a child script, on context `NAME`: a kubeconfig in `DIR` with only `current-context` goes first in `KUBECONFIG`. | |
| `confirm PROMPT` | Asks on the terminal (`/dev/tty`, never stdin). `--yes` and `--dry-run` answer for you. Returns 0 yes, 1 declined. | 2 (no terminal and no `--yes`; it returns this) |
| `confirm_break_glass OP [REASON...]` | Consent for an irreversible step: type the exact name OP on the terminal, or set `LIB_BREAK_GLASS=OP` when unattended. `--yes` never answers it. Returns 0 consent, 1 declined. | 2 (no terminal and no override: it returns this; OP is empty: it exits) |
| `lib_deprecate_env OLD NEW` | A renamed variable keeps working for one minor release: when only OLD is set, NEW takes its value and one warning goes to stderr. | none |

### Redaction

| Function | What it does | Refuses with |
|---|---|---|
| `redact_add VALUE` | Registers a secret. An empty value is ignored; each line of 4 or more characters (`LIB_REDACT_MIN_LEN`) is registered. A shorter single-line value gives a warning and return 1. | none (returns 1) |
| `redact_add_url URL` | Registers the passwords a URL carries, as written and URL-decoded. Prints nothing; a text without `://` is ignored. | none |
| `redact_stream` | A filter, stdin to stdout, that replaces each registered value with `***` (a literal match, longest first, with digit boundaries). | none |
| `run_redacted CMD...` | Runs CMD with stdout and stderr both filtered and returns CMD's status. For diagnostic output, never for data. | none |
| `mask VALUE` | Shows that a value exists: `supersecret` becomes `su****`; a value of 4 characters or fewer, or an empty one, becomes `****`. | none |
| `mask_conn CONN` | Hides the password of a URL (`postgresql://u:p@h/db` becomes `postgresql://u:****@h/db`) and of the query parameters `password`, `passwd`, `pwd` and `sslpassword`. | none |

### Cluster

| Function | What it does | Refuses with |
|---|---|---|
| `need_request_limit [--no-text]` | Sets and checks `DEPLOY_REQUEST_TIMEOUT_SECONDS`: 30 when unset, else a positive whole number with no leading zero. `--no-text` keeps the refused text out of the message. | 2 |
| `require_kube [KUBECTL-ARG...]` | `kubectl` is present and the cluster (of the current context, or of a `--context` given here) answers one `get --raw /version` within the limit with a `gitVersion`. The message leaves out kubectl's own error and the answer, which hold the server's address. Where a `timeout` that knows `--foreground` exists, the call ends at the limit plus 5 seconds; without one only the limit holds. The script never repeats the call. | 1 (127 for a missing `kubectl`) |
| `yq_show_cause FILE ERRFILE YQ-ARGS...` | Runs yq and passes its output and exit code through. yq's message goes to ERRFILE (a path in your work folder); when yq fails on an existing FILE it is shown as one warning line. | none |
| `lib_release_name_ok NAME` | Succeeds when NAME may be the project's name: lowercase letters, digits and `-`, starts with a letter, does not end in `-`, at most 41 characters. | 1 (returns) |
| `lib_project_read [FILE]` | The one reader of [`project.yaml`](../project.yaml) (or FILE): sets the name in `LIB_PROJECT_NAME` and each other key in `LIB_PROJECT_<key>`. It takes blank lines, comments, CRLF endings, `key: value` and one-line lists. No yq. | 2 (no file, an unknown key or value, a key twice, or a bad name; the message names the file and line) |
| `lib_project_name [FILE]` | Prints the name. | 2 (as `lib_project_read`) |
| `lib_project_value FIELD [FILE]` | Prints `profile`, `frontends`, `dockerfiles` or `docs_site`, one per line; without the line, `standard` or what exists beside FILE. | 2 (as `lib_project_read`, or a listed entry that does not exist) |
| `lib_chart_name [CHART_DIR]` | Prints the chart's name, the top-level `name:` of its `Chart.yaml`. No yq. | 2 (no file or no name; the message names the file) |
| `lib_chart_dir_in ROOT` | Prints the app chart's folder under `ROOT`: `charts/app`, else the one other `charts/*/` with a `Chart.yaml` (a commit from before the chart was called `app`). | 2 (no chart, or more than one other) |
| `lib_chart_of_commit COMMIT DEST` | Exports `charts/` of `COMMIT` into `DEST` and prints that commit's chart folder (the kind upgrade test's base chart). | 1 (no `charts/` in the commit), 2 (as `lib_chart_dir_in`) |
| `lib_release_from_project [FILE]` | `lib_project_name`, but refuses the template's placeholder in an adopted tree (`.template-version` beside the file). | 2 (as `lib_project_name`, or the placeholder) |
| `lib_default_release` | Sets `DEPLOY_RELEASE` by `lib_release_from_project` when it is unset or empty; otherwise reads nothing. | 2 (as `lib_release_from_project`) |
| `lib_release_fullname [ENV]` | Prints what the chart names the release's objects with: `fullnameOverride` of `values.<ENV>.yaml`, else of `values.yaml`, else the release; at most 63 characters. No yq. | 2 (as `lib_release_from_project`, or a `fullnameOverride` line it cannot read) |
| `lib_services FILE ENV [FIELD...]` | Reads `services.yaml` into `LIB_SERVICES_OUT`: the namespace, then one line per service with the FIELDs, `{release}` and `{fullname}` filled in. The one reader of the file. | 1 (unreadable, or another placeholder), 2 (as `lib_expand_names`) |
| `lib_need_env_for_names ENV FLAGS` | With an empty ENV, stops when a `values.<env>.yaml` sets `fullnameOverride`; FLAGS names the object outright. | 2 |
| `lib_fullname_override FILE` | Prints FILE's top-level `fullnameOverride`; 1 when FILE has none. | 1, 2 (a line it cannot read) |
| `lib_expand_names TEXT [ENV]` | Prints TEXT with `{release}` and `{fullname}` filled in, as `services.yaml` holds them; a TEXT without them reads nothing. | 2 (as `lib_release_fullname`) |
| `lib_helm_ns ROLE ENV` | Prints the namespace. ROLE is `app` (`<release>-<env>`) or `db` (the same with `-db` added); the release is `DEPLOY_RELEASE`, else `lib_release_from_project`. | 1, 2 (a refused `project.yaml`) |
| `lib_helm_values_file ENV` | Prints the path of the chart's `values.<env>.yaml`. | 1 (no env, or no such file) |
| `lib_wait DESC TRIES DELAY CMD...` | Runs CMD up to TRIES times, DELAY seconds apart, until it exits 0. | 1 (returned when it gives up) |

### Locks and retries

| Function | What it does | Refuses with |
|---|---|---|
| `exit_hook_add CMD [ARG...]` | Registers a cleanup. Hooks run once, last registered first, on EXIT and on INT, TERM and HUP (the script then exits 130, 143 or 129; on EXIT it keeps its own status). Each hook runs in its own subshell, so a failing hook stops only itself. The first call installs the traps. | 2 (one of the four already has a trap), 1 (no command given) |
| `run_lock NAME` | A non-blocking `flock` in the first safe lock folder. When held it names the holder's pid and command. It skips a lock folder that group or others can write (unless it has the sticky bit). | 2 (held, or no safe folder); 127 (no `flock`) |
| `retry [-n N] [-d S] [-t S] -- CMD...` | Runs CMD up to N times (default 3) with a doubling delay (default start 1 s, cap 300 s); `-t` limits each attempt. For idempotent reads only; never wrap an apply, create, delete or upgrade. It stops at once on 2, 126, 127 and a signal. | 2 (misuse of `retry` itself), 127 (`-t` and no `timeout`) |

### Env files

| Function | What it does | Refuses with |
|---|---|---|
| `load_env_file FILE [ARRAY]` | Reads `KEY=VALUE` lines into an associative array (default `ENVV`) without `source`, so no code in the file runs. One layer of quotes is stripped; an inline `#` is not a comment. It registers for redaction the passwords of every URL value, the value of a key with a word of PASSWORD, PASSWD, PASS, PWD, TOKEN, SECRET, KEY, APIKEY, DSN or CREDENTIAL, and the secret parts of an `OTLP_HEADERS` value. Flags, numbers of a `_MINUTES`-style key and paths or names (`_FILE`, `_DIR`, `_NAME` ...) stay readable. | 1 (no such file) |
| `env_get KEY` | Prints the value of KEY from `ENVV`, or nothing. | none |
| `require_env_keys KEY...` | Every KEY must be a non-empty key of `ENVV`; the message names all that are missing. | 2 |

## The scanner library

`infra/security/_helpers.sh` is sourced by the supply-chain scripts in that folder. It is separate from `common.sh` on purpose: `infra/security` is copied alone into other repositories, so the library must not depend on anything outside the folder. For that reason it repeats the redaction code of `common.sh`.

It is one of the eight frozen scripts. The rule for changing it is rule 6 in [`AGENTS.md`](../AGENTS.md); it is not restated here. New scanner logic goes under `infra/security/local/`.

| Function | What it does | Refuses with |
|---|---|---|
| `helpers_redact_add VALUE` | Registers a secret, as `redact_add` does. A short single-line value gives a warning and return 1. | none (returns 1) |
| `helpers_redact_add_url URL` | Registers the passwords a URL carries. | none |
| `timestamp` | Prints the UTC time as `YYYY-MM-DDTHH:MM:SSZ`. | none |
| `log MSG...`, `success MSG...` | A line on stdout (blue, green). Registered secrets print as `***`. | none |
| `warn MSG...`, `error MSG...` | A line on stderr (yellow, red). | none |
| `die MSG...` | Prints an error, then exits. | 2 |
| `trap_err` | The ERR trap: names the script, line and failing command, then exits with the command's code. Install it with `trap 'trap_err' ERR`. | the failing command's code |
| `need_cmd CMD...` | Every command must exist; names all that are missing. | 2 |
| `need_docker_daemon` | The Docker daemon must answer, with a hint for a permission error. | 2 |
| `require_env_vars NAME...` | Every variable is set and non-empty; names all that are missing. | 2 |
| `assert_non_root` | Refuses to run as root; `ALLOW_ROOT=1` overrides it. | 2 |
| `lib_cleanup_register PATH` | Removes PATH with `rm -rf` when the script exits, also on a signal. | none |
| `mask VALUE` | `supersecret` becomes `su****`. | none |
| `mask_conn CONN` | Hides the password of a URL. | none |
| `safe_load_env FILE [ARRAY]` | Reads `KEY=VALUE` lines into an associative array (default `ENVV`) without `source`, and registers secret-looking values for hiding. | 2 (no such file) |
| `run CMD...` | Runs CMD; under `--dry-run` it prints the command instead. | none |
| `run_ro CMD...` | Runs CMD even under `--dry-run`, because it only reads. | none |
| `confirm PROMPT` | Asks on the terminal; `LIB_ASSUME_YES` and `--dry-run` answer for you. Returns 1 when declined. | 2 (stdin is not a terminal) |
| `confirm_break_glass VAR PROMPT` | Consent that `--yes` does not give: set `VAR=1` or type `YES`. Returns 1 when declined. | 2 (stdin is not a terminal and VAR is not 1) |
| `lib_banner TITLE [SUBTITLE]` | A framed header of fixed width. | none |
| `lib_sep LABEL` | Opens a phase. | none |
| `pass NAME`, `fail NAME` | Records a passed or a failed step and prints PASS or FAIL. | none |
| `skipped NAME` | Records an advisory layer that did not run. It never fails the run. | none |
| `summary` | Prints the passed, skipped and failed lists. | 1 (returned when a step failed) |
| `cfg EXPR` | Runs a `yq` expression on `infra/security/config.yaml` (`CONFIG_FILE`) and prints the result; nothing when `yq` is missing. | none |
| `resolve_sec_output_dir` | Sets `SEC_OUTPUT_DIR` from the config, else `output/security`; a value you set wins. | none |

## What the checks leave out

- **Your own scripts.** A script an adopter adds is outside the conformance test until it is added to `OWNED_RUN` or `OWNED_LIB`. In the template itself a script under `scripts` or `infra` that no list names is a fault.
- **The exemptions of the frozen scripts.** Five frozen scripts lack a rule: S02 where a script names no usage or exit codes, S03 for `check-ci-hardening.sh`, S10 where `--help` exits 2. The `EXEMPT` list in the conformance test names each with its reason, and nowhere else.
- **`scripts/docker/debian-fixes.sh`.** It is copied alone into an image stage and sources no library (the S04 deviation above), so the library functions are not available to it.
