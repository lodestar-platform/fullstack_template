"""Dockerfile.frontend-astro: a Node stage builds the site, a Go stage builds the small Caddy, and
the runtime is distroless static with the server and the site only (ADR-0049)."""

from __future__ import annotations

import re
from pathlib import Path

import pytest
import yaml

from tests.supply_chain._pins import pin as pinned
from tests.supply_chain._workflows import workflow
from tests.utils.template_tree import ASTRO_REMOVED, HAS_ASTRO

if not HAS_ASTRO:
    pytest.skip(ASTRO_REMOVED, allow_module_level=True)

ROOT = Path(__file__).resolve().parent.parent.parent
NAME = "Dockerfile.frontend-astro"
DOCKERFILE = (ROOT / NAME).read_text(encoding="utf-8")
NEXTJS = (ROOT / "Dockerfile.frontend").read_text(encoding="utf-8")
SERVER = ROOT / "frontend-astro" / "server"
FROM = re.compile(r"^FROM (\S+) AS ([\w-]+)$", re.MULTILINE)
DIGEST = r"@sha256:[0-9a-f]{64}"
# What main.go imports today: the command, file server, headers, rewrite, encoders and logging.
IMPORTS = {
    "github.com/caddyserver/caddy/v2/cmd",
    "github.com/caddyserver/caddy/v2/modules/caddyhttp",
    "github.com/caddyserver/caddy/v2/modules/caddyhttp/encode/brotli",
    "github.com/caddyserver/caddy/v2/modules/caddyhttp/encode/gzip",
    "github.com/caddyserver/caddy/v2/modules/caddyhttp/fileserver",
    "github.com/caddyserver/caddy/v2/modules/caddyhttp/headers",
    "github.com/caddyserver/caddy/v2/modules/caddyhttp/rewrite",
    "github.com/caddyserver/caddy/v2/modules/logging",
}


def _stage(name: str, text: str = DOCKERFILE) -> str:
    """A stage's instructions, from its FROM line to the next FROM."""
    starts = [(m.start(), m[2]) for m in FROM.finditer(text)]
    ends = [s for s, _ in starts[1:]] + [len(text)]
    return next(text[s:e] for (s, n), e in zip(starts, ends, strict=True) if n == name)


def _from(name: str, text: str = DOCKERFILE) -> str:
    return next(m[1] for m in FROM.finditer(text) if m[2] == name)


def _instructions(body: str) -> list[str]:
    """A stage's lines without comments and blank lines, continuation lines joined."""
    joined = re.sub(r"\s*\\\n\s*", " ", body)
    return [ln.strip() for ln in joined.splitlines() if ln.strip() and not ln.startswith("#")]


def _arg(name: str, text: str) -> str:
    match = re.search(rf"^ARG {name}=(\S+)$", text, re.MULTILINE)
    assert match, name
    return match[1]


def test_the_runtime_is_distroless_static_pinned_by_digest_and_has_no_node() -> None:
    assert re.fullmatch(
        rf"gcr\.io/distroless/static-debian13:nonroot{DIGEST}", _from("runtime-base")
    )
    assert _from("runtime") == "runtime-base"
    assert len(re.findall(r"^FROM gcr\.io/distroless/", DOCKERFILE, re.MULTILINE)) == 1
    runtime = "\n".join(_instructions(_stage("runtime")))
    assert "node" not in runtime.lower()
    assert not re.search(r"^RUN\b", runtime, re.MULTILINE), "no shell runs in the runtime stage"
    assert not re.search(r"(?<![\w-])(apt|apk|dpkg|npm|pnpm)(?![\w-])|/bin/sh|/bin/bash", runtime)


def test_the_runtime_runs_as_10001_and_starts_the_server_without_a_shell() -> None:
    body = _instructions(_stage("runtime"))
    assert "USER 10001" in body
    assert body.index("USER 10001") > max(i for i, ln in enumerate(body) if ln.startswith("COPY"))
    assert 'ENTRYPOINT ["/usr/bin/caddy"]' in body
    assert 'CMD ["run", "--config", "/etc/caddy/caddy.json"]' in body
    assert not [ln for ln in body if ln.startswith("HEALTHCHECK")]


def test_the_runtime_holds_the_server_the_site_the_configuration_and_the_sbom_lockfile() -> None:
    body = _stage("runtime")
    assert "COPY --from=server /out/caddy /usr/bin/caddy\n" in body
    assert "COPY --from=builder /app/frontend-astro/dist /site\n" in body
    assert "COPY --from=builder /app/frontend-astro/server-config/ /etc/caddy/\n" in body
    assert "COPY --from=builder /sbom/pnpm-lock.yaml /usr/share/sbom/site/pnpm-lock.yaml\n" in body
    config = (ROOT / "frontend-astro/scripts/server-config.mjs").read_text(encoding="utf-8")
    assert "const DEFAULT_ROOT = '/site';" in config
    assert "listen: [':{env.PORT}']" in config


def test_the_default_port_is_the_nextjs_images_default() -> None:
    port = re.search(r"^ENV PORT=(\d+)$", DOCKERFILE, re.MULTILINE)
    assert port
    assert port[1] == re.search(r"^ENV PORT=(\d+)$", NEXTJS, re.MULTILINE)[1]  # type: ignore[index]
    assert f"EXPOSE {port[1]}\n" in DOCKERFILE


def test_the_state_folders_are_under_tmp_for_a_read_only_root() -> None:
    env = _stage("runtime")
    assert "XDG_DATA_HOME=/tmp/caddy/data" in env
    assert "XDG_CONFIG_HOME=/tmp/caddy/config" in env
    config = (ROOT / "frontend-astro/scripts/server-config.mjs").read_text(encoding="utf-8")
    assert "tls: { disable_storage_clean: true }" in config


def test_the_server_is_built_from_the_repositorys_go_files_only() -> None:
    assert re.fullmatch(rf"golang:\d+\.\d+\.\d+-trixie{DIGEST}", _from("server"))
    body = _instructions(_stage("server"))
    assert (
        "COPY frontend-astro/server/go.mod frontend-astro/server/go.sum"
        " frontend-astro/server/main.go ./"
    ) in body
    build = [ln for ln in body if "go " in ln and ln.startswith("RUN")]
    assert build == ["RUN go build -mod=readonly -trimpath -ldflags '-s -w' -o /out/caddy ."]
    assert "CGO_ENABLED=0" in _stage("server")
    assert "GOTOOLCHAIN=local" in _stage("server")
    for forbidden in ("go get", "go mod", "go install", "-mod=mod", "GOFLAGS", "GOPROXY"):
        assert forbidden not in DOCKERFILE, forbidden


def test_the_go_stage_image_is_the_go_version_of_go_mod() -> None:
    go_mod = (SERVER / "go.mod").read_text(encoding="utf-8")
    version = re.search(r"^go (\S+)$", go_mod, re.MULTILINE)
    assert version
    assert _from("server").startswith(f"golang:{version[1]}-trixie@")
    caddy = re.search(r"^require github\.com/caddyserver/caddy/v2 (v\S+)$", go_mod, re.MULTILINE)
    assert caddy
    sums = (SERVER / "go.sum").read_text(encoding="utf-8")
    assert f"github.com/caddyserver/caddy/v2 {caddy[1]} h1:" in sums


def test_the_server_has_no_proxy_and_no_package_outside_the_list() -> None:
    main = (SERVER / "main.go").read_text(encoding="utf-8")
    imports = set(re.findall(r'^\s*(?:_\s+)?(?:\w+\s+)?"([^"]+)"$', main, re.MULTILINE))
    assert imports == IMPORTS
    assert "reverseproxy" not in main
    assert not any("proxy" in path for path in imports)


def test_the_builder_is_the_node_image_and_the_pnpm_of_the_nextjs_image() -> None:
    assert _from("builder") == _from("builder", NEXTJS)
    assert re.fullmatch(r"node:([\d.]+)-trixie-slim@sha256:[0-9a-f]{64}", _from("builder")), (
        "the same node as Dockerfile.frontend"
    )
    assert re.match(rf"node:{re.escape(pinned('node'))}-", _from("builder"))
    for name in ("PNPM_VERSION", "PNPM_SHA256_AMD64", "PNPM_SHA256_ARM64"):
        assert _arg(name, DOCKERFILE) == _arg(name, NEXTJS), name
    assert _arg("PNPM_VERSION", DOCKERFILE) == pinned("pnpm")
    for arch, asset in (("amd64", "x64"), ("arm64", "arm64")):
        stage = _stage(f"pnpm-{arch}")
        assert _from(f"pnpm-{arch}") == "scratch"
        assert (
            f"ADD --checksum=sha256:${{PNPM_SHA256_{arch.upper()}}} https://github.com/pnpm/pnpm/"
            f"releases/download/v${{PNPM_VERSION}}/pnpm-linux-{asset}.tar.gz /pnpm.tar.gz" in stage
        )
    assert _from("pnpm") == "pnpm-${TARGETARCH}"
    assert "COPY --from=pnpm /pnpm.tar.gz" in _stage("builder")


def test_the_builder_checks_pnpm_installs_from_the_lockfile_and_builds_the_site() -> None:
    body = _instructions(_stage("builder"))
    check = next(i for i, ln in enumerate(body) if "check-pnpm-version.mjs &&" in ln)
    assert (
        "node ../scripts/ci/check-pnpm-version.mjs && pnpm install --frozen-lockfile"
        in (body[check])
    )
    assert "COPY scripts/ci/check-pnpm-version.mjs /app/scripts/ci/" in body
    build = next(i for i, ln in enumerate(body) if ln.startswith("RUN pnpm run build"))
    assert check < build
    assert "COPY frontend-astro/ ./" in body[:build]
    assert "WORKDIR /app/frontend-astro" in body


def test_the_builder_has_the_contract_where_the_build_looks_for_it() -> None:
    """server-config.mjs reads ../tests/contracts/frontend.yaml from the site's folder."""
    config = (ROOT / "frontend-astro/scripts/server-config.mjs").read_text(encoding="utf-8")
    assert "path.resolve(site, '../tests/contracts/frontend.yaml')" in config
    assert "COPY tests/contracts/frontend.yaml /app/tests/contracts/frontend.yaml" in DOCKERFILE
    assert (ROOT / "tests/contracts/frontend.yaml").is_file()


def test_the_builder_writes_the_pruned_lockfile_for_the_sbom() -> None:
    builder = _stage("builder")
    assert (
        "RUN mkdir /sbom && node scripts/prune-lockfile.mjs pnpm-lock.yaml /sbom/pnpm-lock.yaml"
        in (builder)
    )
    assert builder.index("pnpm run build") < builder.index("prune-lockfile.mjs")
    assert (ROOT / "frontend-astro/scripts/prune-lockfile.mjs").is_file()


def test_the_image_has_the_matrix_entry_and_no_healthcheck() -> None:
    manifest = yaml.safe_load((ROOT / ".github/container-images.yml").read_text(encoding="utf-8"))
    image = next(i for i in manifest["images"] if i["id"] == "frontend-astro")
    assert image["repository"] == "ghcr.io/${OWNER}/${REPO}/frontend-astro"
    assert image["dockerfile"] == NAME
    assert image["distroless"] is True
    assert image["platforms"] == ["linux/amd64", "linux/arm64"]
    assert image["context"] == "." == image["dockerfile_context"]
    assert image["build_args"] == {"VERSION": "${VERSION}"}
    assert image["healthcheck_exempt"].strip()
    assert "HEALTHCHECK" not in DOCKERFILE.replace("No HEALTHCHECK", "")


def test_the_sbom_job_reads_the_lockfile_the_image_carries() -> None:
    """The scanner lists no npm package of the pages by default; the lock cataloger does."""
    step = next(
        s
        for s in workflow("reusable-build.yml")["jobs"]["sbom"]["steps"]
        if s.get("name") == "Generate the CycloneDX SBOM by digest"
    )
    assert step["env"]["SYFT_SELECT_CATALOGERS"] == "+javascript-lock-cataloger"


def test_the_scan_service_has_an_underscore_and_the_job_renames_its_sbom() -> None:
    """sbom-generate.sh builds a shell variable name from the service name: no hyphen."""
    config = yaml.safe_load((ROOT / "infra/security/config.yaml").read_text(encoding="utf-8"))
    service = next(s for s in config["image"]["services"] if s["match"] == "frontend-astro")
    assert service == {
        "name": "frontend_astro",
        "env_var": "FRONTEND_ASTRO_IMAGE",
        "docker_env_var": "FRONTEND_ASTRO_IMAGE_DOCKER",
        "match": "frontend-astro",
    }
    steps = workflow("reusable-build.yml")["jobs"]["sbom"]["steps"]
    run = next(s for s in steps if s.get("name") == "Generate the CycloneDX SBOM by digest")["run"]
    assert (
        'mv "${SEC_OUTPUT_DIR}/sbom/${IMAGE_ID//-/_}.image.sbom.cdx.json"'
        ' "${SEC_OUTPUT_DIR}/sbom/${IMAGE_ID}.image.sbom.cdx.json"' in run
    )
    assert run.index("sbom-generate.sh") < run.index("mv ") < run.index("test -s")
    # The SBOM must list npm packages for this image, or the job fails.
    check = run[run.index('if [[ "${IMAGE_ID}" == "frontend-astro" ]]') :]
    assert (
        """jq -e '[.components[]? | select((.purl // "") | startswith("pkg:npm/"))] | length > 0'"""
        in check
    )
    assert "exit 1" in check
    assert run.index("test -s") < run.index("pkg:npm/")
