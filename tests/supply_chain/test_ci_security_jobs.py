"""The security scans that stay here: the release's vulnerability scan, and where images are pushed.

The source-level scans are the shared CI's (tests/supply_chain/test_workflows_shared_ci.py).
"""

from __future__ import annotations

from tests.supply_chain._workflows import every_step, workflow

BLOCKING = {"codeql", "dependency-review", "gitleaks"}


# --- image operations stay on protected refs ---------------------------------


def test_image_operations_never_run_on_pull_requests() -> None:
    # Build, push and signing are the shared CI's, called by release.yml, which triggers on main
    # and v* only; no workflow here builds a pushed image or logs in to a registry.
    release = workflow("release.yml")
    assert set(release["on"]) == {"push"}
    assert release["on"]["push"] == {"branches": ["main"], "tags": ["v*"]}
    for name, step in every_step():
        uses = str(step.get("uses", ""))
        assert not uses.startswith(("docker/build-push-action@", "docker/login-action@")), (
            name,
            uses,
        )
