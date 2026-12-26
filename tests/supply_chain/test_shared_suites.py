"""What the shared workflows read or call: the kind and live suites of project.yaml, their make
targets, the guard targets and .github/changes.yml. Each is compared with what the workflows here
run today."""

from __future__ import annotations

import os
import re
import subprocess
from pathlib import Path
from typing import Any

import yaml

from tests.supply_chain._workflows import workflow

ROOT = Path(__file__).resolve().parent.parent.parent
PROJECT = yaml.safe_load((ROOT / "project.yaml").read_text("utf-8"))
MAKEFILE_ENV = {
    k: v for k, v in os.environ.items() if not k.startswith(("MAKE", "MFLAGS", "KIND_"))
}


def make(*args: str, **env: str) -> str:
    done = subprocess.run(
        ["make", "-s", *args],  # noqa: S607
        cwd=ROOT,
        env=MAKEFILE_ENV | env,
        capture_output=True,
        text=True,
        check=False,
    )
    assert done.returncode == 0, done.stderr
    return done.stdout


def todays_kind_jobs() -> list[dict[str, Any]]:
    """reusable-kind.yml's matrix as rows of kind_suites; ZAP is the shared gate's own step."""
    job = workflow("reusable-kind.yml")["jobs"]["kind"]
    targets = []
    for step in job["steps"]:
        named = re.fullmatch(r"make (kind-[a-z0-9-]+)", str(step.get("run", "")).strip())
        suite = re.fullmatch(r"contains\(matrix\.suites, '([a-z0-9-]+)'\)", str(step.get("if", "")))
        if named and suite and suite[1] != "zap":
            targets.append((suite[1], named[1]))
    rows = []
    for row in job["strategy"]["matrix"]["include"]:
        suites = set(row["suites"]) - {"zap"}
        assert suites <= {suite for suite, _ in targets}, row
        found = {"targets": [t for s, t in targets if s in suites], "node": row["leg"]}
        if "frontend" in row:
            found["frontend"] = row["frontend"]
        if suites & {"e2e", "csp"}:
            found["browser"] = True
        rows.append(found)
    return rows


def test_the_kind_suites_are_the_matrix_of_the_kind_workflow() -> None:
    assert PROJECT["kind_suites"] == todays_kind_jobs()
    # The shared gate runs ZAP after the first job of the newest node: today's job that runs it.
    newest = next(r for r in PROJECT["kind_suites"] if r["node"] == "newest")
    include = workflow("reusable-kind.yml")["jobs"]["kind"]["strategy"]["matrix"]["include"]
    (zap,) = [r for r in include if "zap" in r["suites"]]
    assert ("kind-live" in newest["targets"], zap["leg"], zap["group"]) == (True, "newest", "live")


def test_the_live_suites_are_the_jobs_of_the_live_workflow() -> None:
    jobs = workflow("reusable-live.yml")["jobs"]
    frontends = ["astro" if name == "live-astro" else "nextjs" for name in jobs]
    assert PROJECT["live_suites"] == [
        {"targets": [f"ci-live-{f}"], **({"frontend": f} if f != "nextjs" else {}), "browser": True}
        for f in frontends
    ]
    for frontend in frontends:
        assert f"scripts/ci/live-suite.sh {frontend}" in make("-n", f"ci-live-{frontend}")


def test_each_target_of_the_suites_exists() -> None:
    # Read, not asked of make: `make -n` still runs a recipe that calls $(MAKE).
    makefile = (ROOT / "Makefile").read_text("utf-8")
    defined = set(re.findall(r"^([a-z0-9][a-z0-9-]*):(?!=)", makefile, re.MULTILINE))
    rows = PROJECT["kind_suites"] + PROJECT["live_suites"]
    assert {t for row in rows for t in row["targets"]} <= defined


def test_the_new_targets_are_in_make_help() -> None:
    helped = make("help")
    targets = ["ci-kind-deploy", "ci-frontend-guards"]
    targets += [t for row in PROJECT["live_suites"] for t in row["targets"]]
    if "docs_site" in PROJECT:
        targets.append("ci-docs-guards")
    for target in targets:
        assert any(line.split()[:1] == [target] for line in helped.splitlines()), target


def test_ci_kind_deploy_is_kind_deploy_with_the_gates_base_and_frontend() -> None:
    given = {"KIND_BASE": "abc123", "KIND_FRONTEND": "astro"}
    assert make("-n", "ci-kind-deploy", **given) == make("-n", "kind-deploy", **given)
    assert "--base abc123 --frontend astro" in make("-n", "ci-kind-deploy", **given)


def guard_commands(steps: list[dict[str, Any]]) -> list[str]:
    found = []
    for step in steps:
        run = str(step.get("run", "")).strip()
        if "-m pytest" in run:
            env = "".join(f"{k}={v} " for k, v in step.get("env", {}).items())
            found.append(env + run)
    assert found
    return found


def test_ci_frontend_guards_runs_what_the_frontend_workflow_runs() -> None:
    steps = workflow("reusable-frontend.yml")["jobs"]["openapi-drift"]["steps"]
    assert make("-n", "ci-frontend-guards").splitlines() == guard_commands(steps)


def test_ci_docs_guards_runs_what_the_docs_site_workflow_runs() -> None:
    steps = workflow("reusable-docs-site.yml")["jobs"]["guards"]["steps"]
    assert make("-n", "ci-docs-guards").splitlines() == guard_commands(steps)


def test_the_filters_answer_as_changes_sh_does() -> None:
    script = (ROOT / "scripts/ci/changes.sh").read_text("utf-8")
    today = dict(re.findall(r"^emit (\w+) '([^']+)'", script, re.MULTILINE))
    filters = yaml.safe_load((ROOT / ".github/changes.yml").read_text("utf-8"))
    # The static frontend's filter goes with its folder; the live suite has no line in changes.sh.
    if not (ROOT / "frontend-astro").is_dir():
        del today["frontend_astro"]
    assert set(filters) == {*today, "live"}
    for name, pattern in today.items():
        assert filters[name]["patterns"] == [pattern], name
    assert [name for name, f in filters.items() if f.get("on_delete")] == ["docs"]
