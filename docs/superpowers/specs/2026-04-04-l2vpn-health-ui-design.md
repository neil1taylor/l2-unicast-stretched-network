# L2 VPN Health & Config Web UI — Design Spec

## Overview

Add a web-based health dashboard and configuration management UI to both L2 VPN devices (VPC VSI and VMware host). Each device runs a FastAPI + htmx application on TCP 443 with self-signed TLS. The VPC VSI additionally acts as an aggregator, pulling health data from the VMware host and presenting a unified view.

## Goals

- Real-time visibility into tunnel, bridge, and service health without SSH
- Config changes via browser with stage-diff-apply workflow
- Automatic rollback if a config change breaks connectivity
- JSON API for scripting/automation alongside the HTML UI

## Non-Goals

- Public internet access (VPN-only)
- Multi-user RBAC (single Basic Auth credential)
- Historical metrics or time-series data
- BUM traffic monitoring (project is unicast-only)

## Architecture

```
Browser (via management VPN)
    │
    ├── https://192.168.20.X/           ← VPC VSI (aggregator + local)
    │       │
    │       └── https://172.16.255.2/   ← VMware host API (internal, over WireGuard)
    │
    └── https://10.134.159.122/         ← VMware host (direct browser access via VPN/TGW)
```

### Device Roles

**VPC VSI:**
1. Local health data collection (tunnel, bridge, routes, services)
2. Local config management (WireGuard, VXLAN, bridge, route daemon)
3. Aggregator — calls VMware host API over WireGuard tunnel and merges both devices into a single dashboard

**VMware host:**
1. Local health data collection
2. Local config management

Both apps expose identical API surfaces for local operations. The aggregator is VPC-only code. The aggregator does NOT proxy config changes to the VMware host — each device's config is managed on its own page. This prevents a bad config push from VPC cascading to VMware and leaving both unreachable.

### Authentication

HTTP Basic Auth over TLS. Credentials stored in `/etc/l2ext/health-auth.conf`. Self-signed certificate generated at install time. No HTTP fallback — TLS only.

## Health Dashboard

### Data Model

Each device exposes `GET /api/health`:

```json
{
  "timestamp": "2026-04-04T14:30:00Z",
  "hostname": "l2vpn-vsi",
  "role": "vpc",
  "overall": "healthy",
  "components": {
    "wireguard": {
      "status": "healthy",
      "interface": "wg0",
      "peer_endpoint": "10.134.159.122:51820",
      "last_handshake_secs": 12,
      "tx_bytes": 1048576,
      "rx_bytes": 2097152
    },
    "vxlan": {
      "status": "healthy",
      "interface": "vxlan0",
      "vni": 100,
      "remote_ip": "172.16.255.2",
      "neigh_suppress": true
    },
    "bridge": {
      "status": "healthy",
      "interface": "br0",
      "mac": "02:00:04:00:05:06",
      "operstate": "up",
      "ports": ["ens3", "vxlan0"],
      "fdb_dynamic_count": 4
    },
    "routing": {
      "status": "healthy",
      "host_routes": [
        {"dest": "192.168.10.50/32", "via": "192.168.10.253"},
        {"dest": "192.168.10.60/32", "via": "192.168.10.253"}
      ]
    },
    "services": {
      "l2vpn-vsi-bridge": "active",
      "l2vpn-route-daemon": "active"
    }
  }
}
```

VMware host returns the same structure with `"role": "vmware"`, its own interface names (ens192, ens224), and no route daemon in services.

### Overall Status Logic

- **healthy** — all components healthy
- **degraded** — WireGuard handshake > 150s, or FDB dynamic count < 2, or a service not active
- **down** — WireGuard interface missing, or bridge not up

### Aggregator

`GET /api/health/all` (VPC only) returns `{"vpc": {...}, "vmware": {...}}`. If the VMware host is unreachable, its entry shows `"overall": "unreachable"` with the error message.

The htmx dashboard auto-polls `GET /health/dashboard` (HTML fragment) every 5 seconds.

## Config Management

### Data Model

`GET /api/config` returns the current running config:

```json
{
  "wireguard": {
    "port": 51820,
    "local_ip": "172.16.255.1/30",
    "peer_endpoint": "10.134.159.122:51820",
    "peer_public_key": "abc123...",
    "persistent_keepalive": 25,
    "mtu": 1440
  },
  "vxlan": {
    "vni": 100,
    "port": 4789,
    "remote_ip": "172.16.255.2",
    "mtu": 1350
  },
  "bridge": {
    "interface": "br0",
    "ip": "192.168.20.14/24",
    "mac_source": "vni"
  },
  "route_daemon": {
    "poll_interval": 60,
    "subnet_a_id": "0717-xxxx",
    "gateway": "192.168.10.253"
  }
}
```

### Change Workflow: Stage → Diff → Apply with Rollback

1. **Stage:** `POST /api/config/staged` with partial JSON (only changed fields). Saved to `/etc/l2ext/staged-config.json`.

2. **Diff:** `GET /api/config/diff` returns structured diff between running and staged config. UI renders as side-by-side comparison.

3. **Apply:** `POST /api/config/apply` triggers:
   - Backup current config to `/etc/l2ext/config-backup.json`
   - Write staged values to `/etc/l2ext/l2ext.conf`
   - Restart only affected service(s) — e.g., MTU change restarts bridge, poll interval change restarts route daemon
   - Start rollback watchdog (see below)
   - UI shows countdown with health polling

4. **Confirm:** `POST /api/config/confirm` — user clicks "Confirm" to cancel the watchdog and keep the new config.

5. **Discard:** `POST /api/config/discard` clears staged config without applying.

### Service Control

- `POST /api/services/{name}/restart` — restart a systemd service
- `POST /api/services/{name}/stop` / `start`
- `GET /api/services/{name}/logs?lines=50` — recent journal output

### Key Regeneration

`POST /api/wireguard/rekey` — generates new WireGuard keypair, stages the public key change. UI warns that the other side must update its peer config.

## Rollback Watchdog

### Problem

A bad config change can make the device unreachable over VPN. The user can't click "undo" if they can't reach the UI.

### Mechanism

```
User clicks "Apply"
    │
    ├── 1. Backup current config → /etc/l2ext/config-backup.json
    ├── 2. Write staged config → /etc/l2ext/l2ext.conf
    ├── 3. Restart affected service(s)
    ├── 4. Start rollback watchdog via systemd-run --on-active=60s
    │       └── /usr/local/bin/l2vpn-rollback-watchdog.sh
    │           - Checks if /etc/l2ext/config-confirmed exists
    │           - If NOT confirmed: restore backup, restart services, log rollback
    │           - If confirmed: exit cleanly
    │
    └── 5. UI shows countdown + health checks + "Confirm" button
            │
            ├── Health returns healthy → "Confirm" button enabled
            │   └── User clicks Confirm → writes config-confirmed, cancels timer
            │
            └── Countdown expires → automatic rollback
```

### Why a Separate Process

The watchdog runs as a `systemd-run` transient timer, not in the FastAPI process. If the config change crashes the app or breaks its network binding, the watchdog still fires.

### Edge Cases

| Scenario | Outcome |
|----------|---------|
| App crashes during apply | Watchdog already scheduled, rolls back |
| User loses VPN connectivity | Can't confirm, watchdog rolls back, tunnel restores, user reconnects |
| Config is fine but user walks away | Rolls back after 60s (safe default) |
| Rollback itself fails | Logged to syslog, backup file preserved for manual recovery |

The confirm file (`/etc/l2ext/config-confirmed`) is deleted at the start of each new apply cycle.

## Project Structure

```
l2vpn-health/
├── app/
│   ├── __init__.py
│   ├── main.py              # FastAPI app, TLS, auth middleware
│   ├── config.py            # Pydantic models for l2ext.conf, staged config
│   ├── health.py            # Health collectors (subprocess with arg lists)
│   ├── routes/
│   │   ├── health.py        # /api/health, /health/dashboard (htmx)
│   │   ├── config.py        # /api/config, staged, apply, confirm, discard
│   │   ├── services.py      # /api/services/{name}/restart, logs
│   │   └── aggregator.py    # /api/health/all, /dashboard (VPC only)
│   ├── rollback.py          # Rollback watchdog launcher (systemd-run)
│   └── templates/
│       ├── base.html         # Layout, nav, htmx + CSS
│       ├── dashboard.html    # Health dashboard (both devices)
│       ├── config.html       # Config editor with diff view
│       ├── config_diff.html  # Diff fragment (htmx swap target)
│       ├── services.html     # Service control + log viewer
│       └── fragments/
│           ├── health_card.html
│           └── apply_progress.html
├── static/
│   ├── htmx.min.js          # Vendored (no CDN)
│   └── style.css            # Minimal custom styles
├── rollback-watchdog.sh      # Standalone rollback script
├── generate-cert.sh          # Self-signed TLS cert generator
├── requirements.txt          # fastapi, uvicorn, httpx, jinja2, python-multipart
└── install.sh                # Deploy app, systemd service, certs, auth
```

## Deployment

New build script `scripts/build/12-deploy-health-server.sh`:

1. SCP `l2vpn-health/` to each device
2. Create Python venv and install dependencies
3. Generate self-signed TLS certificate
4. Create auth credentials (prompt or generate random password)
5. Create `l2vpn-health` system user with limited sudoers
6. Install and enable `l2vpn-health.service`
7. Copy `rollback-watchdog.sh` to `/usr/local/bin/`

VMware host deployment uses SSH-via-jump-host (same pattern as script 11).

### Systemd Service

- `ExecStart`: uvicorn with `--ssl-keyfile` / `--ssl-certfile` on port 443
- `After`: `l2vpn-vsi-bridge.service` (VPC) or `network-online.target` (VMware)
- `Restart`: on-failure
- Runs as `l2vpn-health` user

### Security

- Dedicated service user with sudo limited to: `systemctl restart/stop/start l2vpn-*`, `journalctl -u l2vpn-*`, `ip`, `wg show`, `bridge fdb show`
- Health collectors use `subprocess.run()` with argument lists — no `shell=True`
- TLS only, no HTTP redirect
- Basic Auth on all endpoints

## UI Design

### Navigation

Top bar with three tabs: **Dashboard** | **Config** | **Services**

### Dashboard Tab

- Two side-by-side cards: "VPC VSI" and "VMware Host" (VMware's own page shows one card)
- Component rows: WireGuard, VXLAN, Bridge, Routing, Services
- Status dots: green = healthy, yellow = degraded, red = down, grey = unreachable
- Rows expandable via htmx to show detail (handshake age, TX/RX, FDB entries)
- Auto-refresh every 5s via `hx-trigger="every 5s"`

### Config Tab

- Form with current config values grouped by section
- Edited fields highlighted as "staged"
- "Review Changes" → diff panel (old vs new)
- "Apply" → countdown bar with health polling:
  - Healthy → "Confirm" + "Roll Back Now" buttons
  - Countdown expires → automatic rollback with notification
- "Discard" to clear staged changes

### Services Tab

- Systemd service list with state (active/inactive/failed)
- Restart / Stop / Start buttons
- "View Logs" expands to journal output (last 50 lines)
- WireGuard rekey button with coordination warning

### Styling

Minimal CSS — system font stack, utility classes for status colours and layout. No framework. Dark-friendly colour scheme.
