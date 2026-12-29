"""The deploy workflows: helm checks, guarded environment chain, cluster access, ops.

Static, offline.
"""

from __future__ import annotations

import re
import shutil
import subprocess
from types import SimpleNamespace
from typing import TYPE_CHECKING, Any, cast

import pytest

from tests.supply_chain._pins import lock_entry, pin
from tests.supply_chain._script_text import normal
from tests.supply_chain._workflows import (
    ACTIONS,
    REPO,
    WORKFLOWS,
    load,
    plan_for,
    steps_of,
    workflow,
)

if TYPE_CHECKING:
    from collections.abc import Callable
    from pathlib import Path

BASH: str = shutil.which("bash") or "/usr/bin/bash"

# Cluster logins: deploy.yml 3, deploy-ops.yml 1, preview.yml 3, drift.yml 1.
DEPLOY_ENVIRONMENT_JOBS = 8
SHA256_HEX_LENGTH = 64
COMPOSITE = "./.github/actions/cluster-access"
DEPLOY_JOBS = ("deploy-dev", "deploy-qa", "deploy-prod")
GUARDS = ("github.event_name == 'push'", "inputs.digests != ''", "vars.DEPLOY_ENABLED == 'true'")


def _dep() -> dict[str, Any]:
    return workflow("deploy.yml")


def _jobs() -> dict[str, Any]:
    return cast("dict[str, Any]", _dep()["jobs"])


def _ops() -> dict[str, Any]:
    return workflow("deploy-ops.yml")


def _composite() -> dict[str, Any]:
    return load(ACTIONS / "cluster-access" / "action.yml")


def _if(job: dict[str, Any]) -> str:
    return str(job.get("if", ""))


def _runs(job: dict[str, Any]) -> str:
    return "\n".join(s.get("run", "") for s in job["steps"])


def _uses_cluster_access(job: dict[str, Any]) -> bool:
    return any(s.get("uses") == COMPOSITE for s in job.get("steps", []))


def test_triggers() -> None:
    assert set(_dep()["on"]) == {"workflow_call"}
    assert {"version", "image_tag", "immutable", "digests"} <= set(
        _dep()["on"]["workflow_call"]["inputs"]
    )
    assert set(_ops()["on"]) == {"workflow_dispatch"}


@pytest.mark.parametrize("wf", [_dep, _ops])
def test_top_level_permissions_and_concurrency(wf: Callable[[], dict[str, Any]]) -> None:
    doc = wf()
    assert doc["permissions"] == {}
    assert doc["concurrency"]["cancel-in-progress"] is False
    assert "github.workflow" not in doc["concurrency"]["group"]
    assert doc["concurrency"]["group"].startswith("deploy")


def test_deploy_workflow_group_is_the_literal_prefix() -> None:
    assert _dep()["concurrency"]["group"] == "deploy-${{ github.ref }}-${{ github.event_name }}"


def test_every_deploy_job_has_its_own_environment_group_and_timeout() -> None:
    for name in DEPLOY_JOBS:
        job = _jobs()[name]
        env = name.removeprefix("deploy-")
        assert job["environment"] == env or job["environment"]["name"] == env
        assert job["concurrency"] == {"group": f"deploy-{env}", "cancel-in-progress": False}
        assert isinstance(job["timeout-minutes"], int)


@pytest.mark.parametrize("name", DEPLOY_JOBS)
def test_no_deploy_job_can_run_on_a_pull_request(name: str) -> None:
    cond = _if(_jobs()[name])
    for guard in GUARDS:
        assert guard in cond, (name, guard)
    assert "pull_request" not in cond


def test_the_chain_dev_then_qa_then_production() -> None:
    jobs = _jobs()
    assert "helm-checks" in jobs["deploy-dev"]["needs"]
    assert "deploy-dev" in jobs["deploy-qa"]["needs"]
    assert {"deploy-dev", "deploy-qa"} <= set(jobs["deploy-prod"]["needs"])


def test_qa_can_be_dropped_by_deploy_envs() -> None:
    cond = _if(_jobs()["deploy-qa"])
    assert "contains(format(',{0},', vars.DEPLOY_ENVS), ',qa,')" in cond
    assert "vars.DEPLOY_ENVS == ''" in cond
    assert "needs.deploy-dev.result == 'success'" in cond
    assert "!cancelled()" in cond


def test_qa_and_production_both_honour_deploy_envs() -> None:
    jobs = _jobs()
    assert "contains(format(',{0},', vars.DEPLOY_ENVS), ',qa,')" in _if(jobs["deploy-qa"])
    cond = _if(jobs["deploy-prod"])
    assert (
        "(vars.DEPLOY_ENVS == '' || contains(format(',{0},', vars.DEPLOY_ENVS), ',prod,'))" in cond
    )


def test_the_deploy_notice_reads_its_inputs_from_env_not_from_run() -> None:
    (step,) = _jobs()["deploy-notice"]["steps"]
    assert step["env"]["DEPLOY_ENVS"] == "${{ vars.DEPLOY_ENVS }}"
    assert step["env"]["REF_TYPE"] == "${{ github.ref_type }}"
    assert "${{" not in step["run"]


def test_the_deploy_notice_says_production_is_skipped_by_deploy_envs(tmp_path: Path) -> None:
    (step,) = _jobs()["deploy-notice"]["steps"]
    cases = (
        ("tag", "false", "dev,qa", True),
        ("tag", "false", "dev,prod", False),
        ("tag", "false", "", False),
        ("tag", "true", "dev", False),
        ("branch", "false", "dev", False),
    )
    for i, (ref_type, prerelease, envs, said) in enumerate(cases):
        summary = tmp_path / f"s{i}"
        env = {
            "PATH": "/usr/bin:/bin",
            "GITHUB_STEP_SUMMARY": str(summary),
            "DEPLOY_ENABLED": "true",
            "HAVE_DIGESTS": "true",
            "PRERELEASE": prerelease,
            "VERSION": "1.2.3",
            "DEPLOY_ENVS": envs,
            "REF_TYPE": ref_type,
        }
        done = subprocess.run(
            [BASH, "-e", "-c", step["run"]], env=env, capture_output=True, text=True, check=False
        )
        line = f"Production skipped: DEPLOY_ENVS ({envs}) does not include prod"
        assert done.returncode == 0
        assert (f"::notice::{line}" in done.stdout) is said, (ref_type, prerelease, envs)
        assert (f"- {line}" in summary.read_text()) is said


def test_production_runs_only_on_v_tags_that_are_immutable() -> None:
    cond = _if(_jobs()["deploy-prod"])
    for part in (
        "github.ref_type == 'tag'",
        "startsWith(github.ref_name, 'v')",
        "inputs.immutable == 'true'",
        "needs.deploy-dev.result == 'success'",
        "needs.deploy-qa.result == 'success'",
        "needs.deploy-qa.result == 'skipped'",
        "!cancelled()",
    ):
        assert part in cond, part


def _production_runs(tag: str, prerelease: str) -> bool:
    """Evaluate deploy-prod's `if` for a green tag push with every other guard met."""
    expr = _if(_jobs()["deploy-prod"]).removeprefix("${{").removesuffix("}}")
    expr = expr.replace("!cancelled()", "True").replace("&&", " and ").replace("||", " or ")
    expr = re.sub(r"contains\(format\([^)]*\), ',prod,'\)", "True", expr)
    expr = re.sub(r"needs\.(?:deploy-(\w+)|prod-(gate))\.result", r"needs_\1\2", expr)
    expr = re.sub(r"startsWith\(([\w.]+), '([^']*)'\)", r"\1.startswith('\2')", expr)
    names = {
        "github": SimpleNamespace(event_name="push", ref_type="tag", ref_name=tag),
        "inputs": SimpleNamespace(
            digests='{"BACKEND_IMAGE_DIGEST": "x"}', immutable="true", prerelease=prerelease
        ),
        "vars": SimpleNamespace(DEPLOY_ENABLED="true", DEPLOY_ENVS=""),
        "needs_dev": "success",
        "needs_qa": "success",
        "needs_gate": "success",
    }
    return bool(eval(expr, {"__builtins__": {}}, names))  # noqa: S307  (our own workflow's expression)


@pytest.mark.parametrize(
    ("tag", "deploys"), [("v1.2.3", True), ("v1.2.3+build-5", True), ("v1.2.3-rc.1", False)]
)
def test_a_pre_release_tag_never_deploys_to_production(
    tag: str, monkeypatch: pytest.MonkeyPatch, *, deploys: bool
) -> None:
    plan = plan_for(tag, monkeypatch)
    assert plan["immutable"] == "true"
    assert _production_runs(tag, plan["prerelease"]) is deploys
    assert (
        _production_runs(tag, "") is False
    )  # a caller that passes no prerelease gets no production


def test_the_deploy_notice_says_production_is_skipped_for_a_pre_release(tmp_path: Path) -> None:
    (step,) = _jobs()["deploy-notice"]["steps"]
    for prerelease, said in (("true", True), ("false", False)):
        summary = tmp_path / f"summary-{prerelease}"
        env = {
            "PATH": "/usr/bin:/bin",
            "GITHUB_STEP_SUMMARY": str(summary),
            "DEPLOY_ENABLED": "true",
            "HAVE_DIGESTS": "true",
            "PRERELEASE": prerelease,
            "VERSION": "1.2.3-rc.1",
        }
        done = subprocess.run(
            [BASH, "-e", "-c", step["run"]], env=env, capture_output=True, text=True, check=False
        )
        assert done.returncode == 0
        assert (
            "::notice::Production skipped: 1.2.3-rc.1 is a pre-release"
            " (never deployed to prod)" in done.stdout
        ) is said
    assert step["env"]["PRERELEASE"] == "${{ inputs.prerelease }}"


def test_helm_checks_is_the_call_to_the_reusable_chart_workflow() -> None:
    job = _jobs()["helm-checks"]
    assert job["uses"] == "./.github/workflows/reusable-chart.yml"
    assert job["permissions"] == {"contents": "read"}
    assert "if" not in job


def test_the_chart_workflow_runs_without_environment_secrets_or_id_token() -> None:
    doc = workflow("reusable-chart.yml")
    assert set(doc["on"]) == {"workflow_call"}
    assert doc["permissions"] == {}
    job = doc["jobs"]["chart"]
    assert "environment" not in job
    assert job["permissions"] == {"contents": "read"}
    assert "if" not in job
    assert not _uses_cluster_access(job)
    text = str(job)
    assert "secrets." not in text
    assert "id-token" not in text
    runs = _runs(job)
    assert "scripts/tools.sh install helm4" in runs
    assert "helm lint" in runs
    assert "helm template" in runs
    assert "values.*.yaml" in runs


def test_the_skip_notice_is_written_when_deploys_are_off() -> None:
    job = _jobs()["deploy-notice"]
    assert _if(job) == "github.event_name == 'push'"
    step = job["steps"][-1]
    assert step["env"]["DEPLOY_ENABLED"] == "${{ vars.DEPLOY_ENABLED }}"
    assert "::notice" in step["run"]
    assert "GITHUB_STEP_SUMMARY" in step["run"]
    assert "DEPLOY_ENABLED" in step["run"]
    assert "id-token" not in str(job)
    assert "environment" not in job


def test_every_job_that_authenticates_declares_an_environment() -> None:
    seen = 0
    for path in sorted(WORKFLOWS.glob("*.yml")):
        for name, job in load(path)["jobs"].items():
            auth = _uses_cluster_access(job) or any(
                str(s.get("uses", "")).startswith("google-github-actions/auth@")
                for s in job.get("steps", [])
            )
            if auth:
                seen += 1
                assert "environment" in job, (path.name, name)
                assert job["permissions"].get("id-token") == "write", (path.name, name)
    assert seen == DEPLOY_ENVIRONMENT_JOBS


def test_only_wif_and_signing_jobs_hold_id_token() -> None:
    holders = {
        (p.name, n)
        for p in sorted(WORKFLOWS.glob("*.yml"))
        for n, j in load(p)["jobs"].items()
        if "id-token" in j["permissions"]
    }
    assert holders == {
        ("release.yml", "deploy"),
        ("release.yml", "images"),  # the grant for the shared image build
        ("release.yml", "chart"),  # the grant for the shared chart release
        ("deploy.yml", "deploy-dev"),
        ("deploy.yml", "deploy-qa"),
        ("deploy.yml", "deploy-prod"),
        ("deploy-ops.yml", "ops"),
        # The pull request previews' cluster logins, each behind the preview environment.
        ("preview.yml", "deploy"),
        ("preview.yml", "cleanup"),
        ("preview.yml", "sweep"),
        # The live drift's read-only login, one leg per environment, each behind drift-<env>.
        ("drift.yml", "drift"),
        ("scorecard.yml", "analysis"),  # OIDC token for the published Scorecard results
        ("docs-site.yml", "deploy"),  # deploy-pages' OIDC token, in the github-pages environment
    }


def test_gke_mode_uses_the_per_environment_service_account_and_the_dns_endpoint() -> None:
    steps = _composite()["runs"]["steps"]
    auth = next(
        s for s in steps if str(s.get("uses", "")).startswith("google-github-actions/auth@")
    )
    gke = next(
        s
        for s in steps
        if str(s.get("uses", "")).startswith("google-github-actions/get-gke-credentials@")
    )
    assert auth["with"]["workload_identity_provider"] == "${{ inputs.wif_provider }}"
    assert auth["with"]["service_account"] == "${{ inputs.service_account }}"
    assert gke["with"]["use_dns_based_endpoint"] is True
    for s in (auth, gke):
        assert "inputs.mode == 'gke'" in s["if"]
    for name in (*DEPLOY_JOBS, "ops"):
        job = _jobs().get(name) or _ops()["jobs"][name]
        use = next(s for s in job["steps"] if s.get("uses") == COMPOSITE)
        wif = "${{ secrets.GCP_WIF_PROVIDER || vars.GCP_WIF_PROVIDER }}"
        sa = "${{ secrets.GCP_DEPLOYER_SA || vars.GCP_DEPLOYER_SA }}"
        assert use["with"]["wif_provider"] == wif
        assert use["with"]["service_account"] == sa
        assert use["with"]["mode"] == "${{ vars.DEPLOY_MODE || 'gke' }}"
        for key in ("cluster_name", "location", "project_id"):
            assert "vars." in use["with"][key]


def test_kubeconfig_mode_runs_the_checking_script_with_the_secret_in_env() -> None:
    (step,) = [s for s in _composite()["runs"]["steps"] if "kubeconfig_login" in s.get("run", "")]
    assert step["env"] == {"KUBECONFIG_B64": "${{ inputs.kubeconfig_b64 }}"}
    assert step["if"] == "inputs.mode == 'kubeconfig'"
    assert (
        step["run"] == 'python3 -I "${GITHUB_ACTION_PATH}/../../../scripts/ci/kubeconfig_login.py"'
    )


def test_the_deployers_kubeconfig_secret_reaches_only_a_with() -> None:
    for path in sorted(WORKFLOWS.glob("*.yml")):
        for job in load(path)["jobs"].values():
            assert "secrets.KUBECONFIG_B64" not in _runs(job) if "steps" in job else True
    for name in (*DEPLOY_JOBS, "ops"):
        job = _jobs().get(name) or _ops()["jobs"][name]
        use = next(s for s in job["steps"] if s.get("uses") == COMPOSITE)
        assert use["with"]["kubeconfig_b64"] == "${{ secrets.KUBECONFIG_B64 }}"


def test_every_job_that_logs_in_removes_the_kubeconfig_also_after_a_failure() -> None:
    """A job that may run in kubeconfig mode has the file: its last step removes it."""
    forgot, seen = [], 0
    for path in sorted(WORKFLOWS.glob("*.yml")):
        for name, job in load(path)["jobs"].items():
            if not any(
                s.get("uses") == COMPOSITE and s["with"].get("mode") != "gke"
                for s in job.get("steps", [])
            ):
                continue
            seen += 1
            last = job["steps"][-1]
            if (last.get("if"), last.get("run")) != (
                "always()",
                'rm -f "${RUNNER_TEMP}/kubeconfig"',
            ):
                forgot.append((path.name, name))
    assert not forgot
    assert seen == DEPLOY_ENVIRONMENT_JOBS


def test_each_deploy_step_passes_the_edge_domain_and_the_api_host_variables() -> None:
    for name in DEPLOY_JOBS:
        (step,) = [s for s in _jobs()[name]["steps"] if "deploy-env.sh" in s.get("run", "")]
        assert step["env"]["EDGE_DOMAIN"] == "${{ secrets.EDGE_DOMAIN || vars.EDGE_DOMAIN }}", name
        assert step["env"]["EDGE_API_HOST"] == "${{ vars.EDGE_API_HOST }}", name


def test_no_run_script_interpolates_an_expression() -> None:
    for step in [*steps_of(_composite()), *steps_of(_dep()), *steps_of(_ops())]:
        assert "${{" not in step.get("run", ""), step.get("name")


SCRIPT = (REPO / "scripts/ci/deploy-env.sh").read_text(encoding="utf-8")


def test_each_deploy_job_runs_the_one_deploy_script() -> None:
    for name in DEPLOY_JOBS:
        job = _jobs()[name]
        scripts = [s for s in job["steps"] if "deploy-env.sh" in s.get("run", "")]
        assert len(scripts) == 1, name
        # exec: a cancelled job's signal reaches the script, and its cleanup runs.
        assert scripts[0]["run"].strip() == "exec bash scripts/ci/deploy-env.sh"
        # The body is not repeated per job any more.
        assert "helm upgrade" not in _runs(job)
        assert "helm rollback" not in _runs(job)
        assert job["env"]["DEPLOY_ENV"] == name.removeprefix("deploy-")
        assert job["env"]["DIGESTS"] == "${{ inputs.digests }}"


def test_the_script_deploys_by_digest_and_rolls_back_to_the_recorded_revision() -> None:
    script = normal(SCRIPT)
    assert "container_matrix.py" in script
    assert "--deploy-matrix --select" in script
    assert "^sha256:[0-9a-f]{64}$" in script
    assert "--rollback-on-failure" in script
    assert "--wait" in script
    # The one --set is the placeholder guard; every other value comes from a values file.
    assert script.count("--set") == 1
    assert 'select(.status == "deployed")' in script
    assert 'helm rollback "$RELEASE" "$recorded"' in script
    assert "helm rollback" in script
    assert (
        script.index('recorded="$(')
        < script.index('helm upgrade --install "$RELEASE"')
        < script.index("if ! checks")
        < script.index('helm rollback "$RELEASE"')
    )
    assert "no earlier deployed revision" in script
    assert re.search(r'case "\$DEPLOY_ENV" in\ndev ?\| ?qa ?\| ?prod\)', script)


def test_the_deploy_refuses_placeholder_values() -> None:
    script = normal(SCRIPT)
    """Only the real deploy turns the chart's placeholder guard on; CI renders leave it off."""
    upgrade = script[script.index('helm upgrade --install "$RELEASE"') :]
    upgrade = upgrade[: upgrade.index("|| helm_rc=$?")]
    # The upgrade takes the discovery render's values plus the guard. The discovery render runs
    # before the release digests are set, so it leaves the guard off (it is not a deploy).
    assert '"${release_values[@]}"' in upgrade
    values = re.search(r"^release_values=\((.*)\)$", script, re.MULTILINE)
    assert values
    assert values.group(1) == '"${discovery_values[@]}" --set guards.rejectPlaceholders=true'
    discovery = re.search(r"^discovery_values=\((.*)\)$", script, re.MULTILINE)
    assert discovery
    assert "rejectPlaceholders" not in discovery.group(1)
    assert 'helm template "$RELEASE" "$CHART_DIR" "${discovery_values[@]}"' in script
    chart_ci = (WORKFLOWS / "reusable-chart.yml").read_text(encoding="utf-8")
    assert "rejectPlaceholders" not in chart_ci


def test_no_port_or_api_path_is_hard_coded() -> None:
    for text in (SCRIPT, (WORKFLOWS / "deploy.yml").read_text(encoding="utf-8")):
        assert "18000" not in text
        assert "/api/v1" not in text
        assert ":8000" not in text
    env = _dep()["env"]
    assert {"BACKEND_PORT", "FRONTEND_PORT", "API_VERSION", "DEPLOY_IMAGES"} <= set(env)


def test_both_workflows_run_bash_with_pipefail() -> None:
    for doc in (_dep(), _ops()):
        assert doc["defaults"] == {"run": {"shell": "bash"}}


def test_a_smoke_report_upload_cannot_trigger_a_rollback() -> None:
    for name in DEPLOY_JOBS:
        assert "helm rollback" not in str(_jobs()[name])


def test_the_release_workflow_calls_deploy_with_the_plan_and_digests() -> None:
    job = workflow("release.yml")["jobs"]["deploy"]
    assert job["uses"] == "./.github/workflows/deploy.yml"
    assert {"plan", "digests", "images"} <= set(job["needs"])
    assert not {"grant", "vex"} & set(job["needs"])
    # actions: read is for the gate job of the called workflow.
    assert job["permissions"] == {"contents": "read", "actions": "read", "id-token": "write"}
    assert job["with"]["version"] == "${{ needs.plan.outputs.version }}"
    assert job["with"]["image_tag"] == "${{ needs.plan.outputs.image_tag }}"
    assert job["with"]["immutable"] == "${{ needs.plan.outputs.immutable }}"
    assert job["with"]["prerelease"] == "${{ needs.plan.outputs.prerelease }}"
    assert workflow("release.yml")["jobs"]["plan"]["outputs"]["prerelease"] == (
        "${{ steps.plan.outputs.prerelease }}"
    )
    assert job["with"]["digests"] == "${{ needs.digests.outputs.digests }}"
    assert "digests" in workflow("release.yml")["jobs"]["digests"]["outputs"]
    assert "workflow_run" not in str(_dep()["on"])


def test_ops_inputs_and_environment() -> None:
    inputs = _ops()["on"]["workflow_dispatch"]["inputs"]
    assert inputs["environment"]["options"] == ["dev", "qa", "prod"]
    assert inputs["operation"]["options"] == ["rollback", "history", "cleanup", "check"]
    assert {"revision", "confirm"} <= set(inputs)
    job = _ops()["jobs"]["ops"]
    assert job["environment"]["name"] == "${{ inputs.environment }}"
    assert job["permissions"] == {"contents": "read", "id-token": "write"}
    assert _uses_cluster_access(job)


def _step(name_part: str) -> dict[str, Any]:
    return next(s for s in _ops()["jobs"]["ops"]["steps"] if name_part in s.get("name", "").lower())


def test_rollback_needs_the_confirmation_in_the_if_and_in_a_validating_step() -> None:
    steps = _ops()["jobs"]["ops"]["steps"]
    rollbacks = [s for s in steps if "helm rollback" in s.get("run", "")]
    assert len(rollbacks) == 1
    cond = rollbacks[0]["if"]
    assert "inputs.operation == 'rollback'" in cond
    assert "inputs.confirm == 'ROLLBACK'" in cond
    check = next(s for s in steps if s.get("env", {}).get("CONFIRM") == "${{ inputs.confirm }}")
    assert '"ROLLBACK"' in check["run"]
    assert "exit 1" in check["run"]
    rev = next(s for s in steps if s.get("env", {}).get("REVISION") == "${{ inputs.revision }}")
    assert "^[0-9]+$" in rev["run"]
    assert steps.index(check) < steps.index(rollbacks[0])
    assert steps.index(rev) < steps.index(rollbacks[0])


def test_history_runs_helm_history_and_cleanup_deletes_nothing() -> None:
    history = _step("history")
    assert "helm history" in history["run"]
    assert "inputs.operation == 'history'" in history["if"]
    cleanup = _step("cleanup")
    assert "inputs.operation == 'cleanup'" in cleanup["if"]
    for word in ("delete", "uninstall", "rollback", "rm ", "prune", "patch", "apply"):
        assert word not in cleanup["run"], word


def test_every_deploy_and_ops_job_installs_helm_and_kubectl_from_the_pins() -> None:
    jobs = [_jobs()[n] for n in DEPLOY_JOBS] + [_ops()["jobs"]["ops"]]
    for job in jobs:
        install = next(s for s in job["steps"] if "scripts/tools.sh install" in s.get("run", ""))
        assert "install helm4 kubectl" in install["run"]
        assert job["steps"].index(install) < next(
            i for i, s in enumerate(job["steps"]) if s.get("uses") == COMPOSITE
        )
    locked = lock_entry("kubectl")
    assert locked["url"].startswith("https://dl.k8s.io/v")
    assert len(locked["checksum"].removeprefix("sha256:")) == SHA256_HEX_LENGTH


def test_ops_shares_the_deploy_lock_of_its_environment() -> None:
    job = _ops()["jobs"]["ops"]
    assert job["concurrency"] == {
        "group": "deploy-${{ inputs.environment }}",
        "cancel-in-progress": False,
    }
    assert "github.ref" not in job["concurrency"]["group"]
    for name in DEPLOY_JOBS:
        assert _jobs()[name]["concurrency"]["group"] == f"deploy-{name.removeprefix('deploy-')}"


def test_ops_checks_the_environment_allowlist_through_env() -> None:
    steps = _ops()["jobs"]["ops"]["steps"]
    guard = next(s for s in steps if "dev|qa|prod" in s.get("run", ""))
    assert steps.index(guard) < next(i for i, s in enumerate(steps) if "helm" in s.get("run", ""))
    assert "${{" not in guard["run"]
    assert _ops()["jobs"]["ops"]["env"]["DEPLOY_ENV"] == "${{ inputs.environment }}"


def test_check_operation_is_read_only_runs_through_cluster_access_and_needs_no_confirm() -> None:
    assert "check" in _ops()["on"]["workflow_dispatch"]["inputs"]["operation"]["options"]
    steps = _ops()["jobs"]["ops"]["steps"]
    check = next(s for s in steps if "inputs.operation == 'check'" in str(s.get("if", "")))
    assert "confirm" not in str(check["if"])
    assert [ln.strip() for ln in check["run"].strip().splitlines()] == [
        "kubectl version",
        'kubectl auth can-i --list -n "${SERVICE_NAME}-${DEPLOY_ENV}"',
    ]
    for word in ("helm upgrade", "helm rollback", "helm install"):
        assert word not in check["run"], word
    access = next(i for i, s in enumerate(steps) if s.get("uses") == COMPOSITE)
    guard = next(i for i, s in enumerate(steps) if "dev|qa|prod" in s.get("run", ""))
    assert guard < access < steps.index(check)
    assert "if" not in steps[access]
    # the only step that needs the confirmation is the rollback validation
    needing = [
        s
        for s in steps
        if "inputs.confirm" in str(s.get("if", "")) or "CONFIRM" in s.get("env", {})
    ]
    assert all("rollback" in str(s.get("if", "")) for s in needing)
    # no step other than the rollback ever calls helm upgrade or rollback
    for s in steps:
        if "helm upgrade" in s.get("run", "") or "helm rollback" in s.get("run", ""):
            assert "inputs.operation == 'rollback'" in s["if"]


def test_only_a_rollback_creates_a_deployment_record() -> None:
    env = _ops()["jobs"]["ops"]["environment"]
    assert env["name"] == "${{ inputs.environment }}"
    assert env["deployment"] == "${{ inputs.operation == 'rollback' }}"


def test_each_deploy_job_records_its_deployment_with_the_environment_url() -> None:
    """GitHub records a deployment per deploy job, with the URL of the environment variable
    DEPLOY_URL (never a literal host) and the job's status; a rollback from deploy-ops does too."""
    for name in DEPLOY_JOBS:
        env = _jobs()[name]["environment"]
        assert env == {"name": name.removeprefix("deploy-"), "url": "${{ vars.DEPLOY_URL }}"}
    ops = _ops()["jobs"]["ops"]["environment"]
    assert ops["url"] == "${{ vars.DEPLOY_URL }}"
    assert ops["deployment"] == "${{ inputs.operation == 'rollback' }}"


def test_the_deploy_jobs_install_the_pinned_helm_4_before_any_helm_call() -> None:
    """The flags (--rollback-on-failure) are Helm 4's: the pin is Helm 4, checksum-pinned, and
    each deploy job installs it, first on PATH, instead of a runner's preinstalled Helm."""
    pins = (REPO / "tools" / "pins.tsv").read_text(encoding="utf-8")
    assert re.search(r"^#default-helm: 4$", pins, re.MULTILINE)
    assert re.fullmatch(r"4\.\d+\.\d+", pin("helm4")), "helm4 is not a 4.x pin in mise.toml"
    assert re.fullmatch(r"sha256:[0-9a-f]{64}", lock_entry("helm4")["checksum"])
    for name in DEPLOY_JOBS:
        steps = _jobs()[name]["steps"]
        runs = [s.get("run", "") for s in steps]
        install = next(i for i, r in enumerate(runs) if "scripts/tools.sh install helm4" in r)
        assert 'echo "$PWD/.tools/bin" >> "$GITHUB_PATH"' in runs[install]
        deploy = next(i for i, r in enumerate(runs) if "deploy-env.sh" in r)
        assert install < deploy
        assert not any("setup-helm" in s.get("uses", "") for s in steps)
    ops = steps_of(_ops())
    assert any("scripts/tools.sh install helm4" in s.get("run", "") for s in ops)
    assert not any("setup-helm" in s.get("uses", "") for s in ops)


def test_no_workflow_can_take_the_kind_test_seam_of_the_deploy_script() -> None:
    """DEPLOY_ENV=kind is test-only (tests/k8s/test_deploy_env.py): no workflow sets its flag or
    the kind value, and the deploy jobs' DEPLOY_ENV is their own environment's name."""
    for path in sorted(WORKFLOWS.glob("*.yml")):
        text = path.read_text(encoding="utf-8")
        assert "DEPLOY_ENV_KIND_TEST" not in text, path.name
        assert not re.search(r"DEPLOY_ENV: *['\"]?kind", text), path.name
        assert "KIND_VALUES" not in text, path.name
    assert {_jobs()[n]["env"]["DEPLOY_ENV"] for n in DEPLOY_JOBS} == {"dev", "qa", "prod"}
    assert "dev|qa|prod) ;;" in str(_ops())
    assert '[[ "${DEPLOY_ENV_KIND_TEST:-}" == 1 ]]' in SCRIPT


def test_production_waits_for_the_gate_of_its_environment() -> None:
    """A job that names a missing environment creates it, unprotected: the gate names none."""
    jobs = _jobs()
    gate, deploy = jobs["prod-gate"], jobs["deploy-prod"]
    assert "prod-gate" in deploy["needs"]
    assert "needs.prod-gate.result == 'success'" in _if(deploy)
    assert "environment" not in gate
    assert gate["permissions"] == {"contents": "read", "actions": "read"}
    assert set(gate["needs"]) == set(deploy["needs"]) - {"prod-gate"}
    assert _if(gate) == _if(deploy).replace("needs.prod-gate.result == 'success' && ", "")
    assert _if(gate) != _if(deploy)
    assert gate["steps"][-1]["run"] == "bash scripts/ci/prod-environment-gate.sh"
    # The repository is the runner's own GITHUB_REPOSITORY.
    assert gate["steps"][-1]["env"] == {"GH_TOKEN": "${{ github.token }}"}
    for name in ("deploy-dev", "deploy-qa"):
        assert "prod-gate" not in jobs[name]["needs"]
    # A called workflow gets no more than its caller grants.
    assert workflow("release.yml")["jobs"]["deploy"]["permissions"]["actions"] == "read"
