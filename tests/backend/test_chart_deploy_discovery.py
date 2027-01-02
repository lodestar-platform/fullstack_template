# Adaptable service template (see wiki/getting-started.md)
"""deploy-env.sh's discovery render, against the real chart: it finds exactly the images that run.

values.prod.yaml pins every app image to the placeholder digest, so the discovery render shows
them by digest, not by tag. Only `helm template` is real here; the cluster calls are stubbed.
"""

from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
from pathlib import Path

import pytest
import yaml

from tests.backend.test_chart_production_guard import CHART, ROOT, find_helm, require_helm

SCRIPT = ROOT / "scripts" / "ci" / "deploy-env.sh"
DIGEST = "sha256:" + "a" * 64
STUBS = {
    # helm: the real discovery render; history (helm's no-release error) and upgrade are stubbed.
    "helm": '#!/usr/bin/env bash\necho "helm $*" >> "$LOG"\n'
    'case "$1" in template) exec "$REAL_HELM" "$@" ;;\n'
    '  history) [[ "$*" == *--max* ]] && exit 0\n'
    '    [[ -n "$STUB_HISTORY" ]] || { echo "Error: release: not found" >&2; exit 1; }\n'
    '    echo "$STUB_HISTORY" ;;\n'
    '  get) [[ "$2" == manifest ]] || exit 99; cat "$STUB_OLD" ;;\n'
    "  upgrade) exit 0 ;;\n"
    '  *) echo "stub helm: unexpected: $*" >&2; exit 99 ;; esac\n',
    "kubectl": '#!/usr/bin/env bash\necho "kubectl $*" >> "$LOG"\n'
    'case "$*" in *port-forward*) exec sleep 30 ;; esac\n',
    # curl: GHCR answers the anonymous manifest HEAD with 200.
    "curl": "#!/usr/bin/env bash\n"
    "# the health wait answers once the port-forward runs, so its line is in the log\n"
    'if [[ "$*" == *"/health"* ]]; then\n'
    '  for _ in $(seq 100); do grep -q port-forward "$LOG" && break; sleep 0.05; done\n'
    "fi\n"
    'case "$*" in *"/manifests/"*) printf 200 ;; esac\n',
    "matrix": '#!/usr/bin/env bash\nids="${*: -1}"\nout=""\nfor i in ${ids//,/ }; do '
    'out+="{\\"id\\":\\"$i\\",\\"repository\\":\\"ghcr.io/o/r/$i\\"},"; done\n'
    'echo "{\\"include\\":[${out%,}]}"\n',
    "verify": '#!/usr/bin/env bash\necho "verify COMPONENTS=$COMPONENTS" >> "$LOG"\n',
    "smoke": "#!/usr/bin/env bash\nexit 0\n",
}


@pytest.fixture(scope="module")
def helm() -> str:
    return require_helm(find_helm(), ci=bool(os.environ.get("CI")))


def _deploy(helm: str, tmp: Path, *, waf: bool, digests: list[str]) -> tuple[int, str, str]:
    """A first install of this chart for production."""
    chart = tmp / "chart"
    shutil.copytree(CHART, chart)
    # The discovery asked about here has a frontend to find, whatever the project's own values say.
    prod = chart / "values.prod.yaml"
    values = yaml.safe_load(prod.read_text("utf-8"))
    values["frontend"] = {"kind": "nextjs"}
    if waf:
        values["waf"] = {**values.get("waf", {}), "enabled": True}
    prod.write_text(yaml.safe_dump(values), "utf-8")
    return _run(helm, tmp, chart, env="prod", digests=digests)


def _run(  # noqa: PLR0913 - the script's inputs
    helm: str,
    tmp: Path,
    chart: Path,
    *,
    env: str,
    digests: list[str],
    history: str = "",
    extra: dict[str, str] | None = None,
) -> tuple[int, str, str]:
    """Run deploy-env.sh; return its exit code, output and call log.

    With a history the release exists, and its manifest is the file old.yaml.
    """
    bin_dir = tmp / "bin"
    bin_dir.mkdir()
    for name, body in STUBS.items():
        path = bin_dir / name
        path.write_text(body, encoding="utf-8")
        path.chmod(0o755)
    log = tmp / "calls.log"
    environ = {
        **os.environ,
        "PATH": f"{bin_dir}:{os.environ['PATH']}",
        "LOG": str(log),
        "REAL_HELM": helm,
        "MATRIX_CMD": str(bin_dir / "matrix"),
        "VERIFY_SCRIPT": str(bin_dir / "verify"),
        "SMOKE_SCRIPT": str(bin_dir / "smoke"),
        "WORK_DIR": str(tmp),
        "SMOKE_WAIT_TRIES": "1",
        "SMOKE_WAIT_SLEEP": "0",
        "SERVICE_NAME": "myservice",
        "DEPLOY_ENV": env,
        "STUB_HISTORY": history,
        "STUB_OLD": str(tmp / "old.yaml"),
        "CHART_DIR": str(chart),
        "DEPLOY_TIMEOUT": "5m",
        "IMAGE_TAG": "t1",
        "DEPLOY_IMAGES": "backend,frontend,waf",
        "DIGESTS": json.dumps({f"{d.upper()}_IMAGE_DIGEST": DIGEST for d in digests}),
        "BACKEND_PORT": "8000",
        "API_VERSION": "v1",
        "GITHUB_STEP_SUMMARY": os.devnull,
        **(extra or {}),
    }
    result = subprocess.run(
        ["/bin/bash", str(SCRIPT)], capture_output=True, text=True, env=environ, check=False
    )
    return result.returncode, result.stdout + result.stderr, log.read_text(encoding="utf-8")


def test_without_the_waf_discovery_finds_the_backend_and_the_frontend(
    helm: str, tmp_path: Path
) -> None:
    rc, out, log = _deploy(helm, tmp_path, waf=False, digests=["backend", "frontend"])
    assert rc == 0, out
    assert "verify COMPONENTS=backend frontend\n" in log
    assert "waf: not rendered by this release (feature off) and no WAF_IMAGE_DIGEST" in out


def test_with_the_waf_discovery_finds_it_too(helm: str, tmp_path: Path) -> None:
    rc, out, log = _deploy(helm, tmp_path, waf=True, digests=["backend", "frontend", "waf"])
    assert rc == 0, out
    assert "verify COMPONENTS=backend frontend waf\n" in log


def test_with_the_waf_and_no_waf_digest_the_deploy_is_refused(helm: str, tmp_path: Path) -> None:
    rc, out, log = _deploy(helm, tmp_path, waf=True, digests=["backend", "frontend"])
    assert rc == 1
    assert "WAF_IMAGE_DIGEST must be sha256:<64 hex>" in out
    assert "helm upgrade" not in log


def test_the_discovery_render_has_no_guard_and_the_upgrade_has_it(
    helm: str, tmp_path: Path
) -> None:
    rc, out, log = _deploy(helm, tmp_path, waf=False, digests=["backend", "frontend"])
    assert rc == 0, out
    template = next(ln for ln in log.splitlines() if ln.startswith("helm template"))
    upgrade = next(ln for ln in log.splitlines() if ln.startswith("helm upgrade"))
    assert "rejectPlaceholders" not in template
    assert "--set guards.rejectPlaceholders=true" in upgrade


def test_a_renamed_chart_deploys_and_other_object_names_stop_naming_the_database(
    helm: str, tmp_path: Path
) -> None:
    """The real helm: the release holds this chart's dev render, the new chart is named `app`, which
    renames nothing. Other object names (fullnameOverride) stop the deploy."""
    release = "myservice"
    dev = ["-f", str(CHART / "values.dev.yaml"), "--namespace", f"{release}-dev"]
    old = subprocess.run(
        [helm, "template", release, str(CHART), *dev],
        capture_output=True,
        text=True,
        check=True,
    ).stdout
    (tmp_path / "old.yaml").write_text(old, encoding="utf-8")
    chart = tmp_path / "chart"
    shutil.copytree(CHART, chart)
    meta = chart / "Chart.yaml"
    renamed, count = re.subn(r"(?m)^name: .*$", "name: app", meta.read_text(encoding="utf-8"))
    assert count == 1
    meta.write_text(renamed, encoding="utf-8")
    values = str(chart / "values.dev.yaml")
    yq = shutil.which("yq")
    assert yq, "yq is not installed (scripts/tools.sh install yq)"
    subprocess.run([yq, "-i", '.edge.gateway.parentRefs[0].name = "edge"', values], check=True)

    def deploy(work: Path) -> tuple[int, str, str]:
        work.mkdir()
        shutil.copy(tmp_path / "old.yaml", work / "old.yaml")
        # The deploy refuses values.dev.yaml's two placeholders: the Gateway (above) and the store.
        return _run(
            helm,
            work,
            chart,
            env="dev",
            digests=["backend", "frontend"],
            history='[{"revision":1,"status":"deployed"}]',
            extra={"EDGE_DOMAIN": "apps.test", "SECRET_STORE_NAME": "store"},
        )

    rc, out, log = deploy(tmp_path / "chart-renamed")
    assert "would " not in out
    assert "helm upgrade" in log

    subprocess.run([yq, "-i", '.fullnameOverride = "renamed"', values], check=True)
    rc, out, log = deploy(tmp_path / "renamed")

    assert rc == 1, out
    lost = f"(namespace {release}-dev-db)"
    assert f"would lose StatefulSet {release}-postgresql {lost}" in out
    assert "StatefulSets of the new manifest: renamed-postgresql" in out
    assert f"fullnameOverride: {release}" in out
    assert "helm upgrade" not in log

    # What the message says to do keeps the old names, and the deploy goes on.
    subprocess.run([yq, "-i", f'.fullnameOverride = "{release}"', values], check=True)
    rc, out, log = deploy(tmp_path / "kept")
    assert "would lose" not in out
    assert "helm upgrade" in log


def test_a_release_with_other_object_names_is_checked_by_those_names(
    helm: str, tmp_path: Path
) -> None:
    """Release shop with fullnameOverride, the real render: verify asks for the old names."""
    chart = tmp_path / "chart"
    shutil.copytree(CHART, chart)
    yq = shutil.which("yq")
    assert yq, "yq is not installed (scripts/tools.sh install yq)"
    edit = '.edge.gateway.parentRefs[0].name = "edge" | .fullnameOverride = "shop-old"'
    subprocess.run([yq, "-i", edit, str(chart / "values.dev.yaml")], check=True)
    rc, out, log = _run(
        helm,
        tmp_path,
        chart,
        env="dev",
        digests=["backend", "frontend"],
        extra={"SERVICE_NAME": "shop", "EDGE_DOMAIN": "apps.test", "SECRET_STORE_NAME": "store"},
    )
    assert rc == 0, out
    assert "port-forward svc/shop-old-backend " in log
