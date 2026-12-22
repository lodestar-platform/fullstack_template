"""replay_results.py: act's log, said honestly. One test per fixture log."""

from __future__ import annotations

import importlib.util
import json
import subprocess
import sys
from pathlib import Path
from typing import Any

import pytest

from tests.supply_chain._workflows import REPO

USAGE = 2
FIX = REPO / "tests" / "scripts" / "fixtures" / "ci-replay"
SCRIPT = REPO / "scripts" / "ci" / "replay_results.py"
_spec = importlib.util.spec_from_file_location("replay_results", SCRIPT)
assert _spec
assert _spec.loader
rr = importlib.util.module_from_spec(_spec)
sys.modules["replay_results"] = rr
_spec.loader.exec_module(rr)


def events(name: str) -> list[dict[str, Any]]:
    found: list[dict[str, Any]] = rr.read_events(FIX / f"run-{name}.json")
    return found


def one(name: str, job_id: str, *, caller: str = "", replay: str = "yes", why: str = "") -> Any:  # noqa: ANN401 - rr is loaded by path, so its types are not known
    exp = rr.Expected(job_id if not caller else f"{caller}/{job_id}", job_id, caller, replay, why)
    (job,) = rr.classify(events(name), expected=[exp]).jobs
    return job


def test_a_job_that_succeeded_passed() -> None:
    job = one("pass", "pass")
    assert (job.result, job.reason) == (rr.PASSED, "")
    assert job.seconds >= 0
    assert "fine" in job.log


def test_a_job_that_failed_names_its_step_and_shows_the_output() -> None:
    job = one("fail", "fail")
    assert job.result == rr.FAILED
    assert "step 'exit 3' failed (exit 3)" in job.reason


def test_the_failed_step_shows_its_last_fifteen_lines() -> None:
    lines = [
        {
            "job": "w/j",
            "jobID": "j",
            "matrix": {},
            "step": "s",
            "raw_output": True,
            "msg": f"line {i}\n",
        }
        for i in range(40)
    ]
    lines += [
        {
            "job": "w/j",
            "jobID": "j",
            "matrix": {},
            "step": "s",
            "stepResult": "failure",
            "msg": "x",
        },
        {"job": "w/j", "jobID": "j", "matrix": {}, "jobResult": "failure", "msg": "x"},
    ]
    (job,) = rr.classify(lines, expected=[rr.Expected("j", "j")]).jobs
    assert job.result == rr.FAILED
    assert job.detail.split("\n") == [f"line {i}" for i in range(25, 40)]


def test_a_job_ran_although_its_condition_was_false_so_it_is_skipped_with_the_condition() -> None:
    """Past mistake: a job ran although its condition was false. Now it is skipped."""
    job = one("cond-verbose", "cond", replay="skipped")
    assert (job.result, job.reason) == (rr.SKIPPED, "github.event_name == 'push'")


def test_a_missing_command_is_an_image_gap_that_names_it() -> None:
    job = one("missing", "missing")
    assert job.result == rr.IMAGE_GAP
    assert "`gcloud`" in job.reason


def test_exit_127_without_the_text_is_an_image_gap_too() -> None:
    lines = [
        {
            "job": "w/j",
            "jobID": "j",
            "matrix": {},
            "step": "s",
            "stepResult": "failure",
            "msg": "x",
        },
        {
            "job": "w/j",
            "jobID": "j",
            "matrix": {},
            "step": "s",
            "level": "error",
            "msg": "exitcode '127': x",
        },
        {"job": "w/j", "jobID": "j", "matrix": {}, "jobResult": "failure", "msg": "x"},
    ]
    (job,) = rr.classify(lines, expected=[rr.Expected("j", "j")]).jobs
    assert job.result == rr.IMAGE_GAP


def test_a_runs_on_without_an_image_gives_no_result() -> None:
    job = one("platform", "platform")
    assert job.result == rr.NO_RESULT
    assert "unsupported platform" in job.reason
    assert "macos-15" in job.reason


def test_a_full_disk_gives_no_result_though_act_says_failure() -> None:
    job = one("disk", "disk")
    assert (job.result, job.reason) == (rr.NO_RESULT, "No space left on device")


def test_a_cancelled_run_gives_no_result() -> None:
    job = one("interrupted", "long")
    assert (job.result, job.reason) == (rr.NO_RESULT, "the run was cancelled")


def test_a_job_that_act_never_started_gives_no_result() -> None:
    (job,) = rr.classify([], expected=[rr.Expected("repo", "repo")]).jobs
    assert (job.result, job.reason) == (rr.NO_RESULT, "act gave no result for the job")


def test_the_timeout_gives_no_result_even_when_act_printed_a_result() -> None:
    log = [*events("pass"), {"replay": "timeout", "targets": ["pass"]}]
    (job,) = rr.classify(log, expected=[rr.Expected("pass", "pass")]).jobs
    assert job.result == rr.NO_RESULT
    assert "timeout" in job.reason


def test_a_failed_step_with_continue_on_error_makes_the_job_partial() -> None:
    job = one("soft", "soft")
    assert job.result == rr.PARTIAL
    assert "continue-on-error step failed: exit 4" in job.reason


def test_a_failed_step_that_reads_a_token_makes_the_job_partial() -> None:
    exp = rr.Expected("workflows", "workflows", token_steps=("zizmor",))
    (job,) = rr.classify(events("token"), expected=[exp]).jobs
    assert job.result == rr.PARTIAL
    assert job.reason == 'step "zizmor" needs a GitHub token (or secret), which a replay never has'
    assert "GitHub token cannot be empty" in job.detail


def test_a_failed_step_without_a_token_stays_failed_and_so_does_an_earlier_one() -> None:
    (job,) = rr.classify(events("token"), expected=[rr.Expected("workflows", "workflows")]).jobs
    assert job.result == rr.FAILED
    # another step failed first and reads no token: the later token step does not change that
    log = events("token")
    first = {"job": "CI/Workflow hardening", "jobID": "workflows", "matrix": {}, "step": "lint"}
    log.insert(0, {**first, "stepResult": "failure", "msg": "x"})
    exp = rr.Expected("workflows", "workflows", token_steps=("zizmor",))
    (job,) = rr.classify(log, expected=[exp]).jobs
    assert (job.result, job.reason) == (rr.FAILED, "step 'lint' failed")


def test_a_missing_command_comes_before_the_token_rule() -> None:
    exp = rr.Expected("missing", "missing", token_steps=("gcloud --version",))
    (job,) = rr.classify(events("missing"), expected=[exp]).jobs
    assert job.result == rr.IMAGE_GAP


def test_a_job_the_plan_calls_partly_is_partial_with_the_names() -> None:
    job = one("pass", "pass", replay="partly", why="reads secrets.TOKEN")
    assert job.result == rr.PARTIAL
    assert "reads secrets.TOKEN" in job.reason


def test_a_job_the_plan_says_cannot_be_replayed_is_not_replayable_and_needs_no_log() -> None:
    (job,) = rr.classify(
        [], expected=[rr.Expected("kind", "kind", replay="no", why="runs a kind cluster")]
    ).jobs
    assert (job.result, job.reason) == (rr.NOT_REPLAYABLE, "runs a kind cluster")


def test_every_leg_of_a_matrix_has_its_own_result_in_numeric_order() -> None:
    result = rr.classify(events("matrix"), expected=[rr.Expected("mat", "mat")])
    assert [(j.job, j.result) for j in result.jobs] == [
        ("mat (one)", rr.PASSED),
        ("mat (two)", rr.PASSED),
    ]


def test_a_nested_job_is_found_by_its_caller() -> None:
    job = one("nested-lint", "lint", caller="backend")
    assert (job.job, job.result) == ("backend/lint", rr.PASSED)


def test_a_nested_job_whose_caller_was_skipped_is_skipped_with_the_callers_condition() -> None:
    job = one("nested-false", "lint", caller="backend", replay="skipped")
    assert job.result == rr.SKIPPED
    assert "needs.changes.outputs.backend == 'true'" in job.reason


def test_an_unknown_event_type_gives_no_result_never_passed() -> None:
    log = events("pass")
    log[-1]["jobResult"] = "cancelled"
    (job,) = rr.classify(log, expected=[rr.Expected("pass", "pass")]).jobs
    assert job.result == rr.NO_RESULT
    assert "cancelled" in job.reason
    log = events("pass")
    log[3]["stepResult"] = "strange"
    (job,) = rr.classify(log, expected=[rr.Expected("pass", "pass")]).jobs
    assert job.result == rr.NO_RESULT


def test_a_failure_wins_over_a_partly_plan_and_no_result_over_a_failure() -> None:
    (job,) = rr.classify(
        events("fail"), expected=[rr.Expected("fail", "fail", replay="partly", why="x")]
    ).jobs
    assert job.result == rr.FAILED
    log = [
        *events("fail"),
        {
            "job": "fixture/fail",
            "jobID": "fail",
            "matrix": {},
            "level": "error",
            "msg": "context canceled",
        },
    ]
    (job,) = rr.classify(log, expected=[rr.Expected("fail", "fail")]).jobs
    assert job.result == rr.NO_RESULT


def test_only_passed_and_skipped_make_the_run_ok() -> None:
    ok = rr.classify(events("pass"), expected=[rr.Expected("pass", "pass")])
    assert ok.ok
    assert not rr.classify(events("soft"), expected=[rr.Expected("soft", "soft")]).ok
    assert not rr.classify([], expected=[]).ok


def test_the_report_has_a_table_results_json_and_one_log_per_job(tmp_path: Path) -> None:
    exp = tmp_path / "expected.json"
    exp.write_text(
        json.dumps([{"name": "fail", "job_id": "fail", "caller": "", "replay": "yes", "why": ""}])
    )
    out = tmp_path / "out"
    run = subprocess.run(
        [
            sys.executable,
            "-I",
            str(SCRIPT),
            "--log",
            str(FIX / "run-fail.json"),
            "--expected",
            str(exp),
            "--out",
            str(out),
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    assert run.returncode == 1
    assert run.stdout.splitlines()[0].split() == ["JOB", "RESULT", "SECONDS", "REASON"]
    assert "failed" in run.stdout
    rows = json.loads((out / "results.json").read_text())
    assert [(r["job"], r["result"]) for r in rows] == [("fail", "failed")]
    assert (out / "logs" / "fail.log").is_file()


def test_wrong_use_exits_2() -> None:
    run = subprocess.run(
        [sys.executable, "-I", str(SCRIPT), "--log"], capture_output=True, text=True, check=False
    )
    assert run.returncode == USAGE


def ev(job: str, job_id: str, matrix: dict[str, str] | None = None, **kw: object) -> dict[str, Any]:
    return {"job": job, "jobID": job_id, "matrix": matrix or {}, **kw}


def test_a_stand_in_of_another_run_is_no_result_of_the_job_that_ended_without_one() -> None:
    log = [
        {"replay": "start", "targets": ["frontend/build"]},
        ev("frontend/CI/build", "build", msg="started"),
        {"replay": "start", "targets": ["frontend/lighthouse"]},
        ev("frontend/CI/build", "build", jobResult="success"),
        ev("frontend/CI/lighthouse", "lighthouse", jobResult="success"),
    ]
    exp = [
        rr.Expected("frontend/build", "build", "frontend"),
        rr.Expected("frontend/lighthouse", "lighthouse", "frontend"),
    ]
    jobs = rr.classify(log, expected=exp).jobs
    assert [(j.job, j.result) for j in jobs] == [
        ("frontend/build", rr.NO_RESULT),
        ("frontend/lighthouse", rr.PASSED),
    ]


def test_a_failed_job_stays_failed_after_the_stand_ins_of_later_runs() -> None:
    log = [
        {"replay": "start", "targets": ["changes"]},
        ev("CI/changes", "changes", step="s", stepResult="failure", msg="x"),
        ev("CI/changes", "changes", jobResult="failure", msg="x"),
        {"replay": "start", "targets": ["repo"]},
        ev("CI/changes", "changes", jobResult="success"),
        ev("CI/repo", "repo", jobResult="success"),
    ]
    jobs = rr.classify(
        log, expected=[rr.Expected("changes", "changes"), rr.Expected("repo", "repo")]
    )
    assert [(j.job, j.result) for j in jobs.jobs] == [("changes", rr.FAILED), ("repo", rr.PASSED)]


def _leg(n: int, result: str) -> dict[str, Any]:
    return ev("backend/CI/unit-" + str(n), "unit", matrix={"v": str(n)}, jobResult=result)


def test_a_matrix_leg_without_a_result_is_no_result_and_named() -> None:
    log = [_leg(1, "success"), _leg(3, "success")]
    exp = rr.Expected(
        "backend/unit",
        "unit",
        "backend",
        legs=("backend/unit (1)", "backend/unit (2)", "backend/unit (3)"),
    )
    jobs = rr.classify(log, expected=[exp]).jobs
    assert [(j.job, j.result) for j in jobs] == [
        ("backend/unit (1)", rr.PASSED),
        ("backend/unit (3)", rr.PASSED),
        ("backend/unit (2)", rr.NO_RESULT),
    ]


def test_a_lost_leg_beside_a_failed_one_is_failed_and_named() -> None:
    log = [_leg(1, "failure"), _leg(3, "success")]
    exp = rr.Expected(
        "backend/unit",
        "unit",
        "backend",
        legs=("backend/unit (1)", "backend/unit (2)", "backend/unit (3)"),
    )
    jobs = rr.classify(log, expected=[exp]).jobs
    lost = next(j for j in jobs if j.job == "backend/unit (2)")
    assert lost.result == rr.FAILED
    assert "backend/unit (1)" in lost.reason


def test_a_job_with_no_leg_at_all_names_each_leg() -> None:
    exp = rr.Expected(
        "backend/unit", "unit", "backend", legs=("backend/unit (1)", "backend/unit (2)")
    )
    jobs = rr.classify([], expected=[exp]).jobs
    assert [(j.job, j.result) for j in jobs] == [
        ("backend/unit (1)", rr.NO_RESULT),
        ("backend/unit (2)", rr.NO_RESULT),
    ]


def test_act_exit_with_only_success_is_no_result_with_the_code() -> None:
    log = [*events("pass"), {"replay": "act-exit", "code": 3, "targets": ["pass"]}]
    (job,) = rr.classify(log, expected=[rr.Expected("pass", "pass")]).jobs
    assert job.result == rr.NO_RESULT
    assert "exit 3" in job.reason


def test_act_exit_137_is_a_kill_from_outside() -> None:
    log = [*events("pass"), {"replay": "act-exit", "code": 137, "targets": ["pass"]}]
    (job,) = rr.classify(log, expected=[rr.Expected("pass", "pass")]).jobs
    assert job.result == rr.NO_RESULT
    assert "killed (often: out of memory)" in job.reason
    assert "timeout" not in job.reason


def test_act_exit_does_not_hide_a_failure() -> None:
    log = [*events("fail"), {"replay": "act-exit", "code": 1, "targets": ["fail"]}]
    (job,) = rr.classify(log, expected=[rr.Expected("fail", "fail")]).jobs
    assert job.result == rr.FAILED


def test_a_failed_step_is_found_by_its_step_id_when_it_has_no_name_to_match() -> None:
    log = [
        ev("w/j", "j", step="echo a\necho b", stepID=["1"], stepResult="failure", msg="x"),
        ev("w/j", "j", jobResult="failure", msg="x"),
    ]
    by_id = rr.Expected("j", "j", token_steps=("echo a\necho b\n",), token_ids=("1",))
    (job,) = rr.classify(log, expected=[by_id]).jobs
    assert job.result == rr.PARTIAL
    other = rr.Expected("j", "j", token_steps=("echo a\necho b",), token_ids=("2",))
    (job,) = rr.classify(log, expected=[other]).jobs
    assert job.result == rr.FAILED


def test_a_step_inside_a_composite_action_counts_as_the_step_that_uses_the_action() -> None:
    log = [
        ev("w/j", "j", step="./setup", stepID=["2", "1"], stepResult="failure", msg="x"),
        ev("w/j", "j", jobResult="failure", msg="x"),
    ]
    (job,) = rr.classify(log, expected=[rr.Expected("j", "j", token_ids=("1",))]).jobs
    assert job.result == rr.FAILED
    (job,) = rr.classify(log, expected=[rr.Expected("j", "j", token_ids=("2",))]).jobs
    assert job.result == rr.PARTIAL


def test_two_jobs_whose_names_differ_in_replaced_characters_get_two_logs(tmp_path: Path) -> None:
    jobs = tuple(rr.JobResult(n, rr.PASSED, 0.0, "", "", f"log of {n}\n") for n in ("x y", "x_y"))
    rr.write_report(rr.Result(jobs), tmp_path)
    logs = sorted((tmp_path / "logs").iterdir())
    assert len(logs) == len(jobs)
    assert {p.read_text() for p in logs} == {"log of x y\n", "log of x_y\n"}


@pytest.mark.parametrize("path", sorted(FIX.glob("run-*.json")))
def test_no_fixture_holds_a_path_or_a_user(path: Path) -> None:
    text = path.read_text(encoding="utf-8")
    for bad in ("/home/", "/t" + "mp/", "/Users/"):
        assert bad not in text, (path.name, bad)


def test_a_taken_port_is_port_taken_with_the_job_the_service_the_port_and_the_hint() -> None:
    log = [
        {
            "replay": "port-taken",
            "targets": ["backend/integration"],
            "job": "backend/integration",
            "service": "postgres",
            "port": 5432,
            "hint": "--port 5432=55432",
        }
    ]
    exp = [rr.Expected("backend/integration", "integration", "backend")]
    result = rr.classify(log, expected=exp)
    (job,) = result.jobs
    assert job.result == rr.PORT_TAKEN == "port-taken"
    for part in ("backend/integration", "postgres", "5432", "--port 5432=55432"):
        assert part in job.reason
    assert not result.ok


def test_a_stop_for_a_full_disk_is_no_result_with_the_reason_and_not_the_exit_code_of_act() -> None:
    reason = (
        "the disk is full: Docker's data folder /x has 0.5 GB free, below 1 GB; act was stopped"
    )
    log = [
        {"job": "w/j", "jobID": "j", "matrix": {}, "step": "s", "msg": "x"},
        {"replay": "disk-full", "targets": ["j"], "reason": reason},
        {"replay": "act-exit", "code": 130, "targets": ["j"]},
    ]
    (job,) = rr.classify(log, expected=[rr.Expected("j", "j")]).jobs
    assert (job.result, job.reason) == (rr.NO_RESULT, reason)


def test_a_full_disk_is_no_result_for_a_job_that_gave_a_success_too() -> None:
    log = [
        {"job": "w/j", "jobID": "j", "matrix": {}, "jobResult": "success"},
        {"replay": "disk-full", "targets": ["j"], "reason": "the disk is full"},
    ]
    (job,) = rr.classify(log, expected=[rr.Expected("j", "j")]).jobs
    assert (job.result, job.reason) == (rr.NO_RESULT, "the disk is full")


def output(*lines: str, job_id: str = "j") -> list[dict[str, Any]]:
    return [
        {
            "job": f"w/{job_id}",
            "jobID": job_id,
            "matrix": {},
            "step": "s",
            "raw_output": True,
            "msg": f"{line}\n",
        }
        for line in lines
    ]


@pytest.mark.parametrize(
    ("lines", "want"),
    [
        (["=== 5013 passed, 1 skipped, 168 deselected in 532.06s (0:08:52) ==="], {"pytest": 5013}),
        (["=== 2 failed, 3 passed, 1 skipped in 1.00s ==="], {"pytest": 5}),
        (["no tests ran in 0.01s"], {"pytest": 0}),
        (["Tests  41 passed (41)"], {"vitest": 41}),
        (["Tests  41 passed (41)", " Tests  4 passed (4)"], {"vitest": 45}),
        (["Tests  1 failed | 40 passed (41)"], {"vitest": 41}),
        (["Test Files  3 passed (3)"], {}),
        (["Tests:       525 passed, 525 total"], {"helm-unittest": 525}),
        (["Test Suites:  8 passed, 8 total"], {}),
        (["1..3", "ok 1 first", "not ok 2 second", "ok 3 # skip third"], {"bats": 3}),
        (["# ok 1 a comment", "this is not ok 1"], {}),
        (["396 files already formatted"], {"ruff-format": 396}),
        (
            ["1 file would be reformatted, 395 files already formatted"],
            {"ruff-format": 396},
        ),
        (["Success: no issues found in 375 source files"], {"mypy": 375}),
        (["9:52AM INF 1 commits scanned."], {"gitleaks": 1}),
        (["1 commits scanned."], {"gitleaks": 1}),
        (["1 chart(s) linted, 0 chart(s) failed"], {"chart-testing": 1}),
        (["docs-shell-lint: 5 file(s) checked, 0 problem(s)"], {"docs-shell-lint": 5}),
        (["\x1b[1m\x1b[32m=== 7 passed in 0.5s ===\x1b[0m"], {"pytest": 7}),
        (["nothing of that kind"], {}),
    ],
)
def test_counts_read_the_lines_of_each_scanner(lines: list[str], want: dict[str, int]) -> None:
    assert rr.counts(output(*lines)) == want


def test_a_long_line_of_numbers_is_read_at_once() -> None:
    """A pattern that can split digits in many ways never ends on such a line (py/redos)."""
    code = (
        "import sys\nsys.path.insert(0, sys.argv[1])\n"
        "from replay_results import _line_counts\n"
        "print(_line_counts('0 ' + '000 ' * 5000 + 'x'))"
    )
    folder = str(Path(rr.__file__).parent)
    done = subprocess.run(
        [sys.executable, "-c", code, folder], capture_output=True, text=True, timeout=20, check=True
    )
    assert done.stdout.strip() == "[]"


def test_counts_add_up_over_several_steps_and_ignore_other_events() -> None:
    events = [*output("Tests  2 passed (2)"), {"msg": "Tests  9 passed (9)"}]
    events += output("Tests  3 passed (3)")
    assert rr.counts(events) == {"vitest": 5}


def passed_row(job: str = "j", **counts: int) -> Any:  # noqa: ANN401 - rr is loaded by path
    return rr.JobResult(job, rr.PASSED, 1.0, "", counts=counts)


def apply(
    row: Any,  # noqa: ANN401
    store: dict[str, Any] | None = None,
    *,
    accept: bool = False,
) -> tuple[Any, dict[str, Any]]:
    result, new = rr.apply_counts(rr.Result((row,)), store or {}, "o/r", accept=accept)
    return result.jobs[0], new


def test_the_first_run_of_a_job_records_its_numbers() -> None:
    job, store = apply(passed_row(pytest=10, mypy=3))
    assert (job.result, job.reason) == (rr.PASSED, "")
    assert store == {"o/r": {"j": {"pytest": 10, "mypy": 3}}}


def test_a_zero_in_the_first_run_is_a_warning_not_a_failure() -> None:
    job, store = apply(passed_row(pytest=0))
    assert job.result == rr.PASSED
    assert "warning" in job.reason
    assert "pytest" in job.reason
    assert store["o/r"]["j"] == {"pytest": 0}


def test_a_job_without_a_counter_says_so_and_stays_passed() -> None:
    job, _ = apply(passed_row())
    assert (job.result, job.reason) == (rr.PASSED, "no counter")


def test_a_counter_that_fell_to_zero_is_zero_count_with_both_numbers() -> None:
    old = {"o/r": {"j": {"vitest": 41, "mypy": 3}}}
    job, store = apply(passed_row(vitest=0, mypy=3), old)
    assert job.result == rr.ZERO_COUNT == "zero-count"
    assert "vitest" in job.reason
    assert "41" in job.reason
    assert "0" in job.reason
    assert "mypy" not in job.reason
    assert store == old
    assert not rr.Result((job,)).ok


def test_a_counter_that_is_missing_now_is_zero_count_too() -> None:
    job, _ = apply(passed_row(mypy=3), {"o/r": {"j": {"vitest": 41, "mypy": 3}}})
    assert job.result == rr.ZERO_COUNT
    assert "vitest" in job.reason
    assert "missing" in job.reason


def test_a_partial_job_with_an_empty_counter_is_zero_count() -> None:
    row = rr.JobResult("j", rr.PARTIAL, 1.0, "the plan marks it partly", counts={"pytest": 0})
    job, _ = apply(row, {"o/r": {"j": {"pytest": 5}}})
    assert job.result == rr.ZERO_COUNT


def test_a_failed_job_is_left_alone_and_does_not_change_the_numbers() -> None:
    row = rr.JobResult("j", rr.FAILED, 1.0, "step failed", counts={})
    old = {"o/r": {"j": {"pytest": 5}}}
    job, store = apply(row, old)
    assert (job.result, job.reason) == (rr.FAILED, "step failed")
    assert store == old


def test_accept_counts_takes_the_new_numbers() -> None:
    job, store = apply(passed_row(mypy=3), {"o/r": {"j": {"vitest": 41, "mypy": 3}}}, accept=True)
    assert job.result == rr.PASSED
    assert store == {"o/r": {"j": {"mypy": 3}}}


def test_a_higher_or_equal_number_is_fine_and_is_kept() -> None:
    job, store = apply(passed_row(pytest=7), {"o/r": {"j": {"pytest": 5}}})
    assert job.result == rr.PASSED
    assert store["o/r"]["j"] == {"pytest": 7}


def test_matrix_legs_and_repositories_do_not_mix() -> None:
    rows = (passed_row("unit (3.12)", pytest=5), passed_row("unit (3.13)", pytest=0))
    old = {"o/r": {"unit (3.12)": {"pytest": 5}, "unit (3.13)": {"pytest": 9}}, "o/x": {}}
    result, store = rr.apply_counts(rr.Result(rows), old, "o/r", accept=False)
    assert [j.result for j in result.jobs] == [rr.PASSED, rr.ZERO_COUNT]
    assert store["o/x"] == {}
    other, _ = rr.apply_counts(rr.Result((passed_row("unit (3.13)", pytest=0),)), old, "o/x")
    assert other.jobs[0].result == rr.PASSED


def test_the_counts_file_is_written_by_rename_and_a_damaged_one_starts_anew(
    tmp_path: Path,
) -> None:
    path = tmp_path / "state" / "counts.json"
    store, warning = rr.load_counts(path)
    assert (store, warning) == ({}, "")
    rr.save_counts(path, {"o/r": {"j": {"pytest": 3}}})
    assert json.loads(path.read_text(encoding="utf-8")) == {"o/r": {"j": {"pytest": 3}}}
    assert [p.name for p in path.parent.iterdir()] == ["counts.json"]
    path.write_text("{not json", encoding="utf-8")
    store, warning = rr.load_counts(path)
    assert store == {}
    assert "damaged" in warning
    path.write_text('["a list"]', encoding="utf-8")
    assert rr.load_counts(path)[0] == {}


def test_classify_gives_each_leg_the_counts_of_its_own_output() -> None:
    log = output("=== 4 passed in 1s ===")
    log.append({"job": "w/j", "jobID": "j", "matrix": {}, "jobResult": "success"})
    (job,) = rr.classify(log, expected=[rr.Expected("j", "j")]).jobs
    assert job.counts == {"pytest": 4}


def test_the_cli_keeps_the_counts_between_runs(tmp_path: Path) -> None:
    log = tmp_path / "log"
    exp = tmp_path / "exp.json"
    counts = tmp_path / "state" / "counts.json"
    exp.write_text(json.dumps([{"name": "j", "job_id": "j"}]), encoding="utf-8")

    def run(*lines: str, extra: tuple[str, ...] = ()) -> subprocess.CompletedProcess[str]:
        events = [
            *output(*lines),
            {"job": "w/j", "jobID": "j", "matrix": {}, "jobResult": "success"},
        ]
        log.write_text("".join(json.dumps(e) + "\n" for e in events), encoding="utf-8")
        argv = ["--log", str(log), "--expected", str(exp), "--out", str(tmp_path / "out")]
        argv += ["--counts-file", str(counts), "--repo", "o/r", *extra]
        return subprocess.run(
            [sys.executable, "-I", str(SCRIPT), *argv], capture_output=True, text=True, check=False
        )

    first = run("=== 4 passed in 1s ===")
    assert first.returncode == 0
    assert json.loads(counts.read_text(encoding="utf-8")) == {"o/r": {"j": {"pytest": 4}}}
    second = run("nothing")
    assert second.returncode == 1
    assert "zero-count" in second.stdout
    third = run("nothing", extra=("--accept-counts",))
    assert third.returncode == 0
    counts.write_text("{broken", encoding="utf-8")
    fourth = run("=== 2 passed in 1s ===")
    assert fourth.returncode == 0
    assert "damaged" in fourth.stderr
    assert json.loads(counts.read_text(encoding="utf-8")) == {"o/r": {"j": {"pytest": 2}}}


def test_a_job_keeps_the_notes_of_all_its_events_in_order() -> None:
    log = events("pass")
    log.append(
        {
            "replay": "port-unchecked",
            "targets": ["pass"],
            "notes": ["port 80 of service web not checked"],
        }
    )
    log.append({"replay": "vars-unset", "targets": ["pass"], "notes": ["vars.X is not set"]})
    exp = rr.Expected("pass", "pass", "", "yes", "")
    (job,) = rr.classify(log, expected=[exp]).jobs
    assert job.reason == "port 80 of service web not checked; vars.X is not set"


def _skipped(name: str, job_id: str) -> dict[str, Any]:
    return ev(name, job_id, jobResult="skipped", msg="Skipping job 'x' due to 'false'")


def test_a_skip_is_good_only_when_the_plan_expects_it_and_act_exits_0() -> None:
    log = [_skipped("CI/lint", "lint")]
    (job,) = rr.classify(log, expected=[rr.Expected("lint", "lint", replay="skipped")]).jobs
    assert job.result == rr.SKIPPED
    (job,) = rr.classify(log, expected=[rr.Expected("lint", "lint")]).jobs
    assert job.result == rr.NO_RESULT
    assert job.reason == "act skipped the job although the plan says it runs"
    code = [{"replay": "act-exit", "code": 1, "targets": ["lint"]}]
    (job,) = rr.classify(
        [*log, *code], expected=[rr.Expected("lint", "lint", replay="skipped")]
    ).jobs
    assert job.result == rr.NO_RESULT
    assert "exit 1" in job.reason


def test_a_job_skipped_because_a_needed_job_failed_is_no_result_and_names_it() -> None:
    log = [
        ev("CI/db", "db", step="s", stepResult="failure", msg="x"),
        ev("CI/db", "db", jobResult="failure", msg="x"),
        _skipped("CI/lint", "lint"),
        {"replay": "act-exit", "code": 1, "targets": ["lint"]},
    ]
    (job,) = rr.classify(log, expected=[rr.Expected("lint", "lint")]).jobs
    assert job.result == rr.NO_RESULT
    assert job.reason == "act skipped the job although the plan says it runs; db failed"


def test_a_passed_job_beside_a_failed_one_of_the_same_run_stays_passed() -> None:
    log = [
        {"replay": "start", "targets": ["backend/lint", "backend/unit"]},
        ev("backend/CI/lint", "lint", jobResult="success"),
        ev("backend/CI/unit", "unit", step="s", stepResult="failure", msg="x"),
        ev("backend/CI/unit", "unit", jobResult="failure", msg="x"),
        {"replay": "act-exit", "code": 1, "targets": ["backend/lint", "backend/unit"]},
    ]
    exp = [
        rr.Expected("backend/lint", "lint", "backend"),
        rr.Expected("backend/unit", "unit", "backend"),
    ]
    assert [(j.job, j.result) for j in rr.classify(log, expected=exp).jobs] == [
        ("backend/lint", rr.PASSED),
        ("backend/unit", rr.FAILED),
    ]


def test_a_matrix_leg_without_a_failed_step_beside_a_failed_leg_is_no_result() -> None:
    def leg(n: int, *, step_fails: bool) -> list[dict[str, Any]]:
        name, m = f"backend/CI/unit-{n}", {"v": str(n)}
        return [
            ev(name, "unit", m, step="t", stepResult="failure" if step_fails else "success"),
            ev(name, "unit", m, jobResult="failure", msg="x"),
        ]

    log = [*leg(1, step_fails=True), *leg(2, step_fails=False)]
    exp = rr.Expected("backend/unit", "unit", "backend")
    jobs = {j.job: j for j in rr.classify(log, expected=[exp]).jobs}
    assert jobs["backend/unit (1)"].result == rr.FAILED
    two = jobs["backend/unit (2)"]
    assert two.result == rr.NO_RESULT
    assert two.reason == (
        "act gives one result for the whole matrix; replay this leg alone: --matrix v:2"
    )


def test_a_counter_that_is_0_is_said_in_every_run_and_the_result_stays() -> None:
    old = {"o/r": {"j": {"pytest": 0}}}
    job, _ = apply(passed_row(pytest=0), old)
    assert job.result == rr.PASSED
    assert "counter pytest is 0" in job.reason
    job, _ = apply(passed_row(pytest=0), {"o/r": {"j": {"pytest": 5}}}, accept=True)
    assert "counter pytest is 0" in job.reason


def _failed_step(step: str, *lines: str) -> list[dict[str, Any]]:
    out = [ev("w/j", "j", step=step, raw_output=True, msg=x + "\n") for x in lines]
    return [
        *out,
        ev("w/j", "j", step=step, stepResult="failure", msg="x"),
        ev("w/j", "j", jobResult="failure", msg="x"),
    ]


def test_a_step_that_lacks_its_token_input_is_partial_by_its_output() -> None:
    for name in ("token", "repo-token", "GITHUB_TOKEN"):
        log = _failed_step("scan", f"Error: Input required and not supplied: {name}")
        (job,) = rr.classify(log, expected=[rr.Expected("j", "j")]).jobs
        assert job.result == rr.PARTIAL, name
        assert "needs a GitHub token" in job.reason
    log = _failed_step("scan", "Error: Input required and not supplied: path")
    (job,) = rr.classify(log, expected=[rr.Expected("j", "j")]).jobs
    assert job.result == rr.FAILED


def test_a_token_input_error_event_without_raw_output_is_partial() -> None:
    """`::error::Input required and not supplied: token` comes as an error event of act."""
    log = [
        ev(
            "w/j",
            "j",
            step="scan",
            level="error",
            msg="::error::Input required and not supplied: token",
        ),
        ev("w/j", "j", step="scan", stepResult="failure", msg="x"),
        ev("w/j", "j", jobResult="failure", msg="x"),
    ]
    (job,) = rr.classify(log, expected=[rr.Expected("j", "j")]).jobs
    assert job.result == rr.PARTIAL
    assert "needs a GitHub token" in job.reason
    other = [{**e, "msg": e["msg"].replace("token", "path")} for e in log]
    (job,) = rr.classify(other, expected=[rr.Expected("j", "j")]).jobs
    assert job.result == rr.FAILED


def test_two_failed_steps_are_partial_only_when_each_one_needs_a_token() -> None:
    def log(*steps: tuple[str, str]) -> list[dict[str, Any]]:
        out: list[dict[str, Any]] = []
        for i, (name, _) in enumerate(steps):
            out.append(ev("w/j", "j", step=name, stepID=[str(i)], stepResult="failure", msg="x"))
        return [*out, ev("w/j", "j", jobResult="failure", msg="x")]

    exp = rr.Expected("j", "j", token_ids=("0", "2"))
    # a hosted step fails, then a step with `if: always()` fails for a real reason
    (job,) = rr.classify(log(("init", "t"), ("cleanup", "r")), expected=[exp]).jobs
    assert (job.result, job.reason) == (rr.FAILED, "step 'cleanup' failed")
    # both need a token
    (job,) = rr.classify(log(("init", "t"), ("x", "r"), ("again", "t")), expected=[exp]).jobs
    assert job.result == rr.FAILED
    both = rr.Expected("j", "j", token_ids=("0", "1"))
    (job,) = rr.classify(log(("init", "t"), ("again", "t")), expected=[both]).jobs
    assert job.result == rr.PARTIAL


def test_the_matrix_hint_prints_json_values() -> None:
    def leg(n: int, value: Any, *, step_fails: bool) -> list[dict[str, Any]]:  # noqa: ANN401 - any JSON value
        name, m = f"backend/CI/unit-{n}", {"experimental": value}
        return [
            ev(name, "unit", m, step="t", stepResult="failure" if step_fails else "success"),
            ev(name, "unit", m, jobResult="failure", msg="x"),
        ]

    for value, shown in ((False, "false"), (True, "true"), (3, "3"), ("osv", "osv")):
        log = [*leg(1, "x", step_fails=True), *leg(2, value, step_fails=False)]
        exp = rr.Expected("backend/unit", "unit", "backend")
        jobs = {j.job: j for j in rr.classify(log, expected=[exp]).jobs}
        assert jobs[f"backend/unit ({shown})"].reason.endswith(f"--matrix experimental:{shown}")


def test_a_skipped_job_that_ran_is_partial_when_it_would_be_partly() -> None:
    log = [ev("w/j", "j", jobResult="success", msg="x")]
    exp = rr.Expected("j", "j", replay="skipped", why="cond", partly="reads secrets.X")
    (job,) = rr.classify(log, expected=[exp]).jobs
    assert job.result == rr.PARTIAL
    assert "secrets.X" in job.reason
    (job,) = rr.classify(log, expected=[rr.Expected("j", "j", replay="skipped")]).jobs
    assert job.result == rr.PASSED


_SAID = [
    "Line: 6 Column 5: Unknown Property env",
    "Actions YAML Schema Validation Error detected:",
    "For more information, see: https://nektosact.com/usage/schema.html",
]


def test_act_that_stopped_before_the_job_says_why() -> None:
    ev = [{"replay": "act-exit", "code": 1, "targets": ["repo"], "says": _SAID}]
    (job,) = rr.classify(ev, expected=[rr.Expected("repo", "repo")]).jobs
    assert job.result == rr.NO_RESULT
    assert (
        job.reason == "act stopped before the job: Actions YAML Schema Validation Error detected:"
    )
    assert job.detail == "\n".join(_SAID)
    assert "Unknown Property env" in rr.table(rr.Result((job,)))


def test_what_act_said_without_an_error_line_gives_the_last_line_cut_to_120() -> None:
    ev = [{"replay": "act-exit", "code": 1, "targets": ["repo"], "says": ["a", "b" * 200]}]
    (job,) = rr.classify(ev, expected=[rr.Expected("repo", "repo")]).jobs
    assert job.reason == "act stopped before the job: " + "b" * 120


def test_act_exit_without_says_stays_as_it_was() -> None:
    ev = [{"replay": "act-exit", "code": 1, "targets": ["repo"], "says": []}]
    (job,) = rr.classify(ev, expected=[rr.Expected("repo", "repo")]).jobs
    assert (job.result, job.reason, job.detail) == (
        rr.NO_RESULT,
        "act gave no result for the job",
        "",
    )
