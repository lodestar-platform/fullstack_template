"""scripts/ci/chart-predates-bootstrap.sh: does a chart (a pull request's base, in the kind job)
still render its namespaces or the app's Role itself? Decided from the chart's render, both ways."""

from __future__ import annotations

import os
import re
import shutil
import subprocess
from pathlib import Path

import pytest

from tests.backend.test_chart_production_guard import find_helm, require_helm

ROOT = Path(__file__).resolve().parent.parent.parent
SCRIPT = ROOT / "scripts" / "ci" / "chart-predates-bootstrap.sh"
CHART = ROOT / "charts" / "your-service-name"
BASH: str = shutil.which("bash") or "/usr/bin/bash"


@pytest.fixture(scope="module")
def helm() -> str:
    return require_helm(find_helm(), ci=bool(os.environ.get("CI")))


def run(helm: str, chart: Path) -> subprocess.CompletedProcess[str]:
    env = {**os.environ, "PATH": f"{Path(helm).parent}{os.pathsep}{os.environ['PATH']}"}
    return subprocess.run(
        [BASH, str(SCRIPT), str(chart)], capture_output=True, text=True, env=env, check=False
    )


def tiny_chart(tmp_path: Path, template: str, name: str = "tiny") -> Path:
    """A chart with one template; bytes, so a test can write CRLF line ends."""
    chart = tmp_path / name
    (chart / "templates").mkdir(parents=True)
    (chart / "Chart.yaml").write_text(
        "apiVersion: v2\nname: tiny\nversion: 0.1.0\n", encoding="utf-8"
    )
    (chart / "templates" / "a.yaml").write_bytes(template.encode())
    return chart


def chart_copy(tmp_path: Path, key: str) -> Path:
    copy = tmp_path / "chart"
    shutil.copytree(CHART, copy)
    values = copy / "values.yaml"
    text = values.read_text(encoding="utf-8")
    pattern = rf"(^{key}:\n(?:  .*\n)*?)  create: false"
    new, count = re.subn(pattern, r"\1  create: true", text, count=1, flags=re.MULTILINE)
    assert count == 1, key
    values.write_text(new, encoding="utf-8")
    return copy


def test_the_current_chart_does_not_predate_the_bootstrap(helm: str) -> None:
    result = run(helm, CHART)
    assert result.returncode == 1, result.stderr
    assert "renders no Namespace, Role or RoleBinding" in result.stdout


@pytest.mark.parametrize("key", ["namespaces", "rbac"])
def test_a_chart_that_renders_namespaces_or_the_app_role_predates_it(
    helm: str, tmp_path: Path, key: str
) -> None:
    result = run(helm, chart_copy(tmp_path, key))
    assert result.returncode == 0, result.stderr
    assert "predates the bootstrap" in result.stdout


def test_a_chart_that_does_not_render_is_an_error(helm: str, tmp_path: Path) -> None:
    broken = tmp_path / "broken"
    shutil.copytree(CHART, broken)
    (broken / "templates" / "broken.yaml").write_text('{{ fail "boom" }}\n', encoding="utf-8")
    result = run(helm, broken)
    assert result.returncode == 2  # noqa: PLR2004
    assert "boom" in result.stderr


@pytest.mark.parametrize(
    "kind_line",
    [
        'kind: "Role"',
        "kind: 'Role'",
        "kind: Role # note",
        'kind: "RoleBinding" # note',
        "kind: Namespace",
    ],
)
def test_a_quoted_or_commented_kind_still_counts(helm: str, tmp_path: Path, kind_line: str) -> None:
    chart = tiny_chart(tmp_path, f"apiVersion: v1\n{kind_line}\nmetadata:\n  name: a\n")
    result = run(helm, chart)
    assert result.returncode == 0, result.stderr
    assert "predates the bootstrap" in result.stdout


def test_crlf_line_ends_still_count(helm: str, tmp_path: Path) -> None:
    chart = tiny_chart(tmp_path, "apiVersion: v1\r\nkind: Role\r\nmetadata:\r\n  name: a\r\n")
    result = run(helm, chart)
    assert result.returncode == 0, result.stderr


def test_a_chart_without_these_kinds_is_answered_with_1(helm: str, tmp_path: Path) -> None:
    chart = tiny_chart(tmp_path, 'apiVersion: v1\nkind: "ConfigMap"\nmetadata:\n  name: a\n')
    assert run(helm, chart).returncode == 1


def test_a_chart_that_renders_nothing_is_2_not_1(helm: str, tmp_path: Path) -> None:
    chart = tiny_chart(tmp_path, "{{- if false }}\nkind: Role\n{{- end }}\n")
    result = run(helm, chart)
    assert result.returncode == 2  # noqa: PLR2004
    assert "no kind" in result.stderr


def test_a_render_without_any_kind_line_is_2(helm: str, tmp_path: Path) -> None:
    chart = tiny_chart(tmp_path, "# only a comment\n")
    assert run(helm, chart).returncode == 2  # noqa: PLR2004


def test_a_missing_helm_is_2_not_127(tmp_path: Path) -> None:
    chart = tiny_chart(tmp_path, "kind: Role\n")
    if shutil.which("helm", path="/usr/bin:/bin"):
        pytest.skip("a system helm is installed")
    env = {"PATH": "/usr/bin:/bin", "HOME": str(tmp_path)}
    result = subprocess.run(
        [BASH, str(SCRIPT), str(chart)], capture_output=True, text=True, env=env, check=False
    )
    assert result.returncode == 2  # noqa: PLR2004
    assert "helm" in result.stderr


def test_a_helm_that_fails_is_2_never_0_or_1(tmp_path: Path) -> None:
    """helm fails in a way the script does not name (a stand-in): the answer is 2."""
    chart = tiny_chart(tmp_path, "kind: Role\n")
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    fake = bin_dir / "helm"
    fake.write_text("#!/bin/sh\nexit 7\n", encoding="utf-8")
    fake.chmod(0o755)
    env = {**os.environ, "PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}"}
    result = subprocess.run(
        [BASH, str(SCRIPT), str(chart)], capture_output=True, text=True, env=env, check=False
    )
    assert result.returncode == 2  # noqa: PLR2004


def test_help_exits_0_and_a_stray_call_exits_2() -> None:
    ok = subprocess.run([BASH, str(SCRIPT), "--help"], capture_output=True, text=True, check=False)
    assert ok.returncode == 0
    assert "usage: chart-predates-bootstrap.sh" in ok.stdout
    bad = subprocess.run([BASH, str(SCRIPT)], capture_output=True, text=True, check=False)
    assert bad.returncode == 2  # noqa: PLR2004


def test_a_command_that_fails_outside_a_condition_is_2_through_the_error_trap(
    helm: str, tmp_path: Path
) -> None:
    """tr (run on the render, not in an `if`) fails with 5: the error trap turns it into 2."""
    chart = tiny_chart(tmp_path, "kind: Role\n")
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    fake = bin_dir / "tr"
    fake.write_text("#!/bin/sh\nexit 5\n", encoding="utf-8")
    fake.chmod(0o755)
    env = {
        **os.environ,
        "PATH": f"{bin_dir}{os.pathsep}{Path(helm).parent}{os.pathsep}{os.environ['PATH']}",
    }
    result = subprocess.run(
        [BASH, str(SCRIPT), str(chart)], capture_output=True, text=True, env=env, check=False
    )
    assert result.returncode == 2  # noqa: PLR2004
