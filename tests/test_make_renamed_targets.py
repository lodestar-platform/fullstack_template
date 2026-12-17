# your-service-name — adaptable service template (see wiki/getting-started.md)
"""The make targets renamed to their NAMING.md names (class B): each old name prints one warning,
then runs the new target; the new name prints none; plain `make` prints the help."""

from __future__ import annotations

import os
import subprocess
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent

# old name, what it runs instead (as the warning and the sub-make name it)
RENAMED = [
    ("test-unit", "unit-test"),
    ("test-integration", "integration-test"),
    ("test-e2e", "e2e-test"),
    ("test-contract", "contract-test"),
    ("test-live", "live-test"),
    ("dev-tools-list", "tools-list"),
    ("dev-tools-outdated", "tools-outdated"),
    ("dev-tools-upgrade", "tools-upgrade"),
    ("check-all-dry", "check"),
    ("check-all", "fmt check"),
    ("deploy", "k8s-deploy"),
    ("certs", "k8s-certs"),
    ("secrets", "k8s-secrets"),
    ("rebuild-and-roll", "k8s-rebuild-and-roll"),
    ("kubeconform", "k8s-schemas-check"),
    ("lock", "lock-refresh"),
    ("check-updates", "lock-outdated"),
    ("export-requirements", "lock-export"),
    ("check-requirements-sync", "lock-check"),
    ("check-toml", "python-toml-check"),
    ("build", "python-build"),
    ("all", "help"),
    ("install", "python-install"),
    ("develop", "python-install-dev"),
    ("precommit", "hooks-run"),
    ("shellcheck", "shell-lint"),
    ("clean-all", "clean"),
    ("test-coverage", "unit-test"),
    ("test-coverage-xml", "unit-test"),
    ("test-cov-html", "unit-test-html"),
    ("test-coverage-rep", "unit-test-report"),
    ("test-coverage-file", "unit-test-report"),
    ("test-fast", "unit-test-failed"),
    ("test-file", "unit-test-file"),
    ("test-file-function", "unit-test-file"),
]

# The old clean parts: each warns "use make clean" and then removes only its own part.
CLEAN_PARTS = {
    "clean-build": "Removing build artifacts",
    "clean-logs": "Removing DEV log files",
    "clean-cache": "Removing cache files",
    "clean-coverage": "Removing coverage data",
    "clean-pyc": "Removing .pyc",
}


def run_make(args: list[str]) -> subprocess.CompletedProcess[str]:
    """make, started from a clean environment: a parent make's flags and markers (these tests run
    inside `make test`) and any HELM_* or DEPLOY_* variable of the caller are dropped."""
    drop = ("HELM_", "DEPLOY_", "MAKEFLAGS", "MFLAGS", "MAKELEVEL", "MAKEOVERRIDES")
    environ = {k: v for k, v in os.environ.items() if not k.startswith(drop)}
    return subprocess.run(
        ["make", *args],  # noqa: S607 - make from PATH
        cwd=ROOT,
        capture_output=True,
        text=True,
        check=False,
        env={**environ, "NO_COLOR": "1", "LIB_TS": "0"},
    )


@pytest.mark.parametrize(("old", "new"), RENAMED)
def test_an_old_target_warns_once_and_runs_the_new_one(old: str, new: str) -> None:
    done = run_make(["-n", old])
    assert done.returncode == 0, done.stderr
    warning = f"⚠ make {old} is deprecated and goes at the next minor release: use make {new}"
    assert done.stderr.splitlines().count(warning) == 1
    assert done.stderr.count("⚠") == 1
    # `make -n a b` prints a's recipe, then b's.
    expected = "".join(run_make(["-n", t]).stdout for t in new.split())
    assert expected.strip()
    assert expected in done.stdout


@pytest.mark.parametrize("new", [n for _, n in RENAMED if " " not in n])
def test_a_new_target_prints_no_warning(new: str) -> None:
    done = run_make(["-n", new])
    assert done.returncode == 0, done.stderr
    assert "⚠" not in done.stderr


@pytest.mark.parametrize("target", ["unit-test", "test-unit"])
def test_the_exit_status_and_command_line_variables_pass_through(target: str) -> None:
    done = run_make([target, "PYTHON=false"])
    assert done.returncode != 0
    # It failed in the replacement's own command (PYTHON=false reached it), not for a missing rule.
    assert "false -m pytest" in done.stdout + done.stderr
    assert "No rule to make target" not in done.stderr
    if target == "test-unit":
        assert "⚠ make test-unit is deprecated" in done.stderr


@pytest.mark.parametrize("jobs", [[], ["-j4"]])
def test_check_all_runs_fmt_then_check_even_in_parallel(jobs: list[str]) -> None:
    done = run_make(["-n", *jobs, "check-all"])
    assert done.returncode == 0, done.stderr
    fmt, check = (run_make(["-n", t]).stdout.splitlines() for t in ("fmt", "check"))
    lines = done.stdout.splitlines()
    only_check = [ln for ln in check if ln not in fmt]
    assert only_check
    # Under -j a target's own prerequisites may print in any order; fmt as a whole comes first.
    assert max(lines.index(ln) for ln in fmt) < min(lines.index(ln) for ln in only_check)


def test_plain_make_prints_the_help_with_every_new_name() -> None:
    done = run_make([])
    assert done.returncode == 0, done.stderr
    assert "Available Makefile commands:" in done.stdout
    assert "Renamed (the old names work until the next minor release):" in done.stdout
    for old, new in RENAMED:
        assert f"{old} → {new}" in done.stdout
    for old in CLEAN_PARTS:
        assert f"{old} → clean" in done.stdout
    new_names = (
        "fmt check unit-test k8s-deploy lock-refresh python-build python-install "
        "python-install-dev hooks-run shell-lint clean unit-test-html unit-test-report "
        "unit-test-file unit-test-failed"
    )
    for new in new_names.split():
        assert any(line.split()[:1] == [new] for line in done.stdout.splitlines()), new


def commands(dry_run: str) -> list[str]:
    """A dry run's command lines, without the alias warning's printf line."""
    return [ln for ln in dry_run.splitlines() if "is deprecated and goes at" not in ln]


def test_clean_is_the_five_parts_one_after_the_other() -> None:
    expected = [ln for old in CLEAN_PARTS for ln in commands(run_make(["-n", old]).stdout)]
    whole = commands(run_make(["-n", "clean"]).stdout)
    # Only the closing message is clean's own.
    assert whole == [
        *expected,
        'echo ""',
        'echo "All build, test, log, and cache artifacts have been removed."',
    ]


def test_clean_runs_all_five_parts() -> None:
    done = run_make(["-n", "clean"])
    assert done.returncode == 0, done.stderr
    assert "⚠" not in done.stderr
    for marker in CLEAN_PARTS.values():
        assert marker in done.stdout
    assert "coverage erase" in done.stdout
    assert "*.egg-info" in done.stdout


@pytest.mark.parametrize("old", CLEAN_PARTS)
def test_an_old_clean_part_warns_once_and_removes_only_its_own_part(old: str) -> None:
    done = run_make(["-n", old])
    assert done.returncode == 0, done.stderr
    warning = f"⚠ make {old} is deprecated and goes at the next minor release: use make clean"
    assert done.stderr.splitlines().count(warning) == 1
    assert done.stderr.count("⚠") == 1
    assert CLEAN_PARTS[old] in done.stdout
    assert not [m for o, m in CLEAN_PARTS.items() if o != old and m in done.stdout]
    assert commands(done.stdout)


def test_unit_test_report_is_the_whole_report_or_one_file() -> None:
    whole = run_make(["-n", "unit-test-report"])
    assert whole.returncode == 0, whole.stderr
    assert whole.stdout.strip() == "coverage report -m"
    one = run_make(["-n", "unit-test-report", "FILE=src/x.py"])
    assert one.stdout.strip() == "coverage report -m src/x.py"
    old = run_make(["-n", "test-coverage-file", "FILE=src/x.py"])
    assert old.stdout.splitlines()[-1] == "coverage report -m src/x.py"
    assert old.stderr.count("⚠ make test-coverage-file is deprecated") == 1


def test_unit_test_file_runs_a_file_or_one_function() -> None:
    one = run_make(["-n", "unit-test-file", "FILE=tests/a.py"])
    assert one.returncode == 0, one.stderr
    assert "-m pytest tests/a.py -v" in one.stdout
    func = run_make(["-n", "unit-test-file", "FILE=tests/a.py", "FUNC=test_b"])
    assert "-m pytest tests/a.py::test_b -v" in func.stdout
    old = run_make(["-n", "test-file-function", "FILE=tests/a.py", "FUNC=test_b"])
    assert "-m pytest tests/a.py::test_b -v" in old.stdout
    assert old.stderr.count("⚠ make test-file-function is deprecated") == 1


def test_unit_test_file_without_a_file_says_how_to_call_it() -> None:
    done = run_make(["unit-test-file", f"PYTHON={sys.executable}"])
    assert done.returncode != 0
    assert "Usage: make unit-test-file FILE=path/to/file.py" in done.stdout
