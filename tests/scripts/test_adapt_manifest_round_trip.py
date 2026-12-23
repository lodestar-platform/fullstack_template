"""The adapter renames; it never drops a key of the image manifest.

Run over a temp copy holding the real manifest, the scan config and the root Dockerfiles, the
adapter must return the manifest unchanged (its `package_name` is the fixed package, app):
every image keeps `distroless`, `platforms`, `healthcheck_exempt` and the rest, and `runners`
survives.
"""

from __future__ import annotations

import os
import shutil
import subprocess
import sys
from pathlib import Path

import pytest
import yaml

from tests.utils.template_tree import PLACEHOLDER_PACKAGE, kept, needs_astro

pytestmark = pytest.mark.tree_wide

REPO = Path(__file__).resolve().parents[2]
MANIFEST = Path(".github/container-images.yml")
SCAN = Path("infra/security/config.yaml")
# The name the adapter renames from: the service placeholder (the package keeps its name, app).
OLD = PLACEHOLDER_PACKAGE


def _run(root: Path) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [
            sys.executable,
            str(REPO / "infra/adapt/replace_service_name.py"),
            "--root",
            str(root),
            "--old",
            OLD,
            "--new",
            "acme",
            "--backup-dir",
            str(root / ".adapt-backup"),
        ],
        capture_output=True,
        text=True,
        check=False,
    )


def _adapt(root: Path) -> str:
    for rel in (MANIFEST, SCAN):
        (root / rel).parent.mkdir(parents=True, exist_ok=True)
        shutil.copy(REPO / rel, root / rel)
    for dockerfile in REPO.glob("Dockerfile*"):
        shutil.copy(dockerfile, root / dockerfile.name)
    proc = subprocess.run(
        [
            sys.executable,
            str(REPO / "infra/adapt/replace_service_name.py"),
            "--root",
            str(root),
            "--old",
            OLD,
            "--new",
            "acme",
            "--backup-dir",
            str(root / ".adapt-backup"),
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    assert proc.returncode == 0, proc.stdout + proc.stderr
    return (root / MANIFEST).read_text(encoding="utf-8")


def test_the_adapter_leaves_the_manifest_as_it_is(tmp_path: Path) -> None:
    """Nothing in it follows the service's name: comments and formatting survive too."""
    assert _adapt(tmp_path) == (REPO / MANIFEST).read_text(encoding="utf-8")


def test_every_image_key_survives(tmp_path: Path) -> None:
    images = {i["id"]: i for i in yaml.safe_load(_adapt(tmp_path))["images"]}
    assert images["waf"]["healthcheck_exempt"]
    assert all(i["distroless"] is True for i in images.values())
    assert all(i["platforms"] == ["linux/amd64", "linux/arm64"] for i in images.values())


def test_a_new_dockerfile_gets_a_canonical_entry_and_the_others_keep_theirs(tmp_path: Path) -> None:
    (tmp_path / "Dockerfile.worker").write_text("FROM scratch\n", encoding="utf-8")
    images = {i["id"]: i for i in yaml.safe_load(_adapt(tmp_path))["images"]}
    assert set(images) == set(kept(("backend", "frontend", "frontend-astro", "waf", "worker")))
    assert images["worker"]["dockerfile"] == "Dockerfile.worker"
    assert images["waf"]["healthcheck_exempt"]


@needs_astro
def test_a_hyphenated_image_id_is_kept_and_its_scan_service_has_an_underscore(
    tmp_path: Path,
) -> None:
    """sbom-generate.sh builds a shell variable name from the scan service name."""
    images = {i["id"]: i for i in yaml.safe_load(_adapt(tmp_path))["images"]}
    assert images["frontend-astro"]["dockerfile"] == "Dockerfile.frontend-astro"
    services = yaml.safe_load((tmp_path / SCAN).read_text(encoding="utf-8"))["image"]["services"]
    assert {
        "name": "frontend_astro",
        "env_var": "FRONTEND_ASTRO_IMAGE",
        "docker_env_var": "FRONTEND_ASTRO_IMAGE_DOCKER",
        "match": "frontend-astro",
    } in services


def _with_manifest(root: Path, text: str) -> None:
    _adapt(root)  # lay out the tree
    (root / MANIFEST).write_text(text, encoding="utf-8")


def test_a_flow_style_entry_is_refused_clearly_and_nothing_is_written(tmp_path: Path) -> None:
    text = (
        (REPO / MANIFEST)
        .read_text(encoding="utf-8")
        .replace(
            "  - id: waf\n",
            "  - {id: extra, repository: r, dockerfile: Dockerfile.extra}\n  - id: waf\n",
        )
    )
    _with_manifest(tmp_path, text)
    proc = _run(tmp_path)
    assert proc.returncode != 0
    assert "flow-style" in proc.stderr
    assert (tmp_path / MANIFEST).read_text(encoding="utf-8") == text


def test_a_blank_line_inside_the_images_block_is_refused_clearly(tmp_path: Path) -> None:
    text = (REPO / MANIFEST).read_text(encoding="utf-8").replace("  - id: waf\n", "\n  - id: waf\n")
    _with_manifest(tmp_path, text)
    proc = _run(tmp_path)
    assert proc.returncode != 0
    assert "blank line" in proc.stderr
    assert (tmp_path / MANIFEST).read_text(encoding="utf-8") == text


# The tests that read wiki/ (which the adapter leaves generic) against the code and the chart.
_DOC_TESTS = (
    "tests/backend/test_chart_dashboards.py",
    "tests/backend/test_chart_monitoring.py",
)


def test_an_adapted_copy_passes_the_tests_that_read_the_docs_against_the_code(
    tmp_path: Path,
) -> None:
    """The package, its info metric and the chart keep their names, and the doc-reading tests (the
    runbook stays generic) pass in the adapted copy."""
    listed = subprocess.run(
        ["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard"],  # noqa: S607
        cwd=REPO,
        capture_output=True,
        text=True,
        check=True,
    ).stdout
    for rel in filter(None, listed.split("\0")):
        if (REPO / rel).is_file():
            (tmp_path / rel).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy(REPO / rel, tmp_path / rel)
    (tmp_path / ".tools").symlink_to(REPO / ".tools")  # the pinned helm and promtool
    proc = _run(tmp_path)
    assert proc.returncode == 0, proc.stdout + proc.stderr

    collector = (tmp_path / "src/app/backend/build_info.py").read_text(encoding="utf-8")
    assert 'BUILD_INFO_METRIC: Final = "app_build_info"' in collector
    dashboards = list((tmp_path / "charts/app/dashboards").glob("*.json"))
    assert dashboards
    for dashboard in dashboards:
        assert "app_build_info" in dashboard.read_text(encoding="utf-8"), dashboard

    tests = subprocess.run(
        [sys.executable, "-m", "pytest", "-p", "no:cacheprovider", "-q", *_DOC_TESTS],
        cwd=tmp_path,
        env={**os.environ, "PYTHONPATH": str(tmp_path / "src")},
        capture_output=True,
        text=True,
        check=False,
    )
    assert tests.returncode == 0, tests.stdout[-3000:] + tests.stderr[-1000:]
