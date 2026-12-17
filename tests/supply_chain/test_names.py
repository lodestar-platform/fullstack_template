"""The names check: tracked names against NAMING.md. Report-only until BLOCKING is True.

Every rule cites its NAMING.md section (N<section>.<n>). A violation is `RULE subject: why`, where
the subject is a path or `path:name`. tools/naming-exceptions.txt holds `RULE glob  # reason`
lines. A rule may be a glob (`N*`); an exception whose reason starts with "frozen" is never stale (a
frozen file may be clean today). While BLOCKING is False the test collects every violation, prints
them as one warning, and passes.

Adoption-safe: it reads names and shell function definitions, never the placeholder, and it skips a
tracked path that adoption moved away.
"""

from __future__ import annotations

import fnmatch
import re
import subprocess
import sys
import warnings
from pathlib import Path

import pytest

pytestmark = pytest.mark.tree_wide

ROOT = Path(__file__).resolve().parent.parent.parent
FIELDS = 2  # RULE and subject-glob
EXCEPTIONS = "tools/naming-exceptions.txt"
BLOCKING = False  # the last step of the naming work sets it True

KEBAB = re.compile(r"^[a-z0-9]+(-[a-z0-9]+)*$")
SNAKE = re.compile(r"^_?[a-z][a-z0-9_]*$")
PY_MODULE = re.compile(r"^_?[a-z0-9][a-z0-9_]*$")  # a migration is <NNNN>_<verb>_<object> (N14.5)
# Root files that GitHub or agents look for are UPPERCASE (N2.5); README.md is one anywhere.
UPPER_ROOT = {
    "AGENTS.md", "CHANGELOG.md", "CLAUDE.md", "CODE_OF_CONDUCT.md", "CODEOWNERS", "CONTRIBUTING.md",
    "CONVENTIONS.md", "LICENSE", "Makefile", "NAMING.md", "README.md", "SECURITY.md", "SUPPORT.md",
}  # fmt: skip
UPPER_ANYWHERE = {"README.md"}
# The tools own the names under these trees (Next.js, Astro).
OWN_RULES = ("frontend/", "docs-site/")
CHECKED = {"sh", "bats", "py", "yml", "yaml", "md", "json", "toml", "tpl", "txt"}
# Kebab-case words of two letters or more that stand for a longer word (N1, "Abbreviations").
ABBREVIATIONS = {"cov", "rep", "py", "cfg", "ns", "kc", "kcfg", "tc"}
# N3.3: a prefix a tool reserves (KUBE means kubectl's KUBE_ and KUBECTL_, not KUBESCAPE_).
RESERVED = (
    "ACTIONS_", "AWS_", "BATS_", "CLOUDSDK_", "DOCKER_", "GH_", "GIT_", "GITHUB_", "GOOGLE_",
    "HELM_", "KUBE_", "KUBECONFIG", "KUBECTL_", "LC_", "MISE_", "NPM_CONFIG_", "OS_", "OTEL_",
    "RUNNER_", "TF_", "UV_", "XDG_",
)  # fmt: skip
# Names the tools set and we only read (GitHub owns GITHUB_; the runner and cluster set the rest).
UPSTREAM = (
    "GITHUB_",
    "RUNNER_TEMP",
    "XDG_STATE_HOME",
    "KUBECONFIG",
    "KUBERNETES_SERVICE_HOST",
    "HELM_KUBE",
)
DURATION = re.compile(r"(^|_)(TIMEOUT|INTERVAL|DELAY|WAIT|DEADLINE|PERIOD)$")
SWITCH = re.compile(r"(^|_)(ENABLE|DISABLE)(_|$)|_ON$")
BAD_ENV_WORD = re.compile(r"(^|_)(ENV_NAME|STAGE|LAPTOP)(_|$)")
SUITES = ("unit", "integration", "e2e", "contract", "live")
# N5.3: the core library stays flat.
CORE_LIBRARIES = {"scripts/_lib.sh"}
MAKE_TARGET = re.compile(r"^([A-Za-z0-9_.%\- ]+?)\s*:(?!=)(?!:?\s*=)")
MAKE_VAR = re.compile(r"^([A-Za-z_][A-Za-z0-9_]*)\s*(?:\?|:|::)?=")
ENV_DEFAULT = re.compile(r"\$\{([A-Z][A-Z0-9_]*):[-=?]")
FUNCTION = re.compile(r"^\s*(?:function\s+)?([A-Za-z_][\w:.-]*)\s*\(\)\s*\{?")
AREA_LINE = re.compile(r"^Area words:\s*(.+)$", re.MULTILINE)


def tracked(root: Path) -> list[str]:
    run = subprocess.run(
        ["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard"],  # noqa: S607
        cwd=root, capture_output=True, check=True,
    )  # fmt: skip
    names = (raw.decode() for raw in run.stdout.split(b"\0") if raw)
    return sorted(n for n in names if (root / n).is_file())


def area_words(root: Path) -> set[str]:
    match = AREA_LINE.search((root / "NAMING.md").read_text(encoding="utf-8"))
    return {w.strip() for w in match.group(1).split(",")} if match else set()


def read(root: Path, rel: str) -> list[str]:
    try:
        return (root / rel).read_text(encoding="utf-8").splitlines()
    except UnicodeDecodeError:
        return []


def file_violations(  # noqa: C901, PLR0911, PLR0912  one rule per branch
    rel: str, python_dirs: set[str]
) -> list[tuple[str, str, str]]:
    out: list[tuple[str, str, str]] = []
    parts = rel.split("/")
    name = parts[-1]
    ext = name.rsplit(".", 1)[-1] if "." in name else ""
    if rel.startswith(OWN_RULES):
        return out
    for i, d in enumerate(parts[:-1]):  # N2.3, once per directory
        here = "/".join(parts[: i + 1])
        if (
            d.startswith((".", "["))
            or (d.startswith("__") and d.endswith("__"))
            or here in python_dirs
        ):
            continue
        if not KEBAB.match(d):
            out.append(("N2.3", here, "a directory is one lowercase word, else kebab-case"))
            break
    if ext not in CHECKED and name not in UPPER_ROOT and not name.startswith("Dockerfile"):
        return out
    if (
        name in UPPER_ANYWHERE
        or (len(parts) == 1 and name in UPPER_ROOT)
        or name.startswith("Dockerfile")
    ):
        return out
    if name == "__init__.py" or (ext == "tpl" and name.startswith("_")):
        return out
    if ext == "py":  # N2.4 snake_case; a leading _ marks a private module (N13.1)
        if not PY_MODULE.match(name[:-3]):
            out.append(("N2.4", rel, "a Python file is snake_case"))
        return out
    if name.startswith("_") and ext == "sh" and "/lib/" not in rel:  # N2.9
        out.append(("N2.9", rel, "a sourced library lives in a lib/ folder, not under a leading _"))
    elif name.startswith("_"):  # N2.10
        out.append(("N2.10", rel, "a leading _ only where the tool gives it meaning"))
    stem = name.lstrip("_.")  # a leading dot is the tool's (.pre-commit-config.yaml)
    if ext == "yaml" and re.fullmatch(r"[a-z0-9_]+_test\.yaml", stem):  # N11.1 helm-unittest
        return out
    if not all(KEBAB.match(seg) for seg in stem.split(".")):
        rule = "N2.5" if ext == "md" else "N2.4"
        out.append(
            (rule, rel, "a file name is lowercase kebab-case (UPPERCASE only for the root files)")
        )
    if ext == "md" and re.match(r"^\d+-", name) and not re.match(r"^\d{4}-", name):  # N2.6
        out.append(("N2.6", rel, "a sequenced doc carries 4 digits"))
    if ext == "bats" and stem.startswith("devsec-"):  # N11.1: <area>.bats
        out.append(
            ("N11.1", rel, "a bats file is named by its subject, without a repository prefix")
        )
    return out


def runner_pattern_violations(rel: str, text: str) -> list[tuple[str, str, str]]:
    """N11.1: the runner's patterns (a function of the file's name and content)."""
    out: list[tuple[str, str, str]] = []
    is_test_module = rel.startswith("tests/") and rel.endswith(".py")
    named_wrong = not Path(rel).name.startswith("test_")
    if is_test_module and named_wrong and re.search(r"^def test_", text, re.MULTILINE):
        out.append(("N11.1", rel, "a pytest module is named test_*.py"))
    return out


def make_violations(rel: str, lines: list[str], areas: set[str]) -> list[tuple[str, str, str]]:
    out: list[tuple[str, str, str]] = []
    for line in lines:
        if line.startswith((" ", "\t", "#", ".")) or "=" in line.split(":", 1)[0]:
            continue
        found = MAKE_TARGET.match(line)
        if not found:
            continue
        for target in found.group(1).split():
            if "%" in target and not target.endswith("-%"):
                continue
            name = target.removesuffix("%")
            if not KEBAB.match(name.rstrip("-")) or (name.endswith("-") and "%" not in target):
                out.append(
                    ("N4.1", f"{rel}:{target}", "a target is kebab-case, with no trailing hyphen")
                )
                continue
            first = name.split("-")[0]
            if "-" in name and first not in areas:
                out.append(("N4.1", f"{rel}:{target}", f"{first} is not an area word (NAMING.md)"))
            if (
                name.split("-")[0] == "test"
                and name.split("-")[1:2]
                and name.split("-")[1] in SUITES
            ):
                out.append(("N4.3", f"{rel}:{target}", "a suite's target is <suite>-test"))
            out += [
                ("N1", f"{rel}:{target}", f"spell out {tok}")
                for tok in name.split("-")
                if tok in ABBREVIATIONS
            ]
    return out


def env_violations(rel: str, names: set[str]) -> list[tuple[str, str, str]]:
    out: list[tuple[str, str, str]] = []
    for name in sorted(names):
        subject = f"{rel}:{name}"
        if name.startswith(RESERVED) and not name.startswith(UPSTREAM):
            out.append(("N3.3", subject, "a prefix a tool reserves"))
        if DURATION.search(name):
            out.append(("N3.8", subject, "a duration names its unit (_SECONDS)"))
        if SWITCH.search(name):
            out.append(
                ("N3.6", subject, "a switch is <FEATURE>_ENABLED, never ENABLE_ or DISABLE_")
            )
        if BAD_ENV_WORD.search(name):
            out.append(("N1", subject, "the glossary word is env, production, local"))
        out += [
            ("N1", subject, f"spell out {tok}")
            for tok in name.lower().split("_")
            if tok in ABBREVIATIONS
        ]
    return out


def library_stem(rel: str) -> str | None:
    name = Path(rel).name
    if rel in CORE_LIBRARIES or not name.endswith(".sh"):
        return None
    stem = name[:-3]
    if stem.startswith("_") or stem.endswith("-lib") or "/lib/" in rel:
        return stem.lstrip("_").replace("-", "_")
    return None


def shell_violations(rel: str, lines: list[str]) -> list[tuple[str, str, str]]:
    out: list[tuple[str, str, str]] = []
    lib = library_stem(rel)
    for line in lines:
        found = FUNCTION.match(line)
        if not found:
            continue
        fn = found.group(1)
        if "::" in fn:
            ok = bool(re.fullmatch(r"_?[a-z][a-z0-9_]*::[a-z][a-z0-9_]*", fn))
        else:
            ok = bool(SNAKE.match(fn)) and lib is None
        if not ok and "::" not in fn and not SNAKE.match(fn):
            out.append(("N5.2", f"{rel}:{fn}", "a function is snake_case"))
        elif not ok and lib is not None:
            out.append(("N5.3", f"{rel}:{fn}", f"a library function is {lib}::<verb>"))
        elif "::" in fn and not ok:
            out.append(("N5.3", f"{rel}:{fn}", "a library function is <library>::<verb>"))
    return out


def find_violations(root: Path, files: list[str] | None = None) -> list[tuple[str, str, str]]:
    files = tracked(root) if files is None else files
    areas = area_words(root) if (root / "NAMING.md").is_file() else set()
    python_dirs = {
        "/".join(Path(f).parts[:i])
        for f in files
        if f.endswith("__init__.py")
        for i in range(1, len(Path(f).parts))
    }
    out: list[tuple[str, str, str]] = []
    for rel in files:
        out += file_violations(rel, python_dirs)
        if rel.startswith(OWN_RULES) or (
            Path(rel).suffix not in {".sh", ".bats", ".py"} and rel != "Makefile"
        ):
            continue
        lines = read(root, rel)
        out += runner_pattern_violations(rel, "\n".join(lines))
        if rel == "Makefile":
            out += make_violations(rel, lines, areas)
            names = {
                m.group(1) for ln in lines if (m := MAKE_VAR.match(ln)) and m.group(1).isupper()
            }
            names |= {n for ln in lines for n in ENV_DEFAULT.findall(ln)}
            out += env_violations(rel, names)
            out += [
                ("N3.1", f"{rel}:{m.group(1)}", "a make variable is UPPER_SNAKE")
                for ln in lines
                if (m := MAKE_VAR.match(ln))
                and not m.group(1).isupper()
                and "_" not in m.group(1)[:1]
            ]
        elif rel.endswith((".sh", ".bats")):
            out += env_violations(rel, {n for ln in lines for n in ENV_DEFAULT.findall(ln)})
            out += shell_violations(rel, lines)
    return sorted(set(out))


def load_exceptions(root: Path) -> list[tuple[str, str, str]]:
    path = root / EXCEPTIONS
    if not path.is_file():
        return []
    out: list[tuple[str, str, str]] = []
    for line in path.read_text(encoding="utf-8").splitlines():
        if not line.strip() or line.startswith("#"):
            continue
        head, _, reason = line.partition("#")
        fields = head.split()
        if len(fields) != FIELDS or not reason.strip():
            out.append(("exceptions", line, "a line is `RULE subject-glob  # reason`"))
            continue
        out.append((fields[0], fields[1], reason.strip()))
    return out


def check(root: Path, files: list[str] | None = None) -> list[str]:
    """The violations that no exception covers, plus the exceptions that match nothing."""
    exceptions = load_exceptions(root)
    used: set[int] = set()
    left: list[tuple[str, str, str]] = []
    for rule, subject, why in find_violations(root, files):
        hits = [
            i
            for i, (r, g, _) in enumerate(exceptions)
            if fnmatch.fnmatchcase(rule, r) and fnmatch.fnmatchcase(subject, g)
        ]
        used.update(hits)
        if not hits:
            left.append((rule, subject, why))
    stale = [
        ("exceptions", f"{r} {g}", "matches nothing: remove it")
        for i, (r, g, _) in enumerate(exceptions)
        if r != "exceptions" and i not in used and not exceptions[i][2].startswith("frozen")
    ]
    malformed = [(r, s, w) for r, s, w in exceptions if r == "exceptions"]
    return [f"{r} {s}: {w}" for r, s, w in sorted(left + stale + malformed)]


def enforce(violations: list[str]) -> None:
    """Report them, and fail only while BLOCKING."""
    if not violations:
        return
    text = f"names: {len(violations)} violations (NAMING.md)\n" + "\n".join(violations)
    if BLOCKING:
        pytest.fail(text, pytrace=False)
    warnings.warn(text, UserWarning, stacklevel=2)


def test_names_follow_naming_md() -> None:
    enforce(check(ROOT))


# ----- the check itself, on a small fixture tree -----


def fixture_tree(tmp_path: Path) -> Path:
    files = {
        "NAMING.md": "Area words: db, test\n",
        "README.md": "x\n",
        "scripts/good-script.sh": "#!/bin/sh\nrun_it() { :; }\n",
        "scripts/Bad_Script.sh": "#!/bin/sh\nrunIt() { :; }\nx=${HELM_TIMEOUT:-1}\n",
        "scripts/_lib.sh": "die() { :; }\n",
        "tools/naming-exceptions.txt": "N2.4 scripts/Bad_Script.sh  # an upstream name\n",
    }
    for rel, text in files.items():
        (tmp_path / rel).parent.mkdir(parents=True, exist_ok=True)
        (tmp_path / rel).write_text(text, encoding="utf-8")
    return tmp_path


def fixture_files(root: Path) -> list[str]:
    return sorted(p.relative_to(root).as_posix() for p in root.rglob("*") if p.is_file())


def test_the_fixture_violations_are_found_and_an_exception_removes_one(tmp_path: Path) -> None:
    root = fixture_tree(tmp_path)
    found = check(root, fixture_files(root))
    assert "N5.2 scripts/Bad_Script.sh:runIt: a function is snake_case" in found
    assert any(v.startswith("N3.3 scripts/Bad_Script.sh:HELM_TIMEOUT") for v in found)
    assert any(v.startswith("N3.8 scripts/Bad_Script.sh:HELM_TIMEOUT") for v in found)
    assert not any(v.startswith("N2.4 scripts/Bad_Script.sh") for v in found)  # the exception
    assert not any("good-script" in v or "_lib.sh:die" in v for v in found)


def test_a_stale_exception_is_reported(tmp_path: Path) -> None:
    root = fixture_tree(tmp_path)
    (root / EXCEPTIONS).write_text("N2.4 nothing/*  # gone\n", encoding="utf-8")
    assert "exceptions N2.4 nothing/*: matches nothing: remove it" in check(
        root, fixture_files(root)
    )


def test_report_only_warns_and_passes(tmp_path: Path) -> None:
    root = fixture_tree(tmp_path)
    with pytest.warns(UserWarning, match="names: .* violations"):
        enforce(check(root, fixture_files(root)))


def test_flipping_blocking_makes_the_same_violations_fail(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    root = fixture_tree(tmp_path)
    violations = check(root, fixture_files(root))
    monkeypatch.setattr(sys.modules[__name__], "BLOCKING", True)
    with pytest.raises(pytest.fail.Exception, match="runIt"):
        enforce(violations)
    enforce([])  # nothing to report: still passes
