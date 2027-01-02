"""scripts/ci/drift-render.sh: the deployed commit, rendered through its own deploy path."""

from __future__ import annotations

import contextlib
import json
import os
import shutil
import signal
import subprocess
import sys
import time
from pathlib import Path
from typing import Any

import pytest
import yaml

from tests.backend.test_chart_production_guard import find_helm, require_helm

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts" / "ci" / "drift-render.sh"
MISUSE = 2
MISSING_TOOL = 127
DIGEST = "sha256:" + "b" * 64
# What the deploy needs of the deployed commit: its deploy path, image manifest and chart.
COPY = (
    "scripts/ci/deploy-env.sh",
    "scripts/ci/migration-job-lib.sh",
    "scripts/ci/edge-api-host-lib.sh",
    "scripts/ci/deploy-settings-lib.sh",
    "scripts/lib/common.sh",
    "scripts/lib/yq.sh",
    "scripts/lib/stateful.sh",
    "scripts/lib/manifest.sh",
    ".github/workflows/deploy.yml",
    ".github/scripts/container_matrix.py",
    ".github/container-images.yml",
    "VERSION",
    "charts/app",
)
# An adopter's dev values: what the placeholder guard asks for, and the frontend the tests expect.
ADOPTED = {
    "frontend": {"kind": "nextjs"},
    "edge": {"gateway": {"parentRefs": [{"name": "gw"}]}, "hosts": {"root": "app.example.org"}},
    "secrets": {"externalSecret": {"secretStoreRef": {"name": "store"}}},
}


def _merge(into: dict[str, Any], top: dict[str, Any]) -> dict[str, Any]:
    for k, v in top.items():
        into[k] = _merge(into[k], v) if isinstance(v, dict) and isinstance(into.get(k), dict) else v
    return into


def _git(repo: Path, *args: str) -> str:
    env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.org"}
    env |= {"GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.org"}
    cmd = ["git", "-C", str(repo), *args]
    done = subprocess.run(cmd, capture_output=True, text=True, env=env, check=True)
    return done.stdout.strip()


def _deployed(
    tmp_path: Path, *, old: bool = False, deploy_env: str | None = None
) -> tuple[Path, str]:
    repo = tmp_path / "deployed"
    for rel in COPY:
        src, dst = ROOT / rel, repo / rel
        dst.parent.mkdir(parents=True, exist_ok=True)
        if src.is_dir():
            shutil.copytree(src, dst)
        elif src.exists():
            shutil.copy2(src, dst)
    values = repo / "charts" / "app" / "values.dev.yaml"
    values.write_text(yaml.safe_dump(_merge(yaml.safe_load(values.read_text()), ADOPTED)))
    if old:  # a deploy script from before the render-only mode
        script = repo / "scripts" / "ci" / "deploy-env.sh"
        script.write_text('#!/usr/bin/env bash\necho deployed > "$WORK_DIR/ran"\n')
    if deploy_env is not None:  # a stand-in deploy path
        (repo / "scripts" / "ci" / "deploy-env.sh").write_text(deploy_env)
    _git(repo, "init", "-q")
    _git(repo, "add", "-A")
    _git(repo, "commit", "-q", "-m", "deployed")
    return repo, _git(repo, "rev-parse", "HEAD")


def _recommit(repo: Path) -> str:
    _git(repo, "add", "-A")
    _git(repo, "commit", "-q", "-m", "changed")
    return _git(repo, "rev-parse", "HEAD")


# Stand-in deploy paths: each uses DEPLOY_RENDER_ONLY in code, as a render-capable one does.
WRITES = 'printf "kind: ConfigMap\\n" > "$DEPLOY_RENDER_ONLY"\n'
STAND_IN = '#!/usr/bin/env bash\n: "${DEPLOY_RENDER_ONLY-}"\n'


def _env(tmp_path: Path, repo: Path, sha: str, **extra: str) -> dict[str, str]:
    helm = require_helm(find_helm(), ci=bool(os.environ.get("CI")))
    return {
        "PATH": f"{Path(helm).parent}{os.pathsep}{os.environ['PATH']}",
        "HOME": str(tmp_path),
        "DRIFT_ENV": "dev",
        "DEPLOYED_DIR": str(repo),
        "DEPLOYED_REF": "main",
        "DEPLOYED_SHA": sha,
        "DIGESTS": json.dumps({"BACKEND_IMAGE_DIGEST": DIGEST, "FRONTEND_IMAGE_DIGEST": DIGEST}),
        "SERVICE_NAME": "svc",
        "PYTHON": sys.executable,
        "DRIFT_RENDER_FILE": str(tmp_path / "render.yaml"),
        "WORK_DIR": str(tmp_path),
        "GITHUB_OUTPUT": str(tmp_path / "output"),
        "GITHUB_REPOSITORY": "o/r",
        "GITHUB_REPOSITORY_OWNER": "o",
        **extra,
    }


def _run(
    tmp_path: Path, repo: Path, sha: str, *args: str, **extra: str
) -> subprocess.CompletedProcess[str]:
    env = _env(tmp_path, repo, sha, **extra)
    cmd = ["bash", str(SCRIPT), *args]
    return subprocess.run(cmd, capture_output=True, text=True, env=env, check=False)


def test_the_render_is_the_deployed_commits_release_with_the_deployed_digests(
    tmp_path: Path,
) -> None:
    repo, sha = _deployed(tmp_path)
    done = _run(tmp_path, repo, sha)
    assert done.returncode == 0, done.stdout + done.stderr
    assert "nothing deployed" in done.stdout
    assert (tmp_path / "output").read_text() == "rendered=true\n"
    docs = [d for d in yaml.safe_load_all((tmp_path / "render.yaml").read_text()) if d]
    assert {d["metadata"]["namespace"] for d in docs} == {"svc-dev", "svc-dev-db"}
    assert {d["metadata"]["labels"]["app.kubernetes.io/instance"] for d in docs} == {"svc"}
    images = {
        c["image"]
        for d in docs
        if d["kind"] == "Deployment"
        for c in d["spec"]["template"]["spec"]["containers"]
    }
    assert images == {f"ghcr.io/o/r/{i}@{DIGEST}" for i in ("backend", "frontend")}
    # The tag the release computed for main at that commit (dropped from the image by the digest).
    values = json.loads((tmp_path / "drift-dev" / "image-values.json").read_text())
    version = (ROOT / "VERSION").read_text().strip() if (ROOT / "VERSION").exists() else "0.0.0"
    assert values["images"]["backend"]["tag"] == f"{version}-main-{sha[:7]}"


def test_the_api_host_is_composed_by_the_deployed_commits_deploy_path(tmp_path: Path) -> None:
    repo, sha = _deployed(tmp_path)
    done = _run(tmp_path, repo, sha, EDGE_DOMAIN="lab.example.org", EDGE_API_HOST="true")
    assert done.returncode == 0, done.stdout + done.stderr
    hosts = json.loads((tmp_path / "drift-dev" / "edge-hosts.json").read_text())
    assert hosts == {
        "edge": {"hosts": {"root": "svc-dev.lab.example.org", "api": "svc-api-dev.lab.example.org"}}
    }
    docs = [d for d in yaml.safe_load_all((tmp_path / "render.yaml").read_text()) if d]
    carriers = [d for d in docs if d["kind"] == "ConfigMap" and "ALLOWED_HOSTS" in d["data"]]
    assert len(carriers) == 1
    allowed_hosts = {h.strip() for h in carriers[0]["data"]["ALLOWED_HOSTS"].split(",")}
    assert {hosts["edge"]["hosts"]["root"], hosts["edge"]["hosts"]["api"]} <= allowed_hosts


def test_a_bad_api_host_fails_the_drift_render(tmp_path: Path) -> None:
    repo, sha = _deployed(tmp_path)
    done = _run(tmp_path, repo, sha, EDGE_DOMAIN="lab.example.org", EDGE_API_HOST="api.v2")
    assert done.returncode == 1
    assert "EDGE_API_HOST is not accepted" in done.stderr
    assert "api.v2" not in done.stdout + done.stderr
    assert not (tmp_path / "render.yaml").exists()


def test_a_deployed_commit_without_the_render_mode_is_not_run(tmp_path: Path) -> None:
    repo, sha = _deployed(tmp_path, old=True)
    done = _run(tmp_path, repo, sha)
    assert done.returncode == 0, done.stderr
    assert "predates the drift render" in done.stdout
    assert (tmp_path / "output").read_text() == "rendered=false\n"
    assert not (tmp_path / "ran").exists()


@pytest.mark.parametrize(
    ("change", "message", "code"),
    [
        ({"DEPLOYED_REF": "feature/x"}, "DEPLOYED_REF must be main or a v* tag", MISUSE),
        ({"DEPLOYED_SHA": "f" * 40}, "is not a checkout of", 1),
        ({"DRIFT_ENV": "preview"}, "DRIFT_ENV must be dev, qa or prod", MISUSE),
        ({"DIGESTS": ""}, "DIGESTS is required", MISUSE),
    ],
)
def test_bad_inputs_are_refused(
    tmp_path: Path, change: dict[str, str], message: str, code: int
) -> None:
    repo, sha = _deployed(tmp_path)
    done = _run(tmp_path, repo, sha, **change)
    assert done.returncode == code
    assert message in done.stderr
    assert not (tmp_path / "render.yaml").exists()


SETTINGS = {
    "EDGE_MODE": "gateway",
    "TRUSTED_PROXY_CIDRS": "10.8.0.0/14",
    "TRUST_CF_CONNECTING_IP": "false",
    "SECRET_STORE_NAME": "store-dev",
    "SECRET_STORE_KEY_TEMPLATE": "svc/dev/{key}",
    "SECRET_STORE_PROPERTY": "value",
}


def _docs(tmp_path: Path) -> list[dict[str, Any]]:
    return [d for d in yaml.safe_load_all((tmp_path / "render.yaml").read_text()) if d]


def test_the_deploy_settings_reach_the_deployed_commits_deploy_path(tmp_path: Path) -> None:
    repo, sha = _deployed(tmp_path)
    done = _run(tmp_path, repo, sha, **SETTINGS)
    assert done.returncode == 0, done.stdout + done.stderr
    generated = json.loads((tmp_path / "drift-dev" / "deploy-settings.json").read_text())
    assert generated["secrets"]["externalSecret"]["secretStoreRef"]["name"] == "store-dev"
    docs = _docs(tmp_path)
    config = next(d for d in docs if d["kind"] == "ConfigMap" and "ALLOWED_HOSTS" in d["data"])
    assert config["data"]["TRUSTED_PROXY_CIDRS"] == "10.8.0.0/14"
    assert config["data"]["TRUST_CF_CONNECTING_IP"] == "false"
    stores = [d for d in docs if d["kind"] == "ExternalSecret"]
    assert stores
    assert {d["spec"]["secretStoreRef"]["name"] for d in stores} == {"store-dev"}


def test_the_drift_render_reads_the_secret_store_as_the_deploy_does(tmp_path: Path) -> None:
    repo, sha = _deployed(tmp_path)
    store = {
        "SECRET_STORE_NAME": "openbao",
        "SECRET_STORE_KEY_TEMPLATE": "svc/dev/{key}",
        "SECRET_STORE_PROPERTY": "value",
    }
    done = _run(tmp_path, repo, sha, **store)
    assert done.returncode == 0, done.stdout + done.stderr
    chart = repo / "charts" / "app"
    helm = require_helm(find_helm(), ci=bool(os.environ.get("CI")))
    generated = tmp_path / "drift-dev" / "deploy-settings.json"
    cmd = [helm, "template", "svc", str(chart), "--namespace", "svc-dev"]
    cmd += ["-f", str(chart / "values.dev.yaml"), "-f", str(generated)]
    deploy = subprocess.run(cmd, capture_output=True, text=True, check=True).stdout

    def external(docs: list[dict[str, Any]]) -> dict[str, Any]:
        return {
            d["metadata"]["namespace"]: d["spec"] for d in docs if d["kind"] == "ExternalSecret"
        }

    drift = external(_docs(tmp_path))
    assert set(drift) == {"svc-dev", "svc-dev-db"}
    assert drift == external([d for d in yaml.safe_load_all(deploy) if d])
    assert drift["svc-dev-db"]["data"][0]["remoteRef"] == {
        "key": "svc/dev/db-password",
        "property": "value",
    }


def test_empty_settings_render_byte_identically_to_none(tmp_path: Path) -> None:
    repo, sha = _deployed(tmp_path)
    first = tmp_path / "a"
    second = tmp_path / "b"
    for out, extra in ((first, {}), (second, dict.fromkeys(SETTINGS, ""))):
        out.mkdir()
        done = _run(out, repo, sha, **extra)
        assert done.returncode == 0, done.stdout + done.stderr
    assert (first / "render.yaml").read_bytes() == (second / "render.yaml").read_bytes()
    assert not (second / "drift-dev" / "deploy-settings.json").exists()


def test_a_bad_setting_fails_the_drift_render_without_printing_it(tmp_path: Path) -> None:
    repo, sha = _deployed(tmp_path)
    done = _run(tmp_path, repo, sha, TRUSTED_PROXY_CIDRS="203.0.113.7/8")
    assert done.returncode == 1
    assert "TRUSTED_PROXY_CIDRS" in done.stderr
    assert "203.0.113" not in done.stdout + done.stderr
    assert not (tmp_path / "render.yaml").exists()


def test_a_mode_other_than_tunnel_is_refused_while_the_render_trusts_cf_connecting_ip(
    tmp_path: Path,
) -> None:
    repo, sha = _deployed(tmp_path)
    values = repo / "charts" / "app" / "values.dev.yaml"
    committed = {"config": {"TRUST_CF_CONNECTING_IP": "true", "TRUSTED_PROXY_CIDRS": "10.8.0.0/14"}}
    values.write_text(yaml.safe_dump(_merge(yaml.safe_load(values.read_text()), committed)))
    _git(repo, "add", "-A")
    _git(repo, "commit", "-q", "-m", "trusting")
    sha = _git(repo, "rev-parse", "HEAD")
    done = _run(tmp_path, repo, sha, EDGE_MODE="gateway")
    assert done.returncode == 1
    assert "TRUST_CF_CONNECTING_IP" in done.stderr
    assert not (tmp_path / "render.yaml").exists()
    ok = _run(tmp_path, repo, sha, EDGE_MODE="gateway", TRUST_CF_CONNECTING_IP="false")
    assert ok.returncode == 0, ok.stdout + ok.stderr


def test_the_new_name_alone_renders_without_a_warning(tmp_path: Path) -> None:
    repo, sha = _deployed(tmp_path)
    done = _run(tmp_path, repo, sha)
    assert done.returncode == 0, done.stdout + done.stderr
    assert "deprecated" not in done.stderr
    assert (tmp_path / "render.yaml").exists()


def test_the_old_name_alone_still_renders_with_one_warning(tmp_path: Path) -> None:
    repo, sha = _deployed(tmp_path)
    done = _run(tmp_path, repo, sha, DRIFT_RENDER_FILE="", OUT=str(tmp_path / "render.yaml"))
    assert done.returncode == 0, done.stdout + done.stderr
    assert done.stderr.count("OUT is deprecated and goes at the next minor release") == 1
    assert "use DRIFT_RENDER_FILE" in done.stderr
    assert (tmp_path / "render.yaml").exists()


def test_the_new_name_wins_where_both_are_set(tmp_path: Path) -> None:
    repo, sha = _deployed(tmp_path)
    done = _run(tmp_path, repo, sha, OUT=str(tmp_path / "old.yaml"))
    assert done.returncode == 0, done.stdout + done.stderr
    assert "deprecated" not in done.stderr
    assert (tmp_path / "render.yaml").exists()
    assert not (tmp_path / "old.yaml").exists()


def test_neither_name_set_is_refused_naming_the_new_one(tmp_path: Path) -> None:
    repo, sha = _deployed(tmp_path)
    done = _run(tmp_path, repo, sha, DRIFT_RENDER_FILE="")
    assert done.returncode == MISUSE
    assert "DRIFT_RENDER_FILE is required" in done.stderr


def _output(tmp_path: Path) -> str:
    out = tmp_path / "output"
    return out.read_text() if out.exists() else ""


def _no_deploy_constant(repo: Path, name: str) -> str:
    path = repo / ".github" / "workflows" / "deploy.yml"
    doc = yaml.safe_load(path.read_text())
    del doc["env"][name]
    path.write_text(yaml.safe_dump(doc))
    return _recommit(repo)


@pytest.mark.parametrize("name", ["CHART_DIR", "FRONTEND_PORT"])
def test_a_constant_the_deploy_path_uses_but_deploy_yml_lacks_fails_naming_it(
    tmp_path: Path, name: str
) -> None:
    # FRONTEND_PORT has a default in deploy-env.sh: an empty value used to go through unseen.
    repo, sha = _deployed(tmp_path)
    sha = _no_deploy_constant(repo, name)
    done = _run(tmp_path, repo, sha)
    assert done.returncode == 1
    assert name in done.stderr
    assert "rendered=true" not in _output(tmp_path)
    assert not (tmp_path / "render.yaml").exists()


def test_a_constant_an_older_deploy_path_never_had_stays_empty(tmp_path: Path) -> None:
    script = STAND_IN + 'env > "$WORK_DIR/env"\n' + WRITES
    repo, sha = _deployed(tmp_path, deploy_env=script)
    sha = _no_deploy_constant(repo, "FRONTEND_PORT")
    done = _run(tmp_path, repo, sha)
    assert done.returncode == 0, done.stdout + done.stderr
    assert "FRONTEND_PORT=\n" in (tmp_path / "drift-dev" / "env").read_text()
    assert _output(tmp_path) == "rendered=true\n"


@pytest.mark.parametrize("text", ["env: [unclosed\n", ": : :\n\t- x"])
def test_a_deploy_yml_that_is_not_yaml_fails(tmp_path: Path, text: str) -> None:
    repo, _ = _deployed(tmp_path)
    (repo / ".github" / "workflows" / "deploy.yml").write_text(text)
    sha = _recommit(repo)
    done = _run(tmp_path, repo, sha)
    assert done.returncode == 1
    assert "rendered=true" not in _output(tmp_path)


def test_a_missing_deploy_yml_fails(tmp_path: Path) -> None:
    repo, _ = _deployed(tmp_path)
    (repo / ".github" / "workflows" / "deploy.yml").unlink()
    sha = _recommit(repo)
    done = _run(tmp_path, repo, sha)
    assert done.returncode == 1
    assert "rendered=" not in _output(tmp_path)


def test_a_missing_deploy_env_is_a_failure_not_an_old_commit(tmp_path: Path) -> None:
    repo, _ = _deployed(tmp_path)
    (repo / "scripts" / "ci" / "deploy-env.sh").unlink()
    sha = _recommit(repo)
    done = _run(tmp_path, repo, sha)
    assert done.returncode == 1
    assert "predates" not in done.stdout
    assert "rendered=" not in _output(tmp_path)


@pytest.mark.skipif(os.geteuid() == 0, reason="root reads any file")
def test_an_unreadable_deploy_env_is_a_failure_not_an_old_commit(tmp_path: Path) -> None:
    repo, sha = _deployed(tmp_path)
    path = repo / "scripts" / "ci" / "deploy-env.sh"
    path.chmod(0)
    try:
        done = _run(tmp_path, repo, sha)
    finally:
        path.chmod(0o644)
    assert done.returncode == 1
    assert "predates" not in done.stdout
    assert "rendered=" not in _output(tmp_path)


def test_an_older_render_file_is_removed_before_the_render(tmp_path: Path) -> None:
    repo, sha = _deployed(tmp_path, deploy_env=STAND_IN + "exit 0\n")
    (tmp_path / "render.yaml").write_text("kind: Stale\n")
    done = _run(tmp_path, repo, sha)
    assert done.returncode == 1
    assert not (tmp_path / "render.yaml").exists()
    assert "rendered=true" not in _output(tmp_path)


def test_a_render_without_a_kind_line_fails(tmp_path: Path) -> None:
    script = STAND_IN + 'echo "# nothing here" > "$DEPLOY_RENDER_ONLY"\n'
    repo, sha = _deployed(tmp_path, deploy_env=script)
    done = _run(tmp_path, repo, sha)
    assert done.returncode == 1
    assert "rendered=true" not in _output(tmp_path)


def test_rendered_is_written_once_and_not_after_a_failure(tmp_path: Path) -> None:
    repo, sha = _deployed(tmp_path)
    done = _run(tmp_path, repo, sha)
    assert done.returncode == 0, done.stdout + done.stderr
    assert _output(tmp_path) == "rendered=true\n"
    bad = tmp_path / "bad"
    bad.mkdir()
    done = _run(bad, repo, sha, TRUSTED_PROXY_CIDRS="203.0.113.7/8")
    assert done.returncode == 1
    assert "rendered=" not in _output(bad)


def _bare(*args: str) -> subprocess.CompletedProcess[str]:
    env = {"PATH": os.environ["PATH"]}
    cmd = ["bash", str(SCRIPT), *args]
    return subprocess.run(cmd, capture_output=True, text=True, env=env, check=False)


@pytest.mark.parametrize("flag", ["--dry-run", "--yes", "-q", "--verbose", "-x", "extra"])
def test_any_argument_but_help_is_refused_and_renders_nothing(tmp_path: Path, flag: str) -> None:
    repo, sha = _deployed(tmp_path)
    done = _run(tmp_path, repo, sha, flag)
    assert done.returncode == MISUSE
    assert not (tmp_path / "render.yaml").exists()
    assert _output(tmp_path) == ""


def test_help_prints_the_usage_and_misuse_is_two() -> None:
    for flag in ("-h", "--help"):
        done = _bare(flag)
        assert done.returncode == 0
        assert "drift-render.sh" in done.stdout
    assert _bare("--nope").returncode == MISUSE


def test_a_missing_python_is_127(tmp_path: Path) -> None:
    repo, sha = _deployed(tmp_path)
    done = _run(tmp_path, repo, sha, PYTHON=str(tmp_path / "no-python"))
    assert done.returncode == MISSING_TOOL


# The last release's deploy path asks for HELM_TIMEOUT, its old name; a current one for the new.
OLD_NAME = (
    STAND_IN
    + ': "${HELM_TIMEOUT:?HELM_TIMEOUT is required}"\n'
    + 'printf "%s" "$HELM_TIMEOUT" > "$WORK_DIR/timeout"\n'
    + WRITES
)
NEW_NAME = (
    STAND_IN
    + ': "${DEPLOY_TIMEOUT:?}"\n'
    + '[[ -z "${HELM_TIMEOUT:-}" ]] || { echo "old name given" >&2; exit 1; }\n'
    + 'printf "%s" "$DEPLOY_TIMEOUT" > "$WORK_DIR/timeout"\n'
    + WRITES
)


def test_a_deploy_path_that_knows_only_the_old_timeout_name_gets_it(tmp_path: Path) -> None:
    repo, sha = _deployed(tmp_path, deploy_env=OLD_NAME)
    done = _run(tmp_path, repo, sha)
    assert done.returncode == 0, done.stdout + done.stderr
    assert (tmp_path / "drift-dev" / "timeout").read_text() == "5m"


def test_a_deploy_path_that_knows_the_new_timeout_name_is_not_given_the_old(tmp_path: Path) -> None:
    repo, sha = _deployed(tmp_path, deploy_env=NEW_NAME)
    done = _run(tmp_path, repo, sha)
    assert done.returncode == 0, done.stdout + done.stderr
    assert (tmp_path / "drift-dev" / "timeout").read_text() == "5m"


def test_a_comment_that_names_the_new_timeout_does_not_count_as_knowing_it(tmp_path: Path) -> None:
    script = OLD_NAME.replace(': "${HELM', '# DEPLOY_TIMEOUT comes later\n: "${HELM', 1)
    assert "# DEPLOY_TIMEOUT" in script
    repo, sha = _deployed(tmp_path, deploy_env=script)
    done = _run(tmp_path, repo, sha)
    assert done.returncode == 0, done.stdout + done.stderr
    assert (tmp_path / "drift-dev" / "timeout").read_text() == "5m"


def test_a_term_to_the_script_alone_ends_it_at_once(tmp_path: Path) -> None:
    pidfile = tmp_path / "deploy.pid"
    script = STAND_IN + f'echo "$$" > "{pidfile}"\nexec sleep 8\n'
    repo, sha = _deployed(tmp_path, deploy_env=script)
    env = _env(tmp_path, repo, sha)
    cmd = ["bash", str(SCRIPT)]
    proc = subprocess.Popen(cmd, env=env, stdout=subprocess.PIPE, text=True)
    try:
        for _ in range(200):
            if pidfile.exists() and pidfile.read_text().strip():
                break
            time.sleep(0.05)
        proc.send_signal(signal.SIGTERM)
        code = proc.wait(timeout=4)  # the deploy path runs 8 s: waiting for it would time out
        assert code in {-signal.SIGTERM, 128 + signal.SIGTERM}
    finally:
        if pidfile.exists():
            with contextlib.suppress(ProcessLookupError, ValueError):
                os.kill(int(pidfile.read_text()), signal.SIGKILL)
        proc.kill()
        proc.wait()
    assert "rendered=" not in _output(tmp_path)
