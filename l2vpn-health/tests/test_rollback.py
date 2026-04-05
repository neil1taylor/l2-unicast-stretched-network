from pathlib import Path
from unittest.mock import patch, MagicMock

import pytest

from app.rollback import RollbackManager


@pytest.fixture
def rollback_mgr(tmp_path):
    return RollbackManager(config_dir=str(tmp_path), timeout=60)


class TestRollbackManager:
    def test_start_watchdog(self, rollback_mgr):
        with patch("app.rollback.subprocess.run") as mock_run:
            mock_run.return_value = MagicMock(returncode=0)
            rollback_mgr.start_watchdog()
            mock_run.assert_called_once()
            args = mock_run.call_args[0][0]
            assert "systemd-run" in args
            assert "--on-active=60s" in args

    def test_confirm_creates_file(self, rollback_mgr, tmp_path):
        rollback_mgr.confirm()
        assert (tmp_path / "config-confirmed").exists()

    def test_clear_confirmed_removes_file(self, rollback_mgr, tmp_path):
        (tmp_path / "config-confirmed").touch()
        rollback_mgr.clear_confirmed()
        assert not (tmp_path / "config-confirmed").exists()

    def test_clear_confirmed_noop_if_missing(self, rollback_mgr, tmp_path):
        rollback_mgr.clear_confirmed()
        assert not (tmp_path / "config-confirmed").exists()

    def test_is_pending(self, rollback_mgr, tmp_path):
        assert not rollback_mgr.is_pending()
        (tmp_path / "config-backup.json").write_text("{}")
        assert rollback_mgr.is_pending()
        (tmp_path / "config-confirmed").touch()
        assert not rollback_mgr.is_pending()
