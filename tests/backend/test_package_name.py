# Adaptable service template (see wiki/getting-started.md)
"""The backend's package is ``app``: nothing else answers that name, the old one answers nothing,
and the chart asks only for metrics the backend exports."""

from __future__ import annotations

import importlib
import importlib.metadata
import os
import re
import subprocess
import sys
import tomllib
from pathlib import Path

import pytest
from prometheus_client import REGISTRY

from tests.utils.chart_library import library_files
from tests.utils.template_tree import PLACEHOLDER_PACKAGE

ROOT = Path(__file__).resolve().parents[2]
SRC = ROOT / "src"
INIT = SRC / "app" / "__init__.py"


def test_app_is_the_checkouts_package() -> None:
    assert Path(str(importlib.import_module("app").__file__)) == INIT


def test_the_distribution_is_not_named_like_the_import_package() -> None:
    """A public package called ``app`` is on PyPI: under that name, scanners and the dependency
    review could report that package as this project."""
    name = tomllib.loads((ROOT / "pyproject.toml").read_text(encoding="utf-8"))["project"]["name"]
    assert name != "app"
    lock = tomllib.loads((ROOT / "uv.lock").read_text(encoding="utf-8"))
    assert [p["name"] for p in lock["package"] if "registry" not in p["source"]] == [name]
    assert f'_pkg_version("{name}")' in (SRC / "app" / "__init__.py").read_text(encoding="utf-8")
    pretend = f"SETUPTOOLS_SCM_PRETEND_VERSION_FOR_{name.upper().replace('-', '_')}="
    assert pretend in (ROOT / "Dockerfile.backend").read_text(encoding="utf-8")


def test_no_installed_distribution_but_this_one_ships_app() -> None:
    """A dependency with a top-level ``app`` module would shadow the package without an error."""
    assert set(importlib.metadata.packages_distributions().get("app", [])) <= {"app-backend"}


@pytest.mark.parametrize("cwd", [".", "tests", "src", "charts", "/", "folder"])
def test_a_folder_named_app_never_wins(cwd: str, tmp_path: Path) -> None:
    """The image works in /app, the chart is charts/app: a folder without ``__init__.py`` is only a
    namespace package, which a regular package anywhere on the path beats."""
    (tmp_path / "app").mkdir()
    where = tmp_path if cwd == "folder" else ROOT / cwd
    result = subprocess.run(
        [sys.executable, "-c", "import app; print(app.__file__)"],
        cwd=where,
        env={**os.environ, "PYTHONPATH": str(SRC)},
        capture_output=True,
        text=True,
        check=False,
    )
    assert result.stdout.strip() == str(INIT), result.stderr


def test_the_old_package_name_cannot_be_imported_from_this_checkout() -> None:
    # -I -S: no PYTHONPATH and no site-packages, so no other checkout's editable install answers. A
    # folder left with only caches is a namespace package (no origin); a module in it fails.
    code = (
        "import sys; from importlib.util import find_spec; sys.path.insert(0, sys.argv[1]);"
        "old = find_spec(sys.argv[2]); print(old and old.origin, find_spec('app').origin)"
    )
    result = subprocess.run(
        [sys.executable, "-I", "-S", "-c", code, str(SRC), PLACEHOLDER_PACKAGE],
        capture_output=True,
        text=True,
        check=True,
    )
    assert result.stdout.split() == ["None", str(INIT)]
    assert not list((SRC / PLACEHOLDER_PACKAGE).rglob("*.py"))


def test_the_chart_asks_for_no_info_metric_the_backend_does_not_export() -> None:
    importlib.import_module("app.backend.build_info")
    exported = {s.name for family in REGISTRY.collect() for s in family.samples}
    assert "app_build_info" in exported
    texts = {
        path.relative_to(ROOT).as_posix(): path.read_text(encoding="utf-8")
        for path in (ROOT / "charts" / "app").rglob("*")
        if path.suffix in {".json", ".yaml", ".tpl"}
    }
    # The library's templates and dashboards are in the chart's committed package.
    texts |= {
        f"app-lib/{name}": text
        for name, text in library_files().items()
        if Path(name).suffix in {".json", ".yaml", ".tpl"}
    }
    asked = {
        (path, name)
        for path, text in texts.items()
        for name in re.findall(r"\b\w+_build_info\b", text)
    }
    assert asked
    assert {(path, name) for path, name in asked if name not in exported} == set()
