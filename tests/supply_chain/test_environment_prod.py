"""The third environment is ``prod``. Its old name is refused, and no file uses it as a name."""

from __future__ import annotations

import re
import subprocess
from pathlib import Path

import pytest

from app.backend.serve import _reload
from app.backend.settings import Settings
from tests.backend.test_chart_identity import FIXTURE, TODAY, _saved, names, render
from tests.backend.test_chart_pod_security import ALL_ON
from tests.backend.test_chart_production_guard import IDENTITY, NEXTJS, find_helm, require_helm
from tests.supply_chain._workflows import WORKFLOWS, load
from tests.supply_chain.test_project_manifest import run

ROOT = Path(__file__).resolve().parents[2]
pytestmark = pytest.mark.tree_wide
OLD = "production"
GUIDE = "wiki/upgrade-to-v5.md"
NAMED = re.compile(r"\bprod\b.*" + re.escape(GUIDE), re.DOTALL)


def helm() -> str:
    return require_helm(find_helm(), ci=True)


def template(chart: str, *args: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [helm(), "template", TODAY, str(ROOT / chart), *args],
        capture_output=True,
        text=True,
        check=False,
    )


def test_the_prod_manifests_are_todays_production_manifests_with_the_new_name() -> None:
    assert f'"environment": "{OLD}"' in FIXTURE.read_text("utf-8")
    for case, extra in (("prod", ()), ("prod+all", ALL_ON)):
        # The record of the old render, read under the new name.
        expected = _saved()[case]
        docs = render(helm(), "values.prod.yaml", TODAY, *extra, *NEXTJS)
        now = names(docs)
        assert len(now) == len(expected) > 0, case
        assert now == expected, case
        keys = [
            d["remoteRef"]["key"]
            for doc in docs
            if doc["kind"] == "ExternalSecret"
            for d in doc["spec"]["data"]
        ]
        assert keys
        assert all(k.startswith(f"{TODAY}-prod-") for k in keys), keys


@pytest.mark.parametrize(
    "argv",
    [
        ("scripts/k8s-env.sh", "apply", "--env", OLD),
        ("scripts/k8s-env.sh", "status", "--env", OLD, "--namespace", "x"),
        ("scripts/k8s-env.sh", "delete", "--env", OLD, "--yes"),
        ("scripts/k8s-bootstrap.sh", OLD),
        ("scripts/e2e.sh", "render", "--env", OLD),
        ("scripts/e2e.sh", "deploy", "--env", OLD),
        ("scripts/rebuild-and-roll.sh", "--env", OLD, "--namespace", "x", "--yes"),
        ("scripts/logs.sh", "--env", OLD, "--namespace", "x"),
        ("scripts/port-forward.sh", "--env", OLD, "--namespace", "x"),
        ("scripts/secrets.sh", "show", "--env", OLD, "--namespace", "x"),
        ("scripts/db-backup.sh", "--env", OLD, "--namespace", "x"),
        ("scripts/certs-local.sh", "--env", OLD, "--namespace", "x"),
        ("scripts/ci/deploy-env.sh",),
        ("scripts/ci/drift-render.sh",),
        ("make", "k8s-build", f"DEPLOY_ENV={OLD}"),
    ],
    ids=" ".join,
)
def test_production_is_refused_as_an_environment_by_the_scripts(
    tmp_path: Path, argv: tuple[str, ...]
) -> None:
    # What the two CI scripts need before they look at the environment.
    ci = dict.fromkeys(
        [
            "SERVICE_NAME",
            "CHART_DIR",
            "DEPLOY_IMAGES",
            "DIGESTS",
            "IMAGE_TAG",
            "DEPLOY_TIMEOUT",
            "BACKEND_PORT",
            "API_VERSION",
            "DEPLOYED_DIR",
            "DEPLOYED_REF",
            "DEPLOYED_SHA",
            "PYTHON",
            "DRIFT_RENDER_FILE",
        ],
        "x",
    )
    extra = {"DEPLOY_ENV": OLD, "DRIFT_ENV": OLD, **ci} if "scripts/ci/" in argv[0] else {}
    done = run(ROOT, tmp_path, *argv, **extra)
    assert done.returncode != 0, done.stdout
    assert NAMED.search(done.stdout + done.stderr), done.stdout + done.stderr
    calls = tmp_path / "calls"
    assert not calls.exists(), calls.read_text("utf-8")


def test_drift_render_takes_prod(tmp_path: Path) -> None:
    ci = dict.fromkeys(
        [
            "DEPLOYED_DIR",
            "DEPLOYED_REF",
            "DEPLOYED_SHA",
            "DIGESTS",
            "SERVICE_NAME",
            "PYTHON",
            "DRIFT_RENDER_FILE",
        ],
        "x",
    )
    done = run(ROOT, tmp_path, "scripts/ci/drift-render.sh", DRIFT_ENV="prod", **ci)
    # It stops later, at the values that are not real: the environment's name has passed.
    assert done.returncode != 0
    assert "DRIFT_ENV" not in done.stdout + done.stderr, done.stderr


def _step(workflow: str, job: str, name: str) -> str:
    (step,) = [s for s in load(WORKFLOWS / workflow)["jobs"][job]["steps"] if s.get("name") == name]
    return str(step["run"])


@pytest.mark.parametrize(
    ("step", "assignment"),
    [
        (("deploy.yml", "deploy-notice", "Say whether the deploys run"), f"DEPLOY_ENVS=qa,{OLD}"),
        (("deploy-ops.yml", None, "Check the environment"), f"DEPLOY_ENV={OLD}"),
    ],
)
def test_production_is_refused_as_an_environment_by_the_workflows(
    tmp_path: Path, step: tuple[str, str | None, str], assignment: str
) -> None:
    workflow, job, name = step
    variable, value = assignment.split("=")
    job = job or next(iter(load(WORKFLOWS / workflow)["jobs"]))
    env = {"PATH": "/usr/bin:/bin", variable: value, "GITHUB_STEP_SUMMARY": str(tmp_path / "s")}
    env |= {"DEPLOY_ENABLED": "true", "HAVE_DIGESTS": "true", "REF_TYPE": "tag"}
    env |= {"PRERELEASE": "false", "VERSION": "v1.0.0"}
    done = subprocess.run(
        ["bash", "-euo", "pipefail", "-c", _step(workflow, job, name)],  # noqa: S607
        env=env,
        capture_output=True,
        text=True,
        check=False,
    )
    assert done.returncode != 0, done.stdout
    assert NAMED.search(done.stdout + done.stderr), done.stdout + done.stderr


def test_a_refused_deploy_envs_stops_every_deploy() -> None:
    jobs = load(WORKFLOWS / "deploy.yml")["jobs"]
    assert "deploy-notice" in jobs["deploy-dev"]["needs"]


@pytest.mark.parametrize(
    "args",
    [
        ("charts/app", "--set", f"environment={OLD}"),
        ("charts/app", "--set", f"config.ENV={OLD}"),
        ("charts/app", "--set", "environment=prod", "--set", f"config.ENV=  {OLD.upper()} "),
        ("infra/k8s/bootstrap", "--set", f"tenant.environment={OLD}", "--set", "tenant.release=x"),
    ],
    ids=" ".join,
)
def test_production_is_refused_as_an_environment_by_the_charts(args: tuple[str, ...]) -> None:
    chart, *rest = args
    done = template(chart, *(IDENTITY if chart == "charts/app" else ()), *rest)
    assert done.returncode != 0
    assert NAMED.search(done.stderr), done.stderr


@pytest.mark.parametrize("value", [OLD, f" {OLD.upper()} "])
def test_production_is_refused_as_an_environment_by_the_backend(
    value: str, monkeypatch: pytest.MonkeyPatch
) -> None:
    with pytest.raises(ValueError, match=NAMED):
        Settings(ENV=value)
    monkeypatch.setenv("ENV", value)
    with pytest.raises(ValueError, match=NAMED):
        Settings.for_migration()
    with pytest.raises(ValueError, match=NAMED):
        _reload({"BACKEND_RELOAD": "true", "ENV": value})


# -- no file uses the old name ------------------------------------------------------------------

_P = r"[\"'`]?production\b"
# Each pattern is one way a text uses the word as an environment's NAME.
NAMES = tuple(
    re.compile(p)
    for p in (
        r"values\.production\b",
        r"(?<![Nn]on)(?<!\bpre)-production\b(?![- ](grade|like|ready))",
        r"\bproduction-(?!grade|like|ready)[a-z{]",
        r"/production/",
        r"--env[= ]+production\b",
        r"\b(DEPLOY_ENV|DRIFT_ENV|ENV|environment)[\"'`]?( is | *[=:] *|=)" + _P,
        r"environments?/production\b",
        r"\b(dev|qa)[\"'`]?\s*([,/|]|and|or)\s*(and |or )?" + _P,
        r"\bproduction[\"'`]?\s*([,/|]|and |or )\s*[\"'`]?(dev|qa|local|preview|prod)\b",
        r"[\"'`]production[\"'`]",
        r",production,",
        r"^\s*production\)",
        r"\bdeploy-production\b",
        r"\bproduction\.[A-Z_]{3}",
        r"\bqa production\b|\bdev production\b",
        r"(!=|==?)\s*[\"']?production[\"']?\s*\]",
        r"environments_production|\$\{SCRIPT\}\"? production\b|lib_release_fullname production\b",
        r"^\s*name: production$",
        r"(k8s-bootstrap\.sh\"?|bootstrap_golden) +production\b",
        r"\bENV_production_",
        r"\bprd\b",
    )
)
# Lines that may hold such a form: the other meaning, or the refusal itself.
KEEP = {
    r"production-guard\.err|production-without-auth|production-needs-an-auth-mode": (
        "the concept, in a file name or a heading's anchor"
    ),
    r"Stops when ENV is `production`": "the refusal of the old name, documented",
    r'OLD_PROD = "production"': "the old name, still looked for in deployments",
    r"""replace\('"production'""": "the record of the old names, read under the new one",
    r"NODE_ENV": "Node's build mode",
    r"lite.{1,6}standard.{1,9}production": "the gate profile of project.yaml",
    r"profile.{1,8}== .{1,3}production": "the gate profile of project.yaml",
    r"profile\.orValue\(''\) == 'production'|[Pp]rofile `production`|the profile production": (
        "the gate profile, as the shared CI's statements name it"
    ),
    r'\("url", "production", "ok"\)': "the concept: a test parameter named as the argument",
    r"json_schema_extra=\{['\"]?production|['\"]production['\"]: \"|\.get\(\"production\"": (
        "the concept: the key of a setting's production rule"
    ),
    r"OLD_ENV|environment production is now called prod": "the refusal of the old name",
    r"!= production \]\]|== production \)|\$\(DEPLOY_ENV\),production|ENV_production_\* \]\]": (
        "the guard that refuses the old name"
    ),
    r"\"production\"\) \(eq|\(toString \.Values\.environment\) \"production\"|production\) die|"
    r"\"\$\{DEPLOY_ENV\}\" != production|\*,production,\*|\"local\", \"preview\", \"production\"": (
        "the guard that refuses the old name"
    ),
}
# Links to a heading or a file whose name holds the word: they are not an environment.
LINK = re.compile(
    r"24-production-in-its-own-project|#[a-z0-9-]*production[a-z0-9-]*"
    r"|[0-9a-z-]+-production\.md"
)
# Whole files or folders that stay.
SKIP = {
    "CHANGELOG.md": "history, and the entry that announces the change",
    "wiki/adr/": "history: decisions are not rewritten",
    ".gitleaksignore": "history: it names old commits and paths",
    "tests/backend/fixtures/names-of-today.json": "what a release of today is tied to",
    "tests/supply_chain/test_environment_prod.py": "this test",
    # A release may still run under the old name: these two look for it, by name.
    "wiki/upgrade-to-v5.md": "the guide moves the old environment",
    "tests/scripts/test_upgrade_merge.py": "it adopts 4.9.0, which has that environment",
    "scripts/ci/upgrade-proof.sh": "it moves the old environment, as the guide does",
    "tests/scripts/upgrade-proof.bats": "it tests that move",
    "tests/scripts/test_rescan_collect.py": "the old environment's deployments",
    "tests/scripts/test_drift_collect.py": "the old environment's deployments",
    "tests/scripts/test_prod_environment_gate.py": "the old environment's protection",
    "scripts/ci/prod-environment-gate.sh": "it reads the old environment's protection",
}


def uses(path: str, text: str) -> list[str]:
    if path.startswith(tuple(SKIP)):
        return []
    return [
        f"{path}:{n}: {line.strip()}"
        for n, line in enumerate(text.splitlines(), 1)
        if any(p.search(LINK.sub("", line)) for p in NAMES)
        and not any(re.search(k, line) for k in KEEP)
    ]


def test_no_file_uses_production_as_an_environments_name() -> None:
    listed = subprocess.run(
        ["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard"],  # noqa: S607
        cwd=ROOT,
        capture_output=True,
        text=True,
        check=True,
    ).stdout.split("\0")
    found: list[str] = []
    for path in filter(None, listed):
        file = ROOT / path
        if file.is_symlink() or not file.is_file():
            continue
        found += uses(path, file.read_text("utf-8", errors="ignore"))
        if re.search(r"values\.production\b", path):
            found.append(f"{path}: the file's name")
    assert not found, "\n".join(found)
