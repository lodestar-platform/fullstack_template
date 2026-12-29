"""The Checkov exceptions of the shared IaC scan: exact files, and exact resources.

infra/security/config.yaml leaves out whole paths only, each for a reason. A single check is
excepted for one resource, with a Checkov annotation in that resource's file, so every other
resource keeps the check.
"""

from __future__ import annotations

import shutil
import subprocess
from typing import Any

import pytest
import yaml

from tests.supply_chain._workflows import REPO

HELM = shutil.which("helm")
WORKLOADS = {"Deployment", "StatefulSet", "DaemonSet", "Job", "CronJob"}
# The kinds that Checkov's CKV_K8S_21 judges.
NAMESPACED = WORKLOADS | {"Service", "ConfigMap", "ServiceAccount"}
RAW = ("deploy/cloudflared/deployment.yaml",)
STORES = ("openbao", "secret-manager")


def skipped(doc: dict[str, Any]) -> set[str]:
    out = set()
    for key, value in (doc["metadata"].get("annotations") or {}).items():
        if key.startswith("checkov.io/skip"):
            check, sep, reason = value.partition("=")
            # Checkov splits at "=": a second one would break the scan.
            assert sep, value
            assert reason, value
            assert "=" not in reason, value
            out.add(check)
    return out


def containers(doc: dict[str, Any]) -> list[dict[str, Any]]:
    spec = doc["spec"]
    if doc["kind"] == "CronJob":
        spec = spec["jobTemplate"]["spec"]
    pod = spec["template"]["spec"]
    found: list[dict[str, Any]] = pod["containers"] + pod.get("initContainers", [])
    return found


def wanted(doc: dict[str, Any]) -> set[str]:
    want = set()
    kind = doc["kind"]
    if kind in WORKLOADS and any(
        "cpu" not in c.get("resources", {}).get("limits", {}) for c in containers(doc)
    ):
        want.add("CKV_K8S_11")
    if kind in NAMESPACED and doc["metadata"].get("namespace", "default") == "default":
        want.add("CKV_K8S_21")
    return want


def check(documents: list[dict[str, Any]]) -> None:
    faults = []
    for doc in documents:
        have = skipped(doc)
        # The database runs as the postgres image's UID: the one other check with an exception.
        if doc["kind"] == "StatefulSet" and doc["metadata"]["name"].endswith("-postgresql"):
            have -= {"CKV_K8S_40"}
        if have != wanted(doc):
            faults.append(f"{doc['kind']}/{doc['metadata']['name']}: {have} != {wanted(doc)}")
    assert faults == []


@pytest.mark.skipif(HELM is None, reason="helm is not installed")
@pytest.mark.parametrize(
    "extra",
    [(), ("--set", "waf.enabled=true"), ("--set", "monitoring.dashboards.enabled=true")],
    ids=["scan", "waf", "dashboards"],
)
def test_every_rendered_resource_states_exactly_the_checks_it_cannot_meet(
    extra: tuple[str, ...],
) -> None:
    chart = REPO / "charts" / "app"
    done = subprocess.run(
        [
            str(HELM),
            "template",
            str(chart),
            "--values",
            str(chart / "ci" / "scan-iac.yaml"),
            *extra,
        ],
        capture_output=True,
        text=True,
        check=True,
    )
    check([d for d in yaml.safe_load_all(done.stdout) if d])


@pytest.mark.skipif(HELM is None, reason="helm is not installed")
@pytest.mark.parametrize("store", STORES)
def test_every_secret_store_states_exactly_the_checks_it_cannot_meet(store: str) -> None:
    chart = REPO / "deploy" / "external-secrets" / store
    done = subprocess.run(
        [str(HELM), "template", str(chart)], capture_output=True, text=True, check=True
    )
    documents = [d for d in yaml.safe_load_all(done.stdout) if d]
    assert "ServiceAccount" in {d["kind"] for d in documents}
    check(documents)


@pytest.mark.parametrize("path", RAW)
def test_every_plain_manifest_states_exactly_the_checks_it_cannot_meet(path: str) -> None:
    documents = yaml.safe_load_all((REPO / path).read_text(encoding="utf-8"))
    check([d for d in documents if d])


@pytest.mark.parametrize(
    ("kind", "name", "check_id"),
    [
        ("Service", "x", "CKV_K8S_43"),
        ("Deployment", "x-postgresql", "CKV_K8S_40"),
        ("StatefulSet", "x", "CKV_K8S_40"),
    ],
)
def test_a_skip_of_any_other_check_is_refused(kind: str, name: str, check_id: str) -> None:
    doc: dict[str, Any] = {
        "kind": kind,
        "metadata": {
            "name": name,
            "namespace": "apps",
            "annotations": {"checkov.io/skip1": f"{check_id}=why"},
        },
        "spec": {"template": {"spec": {"containers": [{"resources": {"limits": {"cpu": "1"}}}]}}},
    }
    with pytest.raises(AssertionError):
        check([doc])


def check_exceptions(exceptions: dict[str, Any]) -> None:
    # The keys that the shared CI defines, without `checkov`: a whole check is never excepted.
    assert set(exceptions) <= {"checkov_paths", "osv", "kubescape"}
    # The chart's own templates, and the folder with the library's package: its templates.
    chart = REPO / "charts" / "app"
    templates = (chart / "templates", chart / "charts")
    for entry in exceptions.get("checkov_paths", []):
        assert set(entry) == {"path", "reason"}
        assert entry["reason"].strip()
        assert "]" not in entry["path"]
        path = (REPO / entry["path"]).resolve()
        assert path.exists(), entry["path"]
        if path.is_dir():
            # Too wide: a top-level folder, the root, or a folder that holds the chart's templates.
            assert len(path.relative_to(REPO).parts) > 1, entry["path"]
            assert not any(t.is_relative_to(path) for t in templates), entry["path"]


def test_the_exceptions_name_narrow_paths_that_exist_and_no_whole_check() -> None:
    config = yaml.safe_load((REPO / "infra" / "security" / "config.yaml").read_text("utf-8"))
    check_exceptions(config["exceptions"])


@pytest.mark.parametrize(
    "path",
    [
        ".",
        "charts",
        "deploy",
        "deploy/",
        "charts/app",
        "charts/app/templates",
        "charts/app/charts",
        "no/such",
    ],
)
def test_a_path_that_is_too_wide_or_missing_is_refused(path: str) -> None:
    with pytest.raises(AssertionError):
        check_exceptions({"checkov_paths": [{"path": path, "reason": "why"}]})


def test_the_other_shared_keys_are_allowed_and_a_whole_check_is_not() -> None:
    check_exceptions({"osv": [], "kubescape": []})
    with pytest.raises(AssertionError):
        check_exceptions({"checkov": []})
