# Adaptable service template (see wiki/getting-started.md)
"""frontend.kind=none: the chart renders no frontend and nothing that points at one.

Every values file and every edge mode is rendered with the kind set to none, with the options
off and on, and the whole render is searched for the frontend.
"""

from __future__ import annotations

import json
import os
import re
from typing import Any

import pytest

from tests.backend.test_chart_pod_security import (
    ALL_ON,
    TESTS_ON,
    VALUES_FILES,
    render,
)
from tests.backend.test_chart_production_guard import NEXTJS, ROOT, find_helm, require_helm
from tests.utils.template_tree import is_template

NONE = ("--set", "frontend.kind=none")
EDGE_MODES = ("gateway", "ingress", "tunnel")
FRONTEND = re.compile(r"frontend", re.IGNORECASE)


def without_frontend_settings(docs: list[dict[str, Any]]) -> list[dict[str, Any]]:
    """The docs, minus the FRONTEND_* keys of config: those are settings, not references."""
    out = []
    for d in docs:
        data = d.get("data")
        keep = d
        if d["kind"] == "ConfigMap" and isinstance(data, dict):
            keep = {**d, "data": {k: v for k, v in data.items() if not k.startswith("FRONTEND_")}}
        out.append(keep)
    return out


@pytest.fixture(scope="module")
def helm() -> str:
    return require_helm(find_helm(), ci=bool(os.environ.get("CI")))


@pytest.mark.parametrize("extra", [(), ALL_ON], ids=["plain", "all-on"])
@pytest.mark.parametrize("values", VALUES_FILES)
def test_none_renders_no_object_that_is_or_names_a_frontend(
    helm: str, values: str, extra: tuple[str, ...]
) -> None:
    docs = render(helm, values, *NONE, *extra)
    assert docs
    names = [f"{d['kind']}/{d['metadata']['name']}" for d in docs]
    assert [n for n in names if n.endswith("-frontend")] == []
    found = sorted(set(FRONTEND.findall(json.dumps(without_frontend_settings(docs)))))
    assert found == [], f"a rendered object still names the frontend: {found}"


@pytest.mark.parametrize("mode", EDGE_MODES)
def test_none_leaves_no_dangling_reference_in_any_edge_mode(helm: str, mode: str) -> None:
    docs = render(helm, f"ci/{mode}-values.yaml", *NONE, *TESTS_ON)
    text = json.dumps(without_frontend_settings(docs))
    assert not FRONTEND.search(text), sorted(set(FRONTEND.findall(text)))
    assert any(d["kind"] == "NetworkPolicy" for d in docs)
    assert any(d["kind"] == "Job" for d in docs)  # the release test is in the sweep


def test_none_keeps_the_api_route_in_gateway_mode(helm: str) -> None:
    docs = render(helm, "values.yaml", *NONE)
    route = next(d for d in docs if d["kind"] == "HTTPRoute")
    paths = [m["path"]["value"] for r in route["spec"]["rules"] for m in r["matches"]]
    assert paths == ["/api"]


ASTRO = ("--set", "frontend.kind=astro")


def frontend_deployment(docs: list[dict[str, Any]]) -> dict[str, Any]:
    return next(
        d for d in docs if d["kind"] == "Deployment" and d["metadata"]["name"].endswith("-frontend")
    )


@pytest.mark.parametrize("values", VALUES_FILES)
def test_astro_and_nextjs_have_the_same_deployment_name_and_selector(
    helm: str, values: str
) -> None:
    nextjs = frontend_deployment(render(helm, values, *NEXTJS))
    astro = frontend_deployment(render(helm, values, *ASTRO))
    assert astro["metadata"]["name"] == nextjs["metadata"]["name"]
    assert astro["spec"]["selector"] == nextjs["spec"]["selector"]
    selector = astro["spec"]["selector"]["matchLabels"]
    labels = astro["spec"]["template"]["metadata"]["labels"]
    assert selector.items() <= labels.items()
    assert astro["spec"]["template"]["spec"]["containers"][0]["name"] == "frontend"


@pytest.mark.parametrize("extra", [(), TESTS_ON], ids=["plain", "tests-on"])
@pytest.mark.parametrize("values", VALUES_FILES)
def test_astro_never_calls_the_backend(helm: str, values: str, extra: tuple[str, ...]) -> None:
    if extra and values == "values.prod.yaml":
        pytest.skip("production refuses the helm test hooks")
    docs = render(helm, values, *ASTRO, *extra)
    pod = frontend_deployment(docs)["spec"]["template"]
    container = pod["spec"]["containers"][0]
    assert "envFrom" not in container
    assert "checksum/config" not in pod["metadata"].get("annotations", {})
    assert {e["name"] for e in container["env"]} == {"PORT"}
    config = next(
        d for d in docs if d["kind"] == "ConfigMap" and d["metadata"]["name"].endswith("-config")
    )
    assert "BACKEND_URL" not in config["data"]
    # No NetworkPolicy lets a frontend Pod out, and none lets one into the backend or the WAF.
    for d in docs:
        if d["kind"] != "NetworkPolicy":
            continue
        spec = d["spec"]
        selects_frontend = (
            spec["podSelector"].get("matchLabels", {}).get("app.kubernetes.io/component")
            == "frontend"
        )
        assert not (selects_frontend and "Egress" in spec["policyTypes"]), d["metadata"]["name"]
        if not selects_frontend:
            text = json.dumps(spec.get("ingress", []))
            assert '"app.kubernetes.io/component": "frontend"' not in text, d["metadata"]["name"]


@pytest.mark.parametrize("values", VALUES_FILES)
def test_astro_runs_its_own_image_and_probes_healthz(helm: str, values: str) -> None:
    docs = render(helm, values, *ASTRO)
    container = frontend_deployment(docs)["spec"]["template"]["spec"]["containers"][0]
    assert "frontend-astro" in container["image"]
    for probe in ("startupProbe", "readinessProbe", "livenessProbe"):
        assert container[probe]["httpGet"]["path"] == "/healthz"
    assert "command" not in container


def test_astro_renders_in_every_edge_mode_with_every_option_on(helm: str) -> None:
    for mode in EDGE_MODES:
        docs = render(helm, f"ci/{mode}-values.yaml", *ASTRO, *TESTS_ON)
        assert frontend_deployment(docs)


# The other tests ask for the frontend they are about, so only this one reads what the template's
# environments choose. A project may choose otherwise.
@pytest.mark.skipif(not is_template(ROOT), reason="a project chooses its own frontend")
@pytest.mark.parametrize("values", VALUES_FILES)
def test_the_templates_environments_run_the_nextjs_frontend(helm: str, values: str) -> None:
    container = frontend_deployment(render(helm, values))["spec"]["template"]["spec"]["containers"]
    assert "frontend-astro" not in container[0]["image"]
