# your-service-name — adaptable service template (see wiki/getting-started.md)
"""The migration Job is a plain release resource, one per revision: not a Helm hook."""

from __future__ import annotations

import os
import re
import subprocess
from typing import Any

import pytest
import yaml

from tests.backend.test_chart_production_guard import CHART, find_helm, require_helm

RELEASE = "svc"
FULLNAME = "svc-your-service-name"


def _render(template: str, env: str = "dev", *extra: str, release: str = RELEASE) -> dict[str, Any]:
    helm = require_helm(find_helm(), ci=bool(os.environ.get("CI")))
    out = subprocess.run(
        [
            helm,
            "template",
            release,
            str(CHART),
            "-n",
            "team-ns",
            "-f",
            str(CHART / f"values.{env}.yaml"),
            "-s",
            f"templates/{template}",
            *extra,
        ],
        capture_output=True,
        text=True,
        check=True,
    ).stdout
    doc: dict[str, Any] = yaml.safe_load(out)
    return doc


def _job(env: str = "dev", *extra: str, release: str = RELEASE) -> dict[str, Any]:
    helm = require_helm(find_helm(), ci=bool(os.environ.get("CI")))
    out = subprocess.run(
        [
            helm,
            "template",
            release,
            str(CHART),
            "-n",
            "team-ns",
            "-f",
            str(CHART / f"values.{env}.yaml"),
            "-s",
            "templates/migration-job.yaml",
            *extra,
        ],
        capture_output=True,
        text=True,
        check=True,
    ).stdout
    job: dict[str, Any] = yaml.safe_load(out)
    return job


@pytest.mark.parametrize("env", ["dev", "qa", "local", "production"])
def test_the_job_is_not_a_helm_hook(env: str) -> None:
    annotations = _job(env)["metadata"].get("annotations") or {}
    assert not [key for key in annotations if key.startswith("helm.sh/hook")]


def test_the_job_name_carries_the_release_revision() -> None:
    """A Job spec is immutable, so each revision needs its own Job."""
    assert _job()["metadata"]["name"] == f"{FULLNAME}-migrate-r1"
    helpers = (CHART / "templates" / "_helpers.tpl").read_text(encoding="utf-8")
    assert ".Release.Revision" in helpers


def test_the_checksum_form_name_follows_what_the_job_runs_not_the_revision() -> None:
    """migration.jobName=checksum: the spec, not the GitOps revision 1, tells releases apart."""
    mode = ("--set", "migration.jobName=checksum")
    first = _job("dev", *mode)["metadata"]["name"]
    again = _job("dev", *mode, "--is-upgrade")["metadata"]["name"]
    digest = _job("dev", *mode, "--set", "images.backend.digest=sha256:" + "1" * 64)
    resources = _job("dev", *mode, "--set", "resources.migration.requests.cpu=300m")
    assert re.fullmatch(rf"{FULLNAME}-migrate-c[0-9a-f]{{8}}", first)
    assert first == again
    assert digest["metadata"]["name"] != first
    assert resources["metadata"]["name"] != first
    long = _job("dev", *mode, release="r" * 50)["metadata"]["name"]
    assert len(long) <= 62  # noqa: PLR2004


def test_the_ttl_can_be_turned_off_for_gitops() -> None:
    assert _job()["spec"]["ttlSecondsAfterFinished"] == 86400  # noqa: PLR2004
    off = _job("dev", "--set", "migration.ttlSecondsAfterFinished=null")
    assert "ttlSecondsAfterFinished" not in off["spec"]


def test_an_unknown_job_name_mode_fails_the_render() -> None:
    helm = require_helm(find_helm(), ci=bool(os.environ.get("CI")))
    result = subprocess.run(
        [helm, "template", RELEASE, str(CHART), "--set", "migration.jobName=image"],
        capture_output=True,
        text=True,
        check=False,
    )
    assert result.returncode != 0
    assert "migration/jobName" in result.stderr


def test_the_job_is_cleaned_up_and_bounded() -> None:
    spec = _job()["spec"]
    assert spec["ttlSecondsAfterFinished"] == 86400  # noqa: PLR2004
    assert spec["backoffLimit"] == 3  # noqa: PLR2004
    assert spec["activeDeadlineSeconds"] == 300  # noqa: PLR2004


def test_the_job_runs_the_migration_module_with_the_backend_image() -> None:
    pod = _job()["spec"]["template"]["spec"]
    container = pod["containers"][0]
    assert container["command"][-3:] == [
        "/app/.venv/bin/python",
        "-m",
        "your_service_name.backend.db.run_migrations",
    ]
    assert "sh" not in {c.rsplit("/", 1)[-1] for c in container["command"]}, (
        "the image has no shell"
    )
    env = {e["name"]: e["value"] for e in container["env"] if "value" in e}
    assert env["SECRETS_DIR"] == "/run/secrets/app"
    assert "DATABASE_URL" not in env
    assert pod["securityContext"]["runAsNonRoot"] is True
    assert container["securityContext"]["allowPrivilegeEscalation"] is False
    assert "backend" in container["image"]


def test_the_job_keeps_the_migration_component_label() -> None:
    """The network policies and the deploy verification select it by this label."""
    job = _job()
    assert job["metadata"]["labels"]["app.kubernetes.io/component"] == "migration"
    assert job["spec"]["template"]["metadata"]["labels"]["app.kubernetes.io/component"] == (
        "migration"
    )


def test_a_long_release_name_still_gives_a_valid_job_name() -> None:
    name = _job(release="r" * 50)["metadata"]["name"]
    assert len(name) <= 63  # noqa: PLR2004
    assert name.endswith("-migrate-r1")


def test_the_job_is_kept_when_a_rollback_removes_the_revision() -> None:
    """helm.sh/resource-policy keep: Helm skips deleting it, so a failed Job's logs survive."""
    annotations = _job()["metadata"]["annotations"]
    assert annotations["helm.sh/resource-policy"] == "keep"


def test_a_release_named_like_the_chart_gives_the_documented_job_name() -> None:
    assert _job(release="your-service-name")["metadata"]["name"] == "your-service-name-migrate-r1"


def test_notes_use_the_same_name_helper_as_the_job() -> None:
    notes = (CHART / "templates" / "NOTES.txt").read_text(encoding="utf-8")
    job = (CHART / "templates" / "migration-job.yaml").read_text(encoding="utf-8")
    assert 'include "chart.migrationJobName"' in notes
    assert 'include "chart.migrationJobName"' in job


CA = (
    "--set",
    "database.tls.caSecret.name=db-ca",
    "--set",
    "database.tls.caSecret.key=server-ca.pem",
)
CA_PATH = "/etc/db-ca/ca.pem"


def _workloads(*extra: str) -> dict[str, dict[str, Any]]:
    dep = _render("backend-deployment.yaml", "dev", *extra)["spec"]["template"]["spec"]
    job = _render("migration-job.yaml", "dev", *extra)["spec"]["template"]["spec"]
    return {"backend": dep, "migration": job}


def _container(pod: dict[str, Any]) -> dict[str, Any]:
    container: dict[str, Any] = pod["containers"][0]
    return container


def test_a_database_ca_secret_is_mounted_read_only_in_both_workloads() -> None:
    for name, pod in _workloads(*CA).items():
        volume = next(v for v in pod["volumes"] if v["name"] == "db-ca")
        assert volume["secret"]["secretName"] == "db-ca", name
        assert volume["secret"]["items"] == [{"key": "server-ca.pem", "path": "ca.pem"}], name
        mount = next(m for m in _container(pod)["volumeMounts"] if m["name"] == "db-ca")
        assert mount["readOnly"] is True
        assert mount["mountPath"] == "/etc/db-ca"
        env = {e["name"]: e.get("value") for e in _container(pod)["env"]}
        assert env["DB_SSLROOTCERT"] == CA_PATH, name


def test_without_a_database_ca_secret_nothing_is_mounted() -> None:
    for name, pod in _workloads().items():
        assert "db-ca" not in str(pod.get("volumes")), name
        assert "db-ca" not in str(_container(pod).get("volumeMounts")), name
        assert "DB_SSLROOTCERT" not in str(_container(pod).get("env")), name


def test_production_keeps_verify_full_and_leaves_the_ca_secret_empty() -> None:
    import yaml as _y  # noqa: PLC0415

    values = _y.safe_load((CHART / "values.production.yaml").read_text(encoding="utf-8"))
    assert values["config"]["DB_SSLMODE"] == "verify-full"
    assert not values.get("database", {}).get("tls", {}).get("caSecret", {}).get("name")


PROXY = (
    "--set-json",
    'backend.extraInitContainers=[{"name":"proxy","image":"example.test/proxy@sha256:'
    + "0" * 64
    + '","restartPolicy":"Always"}]',
)


def test_extra_init_containers_come_first_in_both_workloads() -> None:
    for name, pod in _workloads(*PROXY).items():
        names = [c["name"] for c in pod["initContainers"]]
        assert names[0] == "proxy", name
    assert [c["name"] for c in _workloads(*PROXY)["migration"]["initContainers"]] == [
        "proxy",
        "wait-for-db",
    ]


def test_no_init_containers_by_default_on_the_backend() -> None:
    assert "initContainers" not in _workloads()["backend"]


# ---- The Job's database settings never come from the app ConfigMap -------------------------------

PROXY_ON = (
    "--set",
    "postgresql.enabled=false",
    "--set",
    "config.DB_SSLMODE=disable",
    "--set",
    "cloudSqlProxy.enabled=true",
    "--set",
    "cloudSqlProxy.instanceConnectionName=proj:region:inst",
    "--set",
    "cloudSqlProxy.egressCIDRs[0]=199.36.153.8/30",
)
DB_FROM_CONFIG = ("DB_HOST", "DB_PORT", "DB_NAME", "DB_SSLMODE", "ENV")


def _job_env(pod: dict[str, Any], container: str) -> dict[str, Any]:
    found = [c for c in pod["initContainers"] + pod["containers"] if c["name"] == container]
    return {e["name"]: e for e in found[0]["env"]}


@pytest.mark.parametrize("env", ["dev", "qa", "local", "production"])
@pytest.mark.parametrize("extra", [(), PROXY_ON], ids=["plain", "proxy"])
def test_the_job_reads_nothing_from_the_app_configmap(env: str, extra: tuple[str, ...]) -> None:
    text = str(_job(env, *extra))
    assert "configMapRef" not in text
    assert "configMapKeyRef" not in text


@pytest.mark.parametrize("env", ["dev", "production"])
@pytest.mark.parametrize("extra", [(), PROXY_ON], ids=["plain", "proxy"])
def test_each_database_value_in_the_job_equals_the_configmaps(
    env: str, extra: tuple[str, ...]
) -> None:
    """One source, two renderings: the Job's DB_* values are the ConfigMap's for the same input."""
    config = _render("configmap.yaml", env, *extra)["data"]
    pod = _job(env, *extra)["spec"]["template"]["spec"]
    for container in ("wait-for-db", "migrate"):
        found = _job_env(pod, container)
        for name in DB_FROM_CONFIG:
            if name in found:
                assert found[name]["value"] == config[name], (container, name)
    migrate = _job_env(pod, "migrate")
    assert {"DB_HOST", "DB_PORT", "DB_NAME", "ENV"} <= set(migrate)
    assert (("DB_SSLMODE" in migrate) == ("DB_SSLMODE" in config)) is True


def test_the_job_env_names_are_settings_the_runner_reads() -> None:
    """Only settings the migration runner reads: the URL parts and the connect and TLS arguments."""
    pod = _job("production")["spec"]["template"]["spec"]
    reads = {
        "SECRETS_DIR",  # where the user and password files are
        "ENV",  # the runner keeps the production database checks
        "DB_USER_FILE",  # the wait step's user label, read from a file
        "DB_HOST",
        "DB_PORT",
        "DB_NAME",
        "DB_SSLMODE",
        "DB_SSLROOTCERT",
        "DB_CONNECT_TIMEOUT_SECONDS",
        "DB_MIGRATION_LOCK_TIMEOUT_MS",
    }
    for container in pod["initContainers"] + pod["containers"]:
        assert {e["name"] for e in container["env"]} <= reads, container["name"]


def test_the_app_never_migrates_at_startup() -> None:
    """Only the Job and the local entry points run migrations: nothing the app imports does."""
    import pathlib  # noqa: PLC0415

    root = pathlib.Path(__file__).resolve().parents[2] / "src" / "your_service_name"
    runner = root / "backend" / "db" / "run_migrations.py"
    for source in root.rglob("*.py"):
        if source == runner:
            continue
        text = source.read_text(encoding="utf-8")
        assert not re.search(r"^\s*(from|import) .*\brun_migrations\b", text, re.MULTILINE), source
        assert "command.upgrade" not in text, source


# ---- The test-only hooks (tests.migration): the kind migration test's slow and failed migration

HOOKS = ("--set", "tests.migration.delaySeconds=160", "--set", "tests.migration.fail=true")


def test_the_test_only_hooks_render_only_with_helm_test_on() -> None:
    """Off by default; with tests.enabled (values.local.yaml) they reach the migrate container."""
    assert "MIGRATION_TEST" not in str(_job("local"))
    migrate = _job_env(_job("local", *HOOKS)["spec"]["template"]["spec"], "migrate")
    assert migrate["MIGRATION_TEST_DELAY_SECONDS"]["value"] == "160"
    assert migrate["MIGRATION_TEST_FAIL"]["value"] == "true"
    assert "MIGRATION_TEST" not in str(_job("dev", *HOOKS))  # tests.enabled is off there


def test_production_refuses_the_test_only_hooks() -> None:
    """They render only with tests.enabled, which the production guard refuses."""
    helm = require_helm(find_helm(), ci=bool(os.environ.get("CI")))
    done = subprocess.run(
        [
            helm,
            "template",
            RELEASE,
            str(CHART),
            "-f",
            str(CHART / "values.production.yaml"),
            "--set",
            "tests.enabled=true",
            *HOOKS,
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    assert done.returncode != 0
    assert "tests.enabled is true" in done.stderr
