# Adaptable service template (see wiki/getting-started.md)
"""The one-time admin bootstrap (scripts/k8s-bootstrap.sh, infra/k8s/bootstrap); the chart's side.

The chart creates no namespace by default (namespaces.create: false) and carries no ResourceQuota or
LimitRange. The bootstrap creates the namespaces on the restricted Pod Security profile, the quota
and the LimitRange, and a least-privilege deployer Role per namespace. The deployer's resource set
is derived from the chart here, so a kind added to the chart fails this test until the Role has it.
"""

from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
from pathlib import Path
from typing import Any

import pytest
import yaml

from tests.backend.test_chart_monitoring import APP_GROUPS
from tests.backend.test_chart_pod_security import ALL_ON, VALUES_FILES
from tests.backend.test_chart_production_guard import (
    CHART,
    IDENTITY,
    ROOT,
    find_helm,
    require_helm,
    values_args,
)
from tests.supply_chain._script_text import normal
from tests.utils.chart_library import library_files, merged_values
from tests.utils.secret_store import OPENBAO_SERVER, openbao_dev_values
from tests.utils.template_tree import project_name

PROJECT_NAME = project_name(ROOT)
SCRIPT = ROOT / "scripts" / "k8s-bootstrap.sh"
BOOTSTRAP = ROOT / "infra" / "k8s" / "bootstrap"
ENVS = ["dev", "qa", "prod", "local"]
# The pull request previews' environment too (one namespace, a release per pull request).
BOOTSTRAP_ENVS = [*ENVS, "preview"]
PSS_LABELS = {
    f"pod-security.kubernetes.io/{mode}{suffix}": value
    for mode in ("enforce", "audit", "warn")
    for suffix, value in (("", "restricted"), ("-version", "v1.34"))
}
HELM_VERBS = {"get", "list", "watch", "create", "update", "patch", "delete"}
BOOTSTRAP_NAME = "bootstrap-deployer"

# Kind -> (apiGroup, resource). A kind the chart renders that is missing here fails the test: add it
# here AND to the deployer Role (deployer-rbac.yaml of the chart tenant).
KIND_TO_RESOURCE = {
    "ConfigMap": ("", "configmaps"),
    "Secret": ("", "secrets"),
    "Service": ("", "services"),
    "ServiceAccount": ("", "serviceaccounts"),
    "PersistentVolumeClaim": ("", "persistentvolumeclaims"),
    "Deployment": ("apps", "deployments"),
    "StatefulSet": ("apps", "statefulsets"),
    "Job": ("batch", "jobs"),
    "CronJob": ("batch", "cronjobs"),
    "HorizontalPodAutoscaler": ("autoscaling", "horizontalpodautoscalers"),
    "PodDisruptionBudget": ("policy", "poddisruptionbudgets"),
    "NetworkPolicy": ("networking.k8s.io", "networkpolicies"),
    "Ingress": ("networking.k8s.io", "ingresses"),
    "HTTPRoute": ("gateway.networking.k8s.io", "httproutes"),
    "HealthCheckPolicy": ("networking.gke.io", "healthcheckpolicies"),
    "GCPBackendPolicy": ("networking.gke.io", "gcpbackendpolicies"),
    "ServiceMonitor": ("monitoring.coreos.com", "servicemonitors"),
    "PodMonitoring": ("monitoring.googleapis.com", "podmonitorings"),
    "Rules": ("monitoring.googleapis.com", "rules"),
    "PrometheusRule": ("monitoring.coreos.com", "prometheusrules"),
    "ExternalSecret": ("external-secrets.io", "externalsecrets"),
    "Role": ("rbac.authorization.k8s.io", "roles"),
    "RoleBinding": ("rbac.authorization.k8s.io", "rolebindings"),
}
# Helm stores each release revision as a Secret in the release namespace.
HELM_RELEASE_SECRETS = {("", "secrets")}
# The deploy-ops rights beyond the chart's kinds, each with its user. Pinned exactly, and no exec.
DEPLOY_CHECKS = {
    "app": {
        # helm --wait reads a Deployment's ReplicaSets and Pods; deploy-verify.sh lists Pods.
        ("", "pods"): {"get", "list", "watch"},
        ("apps", "replicasets"): {"get", "list", "watch"},
        # migration-job-lib.sh prints the migration Job's logs on a failed deploy.
        ("", "pods/log"): {"get"},
        # migration-job-lib.sh prints a failed migration Job's events and its Pods' (list only).
        ("", "events"): {"list"},
        # deploy-env.sh's smoke test and deploy-verify.sh's health checks port-forward.
        ("", "pods/portforward"): {"create"},
    },
    # helm --wait reads a StatefulSet's Pods.
    "db": {("", "pods"): {"get", "list", "watch"}},
}
DEPLOY_ENV = ROOT / "scripts" / "ci" / "deploy-env.sh"
DEPLOY_OPS = ROOT / ".github" / "workflows" / "deploy-ops.yml"
K8S_ENV = ROOT / "scripts" / "k8s-env.sh"
# Secrets in the app namespace that neither Helm nor the chart creates: an image pull secret, an
# edge TLS secret and a database CA secret (wiki/gke-cluster-setup.md, values.yaml).
SECRET_HEADROOM = 3


@pytest.fixture(scope="module")
def helm() -> str:
    return require_helm(find_helm(), ci=bool(os.environ.get("CI")))


def _docs(text: str) -> list[dict[str, Any]]:
    return [d for d in yaml.safe_load_all(text) if d]


def chart(helm: str, *args: str, release: str = "svc", ns: str = "svc-dev") -> list[dict[str, Any]]:
    result = subprocess.run(
        [helm, "template", release, str(CHART), *IDENTITY, "-n", ns, *args],
        capture_output=True,
        text=True,
        check=False,
    )
    assert result.returncode == 0, result.stderr
    return _docs(result.stdout)


def run_bootstrap(helm: str, *args: str) -> subprocess.CompletedProcess[str]:
    env = {**os.environ, "PATH": f"{Path(helm).parent}{os.pathsep}{os.environ['PATH']}"}
    return subprocess.run(
        ["bash", str(SCRIPT), *args],  # noqa: S607 - bash from PATH, as an admin runs it
        capture_output=True,
        text=True,
        check=False,
        env=env,
    )


def bootstrap(helm: str, *args: str) -> list[dict[str, Any]]:
    result = run_bootstrap(helm, *args)
    assert result.returncode == 0, result.stderr
    return _docs(result.stdout)


def test_a_template_of_your_own_with_the_app_role_names_stays_out(
    helm: str, tmp_path: Path
) -> None:
    for part in ("scripts", "infra/k8s/bootstrap", "charts/app"):
        shutil.copytree(ROOT / part, tmp_path / part, ignore=shutil.ignore_patterns("tests"))
    shutil.copy(ROOT / "project.yaml", tmp_path / "project.yaml")
    (tmp_path / "charts/app/templates/own.yaml").write_text(
        "".join(
            f"---\napiVersion: rbac.authorization.k8s.io/v1\nkind: {kind}\n"
            f"metadata:\n  name: own-{end}\n"
            for kind, end in (("Role", "role"), ("RoleBinding", "binding"))
        ),
        "utf-8",
    )
    env = {**os.environ, "PATH": f"{Path(helm).parent}{os.pathsep}{os.environ['PATH']}"}
    done = subprocess.run(
        ["bash", str(tmp_path / "scripts/k8s-bootstrap.sh"), "dev"],  # noqa: S607 - as above
        capture_output=True,
        text=True,
        check=False,
        env=env,
    )
    assert done.returncode == 0, done.stderr
    assert done.stdout == run_bootstrap(helm, "dev").stdout


def _one(docs: list[dict[str, Any]], kind: str, ns: str | None = None) -> dict[str, Any]:
    found = [
        d
        for d in docs
        if d["kind"] == kind and (ns is None or d["metadata"].get("namespace") == ns)
    ]
    assert len(found) == 1, (kind, ns, found)
    return found[0]


# ---- The chart ---------------------------------------------------------------------------------


@pytest.mark.parametrize("values", VALUES_FILES)
def test_the_chart_creates_no_namespace_quota_or_limitrange_by_default(
    helm: str, values: str
) -> None:
    kinds = {d["kind"] for d in chart(helm, *values_args(values), *ALL_ON)}
    assert not kinds & {"Namespace", "ResourceQuota", "LimitRange"}


def test_namespaces_create_true_renders_both_namespaces_restricted_and_kept(helm: str) -> None:
    docs = chart(helm, "-f", str(CHART / "values.dev.yaml"), "--set", "namespaces.create=true")
    namespaces = {d["metadata"]["name"]: d["metadata"] for d in docs if d["kind"] == "Namespace"}
    assert set(namespaces) == {"svc-dev", "svc-dev-db"}
    for meta in namespaces.values():
        assert PSS_LABELS.items() <= meta["labels"].items()
        # Switching create off later must not make Helm delete a namespace and everything in it.
        assert meta["annotations"]["helm.sh/resource-policy"] == "keep"


def test_values_and_schema_carry_no_quota_or_limitrange_and_create_defaults_false() -> None:
    values = merged_values()
    schema = json.loads((CHART / "values.schema.json").read_text())
    assert "quota" not in values
    assert "limitRange" not in values
    assert not {"quota", "limitRange"} & set(schema["properties"])
    assert values["namespaces"]["create"] is False
    assert schema["properties"]["namespaces"]["properties"]["create"] == {"type": "boolean"}
    templates = [name for name in library_files() if name.startswith("templates/")]
    assert templates
    assert not [n for n in templates if "resourcequota" in n or "limitrange" in n]


# ---- The bootstrap render ----------------------------------------------------------------------


@pytest.mark.parametrize("env", BOOTSTRAP_ENVS)
def test_the_bootstrap_renders_restricted_namespaces(helm: str, env: str) -> None:
    docs = bootstrap(helm, env)
    namespaces = {
        d["metadata"]["name"]: d["metadata"]["labels"] for d in docs if d["kind"] == "Namespace"
    }
    app = f"{PROJECT_NAME}-{env}"
    in_cluster_db = env != "prod"
    assert set(namespaces) == ({app, f"{app}-db"} if in_cluster_db else {app})
    for labels in namespaces.values():
        assert PSS_LABELS.items() <= labels.items()
        assert labels["environment"] == env
    # db-network-policy.yaml selects the app namespace by this label: app-ns, or the preview's own.
    assert namespaces[app]["tier"] == ("preview-app" if env == "preview" else "app-ns")
    if in_cluster_db:
        assert namespaces[f"{app}-db"]["tier"] == "db"
    for d in docs:
        annotations = d["metadata"].get("annotations") or {}
        assert not [a for a in annotations if a.startswith("meta.helm.sh/")], (
            "the admin applies it; no Helm release owns it"
        )


def test_the_db_namespace_follows_the_flags(helm: str) -> None:
    names = {
        d["metadata"]["name"] for d in bootstrap(helm, "prod", "--db") if d["kind"] == "Namespace"
    }
    assert names == {f"{PROJECT_NAME}-prod", f"{PROJECT_NAME}-prod-db"}
    docs = bootstrap(helm, "dev", "--no-db", "--release", "acme", "--namespace", "team-a")
    assert {d["metadata"]["namespace"] for d in docs if "namespace" in d["metadata"]} == {"team-a"}
    assert [d["metadata"]["name"] for d in docs if d["kind"] == "Namespace"] == ["team-a"]


@pytest.mark.parametrize("args", [(), ("staging",), ("dev", "--bogus"), ("dev", "--release")])
def test_the_script_refuses_bad_arguments(helm: str, args: tuple[str, ...]) -> None:
    result = run_bootstrap(helm, *args)
    assert result.returncode != 0
    assert result.stdout == ""


@pytest.mark.parametrize("env", ENVS)
def test_the_quota_and_limitrange_keep_the_chart_defaults_without_cpu_limits(
    helm: str, env: str
) -> None:
    docs = bootstrap(helm, env)
    app = f"{PROJECT_NAME}-{env}"
    quota = _one(docs, "ResourceQuota", app)["spec"]["hard"]
    assert quota == {
        "requests.cpu": "6",
        "requests.memory": "27Gi",
        "limits.memory": "27Gi",
        "pods": "30",
        "services": "10",
        "persistentvolumeclaims": "5",
        "configmaps": "10",
        "secrets": "15",
    }
    limits = _one(docs, "LimitRange", app)["spec"]["limits"]
    container = next(item for item in limits if item["type"] == "Container")
    pod = next(item for item in limits if item["type"] == "Pod")
    # A LimitRange max with no default becomes the default limit, so CPU appears in neither.
    assert container["default"] == {"memory": "512Mi"}
    assert container["defaultRequest"] == {"cpu": "100m", "memory": "128Mi"}
    assert container["max"] == {"memory": "2Gi"}
    assert container["min"] == {"cpu": "50m", "memory": "64Mi"}
    assert pod["max"] == {"memory": "4Gi"}
    assert not [
        d
        for d in docs
        if d["kind"] in {"ResourceQuota", "LimitRange"} and d["metadata"]["namespace"] != app
    ]


def test_only_the_preview_database_namespace_has_a_quota_and_limitrange(helm: str) -> None:
    """A pull request reaches the preview deployer, so its database namespace is bounded too; with
    no database namespace (--no-db), neither renders."""
    db = f"{PROJECT_NAME}-preview-db"
    docs = bootstrap(helm, "preview")
    assert _one(docs, "ResourceQuota", db)["spec"]["hard"]
    assert _one(docs, "LimitRange", db)["spec"]["limits"]
    no_db = bootstrap(helm, "preview", "--no-db")
    assert not [d for d in no_db if d["metadata"].get("namespace") == db]
    defaults = _merged(BOOTSTRAP / "values.yaml")
    assert defaults["dbQuota"] == {}
    assert defaults["dbLimitRange"] == {}


# ---- The default deny --------------------------------------------------------------------------

DENY_ALL = {"podSelector": {}, "policyTypes": ["Ingress", "Egress"]}


def _policies(docs: list[dict[str, Any]]) -> dict[str, tuple[str, dict[str, Any]]]:
    """namespace -> (name, spec) of the bootstrap's NetworkPolicies, one a namespace."""
    found = [d for d in docs if d["kind"] == "NetworkPolicy"]
    out = {d["metadata"]["namespace"]: (d["metadata"]["name"], d["spec"]) for d in found}
    assert len(out) == len(found), found
    return out


@pytest.mark.parametrize("env", BOOTSTRAP_ENVS)
def test_every_namespace_denies_all_traffic_by_default(helm: str, env: str) -> None:
    docs = bootstrap(helm, env)
    namespaces = [d["metadata"]["name"] for d in docs if d["kind"] == "Namespace"]
    assert _policies(docs) == dict.fromkeys(namespaces, ("default-deny", DENY_ALL))
    for d in docs:
        if d["kind"] == "NetworkPolicy":
            assert d["metadata"]["labels"]["app.kubernetes.io/component"] == "bootstrap"


def test_default_deny_false_renders_no_policy(helm: str, tmp_path: Path) -> None:
    values = tmp_path / "values.yaml"
    values.write_text("defaultDeny: false\n")
    assert _policies(bootstrap(helm, "dev", "--values", str(values))) == {}


@pytest.mark.parametrize("values", VALUES_FILES)
def test_the_app_chart_always_denies_by_default_itself(helm: str, values: str) -> None:
    """So the bootstrap's policy in the app namespace changes nothing while a release is installed
    (policies add up, and this one allows nothing), and the chart has no switch to check against."""
    docs = chart(helm, *values_args(values), *ALL_ON)
    deny = [d for d in docs if d["metadata"]["name"] == "svc-default-deny"]
    assert [(d["metadata"]["namespace"], d["spec"]) for d in deny] == [("svc-dev", DENY_ALL)]


# ---- The deployer RBAC -------------------------------------------------------------------------


def _rules(role: dict[str, Any]) -> dict[tuple[str, str], set[str]]:
    """(apiGroup, resource) -> verbs. The deployer's rules never name resources."""
    out: dict[tuple[str, str], set[str]] = {}
    for rule in role["rules"]:
        assert not rule.get("resourceNames"), rule
        for group in rule["apiGroups"]:
            for res in rule["resources"]:
                out.setdefault((group, res), set()).update(rule["verbs"])
    return out


def _deployer(docs: list[dict[str, Any]], ns: str) -> dict[str, Any]:
    roles = [
        d
        for d in docs
        if d["kind"] == "Role"
        and d["metadata"]["name"] == BOOTSTRAP_NAME
        and d["metadata"]["namespace"] == ns
    ]
    assert len(roles) == 1, ns
    return roles[0]


def _merged(*files: Path) -> dict[str, Any]:
    """The bootstrap's values as its chart tenant sees them: the files' keys below ``tenant:``."""
    out: dict[str, Any] = {}
    for f in files:
        _deep_merge(out, yaml.safe_load(f.read_text())["tenant"])
    return out


def _deep_merge(into: dict[str, Any], top: dict[str, Any]) -> None:
    for k, v in top.items():
        if isinstance(v, dict) and isinstance(into.get(k), dict):
            _deep_merge(into[k], v)
        else:
            into[k] = v


def chart_resources(helm: str, release: str, ns: str) -> dict[str, set[tuple[str, str]]]:
    """The (apiGroup, resource) set the chart renders per namespace, in every values file/option."""
    out: dict[str, set[tuple[str, str]]] = {"app": set(), "db": set()}
    for values in VALUES_FILES:
        for args in (
            (),
            ALL_ON,
            # Google Managed Prometheus: a PodMonitoring and a namespaced Rules object.
            (*ALL_ON, "--set", "monitoring.flavour=gmp"),
            (
                *ALL_ON,
                "--set",
                "edge.mode=ingress",
                "--set-json",
                'edge.namespaceSelector={"kubernetes.io/metadata.name":"x"}',
            ),
        ):
            for d in chart(helm, *values_args(values), *args, release=release, ns=ns):
                kind = d["kind"]
                assert kind in KIND_TO_RESOURCE, (
                    f"{kind}: add it to KIND_TO_RESOURCE and the deployer Role"
                )
                group, resource = KIND_TO_RESOURCE[kind]
                api_group = d["apiVersion"].rpartition("/")[0]
                assert api_group == group, (kind, d["apiVersion"])
                where = {ns: "app", f"{ns}-db": "db"}[d["metadata"]["namespace"]]
                out[where].add((group, resource))
    return out


@pytest.mark.parametrize("release", [PROJECT_NAME, "svc"])
def test_the_deployer_role_covers_exactly_what_the_chart_renders(helm: str, release: str) -> None:
    ns = f"{release}-dev"
    derived = chart_resources(helm, release, ns)
    assert {
        "HTTPRoute",
        "Ingress",
        "HealthCheckPolicy",
        "ServiceMonitor",
        "PodMonitoring",
        "Rules",
        "StatefulSet",
        "CronJob",
    } <= {k for k, v in KIND_TO_RESOURCE.items() if v in derived["app"] | derived["db"]}
    # The app's Role and RoleBinding come from the bootstrap (rbac.create false), never the deploy.
    for found in derived.values():
        assert not [k for k in found if k[0] == "rbac.authorization.k8s.io"], (
            "the chart rendered RBAC by default: gate it on rbac.create"
        )
    docs = bootstrap(helm, "dev", "--release", release)
    for where, namespace in (("app", ns), ("db", f"{ns}-db")):
        managed = derived[where] | (HELM_RELEASE_SECRETS if where == "app" else set())
        expected = {k: set(HELM_VERBS) for k in managed}
        for key, verbs in DEPLOY_CHECKS[where].items():
            expected[key] = expected.get(key, set()) | verbs
        assert _rules(_deployer(docs, namespace)) == expected, where


@pytest.mark.parametrize("env", BOOTSTRAP_ENVS)
def test_the_deployer_never_gets_wildcards_escalation_rbac_or_namespace_rights(
    helm: str, env: str
) -> None:
    docs = bootstrap(helm, env)
    roles = [d for d in docs if d["kind"] == "Role" and d["metadata"]["name"] == BOOTSTRAP_NAME]
    assert len(roles) == len([d for d in docs if d["kind"] == "Namespace"])
    for role in roles:
        for rule in role["rules"]:
            assert "*" not in rule["verbs"] + rule["resources"] + rule["apiGroups"]
            assert not {"escalate", "bind", "impersonate"} & set(rule["verbs"])
            assert not {"namespaces", "resourcequotas", "limitranges"} & set(rule["resources"])
            assert "rbac.authorization.k8s.io" not in rule["apiGroups"]
    # The chart never uses the bootstrap's names.
    for values in VALUES_FILES:
        names = {d["metadata"]["name"] for d in chart(helm, *values_args(values), *ALL_ON)}
        assert BOOTSTRAP_NAME not in names


def _norm(doc: dict[str, Any]) -> dict[str, Any]:
    """A manifest without what only says where it came from."""
    meta = {k: v for k, v in doc["metadata"].items() if k != "annotations"}
    return {**doc, "metadata": meta}


@pytest.mark.parametrize("env", BOOTSTRAP_ENVS)
def test_the_bootstraps_app_rbac_is_the_charts_own_render(helm: str, env: str) -> None:
    docs = bootstrap(helm, env)
    app = f"{PROJECT_NAME}-{env}"
    rendered = chart(
        helm,
        "-f",
        str(CHART / f"values.{env}.yaml"),
        "--set",
        "rbac.create=true",
        release=PROJECT_NAME,
        ns=app,
    )
    expected = sorted(
        (_norm(d) for d in rendered if d["kind"] in {"Role", "RoleBinding"}),
        key=lambda d: d["kind"],
    )
    assert [d["kind"] for d in expected] == ["Role", "RoleBinding"]
    got = sorted(
        (
            _norm(d)
            for d in docs
            if d["kind"] in {"Role", "RoleBinding"} and d["metadata"]["name"] != BOOTSTRAP_NAME
        ),
        key=lambda d: d["kind"],
    )
    assert got == expected


@pytest.mark.parametrize("values", VALUES_FILES)
def test_with_rbac_create_false_the_chart_renders_no_role(helm: str, values: str) -> None:
    kinds = {d["kind"] for d in chart(helm, *values_args(values), *ALL_ON)}
    assert not kinds & {"Role", "RoleBinding"}
    on = chart(helm, *values_args(values), "--set", "rbac.create=true")
    assert {"Role", "RoleBinding"} <= {d["kind"] for d in on}
    schema = json.loads((CHART / "values.schema.json").read_text())
    assert schema["properties"]["rbac"]["properties"]["create"] == {"type": "boolean"}
    assert merged_values()["rbac"]["create"] is False


@pytest.mark.parametrize("env", BOOTSTRAP_ENVS)
def test_each_namespace_binds_the_configured_deployer(helm: str, env: str) -> None:
    docs = bootstrap(helm, env)
    config = _merged(BOOTSTRAP / "values.yaml", BOOTSTRAP / f"values.{env}.yaml")["deployer"]
    bindings = [
        d for d in docs if d["kind"] == "RoleBinding" and d["metadata"]["name"] == BOOTSTRAP_NAME
    ]
    assert len(bindings) == len([d for d in docs if d["kind"] == "Namespace"])
    for b in bindings:
        assert b["roleRef"] == {
            "apiGroup": "rbac.authorization.k8s.io",
            "kind": "Role",
            "name": BOOTSTRAP_NAME,
        }
        assert b["subjects"] == [
            {"apiGroup": "rbac.authorization.k8s.io", "kind": "User", "name": config["name"]}
        ]
    # The committed default is a placeholder, never a real identity.
    assert config["name"].startswith("your-deployer")


def test_a_service_account_subject_carries_its_namespace(helm: str) -> None:
    who = ("kind=ServiceAccount", "name=ci", "namespace=ops")
    sets = tuple(f"tenant.deployer.{w}" for w in who)
    result = subprocess.run(
        [
            helm,
            "template",
            "bootstrap",
            str(BOOTSTRAP),
            "-f",
            str(BOOTSTRAP / "values.dev.yaml"),
            *(a for s in sets for a in ("--set", s)),
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    assert result.returncode == 0, result.stderr
    for b in (d for d in _docs(result.stdout) if d["kind"] == "RoleBinding"):
        assert b["subjects"] == [{"kind": "ServiceAccount", "name": "ci", "namespace": "ops"}]


@pytest.mark.parametrize("env", BOOTSTRAP_ENVS)
def test_the_deploy_ops_rights_hold_no_exec(helm: str, env: str) -> None:
    for rights in DEPLOY_CHECKS.values():
        assert not [r for _, r in rights if "exec" in r or "attach" in r]
    for role in (d for d in bootstrap(helm, env) if d["kind"] == "Role"):
        resources = {r for rule in role["rules"] for r in rule["resources"]}
        assert not {"pods/exec", "pods/attach"} & resources


def _history_max(text: str, pattern: str) -> set[int]:
    found = {int(m) for m in re.findall(pattern, text)}
    assert found, pattern
    return found


@pytest.mark.parametrize("env", BOOTSTRAP_ENVS)
def test_the_secrets_quota_covers_the_helm_history_the_chart_and_headroom(
    helm: str, env: str
) -> None:
    # Every helm upgrade and rollback, in CI and locally, passes one explicit --history-max.
    script, ops, local = (normal(f.read_text()) for f in (DEPLOY_ENV, DEPLOY_OPS, K8S_ENV))
    for text, calls in (
        (script, ("helm upgrade", "helm rollback")),
        (ops, ("helm rollback",)),
        (local, ("local -a helm=(upgrade",)),
    ):
        lines = [ln for ln in text.splitlines() if ln.startswith(calls)]
        assert lines, calls
        for line in lines:
            assert "--history-max" in line, line
    history = (
        _history_max(script, r"DEPLOY_HISTORY_MAX=(\d+)")
        | _history_max(local, r"DEPLOY_HISTORY_MAX=(\d+)")
        | _history_max(ops, r"--history-max (\d+)")
    )
    assert len(history) == 1, history
    (history_max,) = history
    app = f"{PROJECT_NAME}-{env}"
    chart_secrets = max(
        sum(1 for d in docs if d["kind"] == "Secret" and d["metadata"]["namespace"] == app)
        for docs in (
            chart(helm, *values_args(values), *args, release=PROJECT_NAME, ns=app)
            for values in VALUES_FILES
            for args in ((), ALL_ON)
        )
    )
    quota = int(_one(bootstrap(helm, env), "ResourceQuota", app)["spec"]["hard"]["secrets"])
    releases = _merged(BOOTSTRAP / "values.yaml", BOOTSTRAP / f"values.{env}.yaml")["quotaReleases"]
    # The Secrets the releases share: in the preview namespace, the app Secret that
    # k8s-bootstrap.sh preview --create-secrets creates there.
    shared = (
        normal(SCRIPT.read_text()).count('kubectl -n "$namespace" create secret')
        if env == "preview"
        else 0
    )
    assert shared == (1 if env == "preview" else 0)
    # One more release Secret exists while an upgrade runs, before Helm prunes the oldest; the
    # preview namespace holds that for each of its releases.
    assert quota >= releases * (history_max + 1 + chart_secrets) + shared + SECRET_HEADROOM


def _extra(tmp_path: Path, config: dict[str, Any]) -> str:
    f = tmp_path / "extra.yaml"
    f.write_text(yaml.safe_dump(config))
    return str(f)


@pytest.mark.parametrize(
    ("config", "chart_sets", "names"),
    [
        (
            {"fullname": "acme-api"},
            ("fullnameOverride=acme-api",),
            {"acme-api-role", "acme-api-binding"},
        ),
        # nameOverride is the name label alone: the objects keep the release's name.
        ({"nameOverride": "api"}, ("nameOverride=api",), {"svc-role", "svc-binding"}),
        ({}, (), {"svc-role", "svc-binding"}),
    ],
)
def test_the_bootstrap_names_the_charts_rbac_like_the_chart(
    helm: str, tmp_path: Path, config: dict[str, Any], chart_sets: tuple[str, ...], names: set[str]
) -> None:
    docs = bootstrap(helm, "dev", "--release", "svc", "--values", _extra(tmp_path, config))
    got = {
        d["metadata"]["name"]
        for d in docs
        if d["kind"] in {"Role", "RoleBinding"} and d["metadata"]["name"] != BOOTSTRAP_NAME
    }
    sets = [a for s in ("rbac.create=true", *chart_sets) for a in ("--set", s)]
    rendered = chart(helm, "-f", str(CHART / "values.dev.yaml"), *sets)
    assert (
        got
        == names
        == {d["metadata"]["name"] for d in rendered if d["kind"] in {"Role", "RoleBinding"}}
    )
    values = _merged(BOOTSTRAP / "values.yaml")
    assert values["fullname"] == ""
    assert values["nameOverride"] == ""


@pytest.mark.parametrize("env", BOOTSTRAP_ENVS)
def test_the_db_namespace_follows_the_charts_in_cluster_database(env: str) -> None:
    boot = _merged(BOOTSTRAP / "values.yaml", BOOTSTRAP / f"values.{env}.yaml")
    app = merged_values(f"values.{env}.yaml")
    assert boot["database"]["inCluster"] == app["postgresql"]["enabled"], env


@pytest.mark.parametrize(
    ("config", "subject"), [({"serviceAccountName": "app-sa"}, "app-sa"), ({}, None)]
)
def test_the_app_rolebinding_names_the_configured_service_account(
    helm: str, tmp_path: Path, config: dict[str, Any], subject: str | None
) -> None:
    docs = bootstrap(helm, "dev", "--values", _extra(tmp_path, config))
    binding = next(
        d for d in docs if d["kind"] == "RoleBinding" and d["metadata"]["name"] != BOOTSTRAP_NAME
    )
    # Unset, the chart's own serviceAccount.name (values.yaml) is used, as the chart does.
    # The chart's own is the release name, unless its values set one.
    sa = subject or PROJECT_NAME
    assert binding["subjects"] == [
        {"kind": "ServiceAccount", "name": sa, "namespace": f"{PROJECT_NAME}-dev"}
    ]
    sets = ("--set", f"serviceAccount.name={sa}", "--set", "rbac.create=true")
    rendered = chart(
        helm,
        "-f",
        str(CHART / "values.dev.yaml"),
        *sets,
        release=PROJECT_NAME,
        ns=f"{PROJECT_NAME}-dev",
    )
    assert (
        binding["subjects"] == next(d for d in rendered if d["kind"] == "RoleBinding")["subjects"]
    )
    assert _merged(BOOTSTRAP / "values.yaml")["serviceAccountName"] == ""


# ---- GMP ClusterRules: cluster-scoped, so the admin applies them -------------------------------


def test_the_bootstrap_renders_no_clusterrules_by_default(helm: str) -> None:
    assert not [d for d in bootstrap(helm, "dev") if d["kind"] == "ClusterRules"]
    assert "gmpClusterRules: false" in (BOOTSTRAP / "values.yaml").read_text(encoding="utf-8")


# A dev environment has no runbook link of its own, and the chart's alert rules need one.
def _dev_runbook() -> tuple[str, str]:
    identity = yaml.safe_load((CHART / "ci" / "identity.yaml").read_text(encoding="utf-8"))
    return ("--chart-set", f"monitoring.runbookUrl={identity['monitoring']['runbookUrl']}")


def _gmp_args(tmp_path: Path, *, flavour: str = "gmp") -> list[str]:
    """gmpClusterRules on, and the environment's chart flavour (a layered chart values file)."""
    boot = tmp_path / "boot.yaml"
    boot.write_text("gmpClusterRules: true\n", encoding="utf-8")
    chart_values = tmp_path / "chart.yaml"
    chart_values.write_text(f"monitoring:\n  flavour: {flavour}\n", encoding="utf-8")
    return ["--values", str(boot), "--chart-values", str(chart_values)]


def _rule_set(
    groups: list[dict[str, Any]], *, label: str = "namespace"
) -> dict[tuple[str, str], dict[str, Any]]:
    """Every rule by group and name, whole (alert, expr, for, labels, annotations), with the one
    configurable difference, the object-namespace label, put back to `namespace`."""
    return {
        (g["name"], r["alert"]): {
            **r,
            "expr": r["expr"].replace(f'{label}="', 'namespace="'),
        }
        for g in groups
        for r in g["rules"]
    }


def test_the_bootstraps_clusterrules_are_the_operators_kube_rules_rule_by_rule(
    helm: str, tmp_path: Path
) -> None:
    """One source: nothing but the namespace label differs between the flavours' cluster rules."""
    cluster = _one(bootstrap(helm, "dev", *_gmp_args(tmp_path), *_dev_runbook()), "ClusterRules")
    operator = _one(
        chart(
            helm,
            "-f",
            str(CHART / "values.dev.yaml"),
            "--set",
            "monitoring.prometheusRule=true",
            release=PROJECT_NAME,
            ns=f"{PROJECT_NAME}-dev",
        ),
        "PrometheusRule",
    )
    gmp_rules = _rule_set(cluster["spec"]["groups"], label="exported_namespace")
    operator_rules = _rule_set(
        [g for g in operator["spec"]["groups"] if g["name"] not in APP_GROUPS]
    )
    assert gmp_rules
    assert gmp_rules == operator_rules


def test_gmp_cluster_rules_with_the_operator_flavour_fail_clearly(
    helm: str, tmp_path: Path
) -> None:
    result = run_bootstrap(helm, "dev", *_gmp_args(tmp_path, flavour="prometheus-operator"))
    assert result.returncode != 0
    assert "gmpClusterRules" in result.stderr
    assert "prometheus-operator" in result.stderr
    assert "ClusterRules" not in result.stdout


def test_gmp_cluster_rules_with_no_gmp_flavour_anywhere_fail_clearly(
    helm: str, tmp_path: Path
) -> None:
    """The environment's chart files default to the operator flavour: refused, not forced."""
    boot = tmp_path / "boot.yaml"
    boot.write_text("gmpClusterRules: true\n", encoding="utf-8")
    result = run_bootstrap(helm, "dev", "--values", str(boot))
    assert result.returncode != 0
    assert "monitoring.flavour" in result.stderr


# The placeholder runbook link, in mixed case (the check ignores case): infra/adapt/adopt.sh
# stamps the adopter's repository over the lower-case form, so it stays a placeholder once adopted.
PLACEHOLDER_RUNBOOK = "https://github.com/Your-Org/Your-Repo/blob/main/wiki/operations-runbook.md"


def test_production_clusterrules_with_the_placeholder_runbook_url_are_refused(
    helm: str, tmp_path: Path
) -> None:
    """The ClusterRules carry every cluster alert's runbook link, and the bootstrap applies them
    without the deploy: production refuses the placeholder here too, in any case."""
    args = (*_gmp_args(tmp_path), "--chart-set", f"monitoring.runbookUrl={PLACEHOLDER_RUNBOOK}")
    result = run_bootstrap(helm, "prod", *args)
    assert result.returncode != 0
    assert "monitoring.runbookUrl" in result.stderr
    assert "ClusterRules" not in result.stdout


def test_a_placeholder_runbook_url_on_any_host_is_refused_like_the_chart_guard(
    helm: str, tmp_path: Path
) -> None:
    """The chart guard refuses any URL containing the placeholder repository; so does this."""
    url = PLACEHOLDER_RUNBOOK.replace("//github", "//www.github")
    args = (*_gmp_args(tmp_path), "--chart-set", f"monitoring.runbookUrl={url}")
    result = run_bootstrap(helm, "prod", *args)
    assert result.returncode != 0
    assert "monitoring.runbookUrl" in result.stderr


def test_a_forwarded_rbac_create_false_still_renders_the_role_and_clusterrules(
    helm: str, tmp_path: Path
) -> None:
    args = (
        *_gmp_args(tmp_path),
        "--chart-set",
        "rbac.create=false",
        "--chart-set",
        "monitoring.gmp.clusterRules.enabled=false",
        *_dev_runbook(),
    )
    docs = bootstrap(helm, "dev", *args)
    app = [d for d in docs if d["kind"] == "Role" and d["metadata"]["name"] != BOOTSTRAP_NAME]
    assert [d["metadata"]["namespace"] for d in app] == [f"{PROJECT_NAME}-dev"]
    _one(docs, "ClusterRules")


def test_production_clusterrules_with_a_real_runbook_url_render(helm: str, tmp_path: Path) -> None:
    url = "https://git.svc.test/ops/blob/main/wiki/operations-runbook.md"
    args = (*_gmp_args(tmp_path), "--chart-set", f"monitoring.runbookUrl={url}")
    rules = _one(bootstrap(helm, "prod", *args), "ClusterRules")
    links = [r["annotations"]["runbook_url"] for g in rules["spec"]["groups"] for r in g["rules"]]
    assert links
    assert all(link.startswith(f"{url}#") for link in links)


def test_the_bootstrap_renders_the_charts_clusterrules_when_asked(
    helm: str, tmp_path: Path
) -> None:
    docs = bootstrap(helm, "dev", *_gmp_args(tmp_path), *_dev_runbook())
    rules = [d for d in docs if d["kind"] == "ClusterRules"]
    assert len(rules) == 1
    assert rules[0]["apiVersion"] == "monitoring.googleapis.com/v1"
    assert "namespace" not in rules[0]["metadata"]
    names = [g["name"] for g in rules[0]["spec"]["groups"]]
    assert names == ["pod-health", "resource-usage", "service-health", "database-health"]
    exprs = [
        r["expr"] for g in rules[0]["spec"]["groups"] for r in g["rules"] if "kube_" in r["expr"]
    ]
    assert exprs
    assert all("exported_namespace=" in e for e in exprs if "kube_job_failed" not in e)
    # The namespace the selectors name is the app's, as the bootstrap derived it.
    assert f'exported_namespace="{PROJECT_NAME}-dev"' in exprs[0]


def test_the_deployer_role_has_no_cluster_scoped_rights(helm: str) -> None:
    for d in bootstrap(helm, "dev"):
        assert d["kind"] != "ClusterRole"


# ---- The pull request previews' environment ---------------------------------------------------


@pytest.mark.parametrize("env", BOOTSTRAP_ENVS)
def test_the_app_namespace_tier_is_the_one_the_charts_database_policy_admits(env: str) -> None:
    boot = _merged(BOOTSTRAP / "values.yaml", BOOTSTRAP / f"values.{env}.yaml")
    app = merged_values(f"values.{env}.yaml")
    assert boot["appTier"] == app["namespaces"]["appTier"], env
    # Only the preview namespace differs, so no preview Pod reaches another environment's database.
    assert (boot["appTier"] == "app-ns") == (env != "preview")


def test_the_preview_bootstrap_creates_the_service_account_its_releases_share(helm: str) -> None:
    ns = f"{PROJECT_NAME}-preview"
    docs = bootstrap(helm, "preview")
    (sa,) = [d for d in docs if d["kind"] == "ServiceAccount"]
    want = chart(
        helm,
        "-f",
        str(CHART / "values.preview.yaml"),
        "--set",
        "serviceAccount.create=true",
        release=PROJECT_NAME,
        ns=ns,
    )
    assert [_norm(sa)] == [_norm(d) for d in want if d["kind"] == "ServiceAccount"]
    binding = _one([d for d in docs if d["metadata"]["name"] != BOOTSTRAP_NAME], "RoleBinding")
    assert binding["subjects"] == [
        {"kind": "ServiceAccount", "name": sa["metadata"]["name"], "namespace": ns}
    ]
    # Each preview release then renders none: two releases cannot own one object.
    release = chart(helm, "-f", str(CHART / "values.preview.yaml"), release="svc-pr-1", ns=ns)
    assert "ServiceAccount" not in {d["kind"] for d in release}
    for env in ENVS:
        assert "ServiceAccount" not in {d["kind"] for d in bootstrap(helm, env)}, env


def test_the_preview_deployer_is_its_own_identity() -> None:
    names = {
        env: _merged(BOOTSTRAP / "values.yaml", BOOTSTRAP / f"values.{env}.yaml")["deployer"][
            "name"
        ]
        for env in BOOTSTRAP_ENVS
    }
    assert names["preview"] not in {n for e, n in names.items() if e != "preview"}


# ---- The live-drift reader's RBAC (.github/workflows/drift.yml) ---------------------------------

DRIFT_NAME = "bootstrap-drift"
DRIFT_VERBS = {"get", "list"}
WRITE_VERBS = {"create", "update", "patch", "delete", "deletecollection", "escalate", "bind"}


def _drift(tmp_path: Path, env: str, *args: str) -> list[dict[str, Any]]:
    who = {
        "drift": {"kind": "User", "name": f"gh-drift-{env}@your-project.iam.gserviceaccount.com"}
    }
    return bootstrap(helm_path(), env, "--values", _extra(tmp_path, who), *args)


def helm_path() -> str:
    return require_helm(find_helm(), ci=bool(os.environ.get("CI")))


@pytest.mark.parametrize("env", BOOTSTRAP_ENVS)
def test_no_drift_reader_is_bound_by_default(helm: str, env: str) -> None:
    names = {d["metadata"]["name"] for d in bootstrap(helm, env)}
    assert DRIFT_NAME not in names
    assert _merged(BOOTSTRAP / "values.yaml")["drift"] == {
        "kind": "User",
        "name": "",
        "namespace": "",
    }


@pytest.mark.parametrize("release", [PROJECT_NAME, "svc"])
def test_the_drift_role_reads_exactly_the_kinds_the_chart_renders_but_secrets(
    helm: str, tmp_path: Path, release: str
) -> None:
    import sys  # noqa: PLC0415 - scripts/ is not a package

    sys.path.insert(0, str(ROOT / "scripts"))
    try:
        from drift import RESOURCES  # noqa: PLC0415
    finally:
        sys.path.remove(str(ROOT / "scripts"))
    ns = f"{release}-dev"
    derived = chart_resources(helm, release, ns)
    docs = _drift(tmp_path, "dev", "--release", release)
    for where, namespace in (("app", ns), ("db", f"{ns}-db")):
        roles = [
            d
            for d in docs
            if d["kind"] == "Role"
            and d["metadata"]["name"] == DRIFT_NAME
            and d["metadata"]["namespace"] == namespace
        ]
        assert len(roles) == 1, namespace
        expected = {k: DRIFT_VERBS for k in derived[where] if k != ("", "secrets")}
        assert _rules(roles[0]) == expected, where
    # The drift check lists the same kinds by the same resource names.
    rendered = {KIND_TO_RESOURCE[k] for k in RESOURCES}
    assert rendered == (derived["app"] | derived["db"]) - {("", "secrets")}
    assert {k: v[1] for k, v in KIND_TO_RESOURCE.items() if k in RESOURCES} == RESOURCES


@pytest.mark.parametrize("env", BOOTSTRAP_ENVS)
def test_the_drift_reader_can_never_write_or_read_a_secret(tmp_path: Path, env: str) -> None:
    docs = _drift(tmp_path, env)
    roles = [d for d in docs if d["kind"] == "Role" and d["metadata"]["name"] == DRIFT_NAME]
    assert len(roles) == len([d for d in docs if d["kind"] == "Namespace"])
    for role in roles:
        for rule in role["rules"]:
            assert set(rule["verbs"]) <= DRIFT_VERBS, rule
            assert not set(rule["verbs"]) & WRITE_VERBS
            assert "*" not in rule["verbs"] + rule["resources"] + rule["apiGroups"]
            assert "secrets" not in rule["resources"]
            assert not [r for r in rule["resources"] if "/" in r], "no subresource (exec, log, ...)"
            assert not rule.get("resourceNames")
    bindings = [
        d for d in docs if d["kind"] == "RoleBinding" and d["metadata"]["name"] == DRIFT_NAME
    ]
    assert len(bindings) == len(roles)
    for b in bindings:
        assert b["roleRef"] == {
            "apiGroup": "rbac.authorization.k8s.io",
            "kind": "Role",
            "name": DRIFT_NAME,
        }
        assert b["subjects"] == [
            {
                "apiGroup": "rbac.authorization.k8s.io",
                "kind": "User",
                "name": f"gh-drift-{env}@your-project.iam.gserviceaccount.com",
            }
        ]


def test_a_service_account_drift_reader_carries_its_namespace(helm: str, tmp_path: Path) -> None:
    who = {"drift": {"kind": "ServiceAccount", "name": "drift", "namespace": "ops"}}
    docs = bootstrap(helm, "local", "--values", _extra(tmp_path, who))
    (b, *_) = [
        d for d in docs if d["kind"] == "RoleBinding" and d["metadata"]["name"] == DRIFT_NAME
    ]
    assert b["subjects"] == [{"kind": "ServiceAccount", "name": "drift", "namespace": "ops"}]
    bad = {"drift": {"kind": "Group", "name": "x"}}
    assert run_bootstrap(helm, "dev", "--values", _extra(tmp_path, bad)).returncode != 0


# ---- The charts from the committed packages (tenant, secret-store) ------------------------------


@pytest.mark.parametrize("env", BOOTSTRAP_ENVS)
def test_helm_and_argo_cd_keep_both_namespaces(helm: str, env: str) -> None:
    namespaces = [d for d in bootstrap(helm, env, "--db") if d["kind"] == "Namespace"]
    names = [n["metadata"]["name"] for n in namespaces]
    assert names == [f"{PROJECT_NAME}-{env}", f"{PROJECT_NAME}-{env}-db"]
    for namespace in namespaces:
        assert namespace["metadata"]["annotations"] == {
            "helm.sh/resource-policy": "keep",
            "argocd.argoproj.io/sync-options": "Prune=false,Delete=false",
        }


def test_a_values_file_is_taken_flat_or_below_tenant(helm: str, tmp_path: Path) -> None:
    config = {"deployer": {"name": "someone@example.test"}, "quota": {"hard": {"pods": "7"}}}
    flat = run_bootstrap(helm, "dev", "--values", _extra(tmp_path, config))
    nested = run_bootstrap(helm, "dev", "--values", _extra(tmp_path, {"tenant": config}))
    assert flat.returncode == 0, flat.stderr
    assert "someone@example.test" in flat.stdout
    assert 'pods: "7"' in flat.stdout
    assert flat.stdout == nested.stdout


def test_a_values_file_with_tenant_and_other_keys_is_refused(helm: str, tmp_path: Path) -> None:
    config = {"tenant": {"deployer": {"name": "a"}}, "defaultDeny": False}
    result = run_bootstrap(helm, "dev", "--values", _extra(tmp_path, config))
    assert (result.returncode, result.stdout) == (2, ""), result.stderr
    assert "has tenant: and other keys beside it" in result.stderr


def test_an_empty_values_file_changes_nothing(helm: str, tmp_path: Path) -> None:
    empty = tmp_path / "empty.yaml"
    empty.write_text("# nothing yet\n", encoding="utf-8")
    result = run_bootstrap(helm, "dev", "--values", str(empty))
    assert result.returncode == 0, result.stderr
    assert result.stdout == run_bootstrap(helm, "dev").stdout


STORES = ROOT / "deploy" / "external-secrets"
STORE_OBJECTS = {
    "infisical": [("SecretStore", "infisical")],
    "openbao": [("ServiceAccount", "external-secrets"), ("SecretStore", "openbao")],
    "secret-manager": [("ServiceAccount", "external-secrets"), ("SecretStore", "secret-manager")],
}


def test_each_secret_store_chart_renders_its_store(helm: str) -> None:
    """One chart a store, so that a scan, which renders the default values, reads all of them."""
    charts = sorted(p.parent for p in STORES.glob("*/Chart.yaml"))
    assert [c.name for c in charts] == sorted(STORE_OBJECTS)
    for folder in charts:
        done = subprocess.run(
            [helm, "template", str(folder)], capture_output=True, text=True, check=False
        )
        assert done.returncode == 0, done.stderr
        found = [(d["kind"], d["metadata"]["name"]) for d in _docs(done.stdout)]
        assert found == STORE_OBJECTS[folder.name]
    packages = {p.read_bytes() for p in STORES.glob("*/charts/secret-store-*.tgz")}
    assert len(packages) == 1, "the three charts hold different packages"


def _openbao_store(helm: str, values: dict[str, Any]) -> dict[str, Any]:
    done = subprocess.run(
        [helm, "template", str(STORES / "openbao"), "-f", "-"],
        input=json.dumps(values),
        capture_output=True,
        text=True,
        check=False,
    )
    assert done.returncode == 0, done.stderr
    store = next(d for d in _docs(done.stdout) if d["kind"] == "SecretStore")
    vault: dict[str, Any] = store["spec"]["provider"]["vault"]
    return vault


def test_the_openbao_store_takes_an_http_server_without_a_ca(helm: str) -> None:
    """What the kind test sets, and the defaults it changes: https, a CA, a role of dev."""
    default = _openbao_store(helm, {})
    assert default["server"] == OPENBAO_SERVER.replace("http://", "https://")
    assert "caProvider" in default
    role = default["auth"]["kubernetes"]["role"]  # app-<service>-<env>
    assert role.startswith("app-"), role
    assert role.endswith("-dev"), role
    vault = _openbao_store(helm, openbao_dev_values("some-namespace"))
    assert vault["server"] == OPENBAO_SERVER
    assert "caProvider" not in vault
    assert vault["auth"]["kubernetes"]["role"] == "app-some-namespace"
