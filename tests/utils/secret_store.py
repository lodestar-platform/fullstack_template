"""The values with which the OpenBao store reaches the dev server of the kind test."""

from __future__ import annotations

from typing import Any

OPENBAO_NAMESPACE = "openbao"
OPENBAO_SERVICE = "openbao-active"
OPENBAO_SERVER = f"http://{OPENBAO_SERVICE}.{OPENBAO_NAMESPACE}.svc:8200"  # dev mode serves http


def openbao_dev_values(namespace: str) -> dict[str, Any]:
    """Values of deploy/external-secrets/openbao for one namespace: its role, http and no CA."""
    store = {"server": OPENBAO_SERVER, "ca": {"enabled": False}, "role": f"app-{namespace}"}
    return {"secret-store": {"openbao": store}}
