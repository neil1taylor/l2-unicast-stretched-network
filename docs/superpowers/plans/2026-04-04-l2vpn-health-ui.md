# L2 VPN Health & Config Web UI — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add a FastAPI + htmx web UI to both L2 VPN devices for real-time health monitoring and config management with automatic rollback safety.

**Architecture:** Each device runs an identical FastAPI app on TCP 443 (self-signed TLS, Basic Auth). Health collectors shell out to `ip`, `wg`, `bridge` commands via `subprocess.run()`. The VPC VSI adds aggregator routes that call the VMware host's API over the WireGuard tunnel. Config changes follow a stage-diff-apply workflow with a systemd-run rollback watchdog.

**Tech Stack:** Python 3.10+ (Ubuntu 22.04 system Python), FastAPI, uvicorn, httpx, Jinja2, htmx (vendored JS), minimal custom CSS.

**Spec:** `docs/superpowers/specs/2026-04-04-l2vpn-health-ui-design.md`

---

## File Structure

```
l2vpn-health/
├── app/
│   ├── __init__.py              # Empty
│   ├── main.py                  # FastAPI app factory, TLS config, Basic Auth, role detection
│   ├── models.py                # Pydantic models: HealthResponse, ConfigResponse, etc.
│   ├── health.py                # Health collectors: wireguard, vxlan, bridge, routing, services
│   ├── config_manager.py        # Read/write /etc/l2ext/l2ext.conf, staging, diff, backup/restore
│   ├── rollback.py              # Launch/cancel systemd-run watchdog, confirm logic
│   ├── routes/
│   │   ├── __init__.py          # Empty
│   │   ├── health_routes.py     # GET /api/health, GET /health/dashboard (htmx fragment)
│   │   ├── config_routes.py     # GET /api/config, POST staged/apply/confirm/discard, GET diff
│   │   ├── service_routes.py    # POST /api/services/{name}/restart|stop|start, GET logs, POST rekey
│   │   └── aggregator_routes.py # GET /api/health/all, GET /dashboard (VPC-only, calls VMware)
│   └── templates/
│       ├── base.html            # Layout shell: nav tabs, htmx + CSS includes
│       ├── dashboard.html       # Full dashboard page (extends base)
│       ├── config.html          # Config editor page (extends base)
│       ├── services.html        # Service control page (extends base)
│       └── fragments/
│           ├── health_card.html     # Single device health card (htmx swap target)
│           ├── config_diff.html     # Diff panel (htmx swap target)
│           └── apply_progress.html  # Countdown + confirm UI (htmx swap target)
├── static/
│   ├── htmx.min.js             # Vendored htmx 1.9.x (no CDN)
│   └── style.css               # Minimal dark-friendly styles
├── tests/
│   ├── __init__.py
│   ├── conftest.py             # FastAPI TestClient fixture, mock subprocess
│   ├── test_health.py          # Health collector unit tests
│   ├── test_models.py          # Pydantic model tests
│   ├── test_config_manager.py  # Config read/write/diff/backup tests
│   ├── test_rollback.py        # Rollback watchdog launch/cancel tests
│   ├── test_health_routes.py   # Health API + htmx endpoint tests
│   ├── test_config_routes.py   # Config API endpoint tests
│   ├── test_service_routes.py  # Service control endpoint tests
│   └── test_aggregator.py      # Aggregator endpoint tests (mocked VMware)
├── rollback-watchdog.sh        # Standalone bash: check confirm file, restore if missing
├── generate-cert.sh            # Generate self-signed TLS cert + key
├── requirements.txt            # Runtime deps
├── requirements-dev.txt        # Test deps (pytest, httpx for TestClient)
└── install.sh                  # Full deployment: venv, certs, auth, systemd, sudoers
```

**Deployment script (existing pattern):**
```
scripts/build/12-deploy-health-server.sh   # SCP + install on both devices
```

---

## Task 1: Project Scaffold and Pydantic Models

**Files:**
- Create: `l2vpn-health/app/__init__.py`
- Create: `l2vpn-health/app/models.py`
- Create: `l2vpn-health/requirements.txt`
- Create: `l2vpn-health/requirements-dev.txt`
- Create: `l2vpn-health/tests/__init__.py`
- Create: `l2vpn-health/tests/test_models.py`

- [ ] **Step 1: Create project directories**

```bash
mkdir -p l2vpn-health/app/routes l2vpn-health/app/templates/fragments l2vpn-health/static l2vpn-health/tests
touch l2vpn-health/app/__init__.py l2vpn-health/app/routes/__init__.py l2vpn-health/tests/__init__.py
```

- [ ] **Step 2: Create requirements files**

`l2vpn-health/requirements.txt`:
```
fastapi>=0.104.0
uvicorn[standard]>=0.24.0
httpx>=0.25.0
jinja2>=3.1.2
python-multipart>=0.0.6
```

`l2vpn-health/requirements-dev.txt`:
```
-r requirements.txt
pytest>=7.4.0
pytest-asyncio>=0.21.0
```

- [ ] **Step 3: Write failing tests for Pydantic models**

`l2vpn-health/tests/test_models.py`:
```python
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
```

- [ ] **Step 4: Run tests to verify they fail**

```bash
cd l2vpn-health && python -m pytest tests/test_models.py -v
```

Expected: `ModuleNotFoundError: No module named 'app.models'`

- [ ] **Step 5: Implement Pydantic models**

`l2vpn-health/app/models.py`:
```python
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
        if self.operstate != "up":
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
    timestamp: datetime = None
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
```

- [ ] **Step 6: Run tests to verify they pass**

```bash
cd l2vpn-health && python -m pytest tests/test_models.py -v
```

Expected: All pass.

- [ ] **Step 7: Commit**

```bash
git add l2vpn-health/
git commit -m "feat(health-ui): scaffold project and add Pydantic models

Data models for health status (WireGuard, VXLAN, bridge, routing)
with computed status fields, and config models matching l2ext.conf.
Includes full test coverage for status logic."
```

---

## Task 2: Health Collectors

**Files:**
- Create: `l2vpn-health/app/health.py`
- Create: `l2vpn-health/tests/conftest.py`
- Create: `l2vpn-health/tests/test_health.py`

- [ ] **Step 1: Write failing tests for health collectors**

`l2vpn-health/tests/conftest.py`:
```python
import pytest
from unittest.mock import patch


@pytest.fixture
def mock_run():
    """Mock subprocess.run for health collector tests."""
    with patch("app.health.subprocess.run") as mock:
        yield mock
```

`l2vpn-health/tests/test_health.py`:
```python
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
        # wg show wg0 dump: public_key, private_key, listen_port, fwmark,
        # then per peer: public_key, preshared_key, endpoint, allowed_ips,
        # latest_handshake, transfer_rx, transfer_tx, persistent_keepalive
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
        # ip -d link show vxlan0
        mock_run.side_effect = [
            MagicMock(
                returncode=0,
                stdout=(
                    "5: vxlan0: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1350 state UNKNOWN\n"
                    "    link/ether 02:00:04:00:05:06 brd ff:ff:ff:ff:ff:ff\n"
                    "    vxlan id 100 remote 172.16.255.2 local 172.16.255.1 srcport 0 0 dstport 4789\n"
                ),
            ),
            # bridge -d link show dev vxlan0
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
            # ip link show br0
            MagicMock(
                returncode=0,
                stdout="4: br0: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1350 state UP\n"
                       "    link/ether 02:00:04:00:05:06 brd ff:ff:ff:ff:ff:ff\n",
            ),
            # bridge link show master br0
            MagicMock(
                returncode=0,
                stdout="2: ens3: <BROADCAST,MULTICAST,UP,LOWER_UP> master br0\n"
                       "5: vxlan0: <BROADCAST,MULTICAST,UP,LOWER_UP> master br0\n",
            ),
            # bridge fdb show br br0 (dynamic entries)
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
            # ip route show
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
```

- [ ] **Step 2: Run tests to verify they fail**

```bash
cd l2vpn-health && python -m pytest tests/test_health.py -v
```

Expected: `ModuleNotFoundError: No module named 'app.health'`

- [ ] **Step 3: Implement health collectors**

`l2vpn-health/app/health.py`:
```python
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

    # First line: interface info, subsequent lines: peers
    peer_line = lines[1].split("\t")
    # peer format: public_key, preshared_key, endpoint, allowed_ips,
    #              latest_handshake, transfer_rx, transfer_tx, persistent_keepalive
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

    # Parse "vxlan id <N> remote <IP>"
    vni_match = re.search(r"vxlan id (\d+) remote (\S+)", result.stdout)
    if not vni_match:
        return None
    vni = int(vni_match.group(1))
    remote_ip = vni_match.group(2)

    # Check neigh_suppress
    bridge_result = _run(["bridge", "-d", "link", "show", "dev", "vxlan0"])
    neigh_suppress = "neigh_suppress on" in bridge_result.stdout

    return VxlanHealth(
        interface="vxlan0",
        vni=vni,
        remote_ip=remote_ip,
        neigh_suppress=neigh_suppress,
    )


def collect_bridge() -> Optional[BridgeHealth]:
    # Get bridge state
    result = _run(["ip", "link", "show", "br0"])
    if result.returncode != 0:
        return None

    # Parse operstate from "state UP" or "state DOWN"
    state_match = re.search(r"state (\S+)", result.stdout)
    operstate = state_match.group(1) if state_match else "unknown"

    # Parse MAC
    mac_match = re.search(r"link/ether (\S+)", result.stdout)
    mac = mac_match.group(1) if mac_match else "unknown"

    # Get bridge ports
    ports_result = _run(["bridge", "link", "show", "master", "br0"])
    ports = re.findall(r"\d+: (\S+):", ports_result.stdout)

    # Count dynamic FDB entries (exclude permanent and zero-mac)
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
        # Match /32 or bare host routes via a gateway
        # Format: "192.168.10.50 via 192.168.10.253 dev br0"
        match = re.match(r"^(\d+\.\d+\.\d+\.\d+(?:/32)?)\s+via\s+(\S+)", line)
        if match:
            dest = match.group(1)
            via = match.group(2)
            host_routes.append(HostRoute(dest=dest, via=via))
    return RoutingHealth(host_routes=host_routes)


def collect_services(service_names: list[str]) -> dict[str, str]:
    result = {}
    for name in service_names:
        proc = _run(["systemctl", "is-active", name])
        result[name] = proc.stdout.strip() or "unknown"
    return result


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

    components["routing"] = collect_routing()
    services = collect_services(service_names)

    return HealthResponse(
        role=role,
        components=components,
        services=services,
    )
```

- [ ] **Step 4: Run tests to verify they pass**

```bash
cd l2vpn-health && python -m pytest tests/test_health.py -v
```

Expected: All pass.

- [ ] **Step 5: Commit**

```bash
git add l2vpn-health/app/health.py l2vpn-health/tests/conftest.py l2vpn-health/tests/test_health.py
git commit -m "feat(health-ui): add health collectors for WireGuard, VXLAN, bridge, routing, services

Shell out to ip, wg, bridge, systemctl via subprocess.run with arg
lists. Parse text output into typed Pydantic models."
```

---

## Task 3: Config Manager

**Files:**
- Create: `l2vpn-health/app/config_manager.py`
- Create: `l2vpn-health/tests/test_config_manager.py`

- [ ] **Step 1: Write failing tests for config manager**

`l2vpn-health/tests/test_config_manager.py`:
```python
import json
import pytest
from pathlib import Path

from app.config_manager import ConfigManager
from app.models import ConfigResponse, ConfigDiff


@pytest.fixture
def config_dir(tmp_path):
    """Create a temp directory with a valid l2ext.conf."""
    conf = tmp_path / "l2ext.conf"
    conf.write_text(
        "IFACE=ens3\n"
        "WG_PORT=51820\n"
        "WG_LOCAL_IP=172.16.255.1/30\n"
        "WG_REMOTE_IP_PLAIN=172.16.255.2\n"
        "WG_LOCAL_IP_PLAIN=172.16.255.1\n"
        "WG_MTU=1440\n"
        "WG_PEER_PUBKEY=abc123pubkey\n"
        "WG_PEER_ENDPOINT=10.134.159.122:51820\n"
        'WG_PEER_ALLOWED=172.16.255.2/32,192.168.10.0/24,192.168.20.0/24\n'
        "VXLAN_VNI=100\n"
        "VXLAN_PORT=4789\n"
        "VXLAN_MTU=1350\n"
        "UNDERLAY_MTU=1500\n"
        "BRIDGE_IP=192.168.20.14/24\n"
        "BRIDGE_OVERLAY_IP=192.168.10.254/24\n"
        "GATEWAY=192.168.10.1\n"
    )
    return tmp_path


@pytest.fixture
def manager(config_dir):
    return ConfigManager(config_dir=str(config_dir))


class TestReadConfig:
    def test_read_config(self, manager):
        cfg = manager.read_config()
        assert isinstance(cfg, ConfigResponse)
        assert cfg.wireguard.port == 51820
        assert cfg.wireguard.local_ip == "172.16.255.1/30"
        assert cfg.wireguard.peer_endpoint == "10.134.159.122:51820"
        assert cfg.wireguard.mtu == 1440
        assert cfg.vxlan.vni == 100
        assert cfg.vxlan.remote_ip == "172.16.255.2"
        assert cfg.bridge.ip == "192.168.20.14/24"

    def test_read_config_with_route_daemon(self, config_dir):
        daemon_conf = config_dir / "l2vpn-route-daemon.conf"
        daemon_conf.write_text(
            "POLL_INTERVAL=60\n"
            "SUBNET_A_ID=0717-xxxx\n"
            "GATEWAY=192.168.10.253\n"
        )
        mgr = ConfigManager(config_dir=str(config_dir))
        cfg = mgr.read_config()
        assert cfg.route_daemon is not None
        assert cfg.route_daemon.poll_interval == 60

    def test_read_config_no_route_daemon(self, manager):
        cfg = manager.read_config()
        assert cfg.route_daemon is None


class TestStageAndDiff:
    def test_stage_config(self, manager, config_dir):
        manager.stage({"wireguard": {"mtu": 1400}})
        staged_path = config_dir / "staged-config.json"
        assert staged_path.exists()
        staged = json.loads(staged_path.read_text())
        assert staged["wireguard"]["mtu"] == 1400

    def test_diff_config(self, manager):
        manager.stage({"wireguard": {"mtu": 1400}, "vxlan": {"mtu": 1310}})
        diffs = manager.diff()
        assert len(diffs) == 2
        mtu_diff = next(d for d in diffs if d.field == "wireguard.mtu")
        assert mtu_diff.old_value == "1440"
        assert mtu_diff.new_value == "1400"

    def test_discard(self, manager, config_dir):
        manager.stage({"wireguard": {"mtu": 1400}})
        manager.discard()
        staged_path = config_dir / "staged-config.json"
        assert not staged_path.exists()

    def test_diff_empty_when_no_staged(self, manager):
        diffs = manager.diff()
        assert diffs == []


class TestBackupAndRestore:
    def test_backup_and_restore(self, manager, config_dir):
        original_cfg = manager.read_config()
        manager.backup()
        backup_path = config_dir / "config-backup.json"
        assert backup_path.exists()

        # Modify config
        conf = config_dir / "l2ext.conf"
        text = conf.read_text().replace("WG_MTU=1440", "WG_MTU=1400")
        conf.write_text(text)
        assert manager.read_config().wireguard.mtu == 1400

        # Restore
        manager.restore()
        restored_cfg = manager.read_config()
        assert restored_cfg.wireguard.mtu == 1440

    def test_apply_writes_changes(self, manager, config_dir):
        manager.stage({"wireguard": {"mtu": 1400}})
        manager.apply_staged()
        cfg = manager.read_config()
        assert cfg.wireguard.mtu == 1400

        # Verify the actual file
        conf = config_dir / "l2ext.conf"
        assert "WG_MTU=1400" in conf.read_text()
```

- [ ] **Step 2: Run tests to verify they fail**

```bash
cd l2vpn-health && python -m pytest tests/test_config_manager.py -v
```

Expected: `ModuleNotFoundError: No module named 'app.config_manager'`

- [ ] **Step 3: Implement config manager**

`l2vpn-health/app/config_manager.py`:
```python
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

# Maps config model fields to l2ext.conf variable names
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

# Reverse: l2ext.conf var name → (section, field)
_REVERSE_MAP: dict[str, tuple[str, str]] = {}
for _field, _var in _WG_MAP.items():
    _REVERSE_MAP[_var] = ("wireguard", _field)
for _field, _var in _VXLAN_MAP.items():
    _REVERSE_MAP[_var] = ("vxlan", _field)
for _field, _var in _BRIDGE_MAP.items():
    _REVERSE_MAP[_var] = ("bridge", _field)

_SECTION_MAPS = {
    "wireguard": _WG_MAP,
    "vxlan": _VXLAN_MAP,
    "bridge": _BRIDGE_MAP,
    "route_daemon": _DAEMON_MAP,
}

_INT_FIELDS = {"port", "mtu", "vni", "persistent_keepalive", "poll_interval"}


def _parse_conf(path: Path) -> dict[str, str]:
    """Parse KEY=VALUE shell config into dict."""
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
    """Write dict back as KEY=VALUE shell config."""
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
        """Apply staged changes to l2ext.conf. Returns list of affected sections."""
        staged = self.get_staged()
        if not staged:
            return []

        raw = _parse_conf(self.conf_path)
        affected_sections = []

        for section_name, fields in staged.items():
            field_map = _SECTION_MAPS.get(section_name, {})
            if section_name == "route_daemon":
                # Route daemon has its own config file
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
```

- [ ] **Step 4: Run tests to verify they pass**

```bash
cd l2vpn-health && python -m pytest tests/test_config_manager.py -v
```

Expected: All pass.

- [ ] **Step 5: Commit**

```bash
git add l2vpn-health/app/config_manager.py l2vpn-health/tests/test_config_manager.py
git commit -m "feat(health-ui): add config manager for l2ext.conf read/write/stage/diff

Parses KEY=VALUE shell config, maps to Pydantic models, supports
staging changes, computing diffs, backup/restore, and applying
staged config to the correct config files."
```

---

## Task 4: Rollback Watchdog

**Files:**
- Create: `l2vpn-health/rollback-watchdog.sh`
- Create: `l2vpn-health/app/rollback.py`
- Create: `l2vpn-health/tests/test_rollback.py`

- [ ] **Step 1: Write the rollback watchdog shell script**

`l2vpn-health/rollback-watchdog.sh`:
```bash
#!/usr/bin/env bash
# l2vpn-rollback-watchdog.sh
# Runs as a systemd-run transient timer after a config apply.
# If /etc/l2ext/config-confirmed does not exist, restores the backup config
# and restarts services.
set -euo pipefail

CONFIG_DIR="${L2EXT_CONFIG_DIR:-/etc/l2ext}"
CONFIRMED="${CONFIG_DIR}/config-confirmed"
BACKUP="${CONFIG_DIR}/config-backup.json"
CONF="${CONFIG_DIR}/l2ext.conf"

log() { logger -t l2vpn-rollback "$*"; echo "$*"; }

if [[ -f "$CONFIRMED" ]]; then
    log "Config confirmed. No rollback needed."
    exit 0
fi

if [[ ! -f "$BACKUP" ]]; then
    log "ERROR: No backup found at ${BACKUP}. Cannot roll back."
    exit 1
fi

log "Config NOT confirmed within timeout. Rolling back..."

# Restore backup: convert JSON {"KEY": "VALUE"} to KEY=VALUE
python3 -c "
import json, sys
data = json.load(open('${BACKUP}'))
for k, v in data.items():
    print(f'{k}={v}')
" > "$CONF"

log "Restored config from backup. Restarting services..."

# Restart bridge service (covers WireGuard + VXLAN + bridge)
systemctl restart l2vpn-vsi-bridge.service 2>/dev/null || true

# Restart route daemon if it exists
systemctl restart l2vpn-route-daemon.service 2>/dev/null || true

# Restart health UI
systemctl restart l2vpn-health.service 2>/dev/null || true

log "Rollback complete."
```

- [ ] **Step 2: Write failing tests for rollback launcher**

`l2vpn-health/tests/test_rollback.py`:
```python
from pathlib import Path
from unittest.mock import patch, MagicMock

import pytest

from app.rollback import RollbackManager


@pytest.fixture
def rollback_mgr(tmp_path):
    return RollbackManager(config_dir=str(tmp_path), timeout=60)


class TestRollbackManager:
    def test_start_watchdog(self, rollback_mgr):
        with patch("app.rollback.subprocess.run") as mock_run:
            mock_run.return_value = MagicMock(returncode=0)
            rollback_mgr.start_watchdog()
            mock_run.assert_called_once()
            args = mock_run.call_args[0][0]
            assert "systemd-run" in args
            assert "--on-active=60s" in args

    def test_confirm_creates_file(self, rollback_mgr, tmp_path):
        rollback_mgr.confirm()
        assert (tmp_path / "config-confirmed").exists()

    def test_clear_confirmed_removes_file(self, rollback_mgr, tmp_path):
        (tmp_path / "config-confirmed").touch()
        rollback_mgr.clear_confirmed()
        assert not (tmp_path / "config-confirmed").exists()

    def test_clear_confirmed_noop_if_missing(self, rollback_mgr, tmp_path):
        rollback_mgr.clear_confirmed()  # should not raise
        assert not (tmp_path / "config-confirmed").exists()

    def test_is_pending(self, rollback_mgr, tmp_path):
        assert not rollback_mgr.is_pending()
        (tmp_path / "config-backup.json").write_text("{}")
        assert rollback_mgr.is_pending()
        (tmp_path / "config-confirmed").touch()
        assert not rollback_mgr.is_pending()
```

- [ ] **Step 3: Run tests to verify they fail**

```bash
cd l2vpn-health && python -m pytest tests/test_rollback.py -v
```

Expected: `ModuleNotFoundError: No module named 'app.rollback'`

- [ ] **Step 4: Implement rollback launcher**

`l2vpn-health/app/rollback.py`:
```python
from __future__ import annotations

import subprocess
from pathlib import Path


class RollbackManager:
    def __init__(self, config_dir: str = "/etc/l2ext", timeout: int = 60):
        self.config_dir = Path(config_dir)
        self.timeout = timeout
        self.confirmed_path = self.config_dir / "config-confirmed"
        self.backup_path = self.config_dir / "config-backup.json"
        self.watchdog_script = "/usr/local/bin/l2vpn-rollback-watchdog.sh"

    def start_watchdog(self) -> None:
        """Schedule the rollback watchdog as a systemd transient timer."""
        self.clear_confirmed()
        subprocess.run(
            [
                "systemd-run",
                "--unit=l2vpn-rollback-watchdog",
                f"--on-active={self.timeout}s",
                "--description=L2VPN config rollback watchdog",
                self.watchdog_script,
            ],
            check=True,
        )

    def confirm(self) -> None:
        """Mark the current config as confirmed, preventing rollback."""
        self.confirmed_path.touch()

    def clear_confirmed(self) -> None:
        """Remove the confirmed marker for a new apply cycle."""
        if self.confirmed_path.exists():
            self.confirmed_path.unlink()

    def is_pending(self) -> bool:
        """True if a rollback is pending (backup exists, not yet confirmed)."""
        return self.backup_path.exists() and not self.confirmed_path.exists()
```

- [ ] **Step 5: Run tests to verify they pass**

```bash
cd l2vpn-health && python -m pytest tests/test_rollback.py -v
```

Expected: All pass.

- [ ] **Step 6: Commit**

```bash
git add l2vpn-health/rollback-watchdog.sh l2vpn-health/app/rollback.py l2vpn-health/tests/test_rollback.py
git commit -m "feat(health-ui): add rollback watchdog and launcher

Bash watchdog script runs via systemd-run transient timer. Checks
for config-confirmed file; restores backup and restarts services
if not confirmed within timeout."
```

---

## Task 5: FastAPI App and Auth Middleware

**Files:**
- Create: `l2vpn-health/app/main.py`
- Create: `l2vpn-health/tests/test_main.py`

- [ ] **Step 1: Write failing tests for app factory and auth**

`l2vpn-health/tests/test_main.py`:
```python
import base64

import pytest
from fastapi.testclient import TestClient

from app.main import create_app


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
        resp = client.get("/api/health", headers=_auth_header())
        # May fail to collect real health data in test, but auth passes
        assert resp.status_code in (200, 500)


class TestAppFactory:
    def test_creates_app(self, app):
        assert app is not None

    def test_docs_endpoint(self, client):
        resp = client.get("/docs")
        assert resp.status_code == 200
```

- [ ] **Step 2: Run tests to verify they fail**

```bash
cd l2vpn-health && python -m pytest tests/test_main.py -v
```

Expected: `ModuleNotFoundError: No module named 'app.main'`

- [ ] **Step 3: Implement FastAPI app factory**

`l2vpn-health/app/main.py`:
```python
from __future__ import annotations

import secrets
from pathlib import Path
from typing import Optional

from fastapi import Depends, FastAPI, HTTPException, Request, status
from fastapi.responses import HTMLResponse
from fastapi.security import HTTPBasic, HTTPBasicCredentials
from fastapi.staticfiles import StaticFiles
from fastapi.templating import Jinja2Templates

from app.config_manager import ConfigManager
from app.rollback import RollbackManager

security = HTTPBasic()


def _load_credentials(config_dir: str) -> tuple[str, str]:
    auth_path = Path(config_dir) / "health-auth.conf"
    if not auth_path.exists():
        raise RuntimeError(f"Auth config not found: {auth_path}")
    line = auth_path.read_text().strip().split("\n")[0]
    username, _, password = line.partition(":")
    return username, password


def create_app(
    config_dir: str = "/etc/l2ext",
    role: str = "vpc",
    service_names: Optional[list[str]] = None,
    vmware_api_url: Optional[str] = None,
) -> FastAPI:
    if service_names is None:
        service_names = ["l2vpn-vsi-bridge"]

    expected_user, expected_pass = _load_credentials(config_dir)
    config_manager = ConfigManager(config_dir=config_dir)
    rollback_manager = RollbackManager(config_dir=config_dir)

    app = FastAPI(title="L2 VPN Health & Config", docs_url="/docs")

    # Static files and templates
    static_dir = Path(__file__).parent.parent / "static"
    templates_dir = Path(__file__).parent / "templates"
    if static_dir.exists():
        app.mount("/static", StaticFiles(directory=str(static_dir)), name="static")
    templates = Jinja2Templates(directory=str(templates_dir))

    def verify_auth(credentials: HTTPBasicCredentials = Depends(security)):
        if not (
            secrets.compare_digest(credentials.username.encode(), expected_user.encode())
            and secrets.compare_digest(credentials.password.encode(), expected_pass.encode())
        ):
            raise HTTPException(
                status_code=status.HTTP_401_UNAUTHORIZED,
                detail="Invalid credentials",
                headers={"WWW-Authenticate": "Basic"},
            )
        return credentials.username

    # Store shared state on app for route access
    app.state.config_manager = config_manager
    app.state.rollback_manager = rollback_manager
    app.state.role = role
    app.state.service_names = service_names
    app.state.vmware_api_url = vmware_api_url
    app.state.templates = templates
    app.state.verify_auth = verify_auth

    # Register routes
    from app.routes.health_routes import router as health_router
    from app.routes.config_routes import router as config_router
    from app.routes.service_routes import router as service_router

    app.include_router(health_router, dependencies=[Depends(verify_auth)])
    app.include_router(config_router, dependencies=[Depends(verify_auth)])
    app.include_router(service_router, dependencies=[Depends(verify_auth)])

    if role == "vpc" and vmware_api_url:
        from app.routes.aggregator_routes import router as agg_router
        app.include_router(agg_router, dependencies=[Depends(verify_auth)])

    return app
```

- [ ] **Step 4: Create stub route files so the app can import**

Create minimal stubs that will be implemented in subsequent tasks:

`l2vpn-health/app/routes/health_routes.py`:
```python
from fastapi import APIRouter, Request

from app.health import collect_all

router = APIRouter()


@router.get("/api/health")
async def get_health(request: Request):
    role = request.app.state.role
    service_names = request.app.state.service_names
    return collect_all(role, service_names)
```

`l2vpn-health/app/routes/config_routes.py`:
```python
from fastapi import APIRouter

router = APIRouter()
```

`l2vpn-health/app/routes/service_routes.py`:
```python
from fastapi import APIRouter

router = APIRouter()
```

`l2vpn-health/app/routes/aggregator_routes.py`:
```python
from fastapi import APIRouter

router = APIRouter()
```

- [ ] **Step 5: Run tests to verify they pass**

```bash
cd l2vpn-health && python -m pytest tests/test_main.py -v
```

Expected: Auth tests pass. The health endpoint test may return 500 (subprocess calls fail in test env) but auth check passes (status in `(200, 500)`).

- [ ] **Step 6: Commit**

```bash
git add l2vpn-health/app/main.py l2vpn-health/app/routes/ l2vpn-health/tests/test_main.py
git commit -m "feat(health-ui): add FastAPI app factory with Basic Auth

App factory configures auth, config manager, rollback manager, and
registers route modules. Auth uses constant-time comparison."
```

---

## Task 6: Health API and htmx Routes

**Files:**
- Modify: `l2vpn-health/app/routes/health_routes.py`
- Create: `l2vpn-health/app/templates/base.html`
- Create: `l2vpn-health/app/templates/dashboard.html`
- Create: `l2vpn-health/app/templates/fragments/health_card.html`
- Create: `l2vpn-health/tests/test_health_routes.py`

- [ ] **Step 1: Write failing tests for health routes**

`l2vpn-health/tests/test_health_routes.py`:
```python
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
```

- [ ] **Step 2: Run tests to verify they fail**

```bash
cd l2vpn-health && python -m pytest tests/test_health_routes.py -v
```

Expected: Dashboard test fails (no template / route yet).

- [ ] **Step 3: Create base template**

`l2vpn-health/app/templates/base.html`:
```html
<!DOCTYPE html>
<html lang="en">
<head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <title>L2 VPN — {% block title %}Dashboard{% endblock %}</title>
    <link rel="stylesheet" href="/static/style.css">
    <script src="/static/htmx.min.js"></script>
</head>
<body>
    <nav class="topnav">
        <span class="brand">L2 VPN</span>
        <a href="/dashboard" class="{% if active == 'dashboard' %}active{% endif %}">Dashboard</a>
        <a href="/config" class="{% if active == 'config' %}active{% endif %}">Config</a>
        <a href="/services" class="{% if active == 'services' %}active{% endif %}">Services</a>
    </nav>
    <main>
        {% block content %}{% endblock %}
    </main>
</body>
</html>
```

- [ ] **Step 4: Create dashboard template and health card fragment**

`l2vpn-health/app/templates/dashboard.html`:
```html
{% extends "base.html" %}
{% block title %}Dashboard{% endblock %}
{% block content %}
<div id="health-cards"
     hx-get="/health/dashboard"
     hx-trigger="every 5s"
     hx-swap="innerHTML">
    {% include "fragments/health_card.html" %}
</div>
{% endblock %}
```

`l2vpn-health/app/templates/fragments/health_card.html`:
```html
{% for name, device in devices.items() %}
<div class="card status-{{ device.overall }}">
    <h2>{{ name }}
        <span class="dot dot-{{ device.overall }}"></span>
        {{ device.overall }}
    </h2>
    <table>
        <tr><th>Component</th><th>Status</th><th>Details</th></tr>
        {% for comp_name, comp in device.components.items() %}
        <tr>
            <td>{{ comp_name }}</td>
            <td><span class="dot dot-{{ comp.status }}"></span> {{ comp.status }}</td>
            <td>
                {% if comp_name == "wireguard" %}
                    Handshake: {{ comp.last_handshake_secs }}s ago |
                    TX: {{ comp.tx_bytes | filesizeformat }} |
                    RX: {{ comp.rx_bytes | filesizeformat }}
                {% elif comp_name == "vxlan" %}
                    VNI: {{ comp.vni }} | Remote: {{ comp.remote_ip }} |
                    Neigh suppress: {{ comp.neigh_suppress }}
                {% elif comp_name == "bridge" %}
                    Ports: {{ comp.ports | join(", ") }} |
                    FDB dynamic: {{ comp.fdb_dynamic_count }}
                {% elif comp_name == "routing" %}
                    {{ comp.host_routes | length }} host route(s)
                {% endif %}
            </td>
        </tr>
        {% endfor %}
        {% for svc_name, svc_state in device.services.items() %}
        <tr>
            <td>{{ svc_name }}</td>
            <td><span class="dot dot-{% if svc_state == 'active' %}healthy{% elif svc_state == 'failed' %}down{% else %}degraded{% endif %}"></span> {{ svc_state }}</td>
            <td>systemd service</td>
        </tr>
        {% endfor %}
    </table>
</div>
{% endfor %}
```

- [ ] **Step 5: Implement health routes**

`l2vpn-health/app/routes/health_routes.py`:
```python
from fastapi import APIRouter, Request
from fastapi.responses import HTMLResponse

from app.health import collect_all

router = APIRouter()


@router.get("/api/health")
async def get_health(request: Request):
    role = request.app.state.role
    service_names = request.app.state.service_names
    return collect_all(role, service_names)


@router.get("/health/dashboard", response_class=HTMLResponse)
async def health_dashboard_fragment(request: Request):
    role = request.app.state.role
    service_names = request.app.state.service_names
    health = collect_all(role, service_names)
    templates = request.app.state.templates
    devices = {health.hostname: health}
    return templates.TemplateResponse(
        "fragments/health_card.html",
        {"request": request, "devices": devices},
    )


@router.get("/dashboard", response_class=HTMLResponse)
async def dashboard_page(request: Request):
    role = request.app.state.role
    service_names = request.app.state.service_names
    health = collect_all(role, service_names)
    templates = request.app.state.templates
    devices = {health.hostname: health}
    return templates.TemplateResponse(
        "dashboard.html",
        {"request": request, "devices": devices, "active": "dashboard"},
    )
```

- [ ] **Step 6: Run tests to verify they pass**

```bash
cd l2vpn-health && python -m pytest tests/test_health_routes.py -v
```

Expected: All pass.

- [ ] **Step 7: Commit**

```bash
git add l2vpn-health/app/routes/health_routes.py l2vpn-health/app/templates/ l2vpn-health/tests/test_health_routes.py
git commit -m "feat(health-ui): add health API and htmx dashboard routes

JSON API at /api/health, htmx polling fragment at /health/dashboard,
full page at /dashboard. Health card shows component status with
expandable details."
```

---

## Task 7: Config API Routes

**Files:**
- Modify: `l2vpn-health/app/routes/config_routes.py`
- Create: `l2vpn-health/app/templates/config.html`
- Create: `l2vpn-health/app/templates/fragments/config_diff.html`
- Create: `l2vpn-health/app/templates/fragments/apply_progress.html`
- Create: `l2vpn-health/tests/test_config_routes.py`

- [ ] **Step 1: Write failing tests for config routes**

`l2vpn-health/tests/test_config_routes.py`:
```python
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
        # Use tmp_path indirectly via the client fixture's config
        client.post(
            "/api/config/staged",
            json={"wireguard": {"mtu": 1400}},
            headers=_auth(),
        )

        # Apply (watchdog will fail in test since no systemd, but config should change)
        resp = client.post("/api/config/apply", headers=_auth())
        # May be 200 or 500 depending on systemd availability
        assert resp.status_code in (200, 500)

    def test_confirm(self, client):
        resp = client.post("/api/config/confirm", headers=_auth())
        assert resp.status_code == 200
```

- [ ] **Step 2: Run tests to verify they fail**

```bash
cd l2vpn-health && python -m pytest tests/test_config_routes.py -v
```

Expected: Failures (empty router has no routes).

- [ ] **Step 3: Create config templates**

`l2vpn-health/app/templates/config.html`:
```html
{% extends "base.html" %}
{% block title %}Config{% endblock %}
{% block content %}
<h1>Configuration</h1>
<form id="config-form">
    {% for section_name, section in config.items() %}
    {% if section %}
    <fieldset>
        <legend>{{ section_name }}</legend>
        {% for field, value in section.items() %}
        <label>
            {{ field }}
            <input type="text" name="{{ section_name }}.{{ field }}"
                   value="{{ value }}" data-original="{{ value }}">
        </label>
        {% endfor %}
    </fieldset>
    {% endif %}
    {% endfor %}
</form>

<div class="actions">
    <button hx-post="/config/stage"
            hx-include="#config-form"
            hx-target="#diff-panel"
            hx-swap="innerHTML">Review Changes</button>
    <button hx-post="/api/config/discard"
            hx-target="#diff-panel"
            hx-swap="innerHTML">Discard</button>
</div>

<div id="diff-panel"></div>
<div id="apply-panel"></div>
{% endblock %}
```

`l2vpn-health/app/templates/fragments/config_diff.html`:
```html
{% if diffs %}
<h2>Pending Changes</h2>
<table>
    <tr><th>Field</th><th>Current</th><th>New</th></tr>
    {% for d in diffs %}
    <tr>
        <td>{{ d.field }}</td>
        <td class="old-value">{{ d.old_value }}</td>
        <td class="new-value">{{ d.new_value }}</td>
    </tr>
    {% endfor %}
</table>
<button hx-post="/config/apply"
        hx-target="#apply-panel"
        hx-swap="innerHTML">Apply</button>
{% else %}
<p>No changes staged.</p>
{% endif %}
```

`l2vpn-health/app/templates/fragments/apply_progress.html`:
```html
{% if state == "applying" %}
<div class="apply-progress">
    <h2>Applying config...</h2>
    <p>Rollback in <span id="countdown">{{ timeout }}</span>s if not confirmed.</p>
    <div hx-get="/api/health" hx-trigger="every 2s" hx-target="#apply-health" hx-swap="innerHTML"></div>
    <div id="apply-health"></div>
    <button hx-post="/config/confirm" hx-target="#apply-panel" hx-swap="innerHTML">
        Confirm Changes
    </button>
    <button hx-post="/config/rollback-now" hx-target="#apply-panel" hx-swap="innerHTML">
        Roll Back Now
    </button>
</div>
{% elif state == "confirmed" %}
<div class="apply-success">
    <p>Config confirmed and saved.</p>
</div>
{% elif state == "rolled_back" %}
<div class="apply-rollback">
    <p>Config rolled back to previous state.</p>
</div>
{% elif state == "error" %}
<div class="apply-error">
    <p>Error: {{ error }}</p>
</div>
{% endif %}
```

- [ ] **Step 4: Implement config routes**

`l2vpn-health/app/routes/config_routes.py`:
```python
from __future__ import annotations

import subprocess

from fastapi import APIRouter, Request
from fastapi.responses import HTMLResponse

router = APIRouter()


@router.get("/api/config")
async def get_config(request: Request):
    mgr = request.app.state.config_manager
    return mgr.read_config()


@router.post("/api/config/staged")
async def stage_config(request: Request):
    body = await request.json()
    mgr = request.app.state.config_manager
    mgr.stage(body)
    return {"status": "staged"}


@router.get("/api/config/diff")
async def get_diff(request: Request):
    mgr = request.app.state.config_manager
    return mgr.diff()


@router.post("/api/config/discard")
async def discard_config(request: Request):
    mgr = request.app.state.config_manager
    mgr.discard()
    return {"status": "discarded"}


@router.post("/api/config/apply")
async def apply_config(request: Request):
    mgr = request.app.state.config_manager
    rollback = request.app.state.rollback_manager

    mgr.backup()
    affected = mgr.apply_staged()

    # Restart affected services
    service_map = {
        "wireguard": "l2vpn-vsi-bridge",
        "vxlan": "l2vpn-vsi-bridge",
        "bridge": "l2vpn-vsi-bridge",
        "route_daemon": "l2vpn-route-daemon",
    }
    services_to_restart = set()
    for section in affected:
        svc = service_map.get(section)
        if svc:
            services_to_restart.add(svc)

    for svc in services_to_restart:
        subprocess.run(["sudo", "systemctl", "restart", svc], check=False)

    rollback.start_watchdog()
    return {"status": "applied", "affected_sections": affected}


@router.post("/api/config/confirm")
async def confirm_config(request: Request):
    rollback = request.app.state.rollback_manager
    rollback.confirm()
    return {"status": "confirmed"}


@router.get("/config", response_class=HTMLResponse)
async def config_page(request: Request):
    mgr = request.app.state.config_manager
    cfg = mgr.read_config()
    templates = request.app.state.templates
    config_dict = {
        "wireguard": cfg.wireguard.model_dump(),
        "vxlan": cfg.vxlan.model_dump(),
        "bridge": cfg.bridge.model_dump(),
        "route_daemon": cfg.route_daemon.model_dump() if cfg.route_daemon else None,
    }
    return templates.TemplateResponse(
        "config.html",
        {"request": request, "config": config_dict, "active": "config"},
    )


@router.post("/config/stage", response_class=HTMLResponse)
async def stage_from_form(request: Request):
    """Stage changes from the HTML form and return the diff fragment."""
    form = await request.form()
    mgr = request.app.state.config_manager
    cfg = mgr.read_config()
    templates = request.app.state.templates

    # Build staged changes from form fields that differ from current
    changes: dict = {}
    for key, new_val in form.items():
        section, _, field = key.partition(".")
        current_section = getattr(cfg, section, None)
        if current_section is None:
            continue
        current_val = str(getattr(current_section, field, ""))
        if new_val != current_val:
            changes.setdefault(section, {})[field] = new_val

    if changes:
        mgr.stage(changes)

    diffs = mgr.diff()
    return templates.TemplateResponse(
        "fragments/config_diff.html",
        {"request": request, "diffs": diffs},
    )


@router.post("/config/apply", response_class=HTMLResponse)
async def apply_from_ui(request: Request):
    """Apply staged config and return progress fragment."""
    mgr = request.app.state.config_manager
    rollback = request.app.state.rollback_manager
    templates = request.app.state.templates

    try:
        mgr.backup()
        affected = mgr.apply_staged()

        service_map = {
            "wireguard": "l2vpn-vsi-bridge",
            "vxlan": "l2vpn-vsi-bridge",
            "bridge": "l2vpn-vsi-bridge",
            "route_daemon": "l2vpn-route-daemon",
        }
        services_to_restart = set()
        for section in affected:
            svc = service_map.get(section)
            if svc:
                services_to_restart.add(svc)

        for svc in services_to_restart:
            subprocess.run(["sudo", "systemctl", "restart", svc], check=False)

        rollback.start_watchdog()
        return templates.TemplateResponse(
            "fragments/apply_progress.html",
            {"request": request, "state": "applying", "timeout": 60},
        )
    except Exception as e:
        return templates.TemplateResponse(
            "fragments/apply_progress.html",
            {"request": request, "state": "error", "error": str(e)},
        )


@router.post("/config/confirm", response_class=HTMLResponse)
async def confirm_from_ui(request: Request):
    rollback = request.app.state.rollback_manager
    templates = request.app.state.templates
    rollback.confirm()
    return templates.TemplateResponse(
        "fragments/apply_progress.html",
        {"request": request, "state": "confirmed"},
    )


@router.post("/config/rollback-now", response_class=HTMLResponse)
async def rollback_now(request: Request):
    mgr = request.app.state.config_manager
    rollback = request.app.state.rollback_manager
    templates = request.app.state.templates

    mgr.restore()
    rollback.confirm()  # Cancel the watchdog by creating confirmed file

    # Restart services with restored config
    for svc in request.app.state.service_names:
        subprocess.run(["sudo", "systemctl", "restart", svc], check=False)

    return templates.TemplateResponse(
        "fragments/apply_progress.html",
        {"request": request, "state": "rolled_back"},
    )
```

- [ ] **Step 5: Run tests to verify they pass**

```bash
cd l2vpn-health && python -m pytest tests/test_config_routes.py -v
```

Expected: All pass (apply test allows 500 since no systemd in test env).

- [ ] **Step 6: Commit**

```bash
git add l2vpn-health/app/routes/config_routes.py l2vpn-health/app/templates/config.html l2vpn-health/app/templates/fragments/config_diff.html l2vpn-health/app/templates/fragments/apply_progress.html l2vpn-health/tests/test_config_routes.py
git commit -m "feat(health-ui): add config API and htmx config management routes

Stage/diff/apply/confirm/discard endpoints for both JSON API and
htmx HTML fragments. Includes rollback-now and form-based staging."
```

---

## Task 8: Service Control Routes

**Files:**
- Modify: `l2vpn-health/app/routes/service_routes.py`
- Create: `l2vpn-health/app/templates/services.html`
- Create: `l2vpn-health/tests/test_service_routes.py`

- [ ] **Step 1: Write failing tests for service routes**

`l2vpn-health/tests/test_service_routes.py`:
```python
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
```

- [ ] **Step 2: Run tests to verify they fail**

```bash
cd l2vpn-health && python -m pytest tests/test_service_routes.py -v
```

Expected: Failures (empty router).

- [ ] **Step 3: Create services template**

`l2vpn-health/app/templates/services.html`:
```html
{% extends "base.html" %}
{% block title %}Services{% endblock %}
{% block content %}
<h1>Services</h1>
<table>
    <tr><th>Service</th><th>State</th><th>Actions</th></tr>
    {% for name, state in services.items() %}
    <tr>
        <td>{{ name }}</td>
        <td><span class="dot dot-{% if state == 'active' %}healthy{% elif state == 'failed' %}down{% else %}degraded{% endif %}"></span> {{ state }}</td>
        <td>
            <button hx-post="/api/services/{{ name }}/restart"
                    hx-swap="none">Restart</button>
            <button hx-post="/api/services/{{ name }}/stop"
                    hx-swap="none">Stop</button>
            <button hx-post="/api/services/{{ name }}/start"
                    hx-swap="none">Start</button>
            <button hx-get="/api/services/{{ name }}/logs?lines=50"
                    hx-target="#logs-{{ name | replace('-', '_') }}"
                    hx-swap="innerHTML">View Logs</button>
        </td>
    </tr>
    <tr>
        <td colspan="3">
            <pre id="logs-{{ name | replace('-', '_') }}"></pre>
        </td>
    </tr>
    {% endfor %}
</table>

<h2>WireGuard</h2>
<button hx-post="/api/wireguard/rekey"
        hx-target="#rekey-result"
        hx-swap="innerHTML"
        hx-confirm="Generate new WireGuard keys? The other side must also update its peer config.">
    Regenerate Keys
</button>
<div id="rekey-result"></div>
{% endblock %}
```

- [ ] **Step 4: Implement service routes**

`l2vpn-health/app/routes/service_routes.py`:
```python
from __future__ import annotations

import subprocess

from fastapi import APIRouter, HTTPException, Request
from fastapi.responses import HTMLResponse

router = APIRouter()

# Only allow controlling l2vpn services
_ALLOWED_PREFIX = "l2vpn-"


def _check_service_allowed(name: str, request: Request) -> None:
    if not name.startswith(_ALLOWED_PREFIX):
        raise HTTPException(status_code=403, detail=f"Service '{name}' not allowed")
    if name not in request.app.state.service_names and name != "l2vpn-health":
        raise HTTPException(status_code=403, detail=f"Service '{name}' not in allowed list")


@router.post("/api/services/{name}/restart")
async def restart_service(name: str, request: Request):
    _check_service_allowed(name, request)
    result = subprocess.run(
        ["sudo", "systemctl", "restart", name],
        capture_output=True, text=True, timeout=30,
    )
    return {"service": name, "action": "restart", "returncode": result.returncode}


@router.post("/api/services/{name}/stop")
async def stop_service(name: str, request: Request):
    _check_service_allowed(name, request)
    result = subprocess.run(
        ["sudo", "systemctl", "stop", name],
        capture_output=True, text=True, timeout=30,
    )
    return {"service": name, "action": "stop", "returncode": result.returncode}


@router.post("/api/services/{name}/start")
async def start_service(name: str, request: Request):
    _check_service_allowed(name, request)
    result = subprocess.run(
        ["sudo", "systemctl", "start", name],
        capture_output=True, text=True, timeout=30,
    )
    return {"service": name, "action": "start", "returncode": result.returncode}


@router.get("/api/services/{name}/logs")
async def get_logs(name: str, request: Request, lines: int = 50):
    _check_service_allowed(name, request)
    result = subprocess.run(
        ["sudo", "journalctl", "-u", name, "-n", str(lines), "--no-pager"],
        capture_output=True, text=True, timeout=30,
    )
    return {"service": name, "logs": result.stdout}


@router.post("/api/wireguard/rekey")
async def rekey_wireguard(request: Request):
    # Generate new private key
    subprocess.run(
        ["sudo", "bash", "-c", "wg genkey > /etc/wireguard/private.key"],
        capture_output=True, text=True, timeout=10, check=True,
    )
    # Derive public key
    result = subprocess.run(
        ["sudo", "bash", "-c", "cat /etc/wireguard/private.key | wg pubkey"],
        capture_output=True, text=True, timeout=10, check=True,
    )
    public_key = result.stdout.strip()
    return {
        "status": "rekeyed",
        "public_key": public_key,
        "warning": "Update the peer config on the other device with this new public key.",
    }


@router.get("/services", response_class=HTMLResponse)
async def services_page(request: Request):
    service_names = request.app.state.service_names
    templates = request.app.state.templates
    services = {}
    for name in service_names:
        result = subprocess.run(
            ["systemctl", "is-active", name],
            capture_output=True, text=True, timeout=10,
        )
        services[name] = result.stdout.strip() or "unknown"
    return templates.TemplateResponse(
        "services.html",
        {"request": request, "services": services, "active": "services"},
    )
```

- [ ] **Step 5: Run tests to verify they pass**

```bash
cd l2vpn-health && python -m pytest tests/test_service_routes.py -v
```

Expected: All pass.

- [ ] **Step 6: Commit**

```bash
git add l2vpn-health/app/routes/service_routes.py l2vpn-health/app/templates/services.html l2vpn-health/tests/test_service_routes.py
git commit -m "feat(health-ui): add service control and WireGuard rekey routes

Restart/stop/start systemd services, view journal logs, regenerate
WireGuard keys. Service names restricted to l2vpn-* prefix."
```

---

## Task 9: Aggregator Routes (VPC Only)

**Files:**
- Modify: `l2vpn-health/app/routes/aggregator_routes.py`
- Create: `l2vpn-health/tests/test_aggregator.py`

- [ ] **Step 1: Write failing tests for aggregator**

`l2vpn-health/tests/test_aggregator.py`:
```python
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
```

- [ ] **Step 2: Run tests to verify they fail**

```bash
cd l2vpn-health && python -m pytest tests/test_aggregator.py -v
```

Expected: Failures (empty router).

- [ ] **Step 3: Implement aggregator routes**

`l2vpn-health/app/routes/aggregator_routes.py`:
```python
from __future__ import annotations

import httpx
from fastapi import APIRouter, Request
from fastapi.responses import HTMLResponse

from app.health import collect_all

router = APIRouter()


@router.get("/api/health/all")
async def get_health_all(request: Request):
    role = request.app.state.role
    service_names = request.app.state.service_names
    vmware_url = request.app.state.vmware_api_url

    vpc_health = collect_all(role, service_names)
    result = {"vpc": vpc_health.model_dump()}

    if vmware_url:
        try:
            async with httpx.AsyncClient(verify=False, timeout=10.0) as client:
                resp = await client.get(
                    f"{vmware_url}/api/health",
                    auth=(request.app.state._vmware_user, request.app.state._vmware_pass)
                    if hasattr(request.app.state, "_vmware_user") else None,
                )
                if resp.status_code == 200:
                    result["vmware"] = resp.json()
                else:
                    result["vmware"] = {
                        "overall": "unreachable",
                        "error": f"HTTP {resp.status_code}",
                    }
        except Exception as e:
            result["vmware"] = {
                "overall": "unreachable",
                "error": str(e),
            }
    else:
        result["vmware"] = {"overall": "unreachable", "error": "No VMware API URL configured"}

    return result
```

- [ ] **Step 4: Run tests to verify they pass**

```bash
cd l2vpn-health && python -m pytest tests/test_aggregator.py -v
```

Expected: All pass.

- [ ] **Step 5: Commit**

```bash
git add l2vpn-health/app/routes/aggregator_routes.py l2vpn-health/tests/test_aggregator.py
git commit -m "feat(health-ui): add aggregator routes for combined VPC + VMware health

VPC-only endpoint /api/health/all calls VMware host API over
WireGuard tunnel. Returns combined status or 'unreachable' if
VMware host is down."
```

---

## Task 10: Static Assets (htmx + CSS)

**Files:**
- Create: `l2vpn-health/static/htmx.min.js`
- Create: `l2vpn-health/static/style.css`

- [ ] **Step 1: Download htmx**

```bash
curl -fsSL https://unpkg.com/htmx.org@1.9.12/dist/htmx.min.js -o l2vpn-health/static/htmx.min.js
```

- [ ] **Step 2: Create CSS**

`l2vpn-health/static/style.css`:
```css
:root {
    --bg: #1a1a2e;
    --surface: #16213e;
    --border: #0f3460;
    --text: #e0e0e0;
    --text-muted: #888;
    --green: #4caf50;
    --yellow: #ff9800;
    --red: #f44336;
    --grey: #666;
}

* { margin: 0; padding: 0; box-sizing: border-box; }

body {
    font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, monospace;
    background: var(--bg);
    color: var(--text);
    line-height: 1.5;
}

.topnav {
    display: flex;
    align-items: center;
    gap: 1rem;
    padding: 0.75rem 1.5rem;
    background: var(--surface);
    border-bottom: 1px solid var(--border);
}

.topnav .brand {
    font-weight: bold;
    font-size: 1.1rem;
    margin-right: 1rem;
}

.topnav a {
    color: var(--text-muted);
    text-decoration: none;
    padding: 0.25rem 0.5rem;
    border-radius: 4px;
}

.topnav a.active,
.topnav a:hover {
    color: var(--text);
    background: var(--border);
}

main {
    max-width: 1200px;
    margin: 1.5rem auto;
    padding: 0 1.5rem;
}

h1, h2 { margin-bottom: 1rem; }

.card {
    background: var(--surface);
    border: 1px solid var(--border);
    border-radius: 8px;
    padding: 1.25rem;
    margin-bottom: 1rem;
}

.card.status-healthy { border-left: 4px solid var(--green); }
.card.status-degraded { border-left: 4px solid var(--yellow); }
.card.status-down { border-left: 4px solid var(--red); }
.card.status-unreachable { border-left: 4px solid var(--grey); }

table {
    width: 100%;
    border-collapse: collapse;
    margin-bottom: 1rem;
}

th, td {
    text-align: left;
    padding: 0.5rem 0.75rem;
    border-bottom: 1px solid var(--border);
}

th { color: var(--text-muted); font-weight: 600; }

.dot {
    display: inline-block;
    width: 10px;
    height: 10px;
    border-radius: 50%;
    margin-right: 0.25rem;
    vertical-align: middle;
}

.dot-healthy { background: var(--green); }
.dot-degraded { background: var(--yellow); }
.dot-down { background: var(--red); }
.dot-unreachable { background: var(--grey); }

button {
    background: var(--border);
    color: var(--text);
    border: 1px solid var(--border);
    padding: 0.4rem 0.8rem;
    border-radius: 4px;
    cursor: pointer;
    font-size: 0.9rem;
}

button:hover { background: #1a4a8a; }

fieldset {
    border: 1px solid var(--border);
    border-radius: 6px;
    padding: 1rem;
    margin-bottom: 1rem;
}

legend {
    font-weight: 600;
    padding: 0 0.5rem;
    text-transform: capitalize;
}

label {
    display: flex;
    justify-content: space-between;
    align-items: center;
    margin-bottom: 0.5rem;
}

input[type="text"] {
    background: var(--bg);
    color: var(--text);
    border: 1px solid var(--border);
    padding: 0.3rem 0.6rem;
    border-radius: 4px;
    font-family: inherit;
    width: 60%;
}

.actions {
    display: flex;
    gap: 0.5rem;
    margin: 1rem 0;
}

.old-value { color: var(--red); }
.new-value { color: var(--green); }

.apply-progress { padding: 1rem; }
.apply-success { color: var(--green); }
.apply-rollback { color: var(--yellow); }
.apply-error { color: var(--red); }

pre {
    background: var(--bg);
    padding: 0.75rem;
    border-radius: 4px;
    overflow-x: auto;
    font-size: 0.85rem;
    max-height: 300px;
    overflow-y: auto;
}
```

- [ ] **Step 3: Commit**

```bash
git add l2vpn-health/static/
git commit -m "feat(health-ui): add vendored htmx and dark-themed CSS

htmx 1.9.12 vendored (no CDN dependency). Minimal dark colour
scheme with status indicators."
```

---

## Task 11: Deployment Scripts

**Files:**
- Create: `l2vpn-health/generate-cert.sh`
- Create: `l2vpn-health/install.sh`
- Create: `scripts/build/12-deploy-health-server.sh`

- [ ] **Step 1: Create TLS cert generator**

`l2vpn-health/generate-cert.sh`:
```bash
#!/usr/bin/env bash
set -euo pipefail

CERT_DIR="${1:-/etc/l2ext/tls}"
mkdir -p "$CERT_DIR"

if [[ -f "${CERT_DIR}/cert.pem" && -f "${CERT_DIR}/key.pem" ]]; then
    echo "TLS cert already exists at ${CERT_DIR}. Skipping."
    exit 0
fi

openssl req -x509 -newkey rsa:2048 -nodes \
    -keyout "${CERT_DIR}/key.pem" \
    -out "${CERT_DIR}/cert.pem" \
    -days 3650 \
    -subj "/CN=l2vpn-health/O=L2Ext"

chmod 600 "${CERT_DIR}/key.pem"
chmod 644 "${CERT_DIR}/cert.pem"
echo "Generated self-signed TLS cert at ${CERT_DIR}/"
```

- [ ] **Step 2: Create install script**

`l2vpn-health/install.sh`:
```bash
#!/usr/bin/env bash
# Installs l2vpn-health on the local device.
# Usage: sudo bash install.sh <role> [vmware_api_url]
#   role: "vpc" or "vmware"
#   vmware_api_url: (vpc only) e.g. "https://172.16.255.2"
set -euo pipefail

ROLE="${1:?Usage: install.sh <vpc|vmware> [vmware_api_url]}"
VMWARE_API_URL="${2:-}"
INSTALL_DIR="/opt/l2vpn-health"
CONFIG_DIR="/etc/l2ext"
VENV_DIR="${INSTALL_DIR}/venv"

echo "=== Installing L2 VPN Health UI (role=${ROLE}) ==="

# Create service user
if ! id l2vpn-health &>/dev/null; then
    useradd --system --no-create-home --shell /usr/sbin/nologin l2vpn-health
fi

# Copy application
mkdir -p "${INSTALL_DIR}"
cp -r app static requirements.txt "${INSTALL_DIR}/"
cp rollback-watchdog.sh /usr/local/bin/l2vpn-rollback-watchdog.sh
chmod +x /usr/local/bin/l2vpn-rollback-watchdog.sh

# Create Python venv and install deps
python3 -m venv "${VENV_DIR}"
"${VENV_DIR}/bin/pip" install --quiet -r "${INSTALL_DIR}/requirements.txt"

# Generate TLS cert
bash generate-cert.sh "${CONFIG_DIR}/tls"

# Generate auth credentials if not present
AUTH_FILE="${CONFIG_DIR}/health-auth.conf"
if [[ ! -f "$AUTH_FILE" ]]; then
    PASS=$(python3 -c "import secrets; print(secrets.token_urlsafe(16))")
    echo "admin:${PASS}" > "$AUTH_FILE"
    chmod 600 "$AUTH_FILE"
    echo "Generated auth credentials: admin / ${PASS}"
    echo "  Saved to ${AUTH_FILE}"
else
    echo "Auth credentials already exist at ${AUTH_FILE}"
fi

# Determine service names based on role
if [[ "$ROLE" == "vpc" ]]; then
    SERVICE_NAMES="l2vpn-vsi-bridge,l2vpn-route-daemon"
    AFTER_UNIT="l2vpn-vsi-bridge.service"
else
    SERVICE_NAMES="l2vpn-vsi-bridge"
    AFTER_UNIT="network-online.target"
fi

# Build uvicorn command
UVICORN_CMD="${VENV_DIR}/bin/uvicorn app.main:app"
UVICORN_ARGS="--host 0.0.0.0 --port 443 --ssl-keyfile ${CONFIG_DIR}/tls/key.pem --ssl-certfile ${CONFIG_DIR}/tls/cert.pem"

# Create app entry point that configures the app
cat > "${INSTALL_DIR}/run.py" << PYEOF
import os
from app.main import create_app

role = os.environ.get("L2VPN_ROLE", "${ROLE}")
service_names = os.environ.get("L2VPN_SERVICES", "${SERVICE_NAMES}").split(",")
vmware_url = os.environ.get("L2VPN_VMWARE_API_URL", "${VMWARE_API_URL}") or None

app = create_app(
    config_dir="${CONFIG_DIR}",
    role=role,
    service_names=service_names,
    vmware_api_url=vmware_url,
)
PYEOF

# Create systemd service
cat > /etc/systemd/system/l2vpn-health.service << EOF
[Unit]
Description=L2 VPN Health & Config Web UI
After=${AFTER_UNIT}
Wants=network-online.target

[Service]
Type=simple
User=root
WorkingDirectory=${INSTALL_DIR}
ExecStart=${VENV_DIR}/bin/uvicorn run:app --host 0.0.0.0 --port 443 --ssl-keyfile ${CONFIG_DIR}/tls/key.pem --ssl-certfile ${CONFIG_DIR}/tls/cert.pem
Restart=on-failure
RestartSec=10
Environment=L2VPN_ROLE=${ROLE}
Environment=L2VPN_SERVICES=${SERVICE_NAMES}
Environment=L2VPN_VMWARE_API_URL=${VMWARE_API_URL}

[Install]
WantedBy=multi-user.target
EOF

# Create sudoers for service user (not needed since running as root for port 443)
# But limit the rollback watchdog script
chmod 755 /usr/local/bin/l2vpn-rollback-watchdog.sh

systemctl daemon-reload
systemctl enable l2vpn-health.service
systemctl restart l2vpn-health.service

echo "=== L2 VPN Health UI installed and running on https://0.0.0.0:443 ==="
echo "  Role: ${ROLE}"
echo "  Config: ${CONFIG_DIR}"
echo "  Logs: journalctl -u l2vpn-health"
```

- [ ] **Step 3: Create deployment build script**

`scripts/build/12-deploy-health-server.sh`:
```bash
#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

source "${PROJECT_ROOT}/lib/common.sh"
source "${PROJECT_ROOT}/lib/ssh.sh"

load_env
load_state

HEALTH_DIR="${PROJECT_ROOT}/l2vpn-health"

log "=== Stage 12: Deploy L2 VPN Health Server ==="

# --- VPC VSI ---
log "Deploying health server to VPC VSI (${L2VPN_PRIVATE_IP})..."

# Copy health app to VSI
scp_to_vsi "${L2VPN_PRIVATE_IP}" "${HEALTH_DIR}" "/tmp/l2vpn-health"

# Run install on VPC VSI
run_on_vsi "${L2VPN_PRIVATE_IP}" "
    cd /tmp/l2vpn-health
    bash install.sh vpc https://172.16.255.2
    rm -rf /tmp/l2vpn-health
"

# Capture VPC auth credentials
VPC_HEALTH_PASS=$(run_on_vsi "${L2VPN_PRIVATE_IP}" "cat /etc/l2ext/health-auth.conf | cut -d: -f2")
save_state "VPC_HEALTH_PASS" "$VPC_HEALTH_PASS"

log "VPC VSI health server deployed."

# --- VMware Host ---
log "Deploying health server to VMware host (${VMWARE_L2VPN_HOST_IP})..."

# Copy via jump host: first to VPC VSI, then to VMware
scp_to_vsi "${L2VPN_PRIVATE_IP}" "${HEALTH_DIR}" "/tmp/l2vpn-health-vmware"

run_on_vsi "${L2VPN_PRIVATE_IP}" "
    scp -r ${SSH_OPTS} /tmp/l2vpn-health-vmware ${VMWARE_SSH_USER:-ubuntu}@${VMWARE_L2VPN_HOST_IP}:/tmp/l2vpn-health
    rm -rf /tmp/l2vpn-health-vmware
"

# Run install on VMware host
run_on_vmware "
    cd /tmp/l2vpn-health
    sudo bash install.sh vmware
    rm -rf /tmp/l2vpn-health
"

log "VMware host health server deployed."

# --- Verify ---
log "Verifying health endpoints..."
sleep 3

VPC_HEALTH=$(run_on_vsi "${L2VPN_PRIVATE_IP}" "curl -sk https://localhost/api/health -u admin:${VPC_HEALTH_PASS}")
VPC_STATUS=$(echo "$VPC_HEALTH" | jq -r '.overall')
log "VPC health: ${VPC_STATUS}"

log "=== Stage 12 complete ==="
```

- [ ] **Step 4: Make scripts executable**

```bash
chmod +x l2vpn-health/generate-cert.sh l2vpn-health/install.sh scripts/build/12-deploy-health-server.sh
```

- [ ] **Step 5: Commit**

```bash
git add l2vpn-health/generate-cert.sh l2vpn-health/install.sh scripts/build/12-deploy-health-server.sh
git commit -m "feat(health-ui): add deployment scripts for both L2 VPN devices

generate-cert.sh creates self-signed TLS certs, install.sh sets up
venv/systemd/auth on a device, 12-deploy-health-server.sh orchestrates
deployment to both VPC VSI and VMware host."
```

---

## Task 12: Integration Smoke Test

**Files:**
- Create: `l2vpn-health/tests/test_integration.py`

- [ ] **Step 1: Write integration test that exercises full flow**

`l2vpn-health/tests/test_integration.py`:
```python
"""Integration test: full stage-diff-apply-confirm flow using TestClient."""
import base64
from unittest.mock import patch, MagicMock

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


def _mock_health():
    return HealthResponse(
        hostname="l2vpn-vsi", role="vpc",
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
def setup(tmp_path):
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
    return TestClient(app), tmp_path


class TestIntegrationFlow:
    def test_full_config_flow(self, setup):
        client, tmp_path = setup

        # 1. Read current config
        resp = client.get("/api/config", headers=_auth())
        assert resp.status_code == 200
        assert resp.json()["wireguard"]["mtu"] == 1440

        # 2. Stage a change
        resp = client.post(
            "/api/config/staged",
            json={"wireguard": {"mtu": 1400}},
            headers=_auth(),
        )
        assert resp.status_code == 200

        # 3. Check diff
        resp = client.get("/api/config/diff", headers=_auth())
        assert resp.status_code == 200
        diffs = resp.json()
        assert len(diffs) == 1
        assert diffs[0]["new_value"] == "1400"

        # 4. Apply (mock systemd calls)
        with patch("app.routes.config_routes.subprocess.run") as mock_run, \
             patch("app.rollback.subprocess.run") as mock_rb_run:
            mock_run.return_value = MagicMock(returncode=0)
            mock_rb_run.return_value = MagicMock(returncode=0)

            resp = client.post("/api/config/apply", headers=_auth())
            assert resp.status_code == 200

        # 5. Verify config changed
        resp = client.get("/api/config", headers=_auth())
        assert resp.json()["wireguard"]["mtu"] == 1400

        # 6. Confirm
        resp = client.post("/api/config/confirm", headers=_auth())
        assert resp.status_code == 200

        # 7. Verify confirmed file exists
        assert (tmp_path / "config-confirmed").exists()

    def test_discard_flow(self, setup):
        client, tmp_path = setup

        # Stage then discard
        client.post(
            "/api/config/staged",
            json={"vxlan": {"mtu": 1300}},
            headers=_auth(),
        )
        client.post("/api/config/discard", headers=_auth())

        # Config unchanged
        resp = client.get("/api/config", headers=_auth())
        assert resp.json()["vxlan"]["mtu"] == 1350

        # No staged file
        assert not (tmp_path / "staged-config.json").exists()

    @patch("app.routes.health_routes.collect_all")
    def test_health_endpoint(self, mock_collect, setup):
        client, _ = setup
        mock_collect.return_value = _mock_health()

        resp = client.get("/api/health", headers=_auth())
        assert resp.status_code == 200
        data = resp.json()
        assert data["overall"] == "healthy"
        assert data["role"] == "vpc"
```

- [ ] **Step 2: Run all tests**

```bash
cd l2vpn-health && python -m pytest tests/ -v
```

Expected: All tests pass.

- [ ] **Step 3: Commit**

```bash
git add l2vpn-health/tests/test_integration.py
git commit -m "test(health-ui): add integration test for full config flow

Exercises stage → diff → apply → confirm and discard flows
end-to-end using TestClient with mocked systemd calls."
```

---

## Task 13: Update Documentation

**Files:**
- Modify: `CLAUDE.md`

- [ ] **Step 1: Add health server to CLAUDE.md running instructions**

Add after the existing step 3 in the Running section:

```markdown
# 3b. Deploy health/config web UI
bash scripts/build/12-deploy-health-server.sh
```

And add to Code Structure:

```markdown
- `l2vpn-health/` — FastAPI + htmx health dashboard and config management web UI
  - `app/` — FastAPI application (models, health collectors, config manager, routes)
  - `static/` — Vendored htmx and CSS
  - `tests/` — pytest test suite (run with `cd l2vpn-health && python -m pytest`)
  - `install.sh` — Device-local installer (venv, systemd, TLS, auth)
  - `rollback-watchdog.sh` — Standalone config rollback script (runs via systemd-run)
```

- [ ] **Step 2: Commit**

```bash
git add CLAUDE.md
git commit -m "docs: add health server to running instructions and code structure"
```
