"""A bounded retry wraps reads only (standard S53).

Retrying a command that changes something (an apply, a push, a delete) can do it twice or hide a
half-finished change. This test finds every call of `scripts/ci/retry.sh` and of the function
`retry [options] -- CMD ...` in the tracked scripts, Makefiles and workflow YAML, and fails when
the wrapped command changes something. A call is exempt only by `# standard S53: <reason>` on its
line or the line above. A wrapped command that is not a known tool (a script, pnpm, a variable)
must be in
SAFE_TO_REPEAT, with the reason repeating it is safe.
"""

from __future__ import annotations

import re
import shlex
import subprocess
from pathlib import Path

import pytest

pytestmark = pytest.mark.tree_wide

OPT_WITH_VALUE = 2
ROOT = Path(__file__).resolve().parents[2]
# Not call sites: the definitions themselves.
DEFINITIONS = {"scripts/ci/retry.sh", "scripts/lib/common.sh"}
# command prefix (whole words) -> why repeating it is safe.
SAFE_TO_REPEAT = {
    "bash scripts/renovate-local.sh validate": "validates the config; writes nothing",
    "bash scripts/renovate-local.sh dry-run": "a Renovate dry run; changes nothing",
    "pnpm exec playwright install": "downloads a browser into the local cache",
    "pnpm exec playwright install-deps": "apt installs packages; a repeat finds them there",
}

SEPARATORS = {";", "&&", "||", "|", "&", "|&", ";;", "(", ")", "<", ">", ">>", ">&", "<&"}
START_WORDS = {"then", "do", "else", "run:", "-", "$(", "exec", "!", "{"}
EXEMPT = re.compile(r"#\s*standard S53:(.*)$")
GLOBAL_VALUE_OPTS = {
    "kubectl": {
        "-n",
        "--namespace",
        "--context",
        "--kubeconfig",
        "-s",
        "--server",
        "--as",
        "--as-group",
        "--cluster",
        "--user",
        "--token",
        "--request-timeout",
    },
    "helm": {
        "-n",
        "--namespace",
        "--kube-context",
        "--kubeconfig",
        "--kube-as-user",
        "--kube-apiserver",
        "--registry-config",
        "--repository-config",
        "--repository-cache",
    },
    "git": {"-C", "-c", "--git-dir", "--work-tree", "--namespace"},
    "gh": {"-R", "--repo", "-H", "--hostname"},
    "docker": {"-H", "--host", "--context", "-c", "-l", "--log-level", "--config"},
}
KUBECTL_CHANGE = {
    "apply", "create", "replace", "patch", "set", "delete", "scale", "autoscale", "annotate",
    "label", "edit", "taint", "drain", "cordon", "uncordon", "cp", "exec", "run", "expose",
}  # fmt: skip
GH_CHANGE = {"create", "edit", "delete", "merge", "upload", "rerun"}
REGISTRY_TOOLS = {
    "crane": {"push", "copy", "cp", "delete", "tag", "append", "mutate"},
    "oras": {"push", "copy", "cp", "delete", "tag", "attach"},
    "skopeo": {"copy", "delete", "sync"},
    "cosign": {"sign", "sign-blob", "attest", "attest-blob", "attach", "copy", "clean"},
}


# --- parser ---------------------------------------------------------------------------------
def _tokens(line: str) -> list[str]:
    lex = shlex.shlex(line, posix=True, punctuation_chars=True)
    lex.whitespace_split = True
    lex.commenters = "#"
    try:
        return list(lex)
    except ValueError:  # an unbalanced quote in a YAML line: fall back to words
        return line.split()


def _simple_commands(tokens: list[str]) -> list[list[str]]:
    out: list[list[str]] = [[]]
    for tok in tokens:
        if tok in SEPARATORS:
            out.append([])
        else:
            out[-1].append(tok)
    return [c for c in out if c]


def _positionals(args: list[str], valopts: set[str]) -> list[str]:
    out: list[str] = []
    skip = False
    for a in args:
        if skip:
            skip = False
        elif a in valopts:
            skip = True
        elif not a.startswith("-"):
            out.append(a)
    return out


def _has(args: list[str], *names: str) -> bool:
    return any(a == n or a.startswith(n + "=") for a in args for n in names)


def _value(args: list[str], short: str, long: str) -> str | None:
    for i, a in enumerate(args):
        if a in (short, long) and i + 1 < len(args):
            return args[i + 1]
        if a.startswith(long + "="):
            return a.split("=", 1)[1]
        if short and a.startswith(short) and not a.startswith("--") and len(a) > OPT_WITH_VALUE:
            return a[2:]
    return None


def _curl(args: list[str]) -> str | None:
    method = _value(args, "-X", "--request")
    if method is not None and method.upper() not in {"GET", "HEAD"}:
        return f"-X {method}"
    if _has(args, "-G", "--get"):
        return None
    for a in args:
        if a in {"-d", "-F", "-T", "--json", "--upload-file", "--form"} or re.match(
            r"--(data|form)", a
        ):
            return a.split("=", 1)[0]
        if re.match(r"-[dFT]\S", a) and not a.startswith("--"):
            return a[:2]
    return None


def _gh(args: list[str]) -> str | None:
    pos = _positionals(args, GLOBAL_VALUE_OPTS["gh"])
    if pos[:1] == ["api"]:
        method = _value(args, "-X", "--method")
        if method is not None:
            return None if method.upper() == "GET" else f"api {method}"
        if _has(args, "-f", "-F", "--field", "--raw-field", "--input"):
            return "api with a body"
        return None
    for i, p in enumerate(pos[1:3], 1):
        if p in GH_CHANGE or (p == "run" and i == 1):
            return p
    return None


def _changing_verb(tool: str, args: list[str]) -> str | None:  # noqa: C901, PLR0911, PLR0912
    pos = _positionals(args, GLOBAL_VALUE_OPTS.get(tool, set()))
    first = pos[0] if pos else ""
    if tool == "kubectl":
        if first == "rollout" and pos[1:2] and pos[1] in {"restart", "undo", "pause", "resume"}:
            return f"rollout {pos[1]}"
        return first if first in KUBECTL_CHANGE else None
    if tool == "helm":
        return first if first in {"install", "upgrade", "uninstall", "rollback", "push"} else None
    if tool in {"tofu", "terraform"}:
        if first in {"apply", "destroy", "import", "taint"}:
            return first
        return (
            f"state {pos[1]}" if first == "state" and pos[1:2] and pos[1] in {"rm", "mv"} else None
        )
    if tool in {"docker", "podman"}:
        sub = pos[1] if first in {"image", "manifest"} and pos[1:2] else ""
        if first in {"push", "tag"}:
            return first
        if first in {"image", "manifest"} and sub in {"push", "tag"}:
            return f"{first} {sub}"
        if first in {"build", "buildx"} and _has(args, "--push"):
            return f"{first} --push"
        if first == "buildx" and pos[1:3] == ["imagetools", "create"]:
            return "buildx imagetools create"
        return None
    if tool in REGISTRY_TOOLS:
        return first if first in REGISTRY_TOOLS[tool] else None
    if tool == "git":
        if first == "tag" and _has(args, "-l", "--list"):
            return None
        return first if first in {"push", "tag", "commit"} else None
    if tool == "gh":
        return _gh(args)
    if tool == "curl":
        return _curl(args)
    return None


KNOWN = {
    "kubectl",
    "helm",
    "tofu",
    "terraform",
    "docker",
    "podman",
    "crane",
    "oras",
    "skopeo",
    "cosign",
    "git",
    "gh",
    "curl",
}


def classify(argv: list[str], table: dict[str, str], used: set[str]) -> str | None:
    """Return a problem text for one simple command, or None when it is a read."""
    argv = list(argv)
    while argv and (
        re.match(r"[A-Za-z_]\w*=", argv[0]) or argv[0] in {"sudo", "env", "command", "exec", "time"}
    ):
        argv.pop(0)
    if not argv:
        return None
    tool = argv[0].rsplit("/", 1)[-1]
    if tool in {"bash", "sh"} and any(re.fullmatch(r"-[A-Za-z]*c[A-Za-z]*", a) for a in argv[1:]):
        idx = next(i for i, a in enumerate(argv[1:], 1) if re.fullmatch(r"-[A-Za-z]*c[A-Za-z]*", a))
        script = argv[idx + 1] if idx + 1 < len(argv) else ""
        for cmd in _simple_commands(_tokens(script)):
            problem = classify(cmd, table, used)
            if problem:
                return problem
        return None
    if tool in KNOWN:
        verb = _changing_verb(tool, argv[1:])
        return f"`{tool} {verb}` changes something" if verb else None
    for key in table:
        words = key.split()
        if argv[: len(words)] == words:
            used.add(key)
            return None
    return f"`{' '.join(argv)}` is not a known tool and not in SAFE_TO_REPEAT"


def _logical_lines(text: str) -> list[tuple[int, str]]:
    out: list[tuple[int, str]] = []
    start, buf = 0, ""
    for n, raw in enumerate(text.splitlines(), 1):
        if not buf:
            start = n
        if raw.rstrip().endswith("\\"):
            buf += raw.rstrip()[:-1] + " "
            continue
        out.append((start, buf + raw))
        buf = ""
    if buf:
        out.append((start, buf))
    return out


def _wrapped(tokens: list[str]) -> list[list[str]]:
    """The commands wrapped by each retry call on one line."""
    found: list[list[str]] = []
    for i, tok in enumerate(tokens):
        if re.search(r"(^|/)retry\.sh$", tok):
            rest = tokens[i + 1 + 3 :]
        elif (
            tok == "retry"
            and (i == 0 or tokens[i - 1] in SEPARATORS | START_WORDS)
            and "--" in tokens[i:]
        ):
            rest = tokens[tokens.index("--", i) + 1 :]
        else:
            continue
        cmd: list[str] = []
        for t in rest:
            if t in SEPARATORS:
                break
            cmd.append(t)
        found.append(cmd)
    return found


def scan_text(text: str, path: str, table: dict[str, str], used: set[str]) -> list[str]:
    lines = text.splitlines()
    problems: list[str] = []
    for lineno, line in _logical_lines(text):
        if line.lstrip().startswith("#"):
            continue
        for cmd in _wrapped(_tokens(line)):
            cmd_ok = bool(cmd)
            problem = classify(cmd, table, used) if cmd else "no command"
            nearby = [lines[lineno - 1], lines[lineno - 2] if lineno > 1 else ""]
            ex = next((m for m in map(EXEMPT.search, nearby) if m), None)
            if ex and not ex.group(1).strip():
                problems.append(f"{path}:{lineno}: the `# standard S53:` exemption has no reason")
            elif problem and not ex:
                problems.append(
                    f"{path}:{lineno}: retry wraps {problem}"
                    if cmd_ok
                    else f"{path}:{lineno}: retry wraps no command"
                )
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


def test_every_safe_to_repeat_entry_is_used() -> None:
    _, used = scan_files(ROOT, tracked_files(), SAFE_TO_REPEAT)
    assert sorted(set(SAFE_TO_REPEAT) - used) == []


# ---- the parser, on inline strings ----
def scan(text: str, table: dict[str, str] | None = None) -> list[str]:
    return scan_text(text, "x.sh", table or {}, set())


@pytest.mark.parametrize(
    "cmd",
    [
        "kubectl apply -f x.yaml",
        "kubectl -n ns delete pod p",
        "kubectl rollout restart deploy/a",
        "kubectl rollout undo deploy/a",
        "helm upgrade --install r chart",
        "helm --namespace n uninstall r",
        "tofu apply -auto-approve",
        "terraform -chdir=infra destroy",
        "tofu state rm a.b",
        "docker push img:1",
        "docker buildx build --push -t img .",
        "podman tag a b",
        "crane copy a b",
        "oras push r f",
        "skopeo copy a b",
        "cosign sign img",
        "cosign attest --predicate p img",
        "git push origin main",
        "git -C d commit -m x",
        "git tag v1",
        "gh pr create --fill",
        "gh release upload v1 f",
        "gh workflow run ci.yml",
        "gh run rerun 1",
        "gh api -X POST /x",
        "gh api /x -f a=b",
        "curl -X DELETE https://h/x",
        "curl -d a=b https://h/x",
        "curl --data-binary @f https://h/x",
        "curl -T f https://h/x",
        "curl --json {} https://h/x",
        "bash -c 'kubectl apply -f x'",
        "sh -ec 'echo hi; helm install r c'",
    ],
)
def test_a_wrapped_change_is_reported(cmd: str) -> None:
    for text in (f"bash scripts/ci/retry.sh 3 5 60 {cmd}", f"retry --tries 3 -- {cmd}"):
        found = scan(text)
        assert len(found) == 1, (text, found)
        assert found[0].startswith("x.sh:1: retry wraps `"), found


@pytest.mark.parametrize(
    "cmd",
    [
        "kubectl get pods -l app=delete",
        "kubectl rollout status deploy/a",
        "kubectl -n apply get cm",
        "helm template r chart",
        "helm -n upgrade list",
        "tofu plan",
        "tofu state list",
        "docker pull img",
        "docker buildx build -t img .",
        "crane digest img",
        "cosign verify img",
        "git fetch origin",
        "git tag -l",
        "gh pr view 1",
        "gh run list",
        "gh api /x",
        "gh api -X GET /x -f a=b",
        "curl -fsSL https://h/x",
        "curl -X HEAD https://h/x",
        "curl -G -d a=b https://h/x",
        "bash -c 'kubectl get pods'",
    ],
)
def test_a_wrapped_read_passes(cmd: str) -> None:
    for text in (f"bash scripts/ci/retry.sh 3 5 60 {cmd}", f"retry -- {cmd}"):
        assert scan(text) == [], text


def test_continuations_options_and_env_prefixes() -> None:
    assert scan(
        "PATH=$PWD/b:$PATH bash scripts/ci/retry.sh 2 10 30 \\\n  kubectl \\\n  apply -f x"
    ) == ["x.sh:1: retry wraps `kubectl apply` changes something"]
    assert (
        scan(
            'bash "$GITHUB_WORKSPACE/scripts/ci/retry.sh" 2 10 30 kubectl get pods'
            " && kubectl apply -f x"
        )
        == []
    )
    assert scan("retry --attempts 3 --delay 5 -- kubectl delete pod p") != []
    assert scan("echo 'retry.sh: usage' # retry.sh kubectl apply") == []
    assert scan("# bash scripts/ci/retry.sh 1 1 1 kubectl apply -f x") == []
    assert scan("retry() {\n  :\n}") == []


def test_an_exemption_needs_a_reason_on_the_line_or_the_line_above() -> None:
    call = "bash scripts/ci/retry.sh 2 1 9 kubectl apply -f x"
    assert scan(f"# standard S53: server-side apply is idempotent\n{call}") == []
    assert scan(f"{call}  # standard S53: server-side apply is idempotent") == []
    assert scan(f"# standard S53:\n{call}") == [
        "x.sh:2: the `# standard S53:` exemption has no reason"
    ]
    assert scan(f"{call} # standard S53:   ") == [
        "x.sh:1: the `# standard S53:` exemption has no reason"
    ]
    assert scan(f"# standard S53: why\n\n{call}") != []


def test_an_unknown_command_needs_a_table_entry() -> None:
    call = "bash scripts/ci/retry.sh 2 1 9 pnpm exec playwright install chromium"
    [problem] = scan(call)
    assert problem.endswith("is not a known tool and not in SAFE_TO_REPEAT")
    assert problem.startswith("x.sh:1: retry wraps `pnpm exec playwright install chromium`")
    used: set[str] = set()
    table = {"pnpm exec playwright install": "cache download", "bash scripts/x.sh": "unused"}
    assert scan_text(call, "x.sh", table, used) == []
    assert used == {"pnpm exec playwright install"}
    assert (
        scan("retry -- pnpm exec playwright install-deps", {"pnpm exec playwright install": "x"})
        != []
    )
    assert scan("retry --") == ["x.sh:1: retry wraps no command"]


def test_the_scan_reports_a_mutated_copy(tmp_path: Path) -> None:
    src = (ROOT / "scripts/ci/playwright-deps.sh").read_text("utf-8")
    mutated = src.replace("pnpm exec playwright install-deps chromium", "kubectl apply -f x.yaml")
    assert mutated != src
    (tmp_path / "playwright-deps.sh").write_text(mutated, "utf-8")
    problems, _ = scan_files(tmp_path, ["playwright-deps.sh"], SAFE_TO_REPEAT)
    assert problems == ["playwright-deps.sh:32: retry wraps `kubectl apply` changes something"]
