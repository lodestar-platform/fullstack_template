# your-service-name — adaptable service template (see wiki/getting-started.md)
"""The image launcher hands Uvicorn the options the client-IP and keep-alive design relies on."""

from __future__ import annotations

from pathlib import Path
from typing import Any

import pytest

from app.backend import serve
from app.utils.versioning_api import SUPPORTED_VERSIONS

ENTRY = "app.backend.main:app"


@pytest.fixture(autouse=True)
def metrics_server(monkeypatch: pytest.MonkeyPatch) -> list[tuple[int, str]]:
    """No test binds a real port: the metrics server start is recorded as (port, address)."""
    started: list[tuple[int, str]] = []
    monkeypatch.setattr(serve, "start_http_server", lambda port, addr: started.append((port, addr)))
    return started


def test_the_defaults_are_the_safe_baseline() -> None:
    assert serve.build_options({}) == {
        "app": ENTRY,
        "host": "0.0.0.0",  # noqa: S104 - the container must listen on every interface
        "port": 8000,
        "log_level": "info",
        "proxy_headers": False,
        "server_header": False,
        "access_log": False,
        "timeout_keep_alive": 620,
        "timeout_graceful_shutdown": 30,
    }


def test_one_process_and_no_reload() -> None:
    options = serve.build_options({})
    assert not {"workers", "reload", "forwarded_allow_ips"} & options.keys()


def test_every_value_is_configurable() -> None:
    options = serve.build_options(
        {
            "BACKEND_ENTRY": "pkg.mod:application",
            "BACKEND_BIND": "127.0.0.1",
            "BACKEND_PORT": "9001",
            "BACKEND_GRACEFUL_TIMEOUT_SECONDS": "45",
            "BACKEND_KEEPALIVE_TIMEOUT": "120",
        }
    )
    assert options["app"] == "pkg.mod:application"
    assert options["host"] == "127.0.0.1"
    assert options["port"] == 9001  # noqa: PLR2004
    assert options["timeout_graceful_shutdown"] == 45  # noqa: PLR2004
    assert options["timeout_keep_alive"] == 120  # noqa: PLR2004


def test_the_default_keep_alive_is_above_googles_fixed_600_seconds() -> None:
    """Google's load balancer keeps backend connections for 600 s; the server must outlast it."""
    assert serve.build_options({})["timeout_keep_alive"] == 620  # noqa: PLR2004


def test_an_empty_value_means_the_default() -> None:
    options = serve.build_options({"BACKEND_PORT": "", "BACKEND_BIND": ""})
    assert options["port"] == 8000  # noqa: PLR2004
    assert options["host"] == "0.0.0.0"  # noqa: S104


@pytest.mark.parametrize(
    "name", ["BACKEND_KEEPALIVE_TIMEOUT", "BACKEND_GRACEFUL_TIMEOUT_SECONDS", "BACKEND_PORT"]
)
@pytest.mark.parametrize("value", ["0", "-1", "soon", "1.5", " 5", "05"])
def test_a_bad_number_is_refused_by_name(name: str, value: str) -> None:
    with pytest.raises(ValueError, match=name):
        serve.build_options({name: value})


OLD_WARNING = (
    "BACKEND_GRACEFUL_TIMEOUT is deprecated and goes at the next minor release: "
    "use BACKEND_GRACEFUL_TIMEOUT_SECONDS"
)


@pytest.mark.parametrize(
    ("environ", "expected", "warnings"),
    [
        ({}, 30, 0),
        ({"BACKEND_GRACEFUL_TIMEOUT_SECONDS": "45"}, 45, 0),
        ({"BACKEND_GRACEFUL_TIMEOUT": "45"}, 45, 1),
        ({"BACKEND_GRACEFUL_TIMEOUT": "45", "BACKEND_GRACEFUL_TIMEOUT_SECONDS": "50"}, 50, 0),
        ({"BACKEND_GRACEFUL_TIMEOUT": "45", "BACKEND_GRACEFUL_TIMEOUT_SECONDS": ""}, 45, 1),
        ({"BACKEND_GRACEFUL_TIMEOUT": "", "BACKEND_GRACEFUL_TIMEOUT_SECONDS": ""}, 30, 0),
    ],
    ids=["neither", "new-only", "old-only", "both", "empty-new", "both-empty"],
)
def test_the_old_graceful_name_still_works_with_one_warning(
    capsys: pytest.CaptureFixture[str], environ: dict[str, str], expected: int, warnings: int
) -> None:
    assert serve.build_options(environ)["timeout_graceful_shutdown"] == expected
    assert capsys.readouterr().err.count(OLD_WARNING) == warnings


def test_a_bad_old_graceful_value_is_refused_naming_the_old_variable() -> None:
    with pytest.raises(ValueError, match=r"BACKEND_GRACEFUL_TIMEOUT must be"):
        serve.build_options({"BACKEND_GRACEFUL_TIMEOUT": "soon"})


def test_main_starts_uvicorn_in_process_with_the_options(
    monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    calls: list[dict[str, Any]] = []
    monkeypatch.setattr("uvicorn.run", lambda **kw: calls.append(kw))
    monkeypatch.setenv("BACKEND_KEEPALIVE_TIMEOUT", "99")
    assert serve.main() == 0
    assert calls == [serve.build_options({"BACKEND_KEEPALIVE_TIMEOUT": "99"})]
    out = capsys.readouterr().out
    assert ENTRY in out
    assert "keepalive: 99s" in out
    assert "/api/v1/health" in out


@pytest.mark.parametrize(
    "name", ["BACKEND_KEEPALIVE_TIMEOUT", "BACKEND_GRACEFUL_TIMEOUT_SECONDS", "BACKEND_PORT"]
)
def test_a_bad_value_exits_non_zero_without_starting(
    monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str], name: str
) -> None:
    calls: list[dict[str, Any]] = []
    monkeypatch.setattr("uvicorn.run", lambda **kw: calls.append(kw))
    monkeypatch.setenv(name, "soon")
    assert serve.main() == 1
    assert name in capsys.readouterr().err
    assert not calls


def test_the_banner_keeps_the_wording_of_the_launcher_it_replaced(
    monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    monkeypatch.setattr("uvicorn.run", lambda **_: None)
    assert serve.main() == 0
    assert "▶️  Backend — FastAPI / Uvicorn" in capsys.readouterr().out


def test_main_does_not_validate_the_app_settings_a_second_time(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    # The app builds its Settings when uvicorn imports it; the launcher only needs the API version.
    def refuse(*_: object, **__: object) -> None:
        pytest.fail("the launcher built Settings")

    monkeypatch.setattr("uvicorn.run", lambda **_: None)
    monkeypatch.setattr("app.backend.settings.Settings.__init__", refuse)
    assert serve.main() == 0


@pytest.fixture
def _v7_supported(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setitem(SUPPORTED_VERSIONS, "v7", ())


@pytest.mark.usefixtures("_v7_supported")
@pytest.mark.parametrize("raw", ["v7", " v7 "])
def test_the_banner_shows_the_api_version_the_app_will_serve_from_the_environment(
    monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str], raw: str
) -> None:
    monkeypatch.setattr("uvicorn.run", lambda **_: None)
    monkeypatch.setenv("API_VERSION", raw)
    assert serve.main() == 0
    assert "/api/v7/health" in capsys.readouterr().out


@pytest.mark.usefixtures("_v7_supported")
def test_the_banner_reads_the_api_version_from_dot_env_like_the_app(
    monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str], tmp_path: Path
) -> None:
    monkeypatch.setattr("uvicorn.run", lambda **_: None)
    monkeypatch.delenv("API_VERSION", raising=False)
    (tmp_path / ".env").write_text("API_VERSION=v7\n", encoding="utf-8")
    monkeypatch.chdir(tmp_path)
    assert serve.main() == 0
    assert "/api/v7/health" in capsys.readouterr().out


# ---- The metrics port ----------------------------------------------------------------------------


def test_the_metrics_port_defaults_to_its_own_port_and_is_configurable() -> None:
    assert serve.metrics_port({}) == 9102  # noqa: PLR2004
    assert serve.metrics_port({"METRICS_PORT": ""}) == 9102  # noqa: PLR2004
    assert serve.metrics_port({"METRICS_PORT": "9500"}) == 9500  # noqa: PLR2004


@pytest.mark.parametrize("value", ["0", "-1", "soon", "1.5", " 5", "05"])
def test_a_bad_metrics_port_is_refused_by_name(value: str) -> None:
    with pytest.raises(ValueError, match="METRICS_PORT"):
        serve.metrics_port({"METRICS_PORT": value})


def test_main_starts_the_metrics_server_once_before_the_app(
    monkeypatch: pytest.MonkeyPatch, metrics_server: list[tuple[int, str]]
) -> None:
    order: list[str] = []
    monkeypatch.setattr("uvicorn.run", lambda **_: order.append("uvicorn"))
    monkeypatch.setattr(
        serve, "start_http_server", lambda port, addr: order.append(f"metrics:{port}:{addr}")
    )
    monkeypatch.setenv("METRICS_PORT", "9500")
    monkeypatch.setenv("BACKEND_BIND", "127.0.0.1")
    assert serve.main() == 0
    assert order == ["metrics:9500:127.0.0.1", "uvicorn"]
    assert metrics_server == []


def test_the_metrics_port_is_not_the_api_port() -> None:
    assert serve.metrics_port({}) != serve.build_options({})["port"]
    with pytest.raises(ValueError, match="METRICS_PORT"):
        serve.metrics_port({"METRICS_PORT": "8000"})
    with pytest.raises(ValueError, match="METRICS_PORT"):
        serve.metrics_port({"METRICS_PORT": "9500", "BACKEND_PORT": "9500"})


def test_a_bad_metrics_port_exits_non_zero_without_starting(
    monkeypatch: pytest.MonkeyPatch,
    capsys: pytest.CaptureFixture[str],
    metrics_server: list[tuple[int, str]],
) -> None:
    calls: list[dict[str, Any]] = []
    monkeypatch.setattr("uvicorn.run", lambda **kw: calls.append(kw))
    monkeypatch.setenv("METRICS_PORT", "soon")
    assert serve.main() == 1
    assert "METRICS_PORT" in capsys.readouterr().err
    assert not calls
    assert not metrics_server


# ---- Hot reload (a developer option, never production) -----------------------------------------

FACTORY = "app.backend.serve:reloading_app"


def test_reload_builds_the_factory_form() -> None:
    options = serve.build_options({"BACKEND_RELOAD": "true"})
    assert options["app"] == FACTORY
    assert options["factory"] is True
    assert options["reload"] is True


@pytest.mark.parametrize("value", ["", "false", "False", "0", "no"])
def test_without_reload_it_builds_the_plain_form(value: str) -> None:
    options = serve.build_options({"BACKEND_RELOAD": value})
    assert options == serve.build_options({})
    assert not {"factory", "reload"} & options.keys()


@pytest.mark.parametrize("env", ["production", "prod", "Production"])
def test_production_refuses_reload(env: str) -> None:
    with pytest.raises(ValueError, match="BACKEND_RELOAD"):
        serve.build_options({"BACKEND_RELOAD": "true", "ENV": env})


def test_production_without_reload_is_fine() -> None:
    assert serve.build_options({"ENV": "production"}) == serve.build_options({})


def test_reload_is_honoured_by_main_and_the_metrics_server_moves_to_the_child(
    monkeypatch: pytest.MonkeyPatch, metrics_server: list[tuple[int, str]]
) -> None:
    calls: list[dict[str, Any]] = []
    monkeypatch.setattr("uvicorn.run", lambda **kw: calls.append(kw))
    monkeypatch.setenv("BACKEND_RELOAD", "true")
    monkeypatch.delenv("ENV", raising=False)
    assert serve.main() == 0
    assert calls[0]["reload"] is True
    assert calls[0]["app"] == FACTORY
    assert metrics_server == []  # the reload child starts it, not this parent


def test_the_reload_factory_starts_the_metrics_server_then_returns_the_app(
    monkeypatch: pytest.MonkeyPatch, metrics_server: list[tuple[int, str]]
) -> None:
    monkeypatch.setenv("METRICS_PORT", "9500")
    monkeypatch.setenv("BACKEND_BIND", "127.0.0.1")
    monkeypatch.setenv("BACKEND_ENTRY", "app.backend.main:app")
    app = serve.reloading_app()
    assert metrics_server == [(9500, "127.0.0.1")]
    assert app.title  # the FastAPI app of the entry point


# ---- A busy metrics port is an error message, not a traceback ----------------------------------


def test_a_busy_metrics_port_exits_non_zero_with_a_message(
    monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    def busy(*_: object, **__: object) -> None:
        raise OSError(98, "Address already in use")

    calls: list[dict[str, Any]] = []
    monkeypatch.setattr(serve, "start_http_server", busy)
    monkeypatch.setattr("uvicorn.run", lambda **kw: calls.append(kw))
    assert serve.main() == 1
    err = capsys.readouterr().err
    assert "METRICS_PORT" in err
    assert "9102" in err
    assert "Traceback" not in err
    assert not calls


def test_production_from_a_dot_env_alone_refuses_reload(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    """ENV is read the way the app reads it (the environment, then .env), not os.environ alone."""
    (tmp_path / ".env").write_text("ENV=production\n", encoding="utf-8")
    monkeypatch.chdir(tmp_path)
    monkeypatch.delenv("ENV", raising=False)
    monkeypatch.setenv("BACKEND_RELOAD", "true")
    with pytest.raises(ValueError, match="BACKEND_RELOAD"):
        serve.build_options({"BACKEND_RELOAD": "true"})


def test_a_dev_dot_env_allows_reload(monkeypatch: pytest.MonkeyPatch, tmp_path: Path) -> None:
    (tmp_path / ".env").write_text("ENV=dev\n", encoding="utf-8")
    monkeypatch.chdir(tmp_path)
    monkeypatch.delenv("ENV", raising=False)
    assert serve.build_options({"BACKEND_RELOAD": "true"})["reload"] is True


@pytest.mark.parametrize("entry", ["gone_pkg.backend.main:app", "gone_pkg.backend.main:create_app"])
def test_an_entry_of_a_package_that_is_gone_says_which_package_it_is_now(entry: str) -> None:
    """A values file or ``--reuse-values`` can bring the old entry to the new image."""
    with pytest.raises(ValueError, match=r"package is app .*app\.backend\.main:app"):
        serve.build_options({"BACKEND_ENTRY": entry})


@pytest.mark.parametrize("entry", ["app.backend.main:app", "pkg.mod:application"])
def test_another_entry_is_left_to_uvicorn(entry: str) -> None:
    assert serve.build_options({"BACKEND_ENTRY": entry})["app"] == entry
