"""What the shared workflows read or call: the kind and live suites of project.yaml, their make
targets, the guard targets and .github/changes.yml. The docs-site guards are compared with the
workflow that stays here, the filters with changes.sh."""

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


def test_every_kind_test_target_is_in_a_suite_and_every_frontend_has_its_live_suite() -> None:
    """A kind test no suite names would never run in CI."""
    makefile = (ROOT / "Makefile").read_text("utf-8")
    targets = set(
        re.findall(
            r"^(kind-[a-z0-9-]+-test|kind-live|kind-smoke|kind-e2e):", makefile, re.MULTILINE
        )
    )
    assert targets == {t for row in PROJECT["kind_suites"] for t in row["targets"]}
    frontends = ["nextjs", "astro"] if (ROOT / "frontend-astro").is_dir() else ["nextjs"]
    assert [t for row in PROJECT["live_suites"] for t in row["targets"]] == [
        f"ci-live-{f}" for f in frontends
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
