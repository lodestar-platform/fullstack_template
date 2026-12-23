"""The live workflow: full stack on the runner, advisory on PRs, blocking elsewhere."""

from __future__ import annotations

import re
from typing import Any, cast

from tests.supply_chain._workflows import WORKFLOWS, all_files, failure_uploads, steps_of, workflow
from tests.utils.template_tree import HAS_ASTRO, kept, needs_astro

PROXY_VARS = re.compile(r"\b(NO_PROXY|HTTP_PROXY|HTTPS_PROXY|ALL_PROXY)\b", re.IGNORECASE)


def _live() -> dict[str, Any]:
    return workflow("reusable-live.yml")


def _live_job() -> dict[str, Any]:
    return cast("dict[str, Any]", _live()["jobs"]["live"])


def _runs(doc: dict[str, Any]) -> str:
    return "\n".join(s.get("run", "") for s in steps_of(doc))


def test_live_is_a_call_only_workflow() -> None:
    assert set(_live()["on"]) == {"workflow_call"}


def test_advisory_on_pull_requests_blocking_elsewhere() -> None:
    job = _live_job()
    assert job["continue-on-error"] == "${{ github.event_name == 'pull_request' }}"
    warn = [s for s in job["steps"] if "::warning title=Live suites" in s.get("run", "")]
    assert len(warn) == 1
    assert warn[0]["if"] == "failure() && github.event_name == 'pull_request'"
    assert "live suite failed (advisory on PRs)" in warn[0]["run"]
    assert "GITHUB_STEP_SUMMARY" in warn[0]["run"]


def _astro_job() -> dict[str, Any]:
    return cast("dict[str, Any]", _live()["jobs"]["live-astro"])


def test_live_is_gated_on_backend_or_frontend_changes() -> None:
    job = workflow("ci.yml")["jobs"]["live"]
    assert job["uses"] == "./.github/workflows/reusable-live.yml"
    assert "changes" in job["needs"]
    cond = job["if"]
    assert "needs.changes.outputs.backend == 'true'" in cond
    assert "needs.changes.outputs.frontend == 'true'" in cond
    assert ("needs.changes.outputs.frontend_astro == 'true'" in cond) is HAS_ASTRO
    assert "||" in cond
    # A skipped gate (its paths did not change) must not stop the live job, but a failed or
    # cancelled one must.
    assert cond.startswith("${{ !cancelled() && ")
    assert "!contains(needs.*.result, 'failure')" in cond
    assert set(job["needs"]) == set(kept(("changes", "backend", "frontend", "frontend-astro")))
    assert "success" not in cond, "requiring success would skip the job whenever a gate is skipped"


def test_each_frontend_has_its_own_suites_and_a_change_to_one_runs_only_those() -> None:
    call = workflow("ci.yml")["jobs"]["live"]["with"]
    assert (
        call["nextjs"] == "${{ needs.changes.outputs.backend == 'true' || "
        "needs.changes.outputs.frontend == 'true' }}"
    )
    astro = "needs.changes.outputs.backend == 'true'" + (
        " || needs.changes.outputs.frontend_astro == 'true'" if HAS_ASTRO else ""
    )
    assert call["astro"] == "${{ " + astro + " }}"
    inputs = _live()["on"]["workflow_call"]["inputs"]
    assert {k: (v["type"], v["default"]) for k, v in inputs.items()} == {
        "nextjs": ("boolean", True),
        "astro": ("boolean", True),
    }
    assert _live_job()["if"] == "inputs.nextjs"
    if HAS_ASTRO:
        assert _astro_job()["if"] == "inputs.astro"


@needs_astro
def test_the_static_frontend_job_runs_the_image_behind_the_edge_router_and_always_stops_it() -> (
    None
):
    job = _astro_job()
    runs = "\n".join(s.get("run", "") for s in job["steps"])
    assert job["env"]["FRONTEND_KIND"] == "astro"
    assert job["continue-on-error"] == "${{ github.event_name == 'pull_request' }}"
    assert job["permissions"] == {"contents": "read"}
    # The image is built into the local daemon: nothing is pushed or signed in a pull request.
    assert "docker build --file Dockerfile.frontend-astro" in runs
    for forbidden in ("docker push", "docker login", "cosign", "--cache-to", "--push"):
        assert forbidden not in runs, forbidden
    # As in the cluster: read-only root, a writable /tmp, no capabilities; the entrypoint runs only
    # the backend.
    assert "--read-only --tmpfs /tmp --cap-drop ALL" in runs
    assert "infra/runtime/entrypoint.sh --mode backend" in runs
    # The router routes like the chart's edge.routes and takes the stack's public port.
    assert "python -m tests.utils.edge_router" in runs
    assert '"/api=127.0.0.1:${BACKEND_PORT:-8000}"' in runs
    assert '"/=127.0.0.1:${FRONTEND_UPSTREAM_PORT:-3001}"' in runs
    assert 'PUBLIC_PORT="${FRONTEND_PORT:-3000}" make live-test' in runs
    csp = next(s for s in job["steps"] if s.get("name") == "Browser CSP suite (Playwright)")
    assert 'E2E_TARGET_URL="http://127.0.0.1:${FRONTEND_PORT:-3000}"' in csp["run"]
    assert csp["run"].endswith("e2e/csp.spec.ts")
    stop = next(s for s in job["steps"] if s.get("name") == "Stop the stack")
    assert stop["if"] == "always()"
    for needle in (
        "docker rm --force frontend-astro-live",
        "router.pid",
        "scripts/ci/stop-stack.sh stack.pid",
    ):
        assert needle in stop["run"], needle
    for port in ("BACKEND_PORT", "FRONTEND_PORT", "FRONTEND_UPSTREAM_PORT", "METRICS_PORT"):
        assert f"${{{port}:-" in stop["run"], port


@needs_astro
def test_the_static_frontend_job_uploads_reports_only_on_failure() -> None:
    ups = failure_uploads(_astro_job())
    assert len(ups) == 1
    assert "frontend-astro/test-results" in ups[0]["with"]["path"]
    every = [
        s
        for s in _astro_job()["steps"]
        if str(s.get("uses", "")).startswith("actions/upload-artifact@")
    ]
    assert every == ups


def test_live_calls_the_make_target_and_the_pnpm_script() -> None:
    runs = _runs(_live())
    assert "make live-test" in runs
    assert "pnpm run test:e2e" in runs
    assert "pytest" not in runs
    assert "playwright test" not in runs


def test_live_starts_the_stack_through_the_entrypoint_and_always_stops_it() -> None:
    job = _live_job()
    runs = _runs(_live())
    assert "infra/runtime/entrypoint.sh" in runs
    assert "wait_for_service.py" in runs
    stop = [s for s in job["steps"] if "stop-stack.sh" in s.get("run", "")]
    assert stop
    assert all(s.get("if") == "always()" for s in stop)
    names = [s.get("name") for s in job["steps"]]
    assert names.index(stop[0]["name"]) > names.index("Start the stack")
    # The stop is the shared script (bats: stop-stack.bats): it kills the process group the start
    # step made when the entrypoint outlives its wait, and fails on a taken port. No copy here.
    assert "setsid ./infra/runtime/entrypoint.sh" in runs
    assert "scripts/ci/stop-stack.sh stack.pid" in stop[0]["run"]
    for name, other in _live()["jobs"].items():
        for step in other["steps"]:
            if step.get("name") == "Stop the stack":
                for copied in ("kill -KILL", "::warning", "::error", "ss -Htln", "seq 60"):
                    assert copied not in step["run"], (name, copied)
    for port in ("BACKEND_PORT", "FRONTEND_PORT", "METRICS_PORT"):
        assert f"${{{port}:-" in stop[0]["run"], port


def test_live_uses_no_literal_ports() -> None:
    # A port may appear only as the default of an env expansion, ${NAME_PORT:-default}.
    bare = re.sub(r"\$\{\w+:-[^}]*\}", "", _runs(_live()))
    assert not re.search(r"\b(8000|3000|3001)\b", bare)


def test_no_self_hosted_runner_anywhere() -> None:
    for path in all_files():
        assert "self-hosted" not in path.read_text(encoding="utf-8"), path.name


def test_no_proxy_workarounds_anywhere() -> None:
    for path in all_files():
        assert not PROXY_VARS.search(path.read_text(encoding="utf-8")), path.name


def test_every_workflow_job_runs_on_the_hosted_image() -> None:
    # The per-platform jobs take their runner from the manifest's platform-to-runner map.
    from_manifest = {
        ("ci.yml", "images"),
        ("reusable-build.yml", "build"),
        ("reusable-build.yml", "image-checks"),
    }
    for path in WORKFLOWS.glob("*.yml"):
        for name, job in workflow(path.name)["jobs"].items():
            if "uses" in job:
                continue
            if (path.name, name) in from_manifest:
                assert job["runs-on"] == "${{ matrix.runner }}", f"{path.name}:{name}"
            else:
                assert job["runs-on"] == "ubuntu-24.04", f"{path.name}:{name}"


def test_live_needs_no_web_server_and_stamps_the_build_version() -> None:
    """The stack is backend + frontend (no web server to install); one version on build and test."""
    job = _live_job()
    assert not re.search(r"nginx|envsubst|gettext-base", _runs(_live()), re.IGNORECASE)
    assert job["env"]["NEXT_DEPLOYMENT_ID"] == "live-test"


def test_playwright_reports_upload_only_on_failure() -> None:
    ups = failure_uploads(_live_job())
    assert len(ups) == 1
    path = ups[0]["with"]["path"]
    assert "frontend-nextjs/test-results" in path
    assert "frontend-nextjs/playwright-report" in path
    # No other upload may exist: every artifact step of the live job is failure-only.
    every = [
        s
        for s in _live_job()["steps"]
        if str(s.get("uses", "")).startswith("actions/upload-artifact@")
    ]
    assert every == ups


def test_the_backend_live_suite_targets_the_frontend_as_the_public_port() -> None:
    """test_full_stack.py skips without PUBLIC_PORT; the job must not leave it skipped."""
    step = next(s for s in _live_job()["steps"] if s.get("name") == "Backend live suite")
    assert 'PUBLIC_PORT="${FRONTEND_PORT:-3000}"' in step["run"]
