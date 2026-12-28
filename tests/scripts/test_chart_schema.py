"""scripts/chart_schema.py: the project's generated schema is current, and the merged values of
each environment pass the full schema (Helm itself checks only the values before the merge)."""

from __future__ import annotations

import json
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts" / "chart_schema.py"
CHART = ROOT / "charts" / "app"
HELM = ROOT / ".tools" / "bin" / "helm"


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


def test_the_committed_schema_is_the_generated_one() -> None:
    done = check("generate", CHART, "--check")
    assert done.returncode == 0, done.stdout + done.stderr


@pytest.mark.parametrize("source", ["values.schema.library.json", "values.schema.local.json"])
def test_a_stale_schema_is_red(chart: Path, source: str) -> None:
    file = chart / source
    schema = json.loads(file.read_text("utf-8"))
    schema.setdefault("properties", {})["added"] = {"type": "string"}
    file.write_text(json.dumps(schema), "utf-8")
    done = check("generate", chart, "--check")
    assert done.returncode == 1
    assert "values.schema.json is stale" in done.stdout
    assert check("generate", chart).returncode == 0
    assert check("generate", chart, "--check").returncode == 0


def test_the_project_schema_requires_no_key_that_the_library_has_a_default_for() -> None:
    schema = json.loads((CHART / "values.schema.json").read_text("utf-8"))
    assert schema["properties"]["app-lib"] == {"type": "object"}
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
