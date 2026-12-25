"""`scripts/tools.sh install crd-sources` repairs a partial or missing cache (network stubbed).

The cache is keyed by sha256: a present, matching file is kept, a missing one is fetched and
verified against the pinned sha256, and a mismatch is refused and never cached.
"""

from __future__ import annotations

import hashlib
import http.client
import http.server
import importlib.util
import io
import ssl
import sys
import threading
import time
import urllib.error
from pathlib import Path
from types import ModuleType

import pytest

ROOT = Path(__file__).resolve().parent.parent.parent


def _load(monkeypatch: pytest.MonkeyPatch, tmp: Path, rows: str) -> ModuleType:
    sources = tmp / "sources.tsv"
    sources.write_text(rows)
    monkeypatch.setenv("CRD_SOURCES", str(sources))
    monkeypatch.setenv("CRD_CACHE", str(tmp / "cache"))
    spec = importlib.util.spec_from_file_location(
        "kube_schemas", ROOT / "scripts/ci/kube_schemas.py"
    )
    assert spec
    assert spec.loader
    module = importlib.util.module_from_spec(spec)
    sys.modules["kube_schemas"] = module
    spec.loader.exec_module(module)
    return module


def _serve(
    monkeypatch: pytest.MonkeyPatch, module: ModuleType, files: dict[str, bytes]
) -> list[str]:
    seen: list[str] = []

    def urlopen(url: str, timeout: int) -> io.BytesIO:  # noqa: ARG001
        seen.append(url)
        return io.BytesIO(files[url])

    monkeypatch.setattr(module.urllib.request, "urlopen", urlopen)
    return seen


def test_only_the_missing_source_is_fetched_and_verified(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    a, b = b"crd a", b"crd b"
    sha_a, sha_b = hashlib.sha256(a).hexdigest(), hashlib.sha256(b).hexdigest()
    rows = (
        f"a\t1.0.0\thttps://github.com/o/a/releases/download/v1.0.0/a.yaml\t{sha_a}\tA\n"
        f"b\t1.0.0\thttps://github.com/o/b/releases/download/v1.0.0/b.yaml\t{sha_b}\tB\n"
    )
    module = _load(monkeypatch, tmp_path, rows)
    (tmp_path / "cache").mkdir()
    (tmp_path / "cache" / sha_a).write_bytes(a)  # the state of a cache that lost one file
    seen = _serve(
        monkeypatch, module, {"https://github.com/o/b/releases/download/v1.0.0/b.yaml": b}
    )
    assert module.fetch() == 0
    assert seen == ["https://github.com/o/b/releases/download/v1.0.0/b.yaml"]
    assert (tmp_path / "cache" / sha_b).read_bytes() == b
    assert module.fetch() == 0
    assert len(seen) == 1  # a complete cache fetches nothing


def test_a_fetched_source_that_does_not_match_its_pin_is_refused_and_not_cached(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    url = "https://github.com/o/a/releases/download/v1.0.0/a.yaml"
    module = _load(monkeypatch, tmp_path, f"a\t1.0.0\t{url}\t{'0' * 64}\tA\n")
    _serve(monkeypatch, module, {url: b"something else"})
    with pytest.raises(SystemExit):
        module.fetch()
    assert not (tmp_path / "cache" / ("0" * 64)).exists()


def test_tools_sh_runs_that_fetch_for_crd_sources() -> None:
    text = (ROOT / "scripts" / "tools.sh").read_text(encoding="utf-8")
    assert 'kube_schemas.py" crds fetch' in text


URL = "https://github.com/o/a/releases/download/v1.0.0/a.yaml"


class _Broken(io.BytesIO):
    def __init__(self, err: Exception | None = None) -> None:
        super().__init__()
        self.err = err or http.client.IncompleteRead(b"par", 10)

    def read(self, *_args: object) -> bytes:
        raise self.err


def _flaky(
    monkeypatch: pytest.MonkeyPatch, module: ModuleType, answers: list[object]
) -> tuple[list[int], list[float]]:
    """urlopen answers from the list (an exception is raised, the last one repeats); returns
    the call counter and the recorded sleeps. Nothing really sleeps."""
    calls: list[int] = []
    sleeps: list[float] = []

    def urlopen(url: str, timeout: int) -> io.BytesIO:  # noqa: ARG001
        calls.append(1)
        answer = answers[min(len(calls), len(answers)) - 1]
        if isinstance(answer, BaseException):
            raise answer
        assert isinstance(answer, io.BytesIO)
        return answer

    monkeypatch.setattr(module.urllib.request, "urlopen", urlopen)
    monkeypatch.setattr(time, "sleep", sleeps.append)
    return calls, sleeps


def _http(code: int) -> urllib.error.HTTPError:
    return urllib.error.HTTPError(URL, code, "x", http.client.HTTPMessage(), None)


def _one(monkeypatch: pytest.MonkeyPatch, tmp_path: Path, data: bytes) -> ModuleType:
    sha = hashlib.sha256(data).hexdigest()
    return _load(monkeypatch, tmp_path, f"a\t1.0.0\t{URL}\t{sha}\tA\n")


def test_a_refused_connection_is_tried_again_after_5_seconds(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    data = b"crd a"
    module = _one(monkeypatch, tmp_path, data)
    refused = urllib.error.URLError(ConnectionRefusedError(111, "refused"))
    calls, sleeps = _flaky(monkeypatch, module, [refused, io.BytesIO(data)])
    assert module.fetch() == 0
    assert (len(calls), sleeps) == (2, [5])


def test_a_dropped_answer_and_a_cut_body_are_tried_again_with_the_waits(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    data = b"crd a"
    module = _one(monkeypatch, tmp_path, data)
    dropped = http.client.RemoteDisconnected("Remote end closed connection without response")
    calls, sleeps = _flaky(monkeypatch, module, [dropped, _Broken(), io.BytesIO(data)])
    assert module.fetch() == 0
    assert (len(calls), sleeps) == (3, [5, 20])


def test_five_failures_end_in_one_line_without_a_traceback_and_leave_no_file(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Path, capsys: pytest.CaptureFixture[str]
) -> None:
    module = _one(monkeypatch, tmp_path, b"crd a")
    refused = urllib.error.URLError(ConnectionRefusedError(111, "refused"))
    calls, sleeps = _flaky(monkeypatch, module, [refused])
    with pytest.raises(SystemExit) as stop:
        module.fetch()
    assert stop.value.code == 1
    assert (len(calls), sleeps) == (5, [5, 20, 45, 60])
    err = capsys.readouterr().err.strip().splitlines()
    assert len(err) == 1
    assert URL in err[0]
    assert "5 attempts" in err[0]
    assert "refused" in err[0]
    assert list((tmp_path / "cache").iterdir()) == []


def test_a_503_is_tried_again(monkeypatch: pytest.MonkeyPatch, tmp_path: Path) -> None:
    data = b"crd a"
    module = _one(monkeypatch, tmp_path, data)
    calls, sleeps = _flaky(monkeypatch, module, [_http(503), io.BytesIO(data)])
    assert module.fetch() == 0
    assert (len(calls), sleeps) == (2, [5])


@pytest.mark.parametrize(
    "answer",
    [
        _http(429),
        TimeoutError("timed out"),
        http.client.BadStatusLine("junk"),
        _Broken(ssl.SSLError("bad record mac")),
    ],
    ids=["429", "timeout", "bad-status-line", "ssl-error-in-body"],
)
def test_other_network_failures_are_tried_again(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Path, answer: object
) -> None:
    data = b"crd a"
    module = _one(monkeypatch, tmp_path, data)
    calls, sleeps = _flaky(monkeypatch, module, [answer, io.BytesIO(data)])
    assert module.fetch() == 0
    assert (len(calls), sleeps) == (2, [5])


def test_a_reason_with_line_breaks_stays_one_line(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Path, capsys: pytest.CaptureFixture[str]
) -> None:
    module = _one(monkeypatch, tmp_path, b"crd a")
    _flaky(monkeypatch, module, [TimeoutError("a\nb")])
    with pytest.raises(SystemExit):
        module.fetch()
    assert len(capsys.readouterr().err.strip().splitlines()) == 1


def test_a_404_is_not_tried_again(monkeypatch: pytest.MonkeyPatch, tmp_path: Path) -> None:
    module = _one(monkeypatch, tmp_path, b"crd a")
    calls, sleeps = _flaky(monkeypatch, module, [_http(404)])
    with pytest.raises(SystemExit):
        module.fetch()
    assert (len(calls), sleeps) == (1, [])


def test_a_wrong_checksum_is_not_tried_again(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    module = _one(monkeypatch, tmp_path, b"crd a")
    calls, sleeps = _flaky(monkeypatch, module, [io.BytesIO(b"other")])
    with pytest.raises(SystemExit):
        module.fetch()
    assert (len(calls), sleeps) == (1, [])


def test_a_redirect_to_plain_http_is_refused(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Path, capsys: pytest.CaptureFixture[str]
) -> None:
    class _Redirect(http.server.BaseHTTPRequestHandler):
        def do_GET(self) -> None:
            if self.path == "/two":
                self.send_response(200)
                self.end_headers()
                self.wfile.write(b"crd a")
            else:
                self.send_response(302)
                self.send_header("Location", f"http://{self.headers['Host']}/two")
                self.end_headers()

        def log_message(self, *_args: object) -> None:
            return

    server = http.server.HTTPServer(("127.0.0.1", 0), _Redirect)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        module = _one(monkeypatch, tmp_path, b"crd a")
        with pytest.raises(SystemExit) as stop:
            module.download("a", f"http://127.0.0.1:{server.server_port}/one")
    finally:
        server.shutdown()
        server.server_close()
    assert stop.value.code == 1
    err = capsys.readouterr().err.strip().splitlines()
    assert len(err) == 1
    assert "non-https" in err[0]
