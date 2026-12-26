"""What the shared CI's kind job runs from here: its path filter, the make targets and the tests
under tests/k8s. The job itself is the shared CI's."""

from __future__ import annotations

import ast
import re
from pathlib import Path

import pytest
import yaml

from tests.supply_chain._changes import outputs_for
from tests.supply_chain._workflows import REPO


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


def test_the_shared_ci_has_its_zap_target() -> None:
    """The shared CI's kind job runs `make ci-kind-dast` and hands it its own scan in DAST_SCAN."""
    makefile = (REPO / "Makefile").read_text(encoding="utf-8")
    recipe = makefile.split("\nci-kind-dast:\n", 1)[1].split("\n\n", 1)[0]
    assert recipe == '\tscripts/ci/kind-forward.sh bash "$$DAST_SCAN"'


FIRST_INSTALL = "test_a_failed_first_install_then_a_retry_succeeds_with_no_manual_cleanup"
MIGRATIONS_MODULE = "tests/k8s/test_migrations.py"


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
    module that starts it or pushes needs an OIDC token, a registry
    login or a secret."""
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
