#!/usr/bin/env python3
# your-service-name — adaptable service template (see wiki/getting-started.md)
"""replay_results.py: what act's log says about each job of a replay, said honestly.

`classify` reads the events of act's `--json` log and the jobs that `ci-replay.sh plan` names, and
gives one result per job and matrix leg. A job that never really ran is never `passed`:

  passed          act says success, and nothing below applies
  failed          act says failure; the first failed step and its last 15 lines are in `detail`
  skipped         act says skipped, the plan says skipped and act's exit is 0 (the condition is the
                  reason); a skip the plan did not expect is no-result
  partial         success, but the plan calls the job `partly`, or a continue-on-error step failed,
                  or the failed step reads a GitHub token or a secret, which a replay never has (or
                  its output says `Input required and not supplied: ...token`)
  image-gap       failure, and the failed step ended with 127 or printed `command not found`:
                  the runner image lacks a tool
  port-taken      a host port of a service is in use; act did not start (hint: --port OLD=NEW)
  zero-count      it would be passed or partial, but a counter (tests run, files checked, commits
                  scanned) that was above 0 last time is 0 or missing now
  not-replayable  the plan says no: the job was not run
  no-result       act gave no result, or the timeout came, or the disk was full, or the run was
                  cancelled, or an event has a value this module does not know

When several apply: no-result, image-gap, failed, zero-count, partial, passed.

Usage: replay_results.py --log FILE --expected FILE --out DIR [--counts-file FILE --repo NAME]
       [--accept-counts]
  FILE of --expected: a JSON list of {name, job_id, caller, replay, why, token_steps, token_ids,
  legs}, as `ci-replay.sh run` writes it (token_steps, token_ids: the names and act's step ids
  of the steps that read a token or secret; legs: the matrix legs that must have a result).
  A JSON object {"replay": "timeout", "targets": [NAME...]} in the log marks the jobs that the
  timeout stopped; {"replay": "disk-full", "targets": [NAME...], "reason": TEXT} those that a full
  disk stopped. {"replay": "port-taken", "targets": [NAME...], "job", "service", "port",
  "hint"} marks the jobs that a taken port kept from starting. {"replay": "port-unchecked",
  "targets": [NAME...], "notes": [TEXT...]} adds each note to the reason of those jobs (a port that
  could not be tried); "vars-unset" does the same for variables that
  --var-file does not set. Prints the table, writes
  DIR/results.json and DIR/logs/NAME.log.
  --counts-file keeps the counters of each repository, job and matrix leg between runs (see
  `counts`); --accept-counts takes the new numbers when a check really went away.
Exit codes: 0 every job passed or was skipped; 1 otherwise; 2 wrong use.
"""

from __future__ import annotations

import argparse
import contextlib
import json
import os
import re
import sys
from dataclasses import asdict, dataclass, field, replace
from datetime import datetime
from pathlib import Path
from typing import Any

PASSED = "passed"
FAILED = "failed"
SKIPPED = "skipped"
PARTIAL = "partial"
IMAGE_GAP = "image-gap"
NOT_REPLAYABLE = "not-replayable"
NO_RESULT = "no-result"
PORT_TAKEN = "port-taken"
ZERO_COUNT = "zero-count"
GOOD = {PASSED, SKIPPED}

_RESULTS = {"success", "failure", "skipped"}
_TAIL = 15
_NOT_FOUND_EXIT = 127
_KILLED_EXIT = 137
_EXIT = re.compile(r"exitcode '(\d+)'")
_NOT_FOUND = re.compile(r"(?<![^\s:])([^\s:]+): command not found")
_PLATFORM = re.compile(r"-P ([^=\s]+)=")
_CONDITION = re.compile(r"due to '(.*)'")
_NO_RESULT = "act gave no result for the job"
_SAID_CUT = len("act stopped before the job: ") + 120
_TIMEOUT = "the timeout came before the job ended"
_SKIPPED_BUT_RUNS = "act skipped the job although the plan says it runs"
_TOKEN_INPUT = re.compile(r"Input required and not supplied: (\S*token\S*)\s*$", re.IGNORECASE)


@dataclass(frozen=True)
class Expected:
    """One job as `plan` names it: `repo`, or `backend/lint` (caller `backend`, id `lint`)."""

    name: str
    job_id: str
    caller: str = ""
    replay: str = "yes"
    why: str = ""
    token_steps: tuple[str, ...] = ()
    legs: tuple[str, ...] = ()
    token_ids: tuple[str, ...] = ()
    partly: str = ""


@dataclass(frozen=True)
class JobResult:
    job: str
    result: str
    seconds: float
    reason: str
    detail: str = ""
    log: str = ""
    counts: dict[str, int] = field(default_factory=dict)


@dataclass(frozen=True)
class Result:
    jobs: tuple[JobResult, ...] = field(default_factory=tuple)

    @property
    def ok(self) -> bool:
        return bool(self.jobs) and all(j.result in GOOD for j in self.jobs)


@dataclass
class _Step:
    name: str
    output: list[str] = field(default_factory=list)
    result: str = ""
    soft: bool = False
    exit_code: int | None = None
    step_id: str = ""


@dataclass
class _Leg:
    """Everything act said about one job and matrix leg."""

    name: str
    job_id: str
    matrix: dict[str, Any]
    msgs: list[str] = field(default_factory=list)
    steps: list[_Step] = field(default_factory=list)
    job_result: str | None = None
    job_msg: str = ""
    times: list[datetime] = field(default_factory=list)
    unknown: str = ""
    canceled: bool = False
    unsupported: str = ""
    disk_full: bool = False
    lines: list[str] = field(default_factory=list)

    def add(self, e: dict[str, Any]) -> None:
        msg = str(e.get("msg", ""))
        if msg:
            self.msgs.append(msg.rstrip("\n"))
        with contextlib.suppress(KeyError, ValueError):
            self.times.append(datetime.fromisoformat(str(e["time"])))
        if "step" in e and (
            not self.steps or self.steps[-1].name != e["step"] or msg.startswith("⭐ Run")
        ):
            self.steps.append(_Step(str(e["step"])))
        step = self.steps[-1] if self.steps else None
        # act spells the key `stepID` for a job's steps and `stepid` for its own setup steps. The
        # value is a list: the job's step, then the step inside a composite action, numbered anew.
        sid = e.get("stepID") or e.get("stepid")
        if step is not None and sid:
            step.step_id = str(sid[0] if isinstance(sid, list) else sid)
        if "Skipping unsupported platform" in msg:
            label = _PLATFORM.search(msg)
            self.unsupported = label[1] if label else "a label"
        if "stepResult" in e:
            self._step_result(step, e["stepResult"])
        elif "jobResult" in e:
            self._job_result(e["jobResult"], msg)
        elif e.get("raw_output"):
            self._output(step, msg)
        elif step is not None and msg == "Failed but continue next step":
            step.soft = True
        elif e.get("level") == "error":
            self._error(step, msg)

    def _step_result(self, step: _Step | None, value: str) -> None:
        if value not in _RESULTS:
            self.unknown = f"unknown step result {value!r}"
        elif step is not None:
            step.result = value

    def _job_result(self, value: str, msg: str) -> None:
        if value not in _RESULTS:
            self.unknown = f"unknown job result {value!r}"
        else:
            self.job_result = value
            self.job_msg = msg

    def _output(self, step: _Step | None, msg: str) -> None:
        if step is not None:
            step.output.extend(msg.rstrip("\n").split("\n"))
        self.disk_full |= "No space left on device" in msg
        self.lines.extend(msg.rstrip("\n").split("\n"))

    def _error(self, step: _Step | None, msg: str) -> None:
        self.canceled |= msg == "context canceled"
        # `::error::Input required and not supplied: token` comes as an error event, not as output.
        if step is not None and _TOKEN_INPUT.search(_COLOUR.sub("", msg)):
            step.output.append(msg)
        found = _EXIT.search(msg)
        if found and step is not None:
            step.exit_code = int(found[1])

    def seconds(self) -> float:
        if not self.times:
            return 0.0
        return round((max(self.times) - min(self.times)).total_seconds(), 1)

    def order(self) -> int:
        found = re.search(r"-(\d+)$", self.name)
        return int(found[1]) if found else 0

    def label(self, name: str) -> str:
        return f"{name} ({_shown(next(iter(self.matrix.values())))})" if self.matrix else name


def _shown(value: object) -> str:
    """A matrix value as the plan and --matrix write it: text as it is, anything else as JSON."""
    return value if isinstance(value, str) else json.dumps(value)


def _legs(events: list[dict[str, Any]]) -> list[_Leg]:
    legs: dict[tuple[str, str], _Leg] = {}
    for e in events:
        if "job" in e and "jobID" in e:
            name = str(e["job"]).strip()
            matrix = e.get("matrix") or {}
            key = (name, json.dumps(matrix, sort_keys=True))
            legs.setdefault(key, _Leg(name, str(e["jobID"]), matrix)).add(e)
    return list(legs.values())


def _stopped(leg: _Leg) -> tuple[str, str, str] | None:
    """A leg that act did not bring to an end that can be trusted."""
    reason = ""
    if leg.unknown:
        reason = leg.unknown
    elif leg.disk_full:
        reason = "No space left on device"
    elif leg.canceled:
        reason = "the run was cancelled"
    elif leg.job_result is None and leg.unsupported:
        reason = f"act skipped it: unsupported platform {leg.unsupported} (runs-on names no image)"
    elif leg.job_result is None:
        reason = _NO_RESULT
    return (NO_RESULT, reason, "") if reason else None


def _reads_token(step: _Step, exp: Expected) -> bool:
    """By act's step id when the log has one (the step's `id`, or its number), else by name. Also a
    step whose output says that a token input of its action is missing."""
    if any(_TOKEN_INPUT.search(_COLOUR.sub("", x)) for x in step.output):
        return True
    if step.step_id:
        return step.step_id in exp.token_ids
    return step.name in exp.token_steps


def _failure(failed: list[_Step], exp: Expected) -> tuple[str, str, str]:
    """The failed steps in order. The job is partial only when every one of them needs a token."""
    if not failed:
        return FAILED, "the job failed and no step is named", ""
    first = next((s for s in failed if not _reads_token(s, exp)), failed[0])
    text = "\n".join(first.output)
    tail = "\n".join(first.output[-_TAIL:])
    if first.exit_code == _NOT_FOUND_EXIT or "command not found" in text:
        found = _NOT_FOUND.search(text)
        return IMAGE_GAP, f"the runner image lacks `{found[1] if found else 'a command'}`", tail
    if _reads_token(first, exp):  # no other failed step is a real failure
        reason = f'step "{first.name}" needs a GitHub token (or secret), which a replay never has'
        return PARTIAL, reason, tail
    code = f" (exit {first.exit_code})" if first.exit_code is not None else ""
    return FAILED, f"step '{first.name}' failed{code}", tail


def _success(leg: _Leg, exp: Expected) -> tuple[str, str, str]:
    soft = [s.name for s in leg.steps if s.result == "failure" and s.soft]
    hard = [s.name for s in leg.steps if s.result == "failure" and not s.soft]
    reasons = []
    if exp.replay == "partly":
        reasons.append(f"the plan marks it partly: {exp.why}")
    elif exp.replay == "skipped" and exp.partly:
        reasons.append(f"the plan says skipped but it ran, and it would be partly: {exp.partly}")
    if soft:
        reasons.append("continue-on-error step failed: " + ", ".join(soft))
    if hard:
        reasons.append("a step failed but act says the job passed: " + ", ".join(hard))
    return (PARTIAL, "; ".join(reasons), "") if reasons else (PASSED, "", "")


def _act_exit(code: int, says: str = "success") -> str:
    if code == _KILLED_EXIT:
        return f"act was killed (often: out of memory), exit {code}, although the job says {says}"
    return f"act ended with exit {code} although the job says {says}"


def _failed_step(leg: _Leg) -> bool:
    return any(s.result == "failure" and not s.soft for s in leg.steps)


def _one(  # noqa: PLR0913, PLR0911 - one result per leg: each rule is one return
    leg: _Leg,
    exp: Expected,
    *,
    stop: str,
    exit_code: int = 0,
    failed_needs: tuple[str, ...] = (),
    sibling_failed: bool = False,
) -> tuple[str, str, str]:
    """(result, reason, detail) of one leg. stop: why act was stopped, if it was. exit_code: act's,
    if not 0 and no job of the run failed. failed_needs: the other jobs of the run that failed.
    sibling_failed: another leg of the same job has a failed step."""
    if stop:
        return NO_RESULT, stop, ""
    stopped = _stopped(leg)
    if stopped:
        return stopped
    if leg.job_result == "skipped":
        if exp.replay != "skipped":
            why = "; ".join([_SKIPPED_BUT_RUNS, *(f"{n} failed" for n in failed_needs)])
            return NO_RESULT, why, ""
        if exit_code:
            return NO_RESULT, _act_exit(exit_code, "skipped"), ""
        found = _CONDITION.search(leg.job_msg)
        return SKIPPED, found[1] if found else "its condition is false", ""
    if exit_code:
        return NO_RESULT, _act_exit(exit_code), ""
    if leg.job_result == "failure":
        failed = [s for s in leg.steps if s.result == "failure" and not s.soft]
        if not failed and sibling_failed and leg.matrix:
            key, value = next(iter(leg.matrix.items()))
            why = (
                "act gives one result for the whole matrix; "
                f"replay this leg alone: --matrix {key}:{_shown(value)}"
            )
            return NO_RESULT, why, ""
        return _failure(failed, exp)
    return _success(leg, exp)


def _mine(legs: list[_Leg], exp: Expected, callers: set[str]) -> list[_Leg]:
    if not exp.caller:
        return [x for x in legs if x.job_id == exp.job_id and x.name.split("/")[0] not in callers]
    own = [x for x in legs if x.job_id == exp.job_id and x.name.split("/")[0] == exp.caller]
    # The caller's own condition may have skipped it.
    return own or [
        x
        for x in legs
        if x.job_id == exp.caller
        and x.job_result == "skipped"
        and x.name.split("/")[0] != exp.caller
    ]


def _segments(events: list[dict[str, Any]]) -> list[tuple[set[str] | None, list[dict[str, Any]]]]:
    """The events of each act run. A `start` marker names the jobs that the run was for; events
    before any marker (or a log without markers) belong to every job."""
    segments: list[tuple[set[str] | None, list[dict[str, Any]]]] = [(None, [])]
    for e in events:
        if e.get("replay") == "start":
            segments.append((set(e.get("targets", [])), []))
        else:
            segments[-1][1].append(e)
    return [x for x in segments if x[0] is not None or x[1]]


def _own_legs(
    segments: list[tuple[set[str] | None, list[dict[str, Any]]]], name: str
) -> list[_Leg]:
    """The legs of the act run made for `name`; no leg of another run counts."""
    for targets, es in segments:
        if targets is not None and name in targets:
            return _legs(es)
    return next((_legs(es) for targets, es in segments if targets is None), [])


def _lost(mine: list[_Leg], exp: Expected, rows: list[JobResult], *, stop: str) -> list[JobResult]:
    """One row for each expected matrix leg that act gave nothing for."""
    if not exp.legs or any(x.job_id != exp.job_id for x in mine):
        return []
    have = {x.label(exp.name) for x in mine}
    lost = [x for x in exp.legs if x not in have]
    failed = [r.job for r in rows if r.result == FAILED]
    out = []
    for name in lost:
        if failed:
            names = ", ".join(failed)
            reason = f"act gave no result for this leg; {names} failed, so it may not have run"
            out.append(JobResult(name, FAILED, 0.0, reason))
        else:
            out.append(JobResult(name, NO_RESULT, 0.0, stop or _NO_RESULT))
    return out


def _act_said(said: list[str]) -> str:
    """The reason when act stopped before the job and said why in plain text."""
    line = next((x for x in said if "Error" in x or "error" in x), said[-1])
    return f"act stopped before the job: {line}"[:_SAID_CUT]


def _port_taken(e: dict[str, Any]) -> str:
    hint = f"; run with {e['hint']}" if e.get("hint") else ""
    what = f"job {e.get('job')}, service {e.get('service')}: port {e.get('port')}"
    return f"{what} is taken on this computer{hint}"


_COLOUR = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]")
_PYTEST = re.compile(r"^(?:=+ )?(\d+ [a-z]+(?:, \d+ [a-z]+)*|no tests ran) in [\d.]+s\b")
_PYTEST_WORDS = {
    "passed",
    "failed",
    "error",
    "errors",
    "skipped",
    "xfailed",
    "xpassed",
    "deselected",
}
_VITEST = re.compile(r"^Tests\s+\d+ \w+(?: \| \d+ \w+)* \((\d+)\)$")
_HELM = re.compile(r"^Tests:\s+.*?(\d+) total$")
_BATS = re.compile(r"^(?:not )?ok \d+\b")
_PLAYWRIGHT = re.compile(r"^Running (\d+) tests? using \d+ workers?\b")
_NODE_TEST = re.compile(r"^(?:\u2139|#) tests (\d+)$")
_RUFF = re.compile(
    r"(\d+) files? (?:would be reformatted|already formatted|left unchanged|reformatted)"
)
_ONE_NUMBER = {
    "mypy": re.compile(r"no issues found in (\d+) source files?"),
    "gitleaks": re.compile(r"(\d+) commits? scanned"),
    "chart-testing": re.compile(r"(\d+) chart\(s\) linted"),
    "docs-shell-lint": re.compile(r"docs-shell-lint: (\d+) file\(s\) checked"),
}


def _line_counts(line: str) -> list[tuple[str, int]]:
    """The counters that one plain output line carries."""
    out: list[tuple[str, int]] = []
    found = _PYTEST.match(line)
    if found and (
        found[1] == "no tests ran" or _PYTEST_WORDS & set(re.findall(r"\d+ (\w+)", found[1]))
    ):
        out.append(
            (
                "pytest",
                sum(
                    int(n)
                    for n, w in re.findall(r"(\d+) (\w+)", found[1])
                    if w in ("passed", "failed")
                ),
            )
        )
    if found := _VITEST.match(line):
        out.append(("vitest", int(found[1])))
    if found := _HELM.match(line):
        out.append(("helm-unittest", int(found[1])))
    if _BATS.match(line):
        out.append(("bats", 1))
    if found := _PLAYWRIGHT.match(line):
        out.append(("playwright", int(found[1])))
    if found := _NODE_TEST.match(line):
        out.append(("node-test", int(found[1])))
    if ruff := _RUFF.findall(line):
        out.append(("ruff-format", sum(int(n) for n in ruff)))
    for name, pattern in _ONE_NUMBER.items():
        if found := pattern.search(line):
            out.append((name, int(found[1])))
    return out


def _count(lines: list[str]) -> dict[str, int]:
    total: dict[str, int] = {}
    for raw in lines:
        for name, n in _line_counts(_COLOUR.sub("", raw).strip()):
            total[name] = total.get(name, 0) + n
    return total


def counts(events: list[dict[str, Any]]) -> dict[str, int]:
    """What the scanners of a job say they scanned, from the plain output of the events, added up
    over every step: pytest, vitest, helm-unittest, bats, playwright, node-test, ruff-format, mypy,
    gitleaks, chart-testing and docs-shell-lint. A counter that no line shows is not in the
    answer."""
    lines: list[str] = []
    for e in events:
        if e.get("raw_output"):
            lines.extend(str(e.get("msg", "")).rstrip("\n").split("\n"))
    return _count(lines)


def apply_counts(
    result: Result, store: dict[str, Any], repo: str, *, accept: bool = False
) -> tuple[Result, dict[str, Any]]:
    """Compares the counters of each passed or partial row with those of the last run of the same
    repository, job and matrix leg. A counter that was above 0 and is 0 or missing now makes the
    row zero-count (unless `accept`); the numbers of the other rows are kept for next time."""
    new = {r: dict(jobs) for r, jobs in store.items()}
    mine = new.setdefault(repo, {})
    rows: list[JobResult] = []
    for row in result.jobs:
        if row.result not in (PASSED, PARTIAL):
            rows.append(row)
            continue
        old = mine.get(row.job)
        notes: list[str] = []
        if old is not None and not accept:
            bad = [
                f"counter {c} was {n} last time and is "
                + (f"{row.counts[c]}" if c in row.counts else "missing")
                + " now"
                for c, n in old.items()
                if n > 0 and row.counts.get(c, 0) == 0
            ]
            if bad:
                reason = "; ".join([*bad, "--accept-counts takes the new numbers"])
                if row.reason:
                    reason += f" (it was {row.result}: {row.reason})"
                rows.append(replace(row, result=ZERO_COUNT, reason=reason))
                continue
        first = " in the first run of this job" if old is None else ""
        notes += [f"warning: counter {c} is 0{first}" for c, n in row.counts.items() if n == 0]
        if not row.counts:
            notes.append("no counter")
        mine[row.job] = dict(row.counts)
        reason = "; ".join(x for x in (row.reason, *notes) if x)
        rows.append(replace(row, reason=reason))
    return Result(tuple(rows)), new


def _valid_counts(data: object) -> bool:
    """repo -> job -> counter -> a whole number of 0 or more (never a bool)."""
    return isinstance(data, dict) and all(
        isinstance(jobs, dict)
        and all(
            isinstance(cs, dict)
            and all(isinstance(n, int) and not isinstance(n, bool) and n >= 0 for n in cs.values())
            for cs in jobs.values()
        )
        for jobs in data.values()
    )


def load_counts(path: Path) -> tuple[dict[str, Any], str]:
    """The kept counters, and a warning when the file is damaged (then it starts anew)."""
    if not path.exists():
        return {}, ""
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        if _valid_counts(data):
            return data, ""
    except (OSError, ValueError):
        pass
    return {}, f"{path} is damaged; the counters start anew"


def save_counts(path: Path, store: dict[str, Any]) -> None:
    """Writes by rename, so a reader never sees half a file. On an OSError the temporary file is
    removed and the error is raised."""
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.{os.getpid()}.tmp")
    try:
        tmp.write_text(json.dumps(store, indent=2, sort_keys=True) + "\n", encoding="utf-8")
        tmp.replace(path)
    except OSError:
        with contextlib.suppress(OSError):
            tmp.unlink()
        raise


def _notes(events: list[dict[str, Any]]) -> dict[str, list[str]]:
    """All notes of the port-unchecked and vars-unset events, in order, for each job."""
    found: dict[str, list[str]] = {}
    for e in events:
        if e.get("replay") in ("port-unchecked", "vars-unset"):
            for t in e.get("targets", []):
                found.setdefault(t, []).extend(str(n) for n in e.get("notes", []))
    return found


def classify(events: list[dict[str, Any]], *, expected: list[Expected]) -> Result:
    """One JobResult per expected job and matrix leg, in the order of `expected`."""
    segments = _segments(events)
    stops = {
        t: _TIMEOUT for e in events if e.get("replay") == "timeout" for t in e.get("targets", [])
    }
    for e in events:
        if e.get("replay") == "disk-full":
            stops.update(
                {t: str(e.get("reason", "the disk is full")) for t in e.get("targets", [])}
            )
    codes = {
        t: int(e["code"]) for e in events if e.get("replay") == "act-exit" for t in e["targets"]
    }
    says = {
        t: [str(x) for x in e.get("says") or []]
        for e in events
        if e.get("replay") == "act-exit"
        for t in e["targets"]
    }
    taken = {t: e for e in events if e.get("replay") == "port-taken" for t in e.get("targets", [])}
    unchecked = _notes(events)
    callers = {x.caller for x in expected if x.caller}
    out: list[JobResult] = []
    for exp in expected:
        if exp.replay == "no":
            out.append(JobResult(exp.name, NOT_REPLAYABLE, 0.0, exp.why))
            continue
        if exp.name in taken:
            out.append(JobResult(exp.name, PORT_TAKEN, 0.0, _port_taken(taken[exp.name])))
            continue
        run_legs = _own_legs(segments, exp.name)
        mine = _mine(run_legs, exp, callers)
        stop = stops.get(exp.name, "")
        if not mine and not exp.legs:
            said = says.get(exp.name, []) if not stop else []
            if said:
                out.append(JobResult(exp.name, NO_RESULT, 0.0, _act_said(said), "\n".join(said)))
            else:
                out.append(JobResult(exp.name, NO_RESULT, 0.0, stop or _NO_RESULT))
        # act's exit counts against a job only when no job of the same act run failed.
        failed_ids = tuple(dict.fromkeys(x.job_id for x in run_legs if x.job_result == "failure"))
        code = 0 if failed_ids else codes.get(exp.name, 0)
        rows: list[JobResult] = []
        for leg in sorted(mine, key=_Leg.order):
            sibling = any(o is not leg and o.job_id == leg.job_id and _failed_step(o) for o in mine)
            needs = tuple(i for i in failed_ids if i != leg.job_id)
            result, reason, detail = _one(
                leg, exp, stop=stop, exit_code=code, failed_needs=needs, sibling_failed=sibling
            )
            log = "\n".join(leg.msgs) + "\n"
            rows.append(
                JobResult(
                    leg.label(exp.name),
                    result,
                    leg.seconds(),
                    reason,
                    detail,
                    log,
                    _count(leg.lines),
                )
            )
        notes = unchecked.get(exp.name, [])
        rows = [replace(r, reason="; ".join(x for x in (r.reason, *notes) if x)) for r in rows]
        rows += _lost(mine, exp, rows, stop=stop)
        out += rows
    return Result(tuple(out))


def table(result: Result) -> str:
    rows = [("JOB", "RESULT", "SECONDS", "REASON")]
    rows += [
        (j.job, j.result, f"{j.seconds:.0f}", j.reason.replace("\n", " ")) for j in result.jobs
    ]
    w = [max(len(r[i]) for r in rows) for i in range(3)]
    lines = [f"{r[0]:<{w[0]}}  {r[1]:<{w[1]}}  {r[2]:>{w[2]}}  {r[3]}".rstrip() for r in rows]
    for j in result.jobs:
        if j.detail:
            lines += ["", f"last output of the failed step of {j.job}:"]
            lines += ["  " + x for x in j.detail.split("\n")]
    return "\n".join(lines) + "\n"


def write_report(result: Result, out: Path) -> None:
    (out / "logs").mkdir(parents=True, exist_ok=True)
    rows = [{k: v for k, v in asdict(j).items() if k != "log"} for j in result.jobs]
    (out / "results.json").write_text(json.dumps(rows, indent=2) + "\n", encoding="utf-8")
    used: set[str] = set()
    for j in result.jobs:
        if j.log:
            safe = re.sub(r"[^A-Za-z0-9._()-]+", "_", j.job)
            name, n = safe, 1
            while name in used:
                n += 1
                name = f"{safe}~{n}"
            used.add(name)
            (out / "logs" / f"{name}.log").write_text(j.log, encoding="utf-8")


def read_events(path: Path) -> list[dict[str, Any]]:
    """The JSON objects of act's log; the few lines that are no JSON are skipped."""
    events: list[dict[str, Any]] = []
    for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
        try:
            e = json.loads(line)
        except ValueError:
            continue
        if isinstance(e, dict):
            events.append(e)
    return events


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(prog="replay_results.py")
    parser.add_argument("--log", type=Path, required=True)
    parser.add_argument("--expected", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--counts-file", type=Path)
    parser.add_argument("--repo", default="")
    parser.add_argument("--accept-counts", action="store_true")
    args = parser.parse_args(argv)
    expected = [
        Expected(
            **{
                **x,
                "token_steps": tuple(x.get("token_steps", ())),
                "legs": tuple(x.get("legs", ())),
                "token_ids": tuple(x.get("token_ids", ())),
                "partly": str(x.get("partly") or ""),
            }
        )
        for x in json.loads(args.expected.read_text(encoding="utf-8"))
    ]
    result = classify(read_events(args.log), expected=expected)
    if args.counts_file:
        store, warning = load_counts(args.counts_file)
        if warning:
            sys.stderr.write(f"ci-replay: warning: {warning}\n")
        result, store = apply_counts(result, store, args.repo, accept=args.accept_counts)
    write_report(result, args.out)
    sys.stdout.write(table(result))
    sys.stdout.flush()
    if args.counts_file:
        try:
            save_counts(args.counts_file, store)
        except OSError as e:
            sys.stderr.write(f"ci-replay: warning: the counters could not be saved: {e}\n")
    return 0 if result.ok else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
