"""The required status checks: the doc names real jobs, and the `ci-ok` aggregate gate behaves."""

from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
from typing import Any

import pytest

from tests.supply_chain._workflows import MERGED_PR_GUARD, REPO, WORKFLOWS, load, workflow

DOC = REPO / "wiki" / "github-repository-settings.md"
SCRIPT = REPO / "scripts" / "github-settings.sh"
BASH: str = shutil.which("bash") or "/usr/bin/bash"
CI_OK_MAX_TIMEOUT_MINUTES = 10


def _section(heading: str) -> str:
    text = DOC.read_text(encoding="utf-8")
    pattern = rf"^## {re.escape(heading)}\n(.*?)(?=^## |\Z)"
    match = re.search(pattern, text, re.DOTALL | re.MULTILINE)
    assert match, f"{DOC.name} has no '## {heading}' section"
    return match.group(1)


def _listed(heading: str) -> list[str]:
    """The backticked names in the bullets of a section."""
    return re.findall(r"^- `([^`]+)`", _section(heading), re.MULTILINE)


def _job_names() -> set[str]:
    names: set[str] = set()
    for path in WORKFLOWS.glob("*.yml"):
        for job in load(path).get("jobs", {}).values():
            if "name" in job:
                names.add(job["name"])
    return names


def _is_advisory(job: dict[str, Any]) -> bool:
    """Advisory only when the name says so or continue-on-error is literally true.

    A conditional continue-on-error (one matrix leg, or only on pull requests) is not an exemption.
    """
    return (
        job.get("name", "").lower().rstrip().endswith("(advisory)")
        or job.get("continue-on-error") is True
    )


def test_required_checks_are_real_job_names() -> None:
    required = _listed("Required status checks")
    assert required == ["CI OK"]
    assert set(required) <= _job_names()


def test_no_advisory_job_is_required() -> None:
    required = set(_listed("Required status checks"))
    for path in WORKFLOWS.glob("*.yml"):
        for job in load(path).get("jobs", {}).values():
            if _is_advisory(job):
                assert job.get("name") not in required
    assert not {n for n in required if "advisory" in n.lower() or n.startswith("Live")}


def test_advisory_checks_are_documented_as_not_required() -> None:
    assert _listed("Advisory checks (never required)")


def test_ci_ok_needs_every_blocking_job() -> None:
    jobs = workflow("ci.yml")["jobs"]
    gate = jobs["ci-ok"]
    assert gate["name"] == "CI OK"
    # A project's own advisory scanner (new-scanner.sh) never blocks: its name says so.
    blocking = {n for n, j in jobs.items() if not str(j.get("name", "")).endswith("(advisory)")}
    assert set(gate["needs"]) == blocking - {"ci-ok"}
    assert gate["if"] == "${{ always() && " + MERGED_PR_GUARD + " }}"
    assert gate["permissions"] == {"contents": "read"}
    assert gate["timeout-minutes"] <= CI_OK_MAX_TIMEOUT_MINUTES


def _gate(results: dict[str, str], event: str = "pull_request") -> int:
    script = workflow("ci.yml")["jobs"]["ci-ok"]["steps"][-1]["run"]
    needs = json.dumps({k: {"result": v, "outputs": {}} for k, v in results.items()})
    env = {"NEEDS": needs, "EVENT_NAME": event, "PATH": os.environ["PATH"]}
    return subprocess.run(
        [BASH, "-c", script], env=env, capture_output=True, check=False
    ).returncode


def _all(result: str = "success", **override: str) -> dict[str, str]:
    jobs = set(workflow("ci.yml")["jobs"]) - {"ci-ok"}
    return dict.fromkeys(jobs, result) | override


def test_every_blocking_pull_request_job_is_gated() -> None:
    required = set(_listed("Required status checks"))
    for path in WORKFLOWS.glob("*.yml"):
        doc = load(path)
        # preview.yml deploys a labelled pull request's preview; it is not a check of the code.
        # pr-agent.yml is the optional AI reviewer: advisory by design, off by default (ADR-0040).
        # pr-labels.yml only labels the pull request: information, never a gate.
        exempt = ("preview.yml", "pr-agent.yml", "pr-labels.yml")
        if "pull_request" not in doc["on"] or path.name in exempt:
            continue
        needs = set(doc["jobs"].get("ci-ok", {}).get("needs", []))
        for key, job in doc["jobs"].items():
            if _is_advisory(job) or job.get("name") in required:
                continue
            assert key in needs, (
                f"{path.name}: job {key} is blocking on pull requests but not behind CI OK"
            )


def test_no_workflow_uses_pull_request_target() -> None:
    for path in [*WORKFLOWS.glob("*.yml"), *WORKFLOWS.glob("*.yaml")]:
        assert "pull_request_target" not in load(path)["on"], path.name


def test_the_chart_lint_is_called_before_deploys() -> None:
    assert "helm-checks" in workflow("deploy.yml")["jobs"]["deploy-dev"]["needs"]


@pytest.mark.skipif(shutil.which("jq") is None, reason="jq is needed to run the gate script")
class TestGateScript:
    def test_all_success_passes(self) -> None:
        assert _gate(_all()) == 0
        assert _gate(_all(), "push") == 0

    @pytest.mark.parametrize("job", ["renovate", "local-loop"])
    def test_filtered_jobs_may_be_skipped_on_a_pull_request_only(self, job: str) -> None:
        assert _gate(_all(**{job: "skipped"})) == 0
        assert _gate(_all(**{job: "skipped"}), "push") != 0

    @pytest.mark.parametrize("event", ["pull_request", "push", "workflow_dispatch"])
    @pytest.mark.parametrize("bad", ["skipped", "failure", "cancelled"])
    def test_the_shared_ci_must_have_succeeded(self, bad: str, event: str) -> None:
        assert _gate(_all(shared=bad), event) != 0

    @pytest.mark.parametrize("job", ["changes", "adopted", "tree-wide"])
    def test_unfilterable_jobs_may_not_be_skipped(self, job: str) -> None:
        assert _gate(_all(**{job: "skipped"})) != 0

    @pytest.mark.parametrize("bad", ["failure", "cancelled"])
    def test_failed_or_cancelled_fails(self, bad: str) -> None:
        for job in _all():
            assert _gate(_all(**{job: bad})) != 0, job


def _script_list(name: str) -> set[str]:
    match = re.search(rf'^{name}="([^"]*)"', SCRIPT.read_text(encoding="utf-8"), re.MULTILINE)
    assert match, name
    return set(match.group(1).split())


def _table() -> dict[str, str]:
    """Variable name -> scope, from the variable tables of platform-setup.md (read only)."""
    text = (REPO / "wiki" / "platform-setup.md").read_text(encoding="utf-8")
    text = text.split("Not wired up yet")[0]
    out: dict[str, str] = {}
    for table in re.findall(r"(?:^\|.*\n)+", text, re.MULTILINE):
        head, *rows = [[c.strip() for c in row[1:-1].split("|")] for row in table.splitlines()]
        for cells in rows:
            if "Where to set it" in head:
                # "variable or secret, environment ...": the kind, then the scope
                kind, _, scope = cells[head.index("Where to set it")].partition(", ")
            elif "Scope" in head:
                kind, scope = cells[head.index("Kind")], cells[head.index("Scope")]
            else:
                break
            if kind in {"variable", "variable or secret"}:
                for name in re.findall(r"`([A-Z][A-Z0-9_]+)`", cells[0]):
                    out[name] = scope
    return out


def test_script_variable_lists_match_the_platform_setup_table() -> None:
    table = _table()
    repo_vars, env_vars = _script_list("REPO_VARS"), _script_list("ENV_VARS")
    repo_scoped = {n for n, scope in table.items() if "repository" in scope}
    # The opt-in `preview` and `drift-<env>` environments are created by hand, not by the script
    # (not among its ENVS).
    env_scoped = {
        n
        for n, scope in table.items()
        if "environment" in scope and "`preview`" not in scope and "`drift-" not in scope
    }
    assert "PREVIEW_DOMAIN" in set(table) - env_scoped
    assert {"DRIFT_WIF_PROVIDER", "DRIFT_SA"} <= set(table) - env_scoped
    assert repo_scoped <= repo_vars
    assert env_scoped <= env_vars
    assert repo_vars <= set(table)
    assert env_vars <= set(table)


def test_script_required_check_equals_the_doc_list() -> None:
    script = SCRIPT.read_text(encoding="utf-8")
    check = re.search(r'^REQUIRED_CHECK="([^"]*)"', script, re.MULTILINE)
    assert check
    assert _listed("Required status checks") == [check.group(1)]
