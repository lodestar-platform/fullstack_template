"""CI wiring that must stay consistent: the path filter, the tools caches, runners without uv."""

from __future__ import annotations

import contextlib
import re
import shlex
from pathlib import Path
from typing import TYPE_CHECKING, Any

from tests.supply_chain._changes import outputs_for
from tests.supply_chain._workflows import ACTIONS, REPO, WORKFLOWS, all_files, load, workflow

if TYPE_CHECKING:
    import pytest

SET_PIPEFAIL_ARGS = 4
INSTALL = re.compile(r"scripts/tools\.sh install ([^\n|;&]+)")


def _uv_tools() -> set[str]:
    rows = (REPO / "tools" / "pins.tsv").read_text(encoding="utf-8").splitlines()
    return {r.split("\t")[0] for r in rows if r and not r.startswith("#") and "\tuv:" in r}


def _jobs(doc: dict[str, Any]) -> dict[str, dict[str, Any]]:
    return doc["jobs"] if "jobs" in doc else {"action": doc["runs"]}


def _installed(job: dict[str, Any]) -> set[str]:
    runs = "\n".join(s.get("run", "") for s in job.get("steps", []))
    return {name for m in INSTALL.findall(runs) for name in m.split()}


def test_no_job_installs_a_uv_tool_without_provisioning_uv() -> None:
    # tools.sh installs a `uv:` pin with the uv binary, which GitHub runners do not ship.
    uv_tools = _uv_tools()
    assert {"yamllint", "yamale"} <= uv_tools
    assert "zizmor" not in uv_tools  # a mise tool: no uv needed
    for path in all_files():
        for key, job in _jobs(load(path)).items():
            bad = _installed(job) & uv_tools
            provisioned = any("setup-uv" in s.get("uses", "") for s in job.get("steps", []))
            assert not bad or provisioned, f"{path.name}:{key} installs {sorted(bad)} without uv"


def test_the_backend_path_filter_covers_every_ruff_root(tmp_path: Path) -> None:
    makefile = (REPO / "Makefile").read_text(encoding="utf-8")
    roots = re.search(r"^RUFF_PATHS := (.+)$", makefile, re.MULTILINE)
    assert roots
    probes = {root: root.removeprefix("./") + "x.py" for root in roots.group(1).split()}
    answers = outputs_for(tmp_path, list(probes.values()))
    for root, probe in probes.items():
        assert answers[probe]["backend"] == "true", f"the backend filter misses {root}"


def test_ci_calls_the_changes_script_and_holds_no_filter_of_its_own() -> None:
    steps = workflow("ci.yml")["jobs"]["changes"]["steps"]
    run = next(s["run"] for s in steps if s.get("id") == "filter")
    assert 'scripts/ci/changes.sh --all >> "$GITHUB_OUTPUT"' in run
    assert 'scripts/ci/changes.sh "$BASE_SHA" "$HEAD_SHA" >> "$GITHUB_OUTPUT"' in run
    assert not re.search(r"grep|git diff|\.\*|\^\(", run)


def test_jobs_that_save_a_tools_cache_use_distinct_keys_per_tool_set() -> None:
    seen: dict[str, tuple[str, frozenset[str]]] = {}
    for path in WORKFLOWS.glob("*.yml"):
        for name, job in _jobs(load(path)).items():
            for step in job.get("steps", []):
                if "actions/cache/save" not in step.get("uses", ""):
                    continue
                key = step["with"]["key"]
                tools = frozenset(_installed(job))
                other = seen.setdefault(key, (f"{path.name}:{name}", tools))
                assert other[1] == tools, (
                    f"{path.name}:{name} shares cache key {key} with {other[0]}"
                )


def test_every_actions_dir_is_still_scanned() -> None:
    assert list(ACTIONS.glob("*/action.yml"))


def test_every_tool_cache_key_hashes_the_pins_the_mise_config_and_its_lock() -> None:
    """A tool cache is only as good as its key: a bump in any of the three files must miss it."""
    seen = 0
    for path in all_files():
        for key in re.findall(r"key: (tools-[^\n]+)", path.read_text(encoding="utf-8")):
            seen += 1
            files = re.search(r"hashFiles\(([^)]*)\)", key)
            assert files, f"{path.name}: {key}"
            for name in ("tools/pins.tsv", "mise.toml", "mise.lock"):
                assert f"'{name}'" in files[1], f"{path.name}: {key} lacks {name}"
    assert seen >= 4  # noqa: PLR2004 (ci.yml twice, reusable-backend twice)


def _split(text: str) -> list[str]:
    """Shell words and operators; quotes, comments and `||` are handled by shlex."""
    lex = shlex.shlex(text, posix=True, punctuation_chars=True)
    lex.whitespace_split = True
    return list(lex)


def _tokens(script: str) -> list[str]:
    try:
        return _split(script)
    except ValueError:  # a heredoc or other text with an unbalanced quote: go line by line
        tokens: list[str] = []
        for line in script.splitlines():
            with contextlib.suppress(ValueError):
                tokens += _split(line)
        return tokens


def pipes_into_tee_without_pipefail(script: str) -> bool:
    """True if a `| tee` stands in the script with no `set ... -o pipefail` before it."""
    tokens = _tokens(script)
    pipefail = False
    for i, tok in enumerate(tokens):
        if tok == "set":
            args = tokens[i + 1 : i + 1 + SET_PIPEFAIL_ARGS]
            if "pipefail" in args and any(re.fullmatch(r"-[a-zA-Z]*o", a) for a in args):
                pipefail = True
        if tok in ("|", "|&") and tokens[i + 1 : i + 2] == ["tee"] and not pipefail:
            return True
    return False


def unguarded_tee_pipes() -> list[str]:
    """file:job:step for every `run:` that pipes into tee under a shell without pipefail."""
    found = []
    for path in all_files():
        doc = load(path)
        default = doc.get("defaults", {}).get("run", {}).get("shell")
        jobs = doc["jobs"] if "jobs" in doc else {"action": {"steps": doc["runs"]["steps"]}}
        for key, job in jobs.items():
            job_shell = job.get("defaults", {}).get("run", {}).get("shell", default)
            for step in job.get("steps", []):
                shell = step.get("shell", job_shell) or ""
                if "run" not in step or shell == "bash" or "pipefail" in shell:
                    continue
                if pipes_into_tee_without_pipefail(step["run"]):
                    found.append(f"{path.name}:{key}:{step.get('name', step['run'][:40])}")
    return found


def test_no_run_block_pipes_into_tee_without_pipefail() -> None:
    # `bash -e {0}` (the default shell) takes tee's exit code, so a failed left side stays green.
    assert unguarded_tee_pipes() == []


def test_the_tee_pipe_finder_tells_the_faulty_form_from_the_right_ones() -> None:
    faulty = "scripts/check.sh | tee out.txt\necho done"
    assert pipes_into_tee_without_pipefail(faulty)
    assert not pipes_into_tee_without_pipefail("set -o pipefail\n" + faulty)
    assert not pipes_into_tee_without_pipefail("set -euo pipefail\n" + faulty)
    assert pipes_into_tee_without_pipefail(faulty + "\nset -o pipefail")  # too late
    assert not pipes_into_tee_without_pipefail("echo 'a | tee b' # x | tee y\nfoo || tee z")
    assert not pipes_into_tee_without_pipefail("a | grep tee")


def test_the_shell_setting_decides_whether_a_tee_pipe_is_guarded(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    body = "      - run: x.sh | tee o.txt\n"
    cases = {
        "w.yml": f"on: push\njobs:\n  j:\n    steps:\n{body}",
        "d.yml": f"on: push\ndefaults:\n  run:\n    shell: bash\njobs:\n  j:\n    steps:\n{body}",
        "e.yml": f"on: push\njobs:\n  j:\n    defaults:\n      run:\n        shell: bash\n"
        f"    steps:\n{body}",
    }
    wf = tmp_path / "wf"
    wf.mkdir()
    for name, text in cases.items():
        (wf / name).write_text(text, encoding="utf-8")
    act = tmp_path / "act" / "a"
    act.mkdir(parents=True)
    (act / "action.yml").write_text(
        "runs:\n  using: composite\n  steps:\n    - run: x.sh | tee o.txt\n      shell: sh\n",
        encoding="utf-8",
    )
    module = globals()
    monkeypatch.setitem(
        module, "all_files", lambda: sorted([*wf.glob("*.yml"), *act.parent.glob("*/action.yml")])
    )
    assert [f.split(":")[0] for f in unguarded_tee_pipes()] == ["action.yml", "w.yml"]
