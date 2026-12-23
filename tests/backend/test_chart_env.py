# your-service-name — adaptable service template (see wiki/getting-started.md)
"""The chart must put the production validators on, and must not fail them, in production."""

from __future__ import annotations

from pathlib import Path
from typing import Any

import pytest
import yaml
from pydantic import ValidationError
from sqlalchemy.engine import make_url

from app.backend.settings import Settings
from tests.backend.test_chart_request_limits import rendered_config

CHART = Path(__file__).resolve().parents[2] / "charts" / "app"
# The backend builds its URL from DB_HOST/DB_PORT/DB_NAME (the ConfigMap) and the user and password
# files of the mounted app Secret (SECRETS_DIR); the fixture below stands in for the mount.
# Obviously fake.
FAKE_SECRETS = {"DB_USER": "app", "DB_PASSWORD": "fake-not-real"}


def _config(env: str) -> dict[str, Any]:
    """The ConfigMap values the backend receives for ``env``: values.yaml + values.<env>.yaml,
    plus ALLOWED_HOSTS, which the chart computes (so it is read from the rendered ConfigMap)."""
    base = yaml.safe_load((CHART / "values.yaml").read_text(encoding="utf-8"))["config"]
    over = yaml.safe_load((CHART / f"values.{env}.yaml").read_text(encoding="utf-8")) or {}
    rendered = rendered_config(env)
    return {**base, **over.get("config", {}), "ALLOWED_HOSTS": rendered["ALLOWED_HOSTS"]}


@pytest.fixture(autouse=True)
def _clean_env(monkeypatch: pytest.MonkeyPatch, tmp_path: Path) -> None:
    """No field in the environment, no .env, and the app Secret mounted as files."""
    monkeypatch.chdir(tmp_path)
    for name in Settings.model_fields:
        monkeypatch.delenv(name, raising=False)
    mount = tmp_path / "secrets"
    mount.mkdir()
    for name, value in FAKE_SECRETS.items():
        (mount / name).write_text(value)
    monkeypatch.setenv("SECRETS_DIR", str(mount))


def test_production_values_set_env_production() -> None:
    """Without ENV=production the production validators would silently stay off."""
    assert _config("production")["ENV"] == "production"


@pytest.mark.parametrize("env", ["dev", "qa", "local"])
def test_other_environments_are_not_production(env: str) -> None:
    assert not Settings(ENV=_config(env)["ENV"]).is_production


def _chart_settings(env: str, *, drop: tuple[str, ...] = (), **extra: str) -> Settings:
    """Settings as the backend sees them in ``env``: the rendered ConfigMap (DB_HOST included) +
    the mounted secret files + ``extra``, without the ``drop`` keys. No DATABASE_URL: the URL
    is built from the parts, as in the cluster."""
    config = {k: v for k, v in _config(env).items() if k in Settings.model_fields and k not in drop}
    config["DB_HOST"] = rendered_config(env)["DB_HOST"]
    return Settings(**{**config, **extra})


@pytest.mark.parametrize("env", ["dev", "qa", "local"])
def test_non_production_configuration_starts_the_backend(env: str) -> None:
    """The ConfigMap + a database URL pass Settings validation."""
    _chart_settings(env)


def test_production_values_choose_oidc_and_pass_the_backend_checks() -> None:
    """values.production.yaml sets oidc with a placeholder issuer and audience (the deploy guard
    refuses those); nothing else in it fails the backend's production checks."""
    settings = _chart_settings("production")
    assert settings.AUTH_MODE == "oidc"
    assert settings.OIDC_ISSUER
    assert settings.OIDC_AUDIENCE


def test_production_without_its_auth_mode_refuses_to_start_on_auth_alone() -> None:
    """Never anonymous by default: dropping AUTH_MODE fails, and only because of auth."""
    with pytest.raises(ValidationError) as excinfo:
        _chart_settings("production", drop=("AUTH_MODE", "OIDC_ISSUER", "OIDC_AUDIENCE"))
    text = str(excinfo.value)
    assert "AUTH_MODE" in text
    assert "ALLOW_ANONYMOUS" in text
    for other in ("DATABASE_URL", "CORS_", "API_DOCS_URL", "OPENAPI_URL", "TEST_DATABASE_URL"):
        assert other not in text


def test_production_starts_once_an_auth_mode_is_added() -> None:
    settings = _chart_settings("production", AUTH_MODE="gateway", AUTH_PROXY_CIDRS="10.20.0.0/16")
    assert settings.AUTH_MODE == "gateway"


def test_the_chart_configuration_builds_a_postgres_url_from_its_parts() -> None:
    """The backend must not fall back to SQLite: the URL comes from the ConfigMap and the files."""
    url = make_url(_chart_settings("dev").database_url or "")
    assert url.drivername == "postgresql+asyncpg"
    assert (url.username, url.password) == (FAKE_SECRETS["DB_USER"], FAKE_SECRETS["DB_PASSWORD"])
    assert url.host == rendered_config("dev")["DB_HOST"]
    assert url.database == _config("dev")["DB_NAME"]


def test_production_values_do_not_opt_in_to_anonymous() -> None:
    assert "ALLOW_ANONYMOUS" not in _config("production")
