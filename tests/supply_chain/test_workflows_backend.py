"""ci.yml as a whole, every workflow's permissions and pins, and the setup actions."""

from __future__ import annotations

import re
from pathlib import Path
from typing import Any

import pytest

from tests.supply_chain._changes import outputs_for
from tests.supply_chain._expr import Unsupported, condition, evaluate, interpolate
from tests.supply_chain._workflows import (
    ACTIONS,
    REPO,
    WORKFLOWS,
    all_files,
    load,
    steps_of,
    unpinned_uses,
    workflow,
)


def test_ci_triggers_and_concurrency() -> None:
    ci = workflow("ci.yml")
    assert set(ci["on"]) == {"pull_request", "push", "workflow_dispatch"}
    assert ci["on"]["push"]["branches"] == ["main"]
    assert ci["on"]["push"]["tags"] == ["v*"]
    assert "pull_request" in str(ci["concurrency"]["cancel-in-progress"])


def _pr(
    number: int | None,
    *,
    state: str = "open",
    merged: bool = False,
    base: str = "main",
) -> dict[str, Any]:
    return {"number": number, "state": state, "merged": merged, "base": {"ref": base}}


def _context(event: str, ref: str, pull_request: dict[str, Any] | None = None) -> dict[str, Any]:
    """The `github` context of one event; every field a guard could read."""
    payload: dict[str, Any] = {"repository": {"default_branch": "main"}}
    if pull_request is not None:
        payload["pull_request"] = pull_request
    github = {"workflow": "CI", "event_name": event, "ref": ref, "run_id": 99, "event": payload}
    return {"github": github}


# name -> (context, whether ci.yml's jobs run)
SCENARIOS = {
    "open pull request": (_context("pull_request", "refs/pull/7/merge", _pr(7)), True),
    "closed, unmerged pull request": (
        _context("pull_request", "refs/pull/7/merge", _pr(7, state="closed")),
        True,
    ),
    "merged into the default branch": (
        _context("pull_request", "refs/heads/main", _pr(7, state="closed", merged=True)),
        False,
    ),
    "merged into another branch": (
        _context(
            "pull_request",
            "refs/heads/release",
            _pr(7, state="closed", merged=True, base="release"),
        ),
        True,
    ),
    "push to main": (_context("push", "refs/heads/main"), True),
    "tag push": (_context("push", "refs/tags/v1.2.3"), True),
    "dispatch": (_context("workflow_dispatch", "refs/heads/main"), True),
}


def _group(context: dict[str, Any]) -> str:
    return interpolate(workflow("ci.yml")["concurrency"]["group"], context)


def test_ci_concurrency_group_is_never_shared_by_a_pull_request_and_a_push() -> None:
    open7 = _group(_context("pull_request", "refs/pull/7/merge", _pr(7)))
    open7_again = _group(_context("pull_request", "refs/pull/7/merge", _pr(7, state="closed")))
    open8 = _group(_context("pull_request", "refs/pull/8/merge", _pr(8)))
    merged7 = _group(SCENARIOS["merged into the default branch"][0])
    no_number = _group(_context("pull_request", "refs/pull/7/merge", _pr(None)))
    others = [_group(SCENARIOS[n][0]) for n in ("push to main", "tag push", "dispatch")]
    assert open7 == open7_again
    assert len({open7, open8, merged7}) == len([open7, open8, merged7]), (
        "a merged pull request's event cancels no open run"
    )
    assert no_number.endswith("99"), "an empty number falls back to the run id"
    assert not {open7, open8, merged7, no_number} & set(others)
    assert others[0] != others[1]
    assert others[0] == others[2], "a dispatch on main shares the push group, as before"


def test_ci_cancels_only_pull_request_runs() -> None:
    expected = {
        "open pull request": True,
        "merged into the default branch": True,
        "push to main": False,
        "tag push": False,
        "dispatch": False,
    }
    cancel = workflow("ci.yml")["concurrency"]["cancel-in-progress"]
    for name, want in expected.items():
        assert (interpolate(cancel, SCENARIOS[name][0]) == "true") is want, name


def _job_runs(jobs: dict[str, Any], name: str, context: dict[str, Any]) -> bool:
    """Whether a job runs: its needs ran (unless `if:` calls a status function) and `if:` holds."""
    job = jobs[name]
    needs = job.get("needs", [])
    needs = [needs] if isinstance(needs, str) else needs
    ran = {n: _job_runs(jobs, n, context) for n in needs}
    needs_ctx = {
        n: {"result": "success" if r else "skipped", "outputs": dict.fromkeys(_OUTPUTS, "true")}
        for n, r in ran.items()
    }
    ctx = {**context, "needs": needs_ctx}
    cond = job.get("if")
    if cond is not None and re.search(r"always\(\)|cancelled\(\)", str(cond)):
        return condition(cond, ctx)
    return all(ran.values()) and condition(cond, ctx)


_OUTPUTS = (
    "backend",
    "frontend",
    "frontend_astro",
    "pins",
    "images",
    "kind",
    "docs",
    "renovate",
    "loop",
)


def test_ci_jobs_run_or_skip_by_scenario() -> None:
    """A label change after the merge into the default branch runs nothing; every other event runs
    every job (image-plan, images and kind only for a pull request). The `if:` of every job is
    evaluated from the YAML, with every path filter true."""
    jobs = workflow("ci.yml")["jobs"]
    pull_request_only = {"image-plan", "images", "kind"}
    for name, (context, runs) in SCENARIOS.items():
        is_pr = context["github"]["event_name"] == "pull_request"
        ran = {j for j in jobs if _job_runs(jobs, j, context)}
        want = set(jobs) - (set() if is_pr else pull_request_only) if runs else set()
        assert ran == want, name


def test_a_closed_unmerged_pull_request_never_skips_ci_ok() -> None:
    """A skipped `CI OK` counts as passed for a required check. If a label event on a closed,
    unmerged pull request skipped it, the failing head commit would carry a passing `CI OK` and the
    pull request could be reopened and merged before the new run reports. Only a pull request
    merged into the default branch, which can never be reopened, may skip. One merged into another
    branch must run: its head commit may be the head of another pull request into the default
    branch, which would otherwise merge with a skipped (passing) `CI OK`."""
    jobs = workflow("ci.yml")["jobs"]
    for name in ("closed, unmerged pull request", "merged into another branch"):
        assert _job_runs(jobs, "ci-ok", SCENARIOS[name][0]), name
    assert not _job_runs(jobs, "ci-ok", SCENARIOS["merged into the default branch"][0])
    assert "always()" in jobs["ci-ok"]["if"], "it must still judge the jobs it needs"


def test_the_evaluator_refuses_what_it_does_not_know() -> None:
    ctx = {"github": {"event_name": "Push"}}
    assert evaluate("github.event_name == 'push'", ctx) is True, "strings compare ignoring case"
    assert evaluate("false || true", ctx) is True
    for text in (
        "!github.x == 'a'",
        "github.x ~ 1",
        "toJSON(github)",
        "a <= 1",
        "github.nothing == false",  # null against a boolean: GitHub coerces, so say so
        "format('{0}' 'x')",  # a missing comma
        "unknown.event_name",
    ):
        with pytest.raises(Unsupported):
            evaluate(text, ctx)


def test_no_job_of_ci_yml_is_softened() -> None:
    for job_name, job in workflow("ci.yml")["jobs"].items():
        assert "continue-on-error" not in job, job_name
    for step in steps_of(workflow("ci.yml")):
        assert "continue-on-error" not in step, step.get("name")


def test_setup_backend_pins_no_floating_tool() -> None:
    text = (ACTIONS / "setup-backend" / "action.yml").read_text(encoding="utf-8")
    assert "--upgrade" not in text


def _setup_backend_steps() -> list[dict[str, Any]]:
    return steps_of(load(ACTIONS / "setup-backend" / "action.yml"))


def test_setup_backend_installs_the_pinned_uv_and_the_locked_set() -> None:
    steps = _setup_backend_steps()
    runs = [s.get("run", "") for s in steps]
    joined = "\n".join(runs)
    assert "scripts/tools.sh install uv" in joined
    assert "pip install" not in joined
    assert not any("setup-uv" in s.get("uses", "") for s in steps), "no third-party uv action"
    check = joined.index("uv lock --check")
    assert check < joined.index("uv sync --locked"), "a stale lock must fail before the install"
    sync = next(s for s in steps if "uv sync --locked" in s.get("run", ""))
    assert sync["env"]["UV_PYTHON_DOWNLOADS"] == "never"
    assert "--python" in sync["run"]
    assert "--no-dev" not in sync["run"], "the dev group is installed"


def test_setup_backend_caches_the_uv_cache_keyed_on_the_lock_and_python() -> None:
    steps = _setup_backend_steps()
    restore = next(s for s in steps if "actions/cache/restore" in s.get("uses", ""))
    assert "hashFiles('uv.lock')" in restore["with"]["key"]
    assert "inputs.python-version" in restore["with"]["key"]
    names = [s.get("run", "") or s.get("uses", "") for s in steps]
    prune = next(i for i, n in enumerate(names) if "uv cache prune --ci" in n)
    save = next(i for i, n in enumerate(names) if "actions/cache/save" in n)
    assert prune < save
    for step in (steps[prune], steps[save]):
        assert "github.ref == 'refs/heads/main'" in step["if"]
        assert "github.event_name == 'push'" in step["if"]


def test_the_backend_path_filter_includes_the_lock(tmp_path: Path) -> None:
    assert outputs_for(tmp_path, ["uv.lock"])["uv.lock"]["backend"] == "true"


def test_every_workflow_has_permissions_and_concurrency() -> None:
    for path in sorted(WORKFLOWS.glob("*.yml")):
        wf = load(path)
        assert wf["permissions"] in ({}, {"contents": "read"}), path.name
        if path.name == "preview.yml":
            # Its groups sit on the cluster jobs: a workflow-level one lets a run whose jobs all
            # skip drop a pending deploy or cleanup (tests/supply_chain/test_workflows_preview.py).
            assert "concurrency" not in wf
            assert all("concurrency" in wf["jobs"][j] for j in ("deploy", "cleanup", "sweep"))
        elif set(wf["on"]) != {"workflow_call"}:
            assert "concurrency" in wf, path.name


# The only write grants any workflow job may hold: (workflow, job, permission).
WRITE_ALLOWLIST = {
    ("reusable-build.yml", "build", "packages"),
    ("reusable-build.yml", "merge", "packages"),
    ("reusable-build.yml", "grype", "security-events"),
    # Keyless signing and attestations: the reusable build workflow and its caller (the union).
    ("reusable-build.yml", "sign-attest", "packages"),
    ("reusable-build.yml", "sign-attest", "id-token"),
    ("reusable-build.yml", "sign-attest", "attestations"),
    ("reusable-build.yml", "attest-sbom", "packages"),
    ("reusable-build.yml", "attest-sbom", "id-token"),
    ("reusable-build.yml", "attest-sbom", "attestations"),
    # The chart: pushed, signed and attested on a v* tag in its own workflow, and its caller.
    ("reusable-chart-release.yml", "chart", "packages"),
    ("reusable-chart-release.yml", "chart", "id-token"),
    ("reusable-chart-release.yml", "chart", "attestations"),
    ("release.yml", "chart", "packages"),
    ("release.yml", "chart", "id-token"),
    ("release.yml", "chart", "attestations"),
    ("release.yml", "images", "packages"),
    ("release.yml", "images", "security-events"),
    ("release.yml", "images", "id-token"),
    ("release.yml", "images", "attestations"),
    ("ci.yml", "shared", "security-events"),
    ("security.yml", "security", "security-events"),
    ("dast.yml", "dast", "security-events"),
    # OpenSSF Scorecard: SARIF upload and the OIDC token that authenticates published results.
    ("scorecard.yml", "analysis", "security-events"),
    ("scorecard.yml", "analysis", "id-token"),
    # Workload Identity Federation: only the jobs that log in to the cluster, each behind an
    # environment.
    ("release.yml", "deploy", "id-token"),
    ("deploy.yml", "deploy-dev", "id-token"),
    ("deploy.yml", "deploy-qa", "id-token"),
    ("deploy.yml", "deploy-prod", "id-token"),
    ("deploy-ops.yml", "ops", "id-token"),
    ("preview.yml", "deploy", "id-token"),
    ("preview.yml", "cleanup", "id-token"),
    ("preview.yml", "sweep", "id-token"),
    # The weekly re-scan: only its report job writes, and only issues.
    ("rescan.yml", "report", "issues"),
    # The weekly live drift: the read-only drift identity's login, and the report job's issues.
    ("drift.yml", "drift", "id-token"),
    ("drift.yml", "report", "issues"),
    # The optional AI reviewer: its comments (pull requests, and the issues API for replies).
    ("pr-agent.yml", "review", "pull-requests"),
    ("pr-agent.yml", "review", "issues"),
    # The docs site: only its deploy job publishes to Pages, behind the github-pages environment.
    ("docs-site.yml", "deploy", "pages"),
    ("docs-site.yml", "deploy", "id-token"),
}


# The only non-contents read grants: (workflow, job, permission, level).
READ_ALLOWLIST = {
    ("reusable-build.yml", "sbom", "packages", "read"),
    ("reusable-build.yml", "image-checks", "packages", "read"),
    ("dast.yml", "dast", "actions", "read"),
    ("dast.yml", "dast", "packages", "read"),
    ("scorecard.yml", "analysis", "actions", "read"),
    ("rescan.yml", "collect", "actions", "read"),
    ("release.yml", "deploy", "actions", "read"),
    ("deploy.yml", "prod-gate", "actions", "read"),
    ("rescan.yml", "collect", "deployments", "read"),
    ("rescan.yml", "scan", "packages", "read"),
    # The live drift: what each environment's deployment applied (as rescan_collect.py reads it).
    ("drift.yml", "collect", "actions", "read"),
    ("drift.yml", "collect", "deployments", "read"),
    # The previews: the digests dev runs (rescan_collect.py --deployed), and the open pull requests.
    ("preview.yml", "digests", "actions", "read"),
    ("preview.yml", "digests", "deployments", "read"),
    ("preview.yml", "open-prs", "pull-requests", "read"),
    # The PR-Agent gate: the head repository of a commented pull request (forks are skipped).
    ("pr-agent.yml", "gate", "pull-requests", "read"),
    # The docs site: whether Pages is enabled, so the deploy is skipped when it is not.
    ("docs-site.yml", "pages", "pages", "read"),
}


# The one job that holds contents: write: it creates the draft release and uploads its assets.
CONTENTS_WRITE = ("release.yml", "release-assets")


def test_no_job_grants_write() -> None:
    for path in sorted(WORKFLOWS.glob("*.yml")):
        for name, job in load(path)["jobs"].items():
            perms = dict(job["permissions"])
            contents = "write" if (path.name, name) == CONTENTS_WRITE else "read"
            assert perms.pop("contents") == contents, (path.name, name)
            for perm, level in perms.items():
                if (path.name, name, perm, level) in READ_ALLOWLIST:
                    continue
                assert level == "write", (path.name, name, perm)
                assert (path.name, name, perm) in WRITE_ALLOWLIST, (path.name, name, perm)
            if "uses" not in job:
                assert isinstance(job["timeout-minutes"], int), (path.name, name)
                # The per-platform jobs take their runner from the manifest's runners map.
                native = (path.name, name) in {
                    ("reusable-build.yml", "build"),
                    ("reusable-build.yml", "image-checks"),
                }
                expected = "${{ matrix.runner }}" if native else "ubuntu-24.04"
                assert job["runs-on"] == expected, (path.name, name)


def test_checkout_does_not_persist_credentials() -> None:
    for path in all_files():
        for step in steps_of(load(path)):
            if str(step.get("uses", "")).startswith("actions/checkout@"):
                assert step["with"]["persist-credentials"] is False, path.name


def test_every_third_party_action_is_sha_pinned() -> None:
    for path in all_files():
        assert unpinned_uses(path) == [], path.name


def test_fork_safety() -> None:
    for path in all_files():
        assert "pull_request_target" not in path.read_text(encoding="utf-8"), path.name
        for step in steps_of(load(path)):
            assert not re.search(r"\$\{\{\s*secrets\.", str(step.get("run", ""))), (
                path.name,
                step.get("name"),
            )


def test_setup_frontend_reads_the_node_pin() -> None:
    action = load(ACTIONS / "setup-frontend" / "action.yml")
    text = (ACTIONS / "setup-frontend" / "action.yml").read_text(encoding="utf-8")
    assert "mise.toml" in text
    assert "{0}/pnpm-lock.yaml" in text
    assert "inputs.directory" in text
    assert "pnpm install --frozen-lockfile" in text
    assert "scripts/tools.sh install pnpm" in text
    assert action["description"]


def test_zizmor_disables_only_self_repository() -> None:
    rules = load(REPO / ".github" / "zizmor.yml")["rules"]
    disabled = {name for name, cfg in rules.items() if cfg.get("disable")}
    assert disabled == {"self-repository"}
    # The one scoped exception: dangerous-triggers is ignored for dast.yml alone, never disabled.
    assert rules["dangerous-triggers"] == {"ignore": ["dast.yml"]}
    # unpinned-uses takes tags for the shared CI's offered workflows alone (test_shared_callers.py).
    assert set(rules) == {"self-repository", "dangerous-triggers", "unpinned-uses"}
