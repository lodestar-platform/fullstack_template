"""project.yaml is the one home of the project's name: the scripts, the Makefile and the workflows
take the default release name from it, and no line holds a default name of its own."""

from __future__ import annotations

import os
import re
import shutil
import subprocess
import tarfile
from pathlib import Path
from typing import Any

import pytest
import yaml

from tests.supply_chain._workflows import WORKFLOWS, load
from tests.supply_chain.test_docs_generic_names import own_repository, without_own_path
from tests.utils.template_tree import is_template

ROOT = Path(__file__).resolve().parent.parent.parent
# The one chart's folder and name.
CHART_FILE = next((ROOT / "charts").glob("*/Chart.yaml"))
CHART_DIR = CHART_FILE.parent.name
OTHER = "orbit"  # any release name: it does not have to contain the chart's
# Spelled in two pieces, so the rename of an adoption leaves it.
PLACEHOLDER = "your-" + "service-name"
# The project's name (an adopter's in a copy): no script holds it or the placeholder as a default.
PROJECT: str = yaml.safe_load((ROOT / "project.yaml").read_text("utf-8"))["name"]
RESOLVE = "scripts/ci/release-name.sh"
# What reads SERVICE_NAME from the job's environment, so needs the resolve step before it.
USES = re.compile(r"SERVICE_NAME|deploy-env\.sh|preview-cleanup\.sh|drift-render\.sh")


def environment(tmp: Path, **extra: str) -> dict[str, str]:
    """A clean environment with its own HOME and TMPDIR, and no release name from the caller."""
    drop = ("DEPLOY_", "HELM_", "MAKE", "MFLAGS", "SERVICE_NAME", "GITHUB_")
    env = {k: v for k, v in os.environ.items() if not k.startswith(drop)}
    for sub in ("home", "tmp", "run"):
        (tmp / sub).mkdir(exist_ok=True)
    (tmp / "run").chmod(0o700)
    env |= {"HOME": str(tmp / "home"), "TMPDIR": str(tmp / "tmp"), "NO_COLOR": "1", "LIB_TS": "0"}
    env |= {"XDG_RUNTIME_DIR": str(tmp / "run"), **extra}
    return env


@pytest.fixture
def tree(tmp_path: Path) -> Path:
    """A copy of what the scripts read, with another name in project.yaml."""
    root = tmp_path / "tree"
    for part in ("scripts", "infra/k8s", "charts"):
        shutil.copytree(ROOT / part, root / part)
    for file in ("Makefile", "mise.toml"):
        shutil.copy(ROOT / file, root / file)
    (root / "project.yaml").write_text(f"name: {OTHER}\n", "utf-8")
    return root


def run(tree: Path, tmp: Path, *argv: str, **extra: str) -> subprocess.CompletedProcess[str]:
    bin_dir = tmp / "bin"
    bin_dir.mkdir(exist_ok=True)
    # No command of these tests may reach a cluster: the stubs print their arguments.
    for tool in ("kubectl", "helm", "docker"):
        stub = bin_dir / tool
        answer = 'case "$*" in "config get-contexts"*) echo c ;; esac'
        stub.write_text(f'#!/bin/sh\necho "{tool} $*" >>"{tmp}/calls"\n{answer}\n', "utf-8")
        stub.chmod(0o755)
    env = environment(tmp, **extra)
    env["PATH"] = f"{bin_dir}{os.pathsep}{env['PATH']}"
    return subprocess.run(
        list(argv), cwd=tree, env=env, capture_output=True, text=True, check=False, timeout=120
    )


# script and arguments, and a text of its output (or of its stub calls) that holds the release name
SCRIPTS = [
    (("scripts/k8s-env.sh", "delete", "--env", "dev", "--dry-run", "--yes"), "release={}"),
    (("scripts/k8s-env.sh", "status", "--env", "qa", "--dry-run"), "{}-qa"),
    (("scripts/e2e.sh", "deploy", "--env", "dev", "--dry-run"), "{}-dev"),
    (("scripts/db-backup.sh", "--env", "dev", "--dry-run"), "ns={}-dev-db "),
    (("scripts/secrets.sh", "show", "--env", "dev", "--dry-run"), "{}-dev"),
    (("scripts/logs.sh", "--env", "dev", "--dry-run"), "{}-dev"),
    (("scripts/port-forward.sh", "--env", "dev", "--dry-run"), "{}-dev"),
    (("scripts/k8s-bootstrap.sh", "dev"), "release={}"),
]


@pytest.mark.parametrize(("argv", "shows"), SCRIPTS, ids=lambda v: " ".join(v)[:60])
@pytest.mark.parametrize("release", [None, "given-name"], ids=["file", "DEPLOY_RELEASE"])
def test_every_script_takes_the_default_release_name_from_project_yaml(
    tree: Path, tmp_path: Path, argv: tuple[str, ...], shows: str, release: str | None
) -> None:
    extra = {}
    if release:
        extra["DEPLOY_RELEASE"] = release
        (tree / "project.yaml").unlink()  # DEPLOY_RELEASE wins without reading the file
    done = run(tree, tmp_path, "bash", *argv, **extra)
    calls = tmp_path / "calls"
    seen = done.stdout + done.stderr + (calls.read_text("utf-8") if calls.exists() else "")
    assert shows.format(release or OTHER) in seen, seen
    rest = seen.replace(release or OTHER, "")
    rest = re.sub(rf"charts/{CHART_DIR}|{PROJECT}-(backend|frontend|secret|pg-backup)", "", rest)
    assert PROJECT not in rest, seen


def test_a_missing_file_stops_a_script_before_any_call(tree: Path, tmp_path: Path) -> None:
    (tree / "project.yaml").unlink()
    done = run(tree, tmp_path, "bash", "scripts/k8s-env.sh", "delete", "--env", "dev", "--yes")
    assert done.returncode == 2, done.stderr  # noqa: PLR2004
    assert "project.yaml" in done.stderr
    assert not (tmp_path / "calls").exists()


@pytest.mark.parametrize(
    "argv",
    [
        ("bash", "scripts/k8s-env.sh", "delete", "--env", "dev", "--yes"),
        ("bash", "scripts/e2e.sh", "deploy", "--env", "dev"),
        ("bash", "scripts/k8s-bootstrap.sh", "dev"),
        ("bash", "scripts/secrets.sh", "show", "--env", "dev"),
        ("bash", RESOLVE),
    ],
    ids=lambda v: v[1],
)
def test_the_templates_placeholder_in_an_adopted_tree_stops_before_any_call(
    tree: Path, tmp_path: Path, argv: tuple[str, ...]
) -> None:
    # Adopted: adopt.sh recorded the template's version. The chart's folder and name say nothing.
    (tree / ".template-version").write_text("v5.0.0\n", "utf-8")
    (tree / "project.yaml").write_text(f"name: {PLACEHOLDER}\n", "utf-8")
    done = run(tree, tmp_path, *argv)
    assert done.returncode == 2, done.stdout + done.stderr  # noqa: PLR2004
    for text in (PLACEHOLDER, "name of the running release", "DEPLOY_RELEASE"):
        assert text in done.stderr
    assert not (tmp_path / "calls").exists()


@pytest.mark.parametrize(
    ("target", "shows"),
    [
        ("k8s-apply", 'DEPLOY_RELEASE="{}"'),
        ("k8s-build", "helm template {} charts/"),
        ("k8s-pods", "kubectl -n {}-dev get pods"),
        ("k8s-services", "kubectl -n {}-dev get services"),
        ("k8s-deploy", 'DEPLOY_RELEASE="{}" ./scripts/e2e.sh'),
    ],
)
def test_the_makefile_takes_the_name_from_project_yaml(
    tree: Path, tmp_path: Path, target: str, shows: str
) -> None:
    # unset, exported but empty, and empty on the command line: the file
    empty: list[tuple[tuple[str, ...], dict[str, str]]] = [
        ((), {}),
        ((), {"DEPLOY_RELEASE": ""}),
        (("DEPLOY_RELEASE=",), {}),
        ((), {"DEPLOY_RELEASE": "", "HELM_RELEASE": ""}),
    ]
    for args, env in empty:
        done = run(tree, tmp_path, "make", "-s", "-n", target, *args, **env)
        assert shows.format(OTHER) in done.stdout, (args, env, done.stdout + done.stderr)
    (tree / "project.yaml").unlink()  # set: the file is not read
    for args, env in [
        (("DEPLOY_RELEASE=given",), {}),
        ((), {"DEPLOY_RELEASE": "given"}),
    ]:
        done = run(tree, tmp_path, "make", "-s", "-n", target, *args, **env)
        assert shows.format("given") in done.stdout, (args, env, done.stdout + done.stderr)
        assert "project.yaml" not in done.stderr
    # HELM_RELEASE still stands in, with its warning, when DEPLOY_RELEASE is unset or empty
    for env in ({"HELM_RELEASE": "old"}, {"HELM_RELEASE": "old", "DEPLOY_RELEASE": ""}):
        done = run(tree, tmp_path, "make", "-s", "-n", target, **env)
        assert shows.format("old") in done.stdout, (env, done.stdout + done.stderr)
        assert done.stderr.count("HELM_RELEASE is deprecated") == 1
        assert "project.yaml" not in done.stderr


def resolve(
    tree: Path, tmp: Path, *args: str, **extra: str
) -> tuple[subprocess.CompletedProcess[str], str]:
    out = tmp / "github_env"
    out.write_text("", "utf-8")
    done = run(tree, tmp, "bash", RESOLVE, *args, GITHUB_ENV=str(out), **extra)
    return done, out.read_text("utf-8")


def test_the_resolve_step_prefers_the_variable_then_the_file(tree: Path, tmp_path: Path) -> None:
    done, written = resolve(tree, tmp_path)
    assert (done.returncode, written) == (0, f"SERVICE_NAME={OTHER}\n"), done.stderr
    done, written = resolve(tree, tmp_path, SERVICE_NAME="from-var")
    assert (done.returncode, written) == (0, "SERVICE_NAME=from-var\n"), done.stderr
    (tree / "deployed").mkdir()
    done, written = resolve(tree, tmp_path, "deployed")  # an older commit without the file
    assert written == f"SERVICE_NAME={OTHER}\n", done.stderr
    (tree / "deployed").mkdir(exist_ok=True)
    (tree / "deployed" / "project.yaml").write_text("name: then-name\n", "utf-8")
    done, written = resolve(tree, tmp_path, "deployed")
    assert written == "SERVICE_NAME=then-name\n", done.stderr
    (tree / "deployed" / ".template-version").write_text("v4.0.0\n", "utf-8")
    (tree / "deployed" / "project.yaml").write_text(f"name: {PLACEHOLDER}\n", "utf-8")
    done, written = resolve(tree, tmp_path, "deployed")
    assert (done.returncode, written) == (2, ""), done.stderr


@pytest.mark.parametrize(
    "value", ["Bad", "a\nEVIL=1", "x$(id)", "a_b", "a.b", "-a", "a-", "a" * 54]
)
def test_the_resolve_step_refuses_a_bad_variable(tree: Path, tmp_path: Path, value: str) -> None:
    done, written = resolve(tree, tmp_path, SERVICE_NAME=value)
    assert (done.returncode, written) == (2, ""), done.stderr
    assert "SERVICE_NAME" in done.stderr
    assert "EVIL" not in done.stderr


# A name a repository may use today: it goes on, and the warning names the rule, never the value.
@pytest.mark.parametrize(
    ("value", "rule"),
    [
        ("a" * 41, None),
        ("a" * 42, "41 characters"),
        ("a" * 53, "41 characters"),
        ("9lives", "start with a letter"),
        ("shop", None),
    ],
)
def test_the_resolve_step_only_warns_about_a_variable_that_works_today(
    tree: Path, tmp_path: Path, value: str, rule: str | None
) -> None:
    done, written = resolve(tree, tmp_path, SERVICE_NAME=value)
    assert (done.returncode, written) == (0, f"SERVICE_NAME={value}\n"), done.stderr
    if rule is None:
        assert "::warning::" not in done.stderr
    else:
        assert "::warning::" in done.stderr
        assert rule in done.stderr
        assert value not in done.stderr


def _text(step: dict[str, Any]) -> str:
    return str(yaml.safe_dump(step))


@pytest.mark.parametrize("path", sorted(WORKFLOWS.glob("*.yml")), ids=lambda p: p.name)
def test_the_resolve_step_comes_before_every_use(path: Path) -> None:
    doc = load(path)
    assert "SERVICE_NAME" not in yaml.safe_dump(doc.get("env", {}))
    for job_id, job in doc["jobs"].items():
        # A job-level value could not hold the file's name: env, if, concurrency and environment
        # are read before any step runs.
        outside = {k: v for k, v in job.items() if k != "steps"}
        assert "SERVICE_NAME" not in yaml.safe_dump(outside), job_id
        checked_out = resolved = False
        for step in job.get("steps", []):
            if "actions/checkout@" in step.get("uses", ""):
                checked_out = True
            elif RESOLVE in step.get("run", ""):
                assert checked_out, f"{job_id}: the resolve step needs the checkout"
                assert step["env"] == {"SERVICE_NAME": "${{ vars.SERVICE_NAME }}"}, job_id
                assert "${{" not in step["run"], job_id
                resolved = True
            elif USES.search(_text(step)):
                assert resolved, f"{job_id}: {step.get('name')} needs the resolve step first"
                assert "SERVICE_NAME" not in step.get("env", {}), job_id


def test_the_jobs_that_need_the_name_resolve_it() -> None:
    found = {
        (path.name, job_id)
        for path in WORKFLOWS.glob("*.yml")
        for job_id, job in load(path)["jobs"].items()
        if any(RESOLVE in s.get("run", "") for s in job.get("steps", []))
    }
    assert found == {
        ("deploy.yml", "deploy-dev"),
        ("deploy.yml", "deploy-qa"),
        ("deploy.yml", "deploy-prod"),
        ("deploy-ops.yml", "ops"),
        ("preview.yml", "deploy"),
        ("preview.yml", "cleanup"),
        ("preview.yml", "sweep"),
        ("drift.yml", "drift"),
        ("reusable-chart.yml", "chart"),
    }


# The files whose lines could hold a default name, and the forms in them that name something else:
# the chart's folder, and the placeholder release's images and workloads.
SCOPE = ("scripts/", ".github/", "Makefile", "infra/k8s/", "tests/k8s/")
NOT_THE_RELEASE = (
    rf"charts/{CHART_DIR}",
    rf'"charts" / "{CHART_DIR}"',
    rf"{PLACEHOLDER}-(backend|frontend-astro|frontend)\b",
)


def holds_default_name(line: str, project: str, own: str, *, template: bool) -> bool:
    """Whether `line` holds the placeholder or the project's name as a name of its own.

    An adopted copy may write the address of its repository, `own`, which holds its name.
    """
    for form in NOT_THE_RELEASE:
        line = re.sub(form, "", line)
    if not template:
        line = without_own_path(line, own)
    return PLACEHOLDER in line or project in line


@pytest.mark.parametrize(
    ("line", "own", "template", "held"),
    [
        ("url: https://github.com/Acme/orbit/security", "acme/orbit", False, False),
        ("url: https://github.com/acme/orbit/security", "acme/orbit", True, True),
        ("url: https://github.com/other/orbit/security", "acme/orbit", False, True),
        ("release: orbit", "acme/orbit", False, True),
        (f"url: https://github.com/acme/{PLACEHOLDER}", "acme/orbit", False, True),
    ],
    ids=["own-address", "template", "another-address", "a-default", "placeholder"],
)
def test_only_an_adopted_copys_own_address_may_hold_its_name(
    line: str, own: str, *, template: bool, held: bool
) -> None:
    assert holds_default_name(line, OTHER, own, template=template) is held


def _texts(file: str) -> list[tuple[str, str]]:
    """The file's text; of a committed chart package, the text of each file in it."""
    if not file.endswith(".tgz"):
        return [(file, (ROOT / file).read_text("utf-8"))]
    with tarfile.open(ROOT / file, "r:gz") as tar:
        return [
            (f"{file}!{member.name}", stream.read().decode())
            for member in tar
            if member.isfile() and (stream := tar.extractfile(member))
        ]


def test_no_workflow_script_or_makefile_line_holds_a_default_name() -> None:
    files = subprocess.run(
        ["git", "ls-files", "-z", "--", *SCOPE],  # noqa: S607
        cwd=ROOT, capture_output=True, text=True, check=True,
    ).stdout.split("\0")  # fmt: skip
    found = []
    own, template = own_repository(), is_template(ROOT)
    for file, text in (pair for name in filter(None, files) for pair in _texts(name)):
        if file.endswith(".md"):
            continue
        for number, line in enumerate(text.splitlines(), 1):
            if line.lstrip().startswith("#"):
                continue
            if not holds_default_name(line, PROJECT, own, template=template):
                continue
            found.append(f"{file}:{number}: {line.strip()}")
    assert found == []
