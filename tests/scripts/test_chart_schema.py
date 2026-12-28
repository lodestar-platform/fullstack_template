"""scripts/chart_schema.py: the project's generated schema is current, and the merged values of
each environment pass the full schema (Helm itself checks only the values before the merge)."""

from __future__ import annotations

import io
import json
import shutil
import subprocess
import sys
import tarfile
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts" / "chart_schema.py"
CHART = ROOT / "charts" / "app"
HELM = ROOT / ".tools" / "bin" / "helm"
PACKED = "app-lib/values.full.schema.json"


def check(command: str, chart: Path, *args: str) -> subprocess.CompletedProcess[str]:
    helm = str(HELM) if HELM.is_file() else shutil.which("helm")
    if command == "merged":
        if not helm:
            pytest.skip("no helm: scripts/tools.sh install helm4")
        args = (*args, "--helm", helm)
    return subprocess.run(
        [sys.executable, str(SCRIPT), command, str(chart), *args],
        capture_output=True,
        text=True,
        check=False,
        timeout=120,
    )


@pytest.fixture
def chart(tmp_path: Path) -> Path:
    return Path(shutil.copytree(CHART, tmp_path / "app", ignore=shutil.ignore_patterns("tests")))


def add(file: Path, text: str) -> None:
    file.write_text(file.read_text("utf-8") + text, "utf-8")


def repack(chart: Path, schema: str | None) -> None:
    """The package with another full schema, or without one."""
    [package] = (chart / "charts").glob("app-lib-*.tgz")
    with tarfile.open(package) as tar:
        files = {m.name: tar.extractfile(m).read() for m in tar if m.isfile()}
    assert PACKED in files
    del files[PACKED]
    if schema is not None:
        files[PACKED] = schema.encode()
    with tarfile.open(package, "w:gz") as tar:
        for name, data in files.items():
            info = tarfile.TarInfo(name)
            info.size = len(data)
            tar.addfile(info, io.BytesIO(data))


def packed_schema(chart: Path) -> dict:
    [package] = (chart / "charts").glob("app-lib-*.tgz")
    with tarfile.open(package) as tar:
        return json.loads(tar.extractfile(PACKED).read())


def test_the_committed_schema_is_the_generated_one() -> None:
    done = check("generate", CHART, "--check")
    assert done.returncode == 0, done.stdout + done.stderr


@pytest.mark.parametrize("source", ["the package", "values.schema.local.json"])
def test_a_stale_schema_is_red(chart: Path, source: str) -> None:
    added = {"added": {"type": "string"}}
    if source == "the package":
        schema = packed_schema(chart)
        schema["properties"] |= added
        repack(chart, json.dumps(schema))
    else:
        (chart / source).write_text(json.dumps({"properties": added}), "utf-8")
    done = check("generate", chart, "--check")
    assert done.returncode == 1
    assert "values.schema.json is stale" in done.stdout
    assert check("generate", chart).returncode == 0
    assert check("generate", chart, "--check").returncode == 0


@pytest.mark.parametrize("command", ["generate", "merged"])
def test_a_package_without_the_full_schema_is_misuse(chart: Path, command: str) -> None:
    repack(chart, None)
    done = check(command, chart)
    assert done.returncode == 2, done.stdout + done.stderr  # noqa: PLR2004
    assert PACKED in done.stderr


def test_the_project_schema_requires_no_key_that_the_library_has_a_default_for() -> None:
    schema = json.loads((CHART / "values.schema.json").read_text("utf-8"))
    assert schema["properties"]["app-lib"] == {"type": "object"}
    assert schema["$comment"].endswith("do not edit.")
    external = schema["properties"]["secrets"]["properties"]["externalSecret"]
    # keys and refreshInterval have a default; the store's name and key template are the project's.
    assert external["then"]["required"] == ["secretStoreRef", "remoteKeyTemplate"]
    assert external["properties"]["secretStoreRef"]["required"] == ["name"]
    assert schema["required"] == ["environment"]


def test_the_merged_values_of_every_environment_pass() -> None:
    done = check("merged", CHART)
    assert done.returncode == 0, done.stdout + done.stderr
    assert "dev, qa, prod" in done.stdout


def test_a_required_key_missing_after_the_merge_is_red_and_named(chart: Path) -> None:
    # Below app-lib: a null removes the library's default; the project's schema lets it through.
    qa = chart / "values.qa.yaml"
    add(qa, "\napp-lib: {secrets: {externalSecret: {refreshInterval: null}}}\n")
    done = check("merged", chart)
    assert done.returncode == 1, done.stdout + done.stderr
    assert "values.qa.yaml" in done.stdout
    assert "missing property 'refreshInterval'" in done.stdout
    assert "values.dev.yaml" not in done.stdout


def test_a_wrong_value_that_only_the_full_schema_sees_is_red(chart: Path) -> None:
    add(chart / "values.dev.yaml", "\napp-lib: {rollout: {minReadySeconds: soon}}\n")
    done = check("merged", chart)
    assert done.returncode == 1, done.stdout + done.stderr
    assert "/rollout/minReadySeconds" in done.stdout


def test_no_environment_file_is_misuse(chart: Path) -> None:
    for env in ("dev", "qa", "prod"):
        (chart / f"values.{env}.yaml").unlink()
    done = check("merged", chart)
    assert done.returncode == 2  # noqa: PLR2004
    assert "no values.dev.yaml" in done.stderr
