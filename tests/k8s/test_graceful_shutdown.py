# your-service-name — adaptable service template (see wiki/getting-started.md)
"""
Graceful shutdown on the kind cluster fst: delete a backend or frontend Pod under steady load and
no request fails (wiki/infrastructure.md, Workloads: rollout, resources and shutdown).

One thing is resent: a GET that was reset on a keep-alive connection that had answered before, with
no byte of its answer read, is sent again once on a new connection and counted, with the time from
its write to the reset. On SIGTERM the server closes its idle keep-alive connections, and a request
written at that instant is reset (the client's check for a clean close cannot see a close that
comes between the check and the write); the WAF resends safe methods for the same reason
(wiki/security.md, the Envoy paragraph on response flag ``UC``). The test asserts at most
MAX_RESENDS resends in a run, each between the delete plus the victim's preStop seconds minus 1 s
and the moment the Pod was gone plus 1 s, and none through the WAF (its Pod is not deleted) or for
a write, so a server that resets connections during normal load still fails. What it cannot tell
apart: a server that drops a request it is handling at that same moment. A failing run's message
adds the victim Pod's, the WAF's and the backend's logs around the delete.

Run with ``make kind-shutdown-test`` after ``make kind-up kind-deploy``; ``make test`` never
collects it (tests/conftest.py ignores tests/k8s). It talks to fst only, through
.local/kind/kubeconfig, and refuses any other context. The load generator is a Pod built from the
release's own ``helm test`` Job (its image, the backend's Python, its restricted securityContext
and labels) and sends its requests over keep-alive connections to the tier's Service (or the WAF's),
not a port-forward; the release's two
test NetworkPolicies (``helm get hooks``) admit it for the test's duration, as they admit the test
Job during ``helm test``.
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import tempfile
import time
import traceback
import uuid
from collections.abc import Callable, Iterator
from datetime import UTC, datetime
from typing import Any
from urllib.parse import urlsplit, urlunsplit

import pytest
import yaml

from tests.k8s._kube import (
    CONTEXT,
    KUBECONFIG,
    NAMES,
    NAMESPACE,
    NODE,
    RELEASE,
    Kube,
    _run,
    _run_both,
    _tool,
    upgraded,
)

RATE = float(os.environ.get("SHUTDOWN_TEST_RATE", "20"))  # requests per second
DURATION = float(os.environ.get("SHUTDOWN_TEST_DURATION", "40"))  # seconds
LEAD = 5.0  # seconds of load before the delete
TIMEOUT = 5.0  # seconds per request
CLIENTS = 8  # concurrent keep-alive connections
REPLICAS = 2  # ready Pods of the tier during the test
WRITE_RATE = float(os.environ.get("SHUTDOWN_TEST_WRITE_RATE", "5"))  # POSTs per second, WAF case
WRITERS = 2  # concurrent keep-alive connections of the writes
# The backend's limit for the module's run only (a helm upgrade, rolled back after): one client
# sends the whole load, so the release's default (100/minute) would answer most of it with 429.
RATE_LIMIT = os.environ.get("SHUTDOWN_TEST_RATE_LIMIT", "100000/minute")
# GETs the client may resend in a whole run. The race was seen about once in a hundred runs, always
# as one request, so two is generous; a server that resets connections during normal load would
# lose far more and fail.
MAX_RESENDS = 2
LOG_LINES = 200  # the lines of each log part in a failure message, centred on the failure
REQUEST_TIMEOUT = "20s"  # kubectl's limit on a log or list request in the failure report
# The load Pod's own log is one JSON line (and a traceback at worst), so this cannot cut a log a
# passing run needs.
LOAD_LOG_LIMIT = "--request-timeout=20s"
LOG_TIMEOUT = 60.0  # seconds a kubectl call of the report may take in all
LOG_AFTER = 10.0  # seconds of the WAF's and the backend's logs after the Pod is gone

# The load generator, standard library only. CLIENTS threads, each holding one HTTP/1.1 keep-alive
# connection to the target (as a proxy's or a client's pool does) and sending its share of RATE.
# A connection the server closed cleanly (Connection: close, or a FIN seen before the next request)
# is replaced and is not a failure. A GET reset on a reused connection before one byte of its answer
# is sent again once, on a new connection, and counted ("resent", with the time from its write to
# the reset); at most MAX_RESENDS in the run, and none when RESEND is 0. Any other error on a
# request is a failure: on a new connection, a second one, a timeout, a 5xx, a reset after part of
# the answer, and every POST error. What this cannot tell apart from the shutdown race: a server
# that drops a request it is handling at that same moment (the test bounds the resends in time).
# With WRITE_RATE above 0, WRITERS more threads do the same with POSTs of a new item each
# (a unique name), counted apart; after the load, each failed write's name is looked up, so the
# summary says whether the backend stored it anyway. Then one JSON summary line.
LOAD = r"""
import http.client, io, json, os, re, select, socket, threading, time, urllib.parse

url = urllib.parse.urlsplit(os.environ["TARGET"])
rate, duration = float(os.environ["RATE"]), float(os.environ["DURATION"])
timeout, clients = float(os.environ["TIMEOUT"]), int(os.environ["CLIENTS"])
write_rate, writers = float(os.environ["WRITE_RATE"]), int(os.environ["WRITERS"])
path = url.path + (f"?{url.query}" if url.query else "")
paths = [path]
if os.environ.get("ASSET") == "1":
    # A hashed asset the page names, so the load covers files as well as the page.
    first = http.client.HTTPConnection(url.hostname, url.port, timeout=timeout)
    first.request("GET", path)
    found = re.search(r'"(/_astro/[^"]+\.(?:css|js))"', first.getresponse().read().decode())
    first.close()
    assert found, "the page names no hashed asset"
    paths.append(found[1])
items, prefix = os.environ["WRITE_PATH"], os.environ["WRITE_PREFIX"]
lock = threading.Lock()
RESETS = (ConnectionResetError, BrokenPipeError, http.client.RemoteDisconnected)
budget = [int(os.environ["MAX_RESENDS"])]  # resends left in the run

class Counted(io.RawIOBase):
    # The bytes of answer read on a connection, so a reset after some of one is told from a reset
    # before any. It wraps sock.makefile("rb", buffering=0), which holds the socket's reference:
    # HTTPConnection.close() on a "Connection: close" answer then leaves the body readable.
    def __init__(self, raw, conn):
        super().__init__()
        self.raw, self.conn = raw, conn

    def readable(self):
        return True

    def readinto(self, b):
        n = self.raw.readinto(b)
        self.conn.read += n or 0
        return n

    def fileno(self):
        return self.raw.fileno()

    def close(self):
        self.raw.close()
        super().close()

class Conn(http.client.HTTPConnection):
    answered = 0  # requests answered on this connection
    read = 0  # bytes of answers read on it

    def connect(self):
        super().connect()
        sock, conn = self.sock, self

        class Tapped:
            def makefile(self, *a, **k):
                return io.BufferedReader(Counted(sock.makefile("rb", buffering=0), conn))
            def __getattr__(self, name):
                return getattr(sock, name)
        self.sock = Tapped()

def stats(rate):
    counts = {"connection_errors": 0, "timeouts": 0, "connections": 0, "clean_closes": 0,
              "resent": 0}
    return {"statuses": {}, "starts": [], "answered": [], "failures": [], "resends": [],
            "expected": int(rate * duration), "counts": counts}

reads, writes = stats(rate), stats(write_rate)

def record(st, start, key, err=None, name=None):
    with lock:
        if key in st["counts"]:
            st["counts"][key] += 1
        if err is not None:
            st["failures"].append({"at": round(start, 3), "kind": key, "error": err, "name": name})
        elif key not in st["counts"]:
            st["starts"].append(start)
            st["statuses"][key] = st["statuses"].get(key, 0) + 1
            if not key.startswith("5"):
                st["answered"].append(round(start, 2))

def closed_by_server(st, conn):
    # A FIN (or an RST) already received on an idle connection: what a pool checks before reuse.
    if conn.sock is None:
        return True
    if not select.select([conn.sock], [], [], 0)[0]:
        return False
    try:
        return conn.sock.recv(1, socket.MSG_PEEK) == b""
    except OSError as e:
        record(st, time.time(), "connection_errors", f"idle connection: {e!r}")
        return True

def client(st, c, n, every, t0, request, resend):
    conn = None
    for k in range(c, st["expected"], n):
        time.sleep(max(0.0, t0 + k / every - time.time()))
        if conn is not None and closed_by_server(st, conn):
            conn.close()
            conn = None
            record(st, time.time(), "clean_closes")
        start, name, again = time.time(), f"{prefix}-{k}", False
        while True:
            if conn is None:
                conn = Conn(url.hostname, url.port, timeout=timeout)
                record(st, time.time(), "connections")
            reused, seen, sent = conn.answered > 0, conn.read, time.time()
            try:
                request(conn, name)
                r = conn.getresponse()
                body = r.read()
                conn.answered += 1
                record(st, start, str(r.status))
                if r.status >= 500:
                    with lock:
                        st["failures"].append({"at": round(start, 3), "kind": str(r.status),
                                               "error": body[:200].decode(errors="replace"),
                                               "name": name})
                if r.will_close:
                    conn.close()
                    conn = None
                    record(st, start, "clean_closes")
                break
            except TimeoutError as e:
                key, err, resettable = "timeouts", repr(e), False
            except (OSError, http.client.HTTPException) as e:
                key, err = "connection_errors", repr(e)
                resettable = isinstance(e, RESETS)
            # The one resend (wiki/security.md, the WAF's upstream): a GET, on a connection that
            # had answered before, reset before one byte of the answer. All else is a failure.
            if resend and not again and reused and resettable and conn.read == seen:
                now = time.time()
                with lock:
                    allowed = budget[0] > 0
                    if allowed:
                        budget[0] -= 1
                        st["counts"]["resent"] += 1
                        st["resends"].append({"at": round(now, 3), "name": name, "error": err,
                                              "ms": round((now - sent) * 1000)})
                if allowed:
                    again = True
                    conn.close()
                    conn = None
                    continue
            if again:
                err += " (after a resend)"
            with lock:
                st["starts"].append(start)
            record(st, start, key, err, name)
            conn.close()
            conn = None
            break

def get(conn, name):
    # Each client alternates between the paths.
    conn.request("GET", paths[int(name.rsplit("-", 1)[1]) // clients % len(paths)])

def post(conn, name):
    conn.request("POST", items, json.dumps({"name": name}), {"Content-Type": "application/json"})

def stored(name):
    conn = http.client.HTTPConnection(url.hostname, url.port, timeout=timeout)
    conn.request("GET", f"{items}?search={urllib.parse.quote(name)}")
    r = conn.getresponse()
    found = r.status == 200 and any(i["name"] == name for i in json.loads(r.read())["items"])
    conn.close()
    return found

t0 = time.time()
threads = [threading.Thread(target=client,
                           args=(reads, c, clients, rate, t0, get, os.environ["RESEND"] == "1"))
           for c in range(clients)]
if write_rate:
    threads += [threading.Thread(target=client,
                                 args=(writes, c, writers, write_rate, t0, post, False))
                for c in range(writers)]
for t in threads:
    t.start()
for t in threads:
    t.join()
for f in writes["failures"]:
    f["stored"] = stored(f["name"]) if f["name"] else None

def summary(st):
    return {"expected": st["expected"], "total": len(st["starts"]), "statuses": st["statuses"],
            **st["counts"], "first": min(st["starts"], default=None),
            "last": max(st["starts"], default=None), "answered": st["answered"],
            "resends": sorted(st["resends"], key=lambda f: f["at"])[:20],
            "failures": sorted(st["failures"], key=lambda f: f["at"])[:20]}

print(json.dumps({**summary(reads), "paths": paths,
                  "writes": summary(writes) if write_rate else None}), flush=True)
"""


@pytest.fixture(scope="module")
def kube() -> Kube:
    assert KUBECONFIG.is_file(), f"no {KUBECONFIG}: run make kind-up kind-deploy first"
    return Kube()


@pytest.fixture(scope="module")
def raised_limit(kube: Kube) -> Iterator[None]:  # noqa: ARG001 - its context guard runs first
    """RATE_LIMIT_DEFAULT raised for the module, then the release rolled back (_kube.upgraded)."""
    with upgraded("--set-string", f"config.RATE_LIMIT_DEFAULT={RATE_LIMIT}"):
        yield


@pytest.fixture(scope="module")
def test_job(kube: Kube) -> Iterator[dict[str, Any]]:
    """The release's helm test Job; its two NetworkPolicies are applied for the module."""
    helm = [_tool("helm"), "--kubeconfig", str(KUBECONFIG), "--kube-context", CONTEXT]
    hooks = _run([*helm, "get", "hooks", RELEASE, "-n", NAMESPACE])
    docs = [d for d in yaml.safe_load_all(hooks) if d]
    job = next(d for d in docs if d["kind"] == "Job" and d["metadata"]["name"] == f"{NAMES}-test")
    policies = [d for d in docs if d["kind"] == "NetworkPolicy"]
    names = sorted(p["metadata"]["name"] for p in policies)
    assert names == [f"{NAMES}-test-egress", f"{NAMES}-test-ingress"], names
    manifest = json.dumps({"apiVersion": "v1", "kind": "List", "items": policies})
    try:
        kube("apply", "-f", "-", stdin=manifest)
        yield job
    finally:
        kube("delete", "-f", "-", "--ignore-not-found", stdin=manifest, check=False)


def _target(job: dict[str, Any], tier: str, via: str) -> str:
    """A URL helm test checks: the backend's API route or the frontend's page, by Service; via the
    WAF, the API route on the WAF's Service (its upstream pool holds connections to the backend)."""
    env = {e["name"]: e["value"] for e in job["spec"]["template"]["spec"]["containers"][0]["env"]}
    checks: dict[str, str] = dict(pair.split("=", 1) for pair in env["CHECK_200"].split())
    if via == "service":
        return checks["api-route" if tier == "backend" else "frontend"]
    if "waf-benign" not in checks:
        pytest.skip("the release has no WAF (kind-deploy turns it on in its last upgrade)")
    waf, api = urlsplit(checks["waf-benign"]), urlsplit(checks["api-route"])
    return urlunsplit((waf.scheme, waf.netloc, api.path, api.query, ""))


def _ready_pods(kube: Kube, tier: str) -> list[str]:
    selector = f"app.kubernetes.io/component={tier},app.kubernetes.io/instance={RELEASE}"
    return [
        p["metadata"]["name"]
        for p in kube.get("pods", "-l", selector).get("items", [])
        if not p["metadata"].get("deletionTimestamp")
        and any(
            c["type"] == "Ready" and c["status"] == "True"
            for c in p.get("status", {}).get("conditions") or []
        )
    ]


def _wait(what: str, cond: Callable[[], bool], timeout: float) -> float:
    end = time.time() + timeout
    while time.time() < end:
        if cond():
            return time.time()
        time.sleep(0.25)
    pytest.fail(f"timed out after {timeout:.0f}s waiting for {what}")


@pytest.fixture
def two_ready(kube: Kube, tier: str) -> Iterator[None]:
    """At least two ready Pods of the tier; the replica count and the HPA floor restored after."""
    name = f"{RELEASE}-{tier}"
    replicas = kube.get("deployment", name)["spec"]["replicas"]
    floor = kube.get("hpa", name).get("spec", {}).get("minReplicas")
    try:
        if floor is not None and floor < REPLICAS:
            kube(
                "patch",
                "hpa",
                name,
                "--type=merge",
                "-p",
                f'{{"spec":{{"minReplicas":{REPLICAS}}}}}',
            )
        if replicas < REPLICAS:
            kube("scale", "deployment", name, f"--replicas={REPLICAS}")
        _wait(
            f"{REPLICAS} ready {tier} Pods", lambda: len(_ready_pods(kube, tier)) >= REPLICAS, 300
        )
        yield
    finally:
        if floor is not None and floor < REPLICAS:
            patch = json.dumps({"spec": {"minReplicas": floor}})
            kube("patch", "hpa", name, "--type=merge", "-p", patch, check=False)
        kube("scale", "deployment", name, f"--replicas={replicas}", check=False)
        kube("rollout", "status", "deployment", name, "--timeout=300s", check=False)


def _load_pod(  # noqa: PLR0913
    job: dict[str, Any], target: str, name: str, write_rate: float, via: str, *, asset: bool = False
) -> dict[str, Any]:
    """The helm test Job's Pod template, renamed, running the load generator instead."""
    template = job["spec"]["template"]
    container = template["spec"]["containers"][0]
    env = {"TARGET": target, "RATE": RATE, "DURATION": DURATION, "TIMEOUT": TIMEOUT}
    env |= {"CLIENTS": CLIENTS, "WRITE_RATE": write_rate, "WRITERS": WRITERS, "WRITE_PREFIX": name}
    env["WRITE_PATH"] = urlsplit(target).path  # the API route, tests.apiPath: the items collection
    # Through the WAF no Pod of its own is deleted, so its connections have no reason to reset.
    env |= {"RESEND": "0" if via == "waf" else "1", "MAX_RESENDS": MAX_RESENDS}
    env["ASSET"] = "1" if asset else "0"
    load = {
        **container,
        "name": "load",
        "command": [container["command"][0], "-I", "-c", LOAD],
        "env": [{"name": k, "value": str(v)} for k, v in env.items()],
    }
    return {
        "apiVersion": "v1",
        "kind": "Pod",
        "metadata": {
            "name": name,
            "namespace": NAMESPACE,
            "labels": template["metadata"]["labels"],
        },
        "spec": {**template["spec"], "restartPolicy": "Never", "containers": [load]},
    }


TARGETS = [("backend", "service"), ("frontend", "service"), ("backend", "waf")]

# Each tier's interpreter (the images are distroless) prints the Pod's TCP tables.
READ_TCP = {
    "backend": [
        "/app/.venv/bin/python",
        "-c",
        "import glob\nfor f in glob.glob('/proc/net/tcp*'): print(open(f).read())",
    ],
    "frontend": [
        "/nodejs/bin/node",
        "-e",
        (
            "for (const f of ['tcp', 'tcp6']) try { process.stdout.write("
            "require('fs').readFileSync('/proc/net/' + f, 'utf8')) } catch {}"
        ),
    ],
}


KIND_LABEL = "app.kubernetes.io/frontend-kind"


def _static(obj: dict[str, Any]) -> bool:
    """Whether a frontend Pod, or a Deployment's Pod template, is the static site's."""
    return bool(obj.get("metadata", {}).get("labels", {}).get(KIND_LABEL) == "astro")


def _node_tcp(pod: dict[str, Any]) -> str:
    """The Pod's TCP tables, read on its kind node: the static server's image has nothing that
    could print them."""
    status = pod["status"]["containerStatuses"][0]
    docker = [_tool("docker"), "exec", NODE]
    inspect = [*docker, "crictl", "inspect", "-o", "go-template", "--template", "{{.info.pid}}"]
    pid = int(_run([*inspect, status["containerID"].removeprefix("containerd://")]))
    return _run([*docker, "cat", f"/proc/{pid}/net/tcp", f"/proc/{pid}/net/tcp6"])


def _load_connections(kube: Kube, tier: str, pod: str, sources: list[str]) -> int:
    """Established connections to the Pod's http port from the load's sources (the load Pod, or
    the WAF Pods). A client connects only to send a request, so one means the Pod served load."""
    obj = kube.get("pod", pod)
    spec = obj["spec"]["containers"][0]
    port = next(p["containerPort"] for p in spec["ports"] if p["name"] == "http")
    # /proc/net/tcp{,6}: hex addresses, an IPv4 one little-endian (also the tail of a mapped IPv6).
    peers = {"".join(f"{int(b):02X}" for b in reversed(ip.split("."))) for ip in sources}
    count = 0
    if tier == "frontend" and _static(obj):
        tables = _node_tcp(obj)
    else:
        tables = kube("exec", pod, "-c", spec["name"], "--", *READ_TCP[tier])
    for line in tables.splitlines():
        fields = line.split()
        if fields[3:4] != ["01"]:  # 01: ESTABLISHED
            continue
        local, remote = fields[1].split(":"), fields[2].split(":")
        count += int(local[1], 16) == port and remote[0][-8:] in peers
    return count


def _victim(kube: Kube, tier: str, via: str, load: str) -> tuple[str, bool]:
    """A ready Pod that served load: the first, else the other one; neither is inconclusive."""
    if via == "waf":
        waf = kube.get(
            "pods", "-l", f"app.kubernetes.io/component=waf,app.kubernetes.io/instance={RELEASE}"
        )
        sources = [p["status"]["podIP"] for p in waf["items"]]
    else:
        sources = [kube.get("pod", load)["status"]["podIP"]]
    pods = _ready_pods(kube, tier)
    for pod in pods:
        if _load_connections(kube, tier, pod, sources):
            return pod, pod == pods[0]
    pytest.fail(f"inconclusive: no ready {tier} Pod ({pods}) has a connection from {sources}")


def _counted(summary: dict[str, Any], deleted: float, gone: float) -> dict[str, Any]:
    """The answers of one kind of request (reads or writes) around the delete, and its failures."""
    answered = summary.pop("answered")
    statuses = summary["statuses"]
    return {
        # Every answer below 500, 429 included: the Pod answered it on that connection.
        "answered": len(answered),
        "answered_before_delete": sum(t < deleted for t in answered),
        "answered_after_gone": sum(t > gone for t in answered),
        "share_429": round(statuses.get("429", 0) / max(1, sum(statuses.values())), 3),
        "failed": summary["connection_errors"]
        + summary["timeouts"]
        + sum(n for code, n in statuses.items() if code.startswith("5")),
        "summary": summary,
    }


# A log line that may carry a Secret, an environment dump, a credential in a URL or a request
# header is not printed. It is matched without the "[pod/x/c] " prefix and the timestamp.
_SENSITIVE = (
    re.compile(
        r"authorization|cookie|passw|secret|token|api[-_]?key|credential|bearer|private key",
        re.IGNORECASE,
    ),
    re.compile(r"://[^/\s:@]+:[^/\s@]*@"),  # user:password@host
    re.compile(r"^\s*(?:export\s+)?[A-Z][A-Z0-9_]*="),  # an environment line: NAME=value
    # A request header: a hyphenated name (X-Request-Id, User-Agent) or a common single word.
    re.compile(r"^\s*\"?[A-Za-z][A-Za-z0-9]*(?:-[A-Za-z0-9]+)+\"?\s*:"),
    re.compile(
        r"^\s*\"?(?:host|accept|origin|referer|forwarded|via|connection|upgrade|expect|range|from)"
        r"\"?\s*:",
        re.IGNORECASE,
    ),
)
_STAMP = re.compile(r"^(?:\[[^\]]*\] )?(?:(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)(\.\d+)?Z )?")


def _tail(text: str, start: float, end: float, centre: float) -> str:
    """LOG_LINES lines of a timestamped log, sorted by time and within [start, end] (epoch
    seconds), centred on the first line at or after ``centre``; a line without a timestamp takes
    the one before it, and a sensitive-looking line is withheld."""
    rows: list[tuple[float, str]] = []
    last = 0.0
    for line in text.splitlines():
        m = _STAMP.match(line)
        assert m  # every group is optional
        if m[1]:
            when = datetime.strptime(m[1], "%Y-%m-%dT%H:%M:%S").replace(tzinfo=UTC).timestamp()
            last = when + float(m[2] or 0)
        if not start - 1 <= last <= end:
            continue
        body = line[m.end() :]
        withheld = any(rx.search(body) for rx in _SENSITIVE)
        rows.append((last, "[line withheld: may hold a secret or a header]" if withheld else line))
    rows.sort(key=lambda r: r[0])
    first = next((i for i, r in enumerate(rows) if r[0] >= centre - 1e-3), len(rows))
    low = max(0, min(first - LOG_LINES // 2, len(rows) - LOG_LINES))
    return "\n".join(line for _, line in rows[low : low + LOG_LINES])


def _kubectl(cmd: list[str]) -> subprocess.CompletedProcess[str]:
    """One kubectl call of the failure report, with a limit; a timeout is a failed call."""
    cmd = [*cmd, f"--request-timeout={REQUEST_TIMEOUT}"]
    try:
        return _run_both(cmd, timeout=LOG_TIMEOUT)
    except subprocess.TimeoutExpired:
        return subprocess.CompletedProcess(cmd, 124, "", f"timed out after {LOG_TIMEOUT:.0f}s")


def _unreadable(done: subprocess.CompletedProcess[str]) -> str:
    return f"({done.returncode}) {done.stderr.strip()[:300]}"


def _explain(kube: Kube, ev: dict[str, Any]) -> str:
    """What explains a failed run: the victim's log, the WAF's (through the WAF) and the backend's
    lines from the delete to LOG_AFTER seconds after the Pod was gone, LOG_LINES of each, centred
    on the first failure or resend (else on the delete plus the preStop). A log that cannot be
    read is said so, with its status; this never raises, so it never replaces the failure."""
    if "deleted" not in ev:
        return "no Pod was deleted before the failure: there are no logs to explain it"
    start, centre = ev["deleted"], ev["deleted"] + ev.get("prestop", 0)
    end = (ev.get("gone") or time.time()) + LOG_AFTER
    summaries = [
        ev.get("run", {}).get("summary"),
        (ev.get("run", {}).get("writes") or {}).get("summary"),
    ]
    marks = [x["at"] for sm in summaries if sm for k in ("failures", "resends") for x in sm[k]]
    centre = min(marks, default=centre)
    head = f"victim {ev.get('victim')} log, from before the delete until it was gone"
    try:
        parts = [f"{head}:\n" + _tail(ev.get("victim_log", ""), 0, float("inf"), centre)]
    except Exception as e:  # noqa: BLE001 - the original failure must still be reported
        parts = [f"victim {ev.get('victim')} log unreadable: {e!r}"]
    if ev.get("victim_log_error"):
        parts.append(f"the victim's log follower failed: {ev['victim_log_error']}")
    since = datetime.fromtimestamp(start, UTC).strftime("%Y-%m-%dT%H:%M:%SZ")
    for tier in [*(["waf"] if ev["via"] == "waf" else []), "backend"]:
        title = f"{tier} Pods' log, from the delete to {LOG_AFTER:.0f}s after the Pod was gone"
        selector = f"app.kubernetes.io/component={tier},app.kubernetes.io/instance={RELEASE}"
        try:
            # One call per Pod: one unreadable container must not hide the others (kubectl's
            # --ignore-errors only applies when following).
            listed = _kubectl([*kube.base, "get", "pods", "-l", selector, "-o", "json"])
            if listed.returncode:
                parts.append(f"{tier} Pods' log unreadable: pod list {_unreadable(listed)}")
                continue
            texts, notes = [], []
            for item in json.loads(listed.stdout).get("items", []):
                name = item["metadata"]["name"]
                cmd = ["logs", name, "--all-containers", "--prefix", "--timestamps"]
                done = _kubectl([*kube.base, *cmd, f"--since-time={since}"])
                if done.returncode:
                    notes.append(f"{name} log unreadable {_unreadable(done)}")
                else:
                    texts.append(done.stdout)
            parts.append(
                "\n".join([f"{title}:", _tail("\n".join(texts), start, end, centre), *notes])
            )
        except Exception as e:  # noqa: BLE001 - the original failure must still be reported
            parts.append(f"{tier} Pods' log unreadable: {e!r}")
    return "\n\n".join(parts)


class _Follow:
    """``kubectl logs -f`` of one Pod into a temp file, started before the delete: the log of a
    Pod that is gone cannot be read afterwards."""

    def __init__(self, kube: Kube, pod: str) -> None:
        self.file = tempfile.TemporaryFile()  # noqa: SIM115 - closed in text()
        cmd = [*kube.base, "logs", "-f", "--all-containers", "--timestamps", pod]
        self.proc = subprocess.Popen(cmd, stdout=self.file, stderr=subprocess.STDOUT)

    def text(self) -> str:
        try:
            self.proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait()
        self.file.seek(0)
        text = self.file.read().decode(errors="replace")
        self.file.close()
        return text


def _read_follow(follow: _Follow | None, evidence: dict[str, Any]) -> None:
    """The victim's followed log into the evidence; an error here is one line, not a new failure."""
    evidence["victim_log"] = ""
    try:
        if follow:
            evidence["victim_log"] = follow.text()
    except Exception as e:  # noqa: BLE001 - the original failure must still be reported
        evidence["victim_log_error"] = repr(e)


def _prestop_seconds(pod: dict[str, Any]) -> int:
    """The longest preStop sleep of the Pod's containers; 0 when it has none."""
    containers = pod.get("spec", {}).get("containers", [])
    sleeps = [c.get("lifecycle", {}).get("preStop", {}).get("sleep", {}) for c in containers]
    return max((int(x.get("seconds", 0)) for x in sleeps), default=0)


def _resend_problems(run: dict[str, Any]) -> list[str]:
    """The resend rules: none through the WAF, at most MAX_RESENDS, each between the delete plus
    the victim's preStop minus 1 s (the SIGTERM) and the moment the Pod was gone plus 1 s, and
    none for a write."""
    reads, writes = run["summary"], run["writes"]
    resent, times = reads["resent"], [r["at"] for r in reads["resends"]]
    low, high = run["deleted"] + run["prestop"] - 1, run["gone"] + 1
    problems = []
    if resent and run["via"] == "waf":
        problems.append(f"{resent} GETs were resent through the WAF, whose Pod is not deleted")
    if resent > MAX_RESENDS:
        problems.append(f"{resent} GETs were resent, more than {MAX_RESENDS}")
    if any(not low <= t <= high for t in times):
        problems.append(f"a GET was resent outside SIGTERM..gone ({low}..{high}): {times}")
    if writes and writes["summary"]["resent"]:
        problems.append("a write was resent")
    return problems


def _delete_under_load(
    kube: Kube, job: dict[str, Any], tier: str, via: str, evidence: dict[str, Any]
) -> dict[str, Any]:
    """Delete a ready Pod of the tier under load, with its default grace period; the load's
    summary and the times, once the Pod is gone and replaced. Through the WAF, writes too.
    ``evidence`` is filled as it goes (the victim, the times, its log), so a failure at any step
    still has what _explain needs."""
    target = _target(job, tier, via)
    evidence |= {"target": target, "via": via}
    load = f"{RELEASE}-shutdown-load-{uuid.uuid4().hex[:8]}"
    write_rate = WRITE_RATE if via == "waf" else 0.0
    terminating, follow = False, None
    try:
        asset = tier == "frontend" and _static(
            kube.get("deployment", f"{NAMES}-frontend")["spec"]["template"]
        )
        pod = _load_pod(job, target, load, write_rate, via, asset=asset)
        kube("create", "-f", "-", stdin=json.dumps(pod))
        kube("wait", "--for=condition=Ready", f"pod/{load}", "--timeout=120s")
        time.sleep(LEAD)
        victim, first_choice = _victim(kube, tier, via, load)
        evidence |= {"victim": victim, "prestop": _prestop_seconds(kube.get("pod", victim))}
        follow = _Follow(kube, victim)
        kube("delete", "pod", victim, "--wait=false")
        deleted = evidence["deleted"] = time.time()

        def gone() -> bool:
            nonlocal terminating
            pod = kube.get("pod", victim)
            terminating = terminating or bool(pod.get("metadata", {}).get("deletionTimestamp"))
            return not pod

        gone_at = evidence["gone"] = _wait(f"{victim} to be gone", gone, DURATION + 60)
        ready_at = _wait(
            f"a replacement {tier} Pod ready", lambda: len(_ready_pods(kube, tier)) >= REPLICAS, 180
        )
        succeeded = "--for=jsonpath={.status.phase}=Succeeded"
        kube("wait", succeeded, f"pod/{load}", f"--timeout={DURATION + 120:.0f}s")
        summary = json.loads(kube("logs", load, LOAD_LOG_LIMIT).strip().splitlines()[-1])
    finally:
        # On a failure before the summary was read (a timeout above), its log still shows.
        if "summary" not in locals():
            print(f"{load} log: {kube('logs', load, LOAD_LOG_LIMIT, check=False).strip()}")
        kube("delete", "pod", load, "--ignore-not-found", "--wait=false", check=False)
        _read_follow(follow, evidence)
    writes = summary.pop("writes")
    run = {
        "target": target,
        "via": via,
        "victim": victim,
        "prestop": evidence["prestop"],
        # False: the first ready Pod held no load connection, so the other one was deleted.
        "victim_was_first_choice": first_choice,
        "deleted": deleted,
        "gone": gone_at,
        "replacement_ready": ready_at,
        "terminating": terminating,
        **_counted(summary, deleted, gone_at),
        "writes": writes and _counted(writes, deleted, gone_at),
    }
    evidence["run"] = run
    print(json.dumps(run))
    return run


@pytest.mark.parametrize(("tier", "via"), TARGETS)
@pytest.mark.usefixtures("raised_limit", "two_ready")
def test_pod_deletion_under_load_fails_no_request(
    kube: Kube, test_job: dict[str, Any], tier: str, via: str
) -> None:
    evidence: dict[str, Any] = {}
    try:
        _assert_run(_delete_under_load(kube, test_job, tier, via, evidence), via)
    except (Exception, pytest.fail.Exception) as e:  # noqa: BLE001 - a skip is neither
        # The original failure first (an unexpected exception with its type and traceback), then
        # what explains it; whichever step raised.
        expected = isinstance(e, AssertionError | pytest.fail.Exception)
        head = str(e) if expected else traceback.format_exc()
        try:
            logs = _explain(kube, evidence)
        except Exception as inner:  # noqa: BLE001 - the report must not replace the failure
            logs = f"the logs could not be collected: {inner!r}"
        pytest.fail(f"{head}\n\n{logs}", pytrace=False)


def _assert_run(run: dict[str, Any], via: str) -> None:
    summary, report = run["summary"], json.dumps(run)
    assert run["failed"] == 0, f"failed requests (5xx, connection errors, timeouts): {report}"
    problems = _resend_problems(run)
    assert not problems, f"resends: {problems}: {report}"
    # Every request is counted once: a client thread that died would lose its share unseen.
    assert summary["total"] == summary["expected"], f"the load fell short: {report}"
    assert run["answered"] >= 0.8 * RATE * DURATION, f"too few answers: {report}"
    assert run["answered_before_delete"] >= RATE, f"too few answers before the delete: {report}"
    assert run["answered_after_gone"] >= RATE, f"too few answers after the Pod was gone: {report}"
    assert summary["first"] <= run["deleted"] - LEAD / 2, f"no load before the delete: {report}"
    assert summary["last"] >= max(run["gone"], run["replacement_ready"]), f"ended early: {report}"
    if len(summary.get("paths", [])) > 1:  # the page and its asset: a 404 is a failure here
        assert set(summary["statuses"]) == {"200"}, f"not only 200: {report}"
    assert run["terminating"], f"{run['victim']} was never seen Terminating: {report}"
    writes = run["writes"]
    if via != "waf":
        return
    # Each failure names its write and whether the backend stored it anyway (the summary's
    # failures): a 5xx or a reset is a failure either way, as the client cannot tell.
    assert writes["failed"] == 0, f"failed writes (5xx, connection errors, timeouts): {report}"
    # Every write was created: a 4xx (401, 405, 422, 429) would mean none reached the create path.
    assert set(writes["summary"]["statuses"]) == {"201"}, f"writes not created: {report}"
    assert writes["summary"]["total"] == writes["summary"]["expected"], (
        f"writes fell short: {report}"
    )
    assert writes["answered_before_delete"] >= WRITE_RATE, f"too few writes before: {report}"
    assert writes["answered_after_gone"] >= WRITE_RATE, f"too few writes after: {report}"


def test_the_image_imports_app_from_its_venv_and_nothing_under_the_old_name(kube: Kube) -> None:
    """The image works in /app and the package is ``app``: from there and from /, ``import app`` is
    the installed package, never the folder."""
    code = (
        "import os, sys, importlib.util as u; os.chdir(sys.argv[1]); import app;"
        "print(app.__file__, u.find_spec(sys.argv[2]) is None)"
    )
    old = "your_" + "service_name"
    for cwd in ("/app", "/"):
        out = kube(
            *("exec", f"deploy/{NAMES}-backend", "-c", "backend", "--"),
            *("/app/.venv/bin/python", "-c", code, cwd, old),
        )
        origin, absent = out.split()
        assert origin.startswith("/app/.venv/lib/python"), (cwd, out)
        assert origin.endswith("/site-packages/app/__init__.py"), (cwd, out)
        assert absent == "True", (cwd, out)
