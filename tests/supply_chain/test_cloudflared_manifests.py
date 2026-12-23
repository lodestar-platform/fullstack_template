# your-service-name — adaptable service template (see wiki/getting-started.md)
"""deploy/cloudflared: the manifests keep what the chart and the guide rely on."""

from __future__ import annotations

import os
import re
import subprocess
from pathlib import Path
from typing import Any

import yaml

from tests.backend.test_chart_production_guard import CHART, IDENTITY, find_helm, require_helm

ROOT = Path(__file__).resolve().parents[2]
DIR = ROOT / "deploy" / "cloudflared"
MIN_REPLICAS = 2


def load(name: str) -> dict[str, Any]:
    loaded: dict[str, Any] = yaml.safe_load((DIR / name).read_text(encoding="utf-8"))
    return loaded


def test_the_image_is_pinned_by_digest() -> None:
    pod = load("deployment.yaml")["spec"]["template"]["spec"]
    for container in pod["containers"]:
        assert re.fullmatch(
            r"cloudflare/cloudflared:[0-9.]+@sha256:[0-9a-f]{64}", container["image"]
        )


def test_the_namespace_is_the_one_the_chart_admits_in_tunnel_mode() -> None:
    values = yaml.safe_load((ROOT / "charts" / "app" / "values.yaml").read_text("utf-8"))
    assert values["edge"]["namespaceSelector"] == {}, (
        "the chart's default selector is the cloudflared namespace"
    )
    assert load("namespace.yaml")["metadata"]["name"] == "cloudflared"
    for name in ("deployment.yaml", "pdb.yaml", "networkpolicy.yaml", "externalsecret.yaml"):
        assert load(name)["metadata"]["namespace"] == "cloudflared", name


def test_the_connector_is_restricted_and_has_no_api_token() -> None:
    deployment = load("deployment.yaml")
    pod = deployment["spec"]["template"]["spec"]
    assert (
        load("namespace.yaml")["metadata"]["labels"]["pod-security.kubernetes.io/enforce"]
        == "restricted"
    )
    assert pod["automountServiceAccountToken"] is False
    assert pod["securityContext"]["runAsNonRoot"] is True
    assert pod["priorityClassName"] == load("priorityclass.yaml")["metadata"]["name"]
    security = pod["containers"][0]["securityContext"]
    assert security["readOnlyRootFilesystem"] is True
    assert security["allowPrivilegeEscalation"] is False
    assert security["capabilities"] == {"drop": ["ALL"]}
    assert deployment["spec"]["replicas"] >= MIN_REPLICAS


def test_the_resources_follow_the_cpu_and_memory_rule() -> None:
    """A CPU request and no CPU limit; a memory limit equal to the memory request (ADR-0012)."""
    pod = load("deployment.yaml")["spec"]["template"]["spec"]
    for container in pod["containers"] + pod.get("initContainers", []):
        resources = container["resources"]
        assert resources["requests"]["cpu"], container["name"]
        assert "cpu" not in resources.get("limits", {}), container["name"]
        assert resources["limits"]["memory"] == resources["requests"]["memory"], container["name"]


def test_the_token_is_a_file_from_the_secret_the_external_secret_writes() -> None:
    external = load("externalsecret.yaml")
    pod = load("deployment.yaml")["spec"]["template"]["spec"]
    container = pod["containers"][0]
    assert container["env"] == [{"name": "TUNNEL_TOKEN_FILE", "value": "/run/secrets/tunnel/token"}]
    assert "envFrom" not in container
    assert {"name": "tunnel-token", "mountPath": "/run/secrets/tunnel", "readOnly": True} in (
        container["volumeMounts"]
    )
    (volume,) = pod["volumes"]
    source = volume["secret"]
    assert source["secretName"] == external["spec"]["target"]["name"]
    assert source["items"] == [{"key": external["spec"]["data"][0]["secretKey"], "path": "token"}]
    assert source["defaultMode"] == 0o440  # noqa: PLR2004
    # The mode is group-readable only, so the Pod's group must be the container's.
    context = pod["securityContext"]
    assert context["fsGroup"] == context["runAsGroup"]
    assert external["spec"]["secretStoreRef"] == {"name": "secret-manager", "kind": "SecretStore"}
    assert external["spec"]["data"][0]["remoteRef"]["key"].startswith("cloudflared-")


def test_nothing_may_connect_to_the_connector() -> None:
    policy = load("networkpolicy.yaml")["spec"]
    assert policy["ingress"] == []
    assert set(policy["policyTypes"]) == {"Ingress", "Egress"}


def test_the_dns_peer_is_the_charts_default_dns_peer() -> None:
    """Both allow kube-dns and NodeLocal DNSCache; one rule kept in two places must not drift."""
    helm = require_helm(find_helm(), ci=bool(os.environ.get("CI")))
    out = subprocess.run(
        [helm, "template", "svc", str(CHART), *IDENTITY], check=True, capture_output=True, text=True
    ).stdout
    chart_peers = [
        rule["to"]
        for doc in yaml.safe_load_all(out)
        if doc and doc.get("kind") == "NetworkPolicy"
        for rule in doc["spec"].get("egress", [])
        if {"port": 53, "protocol": "UDP"} in rule.get("ports", [])
    ]
    assert chart_peers, "the chart renders no DNS egress rule"
    connector = next(
        rule["to"]
        for rule in load("networkpolicy.yaml")["spec"]["egress"]
        if {"protocol": "UDP", "port": 53} in rule["ports"]
    )
    assert all(peers == connector for peers in chart_peers)
    expression = connector[0]["podSelector"]["matchExpressions"]
    assert expression == [
        {"key": "k8s-app", "operator": "In", "values": ["kube-dns", "node-local-dns"]}
    ]
