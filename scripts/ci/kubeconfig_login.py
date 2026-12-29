#!/usr/bin/env python3
# Adaptable service template (see wiki/getting-started.md)
"""kubeconfig_login.py: check a stored kubeconfig, mask what it holds, and write it for this job.

Used by the cluster-access action in kubeconfig mode (run with `python3 -I`). Reads the base64 text
of a kubeconfig from KUBECONFIG_B64, never from an argument, and writes $RUNNER_TEMP/kubeconfig
(mode 0600), which GITHUB_ENV, when set, exports as KUBECONFIG. The calling job removes the file at
its end.

Taken is one cluster, one user with a token, and one context. The file is written anew from the
server, the certificate authority, the TLS server name, the token and the namespace: nothing else of
the input reaches a tool. On GitHub (GITHUB_ACTIONS=true) the server, its host and port, the
addresses the host resolves to, the token and the certificate data are masked before any other line
is printed; elsewhere no value is printed at all. No message holds any content of the kubeconfig.

Exit codes: 0 done, 1 refused or failed, 127 kubectl is missing.
"""

from __future__ import annotations

import base64
import ipaddress
import json
import os
import re
import socket
import subprocess
import sys
from contextlib import suppress
from pathlib import Path
from typing import Any
from urllib.parse import urlsplit

# A server that no tool prints in another form: no percent-encoding, user information or query.
SERVER = re.compile(r"https://[A-Za-z0-9._~:/\[\]-]+")
HOST = re.compile(r"[A-Za-z0-9._:-]{3,}")
TOKEN = re.compile(r"[!-~]+")
NAMESPACE = re.compile(r"[a-z0-9-]*")
# Settings that are read over (never written).
IGNORED = {"extensions", "disable-compression"}
CLUSTER_KEYS = {"server", "certificate-authority-data", "tls-server-name"}
CLIENT = "it holds a client certificate or client key; only a token is taken"
PLUGIN = "it uses a plugin (exec or auth-provider); only a token is taken"
PATHS = "it points at a path on a machine (a certificate authority or token file)"
WHY = {
    "client-certificate": CLIENT,
    "client-certificate-data": CLIENT,
    "client-key": CLIENT,
    "client-key-data": CLIENT,
    "username": "it holds a user name or password; only a token is taken",
    "password": "it holds a user name or password; only a token is taken",
    "exec": PLUGIN,
    "auth-provider": PLUGIN,
    "tokenFile": PATHS,
    "certificate-authority": PATHS,
    "insecure-skip-tls-verify": "it sets insecure-skip-tls-verify",
    "proxy-url": "it sets proxy-url",
}
MIN_MASK = 3  # a shorter mask would hide every occurrence of itself in the log


class RefusedError(Exception):
    """Why the kubeconfig is not taken. The message never holds content of it."""


def parse(raw: str) -> dict[str, Any]:
    """The kubeconfig as kubectl (and Helm, with the same library) reads it."""
    try:
        data = base64.b64decode("".join(raw.split()), validate=True)
    except ValueError:
        data = b""
    if not data:
        msg = "KUBECONFIG_B64 is not base64 text"
        raise RefusedError(msg)
    # From a pipe: the decoded text is in no file of its own. kubectl's messages can quote it.
    done = subprocess.run(
        ["kubectl", "config", "view", "--raw", "-o", "json", "--kubeconfig", "/dev/stdin"],  # noqa: S607
        input=data,
        capture_output=True,
        check=False,
    )
    if done.returncode:
        msg = "kubectl cannot read it: it is no kubeconfig"
        raise RefusedError(msg)
    return dict(json.loads(done.stdout))


def entries(doc: dict[str, Any], key: str) -> list[dict[str, Any]]:
    """The inner mappings of clusters, users or contexts."""
    return [dict(e.get(key.removesuffix("s")) or {}) for e in doc.get(key) or []]


def address_forms(text: str) -> set[str]:
    """An address as written and as a tool may print it; nothing for a host name."""
    try:
        address = ipaddress.ip_address(text.partition("%")[0])
    except ValueError:
        return set()
    forms = {text, address.compressed, address.exploded}
    if isinstance(address, ipaddress.IPv6Address) and address.ipv4_mapped:
        forms.add(str(address.ipv4_mapped))
    return forms


def resolved(host: str) -> set[str]:
    try:
        found = socket.getaddrinfo(host, None, type=socket.SOCK_STREAM)
    except (OSError, UnicodeError):  # a host that does not resolve is no error here
        return set()
    return {form for info in found for form in address_forms(str(info[4][0]))}


def server_forms(server: str) -> set[str]:
    forms = {server, server.rstrip("/"), server.lower().rstrip("/")}
    try:
        url = urlsplit(server)
        port = url.port or 443
    except ValueError:
        return forms
    where = url.netloc.rpartition("@")[2]
    host = where[1:].partition("]")[0] if where.startswith("[") else where.partition(":")[0]
    if len(url.path) > 4:  # noqa: PLR2004 - "/" or a word such as /api is in every log
        forms.add(url.path.rstrip("/"))
    if not host:
        return forms
    hosts = {host, host.lower(), host.rstrip("."), host.lower().rstrip(".")}
    hosts |= address_forms(host) | resolved(host)
    forms |= hosts | {where}
    forms |= {f"[{h}]:{port}" if ":" in h else f"{h}:{port}" for h in hosts}
    return forms


def secrets_of(doc: dict[str, Any]) -> set[str]:
    """Everything to mask, also of a kubeconfig that is then refused."""
    values: set[str] = set()
    for cluster in entries(doc, "clusters"):
        values |= server_forms(str(cluster.get("server") or ""))
        values.add(str(cluster.get("tls-server-name") or ""))
        authority = str(cluster.get("certificate-authority-data") or "")
        values.add(authority)
        with suppress(ValueError):
            pem = base64.b64decode(authority).decode("ascii")
            values |= {ln.strip() for ln in pem.splitlines() if not ln.startswith("-----")}
    for user in entries(doc, "users"):
        values |= {str(user.get(key) or "") for key in ("token", "password", "client-key-data")}
    # deploy-env.sh breaks "::" in a tool's message, so that no workflow command forms.
    values |= {v.replace("::", ": :") for v in values}
    return {v for v in values if len(v) >= MIN_MASK}


def mask(values: set[str]) -> None:
    for value in sorted(values, key=len, reverse=True):
        escaped = value.replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A")
        sys.stdout.write(f"::add-mask::{escaped}\n")
    sys.stdout.flush()


def known(settings: dict[str, Any], allowed: set[str]) -> None:
    for key in settings:
        if key not in allowed | IGNORED:
            raise RefusedError(WHY.get(key, "it holds a setting that is not taken"))


def checked(doc: dict[str, Any]) -> dict[str, Any]:
    """The kubeconfig to write, or RefusedError."""
    clusters, users, contexts = (entries(doc, k) for k in ("clusters", "users", "contexts"))
    for found, what in ((clusters, "cluster"), (users, "user"), (contexts, "context")):
        if len(found) != 1:
            msg = f"it must hold exactly one {what}"
            raise RefusedError(msg)
    cluster, user, context = clusters[0], users[0], contexts[0]
    if (
        context.get("cluster") != doc["clusters"][0]["name"]
        or context.get("user") != doc["users"][0]["name"]
        or doc.get("current-context") not in ("", None, doc["contexts"][0]["name"])
    ):
        msg = "its context does not name its cluster and its user, or current-context is another"
        raise RefusedError(msg)
    known(cluster, CLUSTER_KEYS)
    known(user, {"token"})
    server = str(cluster.get("server") or "")
    try:
        url = urlsplit(server)
        _ = url.port
        good = bool(SERVER.fullmatch(server)) and bool(HOST.fullmatch(url.hostname or ""))
    except ValueError:
        good = False
    if not good:
        msg = "its server must be a plain https:// URL (no user, query or %), with a host name"
        raise RefusedError(msg)
    if not user.get("token"):
        msg = "its user has no token"
        raise RefusedError(msg)
    if not TOKEN.fullmatch(str(user["token"])):
        msg = "its token holds a space or a character that is not printable"
        raise RefusedError(msg)
    namespace = str(context.get("namespace") or "")
    name = str(cluster.get("tls-server-name") or "")
    if not NAMESPACE.fullmatch(namespace) or (name and not HOST.fullmatch(name)):
        msg = "its namespace or tls-server-name is not a name"
        raise RefusedError(msg)
    into = {"cluster": "cluster", "user": "user"} | ({"namespace": namespace} if namespace else {})
    return {
        "apiVersion": "v1",
        "kind": "Config",
        "clusters": [
            {"name": "cluster", "cluster": {k: cluster[k] for k in CLUSTER_KEYS if k in cluster}}
        ],
        "users": [{"name": "user", "user": {"token": user["token"]}}],
        "contexts": [{"name": "deploy", "context": into}],
        "current-context": "deploy",
    }


def write(config: dict[str, Any]) -> Path:
    path = Path(os.environ["RUNNER_TEMP"]) / "kubeconfig"
    path.unlink(missing_ok=True)  # a new file, so the mode below is its mode
    with os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w") as out:
        json.dump(config, out)
    if export := os.environ.get("GITHUB_ENV"):
        with Path(export).open("a") as env:
            env.write(f"KUBECONFIG={path}\n")
    return path


def login() -> None:
    doc = parse(os.environ.get("KUBECONFIG_B64", ""))
    if os.environ.get("GITHUB_ACTIONS") == "true":
        mask(secrets_of(doc))
    path = write(checked(doc))
    sys.stdout.write(f"kubeconfig-login: wrote {path}\n")


def main() -> int:
    try:
        login()
    except RefusedError as why:
        sys.stderr.write(f"::error::the kubeconfig is refused: {why}\n")
        return 1
    except FileNotFoundError as err:
        if err.filename != "kubectl":
            sys.stderr.write("::error::kubeconfig-login failed: a file is missing\n")
            return 1
        sys.stderr.write("::error::kubeconfig-login needs kubectl on PATH\n")
        return 127
    except Exception as err:  # noqa: BLE001 - a traceback or message could quote the kubeconfig
        sys.stderr.write(f"::error::kubeconfig-login failed ({type(err).__name__})\n")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
