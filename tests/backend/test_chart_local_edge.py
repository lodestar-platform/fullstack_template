"""values.local.yaml keeps the chart's default edge: CI's kind cluster has the Gateway API and
uses these values for its tests, so they must render the HTTPRoute. A laptop cluster has none:
k8s-env.sh sets edge.mode=tunnel for --env local (tests/scripts/k8s-env.bats)."""

from __future__ import annotations

import os
from pathlib import Path

import pytest
import yaml

from tests.backend.test_chart_pod_security import render
from tests.backend.test_chart_production_guard import find_helm, require_helm

VALUES = Path(__file__).resolve().parents[2] / "charts/your-service-name/values.local.yaml"


@pytest.fixture(scope="module")
def helm() -> str:
    return require_helm(find_helm(), ci=bool(os.environ.get("CI")))


def test_the_local_values_set_no_edge_mode() -> None:
    edge = yaml.safe_load(VALUES.read_text(encoding="utf-8")).get("edge", {})
    assert "mode" not in edge


def test_the_local_values_render_the_httproute_for_kind(helm: str) -> None:
    kinds = {d["kind"] for d in render(helm, "values.local.yaml")}
    assert "HTTPRoute" in kinds


def test_edge_mode_tunnel_on_top_of_the_local_values_renders_no_edge_object(helm: str) -> None:
    kinds = {d["kind"] for d in render(helm, "values.local.yaml", "--set", "edge.mode=tunnel")}
    assert not kinds & {"HTTPRoute", "Ingress"}
