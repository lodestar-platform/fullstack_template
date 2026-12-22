"""A bounded retry wraps reads only (standard S53).

Retrying a command that changes something (an apply, a push, a delete) can do it twice or hide a
half-finished change. This test finds every call of `scripts/ci/retry.sh` and of the function
`retry [options] -- CMD ...` in the tracked scripts, Makefiles and workflow YAML, and fails closed:
the wrapped command passes only when this file can tell it is a read (the lists below). Anything
else fails: an unknown subcommand, an unlisted flag before the subcommand, a tool with no entry.
Adding a read later is one entry in a list. A call is exempt only by `# standard S53: <reason>` on
its own line, or on a comment-only line directly above it. A command that is not one of the tools
(a script, pnpm) must be in SAFE_TO_REPEAT with the reason repeating it is safe.
"""

from __future__ import annotations

import re
import shlex
import subprocess
from pathlib import Path

import pytest

pytestmark = pytest.mark.tree_wide

ROOT = Path(__file__).resolve().parents[2]
# Not call sites: the definitions themselves.
DEFINITIONS = {"scripts/ci/retry.sh", "scripts/lib/common.sh"}
# command prefix (whole words) -> why repeating it is safe.
SAFE_TO_REPEAT = {
    "bash scripts/renovate-local.sh validate": "validates the config; writes nothing",
    "bash scripts/renovate-local.sh dry-run": "repeating it overwrites the same local report file",
    "pnpm exec playwright install": "downloads a browser into the local cache",
    "pnpm exec playwright install-deps": "apt installs packages; a repeat finds them there",
}
# "file :: text on the line" -> why a line that names retry.sh, without calling it, is harmless.
MENTIONS: dict[str, str] = {}


def _w(words: str) -> set[str]:
    return set(words.split())


def _r(reads: str) -> set[tuple[str, ...]]:
    return {tuple(r.split()) for r in reads.split("|")}


# tool -> (global flags that take a value, the read subcommands).
TOOLS = {
    "kubectl": (
        _w("-n --namespace --context --request-timeout --kubeconfig -s --server"),
        _r(
            "get|describe|logs|top|version|api-resources|api-versions|explain|cluster-info|diff"
            "|wait|auth can-i|rollout status|rollout history|config view|config current-context"
            "|config get-contexts"
        ),
    ),
    "helm": (
        _w("-n --namespace --kube-context --kubeconfig"),
        _r("list|get|status|history|show|version|search|pull|repo list|dependency list|verify"),
    ),
    "tofu": (
        _w("-chdir"),
        _r("version|validate|show|output|providers|fmt -check|plan|state list|state show"),
    ),
    "docker": (
        _w("--config --context -H --host -l --log-level"),
        _r(
            "pull|images|image ls|image inspect|inspect|ps|version|info|manifest inspect"
            "|buildx imagetools inspect"
        ),
    ),
    "crane": (set(), _r("digest|manifest|ls|config|version")),
    "oras": (set(), _r("pull|discover|manifest fetch")),
    "skopeo": (set(), _r("inspect|list-tags")),
    "cosign": (set(), _r("verify|verify-attestation|tree|version|download")),
    "git": (_w("-C"), _r("fetch|ls-remote|clone|status|log|show|diff|rev-parse")),
}
TOOLS["terraform"] = TOOLS["tofu"]
TOOLS["podman"] = TOOLS["docker"]
GH_VALUE = _w("-R --repo")
GH_READ_VERBS = _w("list view status checks diff download watch")
GH_API_VALUE = _w("-X --method -H --header --jq -q --hostname --cache -t --template")
GH_API_BOOL = _w("--paginate --slurp -i --include")
CURL_VALUE_SHORT = _w("o H m X A w u")
CURL_BOOL_SHORT = _w("s S f L I O g 4 6 v")
CURL_VALUE_LONG = _w(
    "--output --header --max-time --connect-timeout --request --user-agent --write-out --retry"
    " --retry-delay --retry-max-time --cacert --proto"
)
CURL_BOOL_LONG = _w(
    "--silent --show-error --fail --location --head --remote-name --compressed --fail-with-body"
    " --retry-connrefused --http1.1 --verbose"
)
SEPARATORS = {";", "&&", "||", "|", "&", "|&", ";;", "(", ")", "<", ">", ">>", ">&", "<&"}
# Words after which a command word follows (the function `retry`, or a wrapper before retry.sh).
BEFORE_COMMAND = SEPARATORS | _w(
    "if elif while until ! then do else { $ run: - sudo command exec time bash sh env"
)
EXEMPT = re.compile(r"#\s*standard S53:(.*)$")
ASSIGN = re.compile(r"[A-Za-z_]\w*=")
SUBSTITUTION = re.compile(r"\$\(|`|<\(|>\(")
# Each retry.sh, and each word retry followed later by ` -- `: these must all be parsed calls.
MENTION = re.compile(r"retry\.sh|\bretry\b(?!\.sh)(?=.*\s--(\s|$))")
SHELL_C = re.compile(r"-[eux]*c[eux]*")
NOT_READ = "not a known read"


# --- parser ---------------------------------------------------------------------------------
def split_comment(line: str) -> tuple[str, str]:
    """Code and comment of one line: a # starts a comment only outside quotes, after a space."""
    quote = ""
    for i, ch in enumerate(line):
        if quote:
            quote = "" if ch == quote else quote
        elif ch in "'\"":
            quote = ch
        elif ch == "#" and (i == 0 or line[i - 1] in " \t;&|("):
            return line[:i], line[i:]
    return line, ""


def _tokens(code: str) -> list[str]:
    lex = shlex.shlex(code, posix=True, punctuation_chars=True)
    lex.whitespace_split = True
    lex.commenters = ""
    try:
        return list(lex)
    except ValueError:  # an unbalanced quote in a YAML line: fall back to words
        return code.split()


def _simple_commands(tokens: list[str]) -> list[list[str]]:
    out: list[list[str]] = [[]]
    for tok in tokens:
        if tok in SEPARATORS:
            out.append([])
        else:
            out[-1].append(tok)
    return [c for c in out if c]


def _flags(args: list[str], values: set[str]) -> int | None:
    """Index of the first word after the listed flags (and values); None if a flag is unlisted."""
    i = 0
    while i < len(args) and args[i].startswith("-"):
        name, eq, _ = args[i].partition("=")
        if name not in values:
            return None
        i += 1 if eq else 2
    return i


def _tool_read(tool: str, args: list[str]) -> bool:
    values, reads = TOOLS[tool]
    i = _flags(args, values)
    return i is not None and any(tuple(args[i : i + len(r)]) == r for r in reads)


def _gh_api_read(args: list[str]) -> bool:
    i = 0
    while i < len(args):
        name, eq, value = args[i].partition("=")
        if not name.startswith("-") or name in GH_API_BOOL:
            i += 1
        elif name in GH_API_VALUE:
            value = value if eq else (args[i + 1] if i + 1 < len(args) else "")
            if name in {"-X", "--method"} and value.upper() != "GET":
                return False
            i += 1 if eq else 2
        else:
            return False
    return True


def _gh_read(args: list[str]) -> bool:
    i = _flags(args, GH_VALUE)
    if i is None or i >= len(args):
        return False
    rest = args[i:]
    if rest[0] == "api":
        return _gh_api_read(rest[1:])
    return rest[0] == "status" or (len(rest) > 1 and rest[1] in GH_READ_VERBS)


def _curl_read(args: list[str]) -> bool:  # noqa: C901
    i = 0
    while i < len(args):
        arg = args[i]
        i += 1
        if not arg.startswith("-"):
            continue
        letters = [] if arg.startswith("--") else list(arg[1:])
        value: str | None = None
        if letters:
            for n, ch in enumerate(letters):
                if ch in CURL_VALUE_SHORT:
                    value = "".join(letters[n + 1 :]) or (args[i] if i < len(args) else "")
                    i += 0 if letters[n + 1 :] else 1
                    name = f"-{ch}"
                    break
                if ch not in CURL_BOOL_SHORT:
                    return False
            else:
                continue
        else:
            name, eq, value = arg.partition("=")
            if name in CURL_BOOL_LONG:
                continue
            if name not in CURL_VALUE_LONG:
                return False
            if not eq:
                value = args[i] if i < len(args) else ""
                i += 1
        if name in {"-X", "--request"} and value.upper() not in {"GET", "HEAD"}:
            return False
    return True


def is_read(argv: list[str], table: dict[str, str], used: set[str]) -> bool:  # noqa: C901, PLR0911
    """True only when this file can tell the command is a read (wrappers are looked through)."""
    while argv and ASSIGN.match(argv[0]):
        argv = argv[1:]
    if not argv:
        return False
    tool, args = argv[0].rsplit("/", 1)[-1], argv[1:]
    if tool in {"env", "command", "exec"}:
        return bool(args) and not args[0].startswith("-") and is_read(args, table, used)
    if tool == "sudo":
        while args and args[0] in {"-n", "-E"}:
            args = args[1:]
        return is_read(args, table, used)
    if tool == "timeout":
        i = _flags(args, _w("-k -s --kill-after --signal"))
        return i is not None and is_read(args[i + 1 :], table, used)
    if tool in {"bash", "sh"} and args and SHELL_C.fullmatch(args[0]):
        cmds = _simple_commands(_tokens(args[1])) if len(args) > 1 else []
        return bool(cmds) and all(is_read(c, table, used) for c in cmds)
    if tool in TOOLS:
        return _tool_read(tool, args)
    if tool == "gh":
        return _gh_read(args)
    if tool == "curl":
        return _curl_read(args)
    for key in table:
        if argv[: len(key.split())] == key.split():
            used.add(key)
            return True
    return False


def _command_word(tokens: list[str], i: int) -> bool:
    while i > 0 and ASSIGN.match(tokens[i - 1]):
        i -= 1
    return i == 0 or tokens[i - 1].rsplit("/", 1)[-1] in BEFORE_COMMAND


def _calls(tokens: list[str]) -> list[list[str]]:
    """The commands wrapped by each retry call on a line."""
    found: list[list[str]] = []
    for i, tok in enumerate(tokens):
        if "=" not in tok and re.fullmatch(r"(.*/)?retry\.sh", tok) and _command_word(tokens, i):
            rest = tokens[i + 1 + 3 :]
        elif tok == "retry" and _command_word(tokens, i) and "--" in tokens[i:]:
            rest = tokens[tokens.index("--", i) + 1 :]
        else:
            continue
        cmd: list[str] = []
        for j, t in enumerate(rest):
            if t in {"$", "<", ">"} and rest[j + 1 : j + 2] == ["("]:
                cmd.append(f"{t}(")  # a substitution: never a read
                break
            if t in SEPARATORS:
                break
            cmd.append(t)
        found.append(cmd)
    return found


def _logical_lines(codes: list[str]) -> list[tuple[int, int, str]]:
    out: list[tuple[int, int, str]] = []
    start, buf = 0, ""
    for n, code in enumerate(codes, 1):
        if not buf:
            start = n
        if code.rstrip().endswith("\\"):
            buf += code.rstrip()[:-1] + " "
        else:
            out.append((start, n, buf + code))
            buf = ""
    if buf:
        out.append((start, len(codes), buf))
    return out


def _substitution(cmd: list[str]) -> bool:
    return any(SUBSTITUTION.search(w) for w in cmd)


def scan_text(text: str, path: str, table: dict[str, str], used: set[str]) -> list[str]:
    split = [split_comment(ln) for ln in text.splitlines()]
    problems: list[str] = []
    for start, end, code in _logical_lines([c for c, _ in split]):
        if "retry" not in code:
            continue
        calls = _calls(_tokens(code))
        own = [split[n - 1][1] for n in range(start, end + 1)]
        above = split[start - 2] if start > 1 else ("", "")
        notes = [c for c in own if c] + ([above[1]] if above[1] and not above[0].strip() else [])
        ex = next((m for m in map(EXEMPT.search, notes) if m), None)
        if ex and not ex.group(1).strip():
            problems.append(f"{path}:{start}: the `# standard S53:` exemption has no reason")
            continue
        if len(MENTION.findall(code)) > len(calls):
            key = f"{path} :: {code.strip()}"
            if key in MENTIONS:
                used.add(key)
            elif not ex:
                problems.append(
                    f"{path}:{start}: retry is named here in a way this test cannot check;"
                    " call it directly (retry.sh or `retry --`, not through a variable, a string,"
                    " a wrapper or a substitution), or add the line to MENTIONS"
                )
        for cmd in calls:
            if not ex and not (cmd and is_read(cmd, table, used) and not _substitution(cmd)):
                shown = " ".join(cmd) or "(nothing: the wrapped command must be on the same line)"
                problems.append(f"{path}:{start}: retry wraps `{shown}`: {NOT_READ}")
    return problems


def scan_files(root: Path, names: list[str], table: dict[str, str]) -> tuple[list[str], set[str]]:
    used: set[str] = set()
    problems: list[str] = []
    for name in names:
        text = (root / name).read_text("utf-8")
        problems += scan_text(text, name, table, used)
    return problems, used


# --- end parser -----------------------------------------------------------------------------
def tracked_files() -> list[str]:
    out = subprocess.run(
        ["git", "ls-files"],  # noqa: S607
        cwd=ROOT,
        capture_output=True,
        text=True,
        check=True,
    ).stdout.splitlines()
    keep = []
    for n in out:
        p = Path(n)
        if "tests" in p.parts or n in DEFINITIONS:
            continue
        in_gh = n.startswith((".github/workflows/", ".github/actions/")) and p.suffix in {
            ".yml",
            ".yaml",
        }
        if p.suffix in {".sh", ".mk"} or p.name == "Makefile" or in_gh:
            keep.append(n)
    return keep


def test_every_retry_wraps_a_read() -> None:
    problems, _ = scan_files(ROOT, tracked_files(), SAFE_TO_REPEAT)
    assert problems == []


def test_every_table_entry_is_used() -> None:
    _, used = scan_files(ROOT, tracked_files(), SAFE_TO_REPEAT)
    assert sorted((set(SAFE_TO_REPEAT) | set(MENTIONS)) - used) == []


# ---- the parser, on inline strings ----
URL = "https://h/x"
READS = [
    "kubectl get pods",
    "kubectl -n x --context y get pods",
    "kubectl get pods -l app=delete",
    "kubectl auth can-i get pods",
    "kubectl rollout status deploy/a",
    "kubectl config view",
    "helm list",
    "helm show values chart",
    "helm --kube-context x status r",
    "helm repo list",
    "tofu plan",
    "tofu fmt -check",
    "tofu state list",
    "docker pull img",
    "docker --config d pull i",
    "docker buildx imagetools inspect img",
    "crane digest img",
    "oras manifest fetch img",
    "skopeo inspect docker://img",
    "cosign verify img",
    "git fetch origin",
    "git -C d fetch",
    "gh pr view 1",
    "gh run list",
    "gh -R o/r run view 1",
    "gh api /x",
    "gh api --paginate /x --jq .a",
    "gh api -X GET /x -H a:b",
    f"curl -fsSL {URL}",
    f"curl -sSfL -o f {URL}",
    f"curl -X HEAD {URL}",
    "env A=b timeout 60 kubectl get nodes",
    "sudo -n kubectl get pods",
    "FOO=a#b kubectl get pods",
    "bash -c 'kubectl get pods'",
    'kubectl get pods -n "$NS"',
    'curl -sSfL -o "$out" "${BASE}/x"',
]
CHANGES = [
    "kubectl apply -f x.yaml",
    "kubectl -n ns delete pod p",
    "kubectl -v 5 apply -f x",
    "kubectl --cache-dir d apply -f x",
    "kubectl rollout restart deploy/a",
    "kubectl rollout --timeout 5 restart d",
    "helm upgrade --install r chart",
    "helm --burst-limit 100 upgrade r c",
    "helm delete r",
    "helm del r",
    "helm un r",
    "tofu apply -auto-approve",
    "terraform -chdir=infra destroy",
    "docker push img:1",
    "docker cp a b",
    "docker buildx build --push -t img .",
    "crane copy a b",
    "skopeo --policy p copy a b",
    "cosign sign img",
    "cosign --timeout 1m sign img",
    "git push origin main",
    "git -C d commit -m x",
    "gh pr create --fill",
    "gh workflow run ci.yml",
    "gh api -X POST /x",
    "gh api /x -f a=b",
    "gh api /x -fa=b",
    "gh api /x -Fk=v",
    f"curl -X DELETE {URL}",
    f"curl -d a=b {URL}",
    f"curl -sd x {URL}",
    f"curl -sXPOST {URL}",
    f"curl -sT f {URL}",
    f"curl --json {{}} {URL}",
    "bash -c 'kubectl apply -f x'",
    "sh -ec 'echo hi; helm install r c'",
    "FOO=a#b kubectl apply -f x",
    "env -i kubectl get pods",
    "helm template r c --post-renderer ./x",
    "helm lint chart",
    "kubectl get $(kubectl delete pod p)",
    "kubectl get `kubectl delete pod p`",
    "kubectl get <(kubectl delete pod p)",
    "bash -c 'kubectl get \"$(kubectl delete pod p)\"'",
    "bash -c 'kubectl get `kubectl delete pod p`'",
    "unknown-tool run",
]


def scan(text: str, table: dict[str, str] | None = None) -> list[str]:
    return scan_text(text, "x.sh", table or {}, set())


@pytest.mark.parametrize("cmd", CHANGES)
def test_a_wrapped_change_or_unknown_is_reported(cmd: str) -> None:
    for text in (f"bash scripts/ci/retry.sh 3 5 60 {cmd}", f"retry --tries 3 -- {cmd}"):
        found = scan(text)
        assert len(found) == 1, (text, found)
        assert found[0].startswith("x.sh:1: retry wraps `"), found


@pytest.mark.parametrize("cmd", READS)
def test_a_wrapped_read_passes(cmd: str) -> None:
    for text in (f"bash scripts/ci/retry.sh 3 5 60 {cmd}", f"retry -- {cmd}"):
        assert scan(text) == [], text


@pytest.mark.parametrize(
    "line",
    [
        "if retry -- kubectl apply -f x; then",
        "FOO=1 retry -- kubectl apply -f x",
        "while ! retry -- kubectl delete pod p; do",
        "x && retry -- kubectl apply -f x",
        "x=$(retry -- kubectl apply -f x)",
        "sudo retry -- kubectl apply -f x",
        "run: retry -- kubectl apply -f x",
        "FOO=1 bash scripts/ci/retry.sh 2 1 9 kubectl apply -f x",
        "if bash scripts/ci/retry.sh 2 1 9 kubectl apply -f x; then",
    ],
)
def test_a_call_is_found_wherever_it_is_a_command_word(line: str) -> None:
    assert len(scan(line)) == 1


def test_continuations() -> None:
    call = "PATH=$PWD/b:$PATH bash scripts/ci/retry.sh 2 10 30 \\\n  kubectl \\\n  apply -f x"
    assert scan(call) == ["x.sh:1: retry wraps `kubectl apply -f x`: not a known read"]
    ok = 'bash "$GITHUB_WORKSPACE/scripts/ci/retry.sh" 2 10 30 kubectl get pods'
    assert scan(f"{ok} && kubectl apply -f x") == []
    assert scan("echo 'retry.sh: usage' # retry.sh kubectl apply") != []  # a mention, unreadable
    assert scan("# bash scripts/ci/retry.sh 1 1 1 kubectl apply -f x") == []
    assert scan("retry() {\n  :\n}") == []


def test_a_wrapped_command_that_is_cut_off_fails() -> None:
    assert len(scan("bash scripts/ci/retry.sh 2 1 9")) == 1
    assert len(scan("retry --")) == 1
    assert len(scan("retry --tries 3")) == 0  # no `--`: not a call of the function


def test_a_path_kept_in_a_variable_fails_and_a_mention_needs_a_table_entry(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    var = 'RETRY=scripts/ci/retry.sh\n"$RETRY" 3 5 60 kubectl apply -f x'
    found = scan(var)
    assert len(found) == 1
    assert found[0].startswith("x.sh:1:")
    assert "call it directly" in found[0]
    mention = "paths: scripts/ci/retry.sh"
    assert len(scan(mention)) == 1
    monkeypatch.setitem(MENTIONS, "x.sh :: paths: scripts/ci/retry.sh", "a path filter")
    used: set[str] = set()
    assert scan_text(mention, "x.sh", {}, used) == []
    assert used == {"x.sh :: paths: scripts/ci/retry.sh"}


def test_an_exemption_needs_a_reason_on_the_call_or_a_comment_line_above() -> None:
    call = "bash scripts/ci/retry.sh 2 1 9 kubectl apply -f x"
    assert scan(f"# standard S53: server-side apply is idempotent\n{call}") == []
    assert scan(f"{call}  # standard S53: server-side apply is idempotent") == []
    assert scan(f"# standard S53:\n{call}") == [
        "x.sh:2: the `# standard S53:` exemption has no reason"
    ]
    assert scan(f"{call} # standard S53:   ") == [
        "x.sh:1: the `# standard S53:` exemption has no reason"
    ]
    assert len(scan(f"# standard S53: why\n\n{call}")) == 1


def test_an_exemption_covers_its_own_call_only() -> None:
    call = "bash scripts/ci/retry.sh 2 1 9 kubectl apply -f x"
    assert scan(f"{call} # standard S53: ok\n{call}") == [
        "x.sh:2: retry wraps `kubectl apply -f x`: not a known read"
    ]
    assert len(scan(f'echo "# standard S53: x"\n{call}')) == 1
    assert len(scan(f"echo '# standard S53: x'\n{call}")) == 1
    assert len(scan("retry -- FOO=a#b kubectl apply -f x")) == 1


def test_an_unknown_command_needs_a_table_entry() -> None:
    call = "bash scripts/ci/retry.sh 2 1 9 pnpm exec playwright install chromium"
    [problem] = scan(call)
    assert problem.startswith("x.sh:1: retry wraps `pnpm exec playwright install chromium`")
    used: set[str] = set()
    table = {"pnpm exec playwright install": "cache download", "bash scripts/x.sh": "unused"}
    assert scan_text(call, "x.sh", table, used) == []
    assert used == {"pnpm exec playwright install"}
    assert scan("retry -- pnpm exec playwright install-deps", table) != []


def test_the_scan_reports_a_mutated_copy(tmp_path: Path) -> None:
    src = (ROOT / "scripts/ci/playwright-deps.sh").read_text("utf-8")
    mutated = src.replace("pnpm exec playwright install-deps chromium", "kubectl apply -f x.yaml")
    assert mutated != src
    (tmp_path / "playwright-deps.sh").write_text(mutated, "utf-8")
    problems, _ = scan_files(tmp_path, ["playwright-deps.sh"], SAFE_TO_REPEAT)
    # The line the replaced call is on, whatever the layout of the script.
    (line,) = (n for n, ln in enumerate(mutated.splitlines(), 1) if "kubectl apply" in ln)
    assert problems == [
        f"playwright-deps.sh:{line}: retry wraps `kubectl apply -f x.yaml`: not a known read"
    ]


@pytest.mark.parametrize(
    "line",
    [
        "bash -c 'retry -- kubectl apply -f x'",
        'x="$(retry -- kubectl apply -f x)"',
        "timeout 60 retry -- kubectl apply -f x",
        "nohup retry -- kubectl apply -f x",
        "xargs retry -- kubectl apply -f x",
        'eval "retry -- kubectl apply -f x"',
        (
            "bash scripts/ci/retry.sh 1 1 1 kubectl get x;"
            ' bash -x "$d/retry.sh" 2 1 1 kubectl apply -f x'
        ),
        "retry -- kubectl get x; retry -- kubectl apply -f x; echo retry -- y",
    ],
)
def test_every_mention_of_a_retry_must_be_a_parsed_call(line: str) -> None:
    found = scan(line)
    assert len(found) >= 1, line
    assert found[0].startswith("x.sh:1:"), found


@pytest.mark.parametrize(
    "line",
    [
        'echo "will retry in 5 s"',
        'log_warn "retry --force"',
        "# retry -- kubectl apply -f x",
        "echo ok  # bash scripts/ci/retry.sh 1 1 1 kubectl apply -f x",
        "retry() {",
    ],
)
def test_a_word_that_is_not_a_retry_call_is_not_reported(line: str) -> None:
    assert scan(line) == []


def test_a_mention_entry_must_match_the_whole_line(monkeypatch: pytest.MonkeyPatch) -> None:
    line = "  paths: scripts/ci/retry.sh   "
    monkeypatch.setitem(MENTIONS, "x.sh :: scripts/ci/retry.sh", "part of a line")
    assert len(scan(line)) == 1
    monkeypatch.setitem(MENTIONS, "x.sh :: paths: scripts/ci/retry.sh", "a path filter")
    assert scan(line) == []
