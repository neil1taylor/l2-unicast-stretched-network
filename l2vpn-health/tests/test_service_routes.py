import base64
from unittest.mock import patch, MagicMock

import pytest
from fastapi.testclient import TestClient

from app.main import create_app


def _auth():
    creds = base64.b64encode(b"admin:secretpass").decode()
    return {"Authorization": f"Basic {creds}"}


@pytest.fixture
def client(tmp_path):
    auth_file = tmp_path / "health-auth.conf"
    auth_file.write_text("admin:secretpass\n")
    conf_file = tmp_path / "l2ext.conf"
    conf_file.write_text("WG_PORT=51820\nWG_LOCAL_IP=172.16.255.1/30\nWG_REMOTE_IP_PLAIN=172.16.255.2\nWG_MTU=1440\nWG_PEER_PUBKEY=abc\nWG_PEER_ENDPOINT=10.134.159.122:51820\nVXLAN_VNI=100\nVXLAN_PORT=4789\nVXLAN_MTU=1350\nBRIDGE_IP=192.168.20.14/24\n")
    app = create_app(config_dir=str(tmp_path), role="vpc",
                      service_names=["l2vpn-vsi-bridge", "l2vpn-route-daemon"])
    return TestClient(app)


class TestServiceRoutes:
    @patch("app.routes.service_routes.subprocess.run")
    def test_restart_service(self, mock_run, client):
        mock_run.return_value = MagicMock(returncode=0)
        resp = client.post("/api/services/l2vpn-vsi-bridge/restart", headers=_auth())
        assert resp.status_code == 200
        mock_run.assert_called_once_with(
            ["sudo", "systemctl", "restart", "l2vpn-vsi-bridge"],
            capture_output=True, text=True, timeout=30,
        )

    def test_restart_unknown_service_rejected(self, client):
        resp = client.post("/api/services/sshd/restart", headers=_auth())
        assert resp.status_code == 403

    @patch("app.routes.service_routes.subprocess.run")
    def test_get_logs(self, mock_run, client):
        mock_run.return_value = MagicMock(
            returncode=0, stdout="Apr 04 12:00:00 host l2vpn[1]: started\n",
        )
        resp = client.get("/api/services/l2vpn-vsi-bridge/logs?lines=10", headers=_auth())
        assert resp.status_code == 200
        assert "started" in resp.json()["logs"]

    @patch("app.routes.service_routes.subprocess.run")
    def test_rekey_wireguard(self, mock_run, client):
        mock_run.side_effect = [
            MagicMock(returncode=0),  # wg genkey
            MagicMock(returncode=0, stdout="newpubkey123\n"),  # wg pubkey
        ]
        resp = client.post("/api/wireguard/rekey", headers=_auth())
        assert resp.status_code == 200
        data = resp.json()
        assert "public_key" in data
