from __future__ import annotations

import json
from pathlib import Path
from typing import Optional

from app.models import (
    BridgeConfig,
    ConfigDiff,
    ConfigResponse,
    RouteDaemonConfig,
    VxlanConfig,
    WireGuardConfig,
)

_WG_MAP = {
    "port": "WG_PORT",
    "local_ip": "WG_LOCAL_IP",
    "peer_endpoint": "WG_PEER_ENDPOINT",
    "peer_public_key": "WG_PEER_PUBKEY",
    "persistent_keepalive": "WG_PERSISTENT_KEEPALIVE",
    "mtu": "WG_MTU",
}
_VXLAN_MAP = {
    "vni": "VXLAN_VNI",
    "port": "VXLAN_PORT",
    "remote_ip": "WG_REMOTE_IP_PLAIN",
    "mtu": "VXLAN_MTU",
}
_BRIDGE_MAP = {
    "interface": "BRIDGE_IFACE",
    "ip": "BRIDGE_IP",
    "mac_source": "BRIDGE_MAC_SOURCE",
}
_DAEMON_MAP = {
    "poll_interval": "POLL_INTERVAL",
    "subnet_a_id": "SUBNET_A_ID",
    "gateway": "GATEWAY",
}

_SECTION_MAPS = {
    "wireguard": _WG_MAP,
    "vxlan": _VXLAN_MAP,
    "bridge": _BRIDGE_MAP,
    "route_daemon": _DAEMON_MAP,
}

_INT_FIELDS = {"port", "mtu", "vni", "persistent_keepalive", "poll_interval"}


def _parse_conf(path: Path) -> dict[str, str]:
    values = {}
    if not path.exists():
        return values
    for line in path.read_text().splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        if "=" in line:
            key, _, val = line.partition("=")
            values[key.strip()] = val.strip().strip('"').strip("'")
    return values


def _write_conf(path: Path, values: dict[str, str]) -> None:
    lines = [f"{k}={v}" for k, v in values.items()]
    path.write_text("\n".join(lines) + "\n")


class ConfigManager:
    def __init__(self, config_dir: str = "/etc/l2ext"):
        self.config_dir = Path(config_dir)
        self.conf_path = self.config_dir / "l2ext.conf"
        self.daemon_conf_path = self.config_dir / "l2vpn-route-daemon.conf"
        self.staged_path = self.config_dir / "staged-config.json"
        self.backup_path = self.config_dir / "config-backup.json"
        self.confirmed_path = self.config_dir / "config-confirmed"

    def read_config(self) -> ConfigResponse:
        raw = _parse_conf(self.conf_path)

        wg = WireGuardConfig(
            port=int(raw.get("WG_PORT", 51820)),
            local_ip=raw.get("WG_LOCAL_IP", ""),
            peer_endpoint=raw.get("WG_PEER_ENDPOINT", ""),
            peer_public_key=raw.get("WG_PEER_PUBKEY", ""),
            persistent_keepalive=int(raw.get("WG_PERSISTENT_KEEPALIVE", 25)),
            mtu=int(raw.get("WG_MTU", 1440)),
        )
        vxlan = VxlanConfig(
            vni=int(raw.get("VXLAN_VNI", 100)),
            port=int(raw.get("VXLAN_PORT", 4789)),
            remote_ip=raw.get("WG_REMOTE_IP_PLAIN", ""),
            mtu=int(raw.get("VXLAN_MTU", 1350)),
        )
        bridge = BridgeConfig(
            interface=raw.get("BRIDGE_IFACE", "br0"),
            ip=raw.get("BRIDGE_IP", ""),
            mac_source=raw.get("BRIDGE_MAC_SOURCE", "vni"),
        )

        route_daemon: Optional[RouteDaemonConfig] = None
        if self.daemon_conf_path.exists():
            daemon_raw = _parse_conf(self.daemon_conf_path)
            route_daemon = RouteDaemonConfig(
                poll_interval=int(daemon_raw.get("POLL_INTERVAL", 60)),
                subnet_a_id=daemon_raw.get("SUBNET_A_ID", ""),
                gateway=daemon_raw.get("GATEWAY", ""),
            )

        return ConfigResponse(
            wireguard=wg, vxlan=vxlan, bridge=bridge, route_daemon=route_daemon,
        )

    def stage(self, changes: dict) -> None:
        self.staged_path.write_text(json.dumps(changes, indent=2))

    def get_staged(self) -> dict:
        if not self.staged_path.exists():
            return {}
        return json.loads(self.staged_path.read_text())

    def discard(self) -> None:
        if self.staged_path.exists():
            self.staged_path.unlink()

    def diff(self) -> list[ConfigDiff]:
        staged = self.get_staged()
        if not staged:
            return []

        current = self.read_config()
        diffs = []

        for section_name, fields in staged.items():
            current_section = getattr(current, section_name, None)
            if current_section is None:
                continue
            for field_name, new_value in fields.items():
                old_value = getattr(current_section, field_name, None)
                if old_value is not None and str(old_value) != str(new_value):
                    diffs.append(ConfigDiff(
                        field=f"{section_name}.{field_name}",
                        old_value=str(old_value),
                        new_value=str(new_value),
                    ))
        return diffs

    def backup(self) -> None:
        raw = _parse_conf(self.conf_path)
        self.backup_path.write_text(json.dumps(raw, indent=2))

    def restore(self) -> None:
        if not self.backup_path.exists():
            return
        raw = json.loads(self.backup_path.read_text())
        _write_conf(self.conf_path, raw)

    def apply_staged(self) -> list[str]:
        staged = self.get_staged()
        if not staged:
            return []

        raw = _parse_conf(self.conf_path)
        affected_sections = []

        for section_name, fields in staged.items():
            field_map = _SECTION_MAPS.get(section_name, {})
            if section_name == "route_daemon":
                daemon_raw = _parse_conf(self.daemon_conf_path)
                for field_name, new_value in fields.items():
                    var_name = field_map.get(field_name)
                    if var_name:
                        daemon_raw[var_name] = str(new_value)
                _write_conf(self.daemon_conf_path, daemon_raw)
            else:
                for field_name, new_value in fields.items():
                    var_name = field_map.get(field_name)
                    if var_name and var_name in raw:
                        raw[var_name] = str(new_value)
            affected_sections.append(section_name)

        _write_conf(self.conf_path, raw)
        self.discard()
        return affected_sections
