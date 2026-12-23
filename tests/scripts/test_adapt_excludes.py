"""One exclude list: the adapter and the leftover check both read infra/adapt/excludes.txt."""

from __future__ import annotations

import importlib.util
import subprocess
import sys
import tomllib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
ADAPT = ROOT / "infra" / "adapt"
LISTED = [
    ln.strip()
    for ln in (ADAPT / "excludes.txt").read_text(encoding="utf-8").splitlines()
    if ln.strip() and not ln.startswith("#")
]
READERS = [
    ADAPT / "replace_service_name.py",
    ADAPT / "adopt_stamp.py",
    ADAPT / "replace-service-name.sh",
    ADAPT / "adopt.sh",
    ROOT / "scripts" / "ci" / "check-placeholder-leftovers.sh",
]


def _common() -> object:
    sys.path.insert(0, str(ADAPT))
    spec = importlib.util.spec_from_file_location("adapt_common", ADAPT / "_common.py")
    assert spec
    assert spec.loader
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def test_the_adapter_default_is_the_file_list() -> None:
    assert _common().load_excludes() == set(LISTED)  # type: ignore[attr-defined]


def test_no_script_keeps_a_second_hand_written_list() -> None:
    for path in READERS:
        text = path.read_text(encoding="utf-8")
        assert ".mypy_cache" not in text, f"{path.name} hard-codes an exclude list"
        assert "wiki," not in text, f"{path.name} hard-codes an exclude list"


def test_the_leftover_check_reads_the_same_file() -> None:
    text = (ROOT / "scripts" / "ci" / "check-placeholder-leftovers.sh").read_text(encoding="utf-8")
    assert "infra/adapt/excludes.txt" in text


def test_adapter_help_names_the_shared_file() -> None:
    out = subprocess.run(
        [sys.executable, str(ADAPT / "replace_service_name.py"), "--help"],
        capture_output=True,
        text=True,
        check=True,
    ).stdout
    assert "excludes.txt" in out


def test_tool_installs_and_build_output_are_excluded() -> None:
    required = {".tools", "node_modules", "frontend/node_modules", "frontend/.next", "output"}
    required |= {".venv", ".adapt-backup"}
    assert required <= set(LISTED)


def test_the_adapter_rewrites_uv_lock_so_the_locked_project_name_follows_the_rename() -> None:
    exts = _common().DEFAULT_INCLUDE_EXTS.split(",")  # type: ignore[attr-defined]
    assert ".lock" in exts


def test_a_rename_reaches_the_paths_a_text_fixture_names(tmp_path: Path) -> None:
    """The change filter's cases are a .txt file of paths; an adopted copy names its own."""
    under, dash = "your_" + "service_name", "your-" + "service-name"
    (tmp_path / "src" / under).mkdir(parents=True)
    (tmp_path / "src" / under / "__init__.py").write_text("")
    cases = tmp_path / "cases.txt"
    cases.write_text(f"M src/{under}/serve.py\nM charts/{dash}/values.yaml\n", encoding="utf-8")
    result = subprocess.run(
        [  # noqa: S607
            "bash", str(ADAPT / "replace-service-name.sh"),
            "-n", "my_svc", "-o", under, "-r", str(tmp_path),
        ],
        cwd=tmp_path, capture_output=True, text=True, check=False,
    )  # fmt: skip
    assert result.returncode == 0, result.stdout + result.stderr
    assert cases.read_text(encoding="utf-8") == (
        "M src/my_svc/serve.py\nM charts/my-svc/values.yaml\n"
    )


def test_a_rename_leaves_the_fixed_package_name_in_pyproject_and_uv_lock(tmp_path: Path) -> None:
    """The package is ``app`` in every project: the adapter replaces the placeholder, never that."""
    root = tmp_path / "repo"
    (root / "src" / "app").mkdir(parents=True)
    (root / "src" / "app" / "__init__.py").write_text("")
    for name in ("pyproject.toml", "uv.lock"):
        (root / name).write_text((ROOT / name).read_text(encoding="utf-8"), encoding="utf-8")
    result = subprocess.run(
        ["bash", str(ADAPT / "replace-service-name.sh"), "-n", "my_svc", "-r", str(root)],  # noqa: S607
        cwd=root,
        capture_output=True,
        text=True,
        check=False,
    )
    assert result.returncode == 0, result.stdout + result.stderr
    pyproject = tomllib.loads((root / "pyproject.toml").read_text(encoding="utf-8"))
    lock = tomllib.loads((root / "uv.lock").read_text(encoding="utf-8"))
    assert pyproject["project"]["name"] == "app-backend"
    assert [p["name"] for p in lock["package"] if "registry" not in p["source"]] == ["app-backend"]
    assert (root / "src" / "app" / "__init__.py").is_file()


def test_the_fixed_package_name_is_refused_as_the_name_to_replace(tmp_path: Path) -> None:
    """``--old-name app`` would rewrite every ``app``: the folders, ``app.state``, the chart."""
    (tmp_path / "echo.py").write_text("app = 1\n", encoding="utf-8")
    result = subprocess.run(
        ["bash", str(ADAPT / "replace-service-name.sh"), "-n", "my_svc", "-o", "app"],  # noqa: S607
        cwd=tmp_path,
        capture_output=True,
        text=True,
        check=False,
    )
    assert result.returncode != 0
    assert "never renamed" in result.stderr
    assert (tmp_path / "echo.py").read_text(encoding="utf-8") == "app = 1\n"
