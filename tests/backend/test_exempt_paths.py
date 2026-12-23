# your-service-name — adaptable service template (see wiki/getting-started.md)
"""The probe and metrics paths the limiter and the host check skip are the ones the chart uses."""

from __future__ import annotations

import os
import re

import pytest

from app.backend import paths
from app.utils.versioning_api import DEFAULT_API_VERSION
from tests.backend.test_chart_pod_security import pod_specs, render
from tests.backend.test_chart_production_guard import CHART, find_helm, require_helm


def _paths(template: str) -> list[str]:
    text = (CHART / "templates" / template).read_text(encoding="utf-8")
    return re.findall(r"^\s*path:\s*(/\S*)\s*$", text, re.MULTILINE)


def test_the_chart_probe_paths_are_exempt() -> None:
    """The rendered probes: the deployment takes its paths from the chart's helpers."""
    helm = require_helm(find_helm(), ci=bool(os.environ.get("CI")))
    pods = pod_specs(render(helm, "values.yaml"))
    container = pods["Deployment/svc-backend"][0]["containers"][0]
    probes = [
        container[k]["httpGet"]["path"] for k in ("startupProbe", "readinessProbe", "livenessProbe")
    ]
    assert len(probes) >= 3, probes  # startup, readiness, liveness  # noqa: PLR2004
    assert set(probes) <= paths.exempt_paths(DEFAULT_API_VERSION)


@pytest.mark.parametrize("template", ["servicemonitor.yaml", "podmonitoring.yaml"])
def test_the_chart_scrapes_the_metrics_server_not_an_api_route(template: str) -> None:
    """/metrics is served by the launcher's metrics server (its own port), so it is not exempt."""
    assert _paths(template) == ["/metrics"]
    assert "/metrics" not in paths.exempt_paths(DEFAULT_API_VERSION)


def test_only_exact_paths_are_exempt() -> None:
    exempt = paths.exempt_paths(DEFAULT_API_VERSION)
    assert "/api/v1/items/metrics" not in exempt
    assert "/x/health" not in exempt


def test_the_csp_report_path_is_built_once_and_is_rate_limit_exempt() -> None:
    path = paths.csp_report_path(DEFAULT_API_VERSION)
    assert path == f"/api/{DEFAULT_API_VERSION}/csp-report"
    assert path in paths.rate_limit_exempt_paths(DEFAULT_API_VERSION)
    assert path not in paths.exempt_paths(DEFAULT_API_VERSION)
