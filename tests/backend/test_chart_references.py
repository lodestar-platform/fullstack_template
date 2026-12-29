# Adaptable service template (see wiki/getting-started.md)
"""Every reference in a render points to an object of the same render, whatever the release is
called and whichever name is overridden; what comes from outside is listed here by name. Two
releases of one namespace share no object and select none of each other's Pods. Offline: helm
renders."""

from __future__ import annotations

import re
from collections.abc import Iterator
from typing import Any

import pytest

from tests.backend.test_chart_identity import TODAY, helm, render
from tests.backend.test_chart_pod_security import ALL_ON
from tests.backend.test_chart_production_guard import NEXTJS

__all__ = ["helm"]

RELEASES = (TODAY, "shop", f"{TODAY}-pr-7", "r" * 53)
OVERRIDES = {
    "none": (),
    "fullnameOverride": ("--set", "fullnameOverride=acme-api"),
    "nameOverride": ("--set", "nameOverride=acme"),
    "serviceAccount.name": ("--set", "serviceAccount.name=acme-sa"),
}
# What every render gets: each optional object, and the objects the bootstrap also makes.
EVERYTHING = (*ALL_ON, "--set", "serviceAccount.create=true", "--set", "rbac.create=true")
VALUES = ("values.dev.yaml", "values.prod.yaml", "values.preview.yaml")
INSTANCE = "app.kubernetes.io/instance"
WORKLOADS = ("Deployment", "StatefulSet", "DaemonSet", "Job", "CronJob")


def external(values: str, fullname: str) -> set[tuple[str, str]]:
    """The objects the chart expects from outside: who makes them is in the comment."""
    return {
        # production's app Secret: the operator, secrets.sh or External Secrets
        *([("Secret", f"{fullname}-secret")] if values == "values.prod.yaml" else []),
        # the previews' two Secrets: k8s-bootstrap.sh preview --create-secrets
        *(
            [("Secret", "preview-app-secret"), ("Secret", "preview-db-password")]
            if values == "values.preview.yaml"
            else []
        ),
        ("Secret", "registry-credentials"),  # the registry's pull secret
        ("Secret", "pg-credentials"),  # ALL_ON's postgresql.existingSecret
    }


def _template(doc: dict[str, Any]) -> dict[str, Any]:
    spec = doc.get("spec") or {}
    job = (spec.get("jobTemplate") or {}).get("spec") or spec
    return job.get("template") or {}


def _ns(doc: dict[str, Any]) -> str:
    return str(doc["metadata"].get("namespace") or "app-ns")


def _walk(node: Any) -> Iterator[dict[str, Any]]:  # noqa: ANN401 - any YAML node
    if isinstance(node, dict):
        yield node
        node = list(node.values())
    if isinstance(node, list):
        for item in node:
            yield from _walk(item)


def _matches(selector: dict[str, str], labels: dict[str, str]) -> bool:
    return all(labels.get(k) == v for k, v in selector.items())


def _pods(docs: list[dict[str, Any]]) -> list[tuple[str, dict[str, str]]]:
    return [
        (_ns(d), (_template(d).get("metadata") or {}).get("labels") or {})
        for d in docs
        if d["kind"] in WORKLOADS
    ]


def _selectors(doc: dict[str, Any]) -> list[dict[str, str]]:
    """The Pod selectors of an object that picks Pods of its own namespace."""
    spec = doc.get("spec") or {}
    kind = doc["kind"]
    if kind == "Service":
        return [spec["selector"]] if spec.get("selector") else []
    if kind == "NetworkPolicy":
        return [spec.get("podSelector", {}).get("matchLabels") or {}]
    if kind in ("PodDisruptionBudget", "PodMonitoring", "Deployment", "StatefulSet"):
        return [spec["selector"]["matchLabels"]]
    return []


POD_REFS = (  # (key of a Pod spec node, kind it names, field holding the name)
    ("secretRef", "Secret", "name"),
    ("secretKeyRef", "Secret", "name"),
    ("secret", "Secret", "secretName"),
    ("configMapRef", "ConfigMap", "name"),
    ("configMapKeyRef", "ConfigMap", "name"),
    ("configMap", "ConfigMap", "name"),
    ("persistentVolumeClaim", "PersistentVolumeClaim", "claimName"),
)
# A reference: (kind, namespace, name).
Ref = tuple[str, str, str]


def _pod_refs(doc: dict[str, Any]) -> Iterator[Ref]:
    pod = _template(doc).get("spec") or {}
    # The database namespace's Pods run under its default account.
    if pod.get("serviceAccountName") and _ns(doc) == "app-ns":
        yield "ServiceAccount", _ns(doc), pod["serviceAccountName"]
    for node in _walk(pod):
        for key, kind, field in POD_REFS:
            ref = node.get(key)
            if isinstance(ref, dict) and (field in ref or "name" in ref):
                yield kind, _ns(doc), ref.get(field) or ref["name"]


def _object_refs(doc: dict[str, Any]) -> Iterator[Ref]:
    spec, ns = doc.get("spec") or {}, _ns(doc)
    for key in ("scaleTargetRef", "targetRef"):
        if key in spec:
            yield spec[key]["kind"], ns, spec[key]["name"]
    for node in _walk(spec):
        yield from (("Service", ns, r["name"]) for r in node.get("backendRefs") or [])
        if doc["kind"] == "Ingress" and "service" in node:
            yield "Service", ns, node["service"]["name"]
    if doc["kind"] == "RoleBinding":
        yield "Role", ns, doc["roleRef"]["name"]
        for subject in doc["subjects"]:
            yield "ServiceAccount", subject.get("namespace") or ns, subject["name"]


def _address_refs(doc: dict[str, Any]) -> Iterator[Ref]:
    """The Service addresses in the configuration: the database's and the backend's."""
    texts = [*(doc.get("data") or {}).items()] if doc["kind"] == "ConfigMap" else []
    pod = _template(doc).get("spec") or {}
    texts += [(n["name"], n["value"]) for n in _walk(pod) if "name" in n and "value" in n]
    for key, value in texts:
        host = re.sub(r"^https?://|[:/].*$", "", str(value))
        if key == "BACKEND_URL":
            yield "Service", "app-ns", host.split(".")[0]
        elif key == "DB_HOST" and host.endswith(".svc.cluster.local"):
            yield "Service", host.split(".")[1], host.split(".")[0]


def _unmatched(doc: dict[str, Any], docs: list[dict[str, Any]]) -> Iterator[str]:
    """The selectors of ``doc`` that match nothing of the render."""
    pods = _pods(docs)
    for selector in _selectors(doc):
        if selector and not any(ns == _ns(doc) and _matches(selector, p) for ns, p in pods):
            yield f"selects no Pod: {selector}"
    if doc["kind"] == "ServiceMonitor":
        labels = [s["metadata"].get("labels") or {} for s in docs if s["kind"] == "Service"]
        if not any(_matches(doc["spec"]["selector"]["matchLabels"], x) for x in labels):
            yield "selects no Service"
    # every other selector of this release's Pods: peers, affinities, spread constraints
    for node in _walk(doc.get("spec") or {}):
        wanted = node.get("matchLabels")
        ours = isinstance(wanted, dict) and INSTANCE in wanted
        if ours and not any(_matches(node["matchLabels"], p) for _, p in pods):
            yield f"has a selector that matches no Pod: {wanted}"


def broken(docs: list[dict[str, Any]], outside: set[tuple[str, str]]) -> list[str]:
    have = {(d["kind"], _ns(d), d["metadata"]["name"]) for d in docs}
    # an ExternalSecret makes its target Secret; a StatefulSet's claim templates make claims
    have |= {
        ("Secret", _ns(d), d["spec"]["target"]["name"])
        for d in docs
        if d["kind"] == "ExternalSecret"
    }
    have |= {
        ("PersistentVolumeClaim", _ns(d), c["metadata"]["name"])
        for d in docs
        for c in (d.get("spec") or {}).get("volumeClaimTemplates") or []
    }
    found: list[str] = []
    for d in docs:
        who = f"{d['kind']}/{d['metadata']['name']}"
        found.extend(f"{who} {why}" for why in _unmatched(d, docs))
        found.extend(
            f"{who} -> {kind}/{ns}/{name}"
            for kind, ns, name in (*_pod_refs(d), *_object_refs(d), *_address_refs(d))
            if (kind, ns, name) not in have and (kind, name) not in outside
        )
    return found


@pytest.mark.parametrize("override", OVERRIDES)
@pytest.mark.parametrize("release", RELEASES, ids=["today", "shop", "preview", "long"])
@pytest.mark.parametrize("values", VALUES)
def test_every_reference_points_into_the_render(
    helm: str, values: str, release: str, override: str
) -> None:
    preview = values == "values.preview.yaml"
    if preview and override == "fullnameOverride":
        pytest.skip("a preview render refuses it (preview_test.yaml)")
    args = OVERRIDES[override]
    # previews share the bootstrap's ServiceAccount; create it here to check the reference
    docs = render(helm, values, release, *EVERYTHING, *args)
    fullname = "acme-api" if override == "fullnameOverride" else release
    assert not broken(docs, external(values, fullname))


@pytest.mark.parametrize(
    ("values", "releases"),
    [
        ("values.dev.yaml", ("shop", "other")),
        ("values.prod.yaml", ("shop", "shop-api")),
        ("values.preview.yaml", (f"{TODAY}-pr-7", f"{TODAY}-pr-8")),
    ],
)
def test_two_releases_of_one_namespace_share_nothing(
    helm: str, values: str, releases: tuple[str, str]
) -> None:
    # The ServiceAccount of a preview is the namespace's, so neither release renders it.
    # NetworkPolicies are the next test's.
    renders = [render(helm, values, r, *ALL_ON) for r in releases]
    keys = [{(d["kind"], _ns(d), d["metadata"]["name"]) for d in docs} for docs in renders]
    assert not keys[0] & keys[1]
    for mine, theirs in (renders, renders[::-1]):
        pods = _pods(theirs)
        for d in (d for d in mine if d["kind"] != "NetworkPolicy"):
            for selector in _selectors(d):
                hit = [p for ns, p in pods if ns == _ns(d) and _matches(selector, p)]
                assert not hit, f"{d['kind']}/{d['metadata']['name']} selects {hit}"


def _selects(selector: dict[str, Any], labels: dict[str, str]) -> bool:
    return _matches(selector.get("matchLabels") or {}, labels) and all(
        e["operator"] == "In" and labels.get(e["key"]) in e["values"]
        for e in selector.get("matchExpressions") or []
    )


@pytest.mark.parametrize("waf", ["true", "false"], ids=["waf", "no-waf"])
@pytest.mark.parametrize(
    ("values", "releases"),
    [
        ("values.dev.yaml", ("shop", "other")),
        ("values.prod.yaml", ("shop", "shop-api")),
        ("values.preview.yaml", (f"{TODAY}-pr-7", f"{TODAY}-pr-8")),
    ],
)
def test_the_network_policies_of_one_release_select_no_pod_of_another(
    helm: str, values: str, releases: tuple[str, str], waf: str
) -> None:
    # Every selector of a policy: the Pods it guards and the peers it admits. default-deny alone
    # selects every Pod of the namespace, the other release's too.
    tests = "false" if values == "values.prod.yaml" else "true"  # production refuses them
    args = (*ALL_ON, "--set", f"waf.enabled={waf}", "--set", f"tests.enabled={tests}")
    renders = [(r, render(helm, values, r, *args)) for r in releases]
    for (release, mine), (_, theirs) in (renders, renders[::-1]):
        policies = {d["metadata"]["name"]: d["spec"] for d in mine if d["kind"] == "NetworkPolicy"}
        assert policies.pop(f"{release}-default-deny")["podSelector"] == {}
        hit = [
            (name, node["podSelector"])
            for name, spec in policies.items()
            for node in _walk(spec)
            if "podSelector" in node
            and any(_selects(node["podSelector"], p) for _, p in _pods(theirs))
        ]
        assert not hit


@pytest.mark.parametrize("values", VALUES)
def test_every_pod_carries_its_release_as_instance(helm: str, values: str) -> None:
    # The NetworkPolicies select by it: a Pod without it would get the default-deny and no allow.
    args = [*EVERYTHING, *NEXTJS]
    if values != "values.prod.yaml":
        # helm test's two Jobs, the second with a peer's own instance label, which must not win
        args += [
            "--set",
            "tests.enabled=true",
            "--set-json",
            'networkPolicy.monitoringNamespaceSelector={"kubernetes.io/metadata.name":"app-ns"}',
            "--set-json",
            'networkPolicy.monitoringPodSelector={"app.kubernetes.io/instance":"prometheus"}',
        ]
    pods = _pods(render(helm, values, "shop", *args))
    components = {p.get("app.kubernetes.io/component") for _, p in pods}
    assert {"backend", "frontend", "waf", "migration"} <= components
    assert [p for _, p in pods if p.get(INSTANCE) != "shop"] == []
