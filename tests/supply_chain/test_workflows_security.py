"""Every workflow: concurrency, secrets, pull-request writes, and jq installed before it is used."""

from __future__ import annotations

import re
from pathlib import Path
from typing import Any

from tests.supply_chain._workflows import (
    REPO,
    WORKFLOWS,
    load,
    workflow,
)


def _wf() -> dict[str, Any]:
    return workflow("security.yml")


def test_concurrency_never_uses_the_workflow_name() -> None:
    conc = _wf()["concurrency"]
    assert "github.workflow" not in conc["group"], (
        "a called workflow would resolve to the caller's name"
    )
    assert conc["group"].startswith("security-")
    assert conc["cancel-in-progress"] is False


def test_no_secrets_and_no_pr_write_beyond_sarif() -> None:
    text = (WORKFLOWS / "security.yml").read_text(encoding="utf-8")
    assert "secrets." not in text
    assert "pull-requests:" not in text
    assert "pull_request_target" not in text


# --- the pinned jq: jq releases differ in the syntax they accept, so every job that runs jq (in a
# `run:` step or through a repository script) installs the pinned one and puts .tools/bin on PATH
# before the first call ---

_JQ_CALL = re.compile(r"(?:^|[\s|;&(`$\"'])jq(?=\s|$)")
# A script path in command position (after `bash`, a pipe, a line start), not in a message.
_SCRIPT_PATH = re.compile(
    r"(?m)(?:^|[|;&(`]|\b(?:bash|sh|source|exec))[ \t]*(?:\w+=\S*[ \t]+)*[\"']?"
    r"(?:[^\s\"']*?/)?((?:scripts|infra)/[\w/.-]+\.sh)"
)
# The test suites (`make test`, `make unit-test` and the other suite targets, pytest over all of
# tests/) run tests that call jq from PATH (the CI gate filters, the VEX and Lighthouse scripts).
_TEST_RUN = re.compile(
    r"(?m)(?:^|[|;&(])[ \t]*(?:\w+=\S*[ \t]+)*"
    r"(?:make[ \t]+(?:test|(?:unit|integration|e2e|contract|live)-test)\b"
    r"|(?:\S*python3?[ \t]+-m[ \t]+)?pytest\b(?![^\n]*\btests/\w))"
)
_BATS_CALL = re.compile(
    r"(?m)(?:^|[|;&(])[ \t]*(?:\w+=\S*[ \t]+)*(?:\S*/)?(?:run-bats\.sh|bats)[ \t]"
)
_SOURCE = re.compile(r"(?m)^[ \t]*(?:source|\.)[ \t].*$")


def _code_lines(text: str) -> str:
    return "\n".join(ln for ln in text.splitlines() if not ln.lstrip().startswith("#"))


def _uses_jq(text: str) -> bool:
    # `--jq` (gh api) and `jq` inside a word are not calls to the binary.
    return bool(_JQ_CALL.search(_code_lines(text)))


def jq_scripts(root: Path) -> set[str]:
    """Repository scripts that call jq, or call a script that does (computed from the tree)."""
    files = {
        p: p.read_text(encoding="utf-8")
        for d in ("scripts", "infra")
        for p in sorted((root / d).rglob("*.sh"))
        if p
        != root
        / "scripts"
        / "tools.sh"  # the installer names jq in its tool list, it never runs it
    }
    files = {p: _code_lines(text) for p, text in files.items()}
    found = {p for p, text in files.items() if _uses_jq(text)}
    grew = True
    while grew:
        grew = False
        for p, text in files.items():
            if p not in found and any(
                re.search(rf"(?<![\w.-]){re.escape(q.name)}(?![\w.-])", _SOURCE.sub("", text))
                for q in found
            ):
                found.add(p)
                grew = True
    return {str(p.relative_to(root)) for p in found}


def jq_bats(root: Path) -> bool:
    """Whether any bats suite runs jq, directly or through a script."""
    scripts = jq_scripts(root)
    return any(
        _uses_jq(_code_lines(p.read_text(encoding="utf-8")))
        or any(s in p.read_text(encoding="utf-8") for s in scripts)
        for p in (root / "tests" / "scripts").glob("*.bats")
    )


def step_uses_jq(step: dict[str, Any], scripts: set[str], *, bats: bool) -> bool:
    run = re.sub(
        r"(?m)scripts/tools\.sh install[^\n]*", "", str(step.get("run", ""))
    )  # naming jq is not running it
    code = _code_lines(run)
    if _uses_jq(run) or (bats and _BATS_CALL.search(code)) or _TEST_RUN.search(code):
        return True
    return any(m in scripts for m in _SCRIPT_PATH.findall(code))


def installs_jq(step: dict[str, Any]) -> bool:
    return any(
        "jq" in m.split()
        for m in re.findall(r"scripts/tools\.sh install ([^\n]+)", str(step.get("run", "")))
    )


def _writes_path(step: dict[str, Any]) -> bool:
    run = str(step.get("run", ""))
    return "GITHUB_PATH" in run and any(d in run for d in (".tools/bin", "TOOLS_DIR}/bin"))


def jq_setup_problems(job: dict[str, Any], scripts: set[str], *, bats: bool) -> list[str]:
    """What is missing before the job's first jq use: the install, then .tools/bin first on PATH."""
    steps = job.get("steps", [])
    first = next((i for i, s in enumerate(steps) if step_uses_jq(s, scripts, bats=bats)), None)
    if first is None:
        return []
    installed = next((i for i, s in enumerate(steps) if installs_jq(s)), None)
    if installed is None or installed > first:
        return ["no `scripts/tools.sh install ... jq` before the first jq use"]
    problems = []
    if not any("actions/checkout" in str(s.get("uses", "")) for s in steps[:installed]):
        problems.append("no checkout before the jq install")
    first_path = next((i for i, s in enumerate(steps) if _writes_path(s)), None)
    if first_path is None or first_path >= first:
        # No PATH write ahead of the first jq step: every jq step must put .tools/bin first itself.
        bare = [
            str(s.get("name", i))
            for i, s in enumerate(steps)
            if step_uses_jq(s, scripts, bats=bats)
            and '.tools/bin:$PATH"' not in str(s.get("run", ""))
        ]
        if bare:
            problems.append(f".tools/bin is not first on PATH for: {', '.join(bare)}")
    return problems


def _jq_report() -> dict[str, list[str]]:
    scripts, bats = jq_scripts(REPO), jq_bats(REPO)
    out: dict[str, list[str]] = {}
    for path in sorted(WORKFLOWS.glob("*.yml")):
        for name, job in load(path)["jobs"].items():
            if problems := jq_setup_problems(job, scripts, bats=bats):
                out[f"{path.name}:{name}"] = problems
    return out


def test_every_job_that_runs_jq_installs_the_pinned_one_first() -> None:
    assert _jq_report() == {}


def test_the_jq_scripts_include_the_known_ones() -> None:
    scripts = jq_scripts(REPO)
    assert {"scripts/ci/deploy-env.sh", "infra/security/local/report.sh"} <= scripts
    assert "scripts/tools.sh" not in scripts
    assert jq_bats(REPO)


def test_jq_detection_ignores_gh_jq_flags_and_comments() -> None:
    assert _uses_jq('x="$(jq -r .a f)"')
    assert _uses_jq("curl | jq .")
    assert not _uses_jq("gh api x --jq '.a'")
    assert not _uses_jq("# jq .a f\nls")


def _job(*runs: str) -> dict[str, Any]:
    return {"steps": [{"uses": "actions/checkout@x"}, *({"run": r} for r in runs)]}


def test_a_jq_step_without_the_install_is_caught() -> None:
    assert jq_setup_problems(_job("jq . f"), set(), bats=False)
    assert jq_setup_problems(_job("jq . f", "scripts/tools.sh install jq"), set(), bats=False)
    assert jq_setup_problems(_job("bash scripts/x.sh"), {"scripts/x.sh"}, bats=False)
    assert jq_setup_problems(_job("bats tests/scripts/"), set(), bats=True)
    assert jq_setup_problems(_job("A=1 scripts/ci/run-bats.sh tests/scripts/"), set(), bats=True)


def test_the_install_needs_the_path_and_passes_with_it() -> None:
    install = "scripts/tools.sh install jq"
    (problem,) = jq_setup_problems(_job(install, "jq . f"), set(), bats=False)
    assert "not first on PATH" in problem
    on_path = install + '\necho "$PWD/.tools/bin" >> "$GITHUB_PATH"'
    assert jq_setup_problems(_job(on_path, "jq . f"), set(), bats=False) == []
    assert jq_setup_problems(_job("echo hi"), set(), bats=False) == []


def test_a_script_run_after_env_assignments_is_caught() -> None:
    assert jq_setup_problems(_job("X=1 scripts/x.sh"), {"scripts/x.sh"}, bats=False)
    assert jq_setup_problems(_job('A=1 B="x y" bash scripts/x.sh'), {"scripts/x.sh"}, bats=False)
    assert not jq_setup_problems(_job("echo run scripts/x.sh later"), {"scripts/x.sh"}, bats=False)


def test_a_job_running_the_backend_tests_needs_jq() -> None:
    for run in ("make unit-test", "make test", "PYTHONHASHSEED=0 make e2e-test", "pytest"):
        assert jq_setup_problems(_job(run), set(), bats=False), run
    assert jq_setup_problems(_job(".venv/bin/python -m pytest -m tree_wide"), set(), bats=False)
    assert jq_setup_problems(_job(".venv/bin/python -m pytest tests"), set(), bats=False)
    assert not jq_setup_problems(
        _job(".venv/bin/python -m pytest tests/docs_site"), set(), bats=False
    )
    assert not jq_setup_problems(_job("make docs-links"), set(), bats=False)


def test_the_path_write_must_come_before_the_first_jq_step() -> None:
    same = 'scripts/tools.sh install jq\necho "$PWD/.tools/bin" >> "$GITHUB_PATH"\njq . f'
    assert jq_setup_problems(_job(same), set(), bats=False)
    install = "scripts/tools.sh install jq"
    path = 'echo "$PWD/.tools/bin" >> "$GITHUB_PATH"'
    assert jq_setup_problems(_job(install, path, "jq . f"), set(), bats=False) == []


def test_without_a_path_write_every_jq_step_sets_its_own_path() -> None:
    install, own = "scripts/tools.sh install jq", 'export PATH="$PWD/.tools/bin:$PATH"\njq . f'
    assert jq_setup_problems(_job(install, own, own), set(), bats=False) == []
    lost = jq_setup_problems(_job(install, own, "jq . f"), set(), bats=False)
    assert lost
    assert "not first on PATH" in lost[0]
