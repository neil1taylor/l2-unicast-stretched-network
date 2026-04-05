"""Integration test: full stage-diff-apply-confirm flow using TestClient."""
import base64
from unittest.mock import patch, MagicMock

import pytest
from fastapi.testclient import TestClient

from app.main import create_app
from app.models import (
    BridgeHealth, HealthResponse, HostRoute,
    RoutingHealth, VxlanHealth, WireGuardHealth,
)


def _auth():
    creds = base64.b64encode(b"admin:secretpass").decode()
    return {"Authorization": f"Basic {creds}"}


def _mock_health():
    return HealthResponse(
        hostname="l2vpn-vsi", role="vpc",
        components={
            "wireguard": WireGuardHealth(
                interface="wg0", peer_endpoint="10.134.159.122:51820",
                last_handshake_secs=12, tx_bytes=1000, rx_bytes=2000,
            ),
            "vxlan": VxlanHealth(
                interface="vxlan0", vni=100,
                remote_ip="172.16.255.2", neigh_suppress=True,
            ),
            "bridge": BridgeHealth(
                interface="br0", mac="02:00:04:00:05:06",
                operstate="up", ports=["ens3", "vxlan0"], fdb_dynamic_count=4,
            ),
            "routing": RoutingHealth(
                host_routes=[HostRoute(dest="192.168.10.50/32", via="192.168.10.253")],
            ),
        },
        services={"l2vpn-vsi-bridge": "active"},
    )


@pytest.fixture
def setup(tmp_path):
    auth_file = tmp_path / "health-auth.conf"
    auth_file.write_text("admin:secretpass\n")
    conf_file = tmp_path / "l2ext.conf"
    conf_file.write_text(
        "WG_PORT=51820\n"
        "WG_LOCAL_IP=172.16.255.1/30\n"
        "WG_REMOTE_IP_PLAIN=172.16.255.2\n"
        "WG_MTU=1440\n"
        "WG_PEER_PUBKEY=abc123\n"
        "WG_PEER_ENDPOINT=10.134.159.122:51820\n"
        "VXLAN_VNI=100\n"
        "VXLAN_PORT=4789\n"
        "VXLAN_MTU=1350\n"
        "BRIDGE_IP=192.168.20.14/24\n"
    )
    app = create_app(config_dir=str(tmp_path), role="vpc",
                      service_names=["l2vpn-vsi-bridge"])
    return TestClient(app), tmp_path


class TestIntegrationFlow:
    def test_full_config_flow(self, setup):
        client, tmp_path = setup

        # 1. Read current config
        resp = client.get("/api/config", headers=_auth())
        assert resp.status_code == 200
        assert resp.json()["wireguard"]["mtu"] == 1440

        # 2. Stage a change
        resp = client.post(
            "/api/config/staged",
            json={"wireguard": {"mtu": 1400}},
            headers=_auth(),
        )
        assert resp.status_code == 200

        # 3. Check diff
        resp = client.get("/api/config/diff", headers=_auth())
        assert resp.status_code == 200
        diffs = resp.json()
        assert len(diffs) == 1
        assert diffs[0]["new_value"] == "1400"

        # 4. Apply (mock systemd calls)
        with patch("app.routes.config_routes.subprocess.run") as mock_run, \
             patch("app.rollback.subprocess.run") as mock_rb_run:
            mock_run.return_value = MagicMock(returncode=0)
            mock_rb_run.return_value = MagicMock(returncode=0)

            resp = client.post("/api/config/apply", headers=_auth())
            assert resp.status_code == 200

        # 5. Verify config changed
        resp = client.get("/api/config", headers=_auth())
        assert resp.json()["wireguard"]["mtu"] == 1400

        # 6. Confirm
        resp = client.post("/api/config/confirm", headers=_auth())
        assert resp.status_code == 200

        # 7. Verify confirmed file exists
        assert (tmp_path / "config-confirmed").exists()

    def test_discard_flow(self, setup):
        client, tmp_path = setup

        # Stage then discard
        client.post(
            "/api/config/staged",
            json={"vxlan": {"mtu": 1300}},
            headers=_auth(),
        )
        client.post("/api/config/discard", headers=_auth())

        # Config unchanged
        resp = client.get("/api/config", headers=_auth())
        assert resp.json()["vxlan"]["mtu"] == 1350

        # No staged file
        assert not (tmp_path / "staged-config.json").exists()

    @patch("app.routes.health_routes.collect_all")
    def test_health_endpoint(self, mock_collect, setup):
        client, _ = setup
        mock_collect.return_value = _mock_health()

        resp = client.get("/api/health", headers=_auth())
        assert resp.status_code == 200
        data = resp.json()
        assert data["overall"] == "healthy"
        assert data["role"] == "vpc"
