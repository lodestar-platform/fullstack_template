"""The calls of the shared CI: ci.yml on every change, security.yml weekly and by hand.

The jobs themselves are the shared repository's; what these tests keep is this repository's side:
the pin, the grants, the inputs, and that `CI OK` cannot pass without the call.
"""

from __future__ import annotations

import re

import pytest
import yaml

from tests.supply_chain._workflows import MERGED_PR_IF, REPO, workflow

SHARED = "/.github/workflows/reusable-"
# ci.yml: a final release tag, as the release calls (a run counts for the release statements and
# the signer's identity ends in a tag). security.yml: a full commit with the same release in its
# comment, since the hardening lint takes no tag for reusable-security.
CALLS = {"ci.yml": ("shared", "ci"), "security.yml": ("security", "security")}
PINS = {
    "ci.yml": re.compile(r"@v\d+\.\d+\.\d+$"),
    "security.yml": re.compile(r"@[0-9a-f]{40} # v\d+\.\d+\.\d+$"),
}
GRANTS = {"contents": "read", "security-events": "write"}
# The PostgreSQL major that the shared CI's backend tests run against (the `postgres` service of
# reusable-backend.yml in the repository of .github/shared-ci.txt, at the release ci.yml calls).
# Held here by hand until the shared gate compares it with the chart.
SHARED_POSTGRES_MAJOR = "16"


def call_line(name: str) -> str:
    text = (REPO / ".github" / "workflows" / name).read_text(encoding="utf-8")
    lines = [
        ln
        for ln in text.splitlines()
        if ln.strip().startswith("uses:") and SHARED in ln and "./" not in ln
    ]
    assert len(lines) == 1, lines
    assert f"{SHARED}{CALLS[name][1]}.yml@" in lines[0]
    return lines[0]


@pytest.mark.parametrize("name", CALLS)
def test_the_call_is_pinned_by_a_final_tag_or_a_full_commit(name: str) -> None:
    assert PINS[name].search(call_line(name)), call_line(name)


def test_the_security_pin_names_the_release_that_ci_calls() -> None:
    release = call_line("ci.yml").rsplit("@", 1)[1]
    assert call_line("security.yml").endswith(f" # {release}")


@pytest.mark.parametrize("name", CALLS)
def test_the_call_grants_read_and_code_scanning_and_passes_no_secret(name: str) -> None:
    job = workflow(name)["jobs"][CALLS[name][0]]
    assert job["permissions"] == GRANTS
    assert "secrets" not in job


def test_ci_calls_the_shared_ci_on_every_event_with_the_projects_inputs() -> None:
    job = workflow("ci.yml")["jobs"]["shared"]
    assert job["if"] == MERGED_PR_IF, "only a merge into the default branch skips it"
    assert "needs" not in job, "no gate may skip the shared CI"
    listed = "infra/security/local/unsigned-base-images.tsv"
    # A unit test runs make ci-chart-tests, whose kubeconform needs the API description beside the shared CI's own list.
    tools = "helm4 helm-unittest kubeconform yq jq node promtool k8s-openapi crd-sources"
    assert job["with"] == {"unsigned-base-images": listed, "unit-tools": tools}
    assert (REPO / listed).is_file()


def test_the_weekly_and_manual_security_run_has_the_production_gates() -> None:
    wf = workflow("security.yml")
    assert set(wf["on"]) == {"schedule", "workflow_dispatch"}
    assert list(wf["jobs"]) == ["security"]
    # Advisory scanners only report, as on main inside the shared CI; the rest keeps its default.
    assert wf["jobs"]["security"]["with"] == {"required-advisory-scanners": False}


def test_dependency_review_exempts_only_the_decided_packages() -> None:
    path = REPO / ".github" / "dependency-review-exceptions.txt"
    entries = [ln for ln in path.read_text(encoding="utf-8").splitlines() if ln and ln[0] != "#"]
    assert len(entries) == len(set(entries)), "no duplicates"
    for entry in entries:
        assert re.fullmatch(r"pkg:(npm|golang)/[a-z0-9%./-]+", entry), entry  # no version, no "*"
    assert set(entries) == {
        "pkg:golang/github.com/alecthomas/chroma/v2",
        "pkg:golang/github.com/zeebo/blake3",
        "pkg:golang/golang.org/x/crypto",
        "pkg:golang/golang.org/x/net",
        "pkg:golang/golang.org/x/sys",
        "pkg:golang/golang.org/x/time",
        "pkg:golang/howett.net/plist",
        "pkg:npm/%40img/sharp-libvips-darwin-arm64",
        "pkg:npm/%40img/sharp-libvips-darwin-x64",
        "pkg:npm/%40img/sharp-libvips-linux-arm",
        "pkg:npm/%40img/sharp-libvips-linux-arm64",
        "pkg:npm/%40img/sharp-libvips-linux-ppc64",
        "pkg:npm/%40img/sharp-libvips-linux-riscv64",
        "pkg:npm/%40img/sharp-libvips-linux-s390x",
        "pkg:npm/%40img/sharp-libvips-linux-x64",
        "pkg:npm/%40img/sharp-libvips-linuxmusl-arm64",
        "pkg:npm/%40img/sharp-libvips-linuxmusl-x64",
        "pkg:npm/%40img/sharp-wasm32",
        "pkg:npm/%40img/sharp-win32-arm64",
        "pkg:npm/%40img/sharp-win32-ia32",
        "pkg:npm/%40img/sharp-win32-x64",
        "pkg:npm/argparse",
        "pkg:npm/caniuse-lite",
        "pkg:npm/parse-statements",
        "pkg:npm/spdx-exceptions",
        "pkg:npm/uri-js",
        "pkg:npm/vscode-css-languageservice",
        "pkg:npm/vscode-html-languageservice",
    }


def test_the_charts_postgres_is_the_major_the_shared_ci_tests_with() -> None:
    values = yaml.safe_load((REPO / "charts" / "app" / "values.yaml").read_text(encoding="utf-8"))
    for key in ("image", "clientImage"):
        tag = values["postgresql"][key]["tag"]
        assert tag.split("-")[0].split(".")[0] == SHARED_POSTGRES_MAJOR, f"{key}: {tag}"
