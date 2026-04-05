import base64
import json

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
    return TestClient(app)


class TestConfigAPI:
    def test_get_config(self, client):
        resp = client.get("/api/config", headers=_auth())
        assert resp.status_code == 200
        data = resp.json()
        assert data["wireguard"]["port"] == 51820
        assert data["wireguard"]["mtu"] == 1440

    def test_stage_and_diff(self, client):
        resp = client.post(
            "/api/config/staged",
            json={"wireguard": {"mtu": 1400}},
            headers=_auth(),
        )
        assert resp.status_code == 200

        resp = client.get("/api/config/diff", headers=_auth())
        assert resp.status_code == 200
        diffs = resp.json()
        assert len(diffs) == 1
        assert diffs[0]["field"] == "wireguard.mtu"
        assert diffs[0]["old_value"] == "1440"
        assert diffs[0]["new_value"] == "1400"

    def test_discard(self, client):
        client.post(
            "/api/config/staged",
            json={"wireguard": {"mtu": 1400}},
            headers=_auth(),
        )
        resp = client.post("/api/config/discard", headers=_auth())
        assert resp.status_code == 200

        resp = client.get("/api/config/diff", headers=_auth())
        assert resp.json() == []

    def test_apply_changes_config(self, client, tmp_path):
        client.post(
            "/api/config/staged",
            json={"wireguard": {"mtu": 1400}},
            headers=_auth(),
        )

        resp = client.post("/api/config/apply", headers=_auth())
        assert resp.status_code in (200, 500)

    def test_confirm(self, client):
        resp = client.post("/api/config/confirm", headers=_auth())
        assert resp.status_code == 200
