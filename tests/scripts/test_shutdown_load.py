"""The graceful-shutdown check's load client and failure report, with no cluster: the real client
script runs against a small server on 127.0.0.1 that resets connections on cue, and the
assertions and the log report run over stub runs and a stub kubectl."""

from __future__ import annotations

import json
import socket
import subprocess
import sys
import threading
import time
from collections.abc import Callable, Iterator
from datetime import UTC, datetime
from types import SimpleNamespace
from typing import TYPE_CHECKING, Any, cast

import pytest

from tests.k8s import test_graceful_shutdown as gs

if TYPE_CHECKING:
    from tests.k8s._kube import Kube

# plan(method, n, idx) -> what the server does with the request n (0-based) of connection idx.
Plan = Callable[[str, int, int], str]
WRITE_RESET_AT = 2  # the POST, on a reused connection, the server resets
WITHHELD = 2  # the stub logs' secret-looking lines


class _Server:
    """Answers 200 (a POST 201) with an empty items list, unless the plan says otherwise:
    reset (read the request, then RST), fin (read it, then close), partial (RST after half a
    header), 503, hang, or close-split (Connection: close, the body in a later write)."""

    def __init__(self, plan: Plan) -> None:
        self.plan = plan
        self.sock = socket.socket()
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen(64)
        self.port = self.sock.getsockname()[1]
        self.count = 0
        self.seen: list[str] = []  # the path of each request
        threading.Thread(target=self._accept, daemon=True).start()

    def _accept(self) -> None:
        while True:
            try:
                conn, _ = self.sock.accept()
            except OSError:
                return
            idx, self.count = self.count, self.count + 1
            threading.Thread(target=self._serve, args=(conn, idx), daemon=True).start()

    def _serve(self, conn: socket.socket, idx: int) -> None:  # noqa: C901
        buf, n = b"", 0
        try:
            while True:
                while b"\r\n\r\n" not in buf:
                    data = conn.recv(4096)
                    if not data:
                        return
                    buf += data
                head, _, buf = buf.partition(b"\r\n\r\n")
                lines = head.decode().split("\r\n")
                length = next(
                    (int(h.split(":")[1]) for h in lines if h.lower().startswith("content-length")),
                    0,
                )
                while len(buf) < length:
                    buf += conn.recv(4096)
                buf = buf[length:]
                method, path = lines[0].split()[:2]
                self.seen.append(path)
                action = self.plan(method, n, idx)
                n += 1
                if action == "hang":
                    conn.recv(1)
                    return
                if action == "fin":
                    return
                if action == "close-split":
                    conn.sendall(
                        b"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: 13\r\n\r\n"
                    )
                    time.sleep(0.2)
                    conn.sendall(b'{"items": []}')
                    return
                if action == "page":
                    body = b'<link href="/_astro/a.css">'
                    conn.sendall(
                        b"HTTP/1.1 200 OK\r\nContent-Length: "
                        + str(len(body)).encode()
                        + b"\r\n\r\n"
                        + body
                    )
                    continue
                if action in ("reset", "partial"):
                    if action == "partial":
                        conn.sendall(b"HTTP/1.1 200 OK\r\nContent-Le")
                    conn.setsockopt(
                        socket.SOL_SOCKET, socket.SO_LINGER, b"\x01\x00\x00\x00\x00\x00\x00\x00"
                    )
                    return
                body = b'{"items": []}'
                status = b"201 Created" if method == "POST" else b"200 OK"
                if action == "503":
                    status = b"503 Service Unavailable"
                conn.sendall(
                    b"HTTP/1.1 " + status + b"\r\nContent-Type: application/json\r\n"
                    b"Content-Length: " + str(len(body)).encode() + b"\r\n\r\n" + body
                )
        finally:
            conn.close()


@pytest.fixture
def serve() -> Iterator[Callable[[Plan], _Server]]:
    servers: list[_Server] = []

    def start(plan: Plan) -> _Server:
        servers.append(_Server(plan))
        return servers[-1]

    yield start
    for s in servers:
        s.sock.close()


def _load(  # noqa: PLR0913
    server: _Server,
    *,
    write_rate: float = 0,
    timeout: float = 5,
    resend: str = "1",
    fault: str = "",
    asset: bool = False,
) -> dict[str, Any]:
    """The client script, run for a second. ``fault`` is Python placed before the threads start,
    to make the request function raise on cue (a BrokenPipeError cannot be made to arrive between
    the client's check and its write)."""
    env = {
        "RESEND": resend,
        "MAX_RESENDS": str(gs.MAX_RESENDS),
        "TARGET": f"http://127.0.0.1:{server.port}/api/items",
        "RATE": "20",
        "DURATION": "1",
        "TIMEOUT": str(timeout),
        "CLIENTS": "1",
        "WRITE_RATE": str(write_rate),
        "WRITERS": "1",
        "WRITE_PATH": "/api/items",
        "WRITE_PREFIX": "t",
        "ASSET": "1" if asset else "0",
    }
    done = subprocess.run(
        [
            sys.executable,
            "-I",
            "-c",
            gs.LOAD.replace("t0 = time.time()\nthreads", fault + "t0 = time.time()\nthreads"),
        ],
        env=env,
        capture_output=True,
        text=True,
        timeout=60,
        check=False,
    )
    assert done.returncode == 0, done.stderr
    return json.loads(done.stdout.strip().splitlines()[-1])  # type: ignore[no-any-return]


def test_with_an_asset_the_load_asks_for_the_page_and_the_file_it_names(
    serve: Callable[[Plan], _Server],
) -> None:
    server = serve(lambda _m, _n, _i: "page")
    out = _load(server, asset=True)
    assert out["paths"][1] == "/_astro/a.css"
    # What was sent, not only what was planned; the first page request finds the asset's name.
    assert min(server.seen[1:].count("/api/items"), server.seen.count("/_astro/a.css")) > 1
    assert out["statuses"] == {"200": out["total"]}


def test_the_runs_assertions_refuse_a_404_of_the_asset() -> None:
    run: dict[str, Any] = {
        "failed": 0, "via": "service", "victim": "p", "deleted": 0.0, "gone": 1.0, "prestop": 0,
        "writes": None,
        "summary": {"resent": 0, "resends": [], "total": 1, "expected": 1, "first": 0, "last": 0,
                    "paths": ["/", "/_astro/a.css"], "statuses": {"200": 1, "404": 1}},
        "answered": 10**6, "answered_before_delete": 10**6, "answered_after_gone": 10**6,
        "replacement_ready": 0.0, "terminating": True,
    }  # fmt: skip
    run["summary"]["first"], run["summary"]["last"] = -gs.LEAD, 10.0
    with pytest.raises(AssertionError, match="not only 200"):
        gs._assert_run(run, "service")


def test_a_reset_on_a_reused_connection_is_resent_once_and_counted(
    serve: Callable[[Plan], _Server],
) -> None:
    out = _load(serve(lambda _m, n, i: "reset" if (i, n) == (0, 3) else "ok"))
    assert out["resent"] == 1
    assert out["failures"] == []
    assert out["connection_errors"] == 0
    assert out["statuses"] == {"200": 20}
    assert out["resends"][0]["name"]
    assert "Reset" in out["resends"][0]["error"]
    assert out["resends"][0]["ms"] >= 0


def test_a_reset_on_a_new_connection_fails(serve: Callable[[Plan], _Server]) -> None:
    out = _load(serve(lambda _m, n, i: "reset" if (i, n) == (0, 0) else "ok"))
    assert out["resent"] == 0
    assert out["connection_errors"] == 1
    assert len(out["failures"]) == 1


def test_two_resets_in_a_row_fail(serve: Callable[[Plan], _Server]) -> None:
    out = _load(serve(lambda _m, n, i: "reset" if (i, n) in {(0, 3), (1, 0)} else "ok"))
    assert out["resent"] == 1
    assert out["connection_errors"] == 1
    assert "after a resend" in out["failures"][0]["error"]


def test_a_reset_after_part_of_the_answer_fails(serve: Callable[[Plan], _Server]) -> None:
    out = _load(serve(lambda _m, n, i: "partial" if (i, n) == (0, 3) else "ok"))
    assert out["resent"] == 0
    assert out["connection_errors"] == 1


def test_a_timeout_fails_and_is_not_resent(serve: Callable[[Plan], _Server]) -> None:
    out = _load(serve(lambda _m, n, i: "hang" if (i, n) == (0, 3) else "ok"), timeout=0.3)
    assert out["resent"] == 0
    assert out["timeouts"] == 1
    assert len(out["failures"]) == 1


def test_a_post_reset_fails_and_is_not_resent(serve: Callable[[Plan], _Server]) -> None:
    spent: list[int] = []

    def plan(method: str, n: int, _idx: int) -> str:
        if method == "POST" and n == WRITE_RESET_AT and not spent:
            spent.append(n)
            return "reset"
        return "ok"

    out = _load(serve(plan), write_rate=10)
    writes = out["writes"]
    assert out["failures"] == []
    assert out["resent"] == 0
    assert writes["resent"] == 0
    assert writes["connection_errors"] == 1
    assert writes["failures"][0]["name"]


def test_a_5xx_fails_and_is_not_resent(serve: Callable[[Plan], _Server]) -> None:
    out = _load(serve(lambda _m, n, i: "503" if (i, n) == (0, 3) else "ok"))
    assert out["resent"] == 0
    assert out["statuses"]["503"] == 1
    assert len(out["failures"]) == 1


def test_a_connection_close_answer_with_a_late_body_is_one_answered_request(
    serve: Callable[[Plan], _Server],
) -> None:
    out = _load(serve(lambda _m, n, i: "close-split" if (i, n) == (0, 3) else "ok"))
    assert out["failures"] == []
    assert out["resent"] == 0
    assert out["statuses"] == {"200": 20}
    assert out["clean_closes"] >= 1


def _raise_on_fourth(exc: str) -> str:
    return (
        "_get, calls = get, []\n"
        "def get(conn, name):\n"
        "    calls.append(name)\n"
        f"    if len(calls) == 4:\n        raise {exc}\n"
        "    _get(conn, name)\n"
    )


def test_a_remote_disconnect_on_a_reused_connection_is_resent_once(
    serve: Callable[[Plan], _Server],
) -> None:
    out = _load(serve(lambda _m, n, i: "fin" if (i, n) == (0, 3) else "ok"))
    assert out["resent"] == 1
    assert out["failures"] == []
    assert "RemoteDisconnected" in out["resends"][0]["error"]


def test_a_broken_pipe_on_a_reused_connection_is_resent_once(
    serve: Callable[[Plan], _Server],
) -> None:
    out = _load(serve(lambda *_: "ok"), fault=_raise_on_fourth("BrokenPipeError()"))
    assert out["resent"] == 1
    assert out["failures"] == []
    assert "BrokenPipe" in out["resends"][0]["error"]


def test_another_os_error_is_not_resent(serve: Callable[[Plan], _Server]) -> None:
    out = _load(serve(lambda *_: "ok"), fault=_raise_on_fourth("ConnectionAbortedError()"))
    assert out["resent"] == 0
    assert out["connection_errors"] == 1
    assert len(out["failures"]) == 1


def test_no_resend_when_the_run_turns_it_off(serve: Callable[[Plan], _Server]) -> None:
    out = _load(serve(lambda _m, n, i: "reset" if (i, n) == (0, 3) else "ok"), resend="0")
    assert out["resent"] == 0
    assert out["connection_errors"] == 1


def test_the_client_resends_at_most_max_resends_per_run(serve: Callable[[Plan], _Server]) -> None:
    resets = {(0, 3), (1, 3), (2, 3)}
    out = _load(serve(lambda _m, n, i: "reset" if (i, n) in resets else "ok"))
    assert out["resent"] == gs.MAX_RESENDS
    assert out["connection_errors"] == 1
    assert len(out["failures"]) == 1


# --- the assertions -------------------------------------------------------------------------

PRESTOP = 5
DELETED, GONE = 110.0, 150.0
EARLIEST, LATEST = DELETED + PRESTOP - 1, GONE + 1  # the window a resend may fall in


def _run(**over: object) -> dict[str, Any]:
    n = int(gs.RATE * gs.DURATION)
    summary = {
        "total": n,
        "expected": n,
        "statuses": {"200": n},
        "first": 100.0,
        "last": 200.0,
        "resent": 0,
        "resends": [],
        "failures": [],
        "connection_errors": 0,
        "timeouts": 0,
    }
    run: dict[str, Any] = {
        "target": "http://svc/api",
        "via": "service",
        "victim": "pod-a",
        "prestop": PRESTOP,
        "deleted": DELETED,
        "gone": GONE,
        "replacement_ready": 160.0,
        "terminating": True,
        "answered": n,
        "answered_before_delete": n // 2,
        "answered_after_gone": n // 2,
        "share_429": 0,
        "failed": 0,
        "summary": summary,
        "writes": None,
    }
    return {**run, **over}


def _resending(*times: float, **over: object) -> dict[str, Any]:
    run = _run(**over)
    run["summary"]["resent"] = len(times)
    run["summary"]["resends"] = [{"at": t, "name": "x", "error": "e", "ms": 3} for t in times]
    return run


def test_a_clean_run_and_a_resend_inside_the_window_pass() -> None:
    gs._assert_run(_run(), "service")
    gs._assert_run(_resending(EARLIEST), "service")
    gs._assert_run(_resending(LATEST), "service")


def test_exactly_max_resends_pass_and_one_more_fails() -> None:
    gs._assert_run(_resending(*[EARLIEST + i for i in range(gs.MAX_RESENDS)]), "service")
    with pytest.raises(AssertionError, match="more than"):
        gs._assert_run(_resending(*[EARLIEST + i for i in range(gs.MAX_RESENDS + 1)]), "service")


@pytest.mark.parametrize("at", [DELETED - 1, EARLIEST - 0.5, LATEST + 0.5])
def test_a_resend_outside_the_window_fails(at: float) -> None:
    with pytest.raises(AssertionError, match="outside"):
        gs._assert_run(_resending(at), "service")


def test_a_resend_through_the_waf_fails() -> None:
    with pytest.raises(AssertionError, match="WAF"):
        gs._assert_run(_resending(EARLIEST + 1, via="waf"), "waf")


def test_a_resent_write_fails() -> None:
    writes = {"summary": {"resent": 1}}
    with pytest.raises(AssertionError, match="write was resent"):
        gs._assert_run(_run(writes=writes), "service")


def test_a_client_that_lost_requests_fails() -> None:
    run = _run()
    run["summary"]["total"] -= 1
    with pytest.raises(AssertionError, match="fell short"):
        gs._assert_run(run, "service")


def test_the_prestop_is_read_from_the_pod_and_defaults_to_zero() -> None:
    sleep = {"lifecycle": {"preStop": {"sleep": {"seconds": 7}}}}
    assert gs._prestop_seconds({"spec": {"containers": [{}, sleep]}}) == 7  # noqa: PLR2004
    assert gs._prestop_seconds({"spec": {"containers": [{"lifecycle": {}}]}}) == 0
    assert gs._prestop_seconds({}) == 0


# --- the failure report ---------------------------------------------------------------------


def _at(epoch: float, text: str, prefix: str = "") -> str:
    when = datetime.fromtimestamp(epoch, UTC).strftime("%Y-%m-%dT%H:%M:%S.%fZ")
    return f"{prefix}{when} {text}"


class _Cluster:
    """The kubectl calls of _explain, as _run_both answers them: pods by component, each with its
    log, or None for a log kubectl cannot read (a non-zero status and a message on stderr)."""

    def __init__(self, pods: dict[str, dict[str, str | None]]) -> None:
        self.pods = pods
        self.calls: list[list[str]] = []
        self.timeouts: list[float | None] = []

    def __call__(
        self, cmd: list[str], timeout: float | None = None
    ) -> subprocess.CompletedProcess[str]:
        self.calls.append(cmd)
        self.timeouts.append(timeout)
        done = subprocess.CompletedProcess
        if "get" in cmd:
            tier = cmd[cmd.index("-l") + 1].split(",")[0].split("=")[1]
            items = [{"metadata": {"name": n}} for n in self.pods.get(tier, {})]
            return done(cmd, 0, json.dumps({"items": items}), "")
        name = cmd[cmd.index("logs") + 1]
        for pods in self.pods.values():
            if name in pods:
                if pods[name] is None:
                    return done(cmd, 1, "", "unable to retrieve container logs for x")
                return done(cmd, 0, pods[name], "")
        return done(cmd, 1, "", "not found")


@pytest.fixture
def cluster(
    monkeypatch: pytest.MonkeyPatch,
) -> Callable[[dict[str, dict[str, str | None]]], _Cluster]:
    def make(pods: dict[str, dict[str, str | None]]) -> _Cluster:
        stub = _Cluster(pods)
        monkeypatch.setattr(gs, "_run_both", stub)
        return stub

    return make


KUBE = cast("Kube", SimpleNamespace(base=["kubectl", "-n", "ns"]))


def _evidence(**over: object) -> dict[str, Any]:
    run = _run(via="waf")
    ev: dict[str, Any] = {
        "target": run["target"],
        "via": "waf",
        "victim": "pod-a",
        "prestop": PRESTOP,
        "deleted": DELETED,
        "gone": GONE,
        "run": run,
        "victim_log": _at(100.0, "victim early") + "\n",
    }
    return {**ev, **over}


def test_a_failing_run_explains_itself_with_the_three_logs(
    cluster: Callable[[dict[str, dict[str, str | None]]], _Cluster],
) -> None:
    waf = "\n".join(
        [_at(140.0 + i / 100, f"waf line {i}", "[pod/w1/c] ") for i in range(300)]
        + [_at(GONE + 20, "waf too late", "[pod/w1/c] ")]
    )
    cluster({"waf": {"w1": waf}, "backend": {"b1": _at(141.0, "backend line", "[pod/b1/c] ")}})
    text = gs._explain(KUBE, _evidence())
    assert "victim pod-a log" in text
    assert "victim early" in text
    assert "waf Pods' log" in text
    assert "backend Pods' log" in text
    assert "waf line 199" in text
    assert "waf line 200" not in text  # 200 lines, from the delete plus the preStop
    assert "too late" not in text  # after gone + 10 s
    assert "backend line" in text


def test_the_lines_are_centred_on_the_first_failure_and_sorted(
    cluster: Callable[[dict[str, dict[str, str | None]]], _Cluster],
) -> None:
    lines = [_at(110 + i / 25, f"backend line {i}", "[pod/b1/c] ") for i in range(1500)]
    lines[500] = _at(110 + 500 / 25, "FAILURE-MARK", "[pod/b1/c] ")
    lines.reverse()  # unsorted on purpose
    cluster({"waf": {"w1": ""}, "backend": {"b1": "\n".join(lines)}})
    run = _run(via="waf")
    run["summary"]["failures"] = [{"at": 110 + 500 / 25}]
    text = gs._explain(KUBE, _evidence(run=run))
    part = text.split("backend Pods' log")[1].splitlines()[1:]
    assert len(part) <= gs.LOG_LINES
    index = next(i for i, line in enumerate(part) if "FAILURE-MARK" in line)
    assert gs.LOG_LINES // 4 < index < 3 * gs.LOG_LINES // 4
    assert "backend line 499" in part[index - 1]


def test_without_a_failure_the_lines_are_centred_on_the_delete_plus_prestop(
    cluster: Callable[[dict[str, dict[str, str | None]]], _Cluster],
) -> None:
    lines = [_at(110 + i / 25, f"backend line {i}", "[pod/b1/c] ") for i in range(1500)]
    cluster({"waf": {"w1": ""}, "backend": {"b1": "\n".join(lines)}})
    text = gs._explain(KUBE, _evidence())
    assert "backend line 125\n" in text  # 110 + 5 s = line 125
    assert "backend line 1499" not in text


def test_an_unreadable_log_is_reported_with_its_status_and_the_rest_still_prints(
    cluster: Callable[[dict[str, dict[str, str | None]]], _Cluster],
) -> None:
    cluster(
        {
            "waf": {"w1": None, "w2": _at(141.0, "waf two line", "[pod/w2/c] ")},
            "backend": {"b1": _at(141.0, "backend line", "[pod/b1/c] ")},
        }
    )
    text = gs._explain(KUBE, _evidence())
    assert "w1" in text
    assert "unreadable" in text
    assert "unable to retrieve container logs" in text
    assert "waf two line" in text
    assert "backend line" in text


def test_a_failing_pod_listing_is_reported(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    def broken(cmd: list[str], **_kw: object) -> subprocess.CompletedProcess[str]:
        return subprocess.CompletedProcess(cmd, 1, "", "the server is down")

    monkeypatch.setattr(gs, "_run_both", broken)
    text = gs._explain(KUBE, _evidence())
    assert "waf Pods' log unreadable" in text
    assert "the server is down" in text
    assert "victim early" in text


def test_a_run_that_never_reached_the_delete_says_so() -> None:
    text = gs._explain(KUBE, {"via": "service"})
    assert "no Pod was deleted" in text


SENSITIVE = [
    "DATABASE_URL=postgres://u:pw@h/db",
    "[pod/x/c] {stamp} DATABASE_URL=postgres://u:pw@h/db",
    "[pod/x/c] {stamp} PGPASSFILE=/x",
    "[pod/x/c] {stamp} connecting to postgresql://app:hunter2@db:5432/app",
    "[pod/x/c] {stamp} Authorization: Bearer abc",
    "[pod/x/c] {stamp} Cookie: sid=abc",
    "[pod/x/c] {stamp} X-Request-Id: 1234",
    "[pod/x/c] {stamp} User-Agent: curl/8",
    "[pod/x/c] {stamp} Host: svc",
    "[pod/x/c] {stamp} x-forwarded-for: 10.0.0.1",
]


@pytest.mark.parametrize("line", SENSITIVE)
def test_a_line_that_may_hold_a_secret_or_a_header_is_withheld(line: str) -> None:
    text = line.format(stamp="1970-01-01T00:02:00.000000Z")
    out = gs._tail(text, 0, float("inf"), 0)
    assert "withheld" in out
    for leak in ("pw", "hunter2", "abc", "1234", "curl", "10.0.0.1", "/x"):
        assert leak not in out.replace("withheld", "")


def test_an_ordinary_log_line_is_kept() -> None:
    text = "[pod/x/c] 1970-01-01T00:02:00.000000Z INFO:     10.1.2.3:5 - GET /api/items 200"
    assert "GET /api/items 200" in gs._tail(text, 0, float("inf"), 0)


def _wired(
    monkeypatch: pytest.MonkeyPatch, outcome: BaseException | dict[str, Any]
) -> Callable[[], None]:
    def fake(*args: object) -> dict[str, Any]:
        evidence = cast("dict[str, Any]", args[-1])
        evidence.update(_evidence(victim_log=_at(100.0, "victim line")))
        if isinstance(outcome, BaseException):
            raise outcome
        return outcome

    monkeypatch.setattr(gs, "_delete_under_load", fake)
    return lambda: gs.test_pod_deletion_under_load_fails_no_request(KUBE, {}, "backend", "waf")


def test_the_test_adds_the_logs_to_a_failure_and_only_to_a_failure(
    monkeypatch: pytest.MonkeyPatch,
    cluster: Callable[[dict[str, dict[str, str | None]]], _Cluster],
) -> None:
    stub = cluster(
        {"waf": {"w1": ""}, "backend": {"b1": _at(141.0, "backend line", "[pod/b1/c] ")}}
    )
    with pytest.raises(pytest.fail.Exception) as err:
        _wired(monkeypatch, _run(failed=1, via="waf"))()
    assert "failed requests" in str(err.value)
    assert "victim line" in str(err.value)
    assert "backend line" in str(err.value)

    stub.calls.clear()
    _wired(monkeypatch, _run(via="waf", writes=_good_writes()))()
    assert stub.calls == []


def _good_writes() -> dict[str, Any]:
    n = int(gs.WRITE_RATE * gs.DURATION)
    return {
        "failed": 0,
        "answered_before_delete": n,
        "answered_after_gone": n,
        "summary": {"statuses": {"201": n}, "total": n, "expected": n, "resent": 0},
    }


@pytest.mark.parametrize("boom", [pytest.fail.Exception("Pod never gone"), AssertionError("x")])
def test_a_failure_after_the_delete_still_carries_the_logs_and_stays_first(
    monkeypatch: pytest.MonkeyPatch,
    cluster: Callable[[dict[str, dict[str, str | None]]], _Cluster],
    boom: BaseException,
) -> None:
    cluster({"waf": {"w1": ""}, "backend": {"b1": _at(141.0, "backend line", "[pod/b1/c] ")}})
    with pytest.raises(pytest.fail.Exception) as err:
        _wired(monkeypatch, boom)()
    message = str(err.value)
    assert message.startswith(str(boom))
    assert "victim line" in message
    assert "backend line" in message


def test_an_unexpected_exception_keeps_its_type_and_traceback_and_the_logs(
    monkeypatch: pytest.MonkeyPatch,
    cluster: Callable[[dict[str, dict[str, str | None]]], _Cluster],
) -> None:
    cluster({"waf": {"w1": ""}, "backend": {"b1": _at(141.0, "backend line", "[pod/b1/c] ")}})
    with pytest.raises(pytest.fail.Exception) as err:
        _wired(monkeypatch, RuntimeError("never ready"))()
    message = str(err.value)
    assert message.startswith("Traceback")
    assert "RuntimeError: never ready" in message
    assert "raise outcome" in message  # the failing line
    assert "victim line" in message
    assert "backend line" in message


def test_a_log_call_has_a_limit_and_a_timeout_is_an_unreadable_log(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    calls: list[tuple[list[str], float | None]] = []

    def run(cmd: list[str], timeout: float | None = None) -> subprocess.CompletedProcess[str]:
        calls.append((cmd, timeout))
        if "get" in cmd:
            names = ["w1", "w2"] if "component=waf" in cmd[cmd.index("-l") + 1] else []
            items = [{"metadata": {"name": n}} for n in names]
            return subprocess.CompletedProcess(cmd, 0, json.dumps({"items": items}), "")
        if "w1" in cmd:
            raise subprocess.TimeoutExpired(cmd, timeout or 0)
        return subprocess.CompletedProcess(cmd, 0, _at(141.0, "waf two line", "[pod/w2/c] "), "")

    monkeypatch.setattr(gs, "_run_both", run)
    text = gs._explain(KUBE, _evidence())
    assert "w1 log unreadable" in text
    assert "timed out" in text
    assert "waf two line" in text
    assert calls
    assert all(t == gs.LOG_TIMEOUT for _, t in calls)
    assert all(f"--request-timeout={gs.REQUEST_TIMEOUT}" in c for c, _ in calls)


def test_a_victim_part_that_raises_does_not_replace_the_failure(
    monkeypatch: pytest.MonkeyPatch,
    cluster: Callable[[dict[str, dict[str, str | None]]], _Cluster],
) -> None:
    cluster({"waf": {"w1": ""}, "backend": {"b1": _at(141.0, "backend line", "[pod/b1/c] ")}})

    def fake(*args: object) -> dict[str, Any]:
        cast("dict[str, Any]", args[-1]).update(_evidence(victim_log=123))  # not a log
        raise ORIGINAL

    monkeypatch.setattr(gs, "_delete_under_load", fake)
    with pytest.raises(pytest.fail.Exception) as err:
        gs.test_pod_deletion_under_load_fails_no_request(KUBE, {}, "backend", "waf")
    message = str(err.value)
    assert message.startswith("Pod never gone")
    assert "victim pod-a log unreadable" in message
    assert "backend line" in message


DISK_FULL = OSError("disk full")
ORIGINAL = pytest.fail.Exception("Pod never gone")


class _BrokenFollow:
    def text(self) -> str:
        raise DISK_FULL


def test_a_follower_that_raises_becomes_one_line_of_evidence() -> None:
    evidence: dict[str, Any] = {}
    gs._read_follow(cast("gs._Follow", _BrokenFollow()), evidence)
    assert evidence["victim_log"] == ""
    assert "disk full" in evidence["victim_log_error"]
    gs._read_follow(None, evidence)
    assert evidence["victim_log"] == ""


def test_a_skip_is_not_turned_into_a_failure(monkeypatch: pytest.MonkeyPatch) -> None:
    with pytest.raises(pytest.skip.Exception):
        _wired(monkeypatch, pytest.skip.Exception("no WAF"))()
