import base64
from unittest.mock import patch, AsyncMock, MagicMock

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


def _mock_health(role="vpc", hostname="l2vpn-vsi"):
    return HealthResponse(
        hostname=hostname, role=role,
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
def client(tmp_path):
    auth_file = tmp_path / "health-auth.conf"
    auth_file.write_text("admin:secretpass\n")
    conf_file = tmp_path / "l2ext.conf"
    conf_file.write_text("WG_PORT=51820\nWG_LOCAL_IP=172.16.255.1/30\nWG_REMOTE_IP_PLAIN=172.16.255.2\nWG_MTU=1440\nWG_PEER_PUBKEY=abc\nWG_PEER_ENDPOINT=10.134.159.122:51820\nVXLAN_VNI=100\nVXLAN_PORT=4789\nVXLAN_MTU=1350\nBRIDGE_IP=192.168.20.14/24\n")
    app = create_app(
        config_dir=str(tmp_path), role="vpc",
        service_names=["l2vpn-vsi-bridge"],
        vmware_api_url="https://172.16.255.2",
    )
    return TestClient(app)


class TestAggregator:
    @patch("app.routes.aggregator_routes.collect_all")
    @patch("app.routes.aggregator_routes.httpx.AsyncClient")
    def test_health_all_both_healthy(self, mock_client_cls, mock_collect, client):
        mock_collect.return_value = _mock_health("vpc", "l2vpn-vsi")

        vmware_health = _mock_health("vmware", "l2vpn-host")
        mock_instance = AsyncMock()
        mock_instance.__aenter__ = AsyncMock(return_value=mock_instance)
        mock_instance.__aexit__ = AsyncMock(return_value=False)
        mock_resp = MagicMock()
        mock_resp.status_code = 200
        mock_resp.json.return_value = vmware_health.model_dump()
        mock_instance.get = AsyncMock(return_value=mock_resp)
        mock_client_cls.return_value = mock_instance

        resp = client.get("/api/health/all", headers=_auth())
        assert resp.status_code == 200
        data = resp.json()
        assert "vpc" in data
        assert "vmware" in data
        assert data["vpc"]["overall"] == "healthy"
        assert data["vmware"]["overall"] == "healthy"

    @patch("app.routes.aggregator_routes.collect_all")
    @patch("app.routes.aggregator_routes.httpx.AsyncClient")
    def test_health_all_vmware_unreachable(self, mock_client_cls, mock_collect, client):
        mock_collect.return_value = _mock_health("vpc", "l2vpn-vsi")

        mock_instance = AsyncMock()
        mock_instance.__aenter__ = AsyncMock(return_value=mock_instance)
        mock_instance.__aexit__ = AsyncMock(return_value=False)
        mock_instance.get = AsyncMock(side_effect=Exception("Connection refused"))
        mock_client_cls.return_value = mock_instance

        resp = client.get("/api/health/all", headers=_auth())
        assert resp.status_code == 200
        data = resp.json()
        assert data["vmware"]["overall"] == "unreachable"
        assert "error" in data["vmware"]
