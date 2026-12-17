# your-service-name — adaptable service template (see wiki/getting-started.md)
"""The Makefile's deploy variables (DEPLOY_ENV, DEPLOY_RELEASE, DEPLOY_VALUES, DEPLOY_ARGS) and the
HELM_* names that still work for one minor release (NAMING.md class B): the new name wins, an old
name alone is used and prints one warning, neither gives the default."""

from __future__ import annotations

import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent

# old name, new name, the target that shows it, a value, the text the dry run prints for it
CASES = [
    ("HELM_ENV", "DEPLOY_ENV", "k8s-apply", "qa", "--env qa"),
    ("HELM_RELEASE", "DEPLOY_RELEASE", "k8s-apply", "acme", 'DEPLOY_RELEASE="acme"'),
    ("HELM_VALUES", "DEPLOY_VALUES", "k8s-apply", "x.yaml", "--values x.yaml"),
    ("HELM_ARGS", "DEPLOY_ARGS", "deploy", "--only backend", "--only backend"),
]
DEFAULTS = {"DEPLOY_ENV": "--env dev", "DEPLOY_RELEASE": 'DEPLOY_RELEASE="your-service-name"'}


def make(target: str, *variables: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        ["make", "-s", "-n", target, *variables],  # noqa: S607 - make from PATH
        cwd=ROOT,
        capture_output=True,
        text=True,
        check=True,
    )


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
