from __future__ import annotations

import subprocess
from pathlib import Path


class RollbackManager:
    def __init__(self, config_dir: str = "/etc/l2ext", timeout: int = 60):
        self.config_dir = Path(config_dir)
        self.timeout = timeout
        self.confirmed_path = self.config_dir / "config-confirmed"
        self.backup_path = self.config_dir / "config-backup.json"
        self.watchdog_script = "/usr/local/bin/l2vpn-rollback-watchdog.sh"

    def start_watchdog(self) -> None:
        self.clear_confirmed()
        subprocess.run(
            [
                "systemd-run",
                "--unit=l2vpn-rollback-watchdog",
                f"--on-active={self.timeout}s",
                "--description=L2VPN config rollback watchdog",
                self.watchdog_script,
            ],
            check=True,
        )

    def confirm(self) -> None:
        self.confirmed_path.touch()

    def clear_confirmed(self) -> None:
        if self.confirmed_path.exists():
            self.confirmed_path.unlink()

    def is_pending(self) -> bool:
        return self.backup_path.exists() and not self.confirmed_path.exists()
