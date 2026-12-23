"""The security workflow: blocking vs advisory split, SARIF categories, triggers.

Static, offline.
"""

from __future__ import annotations

import json
import re
import shutil
import subprocess
from pathlib import Path
from typing import Any, cast

import pytest
import yaml

from tests.supply_chain._workflows import (
    ARTIFACT_RETENTION_DAYS,
    MERGED_PR_IF,
    REPO,
    WORKFLOWS,
    load,
    workflow,
)

IMAGES = REPO / ".github" / "container-images.yml"
BLOCKING = {"codeql", "dependency-review", "gitleaks"}
NOTICE = {"code-security-off"}
ADVISORY = {"pip-audit", "advisory"}
CATEGORIES = {"pip-audit", "osv-scanner", "guarddog", "checkov", "kubescape"}


def _wf() -> dict[str, Any]:
    return workflow("security.yml")


def _jobs() -> dict[str, Any]:
    return cast("dict[str, Any]", _wf()["jobs"])


def _runs(job: dict[str, Any]) -> str:
    return "\n".join(s.get("run", "") for s in job["steps"])


def _uploads(job: dict[str, Any]) -> list[dict[str, Any]]:
    return [
        s
        for s in job["steps"]
        if str(s.get("uses", "")).startswith("github/codeql-action/upload-sarif@")
    ]


def test_triggers() -> None:
    on = _wf()["on"]
    assert set(on) == {"workflow_call", "schedule", "workflow_dispatch"}
    (entry,) = on["schedule"]
    minute, hour, *_ = entry["cron"].split()
    assert minute not in ("0", "*"), "an off-hour cron avoids the top-of-hour rush"
    assert hour != "*", "an off-hour cron avoids the top-of-hour rush"


def test_concurrency_never_uses_the_workflow_name() -> None:
    conc = _wf()["concurrency"]
    assert "github.workflow" not in conc["group"], (
        "a called workflow would resolve to the caller's name"
    )
    assert conc["group"].startswith("security-")
    assert conc["cancel-in-progress"] is False


def test_job_set_and_permissions() -> None:
    wf = _wf()
    assert wf["permissions"] == {}
    assert set(wf["jobs"]) == BLOCKING | ADVISORY | NOTICE
    codeql = {"contents": "read", "security-events": "write", "actions": "read"}
    sarif = {"contents": "read", "security-events": "write"}
    read = {"contents": "read"}
    expected = {
        "codeql": codeql,
        "dependency-review": read,
        "gitleaks": read,
        "code-security-off": read,
        "pip-audit": sarif,
        "advisory": sarif,
    }
    for name, job in wf["jobs"].items():
        assert job["permissions"] == expected[name], name
        assert isinstance(job["timeout-minutes"], int), name


def test_blocking_jobs_have_no_continue_on_error() -> None:
    for name in BLOCKING:
        job = _jobs()[name]
        assert "continue-on-error" not in job, name
        assert all("continue-on-error" not in s for s in job["steps"]), name


def test_advisory_jobs_fail_only_on_tool_errors() -> None:
    for name in ADVISORY:
        job = _jobs()[name]
        assert "continue-on-error" not in job, name
        for step in job["steps"]:
            if "continue-on-error" in step:
                assert step["uses"].startswith("github/codeql-action/upload-sarif@"), (name, step)
                assert step["continue-on-error"] is True
        runs = _runs(job)
        assert "::warning" in runs, name
        assert "GITHUB_STEP_SUMMARY" in runs, name
        assert "::error" in runs, f"{name} fails on a tool error"
        assert "SKIPPED" in runs or name == "pip-audit", name
        # The SARIF upload is followed by a failure-only warning; the artifact is always kept.
        (upload,) = _uploads(job)
        assert upload["continue-on-error"] is True
        assert upload["id"]
        assert "hashFiles(" in upload["if"]
        assert "!= ''" in upload["if"]
        warn = [
            s
            for s in job["steps"]
            if f"steps.{upload['id']}.outcome == 'failure'" in str(s.get("if", ""))
        ]
        assert len(warn) == 1, name
        assert "::warning" in warn[0]["run"], name
        arts = [
            s for s in job["steps"] if str(s.get("uses", "")).startswith("actions/upload-artifact@")
        ]
        assert len(arts) == 1, name
        assert arts[0]["with"]["retention-days"] == ARTIFACT_RETENTION_DAYS, name
        assert "always()" in arts[0]["if"]


def test_advisory_wrappers_are_the_single_source() -> None:
    job = _jobs()["advisory"]
    ids = {m["id"]: m for m in job["strategy"]["matrix"]["include"]}
    assert set(ids) == {"osv", "guarddog", "checkov", "kubescape"}
    assert {m["script"] for m in ids.values()} == {
        "scan-osv.sh",
        "scan-malware-heuristic.sh",
        "scan-iac.sh",
        "scan-k8s.sh",
    }
    assert job["strategy"]["fail-fast"] is False
    assert "infra/security/local/" in _runs(job)
    pip_audit = _runs(_jobs()["pip-audit"])
    assert "--require-hashes" in pip_audit
    assert "tools/requirements/pip-audit.txt" in pip_audit
    assert not re.search(r"pip install (?!.*--require-hashes)\S*audit", pip_audit)


def test_checkov_leg_installs_the_pinned_helm() -> None:
    """The wrapper renders the charts with `helm`: the link tools.sh makes for the default major."""
    pins = (REPO / "tools" / "pins.tsv").read_text(encoding="utf-8")
    default = re.search(r"^#default-helm: *(\d+)$", pins, re.MULTILINE)
    assert default, "tools/pins.tsv names no default Helm"
    job = _jobs()["advisory"]
    install = next(s for s in job["steps"] if s.get("name") == "Install the pinned tools")
    case = re.search(r"checkov\)\s*([^;]*);;", install["run"])
    assert case, "the install step has no checkov case"
    assert f"scripts/tools.sh install helm{default[1]}" in case[1]
    # that leg only: no other case, and no other job, installs it
    assert install["run"].count("install helm") == 1
    assert all(
        "install helm" not in str(st.get("run", ""))
        for name, j in _jobs().items()
        for st in j.get("steps", [])
        if name != "advisory"
    )


def _categories() -> list[str]:
    """Every resolved SARIF category across all workflows (matrix placeholders expanded)."""
    found: list[str] = []
    for path in sorted(WORKFLOWS.glob("*.yml")):
        for job in load(path)["jobs"].values():
            matrix = job.get("strategy", {}).get("matrix", {})
            if isinstance(
                matrix, str
            ):  # fromJSON of the image plan: one leg per image in the manifest
                ids = [
                    i["id"] for i in yaml.safe_load(IMAGES.read_text(encoding="utf-8"))["images"]
                ]
                matrix = {"include": [{"id": i} for i in ids]}
            for step in job.get("steps", []):
                if not str(step.get("uses", "")).startswith("github/codeql-action/upload-sarif@"):
                    continue
                cat = str(step["with"]["category"])
                m = re.search(r"\$\{\{\s*matrix\.(\w+)\s*\}\}", cat)
                if not m:
                    found.append(cat)
                    continue
                values = list(matrix.get(m[1], [])) + [
                    i[m[1]] for i in matrix.get("include", []) if m[1] in i
                ]
                assert values, (path.name, cat)
                found += [cat.replace(m[0], str(v)) for v in values]
    return found


def test_sarif_categories_are_unique_across_all_workflows() -> None:
    cats = _categories()
    assert len(cats) == len(set(cats)), sorted(c for c in cats if cats.count(c) > 1)
    assert set(cats) >= CATEGORIES
    assert any(c.startswith("grype-") for c in cats), (
        "release.yml's categories are part of the check"
    )
    # Every advisory category is unique per tool, never a shared one.
    advisory = [m["category"] for m in _jobs()["advisory"]["strategy"]["matrix"]["include"]]
    assert set(advisory) == CATEGORIES - {"pip-audit"}
    assert _uploads(_jobs()["pip-audit"])[0]["with"]["category"] == "pip-audit"


def test_codeql_job() -> None:
    job = _jobs()["codeql"]
    assert job["strategy"]["matrix"]["language"] == ["python", "javascript-typescript"]
    steps = {s["uses"].split("@")[0]: s for s in job["steps"] if "uses" in s}
    init, analyze = steps["github/codeql-action/init"], steps["github/codeql-action/analyze"]
    assert init["with"]["build-mode"] == "none"
    assert init["with"]["queries"] == "security-extended"
    assert init["uses"].split("@")[1] == _uploads(_jobs()["pip-audit"])[0]["uses"].split("@")[1]
    assert analyze["uses"].split("@")[1] == init["uses"].split("@")[1]
    assert "category" not in analyze.get("with", {}), "the default /language:<lang> category"


def test_dependency_review_is_pr_only_and_has_no_literal_licence_list() -> None:
    job = _jobs()["dependency-review"]
    assert "github.event_name == 'pull_request'" in job["if"]
    (step,) = [
        s
        for s in job["steps"]
        if str(s.get("uses", "")).startswith("actions/dependency-review-action@")
    ]
    assert step["with"]["fail-on-severity"] == "high"
    allow = str(step["with"]["allow-licenses"])
    licences = next(s for s in job["steps"] if s.get("id") == "licences")
    assert allow == "${{ steps.licences.outputs.allow }}", "exactly the step output"
    assert "set -o pipefail" in licences["run"], "a yq failure must not yield an empty list"
    assert '[[ -n "$list" ]]' in licences["run"], "an empty list is refused"
    assert "exit 1" in licences["run"]
    assert "comment-summary-in-pr" not in step["with"] or step["with"]["comment-summary-in-pr"] in (
        "never",
        False,
    )
    runs = _runs(job)
    assert "scripts/tools.sh install yq" in runs
    assert "infra/security/grant.yaml" in runs


def test_dependency_review_exempts_only_the_decided_packages() -> None:
    job = _jobs()["dependency-review"]
    (step,) = [
        s
        for s in job["steps"]
        if str(s.get("uses", "")).startswith("actions/dependency-review-action@")
    ]
    entries = [e.strip() for e in str(step["with"]["allow-dependencies-licenses"]).split(",")]
    assert all(entries), "no empty entry"
    for entry in entries:
        assert re.fullmatch(r"pkg:(npm|golang)/[a-z0-9%./-]+", entry), entry  # no version, no "*"
    assert entries == sorted(entries), "sorted"
    assert len(entries) == len(set(entries)), "no duplicates"
    assert set(entries) == {
        "pkg:golang/github.com/alecthomas/chroma/v2",
        "pkg:golang/github.com/zeebo/blake3",
        "pkg:golang/golang.org/x/crypto",
        "pkg:golang/golang.org/x/net",
        "pkg:golang/golang.org/x/sys",
        "pkg:golang/golang.org/x/time",
        "pkg:golang/howett.net/plist",
        "pkg:npm/argparse",
        "pkg:npm/caniuse-lite",
        "pkg:npm/parse-statements",
        "pkg:npm/spdx-exceptions",
        "pkg:npm/uri-js",
        "pkg:npm/vscode-css-languageservice",
        "pkg:npm/vscode-html-languageservice",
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
    }


def test_gitleaks_scans_pr_range_or_full_history() -> None:
    job = _jobs()["gitleaks"]
    checkout = next(
        s for s in job["steps"] if str(s.get("uses", "")).startswith("actions/checkout@")
    )
    assert checkout["with"]["fetch-depth"] == 0
    assert checkout["with"]["persist-credentials"] is False
    runs = _runs(job)
    assert "scripts/tools.sh install gitleaks" in runs
    assert "gitleaks-action" not in (WORKFLOWS / "security.yml").read_text(encoding="utf-8")
    assert "--redact" in runs
    assert "--log-opts" in runs
    step = next(s for s in job["steps"] if "--log-opts" in s.get("run", ""))
    assert "${{" not in step["run"], "values come through env:"
    assert {"BASE_SHA", "HEAD_SHA"} <= set(step["env"])
    assert "BASE_SHA}..${HEAD_SHA" in step["run"].replace('"', "")
    assert "pull_request" in step["run"] or "pull_request" in str(step["env"]), (
        "the PR-range vs full-history split"
    )


def test_ci_calls_security_unconditionally_with_the_union_of_grants() -> None:
    job = workflow("ci.yml")["jobs"]["security"]
    assert job["uses"] == "./.github/workflows/security.yml"
    assert job.get("if", MERGED_PR_IF) == MERGED_PR_IF
    assert not {"needs", "paths", "with"} & set(job), "security always runs, with no paths gate"
    union: dict[str, str] = {}
    for j in _jobs().values():
        for k, v in j["permissions"].items():
            union[k] = "write" if "write" in (v, union.get(k)) else v
    assert job["permissions"] == union
    assert (
        "paths" not in workflow("ci.yml")["on"].get("pull_request", {})
        if workflow("ci.yml")["on"].get("pull_request")
        else True
    )


def test_no_secrets_and_no_pr_write_beyond_sarif() -> None:
    text = (WORKFLOWS / "security.yml").read_text(encoding="utf-8")
    assert "secrets." not in text
    assert "pull-requests:" not in text
    assert "pull_request_target" not in text


def test_code_security_opt_out_gates_only_codeql_and_dependency_review() -> None:
    jobs = _jobs()
    assert "vars.CODE_SECURITY != 'off'" in jobs["codeql"]["if"]
    assert "vars.CODE_SECURITY != 'off'" in jobs["dependency-review"]["if"]
    for name in ("gitleaks", "pip-audit", "advisory"):
        assert "CODE_SECURITY" not in str(jobs[name].get("if", "")), name
    notice = jobs["code-security-off"]
    assert notice["if"] == "vars.CODE_SECURITY == 'off'"
    run = _runs(notice)
    assert "::notice" in run
    assert "GITHUB_STEP_SUMMARY" in run
    assert "${{" not in run
    assert "CODE_SECURITY" not in "\n".join(_runs(j) for j in jobs.values() if j is not notice)


# --- the pinned jq: jq releases differ in the syntax they accept, so every job that runs jq (in a
# `run:` step or through a repository script) installs the pinned one and puts .tools/bin on PATH
# before the first call ---

_JQ_CALL = re.compile(r"(?:^|[\s|;&(`$\"'])jq(?=\s|$)")
# A script path in command position (after `bash`, a pipe, a line start), not in a message.
_SCRIPT_PATH = re.compile(
    r"(?m)(?:^|[|;&(`]|\b(?:bash|sh|source|exec))[ \t]*(?:\w+=\S*[ \t]+)*[\"']?"
    r"(?:[^\s\"']*?/)?((?:scripts|infra)/[\w/.-]+\.sh)"
)
# The test suites (`make test`, `make unit-test` and the other suite targets, pytest over all of
# tests/) run tests that call jq from PATH (the CI gate filters, the VEX and Lighthouse scripts).
_TEST_RUN = re.compile(
    r"(?m)(?:^|[|;&(])[ \t]*(?:\w+=\S*[ \t]+)*"
    r"(?:make[ \t]+(?:test|(?:unit|integration|e2e|contract|live)-test)\b"
    r"|(?:\S*python3?[ \t]+-m[ \t]+)?pytest\b(?![^\n]*\btests/\w))"
)
_BATS_CALL = re.compile(
    r"(?m)(?:^|[|;&(])[ \t]*(?:\w+=\S*[ \t]+)*(?:\S*/)?(?:run-bats\.sh|bats)[ \t]"
)
_SOURCE = re.compile(r"(?m)^[ \t]*(?:source|\.)[ \t].*$")


def _code_lines(text: str) -> str:
    return "\n".join(ln for ln in text.splitlines() if not ln.lstrip().startswith("#"))


def _uses_jq(text: str) -> bool:
    # `--jq` (gh api) and `jq` inside a word are not calls to the binary.
    return bool(_JQ_CALL.search(_code_lines(text)))


def jq_scripts(root: Path) -> set[str]:
    """Repository scripts that call jq, or call a script that does (computed from the tree)."""
    files = {
        p: p.read_text(encoding="utf-8")
        for d in ("scripts", "infra")
        for p in sorted((root / d).rglob("*.sh"))
        if p
        != root
        / "scripts"
        / "tools.sh"  # the installer names jq in its tool list, it never runs it
    }
    files = {p: _code_lines(text) for p, text in files.items()}
    found = {p for p, text in files.items() if _uses_jq(text)}
    grew = True
    while grew:
        grew = False
        for p, text in files.items():
            if p not in found and any(
                re.search(rf"(?<![\w.-]){re.escape(q.name)}(?![\w.-])", _SOURCE.sub("", text))
                for q in found
            ):
                found.add(p)
                grew = True
    return {str(p.relative_to(root)) for p in found}


def jq_bats(root: Path) -> bool:
    """Whether any bats suite runs jq, directly or through a script."""
    scripts = jq_scripts(root)
    return any(
        _uses_jq(_code_lines(p.read_text(encoding="utf-8")))
        or any(s in p.read_text(encoding="utf-8") for s in scripts)
        for p in (root / "tests" / "scripts").glob("*.bats")
    )


def step_uses_jq(step: dict[str, Any], scripts: set[str], *, bats: bool) -> bool:
    run = re.sub(
        r"(?m)scripts/tools\.sh install[^\n]*", "", str(step.get("run", ""))
    )  # naming jq is not running it
    code = _code_lines(run)
    if _uses_jq(run) or (bats and _BATS_CALL.search(code)) or _TEST_RUN.search(code):
        return True
    return any(m in scripts for m in _SCRIPT_PATH.findall(code))


def installs_jq(step: dict[str, Any]) -> bool:
    return any(
        "jq" in m.split()
        for m in re.findall(r"scripts/tools\.sh install ([^\n]+)", str(step.get("run", "")))
    )


def _writes_path(step: dict[str, Any]) -> bool:
    run = str(step.get("run", ""))
    return "GITHUB_PATH" in run and any(d in run for d in (".tools/bin", "TOOLS_DIR}/bin"))


def jq_setup_problems(job: dict[str, Any], scripts: set[str], *, bats: bool) -> list[str]:
    """What is missing before the job's first jq use: the install, then .tools/bin first on PATH."""
    steps = job.get("steps", [])
    first = next((i for i, s in enumerate(steps) if step_uses_jq(s, scripts, bats=bats)), None)
    if first is None:
        return []
    installed = next((i for i, s in enumerate(steps) if installs_jq(s)), None)
    if installed is None or installed > first:
        return ["no `scripts/tools.sh install ... jq` before the first jq use"]
    problems = []
    if not any("actions/checkout" in str(s.get("uses", "")) for s in steps[:installed]):
        problems.append("no checkout before the jq install")
    first_path = next((i for i, s in enumerate(steps) if _writes_path(s)), None)
    if first_path is None or first_path >= first:
        # No PATH write ahead of the first jq step: every jq step must put .tools/bin first itself.
        bare = [
            str(s.get("name", i))
            for i, s in enumerate(steps)
            if step_uses_jq(s, scripts, bats=bats)
            and '.tools/bin:$PATH"' not in str(s.get("run", ""))
        ]
        if bare:
            problems.append(f".tools/bin is not first on PATH for: {', '.join(bare)}")
    return problems


def _jq_report() -> dict[str, list[str]]:
    scripts, bats = jq_scripts(REPO), jq_bats(REPO)
    out: dict[str, list[str]] = {}
    for path in sorted(WORKFLOWS.glob("*.yml")):
        for name, job in load(path)["jobs"].items():
            if problems := jq_setup_problems(job, scripts, bats=bats):
                out[f"{path.name}:{name}"] = problems
    return out


def test_every_job_that_runs_jq_installs_the_pinned_one_first() -> None:
    assert _jq_report() == {}


def test_the_jq_scripts_include_the_known_ones() -> None:
    scripts = jq_scripts(REPO)
    assert {"scripts/ci/deploy-env.sh", "infra/security/local/report.sh"} <= scripts
    assert "scripts/tools.sh" not in scripts
    assert jq_bats(REPO)


def test_jq_detection_ignores_gh_jq_flags_and_comments() -> None:
    assert _uses_jq('x="$(jq -r .a f)"')
    assert _uses_jq("curl | jq .")
    assert not _uses_jq("gh api x --jq '.a'")
    assert not _uses_jq("# jq .a f\nls")


def _job(*runs: str) -> dict[str, Any]:
    return {"steps": [{"uses": "actions/checkout@x"}, *({"run": r} for r in runs)]}


def test_a_jq_step_without_the_install_is_caught() -> None:
    assert jq_setup_problems(_job("jq . f"), set(), bats=False)
    assert jq_setup_problems(_job("jq . f", "scripts/tools.sh install jq"), set(), bats=False)
    assert jq_setup_problems(_job("bash scripts/x.sh"), {"scripts/x.sh"}, bats=False)
    assert jq_setup_problems(_job("bats tests/scripts/"), set(), bats=True)
    assert jq_setup_problems(_job("A=1 scripts/ci/run-bats.sh tests/scripts/"), set(), bats=True)


def test_the_install_needs_the_path_and_passes_with_it() -> None:
    install = "scripts/tools.sh install jq"
    (problem,) = jq_setup_problems(_job(install, "jq . f"), set(), bats=False)
    assert "not first on PATH" in problem
    on_path = install + '\necho "$PWD/.tools/bin" >> "$GITHUB_PATH"'
    assert jq_setup_problems(_job(on_path, "jq . f"), set(), bats=False) == []
    assert jq_setup_problems(_job("echo hi"), set(), bats=False) == []


def test_a_script_run_after_env_assignments_is_caught() -> None:
    assert jq_setup_problems(_job("X=1 scripts/x.sh"), {"scripts/x.sh"}, bats=False)
    assert jq_setup_problems(_job('A=1 B="x y" bash scripts/x.sh'), {"scripts/x.sh"}, bats=False)
    assert not jq_setup_problems(_job("echo run scripts/x.sh later"), {"scripts/x.sh"}, bats=False)


def test_a_job_running_the_backend_tests_needs_jq() -> None:
    for run in ("make unit-test", "make test", "PYTHONHASHSEED=0 make e2e-test", "pytest"):
        assert jq_setup_problems(_job(run), set(), bats=False), run
    assert jq_setup_problems(_job(".venv/bin/python -m pytest -m tree_wide"), set(), bats=False)
    assert jq_setup_problems(_job(".venv/bin/python -m pytest tests"), set(), bats=False)
    assert not jq_setup_problems(
        _job(".venv/bin/python -m pytest tests/docs_site"), set(), bats=False
    )
    assert not jq_setup_problems(_job("make docs-links"), set(), bats=False)


def test_the_path_write_must_come_before_the_first_jq_step() -> None:
    same = 'scripts/tools.sh install jq\necho "$PWD/.tools/bin" >> "$GITHUB_PATH"\njq . f'
    assert jq_setup_problems(_job(same), set(), bats=False)
    install = "scripts/tools.sh install jq"
    path = 'echo "$PWD/.tools/bin" >> "$GITHUB_PATH"'
    assert jq_setup_problems(_job(install, path, "jq . f"), set(), bats=False) == []


def test_without_a_path_write_every_jq_step_sets_its_own_path() -> None:
    install, own = "scripts/tools.sh install jq", 'export PATH="$PWD/.tools/bin:$PATH"\njq . f'
    assert jq_setup_problems(_job(install, own, own), set(), bats=False) == []
    lost = jq_setup_problems(_job(install, own, "jq . f"), set(), bats=False)
    assert lost
    assert "not first on PATH" in lost[0]


BASH = shutil.which("bash") or "/bin/bash"
JQ = shutil.which("jq")


def _scan_step(
    tmp_path: Path, report: dict[str, Any], rc: int, sarif_results: int
) -> tuple[int, str, str]:
    """Run the advisory Scan step as GitHub does (`bash -eo pipefail`) over a stand-in wrapper."""
    (step,) = [s for s in _jobs()["advisory"]["steps"] if s.get("name") == "Scan"]
    local = tmp_path / "infra" / "security" / "local"
    local.mkdir(parents=True)
    sarif: dict[str, object] = (
        {"runs": [{"results": [{}] * sarif_results}]} if sarif_results else {"runs": []}
    )
    (local / "fake.sh").write_text(
        f'#!/usr/bin/env bash\nmkdir -p "$1/t"\n'
        f"echo '{json.dumps(report)}' > \"$1/t/report.json\"\n"
        f"echo '{json.dumps(sarif)}' > \"$1/t/t.sarif\"\nexit {rc}\n",
        encoding="utf-8",
    )
    summary = tmp_path / "summary.md"
    summary.touch()
    env = {
        "PATH": f"{Path(JQ or '/usr/bin/jq').parent}:/usr/bin:/bin",
        "SEC_OUTPUT_DIR": str(tmp_path / "out"),
        "TOOL_ID": "guarddog",
        "SCRIPT": "fake.sh",
        "SARIF": "t/t.sarif",
        "GITHUB_STEP_SUMMARY": str(summary),
    }
    done = subprocess.run(
        [BASH, "-eo", "pipefail", "-c", step["run"]],
        cwd=tmp_path,
        env=env,
        capture_output=True,
        text=True,
        check=False,
    )
    return done.returncode, done.stdout, summary.read_text(encoding="utf-8")


def _unscanned(n: int) -> list[dict[str, str]]:
    return [{"package": f"p{i}"} for i in range(n)]


# (report, wrapper exit, SARIF results, step exit, in the log, in the summary, not in the summary)
SCAN_CASES = {
    "green": ({"status": "GREEN", "unscanned": []}, 0, 0, 0, "", "no findings", "not scanned"),
    "red": (
        {"status": "RED", "unscanned": []},
        0,
        1,
        0,
        "reported findings",
        "findings (advisory)",
        "not scanned",
    ),
    "red-no-sarif-result": (
        {"status": "RED", "unscanned": []},
        0,
        0,
        0,
        "reported findings",
        "findings (advisory)",
        "no findings",
    ),
    "incomplete": (
        {"status": "INCOMPLETE", "unscanned": _unscanned(2)},
        0,
        0,
        0,
        "2 item(s) were not scanned",
        "2 item(s) not scanned",
        "no findings",
    ),
    "incomplete-with-an-empty-list": (
        {"status": "INCOMPLETE", "unscanned": [], "unscanned_count": 0},
        0,
        0,
        0,
        "the scan was not complete, see its log",
        "the scan was not complete",
        "no findings",
    ),
    "incomplete-with-a-cut-list": (
        {"status": "INCOMPLETE", "unscanned": _unscanned(50), "unscanned_count": 73},
        0,
        0,
        0,
        "73 item(s) were not scanned",
        "73 item(s) not scanned",
        "no findings",
    ),
    "red-and-incomplete": (
        {"status": "RED", "unscanned": _unscanned(1)},
        0,
        1,
        0,
        "1 item(s) were not scanned",
        "findings (advisory)",
        "no findings",
    ),
    "error": (
        {"status": "ERROR", "unscanned": []},
        1,
        0,
        1,
        "failed with a tool error",
        "tool error (exit 1)",
        "no findings",
    ),
}


@pytest.mark.skipif(JQ is None, reason="needs jq")
@pytest.mark.parametrize("case", SCAN_CASES.values(), ids=list(SCAN_CASES))
def test_scan_step_reads_the_unscanned_packages(
    tmp_path: Path, case: tuple[dict[str, Any], int, int, int, str, str, str]
) -> None:
    report, rc, results, code, in_log, in_md, not_in_md = case
    got_code, out, md = _scan_step(tmp_path, report, rc, results)
    assert got_code == code
    assert in_log in out
    assert in_md in md
    assert not_in_md not in md
    if report["status"] == "GREEN":
        assert "::warning" not in out
