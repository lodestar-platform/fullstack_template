# your-service-name — adaptable service template (see wiki/getting-started.md)
"""The Makefile's deploy variables (DEPLOY_ENV, DEPLOY_RELEASE, DEPLOY_VALUES, DEPLOY_ARGS) and the
HELM_* names that still work for one minor release (NAMING.md class B): the new name wins, an old
name alone is used and prints one warning, neither gives the default."""

from __future__ import annotations

import os
import re
import subprocess
from pathlib import Path

import pytest

from tests.utils.template_tree import project_name

ROOT = Path(__file__).resolve().parent.parent

# old name, new name, the target that shows it, a value, the text the dry run prints for it
CASES = [
    ("HELM_ENV", "DEPLOY_ENV", "k8s-apply", "qa", "--env qa"),
    ("HELM_RELEASE", "DEPLOY_RELEASE", "k8s-apply", "acme", 'DEPLOY_RELEASE="acme"'),
    ("HELM_VALUES", "DEPLOY_VALUES", "k8s-apply", "x.yaml", "--values x.yaml"),
    ("HELM_ARGS", "DEPLOY_ARGS", "k8s-deploy", "--only backend", "--only backend"),
]
DEFAULTS = {"DEPLOY_ENV": "--env dev", "DEPLOY_RELEASE": f'DEPLOY_RELEASE="{project_name(ROOT)}"'}
# The Makefile has at least this many recipe lines that use a deploy variable; fewer means that the
# search below no longer finds them.
MIN_DEPLOY_RECIPE_LINES = 16


def run_make(
    args: list[str], extra_env: dict[str, str] | None = None
) -> subprocess.CompletedProcess[str]:
    """make, started from a clean environment: a parent make's flags and markers (these tests run
    inside `make test`) and any HELM_* or DEPLOY_* variable of the caller are dropped."""
    drop = ("HELM_", "DEPLOY_", "MAKEFLAGS", "MFLAGS", "MAKELEVEL", "MAKEOVERRIDES")
    environ = {k: v for k, v in os.environ.items() if not k.startswith(drop)}
    return subprocess.run(
        ["make", *args],  # noqa: S607 - make from PATH
        cwd=ROOT,
        capture_output=True,
        text=True,
        check=True,
        env={**environ, "NO_COLOR": "1", "LIB_TS": "0", **(extra_env or {})},
    )


def make(target: str, *variables: str) -> subprocess.CompletedProcess[str]:
    return run_make(["-s", "-n", target, *variables])


@pytest.mark.parametrize(("old", "new", "target", "value", "shows"), CASES)
def test_an_old_deploy_variable_works_and_warns_once(
    old: str, new: str, target: str, value: str, shows: str
) -> None:
    done = make(target, f"{old}={value}")
    assert shows in done.stdout
    assert done.stderr.count("⚠") == 1
    assert f"{old} is deprecated and goes at the next minor release: use {new}" in done.stderr


@pytest.mark.parametrize(("new", "target", "value", "shows"), [c[1:] for c in CASES])
def test_a_new_deploy_variable_works_without_a_warning(
    new: str, target: str, value: str, shows: str
) -> None:
    done = make(target, f"{new}={value}")
    assert shows in done.stdout
    assert "⚠" not in done.stderr


@pytest.mark.parametrize(("old", "new", "target", "value", "shows"), CASES)
def test_the_new_deploy_variable_wins_over_the_old_one(
    old: str, new: str, target: str, value: str, shows: str
) -> None:
    done = make(target, f"{new}={value}", f"{old}=zzz-old")
    assert shows in done.stdout
    assert "zzz-old" not in done.stdout


@pytest.mark.parametrize(("target", "shows"), [(c[2], c[4]) for c in CASES])
def test_with_neither_the_defaults_stand_without_a_warning(target: str, shows: str) -> None:
    done = make(target)
    assert all(text in done.stdout for text in DEFAULTS.values())
    assert shows not in done.stdout
    assert "⚠" not in done.stderr


# A real make run (not -n): a probe target sources common.sh, as db-backup, k8s-certs and
# smoke-test do.
PROBE = """_probe:
\t@bash -c 'source scripts/lib/common.sh; printf "%s\\\\n" "$$DEPLOY_RELEASE"'
_sub:
\t@$(MAKE) -f Makefile -f {extra} _probe
"""


def probe(
    tmp_path: Path, target: str, *args: str, env: dict[str, str] | None = None
) -> subprocess.CompletedProcess[str]:
    extra = tmp_path / "extra.mk"
    extra.write_text(PROBE.format(extra=extra))
    return run_make(["-s", "-f", "Makefile", "-f", str(extra), target, *args], env)


@pytest.mark.parametrize("target", ["_probe", "_sub"])
def test_an_old_release_on_the_command_line_reaches_a_script_with_one_warning(
    tmp_path: Path, target: str
) -> None:
    done = probe(tmp_path, target, "HELM_RELEASE=x")
    assert done.stdout.strip() == "x"
    assert done.stderr.count("⚠") == 1


@pytest.mark.parametrize("target", ["_probe", "_sub"])
def test_an_old_release_in_the_environment_reaches_a_script_with_one_warning(
    tmp_path: Path, target: str
) -> None:
    done = probe(tmp_path, target, env={"HELM_RELEASE": "x"})
    assert done.stdout.strip() == "x"
    assert done.stderr.count("⚠") == 1


def test_a_sub_make_does_not_warn_again_for_an_old_variable(tmp_path: Path) -> None:
    done = probe(tmp_path, "_sub", "HELM_ARGS=x")
    assert done.stderr.count("⚠") == 1


def test_the_new_release_alone_reaches_a_script_without_a_warning(tmp_path: Path) -> None:
    done = probe(tmp_path, "_sub", "DEPLOY_RELEASE=y")
    assert done.stdout.strip() == "y"
    assert "⚠" not in done.stderr


def test_a_make_started_inside_another_make_still_warns(tmp_path: Path) -> None:
    done = probe(tmp_path, "_probe", "HELM_RELEASE=x", env={"MAKELEVEL": "1", "MAKEFLAGS": "-s"})
    assert done.stdout.strip() == "x"
    assert done.stderr.count("⚠") == 1


def test_no_recipe_line_prints_a_deploy_variable() -> None:
    # Each may hold a misplaced `--set KEY=PASSWORD`: make prints a line without @, and an echo
    # prints the value before the script can refuse it.
    joined = (ROOT / "Makefile").read_text().replace("\\\n", " ")
    var = r"\$[({](DEPLOY|HELM)_(ENV|RELEASE|VALUES|ARGS)\b"
    lines = [ln for ln in joined.splitlines() if ln.startswith("\t") and re.search(var, ln)]
    assert len(lines) >= MIN_DEPLOY_RECIPE_LINES, lines
    assert [ln for ln in lines if not ln.startswith("\t@")] == []
    shown = re.compile(r"(\b(echo|printf)\b|\$[({](info|warning|error) ).*" + var)
    assert [ln for ln in lines if shown.search(ln)] == []
