"""renovate.json5 and dependabot.yml: who owns version updates; the regexes see every pin."""

from __future__ import annotations

import json
import re
import shutil
import subprocess
import tomllib
from pathlib import Path
from typing import Any
from urllib.parse import urlsplit

import pytest
import yaml

from tests.supply_chain._pins import pin
from tests.supply_chain.test_mise_config import MOVED
from tests.supply_chain.test_release_versions import SCM_PACKAGES
from tests.utils.chart_library import library_file
from tests.utils.template_tree import kept, needs_astro

pytestmark = pytest.mark.tree_wide

ROOT = Path(__file__).resolve().parent.parent.parent
PINS = (ROOT / "tools" / "pins.tsv").read_text(encoding="utf-8")
CONFIG = (ROOT / "infra" / "security" / "config.yaml").read_text(encoding="utf-8")
DEPENDABOT = ROOT / ".github" / "dependabot.yml"
MAX_PINS_MANAGERS = (
    6  # mise, k8s-openapi, the Kyverno and External Secrets charts, cert-manager, PyPI
)
MISE = (ROOT / "mise.toml").read_text(encoding="utf-8")
# Read by the regex managers below, not by Renovate's mise manager: the aqua recipes for Helm and
# kubectl are `http` packages (the manager cannot read them), and helm3, helm4 and kubectl-floor are
# aliases of one backend, which have no registry entry of their own.
MISE_BY_REGEX = {"helm3", "helm4", "kubectl", "kubectl-floor"}
GIT: str = shutil.which("git") or "/usr/bin/git"


def renovate() -> dict[str, Any]:
    """The file is comments plus plain JSON by design, so the standard library can read it."""
    text = (ROOT / "renovate.json5").read_text(encoding="utf-8")
    data: dict[str, Any] = json.loads(re.sub(r"^\s*//.*$", "", text, flags=re.MULTILINE))
    return data


def _managers(file_pattern: str) -> list[dict[str, Any]]:
    return [
        m
        for m in renovate()["customManagers"]
        if any(file_pattern in p for p in m["managerFilePatterns"])
    ]


def _compile(match_string: str) -> re.Pattern[str]:
    """Renovate runs RE2 and writes named groups (?<name>...); Python writes (?P<name>...)."""
    return re.compile(re.sub(r"\(\?<([A-Za-z]+)>", r"(?P<\1>", match_string), re.MULTILINE)


def test_release_age_grouping_and_majors() -> None:
    cfg = renovate()
    assert cfg["minimumReleaseAge"] == "7 days"
    assert "helpers:pinGitHubActionDigests" in cfg["extends"]
    assert "docker:pinDigests" in cfg["extends"]
    rules = {r["description"]: r for r in cfg["packageRules"]}
    grouped = rules["Weekly group for minor and patch updates"]
    assert {"minor", "patch"} <= set(grouped["matchUpdateTypes"])
    assert "major" not in grouped["matchUpdateTypes"]
    assert grouped["schedule"]
    assert rules["Major updates: one pull request each, never grouped"]["groupName"] is None


def _shared_ci_rules() -> list[dict[str, Any]]:
    """The rules that name the shared CI's repository, by its name only: the owner stays out."""
    shared = (ROOT / ".github" / "shared-ci.txt").read_text(encoding="utf-8").split()[-1]
    pattern = "**/" + shared.split("/")[1]
    return [r for r in renovate()["packageRules"] if pattern in r.get("matchPackageNames", [])]


def test_the_shared_cis_tag_calls_are_never_turned_into_commits() -> None:
    """helpers:pinGitHubActionDigests would pin them, and a release refuses a commit."""
    [rule] = _shared_ci_rules()
    assert rule["matchManagers"] == ["github-actions"]
    assert rule["pinDigests"] is False
    assert rule["allowedVersions"] == r"/^v?\d+\.\d+\.\d+$/"
    assert rule["ignoreUnstable"] is True


def test_the_shared_cis_commit_pin_still_gets_updates() -> None:
    """security.yml keeps a commit: nothing may switch its updates off."""
    [rule] = _shared_ci_rules()
    assert not {"enabled", "matchUpdateTypes", "matchFileNames", "matchCurrentValue"} & set(rule)
    later = renovate()["packageRules"][renovate()["packageRules"].index(rule) + 1 :]
    assert not [r for r in later if r.get("enabled") is False and "**" in str(r)]
    weekly = renovate()["packageRules"][0]
    assert "digest" in weekly["matchUpdateTypes"]


def test_every_pin_row_is_seen_by_exactly_one_manager_and_the_url_follows_the_version() -> None:
    managers = _managers("pins")
    assert 0 < len(managers) <= MAX_PINS_MANAGERS
    table = [ln.split("\t") for ln in PINS.splitlines() if ln and not ln.startswith("#")]
    for name, version, plat, url, _sha in table:
        hits = [
            m
            for mgr in managers
            for ms in mgr["matchStrings"]
            for m in _compile(ms).finditer(PINS)
            if m.group("depName") == name
        ]
        # One match per row: a tool with a row per platform (mise) is matched once for each.
        rows_of_name = sum(1 for r in table if r[0] == name)
        assert len(hits) == rows_of_name, f"{name}: matched {len(hits)} times, {rows_of_name} rows"
        hit = next(h for h in hits if rows_of_name == 1 or f"\t{plat}\t" in h.group(0))
        matched = hit.group(0)
        assert hit.group("currentValue") == version
        assert url in matched or url.startswith("uv:"), f"{name}: the match stops short of the url"
        assert not re.search(r"[0-9a-f]{64}", matched), f"{name}: the sha256 must not be matched"
        bumped = matched.replace(version, "99.9.9")
        assert version not in bumped
        assert bumped.count("99.9.9") >= 1


def test_the_github_release_tags_extract_to_the_pinned_versions() -> None:
    """The GitHub-hosted rows (mise, cert-manager) are tagged v<version>; lychee: see mise.toml."""
    managers = [m for m in _managers("pins") if m["datasourceTemplate"] == "github-releases"]
    assert len(managers) == 2  # noqa: PLR2004
    for manager in managers:
        found = _compile(manager["extractVersionTemplate"]).fullmatch("v2026.11.9")
        assert found
        assert found.group("version") == "2026.11.9"
    rule = next(
        r
        for r in renovate()["packageRules"]
        if r.get("matchDepNames") == ["aqua:lycheeverse/lychee"]
    )
    lychee = _compile(rule["extractVersion"])
    found = lychee.fullmatch("lychee-v0.24.2")
    assert found
    assert found.group("version") == pin("lychee")
    for tag in ("lychee-lib-v0.24.2", "nightly", "v0.24.2"):
        assert not lychee.fullmatch(tag), tag


def test_every_security_tool_version_is_annotated() -> None:
    (manager,) = _managers("config")[:1]
    found = {
        m.group("depName"): m.group("currentValue")
        for m in _compile(manager["matchStrings"][0]).finditer(CONFIG)
    }
    tools = yaml.safe_load(CONFIG)
    for section in ("tools", "tools_pip"):
        for name, version in tools[section].items():
            assert version in found.values(), f"{section}.{name} has no `# renovate:` annotation"


def test_the_image_digest_pattern_sees_the_dast_image() -> None:
    manager = next(m for m in _managers("values") if "docker" in m["datasourceTemplate"])
    match = _compile(manager["matchStrings"][0]).search(CONFIG)
    assert match
    assert match.group("depName") == "ghcr.io/zaproxy/zaproxy"
    assert match.group("currentDigest").startswith("sha256:")


def test_the_renovate_image_of_the_local_script_is_seen_by_the_image_digest_manager() -> None:
    manager = next(
        m
        for m in renovate()["customManagers"]
        if m.get("description") == "Inline image digests in values files and config.yaml"
    )
    rel = "scripts/renovate-local.sh"
    assert any(re.search(p.strip("/"), rel) for p in manager["managerFilePatterns"])
    text = (ROOT / rel).read_text(encoding="utf-8")
    matches = list(_compile(manager["matchStrings"][0]).finditer(text))
    assert len(matches) == 1
    match = matches[0]
    assert match.group("depName") == "ghcr.io/renovatebot/renovate"
    assert re.fullmatch(r"\d+\.\d+\.\d+", match.group("currentValue"))
    assert re.fullmatch(r"sha256:[a-f0-9]{64}", match.group("currentDigest"))
    # The pin is the script's one RENOVATE_IMAGE_DEFAULT line, which Renovate rewrites on a bump.
    line = re.search(r'^RENOVATE_IMAGE_DEFAULT="(.*)"$', text, re.MULTILINE)
    assert line
    assert line.group(1) == match.group(0)


def test_dependabot_does_security_updates_only() -> None:
    text = DEPENDABOT.read_text(encoding="utf-8")
    assert "Renovate" in text.split("version:", 1)[0], (
        "the file must say Renovate owns version updates"
    )
    updates = yaml.safe_load(text)["updates"]
    assert {u["package-ecosystem"] for u in updates} == {"uv", "npm", "docker", "github-actions"}
    for update in updates:
        assert update["open-pull-requests-limit"] == 0


def test_every_name_based_rule_is_scoped_to_the_file_that_names_it() -> None:
    """`python`, `node` and friends also name base images and npm packages: scope the rules."""
    scopes = {
        ("custom.regex", "tools/pins.tsv"),
        ("custom.regex", "mise.toml"),
        ("mise", "mise.toml"),
        ("gomod", "frontend-astro/server/go.mod"),
    }
    # The one group across managers: pnpm in mise.toml and in every packageManager field.
    across = {
        "pnpm": (
            {"mise", "npm"},
            {
                "mise.toml",
                "frontend-nextjs/package.json",
                "frontend-astro/package.json",
                "docs-site/package.json",
            },
        )
    }
    for rule in renovate()["packageRules"]:
        if rule.get("groupName") in across:
            managers, files = across[rule["groupName"]]
            assert set(rule["matchManagers"]) == managers, rule["description"]
            assert set(rule["matchFileNames"]) == files, rule["description"]
        elif "matchDepNames" in rule:
            (manager,) = rule["matchManagers"]
            (file,) = rule["matchFileNames"]
            assert (manager, file) in scopes, rule["description"]


def test_the_node_cap_covers_every_manager_that_tracks_node_and_follows_the_pin() -> None:
    rule = next(r for r in renovate()["packageRules"] if r.get("matchPackageNames") == ["node"])
    assert {"mise", "nvm", "nodenv", "dockerfile"} <= set(rule["matchManagers"])
    assert rule["groupName"] == "node"
    major = pin("node").split(".")[0]
    cap = re.fullmatch(r"/(.+)/", rule["allowedVersions"])
    assert cap
    assert re.search(cap[1], f"{major}.1.2")
    assert re.search(cap[1], f"{major}.1.2-trixie-slim")
    assert not re.search(cap[1], f"{int(major) + 1}.0.0")
    # nodejs.org's release list (mise.toml, .nvmrc, .node-version) writes v26.1.2.
    assert re.search(cap[1], f"v{major}.1.2")
    assert not re.search(cap[1], f"v{int(major) + 1}.0.0")


@needs_astro
@pytest.mark.parametrize(
    ("module", "cap"),
    [("github.com/quic-go/quic-go", "<0.65.0"), ("github.com/nlnwa/whatwg-url", "<0.8.0")],
)
def test_the_go_modules_that_break_the_static_server_are_capped(module: str, cap: str) -> None:
    [rule] = [r for r in renovate()["packageRules"] if r.get("matchDepNames") == [module]]
    assert rule["matchManagers"] == ["gomod"]
    assert rule["matchFileNames"] == ["frontend-astro/server/go.mod"]
    assert rule["allowedVersions"] == cap
    # The pinned version is under its own cap.
    gomod = (ROOT / "frontend-astro/server/go.mod").read_text(encoding="utf-8")
    found = re.search(rf"^\s+{re.escape(module)} v(\S+)", gomod, re.MULTILINE)
    assert found
    assert [int(n) for n in found[1].split(".")] < [int(n) for n in cap[1:].split(".")]


NOT_OURS = {".git", ".tools", ".venv", "node_modules"}
# config:recommended's ignorePaths (`:ignoreModulesAndTests`): no manager looks below these.
IGNORED_BY_PRESET = {"node_modules", "vendor", "examples", "test", "tests", "__tests__"}


def test_every_committed_chart_package_is_updated_with_its_lock() -> None:
    """Without helmUpdateSubChartArchives Renovate moves Chart.lock and keeps the old package."""
    cfg = renovate()
    assert "helmUpdateSubChartArchives" in cfg.get("postUpdateOptions", [])
    assert "enabledManagers" not in cfg
    assert cfg.get("helmv3", {}).get("enabled") is not False
    for rule in cfg["packageRules"]:
        if rule.get("enabled") is False:  # each names its managers, and helmv3 is none of them
            assert "helmv3" not in rule.get("matchManagers", ["helmv3"]), rule["description"]
    packages = [
        p for p in ROOT.glob("**/charts/*.tgz") if not NOT_OURS & set(p.relative_to(ROOT).parts)
    ]
    assert packages
    for package in packages:
        chart = package.parent.parent
        rel = chart.relative_to(ROOT)
        assert not IGNORED_BY_PRESET & set(rel.parts), rel
        assert (chart / "Chart.lock").is_file(), rel
        dependencies = yaml.safe_load((chart / "Chart.yaml").read_text("utf-8"))["dependencies"]
        found = [d for d in dependencies if f"{d['name']}-{d['version']}.tgz" == package.name]
        assert len(found) == 1, f"{rel}: {package.name} is no dependency of Chart.yaml"
        assert urlsplit(found[0]["repository"])[:2] == ("oci", "ghcr.io"), rel


def test_each_signed_chart_gets_its_own_pull_request_at_once() -> None:
    """A registry gives a chart version no date, so a release age would hold it for good."""
    rules = renovate()["packageRules"]
    [rule] = [r for r in rules if r.get("matchManagers") == ["helmv3"]]
    # By the chart's name below any owner, as for the shared CI's repository.
    packages = {re.split(r"-(?=\d+\.)", p.name)[0] for p in ROOT.glob("*/**/charts/*.tgz")}
    assert set(rule["matchPackageNames"]) == {f"**/charts/{name}" for name in packages}
    assert rule["groupName"] is None
    assert rule["minimumReleaseAge"] is None
    assert rule["schedule"] == ["at any time"]
    # Renovate's default proposes a pre-release only to a pre-release: nothing changes that.
    assert not {"ignoreUnstable", "allowedVersions", "respectLatest"} & set(rule)
    weekly = next(i for i, r in enumerate(rules) if r.get("groupName") == "minor and patch updates")
    assert rules.index(rule) > weekly


def test_the_split_values_format_is_matched_once_a_digest_is_set() -> None:
    values = (ROOT / "charts" / "app" / "values.yaml").read_text(encoding="utf-8")
    manager = next(
        m
        for m in _managers("values")
        if "(?<currentDigest>" in "".join(m["matchStrings"])
        and "tag:" in "".join(m["matchStrings"])
    )
    pattern = _compile(manager["matchStrings"][0])

    def pins(text: str) -> list[tuple[str, str]]:
        return [(m.group("depName"), m.group("currentValue")) for m in pattern.finditer(text)]

    # The pinned third-party images only; the release's own (empty digest) are never looked up.
    # The project pins the database's two, the library the proxy.
    assert pins(values) == [("postgres", "16-alpine"), ("postgres", "16-alpine")]
    library = library_file("values.yaml")
    proxy = yaml.safe_load(library)["cloudSqlProxy"]["image"]
    assert pins(library) == [(proxy["repository"], proxy["tag"])]
    unpinned = re.sub(r'digest: "sha256:[0-9a-f]{64}"', 'digest: ""', values)
    assert not pattern.search(unpinned), "an empty digest is not matched"


def test_no_private_planning_reference_in_the_new_files() -> None:
    for rel in (
        "renovate.json5",
        "tools/pins.tsv",
        "scripts/pins_refresh.py",
        "scripts/github-settings.sh",
    ):
        text = (ROOT / rel).read_text(encoding="utf-8")
        assert not re.search(r"spec section|design doc", text, re.IGNORECASE), rel


def test_renovate_maintains_uv_lock_and_moves_the_uv_pin_with_its_image() -> None:
    cfg = renovate()
    assert cfg["lockFileMaintenance"]["enabled"] is True
    assert cfg["minimumReleaseAge"] == "7 days"
    rule = next(r for r in cfg["packageRules"] if r.get("groupName") == "uv")
    assert set(rule["matchPackageNames"]) == {"astral-sh/uv", "ghcr.io/astral-sh/uv"}


def test_one_pull_request_moves_setuptools_scm_in_the_dev_group_and_the_build_constraints() -> None:
    rules = renovate()["packageRules"]
    names = [r["description"] for r in rules]
    (rule,) = [r for r in rules if set(r.get("matchPackageNames", ())) & set(SCM_PACKAGES)]
    assert set(rule["matchPackageNames"]) == set(SCM_PACKAGES)
    assert rule["groupName"]
    assert not {"matchUpdateTypes", "matchManagers", "matchFileNames", "enabled"} & set(rule)
    # After the major rule (groupName null), so a major joins the group too.
    assert names.index(rule["description"]) > names.index(
        "Major updates: one pull request each, never grouped"
    )
    assert "build-constraint-dependencies" in " ".join(rule["prBodyNotes"])
    # The two places the rule moves (test_release_versions.py keeps their versions equal).
    pyproject = (ROOT / "pyproject.toml").read_text(encoding="utf-8")
    for name in SCM_PACKAGES:
        assert pyproject.count(f'"{name}==') == 2, name  # noqa: PLR2004 - dev group and build constraint


def test_uv_lock_maintenance_is_not_blocked_by_the_release_age_check() -> None:
    # A lock refresh has no release timestamp: with minimumReleaseAge set, the default
    # timestamp-required behaviour would create no branch. uv's exclude-newer and pnpm's
    # minimumReleaseAge (each pnpm-workspace.yaml) hold the 7 days.
    rules = renovate()["packageRules"]
    rule = next(r for r in rules if r.get("matchUpdateTypes") == ["lockFileMaintenance"])
    assert rule["matchManagers"] == ["pep621", "npm", "mise"]
    assert "minimumReleaseAge" in rule
    assert rule["minimumReleaseAge"] is None
    # An update with no release timestamp is held by the default timestamp-required behaviour.
    assert rule["minimumReleaseAgeBehaviour"] == "timestamp-optional"
    assert renovate()["minimumReleaseAge"] == "7 days"


def test_the_envoy_distroless_tag_is_versioned_so_new_releases_are_proposed() -> None:
    """`distroless-vX.Y.Z` is not a version Renovate's docker versioning can parse: without a rule
    only the digest of the same tag is refreshed and a new Envoy patch or minor never proposed."""
    dockerfile = (ROOT / "Dockerfile.waf").read_text(encoding="utf-8")
    tag = re.search(r"^FROM envoyproxy/envoy:(\S+)@sha256:", dockerfile, re.MULTILINE)
    assert tag
    rule = next(
        r for r in renovate()["packageRules"] if r.get("matchPackageNames") == ["envoyproxy/envoy"]
    )
    assert rule["pinDigests"] is True
    versioning = re.fullmatch(r"regex:(.+)", rule["versioning"])
    assert versioning
    pattern = _compile(versioning[1])
    found = pattern.fullmatch(tag[1])
    assert found
    assert found.group("major") + "." + found.group("minor") + "." + found.group("patch") == (
        tag[1].removeprefix("distroless-v")
    )
    for other in ("v1.39.6", "distroless-dev", "contrib-v1.39.6", "distroless-v1.39-latest"):
        assert not pattern.fullmatch(other), other


def test_the_replay_runner_image_tag_is_versioned_by_its_date_and_keeps_its_digest() -> None:
    """`act-24.04-YYYYMMDD` is not a version docker versioning can order: the eight digits are."""
    dockerfile = (ROOT / "scripts" / "ci" / "ci-replay.Dockerfile").read_text(encoding="utf-8")
    found = re.search(
        r"^FROM ghcr\.io/catthehacker/ubuntu:(\S+)@sha256:[0-9a-f]{64}$", dockerfile, re.MULTILINE
    )
    assert found
    rule = next(
        r
        for r in renovate()["packageRules"]
        if r.get("matchPackageNames") == ["ghcr.io/catthehacker/ubuntu"]
    )
    assert rule["pinDigests"] is True
    assert "minimumReleaseAge" not in rule
    assert renovate()["minimumReleaseAge"] == "7 days"
    versioning = re.fullmatch(r"regex:(.+)", rule["versioning"])
    assert versioning
    pattern = _compile(versioning[1])
    match = pattern.fullmatch(found[1])
    assert match
    assert match.group("patch") == found[1].rsplit("-", 1)[1]
    for other in ("act-24.04", "latest", "act-24.04-2026", "full-24.04-20261208"):
        assert not pattern.fullmatch(other), other


def test_every_other_new_pin_has_a_tag_renovate_versions_by_default() -> None:
    """The other new pins use plain semver or a version-suffix tag (docker versioning reads it)."""
    values = (ROOT / "charts" / "app" / "values.yaml").read_text(encoding="utf-8")
    dockerfile = (ROOT / "Dockerfile.waf").read_text(encoding="utf-8")
    tags = re.findall(r"^\s+tag: [\"']?(\S+?)[\"']?\n\s+digest: \"sha256:", values, re.MULTILINE)
    tags += re.findall(r"^FROM debian:(\S+)@", dockerfile, re.MULTILINE)
    assert tags
    for tag in tags:
        assert re.fullmatch(r"\d+(\.\d+)*(-[a-z]+)?", tag), tag


def test_a_github_tool_of_mise_toml_gets_the_version_without_the_v_of_its_tag() -> None:
    """squawk 2.76.0 was proposed as v2.76.0, which the pins check refuses."""
    [rule] = [r for r in renovate()["packageRules"] if r.get("matchDepNames") == ["/^github:/"]]
    assert rule["matchManagers"] == ["mise"]
    assert rule["matchFileNames"] == ["mise.toml"]
    pattern = _compile(rule["extractVersion"])
    for tag in ("v2.76.0", "2.76.0"):
        match = pattern.search(tag)
        assert match is not None
        assert match.group("version") == "2.76.0"
    pinned = re.findall(r'^"github:[^"]+" = (?:"|\{ version = ")([^"]+)"', MISE, re.MULTILINE)
    assert pinned
    assert not [v for v in pinned if v.startswith("v")]


def test_renovates_own_values_reader_puts_no_digest_into_a_tag() -> None:
    """The digest has its own key, which the regex manager for split keys updates."""
    rules = renovate()["packageRules"]
    pinning = [r for r in rules if "pinDigests" in r]
    assert pinning[-1]["matchManagers"] == ["helm-values"]
    assert pinning[-1]["pinDigests"] is False


CRD_SOURCES = ROOT / "charts" / "app" / "ci" / "crds" / "sources.tsv"


def test_every_crd_source_row_is_seen_once_and_its_url_follows_the_version() -> None:
    """The pinned upstream CRDs (kubeconform's schemas) get version updates like the tool pins."""
    text = CRD_SOURCES.read_text(encoding="utf-8")
    managers = _managers("ci/crds/sources")
    assert len(managers) == 1
    (manager,) = managers
    assert manager["datasourceTemplate"] == "github-releases"
    rows = [ln for ln in text.splitlines() if ln and not ln.startswith("#")]
    assert rows
    for row in rows:
        name, version, url, _sha, _kinds = row.split("\t")
        hits = [m for ms in manager["matchStrings"] for m in _compile(ms).finditer(row + "\n")]
        assert len(hits) == 1, f"{name}: matched {len(hits)} times"
        match = hits[0]
        assert match.group("depName") == name
        assert match.group("currentValue") == version
        assert url in match.group(0), f"{name}: the match stops short of the url"
        assert re.fullmatch(r"[\w.-]+/[\w.-]+", match.group("packageName")), name
        assert not re.search(r"[0-9a-f]{64}", match.group(0)), f"{name}: the sha256 is not matched"
        assert version not in match.group(0).replace(version, "99.9.9")
    extract = re.compile(
        re.sub(r"\(\?<([A-Za-z]+)>", r"(?P<\1>", manager["extractVersionTemplate"])
    )
    assert extract.fullmatch("v1.7.0")
    assert not extract.fullmatch("helm-chart-2.15.0"), "a chart release is not a CRD version"


def test_the_drift_note_covers_the_crd_sources() -> None:
    rule = next(
        r
        for r in renovate()["packageRules"]
        if "tools/pins.tsv" in r.get("matchFileNames", ()) and "prBodyNotes" in r
    )
    assert "charts/app/ci/crds/sources.tsv" in rule["matchFileNames"]
    notes = {
        tuple(r["matchManagers"]): r
        for r in renovate()["packageRules"]
        if r.get("matchFileNames") == ["mise.toml"] and "prBodyNotes" in r
    }
    assert set(notes) == {("mise",), ("custom.regex",)}
    assert "mise lock" in notes[("mise",)]["prBodyNotes"][0]
    by_hand = notes[("custom.regex",)]
    assert set(by_hand["matchDepNames"]) == MISE_BY_REGEX
    assert "make pins-refresh" in by_hand["prBodyNotes"][0]
    assert "does not run `mise lock`" in by_hand["prBodyNotes"][0]


ADMISSION_IMAGE_FILES = ("deploy/policies/test/kyverno-values.yaml",)
# tests/k8s/_kube.py holds the throwaway registry the admission and deploy tests share.
# The External Secrets test's OpenBao, and the operator's images the guide and that test install.
KIND_IMAGE_FILES = (
    *ADMISSION_IMAGE_FILES,
    "tests/k8s/_kube.py",
    "tests/k8s/test_tracing_redis.py",
    "tests/k8s/test_external_secrets.py",
    "deploy/external-secrets/external-secrets-values.yaml",
)


def _file_managers(rel: str) -> list[dict[str, Any]]:
    """The managers whose file patterns (JavaScript regexes between slashes) match the path."""
    return [
        m
        for m in renovate()["customManagers"]
        if any(re.search(p.strip("/"), rel) for p in m["managerFilePatterns"])
    ]


def test_every_kind_test_file_with_an_image_digest_is_listed() -> None:
    pinned = {
        f"tests/k8s/{p.name}"
        for p in (ROOT / "tests" / "k8s").glob("*.py")
        if re.search(r"sha256:[a-f0-9]{64}", p.read_text(encoding="utf-8"))
    }
    assert pinned <= set(KIND_IMAGE_FILES), pinned - set(KIND_IMAGE_FILES)


@pytest.mark.parametrize("rel", KIND_IMAGE_FILES)
def test_every_image_digest_of_the_kind_tests_is_seen_by_one_manager(rel: str) -> None:
    """Each pinned digest is matched once, with its tag, so a tag never moves without its digest."""
    text = (ROOT / rel).read_text(encoding="utf-8")
    digests = re.findall(r"sha256:[a-f0-9]{64}", text)
    assert digests, rel
    matches = [
        m
        for mgr in _file_managers(rel)
        for ms in mgr["matchStrings"]
        for m in _compile(ms).finditer(text)
        if "currentDigest" in m.groupdict()
    ]
    assert sorted(m.group("currentDigest") for m in matches) == sorted(digests), rel
    for match in matches:
        assert match.group("currentValue"), match.group(0)
        assert "/" in match.group("depName"), match.group(0)


def test_the_kyverno_group_holds_the_cli_the_chart_and_the_images() -> None:
    rule = next(r for r in renovate()["packageRules"] if r.get("groupName") == "kyverno")
    values = (ROOT / ADMISSION_IMAGE_FILES[0]).read_text(encoding="utf-8")
    images = re.findall(r"^\s*# renovate: image=([\w./-]+)$", values, re.MULTILINE)
    assert images
    assert set(rule["matchPackageNames"]) == {"kyverno/kyverno", "kyverno", *images}


def _title_pattern() -> re.Pattern[str]:
    """The Conventional Commit pattern the shared CI's title check enforces."""
    types = "build|chore|ci|docs|feat|fix|perf|refactor|revert|style|test"
    return re.compile(rf"^({types})(\([a-z0-9][a-z0-9,._/-]*\))?!?: [^ ].*$")


def test_renovate_titles_are_always_fix_deps_conventional_commits() -> None:
    cfg = renovate()
    assert cfg["semanticCommits"] == "enabled"  # never auto-detected
    assert (cfg["semanticCommitType"], cfg["semanticCommitScope"]) == ("fix", "deps")
    assert cfg["lockFileMaintenance"]["semanticCommitType"] == "fix"
    last = cfg["packageRules"][-1]  # applied after every preset and earlier rule
    assert last["matchPackageNames"] == ["*"]
    assert (last["semanticCommitType"], last["semanticCommitScope"]) == ("fix", "deps")
    others = [r for r in cfg["packageRules"][:-1] if "semanticCommitType" in r]
    assert not others, [r["description"] for r in others]
    title = f"{cfg['semanticCommitType']}({cfg['semanticCommitScope']}): update dependency x to v2"
    assert _title_pattern().match(title)


def test_typescript_majors_wait_for_dashboard_approval_with_a_note_on_typescript_eslint() -> None:
    """TypeScript 7 lacks the JavaScript API that typescript-eslint and openapi-typescript call."""
    rules = {r["description"]: r for r in renovate()["packageRules"]}
    hold = rules["TypeScript majors wait for approval on the dependency dashboard"]
    assert hold["matchManagers"] == ["npm"]
    assert hold["matchPackageNames"] == ["typescript"]
    assert hold["matchUpdateTypes"] == ["major"]
    assert hold["dependencyDashboardApproval"] is True
    note = rules["typescript-eslint: say when the TypeScript major can be approved"]
    assert note["matchPackageNames"] == ["typescript-eslint"]
    assert "dependency dashboard" in note["prBodyNotes"][0]
    assert "make openapi-drift-check" in note["prBodyNotes"][0]


def test_every_pnpm_lockfile_gets_dependabot_security_updates() -> None:
    """Without an entry, a security pull request for that lockfile misses the `fix(deps)` title.
    Dependabot's `npm` ecosystem reads pnpm-lock.yaml too."""
    tracked = subprocess.run(
        [GIT, "ls-files", "*pnpm-lock.yaml"],
        cwd=ROOT,
        capture_output=True,
        text=True,
        check=True,
    ).stdout.split()
    lockdirs = {"/" + str(Path(p).parent) for p in tracked if "node_modules/" not in p}
    assert lockdirs
    npm = [
        u
        for u in yaml.safe_load(DEPENDABOT.read_text(encoding="utf-8"))["updates"]
        if u["package-ecosystem"] == "npm"
    ]
    dirs = {d for u in npm for d in u.get("directories", [u.get("directory")])}
    assert lockdirs <= dirs


def test_dependabot_security_titles_are_fix_deps_conventional_commits() -> None:
    for update in yaml.safe_load(DEPENDABOT.read_text(encoding="utf-8"))["updates"]:
        assert update["commit-message"] == {"prefix": "fix(deps)"}, update["package-ecosystem"]
        # Dependabot inserts ": " after a prefix that ends in ")".
        title = f"{update['commit-message']['prefix']}: bump x from 1.0.0 to 1.0.1"
        assert _title_pattern().match(title)


def test_scorecard_action_never_proposes_the_unpullable_v2_6_0() -> None:
    rules = [
        r
        for r in renovate()["packageRules"]
        if r.get("matchPackageNames") == ["ossf/scorecard-action"]
    ]
    assert len(rules) == 1
    assert "scorecard-action#1752" in rules[0]["description"]
    allowed = rules[0]["allowedVersions"]
    assert allowed.startswith("!/")
    assert allowed.endswith("/")
    excluded = re.compile(allowed[2:-1])
    for version in ("v2.6.0", "2.6.0"):
        assert excluded.search(version), version
    for version in ("v2.6.1", "v2.7.0", "v2.5.0"):
        assert not excluded.search(version), version


# --- the toolchain: mise.toml (and mise.lock) read by Renovate's mise manager ---


def test_the_mise_manager_reads_mise_toml_and_the_lock_is_maintained_with_it() -> None:
    cfg = renovate()
    assert cfg["mise"]["enabled"] is True
    assert cfg["mise"]["managerFilePatterns"] == ["/^mise\\.toml$/"]
    assert re.search(cfg["mise"]["managerFilePatterns"][0].strip("/"), "mise.toml")
    assert not re.search(cfg["mise"]["managerFilePatterns"][0].strip("/"), "docs/mise.toml")
    # The root lockFileMaintenance covers every manager with a lock file, mise.lock among them.
    assert cfg["lockFileMaintenance"]["enabled"] is True
    assert (ROOT / "mise.lock").is_file()
    assert cfg["minimumReleaseAge"] == "7 days"


def test_nothing_in_pins_tsv_is_matched_for_a_tool_that_moved_to_mise() -> None:
    """A moved tool's row (any url a vendor uses) is matched by no pins.tsv manager."""
    urls = (
        "https://github.com/o/{n}/releases/download/v1.0.0/{n}-linux-amd64.tar.gz",
        "https://github.com/o/{n}/archive/refs/tags/v1.0.0.tar.gz",
        "https://get.helm.sh/helm-v1.0.0-linux-amd64.tar.gz",
        "https://dl.k8s.io/release/v1.0.0/bin/linux/amd64/kubectl",
        "https://nodejs.org/dist/v1.0.0/node-v1.0.0-linux-x64.tar.xz",
    )
    managers = _managers("pins")
    for name in sorted(MOVED):
        for url in urls:
            row = f"{name}\t1.0.0\tlinux-amd64\t{url.format(n=name)}\t{'a' * 64}\n"
            for manager in managers:
                for match_string in manager["matchStrings"]:
                    assert not _compile(match_string).search(row), (name, url)


def test_the_regex_managers_read_exactly_the_mise_entries_the_mise_manager_cannot() -> None:
    managers = {m["packageNameTemplate"]: m for m in _managers("mise")}
    assert set(managers) == {"helm/helm", "kubernetes/kubernetes"}
    # Helm tags v<version> in its releases; Kubernetes is read by its tags.
    assert managers["helm/helm"]["datasourceTemplate"] == "github-releases"
    assert managers["kubernetes/kubernetes"]["datasourceTemplate"] == "github-tags"
    found = {}
    for manager in managers.values():
        assert manager["managerFilePatterns"] == ["/^mise\\.toml$/"]
        assert manager["extractVersionTemplate"] == "^v(?<version>.+)$"
        for ms in manager["matchStrings"]:
            for m in _compile(ms).finditer(MISE):
                found[m.group("depName")] = m.group("currentValue")
                assert not re.search(r"[0-9a-f]{64}", m.group(0))
                assert m.group("currentValue") in m.group(0)
                assert "99.9.9" in m.group(0).replace(m.group("currentValue"), "99.9.9")
    assert set(found) == MISE_BY_REGEX
    assert found == {name: pin(name) for name in MISE_BY_REGEX}


def test_the_mise_manager_leaves_helm_and_kubectl_to_the_regex_managers() -> None:
    rule = next(
        r
        for r in renovate()["packageRules"]
        if r.get("matchManagers") == ["mise"] and r.get("enabled") is False
    )
    assert rule["matchFileNames"] == ["mise.toml"]
    assert set(rule["matchDepNames"]) == {
        "helm3",
        "helm4",
        "kubectl-floor",
        "aqua:kubernetes/kubernetes/kubectl",
    }
    config_tools = tomllib.loads(MISE)["tools"]
    assert "aqua:kubernetes/kubernetes/kubectl" in config_tools
    for depname in rule["matchDepNames"]:
        assert depname in config_tools or depname in tomllib.loads(MISE)["tool_alias"]


def test_every_other_mise_tool_is_a_name_the_mise_manager_resolves() -> None:
    """The manager reads `aqua:<owner>/<repo>` (a github_release package), `github:` and `core:`."""
    skipped = {"aqua:kubernetes/kubernetes/kubectl", *MISE_BY_REGEX}
    for key in tomllib.loads(MISE)["tools"]:
        if key not in skipped:
            assert re.fullmatch(r"(aqua|github|core):[\w.-]+(/[\w.-]+)?", key), key


def test_the_pins_that_must_stay_equal_are_grouped_with_the_mise_entries() -> None:
    rules = {r.get("groupName"): r for r in renovate()["packageRules"] if r.get("groupName")}
    # uv: the mise.toml entry and the image tag in Dockerfile.backend (a test keeps them equal).
    assert "astral-sh/uv" in rules["uv"]["matchPackageNames"]
    # Kyverno: the CLI in mise.toml with the chart row in pins.tsv and the chart's images.
    assert "kyverno/kyverno" in rules["kyverno"]["matchPackageNames"]
    # Node: mise.toml with the version files and the Dockerfile images.
    assert "mise" in rules["node"]["matchManagers"]
    assert "custom.regex" not in rules["node"]["matchManagers"], "no node row is left in pins.tsv"
    # Helm 3 stays on 3.x, in mise.toml now.
    helm3 = next(r for r in renovate()["packageRules"] if r.get("matchDepNames") == ["helm3"])
    assert helm3["allowedVersions"] == "<4"
    assert helm3["matchFileNames"] == ["mise.toml"]
    # kubectl and its floor follow the cluster: no minor or major bump proposed.
    kubectl = next(
        r
        for r in renovate()["packageRules"]
        if "kubectl-floor" in r.get("matchDepNames", ()) and r.get("matchUpdateTypes")
    )
    assert kubectl["enabled"] is False
    assert kubectl["matchFileNames"] == ["mise.toml"]
    assert {"minor", "major"} == set(kubectl["matchUpdateTypes"])


def test_zizmor_is_read_by_the_mise_manager_and_by_no_pins_manager() -> None:
    key = "aqua:zizmorcore/zizmor"
    assert key in tomllib.loads(MISE)["tools"]
    assert re.fullmatch(r"(aqua|github|core):[\w.-]+(/[\w.-]+)?", key)
    names = set()
    for manager in _managers("pins"):
        for ms in manager["matchStrings"]:
            names |= {m.group("depName") for m in _compile(ms).finditer(PINS)}
    assert "zizmor" not in names
    assert {"pip-audit", "schemathesis", "yamale", "yamllint"} <= names
    # The python row is not a PyPI package: its lookup stays disabled.
    assert any(r.get("matchDepNames") == ["python"] for r in renovate()["packageRules"])


def test_pnpm_moves_in_one_pull_request_with_a_note_for_the_image_and_the_locks() -> None:
    rule = next(r for r in renovate()["packageRules"] if r.get("groupName") == "pnpm")
    # The mise manager's depName is the mise.toml key, its packageName the bare repository
    # (pnpm/pnpm); the npm manager's packageManager dependency is depName pnpm.
    assert set(rule["matchDepNames"]) == {"pnpm", "aqua:pnpm/pnpm"}
    assert "matchPackageNames" not in rule
    note = " ".join(rule["prBodyNotes"])
    assert "make pins-refresh" in note
    assert "Dockerfile.frontend" in note
    assert "Dockerfile.frontend-astro" in note
    assert "pnpm-lock.yaml" in note


# Renovate's mise manager: depName is the mise.toml key (aqua:astral-sh/uv, core:node, or an alias
# such as helm3), packageName the bare name (astral-sh/uv, node). matchPackageNames does not fall
# back to depName.
MISE_TOOLS = tomllib.loads((ROOT / "mise.toml").read_text(encoding="utf-8"))["tools"]


def _mise_package_name(key: str) -> str:
    return key.split(":", 1)[1]


def _rule(start: str) -> dict[str, Any]:
    rules = renovate()["packageRules"]
    return next(r for r in rules if str(r.get("description", "")).startswith(start))


LEAVES = "The mise manager leaves helm and kubectl"
MISE_RULES = [
    ("uv:", "matchPackageNames", "aqua:astral-sh/uv"),
    ("Kyverno:", "matchPackageNames", "aqua:kyverno/kyverno"),
    ("node stays on", "matchPackageNames", "core:node"),
    ("pnpm:", "matchDepNames", "aqua:pnpm/pnpm"),
    ("lychee:", "matchDepNames", "aqua:lycheeverse/lychee"),
    ("jq:", "matchDepNames", "aqua:jqlang/jq"),
    (LEAVES, "matchDepNames", "aqua:kubernetes/kubernetes/kubectl"),
    (LEAVES, "matchDepNames", "helm3"),
    (LEAVES, "matchDepNames", "helm4"),
    (LEAVES, "matchDepNames", "kubectl-floor"),
]


@pytest.mark.parametrize(("description", "field", "wanted"), MISE_RULES)
def test_each_rule_for_a_mise_entry_matches_the_key_the_mise_manager_extracts(
    description: str, field: str, wanted: str
) -> None:
    assert wanted in MISE_TOOLS, wanted
    rule = _rule(description)
    name = wanted if field == "matchDepNames" else _mise_package_name(wanted)
    assert name in rule[field], (description, field, name)


def test_no_package_name_match_spells_a_mise_backend_prefix() -> None:
    """`aqua:x/y`, `github:x/y` and `core:x` are depNames; as a packageName they never match."""
    for rule in renovate()["packageRules"]:
        for name in rule.get("matchPackageNames", []):
            assert not re.match(r"(aqua|github|core):", name), (rule.get("description"), name)


# Debian fixes: the Dockerfiles' DEBIAN_FIXES pins are read from packages.debian.org.
DOCKERFILES = kept(
    (
        "Dockerfile.backend",
        "Dockerfile.frontend",
        "Dockerfile.frontend-astro",
        "Dockerfile.waf",
    )
)
CODENAMES = {"12": "bookworm", "13": "trixie", "14": "forky"}


def _debian_manager() -> dict[str, Any]:
    return next(m for m in renovate()["customManagers"] if m.get("depTypeTemplate") == "debian-fix")


def test_every_debian_fixes_pin_is_seen_by_the_debian_manager() -> None:
    manager = _debian_manager()
    outer, inner = (_compile(s) for s in manager["matchStrings"])
    assert manager["matchStringsStrategy"] == "recursive"
    for rel in DOCKERFILES:
        assert any(re.search(p.strip("/"), rel) for p in manager["managerFilePatterns"]), rel
        text = (ROOT / rel).read_text(encoding="utf-8")
        arg = re.search(r'^ARG DEBIAN_FIXES="([^"]*)"$', text, re.MULTILINE)
        assert arg, rel
        expected = [tuple(entry.split("=", 1)) for entry in arg.group(1).split()]
        found = [
            (m.group("depName"), m.group("currentValue"))
            for block in outer.finditer(text)
            for m in inner.finditer(block.group(0))
        ]
        assert found == expected, rel  # an empty list (the usual state) passes
    # A fixed sample: an epoch and a `~` in the version.
    sample = 'ARG DEBIAN_FIXES="libc6=2.41-12+deb13u6 foo=1:2.3-4 libssl3t64=3.5.10-1~deb13u1"'
    assert [
        (m.group("depName"), m.group("currentValue"))
        for block in outer.finditer(sample)
        for m in inner.finditer(block.group(0))
    ] == [
        ("libc6", "2.41-12+deb13u6"),
        ("foo", "1:2.3-4"),
        ("libssl3t64", "3.5.10-1~deb13u1"),
    ]


def test_the_debian_datasource_reads_the_suite_of_the_base_images() -> None:
    majors: set[str] = set()
    codenames: set[str] = set()
    for rel in DOCKERFILES:
        text = (ROOT / rel).read_text(encoding="utf-8")
        for line in re.findall(r"^FROM .*$", text, re.MULTILINE):
            majors.update(re.findall(r"debian(\d+)", line))
            majors.update(re.findall(r"debian:(\d+)-slim", line))
            codenames.update(re.findall(r"-(bookworm|trixie|forky)-", line))
    assert len(majors) == 1, majors
    codename = CODENAMES[majors.pop()]
    url = renovate()["customDatasources"]["debian-packages"]["defaultRegistryUrlTemplate"]
    assert f"/{codename}/amd64/" in url
    assert codenames <= {codename}


def test_the_debian_transform_keeps_the_whole_version() -> None:
    template = renovate()["customDatasources"]["debian-packages"]["transformTemplates"][0]
    found = re.fullmatch(
        r".*\$replace\(\$replace\(version, /(.+?)/, \"\"\), /(.+?)/, \"\"\).*", template
    )
    assert found, template
    first, second = found.groups()
    # JSONata regexes are JavaScript's; for these two, Python's `re` reads them the same way.
    one, two = re.compile(first), re.compile(second)

    def version(text: str) -> str:
        return two.sub("", one.sub("", text))

    assert version("<h1>Package: libc6 (2.41-12+deb13u6)") == "2.41-12+deb13u6"
    assert version("<h1>Package: foo (1:2.3-4) [security]") == "1:2.3-4"


def test_debian_fixes_open_at_once_as_one_security_pull_request() -> None:
    rules = renovate()["packageRules"]
    (rule,) = (r for r in rules if r.get("matchDepTypes") == ["debian-fix"])
    assert (
        rule["description"] == "Debian security fixes in the images: at once, as one pull request"
    )
    assert rule["groupName"] == "Debian security fixes in the images"
    assert rule["schedule"] == ["at any time"]
    assert rule["minimumReleaseAge"] is None
    assert rule["addLabels"] == ["security"]
    assert len(rule["prBodyNotes"]) == 1
    weekly = next(i for i, r in enumerate(rules) if r["description"].startswith("Weekly group"))
    assert rules.index(rule) > weekly
    assert _debian_manager()["depTypeTemplate"] == "debian-fix"


def test_the_debian_datasource_is_named_in_one_place_only() -> None:
    cfg = renovate()
    assert json.dumps(cfg).count("custom.debian-packages") == 1
    assert _debian_manager()["datasourceTemplate"] == "custom.debian-packages"
    assert not [r for r in cfg["packageRules"] if "matchDepTypes" in r and "matchDatasources" in r]


@needs_astro
def test_the_static_frontends_go_module_follows_go_sum_and_the_toolchain_moves_as_one() -> None:
    assert (ROOT / "frontend-astro/server/go.mod").is_file()
    rules = renovate()["packageRules"]
    tidy = next(r for r in rules if r.get("matchManagers") == ["gomod"])
    assert tidy["postUpdateOptions"] == ["gomodTidy"]
    indirect = next(r for r in rules if r.get("matchDepTypes") == ["indirect"])
    assert indirect["matchManagers"] == ["gomod"]
    assert indirect["enabled"] is True
    assert indirect["groupName"] == "go indirect modules"
    assert indirect["schedule"] == ["before 6am on monday"]
    line = next(r for r in rules if r.get("matchDepTypes") == ["golang"])
    assert line["matchManagers"] == ["gomod"]
    assert line["matchDepNames"] == ["go"]
    assert line["rangeStrategy"] == "bump"
    # They sit after the weekly group, which would otherwise rename the group.
    weekly = next(i for i, r in enumerate(rules) if r.get("groupName") == "minor and patch updates")
    assert weekly < rules.index(indirect)
    toolchain = next(r for r in rules if r.get("groupName") == "go toolchain")
    assert set(toolchain["matchManagers"]) == {"gomod", "dockerfile"}
    assert set(toolchain["matchPackageNames"]) == {"go", "golang"}
    # The Dockerfile's images are read by Renovate's dockerfile manager: no custom regex is needed.
    assert "enabledManagers" not in renovate()
