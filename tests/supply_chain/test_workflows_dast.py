"""The ZAP image of the local DAST scan (the release's scan is the shared CI's). Static, offline."""

from __future__ import annotations

import re

import yaml

from tests.supply_chain._workflows import REPO

ZAP_PIN = re.compile(r"^[a-z0-9./-]+:\d+\.\d+\.\d+@sha256:[0-9a-f]{64}$")


def test_zap_image_is_pinned_by_digest_in_config_only() -> None:
    cfg = yaml.safe_load((REPO / "infra" / "security" / "config.yaml").read_text(encoding="utf-8"))
    assert ZAP_PIN.match(cfg["dast"]["zap_image"]), cfg["dast"]["zap_image"]
    for rel in ("scan-dast.sh", "devsec.sh"):
        script = (REPO / "infra" / "security" / "local" / rel).read_text(encoding="utf-8")
        assert "zap2docker" not in script, rel
        assert not re.search(r"zap[\w./-]*:(stable|latest|weekly|nightly|live)\b", script), rel
        assert "dast.zap_image" in script, rel
