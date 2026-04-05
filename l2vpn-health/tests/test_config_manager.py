import json
import pytest
from pathlib import Path

from app.config_manager import ConfigManager
from app.models import ConfigResponse, ConfigDiff


@pytest.fixture
def config_dir(tmp_path):
    """Create a temp directory with a valid l2ext.conf."""
    conf = tmp_path / "l2ext.conf"
    conf.write_text(
        "IFACE=ens3\n"
        "WG_PORT=51820\n"
        "WG_LOCAL_IP=172.16.255.1/30\n"
        "WG_REMOTE_IP_PLAIN=172.16.255.2\n"
        "WG_LOCAL_IP_PLAIN=172.16.255.1\n"
        "WG_MTU=1440\n"
        "WG_PEER_PUBKEY=abc123pubkey\n"
        "WG_PEER_ENDPOINT=10.134.159.122:51820\n"
        'WG_PEER_ALLOWED=172.16.255.2/32,192.168.10.0/24,192.168.20.0/24\n'
        "VXLAN_VNI=100\n"
        "VXLAN_PORT=4789\n"
        "VXLAN_MTU=1350\n"
        "UNDERLAY_MTU=1500\n"
        "BRIDGE_IP=192.168.20.14/24\n"
        "BRIDGE_OVERLAY_IP=192.168.10.254/24\n"
        "GATEWAY=192.168.10.1\n"
    )
    return tmp_path


@pytest.fixture
def manager(config_dir):
    return ConfigManager(config_dir=str(config_dir))


class TestReadConfig:
    def test_read_config(self, manager):
        cfg = manager.read_config()
        assert isinstance(cfg, ConfigResponse)
        assert cfg.wireguard.port == 51820
        assert cfg.wireguard.local_ip == "172.16.255.1/30"
        assert cfg.wireguard.peer_endpoint == "10.134.159.122:51820"
        assert cfg.wireguard.mtu == 1440
        assert cfg.vxlan.vni == 100
        assert cfg.vxlan.remote_ip == "172.16.255.2"
        assert cfg.bridge.ip == "192.168.20.14/24"

    def test_read_config_with_route_daemon(self, config_dir):
        daemon_conf = config_dir / "l2vpn-route-daemon.conf"
        daemon_conf.write_text(
            "POLL_INTERVAL=60\n"
            "SUBNET_A_ID=0717-xxxx\n"
            "GATEWAY=192.168.10.253\n"
        )
        mgr = ConfigManager(config_dir=str(config_dir))
        cfg = mgr.read_config()
        assert cfg.route_daemon is not None
        assert cfg.route_daemon.poll_interval == 60

    def test_read_config_no_route_daemon(self, manager):
        cfg = manager.read_config()
        assert cfg.route_daemon is None


class TestStageAndDiff:
    def test_stage_config(self, manager, config_dir):
        manager.stage({"wireguard": {"mtu": 1400}})
        staged_path = config_dir / "staged-config.json"
        assert staged_path.exists()
        staged = json.loads(staged_path.read_text())
        assert staged["wireguard"]["mtu"] == 1400

    def test_diff_config(self, manager):
        manager.stage({"wireguard": {"mtu": 1400}, "vxlan": {"mtu": 1310}})
        diffs = manager.diff()
        assert len(diffs) == 2
        mtu_diff = next(d for d in diffs if d.field == "wireguard.mtu")
        assert mtu_diff.old_value == "1440"
        assert mtu_diff.new_value == "1400"

    def test_discard(self, manager, config_dir):
        manager.stage({"wireguard": {"mtu": 1400}})
        manager.discard()
        staged_path = config_dir / "staged-config.json"
        assert not staged_path.exists()

    def test_diff_empty_when_no_staged(self, manager):
        diffs = manager.diff()
        assert diffs == []


class TestBackupAndRestore:
    def test_backup_and_restore(self, manager, config_dir):
        original_cfg = manager.read_config()
        manager.backup()
        backup_path = config_dir / "config-backup.json"
        assert backup_path.exists()

        conf = config_dir / "l2ext.conf"
        text = conf.read_text().replace("WG_MTU=1440", "WG_MTU=1400")
        conf.write_text(text)
        assert manager.read_config().wireguard.mtu == 1400

        manager.restore()
        restored_cfg = manager.read_config()
        assert restored_cfg.wireguard.mtu == 1440

    def test_apply_writes_changes(self, manager, config_dir):
        manager.stage({"wireguard": {"mtu": 1400}})
        manager.apply_staged()
        cfg = manager.read_config()
        assert cfg.wireguard.mtu == 1400

        conf = config_dir / "l2ext.conf"
        assert "WG_MTU=1400" in conf.read_text()
