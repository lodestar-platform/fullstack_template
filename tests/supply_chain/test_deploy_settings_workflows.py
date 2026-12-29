"""Identifying deploy values: a secret first, the variable as the fallback; six settings; masks.

Static, offline. The deploy, ops, drift and preview jobs that declare an `environment:` read each
identifying value as `secrets.X || vars.X`, and the deploy and the drift render get the same
settings. deploy.yml is a called workflow: an environment secret reaches it only when release.yml
passes it by name (`secrets:` of the caller, never `inherit`), so the names declared in deploy.yml,
passed by release.yml and read in deploy.yml are the same set.
"""

from __future__ import annotations

import re
from typing import Any, cast

import pytest

from tests.supply_chain._script_text import normal
from tests.supply_chain._workflows import WORKFLOWS, steps_of, workflow

IDENTIFYING = (
    "GCP_WIF_PROVIDER",
    "GCP_DEPLOYER_SA",
    "GCP_PROJECT_ID",
    "GKE_CLUSTER",
    "GKE_LOCATION",
    "EDGE_DOMAIN",
    "TRUSTED_PROXY_CIDRS",
    "DRIFT_WIF_PROVIDER",
    "DRIFT_SA",
    "PREVIEW_DOMAIN",
)
FILES = ("deploy.yml", "deploy-ops.yml", "drift.yml", "preview.yml")
SETTINGS = (
    "EDGE_MODE",
    "TRUSTED_PROXY_CIDRS",
    "TRUST_CF_CONNECTING_IP",
    "SECRET_STORE_NAME",
    "SECRET_STORE_KEY_TEMPLATE",
    "SECRET_STORE_PROPERTY",
)
DEPLOY_JOBS = ("deploy-dev", "deploy-qa", "deploy-prod")
MASK = "bash scripts/ci/mask-derived.sh"
COMPOSITE = "./.github/actions/cluster-access"
CLUSTER_LOGINS = 7  # deploy 3, ops 1, preview: deploy, cleanup, sweep


def _jobs(file: str) -> dict[str, Any]:
    return cast("dict[str, Any]", workflow(file)["jobs"])


def _read(file: str) -> str:
    return (WORKFLOWS / file).read_text(encoding="utf-8")


def _step(job: dict[str, Any], needle: str) -> dict[str, Any]:
    return next(s for s in job["steps"] if needle in s.get("run", "") or needle == s.get("uses"))


@pytest.mark.parametrize("file", FILES)
def test_an_identifying_value_is_read_secret_first_and_never_as_a_bare_variable(file: str) -> None:
    for name in IDENTIFYING:
        pairs = len(re.findall(rf"secrets\.{name} \|\| vars\.{name}\b", _read(file)))
        assert len(re.findall(rf"vars\.{name}\b", _read(file))) == pairs, (file, name)


@pytest.mark.parametrize("file", FILES)
def test_a_job_reading_an_identifying_value_declares_an_environment(file: str) -> None:
    pattern = re.compile(r"|".join(rf"secrets\.{n}\b" for n in IDENTIFYING))
    for name, job in _jobs(file).items():
        if pattern.search(str(job)):
            assert job.get("environment"), (file, name)


@pytest.mark.parametrize("file", FILES)
def test_no_secrets_inherit_and_no_secret_in_a_job_level_if(file: str) -> None:
    assert "secrets: inherit" not in _read(file)
    for name, job in _jobs(file).items():
        assert "secrets." not in str(job.get("if", "")), (file, name)


def test_the_deployment_record_links_the_public_deploy_url_only() -> None:
    for name in DEPLOY_JOBS:
        assert _jobs("deploy.yml")[name]["environment"]["url"] == "${{ vars.DEPLOY_URL }}"
    assert _jobs("deploy-ops.yml")["ops"]["environment"]["url"] == "${{ vars.DEPLOY_URL }}"


def test_the_cluster_access_inputs_are_secret_first_in_every_environment_job() -> None:
    inputs = {
        "wif_provider": "GCP_WIF_PROVIDER",
        "service_account": "GCP_DEPLOYER_SA",
        "project_id": "GCP_PROJECT_ID",
        "cluster_name": "GKE_CLUSTER",
        "location": "GKE_LOCATION",
    }
    seen = 0
    for file in ("deploy.yml", "deploy-ops.yml", "preview.yml"):
        for name, job in _jobs(file).items():
            for step in job.get("steps", []):
                if step.get("uses") != COMPOSITE:
                    continue
                seen += 1
                for key, var in inputs.items():
                    assert step["with"][key] == f"${{{{ secrets.{var} || vars.{var} }}}}", (
                        name,
                        key,
                    )
    assert seen == CLUSTER_LOGINS


def test_the_drift_identity_is_secret_first() -> None:
    steps = _jobs("drift.yml")["drift"]["steps"]
    access = next(s for s in steps if s.get("uses") == COMPOSITE)
    assert (
        access["with"]["wif_provider"]
        == "${{ secrets.DRIFT_WIF_PROVIDER || vars.DRIFT_WIF_PROVIDER }}"
    )
    assert access["with"]["service_account"] == "${{ secrets.DRIFT_SA || vars.DRIFT_SA }}"
    gate = next(s for s in steps if s.get("id") == "gate")
    assert (
        gate["env"]["DRIFT_WIF_PROVIDER"]
        == "${{ secrets.DRIFT_WIF_PROVIDER || vars.DRIFT_WIF_PROVIDER }}"
    )
    assert gate["env"]["DRIFT_SA"] == "${{ secrets.DRIFT_SA || vars.DRIFT_SA }}"


def _deploy_env(job: dict[str, Any]) -> dict[str, str]:
    return cast("dict[str, str]", _step(job, "deploy-env.sh")["env"])


def _render_env() -> dict[str, str]:
    steps = _jobs("drift.yml")["drift"]["steps"]
    return cast("dict[str, str]", next(s for s in steps if s.get("id") == "render")["env"])


def test_the_six_settings_reach_each_deploy_job_and_the_drift_render_alike() -> None:
    expected = {
        "EDGE_DOMAIN": "${{ secrets.EDGE_DOMAIN || vars.EDGE_DOMAIN }}",
        "EDGE_API_HOST": "${{ vars.EDGE_API_HOST }}",
        "EDGE_MODE": "${{ vars.EDGE_MODE }}",
        "TRUSTED_PROXY_CIDRS": "${{ secrets.TRUSTED_PROXY_CIDRS || vars.TRUSTED_PROXY_CIDRS }}",
        "TRUST_CF_CONNECTING_IP": "${{ vars.TRUST_CF_CONNECTING_IP }}",
        "SECRET_STORE_NAME": "${{ vars.SECRET_STORE_NAME }}",
        "SECRET_STORE_KEY_TEMPLATE": "${{ vars.SECRET_STORE_KEY_TEMPLATE }}",
        "SECRET_STORE_PROPERTY": "${{ vars.SECRET_STORE_PROPERTY }}",
    }
    for name in DEPLOY_JOBS:
        env = _deploy_env(_jobs("deploy.yml")[name])
        assert {k: env[k] for k in expected} == expected, name
    render = _render_env()
    assert {k: render[k] for k in expected} == expected


def test_a_preview_gets_none_of_the_six_settings() -> None:
    for job in _jobs("preview.yml").values():
        for step in job.get("steps", []):
            assert not set(SETTINGS) & set(step.get("env", {})), step.get("name")


def test_the_deploy_script_and_the_drift_render_share_the_settings_lib() -> None:
    text = (WORKFLOWS.parent.parent / "scripts/ci/deploy-env.sh").read_text(encoding="utf-8")
    assert 'source "$REPO_ROOT/scripts/ci/deploy-settings-lib.sh"' in normal(text)


@pytest.mark.parametrize(
    ("file", "job"),
    [(f, j) for f in ("deploy.yml",) for j in DEPLOY_JOBS]
    + [
        ("deploy-ops.yml", "ops"),
        ("drift.yml", "drift"),
        ("preview.yml", "deploy"),
        ("preview.yml", "cleanup"),
        ("preview.yml", "sweep"),
    ],
)
def test_the_mask_step_runs_before_cluster_access_and_reads_only_bare_secrets(
    file: str, job: str
) -> None:
    steps = _jobs(file)[job]["steps"]
    names = [s.get("run") == MASK for s in steps]
    assert sum(names) == 1, (file, job)
    mask = steps[names.index(True)]
    access = next(i for i, s in enumerate(steps) if s.get("uses") == COMPOSITE)
    assert names.index(True) < access
    assert mask["env"], (file, job)
    for key, value in mask["env"].items():
        assert key in IDENTIFYING
        assert value == f"${{{{ secrets.{key} }}}}", (file, job, key)
    assert "if" not in mask or file == "drift.yml"


def test_the_drift_mask_runs_before_the_render() -> None:
    steps = _jobs("drift.yml")["drift"]["steps"]
    order = [s.get("id") or s.get("run") for s in steps]
    assert order.index(MASK) < order.index("render")


def test_no_run_line_holds_an_expression() -> None:
    for file in FILES:
        for step in steps_of(workflow(file)):
            assert "${{" not in step.get("run", ""), (file, step.get("name"))


def test_a_secret_preview_domain_keeps_the_url_off_the_public_deployments_page() -> None:
    job = _jobs("preview.yml")["deploy"]
    env = _step(job, "deploy-env.sh")["env"]
    assert env["PREVIEW_URL_PUBLIC"] == "${{ secrets.PREVIEW_DOMAIN == '' }}"
    upload = next(s for s in job["steps"] if "upload-artifact" in str(s.get("uses")))
    path = "${{ runner.temp }}/smoke-preview${{ secrets.PREVIEW_DOMAIN == '' && '*' || '' }}.xml"
    assert upload["with"]["path"] == path


DEPLOY_SECRETS = (
    "GCP_WIF_PROVIDER",
    "GCP_DEPLOYER_SA",
    "GCP_PROJECT_ID",
    "GKE_CLUSTER",
    "GKE_LOCATION",
    "EDGE_DOMAIN",
    "TRUSTED_PROXY_CIDRS",
    "KUBECONFIG_B64",
)


def test_the_secrets_deploy_yml_declares_release_yml_passes_and_deploy_yml_reads_are_one_set() -> (
    None
):
    declared = set(workflow("deploy.yml")["on"]["workflow_call"]["secrets"])
    caller = next(
        j for j in _jobs("release.yml").values() if j.get("uses", "").endswith("deploy.yml")
    )
    passed = caller["secrets"]
    assert passed != "inherit"
    read = set(re.findall(r"secrets\.(\w+)", str(_jobs("deploy.yml"))))
    assert declared == set(passed) == read == set(DEPLOY_SECRETS)
    for name, value in passed.items():
        assert value == f"${{{{ secrets.{name} }}}}"
    for spec in workflow("deploy.yml")["on"]["workflow_call"]["secrets"].values():
        assert spec["required"] is False


def test_every_deploy_job_reading_a_secret_declares_an_environment() -> None:
    for name, job in _jobs("deploy.yml").items():
        if "secrets." in str(job):
            assert job.get("environment"), name


MASK_ENV = {
    ("deploy.yml", "deploy-dev"): {
        "GCP_WIF_PROVIDER",
        "GCP_DEPLOYER_SA",
        "GCP_PROJECT_ID",
        "TRUSTED_PROXY_CIDRS",
    },
    ("deploy-ops.yml", "ops"): {"GCP_WIF_PROVIDER", "GCP_DEPLOYER_SA", "GCP_PROJECT_ID"},
    (
        "drift.yml",
        "drift",
    ): {
        "GCP_WIF_PROVIDER",
        "DRIFT_WIF_PROVIDER",
        "DRIFT_SA",
        "GCP_PROJECT_ID",
        "TRUSTED_PROXY_CIDRS",
    },
}
MASK_ENV[("deploy.yml", "deploy-qa")] = MASK_ENV[("deploy.yml", "deploy-dev")]
MASK_ENV[("deploy.yml", "deploy-prod")] = MASK_ENV[("deploy.yml", "deploy-dev")]


@pytest.mark.parametrize(("file", "job"), sorted(MASK_ENV))
def test_the_mask_step_reads_exactly_these_secrets(file: str, job: str) -> None:
    steps = _jobs(file)[job]["steps"]
    (mask,) = [s for s in steps if s.get("run") == MASK]
    assert set(mask["env"]) == MASK_ENV[(file, job)]


def test_the_drift_mask_step_is_gated_like_the_other_drift_steps() -> None:
    steps = _jobs("drift.yml")["drift"]["steps"]
    (mask,) = [s for s in steps if s.get("run") == MASK]
    assert mask["if"] == "steps.gate.outputs.run == 'true'"


def test_drift_yml_holds_a_bare_secret_only_in_its_mask_step() -> None:
    steps = _jobs("drift.yml")["drift"]["steps"]
    (mask,) = [s for s in steps if s.get("run") == MASK]
    bare = re.findall(r": \$\{\{ secrets\.(\w+) \}\}\s*$", _read("drift.yml"), re.MULTILINE)
    # The one other bare secret is the drift credential, the cluster-access action's input.
    assert sorted(bare) == sorted([*mask["env"], "DRIFT_KUBECONFIG_B64"])
    assert set(mask["env"]) == MASK_ENV[("drift.yml", "drift")]


def test_the_preview_jobs_that_log_in_mask_before_the_login() -> None:
    for name in ("deploy", "cleanup", "sweep"):
        steps = _jobs("preview.yml")[name]["steps"]
        (mask,) = [s for s in steps if s.get("run") == MASK]
        assert set(mask["env"]) == {"GCP_WIF_PROVIDER", "GCP_DEPLOYER_SA", "GCP_PROJECT_ID"}
        assert steps.index(mask) < next(
            i for i, s in enumerate(steps) if s.get("uses") == COMPOSITE
        )
