import base64
from unittest.mock import patch, MagicMock

import pytest
from fastapi.testclient import TestClient

from app.main import create_app
from app.models import (
    BridgeHealth,
    HealthResponse,
    HostRoute,
    RoutingHealth,
    VxlanHealth,
    WireGuardHealth,
)


def _auth():
    creds = base64.b64encode(b"admin:secretpass").decode()
    return {"Authorization": f"Basic {creds}"}


@pytest.fixture
def mock_health():
    return HealthResponse(
        hostname="l2vpn-vsi",
        role="vpc",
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
        services={"l2vpn-vsi-bridge": "active", "l2vpn-route-daemon": "active"},
    )


@pytest.fixture
def client(tmp_path, mock_health):
    auth_file = tmp_path / "health-auth.conf"
    auth_file.write_text("admin:secretpass\n")
    conf_file = tmp_path / "l2ext.conf"
    conf_file.write_text("WG_PORT=51820\nWG_LOCAL_IP=172.16.255.1/30\nWG_REMOTE_IP_PLAIN=172.16.255.2\nWG_MTU=1440\nWG_PEER_PUBKEY=abc\nWG_PEER_ENDPOINT=10.134.159.122:51820\nVXLAN_VNI=100\nVXLAN_PORT=4789\nVXLAN_MTU=1350\nBRIDGE_IP=192.168.20.14/24\n")

    app = create_app(config_dir=str(tmp_path), role="vpc",
                      service_names=["l2vpn-vsi-bridge", "l2vpn-route-daemon"])

    with patch("app.routes.health_routes.collect_all", return_value=mock_health):
        yield TestClient(app)


class TestHealthAPI:
    def test_get_health_json(self, client):
        resp = client.get("/api/health", headers=_auth())
        assert resp.status_code == 200
        data = resp.json()
        assert data["role"] == "vpc"
        assert data["overall"] == "healthy"
        assert "wireguard" in data["components"]

    def test_dashboard_html(self, client):
        resp = client.get("/health/dashboard", headers=_auth())
        assert resp.status_code == 200
        assert "text/html" in resp.headers["content-type"]
