# your-service-name — adaptable service template (see wiki/getting-started.md)
"""Settings read a mounted secrets folder (``SECRETS_DIR``); the database URL builds from parts."""

from __future__ import annotations

from typing import TYPE_CHECKING

import pytest
from pydantic import ValidationError
from sqlalchemy.engine import make_url

from app.backend.db.run_migrations import _redact
from app.backend.settings import Settings

if TYPE_CHECKING:
    from pathlib import Path

# Obviously fake; the characters make an unescaped URL unparseable.
PASSWORD = "fake@pw/with:odd#chars-not-real"  # noqa: S105
POSTGRES_URL = "postgresql+asyncpg://app:fake@db.example.test:5432/app"


@pytest.fixture(autouse=True)
def _clean_env(monkeypatch: pytest.MonkeyPatch, tmp_path_factory: pytest.TempPathFactory) -> None:
    """No .env in the working directory (a copy of .env.example) and no field in the env."""
    monkeypatch.chdir(tmp_path_factory.mktemp("cwd"))
    for name in (*Settings.model_fields, "SECRETS_DIR"):
        monkeypatch.delenv(name, raising=False)


def _mount(tmp_path: Path, **files: str) -> Path:
    for name, text in files.items():
        (tmp_path / name).write_text(text)
    return tmp_path


class TestSecretsDir:
    def test_a_field_is_read_from_the_file_of_its_name(
        self, monkeypatch: pytest.MonkeyPatch, tmp_path: Path
    ) -> None:
        mounted = _mount(tmp_path, AUTH_JWT_SECRET="from-file\n")  # noqa: S106
        monkeypatch.setenv("SECRETS_DIR", str(mounted))
        s = Settings()
        assert s.AUTH_JWT_SECRET is not None
        assert s.AUTH_JWT_SECRET.get_secret_value() == "from-file"

    def test_a_kubernetes_secret_volume_layout_is_read(
        self, monkeypatch: pytest.MonkeyPatch, tmp_path: Path
    ) -> None:
        data = tmp_path / "..2026_01_01"
        data.mkdir()
        (data / "DB_USER").write_text("app")
        (tmp_path / "..data").symlink_to(data.name)
        (tmp_path / "DB_USER").symlink_to("..data/DB_USER")
        monkeypatch.setenv("SECRETS_DIR", str(tmp_path))
        assert Settings().DB_USER == "app"

    def test_the_environment_wins_over_the_file(
        self, monkeypatch: pytest.MonkeyPatch, tmp_path: Path
    ) -> None:
        monkeypatch.setenv("SECRETS_DIR", str(_mount(tmp_path, DB_USER="from-file")))
        monkeypatch.setenv("DB_USER", "from-env")
        assert Settings().DB_USER == "from-env"

    def test_a_file_that_is_no_setting_is_ignored(
        self, monkeypatch: pytest.MonkeyPatch, tmp_path: Path
    ) -> None:
        mounted = _mount(tmp_path, STATS_PASS="unused", DB_USER="u")  # noqa: S106
        monkeypatch.setenv("SECRETS_DIR", str(mounted))
        s = Settings()
        assert s.DB_USER == "u"
        assert not hasattr(s, "STATS_PASS")

    def test_unset_changes_nothing(self, tmp_path: Path, caplog: pytest.LogCaptureFixture) -> None:
        _mount(tmp_path, DB_USER="ignored")
        with caplog.at_level("DEBUG"):
            assert Settings().DB_USER is None
        assert not caplog.records

    @pytest.mark.parametrize("kind", ["missing", "file"])
    def test_a_path_that_is_not_a_directory_fails_at_startup(
        self, monkeypatch: pytest.MonkeyPatch, tmp_path: Path, kind: str
    ) -> None:
        target = tmp_path / "nope"
        if kind == "file":
            target.write_text("x")
        monkeypatch.setenv("SECRETS_DIR", str(target))
        with pytest.raises(ValueError, match="SECRETS_DIR"):
            Settings()


class TestDatabaseUrlFromParts:
    def _parts(self, monkeypatch: pytest.MonkeyPatch, **extra: str) -> None:
        for name, value in {
            "DB_HOST": "db.example.test",
            "DB_PORT": "5432",
            "DB_NAME": "app",
            "DB_USER": "app",
            "DB_PASSWORD": PASSWORD,
            **extra,
        }.items():
            monkeypatch.setenv(name, value)

    def test_nothing_set_is_no_url(self) -> None:
        assert Settings().database_url is None

    def test_the_parts_build_an_asyncpg_url_with_the_password_escaped(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        self._parts(monkeypatch)
        url = Settings().database_url
        assert url is not None
        assert PASSWORD not in url
        parsed = make_url(url)
        assert parsed.drivername == "postgresql+asyncpg"
        assert (parsed.host, parsed.port, parsed.database, parsed.username) == (
            "db.example.test",
            5432,
            "app",
            "app",
        )
        assert parsed.password == PASSWORD

    def test_parts_read_from_files(self, monkeypatch: pytest.MonkeyPatch, tmp_path: Path) -> None:
        monkeypatch.setenv("SECRETS_DIR", str(_mount(tmp_path, DB_USER="u", DB_PASSWORD=PASSWORD)))
        monkeypatch.setenv("DB_HOST", "db.example.test")
        monkeypatch.setenv("DB_NAME", "app")
        parsed = make_url(Settings().database_url or "")
        assert (parsed.username, parsed.password) == ("u", PASSWORD)

    def test_no_password_is_no_password_iam_auth(self, monkeypatch: pytest.MonkeyPatch) -> None:
        self._parts(monkeypatch, DB_PASSWORD="")
        parsed = make_url(Settings().database_url or "")
        assert parsed.password is None
        assert parsed.username == "app"

    def test_database_url_beats_the_parts(self, monkeypatch: pytest.MonkeyPatch) -> None:
        self._parts(monkeypatch, DATABASE_URL=POSTGRES_URL)
        assert Settings().database_url == POSTGRES_URL

    def test_test_database_url_beats_both(self, monkeypatch: pytest.MonkeyPatch) -> None:
        self._parts(monkeypatch, DATABASE_URL=POSTGRES_URL, TEST_DATABASE_URL="sqlite:///t.db")
        assert Settings().database_url == "sqlite:///t.db"

    def test_a_non_numeric_port_is_refused(self, monkeypatch: pytest.MonkeyPatch) -> None:
        self._parts(monkeypatch, DB_PORT="abc")
        with pytest.raises(ValidationError, match="DB_PORT"):
            Settings()

    @pytest.mark.parametrize("port", ["0", "65536", "-1"])
    def test_a_port_outside_the_range_is_refused_without_echoing_secrets(
        self, monkeypatch: pytest.MonkeyPatch, port: str
    ) -> None:
        self._parts(monkeypatch, DB_PORT=port)
        with pytest.raises(ValidationError) as excinfo:
            Settings()
        assert "DB_PORT" in str(excinfo.value)
        assert PASSWORD not in str(excinfo.value)

    def test_the_password_is_hidden(self, monkeypatch: pytest.MonkeyPatch) -> None:
        self._parts(monkeypatch)
        s = Settings()
        for text in (repr(s), str(s), repr(s.model_dump())):
            assert PASSWORD not in text

    def test_the_migration_error_redaction_covers_a_parts_built_url(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        self._parts(monkeypatch)
        url = Settings().database_url
        assert PASSWORD not in _redact(f"failed {url} {PASSWORD}", url)


class TestProductionWithParts:
    def _production(self, monkeypatch: pytest.MonkeyPatch, **env: str) -> None:
        for name, value in {
            "ENV": "production",
            "DB_SSLMODE": "verify-full",
            "AUTH_MODE": "gateway",
            "AUTH_PROXY_CIDRS": "10.20.0.0/16",
            "ALLOWED_HOSTS": "api.example.com",
            **env,
        }.items():
            monkeypatch.setenv(name, value)

    def test_a_parts_built_url_satisfies_the_check(self, monkeypatch: pytest.MonkeyPatch) -> None:
        self._production(monkeypatch, DB_HOST="db.example.test", DB_NAME="app", DB_USER="app")
        assert Settings().database_url is not None

    def test_the_cloud_sql_proxy_path_from_parts_is_accepted(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        """Loopback host, no password (IAM), the proxy's plaintext hop: what the chart renders."""
        self._production(
            monkeypatch,
            DB_HOST="127.0.0.1",
            DB_PORT="5432",
            DB_NAME="app",
            DB_USER="sa@project.iam",
            DB_SSLMODE="disable",
        )
        url = make_url(Settings().database_url or "")
        assert (url.host, url.password, url.username) == ("127.0.0.1", None, "sa@project.iam")

    def test_an_unverified_hop_to_a_remote_host_is_still_refused(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        self._production(
            monkeypatch, DB_HOST="db.example.test", DB_NAME="app", DB_SSLMODE="require"
        )
        with pytest.raises(ValidationError, match="DB_SSLMODE"):
            Settings()

    def test_no_url_and_no_host_is_still_refused(self, monkeypatch: pytest.MonkeyPatch) -> None:
        self._production(monkeypatch)
        with pytest.raises(ValidationError, match="DATABASE_URL"):
            Settings()

    def test_the_tls_check_sees_the_parts_host(self, monkeypatch: pytest.MonkeyPatch) -> None:
        self._production(
            monkeypatch, DB_HOST="db.example.test", DB_NAME="app", DB_SSLMODE="disable"
        )
        with pytest.raises(ValidationError, match="DB_SSLMODE"):
            Settings()

    def test_a_test_url_cannot_stand_in_for_the_parts(
        self, monkeypatch: pytest.MonkeyPatch
    ) -> None:
        self._production(monkeypatch, TEST_DATABASE_URL=POSTGRES_URL)
        with pytest.raises(ValidationError, match="DATABASE_URL"):
            Settings()
