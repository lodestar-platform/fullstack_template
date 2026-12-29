# Adaptable service template (see wiki/getting-started.md)
"""Every Kubernetes name comes from the release, never from the chart's own name, so renaming the
chart or the package changes nothing that runs. fixtures/names-of-today.json holds what a running
release is tied to (names, selectors, ServiceAccounts, volume claims), taken from the renders of the
chart as it was before this rule, for the release name of today. Offline: helm renders."""

from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
from pathlib import Path
from typing import Any, cast

import pytest
import yaml

from tests.backend.test_chart_pod_security import ALL_ON
from tests.backend.test_chart_production_guard import (
    CHART,
    IDENTITY,
    NEXTJS,
    ROOT,
    find_helm,
    require_helm,
    values_args,
)
from tests.utils.chart_library import merged_values
from tests.utils.template_tree import project_name

TODAY = project_name(ROOT)  # the release name dev, qa and prod run under
PREVIEW = f"{TODAY}-pr-7"
FIXTURE = Path(__file__).parent / "fixtures" / "names-of-today.json"
BOOTSTRAP = ROOT / "infra" / "k8s" / "bootstrap"
ENVS = ("dev", "qa", "prod", "preview", "local")
# render id: (values file, release, further arguments)
RENDERS = {
    **{e: (f"values.{e}.yaml", PREVIEW if e == "preview" else TODAY, NEXTJS) for e in ENVS},
    **{f"{e}+all": (f"values.{e}.yaml", TODAY, (*ALL_ON, *NEXTJS)) for e in ("dev", "prod")},
}
NAME_LABEL = "app.kubernetes.io/name"
VOLATILE = ("helm.sh/chart", "app.kubernetes.io/version")


@pytest.fixture(scope="module")
def helm() -> str:
    return require_helm(find_helm(), ci=bool(os.environ.get("CI")))


def render(
    helm: str, values: str, release: str, *args: str, chart: Path = CHART
) -> list[dict[str, Any]]:
    done = subprocess.run(
        [
            helm,
            "template",
            release,
            str(chart),
            *IDENTITY,
            "-n",
            "app-ns",
            *values_args(values, chart),
            *args,
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    assert done.returncode == 0, done.stderr
    return [d for d in yaml.safe_load_all(done.stdout) if d]


def _labels(meta: dict[str, Any]) -> dict[str, str]:
    return {k: v for k, v in (meta.get("labels") or {}).items() if k not in VOLATILE}


def names(docs: list[dict[str, Any]]) -> dict[str, dict[str, Any]]:
    """What a running release is tied to, per object."""
    out: dict[str, dict[str, Any]] = {}
    for d in docs:
        meta, spec = d["metadata"], d.get("spec") or {}
        job = (spec.get("jobTemplate") or {}).get("spec") or spec
        template = job.get("template") or {}
        pod = template.get("spec") or {}
        peers = [
            peer.get("podSelector")
            for way, side in (("ingress", "from"), ("egress", "to"))
            for rule in spec.get(way) or []
            if isinstance(rule, dict)
            for peer in rule.get(side) or []
        ]
        entry = {
            "labels": _labels(meta),
            "selector": spec.get("selector") or spec.get("podSelector"),
            "peers": [p for p in peers if p],
            "podLabels": _labels(template.get("metadata") or {}),
            "serviceAccount": pod.get("serviceAccountName"),
            "claims": [c["metadata"]["name"] for c in spec.get("volumeClaimTemplates") or []]
            + [
                v["persistentVolumeClaim"]["claimName"]
                for v in pod.get("volumes") or []
                if "persistentVolumeClaim" in v
            ],
            "target": (spec.get("scaleTargetRef") or {}).get("name"),
        }
        key = f"{d['kind']}/{meta.get('namespace', '')}/{meta['name']}"
        out[key] = {k: v for k, v in entry.items() if v}
    return out


def _renamed_chart(tmp_path: Path) -> Path:
    chart = tmp_path / "quokka"
    shutil.copytree(CHART, chart)
    meta = yaml.safe_load((chart / "Chart.yaml").read_text("utf-8"))
    (chart / "Chart.yaml").write_text(yaml.safe_dump({**meta, "name": "quokka"}), "utf-8")
    return chart


@pytest.mark.parametrize("env", ENVS)
def test_the_charts_own_name_appears_in_no_object_name_and_no_selector(
    helm: str, tmp_path: Path, env: str
) -> None:
    values = f"values.{env}.yaml"
    renamed = names(render(helm, values, "shop", *ALL_ON, chart=_renamed_chart(tmp_path)))
    assert "quokka" not in json.dumps(renamed)
    assert renamed == names(render(helm, values, "shop", *ALL_ON))


@pytest.mark.parametrize("env", ENVS)
def test_two_release_names_get_names_by_the_same_rule(helm: str, env: str) -> None:
    def normalized(release: str) -> list[Any]:
        docs = render(helm, f"values.{env}.yaml", release, *ALL_ON)
        for d in docs:
            for meta in (d["metadata"], (d.get("spec") or {}).get("template", {}).get("metadata")):
                annotations = (meta or {}).get("annotations") or {}
                for key in [k for k in annotations if k.startswith("checksum/")]:
                    del annotations[key]
        return [json.loads(json.dumps(d, sort_keys=True).replace(release, "R")) for d in docs]

    assert normalized("myapp") == normalized("zork")


def _saved() -> dict[str, Any]:
    """The recorded names, under this project's release name (the fixture holds the placeholder).
    The record was taken while the third environment was called production: it is read as prod."""
    text = FIXTURE.read_text("utf-8").replace("your-" + "service-name", TODAY)
    text = text.replace('"production', '"prod')
    return cast("dict[str, Any]", json.loads(text))


@pytest.mark.parametrize("render_id", [r for r in RENDERS if r != "preview"])
def test_the_names_are_unchanged_for_the_release_name_of_today(helm: str, render_id: str) -> None:
    values, release, args = RENDERS[render_id]
    saved = _saved()[render_id]
    now = names(render(helm, values, release, *args))
    assert {key: now.get(key) for key in saved} == saved


def test_a_preview_changes_its_name_label_and_nothing_else(helm: str) -> None:
    """A preview's release is <name>-pr-<N>: app.kubernetes.io/name was <name> and is now the
    release, in labels and selectors. So an open preview is removed and made again; every object
    keeps its name and ServiceAccount."""
    values, release, args = RENDERS["preview"]
    saved = _saved()["preview"]
    old, new = f'"{NAME_LABEL}": "{TODAY}"', f'"{NAME_LABEL}": "{release}"'
    expected = json.loads(json.dumps(saved).replace(old, new))
    assert expected != saved
    now = names(render(helm, values, release, *args))
    assert {key: now.get(key) for key in saved} == expected


def test_name_overrides_still_win(helm: str) -> None:
    sets: tuple[str, ...] = ("--set", "fullnameOverride=acme-api", "--set", "nameOverride=acme")
    got = names(render(helm, "values.dev.yaml", "shop", *sets))
    backend = got["Deployment/app-ns/acme-api-backend"]
    assert backend["selector"]["matchLabels"][NAME_LABEL] == "acme"
    assert backend["serviceAccount"] == "shop"  # its own setting: serviceAccount.name
    sets = (*sets, "--set", "serviceAccount.name=acme-sa")
    got = names(render(helm, "values.dev.yaml", "shop", *sets))
    assert got["Deployment/app-ns/acme-api-backend"]["serviceAccount"] == "acme-sa"


# The overrides that keep a release which ran under a name unlike its chart's on its old names.
def _old_names_of(release: str) -> tuple[str, ...]:
    return (
        "--set",
        f"fullnameOverride={release}-{TODAY}",
        "--set",
        f"nameOverride={TODAY}",
        "--set",
        f"serviceAccount.name={TODAY}",
    )


def _guard(
    helm: str, tmp_path: Path, env: str, old: tuple[str, ...], new: tuple[str, ...]
) -> subprocess.CompletedProcess[str]:
    """stateful::check on two real renders of release shop."""
    files = []
    for name, args in (("old.yaml", old), ("new.yaml", new)):
        docs = render(helm, f"values.{env}.yaml", "shop", *args)
        (tmp_path / name).write_text(yaml.safe_dump_all(docs), "utf-8")
        files.append(str(tmp_path / name))
    script = (
        "set -euo pipefail; source scripts/lib/common.sh; source scripts/lib/stateful.sh; "
        'stateful::check "$1" "$2" app-ns shop'
    )
    path = f"{ROOT / '.tools' / 'bin'}{os.pathsep}{os.environ['PATH']}"
    return subprocess.run(
        ["bash", "-c", script, "_", *files],  # noqa: S607
        cwd=ROOT,
        env={**os.environ, "PATH": path},
        capture_output=True,
        text=True,
        check=False,
    )


@pytest.mark.parametrize("env", ["dev", "prod"])
def test_the_upgrade_of_a_release_named_unlike_its_chart_stops_until_the_old_names_are_set(
    helm: str, tmp_path: Path, env: str
) -> None:
    """The stateful guard on real renders. The old chart's render of release shop is the new chart's
    with the three overrides (object names, the name label and the ServiceAccount it gave)."""

    old = _old_names_of("shop")
    stopped = _guard(helm, tmp_path, env, old, ())
    assert stopped.returncode == 1, stopped.stdout + stopped.stderr
    for text in (
        f"shop-{TODAY}-backend",
        f"fullnameOverride: shop-{TODAY}",
        f"nameOverride: {TODAY}",
        f"serviceAccount.name: {TODAY}",
    ):
        assert text in stopped.stderr
    kept = _guard(helm, tmp_path, env, old, old)
    assert kept.returncode == 0, kept.stderr


@pytest.mark.parametrize("env", ["dev", "prod"])
def test_the_printed_values_keep_a_release_that_already_set_name_override(
    helm: str, tmp_path: Path, env: str
) -> None:
    """A 4.x release shop with nameOverride web had the objects shop-web-*; its label stays web."""
    own = ("--set", "nameOverride=web")
    old = (*own, "--set", "fullnameOverride=shop-web", "--set", f"serviceAccount.name={TODAY}")
    stopped = _guard(helm, tmp_path, env, old, own)
    assert stopped.returncode == 1, stopped.stdout + stopped.stderr
    printed = re.search(r"values\.preview\.yaml[^)]*\): (.+)", stopped.stderr)
    assert printed, stopped.stderr
    pairs = [p.split(": ") for p in printed.group(1).split(", ")]
    assert dict(pairs) == {"fullnameOverride": "shop-web", "serviceAccount.name": TODAY}
    kept = _guard(
        helm, tmp_path, env, old, (*own, *(x for k, v in pairs for x in ("--set", f"{k}={v}")))
    )
    assert kept.returncode == 0, kept.stderr


@pytest.mark.parametrize("release", [TODAY, "shop"])
@pytest.mark.parametrize("env", ENVS)
def test_the_bootstrap_binds_the_service_account_the_chart_runs_as(
    helm: str, env: str, release: str
) -> None:
    """k8s-bootstrap.sh renders the app's RoleBinding from the chart, the project as release."""
    values = f"values.{env}.yaml"
    sets = ("--set", "rbac.create=true", "--set", "serviceAccount.create=true")
    docs = render(helm, values, release, *sets)
    pods = {p["serviceAccount"] for p in names(docs).values() if "serviceAccount" in p}
    subject = next(d for d in docs if d["kind"] == "RoleBinding")["subjects"][0]["name"]
    account = next(d for d in docs if d["kind"] == "ServiceAccount")["metadata"]["name"]
    # The previews' releases share the namespace's account, so values.preview.yaml names it.
    assert pods == {subject} == {account} == {TODAY if env == "preview" else release}
    if (BOOTSTRAP / values).is_file():
        chart_values = merged_values()
        assert chart_values["serviceAccount"]["name"] == ""
