# Adaptable service template (see wiki/getting-started.md)
"""What a test needs of the library chart app-lib, read in memory from the package the chart commits.

The one place for it: the chart's own values hold only the project's keys, and its templates hold no
object, so a default or a template text is read from the package."""

from __future__ import annotations

import tarfile
from pathlib import Path
from typing import Any

import yaml

from scripts.chart_schema import merge
from scripts.check_thin_chart import LIBRARY_KEY, find_package, read_library

CHART = Path(__file__).resolve().parents[2] / "charts" / "app"


def library_files(chart: Path = CHART) -> dict[str, str]:
    """The text of each file of the package, by its path below ``app-lib/``."""
    with tarfile.open(find_package(chart), "r:gz") as tar:
        files = {
            member.name.removeprefix(f"{LIBRARY_KEY}/"): stream.read().decode()
            for member in tar
            if member.isfile() and (stream := tar.extractfile(member))
        }
    assert files, "the library's package is empty"
    return files


def library_file(name: str, chart: Path = CHART) -> str:
    return library_files(chart)[name]


def merged_values(*names: str, chart: Path = CHART) -> dict[str, Any]:
    """The values the templates see: the library's defaults, the chart's values.yaml, then the named
    files of the chart."""
    values = read_library(chart)[1]
    for name in ("values.yaml", *names):
        values = merge(values, yaml.safe_load((chart / name).read_text("utf-8")) or {})
    assert isinstance(values, dict)
    return values


def unpack_library(chart: Path) -> Path:
    """In a copy of the chart, the package as a folder, so that a test can change a file of it."""
    package = find_package(chart)
    with tarfile.open(package, "r:gz") as tar:
        tar.extractall(package.parent, filter="data")
    package.unlink()
    return package.parent / LIBRARY_KEY


def one(manifests: str | list[dict[str, Any]], kind: str, name: str = "") -> dict[str, Any]:
    """The one object of a render with this kind, and this name when given."""
    docs = list(yaml.safe_load_all(manifests)) if isinstance(manifests, str) else manifests
    found = [
        d for d in docs if d and d["kind"] == kind and name in ("", str(d["metadata"]["name"]))
    ]
    assert len(found) == 1, f"{len(found)} objects of kind {kind} {name} in the render"
    return dict(found[0])
