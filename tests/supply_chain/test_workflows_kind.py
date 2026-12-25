"""The kind job: called from ci.yml on pull requests, hardened, one leg per pinned node image, and
running the same scripts as `make kind-up kind-deploy`; CI OK lets it be skipped but never fail."""

from __future__ import annotations

import ast
import json
import os
import re
import shutil
import subprocess
from pathlib import Path
from typing import Any, cast

import pytest
import yaml

from tests.supply_chain._changes import outputs_for
from tests.supply_chain._workflows import REPO, workflow
from tests.utils.template_tree import HAS_ASTRO, needs_astro

BASH: str = shutil.which("bash") or "/usr/bin/bash"


def _ci() -> dict[str, Any]:
    return cast("dict[str, Any]", workflow("ci.yml")["jobs"])


def _kind() -> dict[str, Any]:
    return cast("dict[str, Any]", workflow("reusable-kind.yml")["jobs"]["kind"])


def _runs() -> str:
    return "\n".join(s.get("run", "") for s in _kind()["steps"])


def _legs() -> list[str]:
    rows = (REPO / "tools" / "kind-nodes.tsv").read_text(encoding="utf-8").splitlines()
    return [r.split("\t")[0] for r in rows if r and not r.startswith("#")]


def test_ci_calls_it_on_pull_requests_behind_its_path_filter_with_the_base_commit() -> None:
    job = _ci()["kind"]
    assert job["uses"] == "./.github/workflows/reusable-kind.yml"
    assert (
        job["if"] == "github.event_name == 'pull_request' && needs.changes.outputs.kind == 'true'"
    )
    assert job["needs"] == "changes"
    assert job["permissions"] == {"contents": "read"}
    assert job["with"] == {"base-sha": "${{ github.event.pull_request.base.sha }}"}
    assert _ci()["changes"]["outputs"]["kind"] == "${{ steps.filter.outputs.kind }}"


def test_the_path_filter_covers_the_chart_the_bootstrap_and_the_images(tmp_path: Path) -> None:
    deployed = ("charts/x", "infra/k8s/bootstrap/x", "scripts/kind-deploy.sh", "Dockerfile.waf")
    hits = (
        *deployed,
        "src/x.py",
        "frontend-nextjs/x",
        "frontend-astro/x",
        "tests/contracts/frontend.yaml",
        "tools/kind-nodes.tsv",
        ".github/ci.yml",
    )
    answers = outputs_for(tmp_path, [*hits, "wiki/infrastructure.md"])
    for path in hits:
        assert answers[path]["kind"] == "true", path
    assert answers["wiki/infrastructure.md"]["kind"] == "false"


def test_the_job_is_hardened() -> None:
    doc = workflow("reusable-kind.yml")
    assert doc["permissions"] == {}
    assert list(doc["on"]) == ["workflow_call"]
    job = _kind()
    assert job["permissions"] == {"contents": "read"}
    assert job["timeout-minutes"] <= 60  # noqa: PLR2004
    assert job["concurrency"]["cancel-in-progress"] is True
    text = json.dumps(job)
    for word in (
        "secrets.",
        "GITHUB_TOKEN",
        "docker login",
        "--push",
        "cache-from",
        "actions/cache",
    ):
        assert word not in text, word
    for step in job["steps"]:
        assert _hardened_step(step), step.get("name", step.get("uses"))


def _hardened_step(step: dict[str, Any]) -> bool:
    """A SHA-pinned action, a checkout that keeps no token, and no expression inside a script."""
    if "uses" in step:
        if not re.fullmatch(r"[\w./-]+@[0-9a-f]{40}", step["uses"]):
            return False
        # persist-credentials is a checkout input: every checkout must set it to false.
        if step["uses"].startswith("actions/checkout@") and (
            step.get("with", {}).get("persist-credentials") is not False
        ):
            return False
    return "${{" not in step.get("run", "")


def test_a_checkout_that_keeps_its_token_is_not_hardened() -> None:
    checkout = next(
        s for s in _kind()["steps"] if s.get("uses", "").startswith("actions/checkout@")
    )
    assert _hardened_step(checkout)
    assert not _hardened_step({**checkout, "with": {"fetch-depth": 0}})
    assert not _hardened_step({**checkout, "with": {"persist-credentials": True}})
    assert not _hardened_step(
        {"uses": "actions/checkout@v7", "with": {"persist-credentials": False}}
    )
    upload = next(
        s for s in _kind()["steps"] if s.get("uses", "").startswith("actions/upload-artifact@")
    )
    assert _hardened_step(upload)
    assert "persist-credentials" not in upload["with"]


def _entries() -> list[dict[str, Any]]:
    return cast("list[dict[str, Any]]", _kind()["strategy"]["matrix"]["include"])


def _leg_suites(leg: str) -> list[str]:
    # The Next.js jobs: the static frontend's job names its frontend.
    return [x for e in _entries() if e["leg"] == leg and "frontend" not in e for x in e["suites"]]


def _where(suite: str) -> set[tuple[str, str]]:
    """The (leg, group) pairs whose suites include this one."""
    return {(e["leg"], e["group"]) for e in _entries() if suite in e["suites"]}


# The newest leg's suites before the split.
NEWEST_SUITES_BEFORE_SPLIT = [
    "live",
    "smoke",
    "e2e",
    "csp",
    "shutdown",
    "deploy-env",
    "drift",
    "previews",
    "admission",
    "tracing-redis",
    "external-secrets",
    "zap",
]
# The static frontend's job (the newest leg): the suites that differ by frontend.
ASTRO_SUITES = ["live", "e2e", "csp", "shutdown", "rolling"]
FLOOR_SUITES = ["live", "smoke", "shutdown", "admission", "migration", "first-install"]
# Each suite's step, in the file's order.
SUITE_STEPS = {
    "live": "Live suites",
    "smoke": "Smoke test",
    "e2e": "Frontend live suite",
    "csp": "CSP reports",
    "shutdown": "Graceful shutdown",
    "rolling": "Rolling update",
    "migration": "Migration lifecycle",
    "first-install": "Failed first install",
    "deploy-env": "Deploy script",
    "drift": "Live drift",
    "previews": "Pull request previews",
    "admission": "Image admission",
    "tracing-redis": "Tracing and Redis",
    "external-secrets": "External Secrets",
    "zap": "ZAP baseline",
}


def test_one_leg_per_pinned_node_image() -> None:
    assert {e["leg"] for e in _entries()} == set(_legs())
    assert "leg" not in _kind()["strategy"]["matrix"]
    assert _kind()["strategy"]["fail-fast"] is False
    for entry in _entries():
        assert set(entry) - {"frontend"} == {"leg", "group", "suites"}, entry


def test_the_newest_groups_run_every_newest_suite_each_in_exactly_one_group() -> None:
    suites = _leg_suites("newest")
    assert sorted(suites) == sorted(NEWEST_SUITES_BEFORE_SPLIT)
    assert len(suites) == len(set(suites))


def test_the_floor_groups_run_the_floor_suites_each_in_exactly_one_group() -> None:
    suites = _leg_suites("floor")
    assert sorted(suites) == sorted(FLOOR_SUITES)
    assert len(suites) == len(set(suites))


@needs_astro
def test_one_newest_job_runs_the_static_frontend_and_the_others_keep_nextjs() -> None:
    astro = [e for e in _entries() if "frontend" in e]
    assert [(e["leg"], e["group"], e["frontend"]) for e in astro] == [("newest", "astro", "astro")]
    assert astro[0]["suites"] == ASTRO_SUITES
    assert _where("rolling") == {("newest", "astro")}
    env = _kind()["env"]
    assert env["KIND_FRONTEND"] == "${{ matrix.frontend || 'nextjs' }}"
    folder = "matrix.frontend == 'astro' && 'frontend-astro' || 'frontend-nextjs'"
    assert env["FRONTEND_DIR"] == "${{ " + folder + " }}"
    assert _step_named("Rolling update")["run"] == "make kind-rolling-update-test"
    makefile = (REPO / "Makefile").read_text(encoding="utf-8")
    assert "$(if $(KIND_FRONTEND),--frontend $(KIND_FRONTEND))" in makefile
    assert "$(if $(filter astro,$(KIND_FRONTEND)),frontend-astro,frontend-nextjs)" in makefile


def test_every_suite_has_one_step_in_file_order_gated_on_its_membership() -> None:
    names = _names()
    positions = []
    for suite, prefix in SUITE_STEPS.items():
        found = [i for i, n in enumerate(names) if n.startswith(prefix)]
        assert len(found) == 1, suite
        positions.append(found[0])
        assert _kind()["steps"][found[0]]["if"] == f"contains(matrix.suites, '{suite}')", suite
    assert positions == sorted(positions)
    assert {s for e in _entries() for s in e["suites"]} <= set(SUITE_STEPS)


def test_the_job_names_its_leg_and_group_and_the_concurrency_group_names_both() -> None:
    job = _kind()
    assert job["name"] == "Kind (${{ matrix.leg }}, ${{ matrix.group }})"
    group = job["concurrency"]["group"]
    assert group == "kind-${{ github.ref }}-${{ matrix.leg }}-${{ matrix.group }}"
    pairs = [(e["leg"], e["group"]) for e in _entries()]
    assert len(pairs) == len(set(pairs))


def test_no_step_timeout_exceeds_the_jobs() -> None:
    job = _kind()["timeout-minutes"]
    for step in _kind()["steps"]:
        if "timeout-minutes" in step:
            assert isinstance(step["timeout-minutes"], int), step.get("name")
            assert not isinstance(step["timeout-minutes"], bool), step.get("name")
            assert step["timeout-minutes"] <= job, step.get("name")


def test_it_runs_the_scripts_make_runs_and_always_deletes_the_cluster() -> None:
    runs = _runs()
    assert 'scripts/kind-up.sh --node "${LEG}"' in runs
    assert 'scripts/kind-deploy.sh --base "${BASE_SHA}"' in runs
    last = _kind()["steps"][-1]
    assert last["if"] == "always()"
    assert last["run"] == "scripts/kind-up.sh --delete"
    makefile = (REPO / "Makefile").read_text(encoding="utf-8")
    assert "scripts/kind-up.sh --node $(KIND_NODE)" in makefile
    assert "scripts/kind-deploy.sh $(if $(KIND_BASE),--base $(KIND_BASE))" in makefile
    assert "kind-down:\n\tscripts/kind-up.sh --delete" in makefile


def test_it_installs_every_kubectl_the_legs_name_through_the_pins() -> None:
    rows = (REPO / "tools" / "kind-nodes.tsv").read_text(encoding="utf-8").splitlines()
    pins = {r.split("\t")[1] for r in rows if r and not r.startswith("#")}
    install = next(ln for ln in _runs().splitlines() if "scripts/tools.sh install" in ln)
    for tool in (*pins, "kind", "ct", "helm4", "yq", "crd-sources"):
        assert f" {tool}" in install, tool


def test_the_build_is_the_images_jobs() -> None:
    script = (REPO / "scripts" / "kind-deploy.sh").read_text(encoding="utf-8")
    loader = (REPO / "scripts" / "lib" / "kind-release.sh").read_text(encoding="utf-8")
    assert "kind_release::load_image" in script
    assert 'bash "${KIND_ROOT}/scripts/ci/build-image.sh"' in loader
    assert "container_matrix.py --matrix" in script
    assert "kind load docker-image --name" in loader


def _gate(results: dict[str, str], event: str) -> int:
    script = _ci()["ci-ok"]["steps"][-1]["run"]
    needs = json.dumps({k: {"result": v, "outputs": {}} for k, v in results.items()})
    env = {"NEEDS": needs, "EVENT_NAME": event, "PATH": os.environ["PATH"]}
    return subprocess.run(
        [BASH, "-c", script], env=env, capture_output=True, check=False
    ).returncode


@pytest.mark.skipif(shutil.which("jq") is None, reason="jq is needed to run the gate script")
@pytest.mark.parametrize("event", ["pull_request", "push"])
def test_ci_ok_lets_it_be_skipped_but_never_fail(event: str) -> None:
    assert "kind" in _ci()["ci-ok"]["needs"]
    jobs = dict.fromkeys(set(_ci()) - {"ci-ok"}, "success")
    assert _gate(jobs | {"kind": "skipped"}, event) == 0
    assert _gate(jobs | {"kind": "failure"}, event) != 0
    assert _gate(jobs | {"kind": "cancelled"}, event) != 0


def test_the_diagnostics_use_the_legs_own_kubectl() -> None:
    step = next(s for s in _kind()["steps"] if s.get("name") == "Show the cluster state")
    assert step["if"] == "failure()"
    assert "tools/kind-nodes.tsv" in step["run"]
    assert not re.search(r"^\s*kubectl\b", step["run"], re.MULTILINE), (
        "a bare kubectl skips the leg's pin"
    )
    assert '"${kubectl_pin}" --kubeconfig .local/kind/kubeconfig' in step["run"]


def _step(name: str) -> dict[str, Any]:
    return next(s for s in _kind()["steps"] if s.get("name") == name)


def _names() -> list[str]:
    return [s.get("name", s.get("uses", "")) for s in _kind()["steps"]]


SUITES = {
    "Live suites (backend and public forwards)": ("make kind-live", "live"),
    "Smoke test (public forward)": ("make kind-smoke", "smoke"),
    "Frontend live suite (Playwright, public forward)": ("make kind-e2e", "e2e"),
    "CSP reports (a browser violation reaches the backend's log, public forward)": (
        "make kind-csp-report-test",
        "csp",
    ),
}
ZAP = "ZAP baseline (advisory, public forward)"
SHUTDOWN = next(n for n in _names() if n.startswith("Graceful shutdown"))


def test_the_suites_run_against_the_release_blocking_before_the_shutdown_check() -> None:
    names = _names()
    deploy = next(i for i, n in enumerate(names) if n.startswith("Deploy and test"))
    for name, (run, cond) in SUITES.items():  # cond: the suite id
        step = _step(name)
        assert step["run"] == run
        assert step.get("if") == f"contains(matrix.suites, '{cond}')", name
        assert "continue-on-error" not in step, name
        assert deploy < names.index(name) < names.index(SHUTDOWN), name
    makefile = (REPO / "Makefile").read_text(encoding="utf-8")
    for target in ("kind-live", "kind-smoke", "kind-e2e", "kind-zap"):
        recipe = makefile.split(f"\n{target}:\n", 1)[1].split("\n\n", 1)[0]
        assert "scripts/ci/kind-forward.sh" in recipe, target


def test_playwright_is_installed_as_the_live_workflow_installs_it() -> None:
    live = workflow("reusable-live.yml")["jobs"]["live"]["steps"]
    for name in ("Install the Playwright system deps", "Download the Playwright browser"):
        step = _step(name)
        theirs = next(s for s in live if s.get("name") == name)
        assert step["run"] == theirs["run"]
        assert theirs["working-directory"] == "frontend-nextjs"
        assert step["working-directory"] == "${{ env.FRONTEND_DIR }}"
    assert "node" in next(ln for ln in _runs().splitlines() if "scripts/tools.sh install" in ln)
    only = "contains(matrix.suites, 'e2e') || contains(matrix.suites, 'csp')"
    for name in (
        "Install the frontend dependencies",
        *(
            "Install the Playwright system deps",
            "Download the Playwright browser",
        ),
    ):
        assert _step(name)["if"] == only, name
    assert _where("e2e") | _where("csp") == {("newest", "live")} | (
        {("newest", "astro")} if HAS_ASTRO else set()
    )


def test_zap_is_advisory_last_and_always_reports() -> None:
    names = _names()
    zap = _step(ZAP)
    assert zap["id"] == "zap"
    assert zap["continue-on-error"] is True
    assert str(zap["timeout-minutes"]) == "15"
    assert zap["if"] == "contains(matrix.suites, 'zap')"
    assert zap["run"] == "make kind-zap"
    assert _where("zap") == {("newest", "live")}
    live_group = next(e for e in _entries() if (e["leg"], e["group"]) == ("newest", "live"))
    assert live_group["suites"][-1] == "zap"
    last_suite = max(names.index(n) for p in SUITE_STEPS.values() for n in names if n.startswith(p))
    assert last_suite == names.index(ZAP)
    after = _kind()["steps"][names.index(ZAP) + 1 :]
    reported = "${{ !cancelled() && steps.zap.outcome != 'skipped' }}"
    verdict = _step("ZAP verdict (advisory)")
    assert verdict["if"] == reported
    assert "exit 1" not in verdict["run"]
    assert "::warning" in verdict["run"]
    upload = _step("Upload the ZAP report")
    assert upload["if"] == reported
    assert upload["uses"].startswith("actions/upload-artifact@")
    assert upload["with"]["path"] == "output/security/dast/"
    # Nothing blocking runs after ZAP: only its report, the failure dump and the cluster delete.
    assert [s.get("name") for s in after] == [
        "ZAP verdict (advisory)",
        "Upload the ZAP report",
        "Show the cluster state",
        "Delete the cluster",
    ]
    makefile = (REPO / "Makefile").read_text(encoding="utf-8")
    recipe = makefile.split("\nkind-zap:\n", 1)[1].split("\n\n", 1)[0]
    assert "DAST_TARGET_RUNNING=true" in recipe
    assert 'DAST_ZAP_CONTAINER="fst-zap-' in recipe
    assert "infra/security/local/scan-dast.sh" in recipe


def test_the_shared_ci_has_its_zap_target() -> None:
    """The shared CI's kind job runs `make ci-kind-dast` and hands it its own scan in DAST_SCAN."""
    makefile = (REPO / "Makefile").read_text(encoding="utf-8")
    recipe = makefile.split("\nci-kind-dast:\n", 1)[1].split("\n\n", 1)[0]
    assert recipe == '\tscripts/ci/kind-forward.sh bash "$$DAST_SCAN"'


def test_the_failure_dump_prints_the_forwards_logs() -> None:
    assert '"${RUNNER_TEMP}"/kind-forward/*.log' in _step("Show the cluster state")["run"]


def test_the_migration_lifecycle_runs_in_its_own_floor_group_after_the_shutdown_check() -> None:
    """Blocking, in one floor group alone, after the steps that check the main release (it has its
    own): the module is one sequential, stateful run."""
    names = _names()
    name = next(n for n in names if n.startswith("Migration lifecycle"))
    step = _step(name)
    assert step["run"] == "make kind-migration-test"
    assert step["if"] == "contains(matrix.suites, 'migration')"
    assert _where("migration") == {("floor", "migrations")}
    assert [e["suites"] for e in _entries() if e["group"] == "migrations"] == [["migration"]]
    assert "continue-on-error" not in step
    assert names.index(SHUTDOWN) < names.index(name) < names.index(ZAP)
    makefile = (REPO / "Makefile").read_text(encoding="utf-8")
    recipe = makefile.split("\nkind-migration-test:\n", 1)[1].split("\n\n", 1)[0]
    assert "tests/k8s/test_migrations.py" in recipe
    shutdown = makefile.split("\nkind-shutdown-test:\n", 1)[1].split("\n\n", 1)[0]
    assert "tests/k8s/test_graceful_shutdown.py" in shutdown  # not the whole directory


FIRST_INSTALL = "test_a_failed_first_install_then_a_retry_succeeds_with_no_manual_cleanup"
MIGRATIONS_MODULE = "tests/k8s/test_migrations.py"


def test_the_failed_first_install_runs_in_its_own_floor_group_after_the_migration_lifecycle() -> (
    None
):
    names = _names()
    name = next(n for n in names if n.startswith("Failed first install"))
    step = _step(name)
    assert step["run"] == "make kind-first-install-test"
    assert step["if"] == "contains(matrix.suites, 'first-install')"
    assert step["timeout-minutes"] == 15  # noqa: PLR2004
    assert "continue-on-error" not in step
    assert set(step) <= {"name", "if", "timeout-minutes", "run"}, step
    assert names.index(name) == names.index(_step_named("Migration lifecycle")["name"]) + 1
    assert _where("first-install") == {("floor", "first-install")}
    assert [e["suites"] for e in _entries() if e["group"] == "first-install"] == [["first-install"]]
    groups = [e["group"] for e in _entries() if e["leg"] == "floor"]
    assert groups.index("first-install") == groups.index("migrations") + 1
    assert _step_named("Migration lifecycle")["timeout-minutes"] == 20  # noqa: PLR2004


def _step_named(prefix: str) -> dict[str, Any]:
    return next(s for s in _kind()["steps"] if s.get("name", "").startswith(prefix))


def test_the_migration_target_deselects_exactly_the_node_the_first_install_target_runs() -> None:
    """No migration test can be dropped silently: the two targets split the module's tests."""
    lifecycle = _recipe("kind-migration-test")
    single = _recipe("kind-first-install-test")
    deselected = re.findall(r"--deselect (\S+)", lifecycle)
    ran = re.findall(r"(tests/k8s/test_migrations\.py\S*)", single)
    assert deselected == [f"{MIGRATIONS_MODULE}::{FIRST_INSTALL}"]
    assert ran == deselected
    assert f"{MIGRATIONS_MODULE}\n" not in single
    assert f"{MIGRATIONS_MODULE} " in lifecycle
    tree = ast.parse((REPO / MIGRATIONS_MODULE).read_text(encoding="utf-8"))
    tests = [
        n.name for n in tree.body if isinstance(n, ast.FunctionDef) and n.name.startswith("test_")
    ]
    assert FIRST_INSTALL in tests
    for recipe in (lifecycle, single):
        assert "-x" in recipe.split()
        assert '-o addopts=""' in recipe
    makefile = (REPO / "Makefile").read_text(encoding="utf-8")
    assert re.search(r"^\s+kind-.*\bkind-first-install-test\b", makefile, re.MULTILINE)
    assert '\n\t@echo "  kind-first-install-test ' in makefile


def test_the_admission_test_runs_on_each_leg_after_the_shutdown_check() -> None:
    """Blocking, one group of each leg, after the steps that check the main release, before ZAP;
    its own make target."""
    names = _names()
    name = next(n for n in names if n.startswith("Image admission"))
    step = _step(name)
    assert step["run"] == "make kind-admission-test"
    assert step["if"] == "contains(matrix.suites, 'admission')"
    assert _where("admission") == {("floor", "compat"), ("newest", "live")}
    assert "continue-on-error" not in step
    assert "timeout-minutes" in step  # its own, inside the job's
    assert names.index(SHUTDOWN) < names.index(name) < names.index(ZAP)
    makefile = (REPO / "Makefile").read_text(encoding="utf-8")
    recipe = makefile.split("\nkind-admission-test:\n", 1)[1].split("\n\n", 1)[0]
    assert "tests/k8s/test_admission.py" in recipe
    dump = _step("Show the cluster state")["run"]
    assert "deploy/kyverno-admission-controller" in dump
    assert "imagevalidatingpolicies" in dump
    install = _step("Install the pinned tools")["run"]
    assert " cosign " in install
    assert "kyverno-chart" in install


# What marks a kind test module that starts the throwaway registry or pushes to it.
PUSHES = re.compile(r'docker push|push_from_node|push_release_images|registry\(|\("push"')


def _registry_pushers() -> list[Path]:
    """Every tests/k8s module that starts fst-registry or pushes (derived, so none is missed)."""
    return [
        p for p in sorted((REPO / "tests" / "k8s").glob("*.py")) if PUSHES.search(p.read_text())
    ]


def test_the_registry_tests_have_no_identity_login_or_secret() -> None:
    """The test-only exception to the image-ops rule (CONVENTIONS.md, 5): the kind tests push to a
    loopback throwaway registry (and the admission test signs with a key the job generates), so no
    module that starts it or pushes, and no step that runs one, needs an OIDC token, a registry
    login or a secret."""
    job = _kind()
    assert "id-token" not in job["permissions"]
    for prefix in (
        "Image admission",
        "Deploy script",
        "Pull request previews",
        "Migration lifecycle",
        "Failed first install",
        "Live drift",
    ):
        step = _step(next(n for n in _names() if n.startswith(prefix)))
        assert set(step) <= {"name", "if", "timeout-minutes", "run"}, step  # no env, no action
        assert "${{" not in step["run"], step  # no secret or token reaches it
    pushers = _registry_pushers()
    assert {
        "_kube.py",
        "test_admission.py",
        "test_deploy_env.py",
        "test_drift.py",
        "test_migrations.py",
        "test_previews.py",
    } <= {p.name for p in pushers}
    for path in pushers:
        test = path.read_text(encoding="utf-8")
        for word in (
            "docker login",
            '"login"',
            "id-token",
            "ACTIONS_ID_TOKEN",
            "${{",  # no workflow expression (a secret, a token)
            "GITHUB_TOKEN",
        ):
            assert word not in test, f"{path.name}: {word}"
    kube = (REPO / "tests" / "k8s" / "_kube.py").read_text(encoding="utf-8")
    published = re.findall(r'"-p", "([^"]+)"', kube)
    assert published == ["127.0.0.1::5000"], published  # the registry on the loopback only
    rules = (REPO / "CONVENTIONS.md").read_text(encoding="utf-8")
    assert "wiki/admission-control.md#proven-on-kind" in rules
    # The rule names this test as the list of the kind tests that push, rather than naming them.
    assert "test_the_registry_tests_have_no_identity_login_or_secret" in rules


def _recipe(target: str) -> str:
    makefile = (REPO / "Makefile").read_text(encoding="utf-8")
    return makefile.split(f"\n{target}:\n", 1)[1].split("\n\n", 1)[0]


def test_the_csp_report_test_runs_after_playwright_is_installed_with_its_own_timeout() -> None:
    names = _names()
    name = next(n for n in names if n.startswith("CSP reports"))
    assert names.index("Download the Playwright browser") < names.index(name)
    assert "timeout-minutes" in _step(name)
    assert "tests/k8s/test_csp_report.py" in _recipe("kind-csp-report-test")
    # The main release stays as the kind values configure it (the live suites pin its exact CSP):
    # the test turns cspReporting on for its own run and rolls the release back.
    script = (REPO / "scripts" / "kind-deploy.sh").read_text(encoding="utf-8")
    assert "cspReporting" not in script
    module = (REPO / "tests" / "k8s" / "test_csp_report.py").read_text(encoding="utf-8")
    assert 'upgraded("--set", "cspReporting.enabled=true")' in module


def test_every_kind_make_step_has_its_own_timeout() -> None:
    steps = [s for s in _kind()["steps"] if s.get("run", "").startswith("make kind-")]
    assert len(steps) >= 9, [s["name"] for s in steps]  # noqa: PLR2004
    for step in steps:
        assert isinstance(step.get("timeout-minutes"), int), step["name"]
        assert step["timeout-minutes"] < _kind()["timeout-minutes"], step["name"]


def test_the_tracing_and_redis_test_runs_in_the_operations_group_after_the_shutdown_check() -> None:
    """Blocking, after the steps that check the main release, before ZAP; its own make target, its
    own timeout, and its collector's and Redis's logs in the failure dump."""
    names = _names()
    name = next(n for n in names if n.startswith("Tracing and Redis"))
    step = _step(name)
    assert step["run"] == "make kind-tracing-redis-test"
    assert step["if"] == "contains(matrix.suites, 'tracing-redis')"
    assert _where("tracing-redis") == {("newest", "operations")}
    assert "continue-on-error" not in step
    assert "timeout-minutes" in step
    assert set(step) <= {"name", "if", "timeout-minutes", "run"}, step  # no env, no secret
    assert names.index(SHUTDOWN) < names.index(name) < names.index(ZAP)
    assert "tests/k8s/test_tracing_redis.py" in _recipe("kind-tracing-redis-test")
    dump = _step("Show the cluster state")["run"]
    assert "fst-otel-collector fst-redis" in dump
    assert '-n "${release}-feat-local"' in dump
    assert "lib_project_name" in dump


def test_the_deploy_script_test_runs_in_the_deploy_group_after_the_shutdown_check() -> None:
    """Blocking, after the steps that check the main release, before ZAP; its own make target and
    timeout, no env, action or secret (its registry is the loopback throwaway one)."""
    names = _names()
    name = next(n for n in names if n.startswith("Deploy script"))
    step = _step(name)
    assert step["run"] == "make kind-deploy-env-test"
    assert step["if"] == "contains(matrix.suites, 'deploy-env')"
    assert _where("deploy-env") == {("newest", "deploy")}
    assert "continue-on-error" not in step
    assert set(step) <= {"name", "if", "timeout-minutes", "run"}, step
    assert names.index(SHUTDOWN) < names.index(name) < names.index(ZAP)
    assert "tests/k8s/test_deploy_env.py" in _recipe("kind-deploy-env-test")


def test_the_preview_test_runs_in_the_deploy_group_after_the_deploy_script_test() -> None:
    """Blocking, after the deploy script test (the path it shares) and the steps that check the main
    release, before ZAP; its own make target and timeout, no env, action or secret."""
    names = _names()
    name = next(n for n in names if n.startswith("Pull request previews"))
    step = _step(name)
    assert step["run"] == "make kind-preview-test"
    assert step["if"] == "contains(matrix.suites, 'previews')"
    assert _where("previews") == _where("deploy-env")
    assert _leg_suites("newest").index("deploy-env") < _leg_suites("newest").index("previews")
    assert "continue-on-error" not in step
    assert set(step) <= {"name", "if", "timeout-minutes", "run"}, step
    deploy_script = next(n for n in names if n.startswith("Deploy script"))
    assert names.index(SHUTDOWN) < names.index(deploy_script) < names.index(name) < names.index(ZAP)
    assert "tests/k8s/test_previews.py" in _recipe("kind-preview-test")


def test_the_external_secrets_test_runs_in_the_operations_group_after_the_shutdown_check() -> None:
    """Blocking, after the steps that check the main release, before ZAP; its own make target and
    timeout, no env, action or secret; the pinned operator chart installed with the tools."""
    names = _names()
    name = next(n for n in names if n.startswith("External Secrets"))
    step = _step(name)
    assert step["run"] == "make kind-external-secrets-test"
    assert step["if"] == "contains(matrix.suites, 'external-secrets')"
    assert _where("external-secrets") == {("newest", "operations")}
    assert "continue-on-error" not in step
    assert set(step) <= {"name", "if", "timeout-minutes", "run"}, step
    assert "timeout-minutes" in step
    assert names.index(SHUTDOWN) < names.index(name) < names.index(ZAP)
    assert "tests/k8s/test_external_secrets.py" in _recipe("kind-external-secrets-test")
    assert "tests/k8s/test_external_secrets_switch.py" in _recipe("kind-external-secrets-test")
    assert "external-secrets-chart" in _step("Install the pinned tools")["run"]


ESO_TEST = REPO / "tests" / "k8s" / "test_external_secrets.py"
ESO_SWITCH_TEST = REPO / "tests" / "k8s" / "test_external_secrets_switch.py"
ESO_VALUES = REPO / "deploy" / "external-secrets" / "external-secrets-values.yaml"


def test_the_operator_processes_no_cluster_store_and_keeps_stores_out_of_edit_and_admin() -> None:
    """A deployer may write ExternalSecrets: one that names a ClusterSecretStore must be skipped,
    and no namespace role may create a store (the guide and the kind test install these values)."""
    values = yaml.safe_load(ESO_VALUES.read_text(encoding="utf-8"))
    assert values["processClusterStore"] is False
    assert values["rbac"] == {"aggregateToEdit": False, "aggregateToAdmin": False}


@pytest.mark.parametrize("test_file", [ESO_TEST, ESO_SWITCH_TEST], ids=lambda p: p.name)
def test_the_external_secrets_test_never_asserts_on_a_secret_value(test_file: Path) -> None:
    """pytest's assertion rewriting prints both sides of a failed comparison: a comparison that
    holds a secret value is computed first, and the assert takes the boolean."""
    secret_names = {"values", "other_value", "secret_data", "password", "BEFORE"}
    tree = ast.parse(test_file.read_text(encoding="utf-8"))
    offending = []
    for node in ast.walk(tree):
        if isinstance(node, ast.Assert) and isinstance(node.test, ast.Compare):
            names = {
                n.attr if isinstance(n, ast.Attribute) else getattr(n, "id", None)
                for n in ast.walk(node.test)
            }
            subs = {
                n.slice.value
                for n in ast.walk(node.test)
                if isinstance(n, ast.Subscript) and isinstance(n.slice, ast.Constant)
            }
            if names & secret_names or subs & {"password", "DB_PASSWORD"}:
                offending.append(node.lineno)
    offending += _negated_objects(tree)
    assert offending == [], f"asserts that would print a secret value, lines {sorted(offending)}"


def _is_bool(node: ast.expr | None) -> bool:
    """bool(...): a call whose result is a boolean, safe to assert on."""
    return isinstance(node, ast.Call) and isinstance(node.func, ast.Name) and node.func.id == "bool"


def _negated_objects(tree: ast.AST) -> list[int]:
    """`assert not <call>` and `assert not <name bound to a call>`: on failure pytest prints the
    object the call returned (a Secret's JSON, data and all). Only bool(...) is a safe operand."""
    found = []
    for func in ast.walk(tree):
        if not isinstance(func, ast.FunctionDef | ast.AsyncFunctionDef):
            continue
        bound = {
            t.id: n.value
            for n in ast.walk(func)
            if isinstance(n, ast.Assign)
            for t in n.targets
            if isinstance(t, ast.Name)
        }
        for node in ast.walk(func):
            if not (
                isinstance(node, ast.Assert)
                and isinstance(node.test, ast.UnaryOp)
                and isinstance(node.test.op, ast.Not)
            ):
                continue
            operand = node.test.operand
            if isinstance(operand, ast.Name):
                operand = bound.get(operand.id, operand)
            if isinstance(operand, ast.Call) and not _is_bool(operand):
                found.append(node.lineno)
    return found


def test_the_drift_test_runs_in_the_operations_group_after_the_deploy_script_test() -> None:
    """Blocking, after the deploy script test (the path it shares) and the steps that check the main
    release, before ZAP; its own make target and timeout, no env, action or secret."""
    names = _names()
    name = next(n for n in names if n.startswith("Live drift"))
    step = _step(name)
    assert step["run"] == "make kind-drift-test"
    assert step["if"] == "contains(matrix.suites, 'drift')"
    assert _where("drift") == {("newest", "operations")}
    assert "continue-on-error" not in step
    assert set(step) <= {"name", "if", "timeout-minutes", "run"}, step
    deploy_script = next(n for n in names if n.startswith("Deploy script"))
    assert names.index(SHUTDOWN) < names.index(deploy_script) < names.index(name) < names.index(ZAP)
    assert "tests/k8s/test_drift.py" in _recipe("kind-drift-test")
