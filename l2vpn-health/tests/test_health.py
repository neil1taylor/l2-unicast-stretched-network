import subprocess
from unittest.mock import MagicMock, call

import pytest

from app.health import (
    collect_wireguard,
    collect_vxlan,
    collect_bridge,
    collect_routing,
    collect_services,
    collect_all,
)
from app.models import WireGuardHealth, VxlanHealth, BridgeHealth, RoutingHealth


class TestCollectWireGuard:
    def test_healthy(self, mock_run):
        mock_run.side_effect = [
            MagicMock(
                returncode=0,
                stdout="wg0\tprivkey\t51820\toff\n"
                       "peerpub\t(none)\t10.134.159.122:51820\t172.16.255.2/32,192.168.10.0/24\t"
                       "1712234400\t2097152\t1048576\t25\n",
            ),
        ]
        import time
        with pytest.MonkeyPatch.context() as m:
            m.setattr(time, "time", lambda: 1712234412.0)
            result = collect_wireguard()

        assert isinstance(result, WireGuardHealth)
        assert result.interface == "wg0"
        assert result.peer_endpoint == "10.134.159.122:51820"
        assert result.last_handshake_secs == 12
        assert result.tx_bytes == 1048576
        assert result.rx_bytes == 2097152
        assert result.status == "healthy"

    def test_no_interface(self, mock_run):
        mock_run.side_effect = [
            MagicMock(returncode=1, stdout="", stderr="No such device"),
        ]
        result = collect_wireguard()
        assert result is None


class TestCollectVxlan:
    def test_healthy(self, mock_run):
        mock_run.side_effect = [
            MagicMock(
                returncode=0,
                stdout=(
                    "5: vxlan0: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1350 state UNKNOWN\n"
                    "    link/ether 02:00:04:00:05:06 brd ff:ff:ff:ff:ff:ff\n"
                    "    vxlan id 100 remote 172.16.255.2 local 172.16.255.1 srcport 0 0 dstport 4789\n"
                ),
            ),
            MagicMock(
                returncode=0,
                stdout="5: vxlan0: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1350 master br0 state forwarding\n"
                       "    neigh_suppress on\n",
            ),
        ]
        result = collect_vxlan()
        assert isinstance(result, VxlanHealth)
        assert result.vni == 100
        assert result.remote_ip == "172.16.255.2"
        assert result.neigh_suppress is True
        assert result.status == "healthy"


class TestCollectBridge:
    def test_healthy(self, mock_run):
        mock_run.side_effect = [
            MagicMock(
                returncode=0,
                stdout="4: br0: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1350 state UP\n"
                       "    link/ether 02:00:04:00:05:06 brd ff:ff:ff:ff:ff:ff\n",
            ),
            MagicMock(
                returncode=0,
                stdout="2: ens3: <BROADCAST,MULTICAST,UP,LOWER_UP> master br0\n"
                       "5: vxlan0: <BROADCAST,MULTICAST,UP,LOWER_UP> master br0\n",
            ),
            MagicMock(
                returncode=0,
                stdout="aa:bb:cc:dd:ee:01 dev vxlan0 master br0\n"
                       "aa:bb:cc:dd:ee:02 dev vxlan0 master br0\n"
                       "aa:bb:cc:dd:ee:03 dev vxlan0 master br0\n"
                       "aa:bb:cc:dd:ee:04 dev vxlan0 master br0\n"
                       "33:33:00:00:00:01 dev ens3 master br0 permanent\n"
                       "00:00:00:00:00:00 dev vxlan0 master br0 permanent dst 172.16.255.2\n",
            ),
        ]
        result = collect_bridge()
        assert isinstance(result, BridgeHealth)
        assert result.operstate == "UP"
        assert result.ports == ["ens3", "vxlan0"]
        assert result.fdb_dynamic_count == 4
        assert result.status == "healthy"


class TestCollectRouting:
    def test_has_routes(self, mock_run):
        mock_run.side_effect = [
            MagicMock(
                returncode=0,
                stdout=(
                    "default via 192.168.20.1 dev br0\n"
                    "192.168.10.50 via 192.168.10.253 dev br0\n"
                    "192.168.10.60 via 192.168.10.253 dev br0\n"
                    "192.168.20.0/24 dev br0 proto kernel scope link src 192.168.20.14\n"
                ),
            ),
        ]
        result = collect_routing()
        assert isinstance(result, RoutingHealth)
        assert len(result.host_routes) == 2
        assert result.host_routes[0].dest == "192.168.10.50"
        assert result.host_routes[0].via == "192.168.10.253"
        assert result.status == "healthy"


class TestCollectServices:
    def test_active_services(self, mock_run):
        mock_run.side_effect = [
            MagicMock(returncode=0, stdout="active\n"),
            MagicMock(returncode=0, stdout="active\n"),
        ]
        result = collect_services(["l2vpn-vsi-bridge", "l2vpn-route-daemon"])
        assert result == {
            "l2vpn-vsi-bridge": "active",
            "l2vpn-route-daemon": "active",
        }

    def test_failed_service(self, mock_run):
        mock_run.side_effect = [
            MagicMock(returncode=0, stdout="active\n"),
            MagicMock(returncode=3, stdout="failed\n"),
        ]
        result = collect_services(["l2vpn-vsi-bridge", "l2vpn-route-daemon"])
        assert result["l2vpn-route-daemon"] == "failed"
