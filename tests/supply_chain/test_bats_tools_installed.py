"""The bats suites run in the shared CI's shell gate: it must install every pinned tool those tests
use, but for a bats file that skips there and runs in a job of ci.yml, which must install them."""

from __future__ import annotations

import re
from pathlib import Path

from tests.supply_chain._pins import listing
from tests.supply_chain._workflows import REPO, workflow

# Tools the bats tests mention but never run for real; each needs a reason.
STUBBED = {
    "kubectl": "the tests put a stub kubectl on PATH",
    "kubectl-floor": "the kind-deploy tests put a stub kubectl-floor on PATH",
    "helm4": "the k8s-bootstrap, k8s-env and kind-deploy tests put a stub helm on PATH",
    "kind": "an awk variable in the migration helper; the kind-up and kind-deploy tests stub kind",
    "ct": "the kind-deploy tests put a stub ct on PATH",
    "cosign": "named in an error message the scaffolder tests print",
    "python": "the backend virtualenv's interpreter, not a downloaded pin",
    "node": "named in rebuild-and-roll.sh's probe commands; the kind-forward tests stub it",
    "helm-unittest": "the adopted-copy tests stub it",
    "pnpm": "named in image-checks.sh's list of binaries an image must not hold; nothing runs it",
    "kubeconform": "in kubeconform.sh's install hint; sha256.bats stops it at its pin check",
    "hadolint": "the hadolint-script tests put a stub hadolint on PATH",
    "yamllint": "the yamllint-values tests put a stub yamllint on PATH",
    "k8s-openapi": "sha256.bats gives kubeconform.sh a fixture spec in place of the pinned one",
}
# What the shared CI's shell gate installs for the bats files: the default of its `bats-tools`
# input, which ci.yml keeps (tests/supply_chain/test_workflows_shared_ci.py).
SHARED_BATS_TOOLS = frozenset(
    [
        "shellcheck",
        "shfmt",
        "bats",
        "yq",
        "kyverno",
        "squawk",
        "oasdiff",
        "lychee",
        "helm4",
        "promtool",
        "jq",
        "mise",
    ]
)
# Bats files that skip in the shared CI's shell gate and run in a job of ci.yml, named with why.
ELSEWHERE = {
    "adopt-e2e.bats": (
        "adopted",
        "needs the backend's ruff and the pinned helm, which `adopted` installs",
    ),
}
# Bats files that name many scripts but run none of their tools, each with its reason: only
# their own calls count.
READS_ONLY = {
    "local-loop-check.bats": (
        "runs a copy of the script in a repository whose scripts and tools are stand-ins"
    ),
    "shell-standard.bats": (
        "reads the owned scripts as text and runs their --help on a PATH without our tools"
    ),
}
# A tool name in command position: line start, after a pipe, `;`, `&&`, `$(`, a backtick, or a
# keyword that runs its argument (`run`, `command -v`, `need_cmd`, ...).
_PREFIX = (
    r"(?:^[ \t]*|[|&;][ \t]*|\$\([ \t]*|`[ \t]*"
    r"|\b(?:run|exec|command -v|need_cmd|then|do|else)[ \t]+(?:![ \t]+)?)"
)
_SCRIPT_REF = re.compile(r"(?:scripts|infra)/[\w/.-]+\.sh")


def pinned_tools() -> set[str]:
    return set(listing())


def _code(path: Path) -> str:
    lines = path.read_text(encoding="utf-8").splitlines()
    return "\n".join(ln for ln in lines if not ln.lstrip().startswith("#"))


def _scripts_of(text: str, root: Path) -> set[Path]:
    return {root / m for m in _SCRIPT_REF.findall(text) if (root / m).is_file()}


def tools_used(bats: Path, root: Path, tools: set[str]) -> set[str]:
    """Tools run by a bats file or the scripts it runs (directly or one script deep)."""
    text = _code(bats)
    scripts = set() if bats.name in READS_ONLY else _scripts_of(text, root)
    for script in set(scripts):
        scripts |= _scripts_of(_code(script), root)
    text += "\n" + "\n".join(_code(s) for s in sorted(scripts) if s.name != "tools.sh")
    called = {
        t
        for t in tools
        if re.search(_PREFIX + re.escape(t) + r"(?=\s|$|[;|&])", text, re.MULTILINE)
    }
    # An install hint (`scripts/tools.sh install X`) names a tool even where it is not run.
    hinted = {
        t for t in tools if re.search(rf"scripts/tools\.sh install\b[^\n]*\b{re.escape(t)}\b", text)
    }
    return called | hinted


def not_installed(used: set[str], installed: set[str]) -> set[str]:
    """What the job must still install: stubbed tools are exempt."""
    return used - installed - set(STUBBED)


def repo_job_tools(job: str = "shared") -> set[str]:
    if job == "shared":
        return set(SHARED_BATS_TOOLS)
    runs = "\n".join(str(s.get("run", "")) for s in workflow("ci.yml")["jobs"][job]["steps"])
    return {
        t for m in re.finditer(r"scripts/tools\.sh install ([^\n]+)", runs) for t in m[1].split()
    }


def key_names(tool: str, key: str) -> bool:
    """The tool is one hyphen-delimited part of the cache key, not a substring of another word."""
    return f"-{tool}-" in f"-{key}-"


def test_every_bats_tool_is_installed_by_the_job_that_runs_it() -> None:
    tools = pinned_tools()
    for bats in sorted((REPO / "tests" / "scripts").glob("*.bats")):
        job = ELSEWHERE.get(bats.name, ("shared", ""))[0]
        installed = repo_job_tools(job)
        missing = not_installed(tools_used(bats, REPO, tools), installed)
        assert not missing, (
            f"{bats.name} uses {sorted(missing)}; the {job} job installs {sorted(installed)}"
        )


def test_a_bats_file_run_elsewhere_is_run_by_that_job() -> None:
    for name, (job, _reason) in ELSEWHERE.items():
        runs = "\n".join(str(s.get("run", "")) for s in workflow("ci.yml")["jobs"][job]["steps"])
        assert f"bats tests/scripts/{name}" in runs, (name, job)
        assert "bats" in repo_job_tools(job), job


def test_the_adopted_job_installs_every_tool_the_copys_bats_suites_use() -> None:
    """The `adopted` job runs the bats files of the copy's `tests/scripts/` off pull requests."""
    tools = pinned_tools()
    installed = repo_job_tools("adopted")
    for bats in sorted((REPO / "tests" / "scripts").glob("*.bats")):
        missing = not_installed(tools_used(bats, REPO, tools), installed)
        assert not missing, (bats.name, sorted(missing))


def test_of_a_file_that_only_reads_scripts_its_own_calls_count(tmp_path: Path) -> None:
    (tmp_path / "scripts").mkdir()
    (tmp_path / "scripts" / "audit.sh").write_text("uv sync\n", encoding="utf-8")
    body = 'OWNED="\n  scripts/audit.sh\n"\n@test "x" {\n  run oasdiff diff\n}\n'
    for name, expected in (("shell-standard.bats", {"oasdiff"}), ("a.bats", {"oasdiff", "uv"})):
        bats = tmp_path / name
        bats.write_text(body, encoding="utf-8")
        assert tools_used(bats, tmp_path, {"uv", "oasdiff"}) == expected


def test_every_file_that_only_reads_scripts_exists() -> None:
    assert all((REPO / "tests" / "scripts" / name).is_file() for name in READS_ONLY)


def test_the_found_tools_include_the_known_ones() -> None:
    tools = pinned_tools()
    assert "oasdiff" in tools_used(REPO / "tests/scripts/oasdiff.bats", REPO, tools)
    assert "squawk" in tools_used(REPO / "tests/scripts/squawk.bats", REPO, tools)


def test_every_stub_exemption_is_a_pinned_tool() -> None:
    assert set(STUBBED) <= pinned_tools() | {"python"}


# --- self-tests of the detection, on fixture text ---


def _fixture(tmp_path: Path, bats: str, script: str = "", other: str = "") -> Path:
    (tmp_path / "scripts" / "ci").mkdir(parents=True)
    (tmp_path / "scripts" / "ci" / "a.sh").write_text(script, encoding="utf-8")
    (tmp_path / "scripts" / "ci" / "b.sh").write_text(other, encoding="utf-8")
    path = tmp_path / "t.bats"
    path.write_text(bats, encoding="utf-8")
    return path


TOOLS = {"squawk", "yq", "oasdiff", "ct"}


def test_a_direct_call_without_an_install_hint_is_caught(tmp_path: Path) -> None:
    bats = _fixture(tmp_path, '@test "x" {\n  run yq -r . f.yaml\n}\n')
    assert tools_used(bats, tmp_path, TOOLS) == {"yq"}


def test_a_call_in_a_script_the_bats_runs_is_caught(tmp_path: Path) -> None:
    bats = _fixture(tmp_path, "run bash scripts/ci/a.sh\n", script="set -e\nsquawk --version\n")
    assert tools_used(bats, tmp_path, TOOLS) == {"squawk"}


def test_a_call_one_script_deeper_is_caught(tmp_path: Path) -> None:
    bats = _fixture(
        tmp_path,
        "run bash scripts/ci/a.sh\n",
        script='bash "$REPO_ROOT/scripts/ci/b.sh"\n',
        other="x=$(oasdiff breaking a b)\n",
    )
    assert tools_used(bats, tmp_path, TOOLS) == {"oasdiff"}


def test_prose_comments_and_strings_are_not_calls(tmp_path: Path) -> None:
    text = '# yq is great\n@test "squawk gate" {\n  echo "uses oasdiff here"\n}\n'
    assert tools_used(_fixture(tmp_path, text), tmp_path, TOOLS) == set()


def test_an_install_hint_counts(tmp_path: Path) -> None:
    bats = _fixture(
        tmp_path,
        "run bash scripts/ci/a.sh\n",
        script="echo 'run scripts/tools.sh install squawk'\n",
    )
    assert tools_used(bats, tmp_path, TOOLS) == {"squawk"}


def test_a_stubbed_tool_on_the_allowlist_passes() -> None:
    assert not_installed({"kubectl"}, {"yq"}) == set()
    assert not_installed({"kubectl", "oasdiff"}, {"yq"}) == {"oasdiff"}, "a real tool is not exempt"


def test_a_short_tool_name_does_not_match_inside_another_word() -> None:
    assert key_names("kyverno", "tools-repo-kyverno-squawk-Linux-abc")
    assert not key_names("ct", "tools-repo-kyverno-act-x-Linux")
    assert not key_names("yq", "tools-repo-yqx-Linux")
    assert key_names("pip-audit", "tools-pip-audit-Linux")
