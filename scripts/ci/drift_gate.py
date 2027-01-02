#!/usr/bin/env python3
# Adaptable service template (see wiki/getting-started.md)
"""drift_gate.py: does the live-drift check of one environment run (.github/workflows/drift.yml)?

Reads ENVIRONMENT, REF, DEPLOYED (that environment's entry of the collected deployments, as JSON),
DEPLOY_MODE (empty means gke) and what says that the mode's credential is there: DRIFT_WIF_PROVIDER
and DRIFT_SA in gke mode; in kubeconfig mode DRIFT_KUBECONFIG_SET, "true" when the secret
DRIFT_KUBECONFIG_B64 is set (never the credential itself, and never the deployer's). Writes
run=true|false to GITHUB_OUTPUT; a skip is a notice and a summary line.

Exit codes: 0 done (run or skip), 1 DEPLOY_MODE is neither gke nor kubeconfig.
"""

from __future__ import annotations

import json
import os
import sys
from pathlib import Path


def reason(env: dict[str, str]) -> str:
    """Why this environment is not checked; empty when it is. LookupError: an unknown mode."""
    environment = env["ENVIRONMENT"]
    mode = env.get("DEPLOY_MODE") or "gke"
    if mode == "gke":
        missing = [n for n in ("DRIFT_WIF_PROVIDER", "DRIFT_SA") if not env.get(n)]
        guide = "wiki/gke-cluster-setup.md, Live drift"
    elif mode == "kubeconfig":
        missing = [] if env.get("DRIFT_KUBECONFIG_SET") == "true" else ["DRIFT_KUBECONFIG_B64"]
        guide = "wiki/ci-cd.md, Live drift in kubeconfig mode"
    else:
        msg = f"DEPLOY_MODE must be gke or kubeconfig, got '{mode}'"
        raise LookupError(msg)
    if missing:
        return (
            f"the environment drift-{environment} has no {' '.join(missing)} "
            f"(the drift identity is not set up: {guide})"
        )
    if env["REF"] != "refs/heads/main":
        return f"the drift identity logs in only from main, and this run is on {env['REF']}"
    deployed = json.loads(env["DEPLOYED"])
    if not isinstance(deployed, dict):
        return "no deployment found"
    return str(deployed.get("skip") or "")


def main() -> int:
    try:
        why = reason(dict(os.environ))
    except LookupError as err:
        sys.stderr.write(f"::error::{err}\n")
        return 1
    if why:
        line = f"drift-{os.environ['ENVIRONMENT']}: skipped: {why}"
        sys.stdout.write(f"::notice::{line}\n")
        with Path(os.environ["GITHUB_STEP_SUMMARY"]).open("a") as summary:
            summary.write(f"- {line}\n")
    with Path(os.environ["GITHUB_OUTPUT"]).open("a") as out:
        out.write(f"run={'false' if why else 'true'}\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
