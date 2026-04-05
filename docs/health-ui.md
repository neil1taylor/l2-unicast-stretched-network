# Health & Config Web UI

A browser-based dashboard for monitoring and managing the L2 VPN tunnel devices. Each L2 VPN device (VPC VSI and VMware host) runs a FastAPI web server on TCP 443 with self-signed TLS, accessible over the management VPN.

## What It Does

**Health Dashboard** — Real-time status of WireGuard tunnel, VXLAN bridge, FDB entries, routing, and systemd services. Auto-refreshes every 5 seconds. The VPC VSI aggregates both devices into a single view.

**Config Management** — View and modify tunnel parameters (WireGuard, VXLAN, bridge, route daemon) through the browser. Changes follow a stage-diff-apply workflow with automatic rollback if the change breaks connectivity.

**Service Control** — Restart, stop, or start systemd services. View journal logs. Regenerate WireGuard keys.

## Architecture

```
Browser (via management VPN)
    |
    +-- https://192.168.20.X/           <-- VPC VSI (aggregator + local)
    |       |
    |       +-- https://172.16.255.2/   <-- VMware host API (internal, over WireGuard)
    |
    +-- https://10.134.159.122/         <-- VMware host (direct access via VPN/TGW)
```

Each device runs the same FastAPI application. The VPC VSI adds an aggregator that calls the VMware host's API over the WireGuard tunnel and presents a combined dashboard.

## Deploy

After the tunnel is configured (scripts 10 and 11):

```bash
bash scripts/build/12-deploy-health-server.sh
```

This deploys to both devices automatically:
1. Copies the application to each device
2. Creates a Python venv and installs dependencies
3. Generates a self-signed TLS certificate
4. Creates Basic Auth credentials (printed to stdout on first run)
5. Installs and starts a systemd service (`l2vpn-health.service`)

Credentials are saved to `state/resources.env` as `VPC_HEALTH_PASS`.

## Access

Open in a browser (VPN must be connected):

- **VPC (aggregated view):** `https://192.168.20.X` — shows both devices
- **VMware (local view):** `https://10.134.159.122` — shows VMware device only

Login with `admin` and the password from the deploy output (or `state/resources.env`).

The browser will warn about the self-signed certificate — accept it.

## Config Change Workflow

Changing tunnel parameters through the UI follows a safe workflow:

1. **Edit** — modify values on the Config tab
2. **Review** — click "Review Changes" to see a diff of what will change
3. **Apply** — click "Apply" to write the new config and restart affected services
4. **Confirm or rollback** — a 60-second countdown starts. If the device is still reachable and healthy, click "Confirm" to keep the change. If you don't confirm (e.g., because the change broke connectivity and you can't reach the UI), the config automatically reverts after 60 seconds.

The rollback runs as a standalone systemd timer, independent of the web application. Even if the config change crashes the app, the rollback still fires.

## API

All endpoints require Basic Auth. Responses are JSON.

### Health

| Method | Path | Description |
|--------|------|-------------|
| GET | `/api/health` | Local device health status |
| GET | `/api/health/all` | Combined VPC + VMware health (VPC only) |

### Config

| Method | Path | Description |
|--------|------|-------------|
| GET | `/api/config` | Current running config |
| POST | `/api/config/staged` | Stage changes (partial JSON body) |
| GET | `/api/config/diff` | Diff between running and staged config |
| POST | `/api/config/apply` | Apply staged changes with rollback watchdog |
| POST | `/api/config/confirm` | Confirm applied changes (cancel rollback) |
| POST | `/api/config/discard` | Discard staged changes |

### Services

| Method | Path | Description |
|--------|------|-------------|
| POST | `/api/services/{name}/restart` | Restart a systemd service |
| POST | `/api/services/{name}/stop` | Stop a service |
| POST | `/api/services/{name}/start` | Start a service |
| GET | `/api/services/{name}/logs?lines=50` | Recent journal output |
| POST | `/api/wireguard/rekey` | Generate new WireGuard keypair |

Service names are restricted to `l2vpn-*` services only.

### Auto-generated docs

FastAPI provides interactive API documentation at `/docs` (Swagger UI).

## Health Status Logic

Each component reports one of three statuses:

| Status | Meaning |
|--------|---------|
| healthy | Component operating normally |
| degraded | Component operational but needs attention |
| down | Component not functioning |

**Overall status** is the worst of all component statuses:

| Condition | Status |
|-----------|--------|
| WireGuard handshake > 150s old | degraded |
| Bridge FDB dynamic entries < 2 | degraded |
| ARP suppression (neigh_suppress) disabled | degraded |
| No host routes | degraded |
| Systemd service not active | degraded |
| Bridge operstate not UP | down |
| WireGuard interface missing | down |
| Systemd service failed | down |

## Files

```
l2vpn-health/
    app/
        main.py              # FastAPI app factory, Basic Auth
        models.py            # Pydantic models (health + config)
        health.py            # Health collectors (shell out to ip, wg, bridge)
        config_manager.py    # Read/write l2ext.conf, stage/diff/apply
        rollback.py          # Rollback watchdog launcher (systemd-run)
        routes/
            health_routes.py     # /api/health, /dashboard
            config_routes.py     # /api/config/*, /config
            service_routes.py    # /api/services/*, /services
            aggregator_routes.py # /api/health/all (VPC only)
        templates/           # Jinja2 + htmx templates
    static/
        htmx.min.js          # Vendored (no CDN dependency)
        style.css            # Dark-themed minimal CSS
    tests/                   # pytest suite (59 tests)
    install.sh               # Device-local installer
    generate-cert.sh         # Self-signed TLS cert generator
    rollback-watchdog.sh     # Standalone rollback script
    requirements.txt         # Python dependencies
```

## Logs and Troubleshooting

```bash
# View health UI service logs
journalctl -u l2vpn-health -f

# Check service status
systemctl status l2vpn-health

# Test the API from the device
curl -sk https://localhost/api/health -u admin:PASSWORD

# Check rollback watchdog
journalctl -t l2vpn-rollback
```

## Running Tests Locally

```bash
cd l2vpn-health
python3 -m venv .venv
.venv/bin/pip install -r requirements-dev.txt
.venv/bin/python -m pytest tests/ -v
```
