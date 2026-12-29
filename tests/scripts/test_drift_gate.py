"""scripts/ci/drift_gate.py: does an environment's live-drift check run, in both deploy modes."""

from __future__ import annotations

import os
import subprocess
import sys
import tempfile
from pathlib import Path

import pytest

SCRIPT = Path(__file__).resolve().parents[2] / "scripts" / "ci" / "drift_gate.py"
BASE = {
    "ENVIRONMENT": "dev",
    "REF": "refs/heads/main",
    "DEPLOYED": '{"sha": "' + "a" * 40 + '", "ref": "main", "digests": {}}',
    "DEPLOY_MODE": "",
    "DRIFT_WIF_PROVIDER": "",
    "DRIFT_SA": "",
    "DRIFT_KUBECONFIG_SET": "false",
}
CREDENTIAL = {
    "gke": {
        "DRIFT_WIF_PROVIDER": "projects/1/locations/global/workloadIdentityPools/g/providers/p",
        "DRIFT_SA": "gh-drift-dev@your-project.iam.gserviceaccount.com",
    },
    "kubeconfig": {"DEPLOY_MODE": "kubeconfig", "DRIFT_KUBECONFIG_SET": "true"},
}
MISSING = {"gke": ("DRIFT_WIF_PROVIDER", "DRIFT_SA"), "kubeconfig": ("DRIFT_KUBECONFIG_B64",)}


def gate(tmp: Path, **change: str) -> tuple[int, str, str]:
    tmp = Path(tempfile.mkdtemp(dir=tmp))
    out, summary = tmp / "out", tmp / "summary"
    env = {**os.environ, **BASE, **change}
    env |= {"GITHUB_OUTPUT": str(out), "GITHUB_STEP_SUMMARY": str(summary)}
    done = subprocess.run(
        [sys.executable, "-I", str(SCRIPT)], env=env, capture_output=True, text=True, check=False
    )
    read = [p.read_text() if p.exists() else "" for p in (out, summary)]
    return done.returncode, read[0], read[1] + done.stdout


@pytest.mark.parametrize("mode", ["gke", "kubeconfig"])
def test_with_its_credential_it_runs(tmp_path: Path, mode: str) -> None:
    assert gate(tmp_path, **CREDENTIAL[mode])[:2] == (0, "run=true\n")


@pytest.mark.parametrize("mode", ["gke", "kubeconfig"])
def test_without_its_credential_it_skips_with_a_notice(tmp_path: Path, mode: str) -> None:
    change = {"DEPLOY_MODE": mode} if mode == "kubeconfig" else {}
    rc, out, said = gate(tmp_path, **change)
    assert (rc, out) == (0, "run=false\n")
    assert "::notice::drift-dev: skipped" in said
    for name in MISSING[mode]:
        assert name in said


def test_the_other_modes_credential_does_not_count(tmp_path: Path) -> None:
    assert gate(tmp_path, **CREDENTIAL["gke"], DEPLOY_MODE="kubeconfig")[1] == "run=false\n"
    assert gate(tmp_path, DRIFT_KUBECONFIG_SET="true")[1] == "run=false\n"


@pytest.mark.parametrize("mode", ["gke", "kubeconfig"])
def test_a_run_from_another_branch_skips(tmp_path: Path, mode: str) -> None:
    rc, out, said = gate(tmp_path, **CREDENTIAL[mode], REF="refs/heads/feature")
    assert (rc, out) == (0, "run=false\n")
    assert "main" in said


@pytest.mark.parametrize(
    ("deployed", "reason"),
    [
        ('{"skip": "no successful deployment"}', "no successful deployment"),
        ("null", "no deployment"),
    ],
)
def test_nothing_to_compare_skips_with_its_reason(
    tmp_path: Path, deployed: str, reason: str
) -> None:
    rc, out, said = gate(tmp_path, **CREDENTIAL["gke"], DEPLOYED=deployed)
    assert (rc, out) == (0, "run=false\n")
    assert f"drift-dev: skipped: {reason}" in said


def test_an_unknown_mode_fails(tmp_path: Path) -> None:
    rc, out, _ = gate(tmp_path, DEPLOY_MODE="kubeconfg")
    assert rc == 1
    assert out == ""
