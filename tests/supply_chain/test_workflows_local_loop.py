"""The local loop check in CI: the path filter, the call, the reusable and the weekly workflow."""

from __future__ import annotations

import json
import os
import shutil
import subprocess
from typing import TYPE_CHECKING, Any

import pytest

from tests.supply_chain._changes import outputs_for
from tests.supply_chain._workflows import workflow

if TYPE_CHECKING:
    from pathlib import Path

BASH: str = shutil.which("bash") or "/usr/bin/bash"
CALL = "./.github/workflows/reusable-local-loop.yml"
LIMIT_MINUTES = 45


def _ci() -> dict[str, Any]:
    jobs: dict[str, Any] = workflow("ci.yml")["jobs"]
    return jobs


def test_the_loop_output_covers_the_listed_paths(tmp_path: Path) -> None:
    listed = [
        "scripts/e2e.sh",
        "scripts/ci/local-loop-check.sh",
        "charts/x/values.yaml",
        "Makefile",
        "Dockerfile.backend",
        "Dockerfile.frontend",
        "tools/kind-nodes.tsv",
        "wiki/local-development-minikube.md",
        "tests/scripts/local-loop-check.bats",
        ".github/workflows/reusable-local-loop.yml",
        ".github/workflows/local-loop-weekly.yml",
    ]
    other = ["src/a.py", "Dockerfile.waf", "wiki/other.md", ".github/workflows/ci.yml"]
    answers = outputs_for(tmp_path, [*listed, *other])
    assert [p for p in listed if answers[p]["loop"] != "true"] == []
    assert [p for p in other if answers[p]["loop"] != "false"] == []
    assert _ci()["changes"]["outputs"]["loop"] == "${{ steps.filter.outputs.loop }}"


def test_ci_calls_it_behind_its_path_filter() -> None:
    job = _ci()["local-loop"]
    assert job["uses"] == CALL
    assert job["needs"] == "changes"
    assert job["if"] == "needs.changes.outputs.loop == 'true'"
    assert job["permissions"] == {"contents": "read"}


def test_the_workflow_reads_only_and_uploads_the_logs_of_a_failed_run() -> None:
    doc = workflow("reusable-local-loop.yml")
    assert doc["permissions"] == {}
    job = doc["jobs"]["local-loop"]
    assert job["permissions"] == {"contents": "read"}
    assert job["timeout-minutes"] == LIMIT_MINUTES
    run = next(s for s in job["steps"] if s.get("name") == "Run the local loop")
    assert run["run"] == "make kind-loop-check"
    upload = job["steps"][-1]
    assert upload["if"] == "failure()"
    assert upload["with"]["path"] == run["env"]["LOOP_LOG_DIR"]
    text = json.dumps(doc)
    for word in ("secrets.", "docker login", "docker push", "actions/cache"):
        assert word not in text


def test_the_weekly_run_is_on_a_monday_and_on_demand() -> None:
    doc = workflow("local-loop-weekly.yml")
    minute, _hour, _day, _month, weekday = doc["on"]["schedule"][0]["cron"].split()
    assert weekday == "1"
    assert minute not in {"0", "30"}
    assert "workflow_dispatch" in doc["on"]
    assert doc["jobs"]["local-loop"]["uses"] == CALL


@pytest.mark.skipif(shutil.which("jq") is None, reason="jq is needed to run the gate script")
@pytest.mark.parametrize("event", ["pull_request", "push"])
def test_ci_ok_counts_it(event: str) -> None:
    def gate(result: str) -> int:
        jobs = dict.fromkeys(set(_ci()) - {"ci-ok"}, "success") | {"local-loop": result}
        needs = json.dumps({k: {"result": v, "outputs": {}} for k, v in jobs.items()})
        env = {"NEEDS": needs, "EVENT_NAME": event, "PATH": os.environ["PATH"]}
        script = _ci()["ci-ok"]["steps"][-1]["run"]
        done = subprocess.run([BASH, "-c", script], env=env, capture_output=True, check=False)
        return done.returncode

    assert "local-loop" in _ci()["ci-ok"]["needs"]
    assert (gate("skipped") == 0) == (event == "pull_request")
    assert gate("failure") != 0
