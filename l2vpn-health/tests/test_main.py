import base64
from unittest.mock import patch, MagicMock

import pytest
from fastapi.testclient import TestClient

from app.main import create_app
from app.models import HealthResponse, RoutingHealth


@pytest.fixture
def app(tmp_path):
    auth_file = tmp_path / "health-auth.conf"
    auth_file.write_text("admin:secretpass\n")

    conf_file = tmp_path / "l2ext.conf"
    conf_file.write_text(
        "WG_PORT=51820\n"
        "WG_LOCAL_IP=172.16.255.1/30\n"
        "WG_REMOTE_IP_PLAIN=172.16.255.2\n"
        "WG_LOCAL_IP_PLAIN=172.16.255.1\n"
        "WG_MTU=1440\n"
        "WG_PEER_PUBKEY=abc123\n"
        "WG_PEER_ENDPOINT=10.134.159.122:51820\n"
        "VXLAN_VNI=100\n"
        "VXLAN_PORT=4789\n"
        "VXLAN_MTU=1350\n"
        "BRIDGE_IP=192.168.20.14/24\n"
    )
    return create_app(
        config_dir=str(tmp_path),
        role="vpc",
        service_names=["l2vpn-vsi-bridge", "l2vpn-route-daemon"],
    )


@pytest.fixture
def client(app):
    return TestClient(app)


def _auth_header(user="admin", password="secretpass"):
    creds = base64.b64encode(f"{user}:{password}".encode()).decode()
    return {"Authorization": f"Basic {creds}"}


class TestAuth:
    def test_no_auth_returns_401(self, client):
        resp = client.get("/api/health")
        assert resp.status_code == 401

    def test_wrong_password_returns_401(self, client):
        resp = client.get("/api/health", headers=_auth_header("admin", "wrong"))
        assert resp.status_code == 401

    def test_valid_auth_passes(self, client):
        mock_health = HealthResponse(
            role="vpc",
            components={"routing": RoutingHealth(host_routes=[])},
            services={},
        )
        with patch("app.routes.health_routes.collect_all", return_value=mock_health):
            resp = client.get("/api/health", headers=_auth_header())
        assert resp.status_code == 200


class TestAppFactory:
    def test_creates_app(self, app):
        assert app is not None

    def test_docs_endpoint(self, client):
        resp = client.get("/docs")
        assert resp.status_code == 200
