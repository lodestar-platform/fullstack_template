"""The security scans that stay here: the release's vulnerability scan, and where images are pushed.

The source-level scans are the shared CI's (tests/supply_chain/test_workflows_shared_ci.py).
"""

from __future__ import annotations

from tests.supply_chain._workflows import every_step, workflow

BLOCKING = {"codeql", "dependency-review", "gitleaks"}


def test_the_release_vulnerability_scan_cannot_be_softened() -> None:
    job = workflow("reusable-build.yml")["jobs"]["grype"]
    assert "continue-on-error" not in job
    assert all(
        "continue-on-error" not in s
        for s in job["steps"]
        if "upload-sarif" not in s.get("uses", "")
    )


# --- image operations stay on protected refs ---------------------------------


def test_image_operations_never_run_on_pull_requests() -> None:
    # Build, push and signing exist only in reusable-build.yml (and the chart's in
    # reusable-chart-release.yml), called by release.yml, which triggers on main and v* only;
    # the one other registry login (dast.yml) is reached by workflow_run/dispatch, never by a
    # pull request.
    release = workflow("release.yml")
    assert set(release["on"]) == {"push"}
    assert release["on"]["push"] == {"branches": ["main"], "tags": ["v*"]}
    assert "pull_request" not in workflow("dast.yml")["on"]
    for name, step in every_step():
        uses = str(step.get("uses", ""))
        if uses.startswith("docker/build-push-action@"):
            assert name == "reusable-build.yml", (name, uses)
        if uses.startswith("docker/login-action@"):
            assert name in {"reusable-build.yml", "reusable-chart-release.yml", "dast.yml"}, (
                name,
                uses,
            )
