import pytest
from app.models import (
    WireGuardHealth,
    VxlanHealth,
    BridgeHealth,
    RoutingHealth,
    HealthResponse,
    WireGuardConfig,
    VxlanConfig,
    BridgeConfig,
    RouteDaemonConfig,
    ConfigResponse,
    ConfigDiff,
    HostRoute,
)


class TestHealthModels:
    def test_wireguard_healthy(self):
        wg = WireGuardHealth(
            interface="wg0",
            peer_endpoint="10.134.159.122:51820",
            last_handshake_secs=12,
            tx_bytes=1048576,
            rx_bytes=2097152,
        )
        assert wg.status == "healthy"

    def test_wireguard_degraded_stale_handshake(self):
        wg = WireGuardHealth(
            interface="wg0",
            peer_endpoint="10.134.159.122:51820",
            last_handshake_secs=200,
            tx_bytes=100,
            rx_bytes=100,
        )
        assert wg.status == "degraded"

    def test_vxlan_healthy(self):
        vx = VxlanHealth(
            interface="vxlan0",
            vni=100,
            remote_ip="172.16.255.2",
            neigh_suppress=True,
        )
        assert vx.status == "healthy"

    def test_vxlan_degraded_no_neigh_suppress(self):
        vx = VxlanHealth(
            interface="vxlan0",
            vni=100,
            remote_ip="172.16.255.2",
            neigh_suppress=False,
        )
        assert vx.status == "degraded"

    def test_bridge_healthy(self):
        br = BridgeHealth(
            interface="br0",
            mac="02:00:04:00:05:06",
            operstate="up",
            ports=["ens3", "vxlan0"],
            fdb_dynamic_count=4,
        )
        assert br.status == "healthy"

    def test_bridge_degraded_low_fdb(self):
        br = BridgeHealth(
            interface="br0",
            mac="02:00:04:00:05:06",
            operstate="up",
            ports=["ens3", "vxlan0"],
            fdb_dynamic_count=1,
        )
        assert br.status == "degraded"

    def test_bridge_down_not_up(self):
        br = BridgeHealth(
            interface="br0",
            mac="02:00:04:00:05:06",
            operstate="down",
            ports=["ens3", "vxlan0"],
            fdb_dynamic_count=4,
        )
        assert br.status == "down"

    def test_routing_healthy(self):
        rt = RoutingHealth(
            host_routes=[
                HostRoute(dest="192.168.10.50/32", via="192.168.10.253"),
            ]
        )
        assert rt.status == "healthy"

    def test_routing_empty(self):
        rt = RoutingHealth(host_routes=[])
        assert rt.status == "degraded"

    def test_overall_healthy(self):
        resp = HealthResponse(
            hostname="l2vpn-vsi",
            role="vpc",
            components={
                "wireguard": WireGuardHealth(
                    interface="wg0",
                    peer_endpoint="10.134.159.122:51820",
                    last_handshake_secs=12,
                    tx_bytes=1000,
                    rx_bytes=2000,
                ),
                "vxlan": VxlanHealth(
                    interface="vxlan0", vni=100,
                    remote_ip="172.16.255.2", neigh_suppress=True,
                ),
                "bridge": BridgeHealth(
                    interface="br0", mac="02:00:04:00:05:06",
                    operstate="up", ports=["ens3", "vxlan0"],
                    fdb_dynamic_count=4,
                ),
                "routing": RoutingHealth(
                    host_routes=[HostRoute(dest="192.168.10.50/32", via="192.168.10.253")],
                ),
            },
            services={"l2vpn-vsi-bridge": "active", "l2vpn-route-daemon": "active"},
        )
        assert resp.overall == "healthy"

    def test_overall_degraded_when_component_degraded(self):
        resp = HealthResponse(
            hostname="l2vpn-vsi",
            role="vpc",
            components={
                "wireguard": WireGuardHealth(
                    interface="wg0",
                    peer_endpoint="10.134.159.122:51820",
                    last_handshake_secs=200,
                    tx_bytes=100, rx_bytes=100,
                ),
                "vxlan": VxlanHealth(
                    interface="vxlan0", vni=100,
                    remote_ip="172.16.255.2", neigh_suppress=True,
                ),
                "bridge": BridgeHealth(
                    interface="br0", mac="02:00:04:00:05:06",
                    operstate="up", ports=["ens3", "vxlan0"],
                    fdb_dynamic_count=4,
                ),
                "routing": RoutingHealth(
                    host_routes=[HostRoute(dest="192.168.10.50/32", via="192.168.10.253")],
                ),
            },
            services={"l2vpn-vsi-bridge": "active"},
        )
        assert resp.overall == "degraded"

    def test_overall_down_when_component_down(self):
        resp = HealthResponse(
            hostname="l2vpn-vsi",
            role="vpc",
            components={
                "wireguard": WireGuardHealth(
                    interface="wg0",
                    peer_endpoint="10.134.159.122:51820",
                    last_handshake_secs=12,
                    tx_bytes=100, rx_bytes=100,
                ),
                "vxlan": VxlanHealth(
                    interface="vxlan0", vni=100,
                    remote_ip="172.16.255.2", neigh_suppress=True,
                ),
                "bridge": BridgeHealth(
                    interface="br0", mac="02:00:04:00:05:06",
                    operstate="down", ports=["ens3"],
                    fdb_dynamic_count=0,
                ),
                "routing": RoutingHealth(host_routes=[]),
            },
            services={"l2vpn-vsi-bridge": "failed"},
        )
        assert resp.overall == "down"

    def test_overall_down_service_inactive(self):
        resp = HealthResponse(
            hostname="l2vpn-vsi",
            role="vpc",
            components={
                "wireguard": WireGuardHealth(
                    interface="wg0",
                    peer_endpoint="10.134.159.122:51820",
                    last_handshake_secs=12,
                    tx_bytes=100, rx_bytes=100,
                ),
                "vxlan": VxlanHealth(
                    interface="vxlan0", vni=100,
                    remote_ip="172.16.255.2", neigh_suppress=True,
                ),
                "bridge": BridgeHealth(
                    interface="br0", mac="02:00:04:00:05:06",
                    operstate="up", ports=["ens3", "vxlan0"],
                    fdb_dynamic_count=4,
                ),
                "routing": RoutingHealth(
                    host_routes=[HostRoute(dest="192.168.10.50/32", via="192.168.10.253")],
                ),
            },
            services={"l2vpn-vsi-bridge": "inactive"},
        )
        assert resp.overall == "degraded"


class TestConfigModels:
    def test_wireguard_config(self):
        wg = WireGuardConfig(
            port=51820,
            local_ip="172.16.255.1/30",
            peer_endpoint="10.134.159.122:51820",
            peer_public_key="abc123",
            persistent_keepalive=25,
            mtu=1440,
        )
        assert wg.port == 51820

    def test_config_response(self):
        cfg = ConfigResponse(
            wireguard=WireGuardConfig(
                port=51820, local_ip="172.16.255.1/30",
                peer_endpoint="10.134.159.122:51820",
                peer_public_key="abc123", persistent_keepalive=25, mtu=1440,
            ),
            vxlan=VxlanConfig(vni=100, port=4789, remote_ip="172.16.255.2", mtu=1350),
            bridge=BridgeConfig(interface="br0", ip="192.168.20.14/24", mac_source="vni"),
            route_daemon=RouteDaemonConfig(
                poll_interval=60, subnet_a_id="0717-xxxx", gateway="192.168.10.253",
            ),
        )
        assert cfg.wireguard.port == 51820
        assert cfg.route_daemon is not None

    def test_config_response_no_route_daemon(self):
        cfg = ConfigResponse(
            wireguard=WireGuardConfig(
                port=51820, local_ip="172.16.255.2/30",
                peer_endpoint="192.168.20.14:51820",
                peer_public_key="xyz789", persistent_keepalive=25, mtu=1440,
            ),
            vxlan=VxlanConfig(vni=100, port=4789, remote_ip="172.16.255.1", mtu=1350),
            bridge=BridgeConfig(interface="br0", ip="192.168.10.253/24", mac_source="ens224"),
            route_daemon=None,
        )
        assert cfg.route_daemon is None

    def test_config_diff(self):
        diff = ConfigDiff(
            field="wireguard.mtu",
            old_value="1440",
            new_value="1400",
        )
        assert diff.field == "wireguard.mtu"
