"""The calls of the shared CI: ci.yml on every change, security.yml weekly and by hand.

The jobs themselves are the shared repository's; what these tests keep is this repository's side:
the pin, the grants, the inputs, and that `CI OK` cannot pass without the call.
"""

from __future__ import annotations

import re

import pytest

from tests.supply_chain._workflows import MERGED_PR_IF, REPO, workflow

SHARED = "/.github/workflows/reusable-"
# A full commit with the release it is, or a final release tag.
PIN = re.compile(r"@(?:[0-9a-f]{40} # v\d+\.\d+\.\d+|v\d+\.\d+\.\d+)$", re.MULTILINE)
CALLS = {"ci.yml": ("shared", "ci"), "security.yml": ("security", "security")}
GRANTS = {"contents": "read", "security-events": "write"}


@pytest.mark.parametrize("name", CALLS)
def test_the_call_is_pinned_to_a_full_commit_or_a_final_tag(name: str) -> None:
    text = (REPO / ".github" / "workflows" / name).read_text(encoding="utf-8")
    lines = [
        ln
        for ln in text.splitlines()
        if ln.strip().startswith("uses:") and SHARED in ln and "./" not in ln
    ]
    assert len(lines) == 1, lines
    assert f"{SHARED}{CALLS[name][1]}.yml@" in lines[0]
    assert PIN.search(lines[0]), lines[0]


def test_both_calls_are_at_the_same_pin() -> None:
    pins = {workflow(n)["jobs"][job]["uses"].split("@")[1] for n, (job, _) in CALLS.items()}
    assert len(pins) == 1, pins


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
    assert job["with"] == {"unsigned-base-images": listed}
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
