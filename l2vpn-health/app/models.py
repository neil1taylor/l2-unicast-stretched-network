from __future__ import annotations

import socket
from datetime import datetime, timezone
from typing import Optional

from pydantic import BaseModel, computed_field


class HostRoute(BaseModel):
    dest: str
    via: str


class WireGuardHealth(BaseModel):
    interface: str
    peer_endpoint: str
    last_handshake_secs: int
    tx_bytes: int
    rx_bytes: int

    @computed_field
    @property
    def status(self) -> str:
        if self.last_handshake_secs > 150:
            return "degraded"
        return "healthy"


class VxlanHealth(BaseModel):
    interface: str
    vni: int
    remote_ip: str
    neigh_suppress: bool

    @computed_field
    @property
    def status(self) -> str:
        if not self.neigh_suppress:
            return "degraded"
        return "healthy"


class BridgeHealth(BaseModel):
    interface: str
    mac: str
    operstate: str
    ports: list[str]
    fdb_dynamic_count: int

    @computed_field
    @property
    def status(self) -> str:
        if self.operstate.lower() != "up":
            return "down"
        if self.fdb_dynamic_count < 2:
            return "degraded"
        return "healthy"


class RoutingHealth(BaseModel):
    host_routes: list[HostRoute]

    @computed_field
    @property
    def status(self) -> str:
        if not self.host_routes:
            return "degraded"
        return "healthy"


class HealthResponse(BaseModel):
    timestamp: Optional[datetime] = None
    hostname: str = ""
    role: str  # "vpc" or "vmware"
    components: dict[str, WireGuardHealth | VxlanHealth | BridgeHealth | RoutingHealth]
    services: dict[str, str]

    def model_post_init(self, __context) -> None:
        if self.timestamp is None:
            self.timestamp = datetime.now(timezone.utc)
        if not self.hostname:
            self.hostname = socket.gethostname()

    @computed_field
    @property
    def overall(self) -> str:
        statuses = []
        for component in self.components.values():
            statuses.append(component.status)
        for svc_state in self.services.values():
            if svc_state == "failed":
                statuses.append("down")
            elif svc_state != "active":
                statuses.append("degraded")
        if "down" in statuses:
            return "down"
        if "degraded" in statuses:
            return "degraded"
        return "healthy"


# --- Config models ---

class WireGuardConfig(BaseModel):
    port: int
    local_ip: str
    peer_endpoint: str
    peer_public_key: str
    persistent_keepalive: int
    mtu: int


class VxlanConfig(BaseModel):
    vni: int
    port: int
    remote_ip: str
    mtu: int


class BridgeConfig(BaseModel):
    interface: str
    ip: str
    mac_source: str


class RouteDaemonConfig(BaseModel):
    poll_interval: int
    subnet_a_id: str
    gateway: str


class ConfigResponse(BaseModel):
    wireguard: WireGuardConfig
    vxlan: VxlanConfig
    bridge: BridgeConfig
    route_daemon: Optional[RouteDaemonConfig] = None


class ConfigDiff(BaseModel):
    field: str
    old_value: str
    new_value: str
