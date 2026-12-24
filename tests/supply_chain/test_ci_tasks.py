"""The task interface (make ci-*, scripts/ci/tasks.sh): the targets run what today's CI jobs run,
compared by test ID, and write only below .ci-artifacts/ and into ignored folders."""

from __future__ import annotations

import json
import os
import re
import shlex
import shutil
import subprocess
from functools import cache
from pathlib import Path

import pytest

from tests.supply_chain._workflows import workflow

ROOT = Path(__file__).resolve().parent.parent.parent
TARGETS = (
    "ci-setup",
    "ci-lint",
    "ci-test-unit",
    "ci-test-integration",
    "ci-test-e2e",
    "ci-docs",
)
FRONTENDS = tuple(sorted(p.parent.name for p in ROOT.glob("frontend-*/package.json")))
# The workflows that test the project's own code, and the target that stands for each job.
JOBS = {
    "reusable-backend.yml": {
        "unit": "ci-test-unit",
        "integration": "ci-test-integration",
        "e2e": "ci-test-e2e",
    },
    "reusable-frontend.yml": {
        "unit": "ci-test-unit",
        "integration": "ci-test-unit",
        "a11y": "ci-test-e2e",
        "openapi-drift": "ci-test-unit",
    },
    "reusable-frontend-astro.yml": {"checks": "ci-test-unit", "e2e": "ci-test-e2e"},
    "reusable-live.yml": {"live": "ci-test-e2e", "live-astro": "ci-test-e2e"},
    "reusable-docs-site.yml": {"build": "ci-docs", "guards": "ci-docs"},
}
TEST_COMMAND = re.compile(
    r"\bmake [a-z0-9-]*test\b|\bpnpm (run )?test\b|\bpytest\b|\bvitest\b|\bplaywright test\b"
)
# A command is (runner, folder, arguments).
Command = tuple[str, str, tuple[str, ...]]

STUB = """#!/usr/bin/env bash
here="${PWD#"$TASKS_ROOT"}"
printf '%s|%s|%s|%s|%s\\n' "${0##*/}" "${here#/}" "$*" "${TEST_DATABASE_URL:-}" \\
  "${E2E_TARGET_URL:-}" >>"$TASKS_LOG"
[[ -z "${TASKS_FAIL:-}" || "${0##*/} $*" != *"$TASKS_FAIL"* ]] || exit 1
report() { mkdir -p "$(dirname "$1")" && : >"$1"; }
case "${0##*/} $*" in
  "make unit-test") report test-results/junit-unit.xml; : >coverage.xml ;;
  "make e2e-test") report test-results/junit-e2e.xml ;;
  "make contract-test") report test-results/junit-contract.xml ;;
  "pnpm run test:unit"*) [[ "$here" != *nextjs ]] || report test-results/junit.xml ;;
  "pnpm run test:coverage") report test-results/junit-coverage.xml; report coverage/lcov.info ;;
  "pnpm run build") report dist/index.html ;;
esac
"""


def fake_tree(root: Path) -> Path:
    """A repository holding the task script and stand-ins for every tool it starts."""
    for part in ("scripts/lib", "scripts/ci/tasks.sh", "project.yaml", ".gitignore", "Makefile"):
        (root / part).parent.mkdir(parents=True, exist_ok=True)
        if (ROOT / part).is_dir():
            shutil.copytree(ROOT / part, root / part)
        else:
            shutil.copy2(ROOT / part, root / part)
    for folder in (*FRONTENDS, "docs-site"):
        (root / folder).mkdir()
        for name in ("package.json", ".gitignore"):
            if (ROOT / folder / name).is_file():
                shutil.copy(ROOT / folder / name, root / folder / name)
    for dockerfile in ROOT.glob("Dockerfile*"):
        (root / dockerfile.name).write_text("FROM scratch\n", "utf-8")
    stubs = [f".tools/bin/{n}" for n in ("uv", "pnpm", "node", "squawk")]
    stubs += [f".venv/bin/{n}" for n in ("make", "python")] + ["scripts/tools.sh"]
    stubs.append("scripts/ci/squawk.sh")
    for stub in stubs:
        (root / stub).parent.mkdir(parents=True, exist_ok=True)
        (root / stub).write_text(STUB, "utf-8")
        (root / stub).chmod(0o755)
    git = ["git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "core.hooksPath=/dev/null"]
    for args in (["init", "-q"], ["add", "."], ["commit", "-qm", "x"]):
        subprocess.run([*git, *args], cwd=root, check=True)
    return root


def run(root: Path, task: str, **extra: str) -> tuple[subprocess.CompletedProcess[str], list[str]]:
    log = root.parent / "calls"
    log.write_text("", "utf-8")
    drop = ("MAKE", "MFLAGS", "CI", "GITHUB_", "TEST_DATABASE_URL", "PUBLIC_", "E2E_", "FRONTEND_")
    env = {k: v for k, v in os.environ.items() if not k.startswith(drop)}
    env |= {"TASKS_ROOT": str(root), "TASKS_LOG": str(log), "NO_COLOR": "1", "LIB_TS": "0"}
    env |= {"HOME": str(root.parent), **extra}
    done = subprocess.run(
        ["bash", "scripts/ci/tasks.sh", task],  # noqa: S607
        cwd=root,
        env=env,
        capture_output=True,
        text=True,
        check=False,
        timeout=60,
    )
    return done, log.read_text("utf-8").splitlines()


@pytest.fixture
def tree(tmp_path: Path) -> Path:
    root = tmp_path / "tree"
    root.mkdir()
    return fake_tree(root)


PG = "postgresql+asyncpg://u:hidden-word@127.0.0.1:5432/x"
E2E = {"PUBLIC_PORT": "3000"}


def test_each_target_exists_and_is_in_make_help() -> None:
    env = {k: v for k, v in os.environ.items() if not k.startswith(("MAKE", "MFLAGS"))}
    helped = subprocess.run(
        ["make", "-s", "help"],  # noqa: S607
        cwd=ROOT,
        env=env,
        capture_output=True,
        text=True,
        check=True,
    ).stdout
    for target in TARGETS:
        done = subprocess.run(
            ["make", "-s", "-n", target],  # noqa: S607
            cwd=ROOT,
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )
        assert done.returncode == 0, done.stderr
        assert f"scripts/ci/tasks.sh {target.removeprefix('ci-')}" in done.stdout
        assert any(line.split()[:1] == [target] for line in helped.splitlines()), target


@pytest.mark.parametrize("target", TARGETS)
def test_a_target_leaves_the_tree_clean(tree: Path, target: str) -> None:
    extra = E2E if target == "ci-test-e2e" else {"TEST_DATABASE_URL": PG}
    done, calls = run(tree, target.removeprefix("ci-"), **extra)
    assert done.returncode == 0, done.stdout + done.stderr
    assert calls
    status = subprocess.run(
        ["git", "status", "--porcelain"],  # noqa: S607
        cwd=tree,
        capture_output=True,
        text=True,
        check=True,
    ).stdout
    assert status == "", status
    assert "hidden-word" not in done.stdout + done.stderr


def test_the_reports_land_below_ci_artifacts(tree: Path) -> None:
    for task in ("test-unit", "docs"):
        assert run(tree, task)[0].returncode == 0
    found = {
        str(p.relative_to(tree / ".ci-artifacts"))
        for p in (tree / ".ci-artifacts").rglob("*")
        if p.is_file()
    }
    assert {"junit/unit.xml", "coverage/backend.xml", "docs/index.html"} <= found
    if "frontend-nextjs" in FRONTENDS:
        assert {"junit/frontend-nextjs-unit.xml", "coverage/frontend-nextjs/lcov.info"} <= found


def test_a_failing_part_fails_the_target_and_the_other_parts_still_run(tree: Path) -> None:
    done, calls = run(tree, "lint", TASKS_FAIL="ruff-lint")
    assert done.returncode == 1, done.stderr
    assert any(c.startswith("make||mypy-check") for c in calls)
    for folder in FRONTENDS:
        assert any(c.startswith(f"pnpm|{folder}|run typecheck") for c in calls)
    assert "failed: ruff lint" in done.stderr
    for part in ("ruff format", "ruff lint", "mypy", "env docs", "squawk"):
        assert part in done.stdout


def test_setup_installs_from_the_lockfiles_only(tree: Path) -> None:
    done, calls = run(tree, "setup")
    assert done.returncode == 0, done.stderr
    assert any(c.startswith("uv||lock --check") for c in calls)
    assert any(c.startswith("uv||sync --locked") for c in calls)
    installs = [c for c in calls if c.startswith("pnpm|")]
    assert installs
    assert all("|install --frozen-lockfile|" in c for c in installs)


def test_without_postgresql_the_half_is_named_as_left_out(tree: Path) -> None:
    done, calls = run(tree, "test-integration")
    assert done.returncode == 0, done.stderr
    assert "left out" in done.stdout
    assert [c for c in calls if c.startswith("make|")] == [
        "make||integration-test INTEGRATION_JUNIT=.ci-artifacts/junit/integration-sqlite.xml||"
    ]


@pytest.mark.parametrize(
    "extra", [{"CI": "true"}, {"TEST_DATABASE_URL": "sqlite+aiosqlite:///x.db"}], ids=["ci", "url"]
)
def test_integration_refuses_a_missing_or_wrong_database_in_ci(
    tree: Path, extra: dict[str, str]
) -> None:
    done, calls = run(tree, "test-integration", **extra)
    assert done.returncode == 2  # noqa: PLR2004
    assert "TEST_DATABASE_URL" in done.stderr
    assert calls == []


@pytest.mark.parametrize(
    "extra", [{}, {"PUBLIC_PORT": "80", "PUBLIC_HOST": "example.test"}], ids=["none", "remote"]
)
def test_e2e_without_a_usable_address_stops_before_any_test(
    tree: Path, extra: dict[str, str]
) -> None:
    done, calls = run(tree, "test-e2e", **extra)
    assert done.returncode == 2  # noqa: PLR2004
    assert "PUBLIC_" in done.stderr
    assert calls == []


def test_docs_without_a_listed_site_says_why(tree: Path) -> None:
    shutil.rmtree(tree / "docs-site")
    (tree / "project.yaml").write_text("name: acme\n", "utf-8")
    done, calls = run(tree, "docs")
    assert (done.returncode, calls) == (0, []), done.stderr
    assert "no docs site" in done.stdout


# -- the same tests as the jobs, by test ID ------------------------------------------------------


def ci_commands(target: str) -> list[Command]:
    """The test commands of the jobs *target* stands for; a new job or an unread command fails."""
    found: list[Command] = []
    for name, jobs in JOBS.items():
        if not (ROOT / ".github/workflows" / name).is_file():
            continue
        for job, config in workflow(name)["jobs"].items():
            for step in config.get("steps", []):
                text = str(step.get("run", "")).replace("\\\n", " ")
                for line in text.splitlines():
                    # --list runs nothing: it only discovers.
                    if line.lstrip().startswith("#") or "--list" in line:
                        continue
                    if not TEST_COMMAND.search(line):
                        continue
                    assert job in jobs, f"{name}: job {job} runs tests and no target stands for it"
                    if jobs[job] == target:
                        folder = step.get("working-directory", "")
                        found.append(parse(line, folder))
    return found


def parse(line: str, folder: str) -> Command:
    words = [w for w in shlex.split(line) if not re.fullmatch(r"[A-Za-z_]\w*=.*", w)]
    if words[0] == "make":
        return ("make", "", (words[1],))
    if words[0] == "pnpm":
        return ("pnpm", folder, tuple(words[2 if words[1] == "run" else 1 :]))
    assert words[0].endswith("python"), f"a test command this check cannot read: {line}"
    return ("pytest", "", tuple(w for w in words[words.index("pytest") + 1 :]))


def target_commands(root: Path, target: str) -> list[Command]:
    runs = [{"TEST_DATABASE_URL": PG}]
    if target == "ci-test-e2e":
        runs = [E2E | {"FRONTEND_KIND": k} for k in ("nextjs", "astro")]
    found: list[Command] = []
    for extra in runs:
        done, calls = run(root, target.removeprefix("ci-"), **extra)
        assert done.returncode == 0, done.stdout + done.stderr
        for call in calls:
            tool, folder, args, *_ = call.split("|")
            words = tuple(args.split())
            if tool == "make" and words[0].endswith("test"):
                found.append(("make", "", (words[0],)))
            elif tool == "pnpm" and words[-1] != "build" and words[0] != "install":
                found.append(("pnpm", folder, words[1 if words[0] == "run" else 0 :]))
            elif tool == "python" and words[:2] == ("-m", "pytest"):
                found.append(("pytest", "", words[2:]))
    return found


def listing(command: Command) -> tuple[str, str, tuple[str, ...]]:
    """(kind, folder, arguments) of the command that only lists what *command* would run."""
    runner, folder, args = command
    if runner == "make":
        env = {k: v for k, v in os.environ.items() if not k.startswith(("MAKE", "MFLAGS"))}
        out = subprocess.run(
            ["make", "-s", "-n", args[0]],  # noqa: S607
            cwd=ROOT,
            env=env,
            capture_output=True,
            text=True,
            check=True,
        ).stdout
        (line,) = [ln for ln in out.splitlines() if " -m pytest" in ln]
        words = shlex.split(line.split(" -m pytest", 1)[1])
        return ("pytest", "", tuple(w for w in words if not w.startswith(("--cov", "--junitxml"))))
    if runner == "pytest":
        return command
    package = json.loads((ROOT / folder / "package.json").read_text("utf-8"))
    script = shlex.split(package["scripts"][args[0]]) if args[0] in package["scripts"] else []
    words = [w for w in script if not re.fullmatch(r"[A-Za-z_]\w*=.*", w)] + list(args[1:])
    words = words or list(args)
    specs = tuple(w for w in words if w.endswith(".ts") and not w.startswith("-") and "/" in w)
    if words[0] == "vitest":
        at = words.index("--config") if "--config" in words else None
        config = () if at is None else ("--config", words[at + 1])
        return ("vitest", folder, config)
    if words[0] == "playwright":
        return ("playwright", folder, tuple(s for s in specs if s.startswith("e2e/")))
    assert words[0] == "node", f"{folder}: a test script this check cannot read: {words}"
    return ("node", folder, tuple(words[1:]))


@cache
def listed_ids(kind: str, folder: str, args: tuple[str, ...]) -> frozenset[str]:
    env = dict(os.environ)
    env["PATH"] = f"{ROOT / '.tools/bin'}{os.pathsep}{env['PATH']}"
    for name in ("E2E_TARGET_URL", "E2E_START_SERVER"):
        env.pop(name, None)
    if kind == "pytest":
        words = [w for w in args if w != "-v"]
        argv = [str(ROOT / ".venv/bin/python"), "-m", "pytest", *words]
        argv += ["--collect-only", "--verbosity=-1", "-p", "no:cacheprovider"]
    elif kind == "vitest":
        argv = ["node_modules/.bin/vitest", "list", *args]
    elif kind == "node" or folder == "docs-site":
        # node --test FOLDER, and the docs scan (it lists built pages): their files are their IDs.
        places = [ROOT / folder / a for a in args] or [ROOT / folder / "e2e"]
        files = {f.name for place in places for f in place.glob("*.*s")}
        assert files, f"{folder}: no test file"
        return frozenset(f"{folder}:{name}" for name in files)
    else:
        argv = ["node_modules/.bin/playwright", "test", "--list", "--reporter=list", *args]
    done = subprocess.run(
        argv,
        cwd=ROOT / folder,
        env=env,
        capture_output=True,
        text=True,
        check=False,
        timeout=600,
    )
    assert done.returncode == 0, f"{argv}: {done.stdout[-3000:]}{done.stderr[-3000:]}"
    lines = done.stdout.splitlines()
    if kind == "pytest":
        found = [ln for ln in lines if "::" in ln]
    elif kind == "playwright":
        found = [ln.strip() for ln in lines if "\u203a" in ln]
    else:
        found = [ln for ln in lines if " > " in ln]
    assert found, f"{argv} lists no test"
    return frozenset(f"{folder}:{ln}" for ln in found)


def ids(commands: list[Command], *, javascript: bool) -> set[str]:
    found: set[str] = set()
    for command in commands:
        if (command[0] == "pnpm") == javascript:
            found |= listed_ids(*listing(command))
    return found


def compare(root: Path, target: str, *, javascript: bool) -> None:
    jobs = ids(ci_commands(target), javascript=javascript)
    own = ids(target_commands(root, target), javascript=javascript)
    assert jobs or target == "ci-docs"
    assert not jobs - own, f"{target} lacks: {sorted(jobs - own)[:20]}"
    assert not own - jobs, f"{target} runs what no job does: {sorted(own - jobs)[:20]}"


@pytest.mark.parametrize(
    "target", ["ci-test-unit", "ci-test-integration", "ci-test-e2e", "ci-docs"]
)
def test_the_python_tests_are_those_of_the_jobs(tree: Path, target: str) -> None:
    compare(tree, target, javascript=False)


@pytest.mark.parametrize("target", ["ci-test-unit", "ci-test-e2e", "ci-docs"])
def test_the_frontend_tests_are_those_of_the_jobs(tree: Path, target: str) -> None:
    missing = [f for f in (*FRONTENDS, "docs-site") if not (ROOT / f / "node_modules").is_dir()]
    if missing:
        # The openapi-drift job sets the variable: its folders are installed, so no silent skip.
        assert not os.environ.get("REQUIRE_FRONTEND_LISTS") or missing == ["docs-site"], missing
        if target == "ci-docs" or missing != ["docs-site"]:
            pytest.skip(f"not installed: {missing}")
    compare(tree, target, javascript=True)
