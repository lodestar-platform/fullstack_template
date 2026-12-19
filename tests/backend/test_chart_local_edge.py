# your-service-name — adaptable service template (see wiki/getting-started.md)
"""The local values render no edge object: a laptop cluster has no Gateway API, so an HTTPRoute
would stop helm. k8s-env.sh and e2e.sh both read this from values.local.yaml."""

from __future__ import annotations

import os

import pytest

from tests.backend.test_chart_pod_security import render
from tests.backend.test_chart_production_guard import find_helm, require_helm

EDGE_KINDS = {"HTTPRoute", "Ingress"}


@pytest.fixture(scope="module")
def helm() -> str:
    return require_helm(find_helm(), ci=bool(os.environ.get("CI")))


def test_the_local_values_render_no_httproute_and_no_ingress(helm: str) -> None:
    kinds = {d["kind"] for d in render(helm, "values.local.yaml")}
    assert not kinds & EDGE_KINDS


def test_a_callers_edge_mode_still_wins_over_the_local_values(helm: str) -> None:
    docs = render(
        helm,
        "values.local.yaml",
        "--set",
        "edge.mode=ingress",
        "--set-json",
        'edge.namespaceSelector={"kubernetes.io/metadata.name":"ingress-nginx"}',
    )
    assert "Ingress" in {d["kind"] for d in docs}
