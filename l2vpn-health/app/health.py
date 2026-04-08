from __future__ import annotations

import re
import subprocess
import time
from typing import Optional

from app.models import (
    BridgeHealth,
    HealthResponse,
    HostRoute,
    RoutingHealth,
    VxlanHealth,
    WireGuardHealth,
)


def _run(args: list[str], timeout: int = 10) -> subprocess.CompletedProcess:
    return subprocess.run(
        args, capture_output=True, text=True, timeout=timeout,
    )


def collect_wireguard() -> Optional[WireGuardHealth]:
    result = _run(["wg", "show", "wg0", "dump"])
    if result.returncode != 0:
        return None

    lines = result.stdout.strip().split("\n")
    if len(lines) < 2:
        return None

    peer_line = lines[1].split("\t")
    endpoint = peer_line[2]
    latest_handshake = int(peer_line[4])
    rx_bytes = int(peer_line[5])
    tx_bytes = int(peer_line[6])
    handshake_age = int(time.time()) - latest_handshake

    return WireGuardHealth(
        interface="wg0",
        peer_endpoint=endpoint,
        last_handshake_secs=handshake_age,
        tx_bytes=tx_bytes,
        rx_bytes=rx_bytes,
    )


def collect_vxlan() -> Optional[VxlanHealth]:
    result = _run(["ip", "-d", "link", "show", "vxlan0"])
    if result.returncode != 0:
        return None

    vni_match = re.search(r"vxlan id (\d+) remote (\S+)", result.stdout)
    if not vni_match:
        return None
    vni = int(vni_match.group(1))
    remote_ip = vni_match.group(2)

    bridge_result = _run(["bridge", "-d", "link", "show", "dev", "vxlan0"])
    neigh_suppress = "neigh_suppress on" in bridge_result.stdout

    return VxlanHealth(
        interface="vxlan0",
        vni=vni,
        remote_ip=remote_ip,
        neigh_suppress=neigh_suppress,
    )


def collect_bridge() -> Optional[BridgeHealth]:
    result = _run(["ip", "link", "show", "br0"])
    if result.returncode != 0:
        return None

    state_match = re.search(r"state (\S+)", result.stdout)
    operstate = state_match.group(1) if state_match else "unknown"

    mac_match = re.search(r"link/ether (\S+)", result.stdout)
    mac = mac_match.group(1) if mac_match else "unknown"

    ports_result = _run(["bridge", "link", "show", "master", "br0"])
    ports = re.findall(r"\d+: (\S+):", ports_result.stdout)

    fdb_result = _run(["bridge", "fdb", "show", "br", "br0"])
    dynamic_count = 0
    for line in fdb_result.stdout.strip().split("\n"):
        if not line:
            continue
        if "permanent" in line:
            continue
        if line.startswith("00:00:00:00:00:00"):
            continue
        dynamic_count += 1

    return BridgeHealth(
        interface="br0",
        mac=mac,
        operstate=operstate,
        ports=ports,
        fdb_dynamic_count=dynamic_count,
    )


def collect_routing() -> RoutingHealth:
    result = _run(["ip", "route", "show"])
    host_routes = []
    for line in result.stdout.strip().split("\n"):
        if not line:
            continue
        match = re.match(r"^(\d+\.\d+\.\d+\.\d+(?:/32)?)\s+via\s+(\S+)", line)
        if match:
            dest = match.group(1)
            via = match.group(2)
            host_routes.append(HostRoute(dest=dest, via=via))
    return RoutingHealth(host_routes=host_routes)


def collect_services(service_names: list[str]) -> dict[str, str]:
    result = {}
    for name in service_names:
        if not name:
            continue
        proc = _run(["systemctl", "is-active", name])
        result[name] = proc.stdout.strip() or "unknown"
    return result


def collect_network_peers() -> list[dict]:
    """Collect bridge FDB + ARP to build a table of known peers with IP, MAC, and side."""
    # Get ARP table for IP→MAC mapping
    arp_result = _run(["ip", "neigh", "show", "dev", "br0"])
    arp_map: dict[str, dict] = {}
    for line in arp_result.stdout.strip().split("\n"):
        if not line:
            continue
        parts = line.split()
        ip = parts[0]
        mac = ""
        state = ""
        for i, p in enumerate(parts):
            if p == "lladdr" and i + 1 < len(parts):
                mac = parts[i + 1]
            if p in ("REACHABLE", "STALE", "DELAY", "PROBE", "FAILED", "NOARP", "PERMANENT"):
                state = p
        if mac:
            arp_map[mac] = {"ip": ip, "mac": mac, "state": state}

    # Get bridge FDB for MAC→port mapping (which side)
    fdb_result = _run(["bridge", "fdb", "show", "br", "br0"])
    fdb_ports: dict[str, str] = {}
    for line in fdb_result.stdout.strip().split("\n"):
        if not line or "permanent" in line:
            continue
        if line.startswith("00:00:00:00:00:00"):
            continue
        parts = line.split()
        mac = parts[0]
        dev = ""
        for i, p in enumerate(parts):
            if p == "dev" and i + 1 < len(parts):
                dev = parts[i + 1]
                break
        if mac not in fdb_ports and dev:
            fdb_ports[mac] = dev

    # Merge: every known MAC gets an entry
    peers = {}
    for mac, info in arp_map.items():
        port = fdb_ports.get(mac, "")
        side = "remote" if port == "vxlan0" else "local" if port else "unknown"
        peers[mac] = {"ip": info["ip"], "mac": mac, "port": port, "side": side, "state": info["state"]}

    # Add FDB-only entries (MACs seen on bridge but no ARP entry yet)
    for mac, port in fdb_ports.items():
        if mac not in peers:
            side = "remote" if port == "vxlan0" else "local"
            peers[mac] = {"ip": "", "mac": mac, "port": port, "side": side, "state": ""}

    return sorted(peers.values(), key=lambda p: (p["side"], p["ip"] or p["mac"]))


def collect_route_daemon_logs(lines: int = 30) -> list[str]:
    """Collect recent route daemon journal entries."""
    result = _run(
        ["journalctl", "-u", "l2vpn-route-daemon", "-n", str(lines), "--no-pager", "-o", "short"],
        timeout=10,
    )
    if result.returncode != 0:
        return []
    return [line for line in result.stdout.strip().split("\n") if line]


def collect_interfaces() -> list[dict]:
    """Collect all network interfaces with IPs."""
    result = _run(["ip", "-br", "addr", "show"])
    interfaces = []
    for line in result.stdout.strip().split("\n"):
        if not line:
            continue
        parts = line.split()
        name = parts[0]
        state = parts[1] if len(parts) > 1 else ""
        addrs = parts[2:] if len(parts) > 2 else []
        interfaces.append({"name": name, "state": state, "addresses": addrs})
    return interfaces


def collect_routes() -> list[dict]:
    """Collect all routes."""
    result = _run(["ip", "route", "show"])
    routes = []
    for line in result.stdout.strip().split("\n"):
        if not line:
            continue
        routes.append({"rule": line})
    return routes


def collect_iptables_mangle() -> list[dict]:
    """Collect iptables mangle PREROUTING rules (TEE+DROP forwarding)."""
    result = _run(["iptables", "-t", "mangle", "-L", "PREROUTING", "-n", "--line-numbers"])
    rules = []
    for line in result.stdout.strip().split("\n"):
        if not line or line.startswith("Chain") or line.startswith("num"):
            continue
        rules.append({"rule": line})
    return rules


def collect_managed_routes() -> list[dict]:
    """Collect /32 host routes managed by the route daemon (on Subnet A NIC)."""
    # Find the Subnet A interface from route daemon config
    conf_result = _run(["bash", "-c", "source /etc/l2vpn-route-daemon.conf 2>/dev/null && echo $SUBNET_A_IFACE"])
    iface = conf_result.stdout.strip() or "ens9"

    result = _run(["ip", "route", "show", "dev", iface])
    routes = []
    for line in result.stdout.strip().split("\n"):
        if not line:
            continue
        # e.g. "192.168.10.5 scope link"
        parts = line.split()
        if parts:
            routes.append({"dest": parts[0], "device": iface, "rule": line.strip()})
    return routes


def collect_vni_management() -> dict:
    """Collect multi-VNI IP reservation and TEE+DROP management state."""
    # Discovered VMware VMs from state file (format: IP:VNI_ID:IFACE or plain IP)
    vmware_ips = []
    state_result = _run(["cat", "/var/lib/l2ext/vmware-ips.state"])
    for line in state_result.stdout.strip().split("\n"):
        if not line:
            continue
        parts = line.split(":")
        entry = {"ip": parts[0]}
        if len(parts) >= 3:
            entry["vni_id"] = parts[1]
            entry["interface"] = parts[2]
        vmware_ips.append(entry)

    # VNI list from state file (format: VNI_ID:IFACE)
    vni_list = []
    vni_list_result = _run(["cat", "/var/lib/l2ext/vni-list.state"])
    for line in vni_list_result.stdout.strip().split("\n"):
        if not line:
            continue
        parts = line.split(":")
        if len(parts) >= 2:
            vni_list.append({"id": parts[0], "interface": parts[1]})

    # Route daemon config for context
    conf_result = _run(["cat", "/etc/l2vpn-route-daemon.conf"])
    config = {}
    for line in conf_result.stdout.strip().split("\n"):
        if "=" in line and not line.startswith("#"):
            k, _, v = line.partition("=")
            config[k.strip()] = v.strip().strip('"')

    # TEE+DROP rules with counters
    ipt_result = _run(["iptables", "-t", "mangle", "-L", "PREROUTING", "-n", "-v"])
    tee_rules = []
    for line in ipt_result.stdout.strip().split("\n"):
        if "TEE" in line:
            parts = line.split()
            pkts = parts[0]
            bytes_val = parts[1]
            # Find input interface (field after "in")
            in_iface = ""
            for i, p in enumerate(parts):
                if i >= 3 and parts[i-1] == "--" or (re.match(r"^ens\d+$", p) and i < 8):
                    pass
            # Parse from known iptables -v format: pkts bytes TARGET prot opt in out src dst ...
            in_iface = parts[5] if len(parts) > 5 else ""
            dest = ""
            gw = ""
            for i, p in enumerate(parts):
                if p == "TEE" and i + 1 < len(parts) and parts[i+1].startswith("gw:"):
                    gw = parts[i+1][3:]
                    dest = parts[i-1] if i > 0 else ""
            tee_rules.append({
                "dest_ip": dest,
                "gateway": gw,
                "interface": in_iface,
                "packets": pkts,
                "bytes": bytes_val,
            })

    # Per-VNI IP counts
    for vni in vni_list:
        vni["ip_count"] = sum(1 for vm in vmware_ips if vm.get("vni_id") == vni["id"])
        # Add static IPs count (infrastructure IPs on first VNI)
        addr_result = _run(["ip", "-4", "addr", "show", vni["interface"]])
        vni["ips"] = re.findall(r"inet (\S+)", addr_result.stdout)

    return {
        "vmware_ips": vmware_ips,
        "vni_list": vni_list,
        "vni_count": len(vni_list),
        "max_subnet_a_vnis": config.get("MAX_SUBNET_A_VNIS", "4"),
        "max_secondary_ips": config.get("MAX_VNI_SECONDARY_IPS", "7"),
        "stale_cycles": config.get("STALE_CYCLES_BEFORE_CLEANUP", "5"),
        "static_reserved": config.get("STATIC_RESERVED_IPS", "").split(),
        "tee_rules": tee_rules,
    }


def collect_system_info() -> dict:
    """Collect full system network info."""
    return {
        "interfaces": collect_interfaces(),
        "routes": collect_routes(),
        "iptables_mangle": collect_iptables_mangle(),
    }


def collect_all(role: str, service_names: list[str]) -> HealthResponse:
    components: dict = {}

    wg = collect_wireguard()
    if wg:
        components["wireguard"] = wg

    vx = collect_vxlan()
    if vx:
        components["vxlan"] = vx

    br = collect_bridge()
    if br:
        components["bridge"] = br

    if role == "vpc":
        components["routing"] = collect_routing()
    services = collect_services(service_names)

    return HealthResponse(
        role=role,
        components=components,
        services=services,
    )
