"""scripts/ci/kubeconfig_login.py: what it refuses, masks and writes (made-up values)."""

from __future__ import annotations

import base64
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path
from typing import Any

import pytest

SCRIPT = Path(__file__).resolve().parents[2] / "scripts" / "ci" / "kubeconfig_login.py"
SERVER = "https://cluster.invalid:6443"
TOKEN = "made-up-token.0123456789"  # noqa: S105
CA_LINES = ["TUFERS1VUC1DQS1MSU5FLU9ORQ==", "TUFERS1VUC1DQS1MSU5FLVRXTw=="]
CA = base64.b64encode(
    "\n".join(["-----BEGIN CERTIFICATE-----", *CA_LINES, "-----END CERTIFICATE-----", ""]).encode()
).decode()


def doc(
    cluster: dict[str, Any] | None = None, user: dict[str, Any] | None = None
) -> dict[str, Any]:
    return {
        "apiVersion": "v1",
        "kind": "Config",
        "clusters": [
            {
                "name": "a-name",
                "cluster": {"server": SERVER, "certificate-authority-data": CA, **(cluster or {})},
            }
        ],
        "users": [{"name": "b-name", "user": {"token": TOKEN} if user is None else user}],
        "contexts": [
            {"name": "c", "context": {"cluster": "a-name", "user": "b-name", "namespace": "app"}}
        ],
        "current-context": "c",
    }


def login(
    tmp: Path, config: object, *, github: bool = True, raw: str | None = None
) -> subprocess.CompletedProcess[str]:
    text = config if isinstance(config, str) else json.dumps(config)
    env = {k: v for k, v in os.environ.items() if not k.startswith(("GITHUB_", "KUBE"))}
    env |= {
        "KUBECONFIG_B64": base64.b64encode(text.encode()).decode() if raw is None else raw,
        "RUNNER_TEMP": str(tmp),
        "GITHUB_ENV": str(tmp / "env"),
    }
    if github:
        env["GITHUB_ACTIONS"] = "true"
    return subprocess.run(
        [sys.executable, "-I", str(SCRIPT)], env=env, capture_output=True, text=True, check=False
    )


def masked(out: str) -> set[str]:
    return {ln.removeprefix("::add-mask::") for ln in out.splitlines() if "::add-mask::" in ln}


def test_a_token_kubeconfig_becomes_a_0600_file_and_kubeconfig_is_exported(tmp_path: Path) -> None:
    old = tmp_path / "kubeconfig"
    old.write_text("old")
    old.chmod(0o644)
    done = login(tmp_path, doc())
    assert done.returncode == 0, done.stderr
    assert old.stat().st_mode & 0o777 == 0o600  # noqa: PLR2004
    written = json.loads(old.read_text())
    assert written["clusters"][0]["cluster"] == {"server": SERVER, "certificate-authority-data": CA}
    assert written["users"] == [{"name": "user", "user": {"token": TOKEN}}]
    assert written["contexts"][0]["context"]["namespace"] == "app"
    assert (tmp_path / "env").read_text() == f"KUBECONFIG={old}\n"
    assert sorted(p.name for p in tmp_path.iterdir()) == ["env", "kubeconfig"]


def test_the_server_the_token_and_the_certificate_are_masked_before_any_other_line(
    tmp_path: Path,
) -> None:
    done = login(tmp_path, doc({"tls-server-name": "api.cluster.invalid"}))
    lines = done.stdout.splitlines()
    want = {SERVER, "cluster.invalid", "cluster.invalid:6443", TOKEN, CA, *CA_LINES}
    assert want | {"api.cluster.invalid"} <= masked(done.stdout)
    first_other = next(i for i, ln in enumerate(lines) if not ln.startswith("::add-mask::"))
    assert all(not ln.startswith("::add-mask::") for ln in lines[first_other:])
    assert done.stderr == ""


@pytest.mark.parametrize(
    ("server", "forms"),
    [
        (
            "https://LocalHost/k8s/clusters/c-abc",
            {"LocalHost", "localhost", "LocalHost:443", "127.0.0.1", "/k8s/clusters/c-abc"},
        ),
        (
            "https://[2001:0DB8:0:0::0001]:6443/",
            {
                "2001:0DB8:0:0::0001",
                "2001:db8::1",
                "2001:db8: :1",
                "[2001:db8::1]:6443",
                "https://[2001:0DB8:0:0::0001]:6443",
            },
        ),
        ("https://[::ffff:192.0.2.7]:6443", {"192.0.2.7"}),
    ],
)
def test_every_form_a_tool_may_print_is_masked(
    tmp_path: Path, server: str, forms: set[str]
) -> None:
    done = login(tmp_path, doc({"server": server}))
    assert done.returncode == 0, done.stderr
    assert forms <= masked(done.stdout)


def test_a_local_run_prints_no_value(tmp_path: Path) -> None:
    done = login(tmp_path, doc({"server": "https://localhost:6443"}), github=False)
    assert done.returncode == 0, done.stderr
    for value in ("localhost", "127.0.0.1", TOKEN, CA_LINES[0], "add-mask"):
        assert value not in done.stdout + done.stderr


def _two(key: str) -> dict[str, Any]:
    d = doc()
    d[key] = [*d[key], {**d[key][0], "name": "second"}]
    return d


REFUSALS: dict[str, tuple[object, str]] = {
    "two clusters": (_two("clusters"), "one cluster"),
    "two users": (_two("users"), "one user"),
    "two contexts": (_two("contexts"), "one context"),
    "no cluster": ({**doc(), "clusters": []}, "one cluster"),
    "no kubeconfig": ("secret words, not a kubeconfig", "kubeconfig"),
    "a context naming another user": (
        {**doc(), "contexts": [{"name": "c", "context": {"cluster": "a-name", "user": "x"}}]},
        "context",
    ),
    "another current-context": ({**doc(), "current-context": "x"}, "context"),
    "a client certificate": (doc(user={"client-certificate-data": CA}), "client certificate"),
    "a client key beside a token": (
        doc(user={"token": TOKEN, "client-key-data": CA}),
        "client key",
    ),
    "a client key path": (doc(user={"client-key": "/nowhere/key"}), "client key"),
    "a password": (doc(user={"username": "u", "password": "pass-word-made-up"}), "password"),
    "an exec plugin": (
        doc(user={"exec": {"apiVersion": "client.authentication.k8s.io/v1", "command": "nope"}}),
        "plugin",
    ),
    "an auth provider": (doc(user={"auth-provider": {"name": "oidc"}}), "plugin"),
    "a token file": (doc(user={"tokenFile": "/nowhere/token"}), "path"),
    "impersonation": (doc(user={"token": TOKEN, "as": "admin"}), "setting"),
    "no token": (doc(user={}), "no token"),
    "a certificate authority path": (doc({"certificate-authority": "/nowhere/ca"}), "path"),
    "skipped TLS checks": (doc({"insecure-skip-tls-verify": True}), "insecure-skip-tls-verify"),
    "a proxy": (doc({"proxy-url": "http://proxy.invalid:1"}), "proxy-url"),
    "plain http": (doc({"server": "http://cluster.invalid:6443"}), "https"),
    "no server": (doc({"server": ""}), "https"),
    "user information in the server": (doc({"server": "https://u:p@cluster.invalid"}), "https"),
    "an encoded server": (doc({"server": "https://cluster.invalid/a%20b"}), "https"),
    "a port that is no number": (doc({"server": "https://cluster.invalid:x"}), "https"),
    "a token with a space": (doc(user={"token": "two words"}), "token"),
}


@pytest.mark.parametrize("case", list(REFUSALS))
def test_it_refuses_with_a_reason_that_shows_no_content(tmp_path: Path, case: str) -> None:
    config, reason = REFUSALS[case]
    done = login(tmp_path, config, github=False)
    out = done.stdout + done.stderr
    assert done.returncode == 1, out
    assert reason in done.stderr, out
    for value in ("cluster.invalid", TOKEN, CA, "/nowhere", "pass-word-made-up", "secret words"):
        assert value not in out
    assert not (tmp_path / "kubeconfig").exists()
    assert not (tmp_path / "env").exists()


@pytest.mark.parametrize("raw", ["not base64 !!", "", "YWJj=A"])
def test_what_is_no_base64_is_refused(tmp_path: Path, raw: str) -> None:
    done = login(tmp_path, "", raw=raw)
    assert done.returncode == 1
    assert "base64" in done.stderr
    assert not (tmp_path / "kubeconfig").exists()


def test_wrapped_base64_is_taken(tmp_path: Path) -> None:
    raw = base64.encodebytes(json.dumps(doc()).encode()).decode()
    assert "\n" in raw.strip()
    assert login(tmp_path, "", raw=raw).returncode == 0


def test_a_refused_kubeconfig_is_masked_before_its_reason(tmp_path: Path) -> None:
    done = login(tmp_path, doc({"insecure-skip-tls-verify": True}))
    assert done.returncode == 1
    assert {SERVER, "cluster.invalid", TOKEN} <= masked(done.stdout)


def test_without_kubectl_it_says_so(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    assert shutil.which("kubectl"), "these tests need kubectl on PATH"
    monkeypatch.setenv("PATH", str(tmp_path))
    done = login(tmp_path, doc())
    assert done.returncode == 127  # noqa: PLR2004
    assert "kubectl" in done.stderr
