"""The graceful-shutdown check's load client and failure report, with no cluster: the real client
script runs against a small server on 127.0.0.1 that resets connections on cue, and the
assertions and the log report run over stub runs and a stub kubectl."""

from __future__ import annotations

import json
import socket
import subprocess
import sys
import threading
from collections.abc import Callable, Iterator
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
    reset (read the request, then RST), partial (RST after half a header), 503 or hang."""

    def __init__(self, plan: Plan) -> None:
        self.plan = plan
        self.sock = socket.socket()
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen(64)
        self.port = self.sock.getsockname()[1]
        self.count = 0
        threading.Thread(target=self._accept, daemon=True).start()

    def _accept(self) -> None:
        while True:
            try:
                conn, _ = self.sock.accept()
            except OSError:
                return
            idx, self.count = self.count, self.count + 1
            threading.Thread(target=self._serve, args=(conn, idx), daemon=True).start()

    def _serve(self, conn: socket.socket, idx: int) -> None:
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
                method = lines[0].split()[0]
                action = self.plan(method, n, idx)
                n += 1
                if action == "hang":
                    conn.recv(1)
                    return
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


def _load(server: _Server, *, write_rate: float = 0, timeout: float = 5) -> dict[str, Any]:
    env = {
        "TARGET": f"http://127.0.0.1:{server.port}/api/items",
        "RATE": "20",
        "DURATION": "1",
        "TIMEOUT": str(timeout),
        "CLIENTS": "1",
        "WRITE_RATE": str(write_rate),
        "WRITERS": "1",
        "WRITE_PATH": "/api/items",
        "WRITE_PREFIX": "t",
    }
    done = subprocess.run(
        [sys.executable, "-I", "-c", gs.LOAD],
        env=env,
        capture_output=True,
        text=True,
        timeout=60,
        check=False,
    )
    assert done.returncode == 0, done.stderr
    return json.loads(done.stdout.strip().splitlines()[-1])  # type: ignore[no-any-return]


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


# --- the assertions -------------------------------------------------------------------------


def _run(**over: object) -> dict[str, Any]:
    n = int(gs.RATE * gs.DURATION)
    summary = {
        "total": n,
        "statuses": {"200": n},
        "first": 100.0,
        "last": 200.0,
        "resent": 0,
        "resends": [],
        "connection_errors": 0,
        "timeouts": 0,
    }
    run: dict[str, Any] = {
        "target": "http://svc/api",
        "via": "service",
        "victim": "pod-a",
        "deleted": 110.0,
        "gone": 150.0,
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


def _resending(*times: float) -> dict[str, Any]:
    run = _run()
    run["summary"]["resent"] = len(times)
    run["summary"]["resends"] = [{"at": t, "name": "x", "error": "e"} for t in times]
    return run


def test_a_clean_run_and_a_resend_after_the_delete_pass() -> None:
    gs._assert_run(_run(), "service")
    gs._assert_run(_resending(155.0), "service")


def test_more_resends_than_clients_fail() -> None:
    run = _resending(*[151.0 + i for i in range(gs.CLIENTS + 1)])
    with pytest.raises(AssertionError, match="more than the"):
        gs._assert_run(run, "service")


def test_a_resend_before_the_delete_fails() -> None:
    with pytest.raises(AssertionError, match="before the delete"):
        gs._assert_run(_resending(109.0), "service")


def test_a_resent_write_fails() -> None:
    writes = {"summary": {"resent": 1}}
    with pytest.raises(AssertionError, match="write was resent"):
        gs._assert_run(_run(writes=writes), "service")


# --- the failure report ---------------------------------------------------------------------


class _StubKube:
    def __init__(self, logs: dict[str, str | Exception]) -> None:
        self.base = ["kubectl"]
        self.logs = logs
        self.calls: list[tuple[str, ...]] = []

    def __call__(self, *args: str, **_k: object) -> str:
        self.calls.append(args)
        selector = args[args.index("-l") + 1]
        got = self.logs[selector.split(",")[0].split("=")[1]]
        if isinstance(got, Exception):
            raise got
        return got


def _lines(count: int, second: int, tag: str) -> str:
    return "\n".join(
        f"[pod/{tag}/c] 1970-01-01T00:02:{second:02d}Z {tag} line {i}" for i in range(count)
    )


def test_a_failing_run_explains_itself_with_the_three_logs() -> None:
    kube = _StubKube(
        {
            "waf": _lines(300, 20, "waf")  # 00:02:20 = 140 s: in the window (110..160)
            + "\n[pod/waf/c] 1970-01-01T00:05:00Z waf too late\nAuthorization: Bearer abc",
            "backend": _lines(3, 21, "backend"),
        }
    )
    victim = "1970-01-01T00:01:40Z victim early\nSECRET_KEY=hunter2\n"
    run = _run(via="waf", failed=1)
    text = gs._explain(cast("Kube", kube), run, victim)
    assert "victim pod-a log" in text
    assert "victim early" in text
    assert "waf Pods' log" in text
    assert "backend Pods' log" in text
    assert "waf line 299" in text
    assert "waf line 99" not in text  # only the last 200 lines
    assert "too late" not in text  # after gone + 10 s
    assert "hunter2" not in text
    assert "abc" not in text
    assert text.count("line withheld") == WITHHELD


def test_an_unreadable_log_is_reported_and_the_rest_still_prints() -> None:
    kube = _StubKube({"waf": RuntimeError("boom"), "backend": _lines(1, 21, "backend")})
    text = gs._explain(cast("Kube", kube), _run(via="waf"), "")
    assert "waf Pods' log unreadable" in text
    assert "backend line 0" in text


def test_the_test_adds_the_logs_to_a_failure_and_only_to_a_failure(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    kube = _StubKube({"backend": _lines(1, 21, "backend")})

    def failing(*_a: object) -> dict[str, Any]:
        return {**_run(failed=1), "victim_log": "1970-01-01T00:01:40Z victim line"}

    monkeypatch.setattr(gs, "_delete_under_load", failing)
    with pytest.raises(pytest.fail.Exception) as err:
        gs.test_pod_deletion_under_load_fails_no_request(
            cast("Kube", kube), {}, "backend", "service"
        )
    assert "failed requests" in str(err.value)
    assert "victim line" in str(err.value)
    assert "backend line 0" in str(err.value)

    kube.calls.clear()
    monkeypatch.setattr(gs, "_delete_under_load", lambda *_a: {**_run(), "victim_log": ""})
    gs.test_pod_deletion_under_load_fails_no_request(cast("Kube", kube), {}, "backend", "service")
    assert kube.calls == []
