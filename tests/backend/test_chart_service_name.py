# your-service-name — adaptable service template (see wiki/getting-started.md)
"""The chart names each release's limits and traces after its objects, so that two releases that
share a Redis or a trace backend do not mix."""

from __future__ import annotations

import os
import subprocess
from typing import Any

import pytest
import yaml

from tests.backend.test_chart_production_guard import CHART, IDENTITY, find_helm, require_helm

TRACING = (
    *("--set", "observability.tracing.enabled=true"),
    *("--set", "observability.tracing.endpoint=http://collector:4318"),
)


@pytest.fixture(scope="module")
def helm() -> str:
    return require_helm(find_helm(), ci=bool(os.environ.get("CI")))


def _template(helm: str, release: str, *args: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [helm, "template", release, str(CHART), *IDENTITY, "-n", "ns", *args],
        capture_output=True,
        text=True,
        check=False,
    )


def _envs(helm: str, release: str, *args: str) -> dict[str, dict[str, Any]]:
    """The env of every container that has SERVICE_NAME or is a backend one, by workload/name."""
    result = _template(helm, release, *args)
    assert result.returncode == 0, result.stderr
    out = {}
    for doc in filter(None, yaml.safe_load_all(result.stdout)):
        if doc["kind"] == "Deployment":
            for c in doc["spec"]["template"]["spec"]["containers"]:
                env = {e["name"]: e.get("value") for e in c.get("env", [])}
                out[f"{doc['metadata']['name']}/{c['name']}"] = env
    return out


@pytest.mark.parametrize(
    ("release", "args", "name"),
    [
        ("shop", (), "shop"),
        ("billing", (), "billing"),
        ("shop", ("--set", "fullnameOverride=old-shop"), "old-shop"),
    ],
)
def test_the_backend_gets_the_releases_object_name(
    helm: str, release: str, args: tuple[str, ...], name: str
) -> None:
    env = _envs(helm, release, *args)[f"{name}-backend/backend"]
    assert env["SERVICE_NAME"] == name
    assert "OTEL_SERVICE_NAME" not in env  # the backend falls back to SERVICE_NAME


def test_a_tracing_service_name_still_wins(helm: str) -> None:
    args = (*TRACING, "--set", "observability.tracing.serviceName=traces")
    env = _envs(helm, "shop", *args)["shop-backend/backend"]
    assert (env["SERVICE_NAME"], env["OTEL_SERVICE_NAME"]) == ("shop", "traces")


def test_a_config_service_name_is_refused(helm: str) -> None:
    """The env var the chart renders beats envFrom: a config copy would be silently ignored."""
    result = _template(helm, "shop", "--set", "config.SERVICE_NAME=other")
    assert result.returncode != 0
    assert "config.SERVICE_NAME must not be set" in result.stderr
