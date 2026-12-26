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
    "ci-chart-tests",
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
printf '%s|%s|%s|%s|%s|%s|%s\\n' "${0##*/}" "${here#/}" "$*" "${TEST_DATABASE_URL:-}" \\
  "${E2E_TARGET_URL:-}" "${FRONTEND_PORT:-}" "${XDG_STATE_HOME:-}" >>"$TASKS_LOG"
call="${here#/} ${0##*/} $*"
[[ -z "${TASKS_FAIL:-}" || "$call" != *"$TASKS_FAIL"* ]] || exit 1
[[ -z "${TASKS_NO_REPORT:-}" || "$call" != *"$TASKS_NO_REPORT"* ]] || exit 0
[[ "${0##*/}" != helm ]] || printf '%s|%s\n' "${HELM_PLUGINS:-}" "$*" >>"$TASKS_LOG.helm"
report() { mkdir -p "$(dirname "$1")" && : >"$1"; }
case "${0##*/} $*" in
  "helm template "*) echo "error: environment is prod but config.ENV is 'dev'" >&2; exit 1 ;;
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
    stubs = [f".tools/bin/{n}" for n in ("uv", "pnpm", "node", "squawk", "helm")]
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


NEXT = "frontend-nextjs"
ASTRO = "frontend-astro"
# One command of every kind of part of every target: (task, what fails, the part's name, variables).
FAILURES: list[tuple[str, str, str, dict[str, str]]] = [
    ("setup", "tools.sh install", "pinned tools", {}),
    ("setup", "make python-install-dev", "backend dependencies", {}),
    ("setup", "uv lock", "uv.lock is current", {"CI": "true"}),
    ("setup", "uv sync", "backend dependencies", {"CI": "true"}),
    ("setup", "check-pnpm-version", f"{NEXT} dependencies", {}),
    ("setup", f"{ASTRO} pnpm install", f"{ASTRO} dependencies", {}),
    ("lint", "make ruff-format-check", "ruff format", {}),
    ("lint", "make ruff-lint", "ruff lint", {}),
    ("lint", "make mypy-check", "mypy", {}),
    ("lint", "make env-docs-check", "env docs", {}),
    ("lint", "squawk.sh", "squawk (migration SQL)", {}),
    ("lint", f"{NEXT} pnpm run lint", f"{NEXT} eslint", {}),
    ("lint", f"{NEXT} pnpm run format-check", f"{NEXT} prettier", {}),
    ("lint", f"{ASTRO} pnpm run typecheck", f"{ASTRO} type check", {}),
    ("test-unit", "make unit-test", "backend unit tests", {}),
    ("test-unit", f"{NEXT} pnpm run test:unit", f"{NEXT} unit tests", {}),
    ("test-unit", "pnpm run test:coverage", f"{NEXT} whole suite with coverage", {}),
    ("test-unit", f"{ASTRO} pnpm run test:unit", f"{ASTRO} unit tests", {}),
    ("test-integration", "integration-sqlite", "integration tests (SQLite)", {}),
    (
        "test-integration",
        "run_migrations",
        "integration tests (PostgreSQL)",
        {"TEST_DATABASE_URL": PG},
    ),
    (
        "test-integration",
        "wait_for_service",
        "integration tests (PostgreSQL)",
        {"TEST_DATABASE_URL": PG},
    ),
    (
        "test-integration",
        "integration-postgres",
        "integration tests (PostgreSQL)",
        {"TEST_DATABASE_URL": PG},
    ),
    ("test-integration", "make contract-test", "contract tests", {"TEST_DATABASE_URL": PG}),
    ("test-e2e", "make e2e-test", "backend end-to-end tests (in process)", E2E),
    ("test-e2e", "make live-test", "backend live tests", E2E),
    ("test-e2e", f"{NEXT} pnpm run test:e2e", f"{NEXT} browser tests (axe included)", E2E),
    ("test-e2e", f"{NEXT} pnpm run build", f"{NEXT} build", E2E | {"FRONTEND_KIND": "astro"}),
    (
        "test-e2e",
        "test:a11y",
        f"{NEXT} accessibility scan (own server)",
        E2E | {"FRONTEND_KIND": "astro"},
    ),
    ("test-e2e", f"{ASTRO} pnpm run build", f"{ASTRO} build", E2E),
    ("test-e2e", f"{ASTRO} pnpm run test:e2e", f"{ASTRO} browser tests (own server)", E2E),
    (
        "test-e2e",
        "e2e/csp.spec.ts",
        f"{ASTRO} CSP tests against the stack",
        E2E | {"FRONTEND_KIND": "astro"},
    ),
    ("docs", "pnpm test", "docs site unit tests", {}),
    ("docs", "docs-site pnpm run build", "docs site build", {}),
    ("docs", "test:a11y", "docs site accessibility scan", {}),
    ("docs", "tests/docs_site", "docs site guards", {}),
    ("chart-tests", "helm unittest", "chart unit tests", {}),
    ("chart-tests", "helm template", "production guard", {}),
]


def failed_parts(done: subprocess.CompletedProcess[str]) -> list[str]:
    (line,) = [ln for ln in done.stderr.splitlines() if " failed: " in ln]
    return line.split(" failed: ", 1)[1].split(", ")


@pytest.mark.parametrize(
    ("task", "command", "part", "extra"), FAILURES, ids=[f"{f[0]}-{f[1]}" for f in FAILURES]
)
def test_a_failing_part_fails_the_target(
    tree: Path, task: str, command: str, part: str, extra: dict[str, str]
) -> None:
    if any(f in command + part and f not in FRONTENDS for f in (NEXT, ASTRO)):
        pytest.skip("this copy lacks the frontend")
    done, _ = run(tree, task, TASKS_FAIL=command, **extra)
    assert done.returncode == 1, done.stdout + done.stderr
    assert part in failed_parts(done)


@pytest.mark.parametrize(
    ("task", "command", "part"),
    [
        ("test-unit", "make unit-test", "backend unit tests"),
        ("test-unit", "pnpm run test:coverage", f"{NEXT} whole suite with coverage"),
        ("docs", "docs-site pnpm run build", "docs site copy"),
    ],
)
def test_a_passing_command_without_its_report_fails(
    tree: Path, task: str, command: str, part: str
) -> None:
    done, _ = run(tree, task, TASKS_NO_REPORT=command)
    assert done.returncode == 1, done.stdout + done.stderr
    assert part in failed_parts(done)


def test_the_other_parts_still_run_after_a_failure(tree: Path) -> None:
    done, calls = run(tree, "lint", TASKS_FAIL="ruff-lint")
    assert done.returncode == 1, done.stderr
    assert any(c.startswith("make||mypy-check") for c in calls)
    for folder in FRONTENDS:
        assert any(c.startswith(f"pnpm|{folder}|run typecheck") for c in calls)


@pytest.mark.parametrize("ci", [False, True], ids=["local", "ci"])
def test_setup_installs_from_the_lockfiles_only(tree: Path, ci: bool) -> None:  # noqa: FBT001
    # The python on the caller's PATH stands for the one a CI job sets up.
    job = tree.parent / "job"
    job.mkdir()
    (job / "python").symlink_to(tree / ".venv/bin/python")
    (job / "python3").symlink_to(tree / ".venv/bin/python")
    extra = {"PATH": f"{job}{os.pathsep}{os.environ['PATH']}"} | ({"CI": "true"} if ci else {})
    done, calls = run(tree, "setup", **extra)
    assert done.returncode == 0, done.stderr
    (tools,) = [c.split("|")[2] for c in calls if c.startswith("tools.sh|")]
    assert ("python" in tools.split()) is not ci
    backend = [c.split("|")[2] for c in calls if c.startswith(("uv|", "make|"))]
    if ci:
        lock, sync = backend
        assert lock == f"lock --check --python {job / 'python'}"
        assert sync == f"sync --locked --python {job / 'python'}"
    else:
        assert backend == ["python-install-dev"]
    installs = [c for c in calls if c.startswith("pnpm|")]
    assert installs
    assert all("|install --frozen-lockfile|" in c for c in installs)


def test_pnpm_keeps_its_state_in_the_repository(tree: Path) -> None:
    calls = [c for task in ("setup", "lint", "test-unit", "docs") for c in run(tree, task)[1]]
    states = {c.split("|")[6] for c in calls if c.startswith("pnpm|")}
    assert states == {f"{tree}/.tools/pnpm/state"}


@pytest.mark.parametrize("given", [None, "3100"], ids=["from the address", "given"])
def test_the_live_tests_get_the_frontends_port(tree: Path, given: str | None) -> None:
    extra = E2E | {"PUBLIC_PORT": "3005"} | ({"FRONTEND_PORT": given} if given else {})
    done, calls = run(tree, "test-e2e", **extra)
    assert done.returncode == 0, done.stderr
    (live,) = [c for c in calls if c.startswith("make||live-test|")]
    assert live.split("|")[5] == (given or "3005")


def test_e2e_in_process_uses_postgresql_when_given_and_says_when_not(tree: Path) -> None:
    done, calls = run(tree, "test-e2e", **E2E)
    assert done.returncode == 0, done.stderr
    assert "end-to-end tests on PostgreSQL: left out" in done.stdout
    done, calls = run(tree, "test-e2e", TEST_DATABASE_URL=PG, CI="true", **E2E)
    assert done.returncode == 0, done.stderr
    assert "left out: TEST_DATABASE_URL" not in done.stdout
    assert any(c.startswith(f"make||e2e-test|{PG}|") for c in calls)
    assert "hidden-word" not in done.stdout + done.stderr


@pytest.mark.parametrize(
    "extra", [{"CI": "true"}, {"TEST_DATABASE_URL": "sqlite+aiosqlite:///x.db"}], ids=["ci", "url"]
)
def test_e2e_refuses_a_missing_or_wrong_database_in_ci(tree: Path, extra: dict[str, str]) -> None:
    done, calls = run(tree, "test-e2e", **E2E, **extra)
    assert done.returncode == 2  # noqa: PLR2004
    assert "TEST_DATABASE_URL" in done.stderr
    assert calls == []


@pytest.mark.parametrize("folder", FRONTENDS)
def test_a_missing_coverage_script_is_never_silent(tree: Path, folder: str) -> None:
    file = tree / folder / "package.json"
    package = json.loads(file.read_text("utf-8"))
    package["scripts"].pop("test:coverage", None)
    file.write_text(json.dumps(package, indent=2), "utf-8")
    done, _ = run(tree, "test-unit")
    if folder == NEXT:
        assert done.returncode == 1
        assert f"{folder} coverage gate" in failed_parts(done)
    else:
        assert done.returncode == 0, done.stderr
        assert f"{folder} coverage gate: left out" in done.stdout


def test_without_postgresql_the_half_is_named_as_left_out(tree: Path) -> None:
    done, calls = run(tree, "test-integration")
    assert done.returncode == 0, done.stderr
    assert "left out" in done.stdout
    assert [c for c in calls if c.startswith("make|")] == [
        "make||integration-test INTEGRATION_JUNIT=.ci-artifacts/junit/integration-sqlite.xml||||"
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


# The jobs that lint, and what in their run lines is not a lint command.
LINT_JOBS = {
    "reusable-backend.yml": ["lint"],
    "reusable-frontend.yml": ["eslint", "prettier", "type-check"],
    "reusable-frontend-astro.yml": ["checks"],
}
NOT_LINT = ("scripts/tools.sh install ", "pnpm run test:unit", "pnpm run build")


def lint_command(tool: str, folder: str, words: list[str]) -> tuple[str, str, str]:
    if tool == "bash":
        tool, words = words[0].rsplit("/", 1)[-1], words[1:]
    return (tool, folder, " ".join(words))


def test_ci_lint_runs_the_commands_of_the_lint_jobs(tree: Path) -> None:
    jobs = set()
    for name, ids_ in LINT_JOBS.items():
        if not (ROOT / ".github/workflows" / name).is_file():
            continue
        for job in ids_:
            for step in workflow(name)["jobs"][job]["steps"]:
                folder = step.get("working-directory", "")
                for line in str(step.get("run", "")).splitlines():
                    if line.strip() and not line.strip().startswith(NOT_LINT):
                        tool, *words = shlex.split(line)
                        jobs.add(lint_command(tool, folder, words))
    done, calls = run(tree, "lint")
    assert done.returncode == 0, done.stderr
    own = set()
    for call in calls:
        tool, folder, args, *_ = call.split("|")
        own.add(lint_command(tool, folder, args.split()))
    assert own == jobs


@pytest.mark.parametrize(
    "target", ["ci-test-unit", "ci-test-integration", "ci-test-e2e", "ci-docs"]
)
def test_the_python_tests_are_those_of_the_jobs(tree: Path, target: str) -> None:
    compare(tree, target, javascript=False)


@pytest.mark.parametrize("target", ["ci-test-unit", "ci-test-e2e", "ci-docs"])
def test_the_frontend_tests_are_those_of_the_jobs(tree: Path, target: str) -> None:
    # The docs site is compared by its files, so that target needs nothing installed.
    missing = [f for f in FRONTENDS if not (ROOT / f / "node_modules").is_dir()]
    if target != "ci-docs" and missing:
        # The openapi-drift job sets the variable: its folders are installed, so no silent skip.
        assert not os.environ.get("REQUIRE_FRONTEND_LISTS"), missing
        pytest.skip(f"not installed: {missing}")
    compare(tree, target, javascript=True)


# The steps of today's chart job that run a test the shared chart gate does not run itself: what
# `make ci-chart-tests` is. The gate does the work of the other steps itself.
CHART_TESTS = (
    "Chart unit tests and golden renders",
    "A production release with a dev ENV must not render",
)
CHART_GATE = (
    "Resolve the release name",
    "Install the pinned Helm, kubeconform, promtool and the schema sources",
    "Install chart-testing, yamllint and yamale",
    "ct lint",
    "Lint and render every values file",
    "The vendored CRD schemas match their pinned sources",
    "kubeconform every render (strict, offline)",
    "promtool checks the rules of both flavours and runs their unit tests (offline)",
)


def helm_calls(tree: Path) -> list[str]:
    log = tree.parent / "calls.helm"
    found = [ln.split("|", 1)[1] for ln in log.read_text("utf-8").splitlines()]
    log.unlink()
    return found


def test_ci_chart_tests_runs_what_the_chart_job_runs_beside_the_gate(tree: Path) -> None:
    steps = [s for s in workflow("reusable-chart.yml")["jobs"]["chart"]["steps"] if "run" in s]
    assert [s["name"] for s in steps if s["name"] not in CHART_GATE] == list(CHART_TESTS)
    env = dict(os.environ) | {
        "PATH": f"{tree / '.tools/bin'}{os.pathsep}{os.environ['PATH']}",
        "TASKS_ROOT": str(tree),
        "TASKS_LOG": str(tree.parent / "calls"),
        "CHART_DIR": "charts/app",
        "SERVICE_NAME": "svc",
        "RUNNER_TEMP": str(tree.parent),
        "GITHUB_STEP_SUMMARY": str(tree.parent / "summary"),
    }
    for step in steps:
        if step["name"] in CHART_TESTS:
            subprocess.run(["bash", "-ec", step["run"]], cwd=tree, env=env, check=True)  # noqa: S607
    job = helm_calls(tree)
    done, _ = run(tree, "chart-tests", CHART="charts/app", SERVICE_NAME="svc")
    assert done.returncode == 0, done.stderr
    assert helm_calls(tree) == job


def test_a_production_render_that_succeeds_fails_ci_chart_tests(tree: Path) -> None:
    done, _ = run(tree, "chart-tests", TASKS_NO_REPORT="helm template")
    assert done.returncode == 1, done.stderr
    assert failed_parts(done) == ["production guard"]


def test_a_render_that_fails_for_another_reason_fails_ci_chart_tests(tree: Path) -> None:
    stub = tree / ".tools/bin/helm"
    stub.write_text(STUB.replace("environment is prod but config.ENV", "no such file"), "utf-8")
    done, _ = run(tree, "chart-tests")
    assert done.returncode == 1, done.stderr
    assert failed_parts(done) == ["production guard"]
    assert "no such file" in done.stderr


def test_the_shared_gates_call_of_make_reaches_helm(tree: Path) -> None:
    # The gate gives the plugins' folder as an argument of make, the chart and name as variables.
    env = {k: v for k, v in os.environ.items() if not k.startswith(("MAKE", "MFLAGS", "DEPLOY_"))}
    env |= {"TASKS_ROOT": str(tree), "TASKS_LOG": str(tree.parent / "calls"), "NO_COLOR": "1"}
    env |= {"CHART": "elsewhere/chart", "SERVICE_NAME": "svc", "HOME": str(tree.parent)}
    done = subprocess.run(
        ["make", "ci-chart-tests", "HELM_PLUGINS=/shared/plugins"],  # noqa: S607
        cwd=tree,
        env=env,
        capture_output=True,
        text=True,
        check=False,
    )
    assert done.returncode == 0, done.stdout + done.stderr
    calls = (tree.parent / "calls.helm").read_text("utf-8").splitlines()
    assert calls[0] == "/shared/plugins|unittest elsewhere/chart"
    assert calls[1].startswith("/shared/plugins|template svc elsewhere/chart ")
