from __future__ import annotations

import subprocess

from fastapi import APIRouter, HTTPException, Request
from fastapi.responses import HTMLResponse

router = APIRouter()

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
    # Return HTML fragment if requested by htmx, JSON otherwise
    if request.headers.get("HX-Request"):
        return HTMLResponse(f"<pre>{result.stdout}</pre>")
    return {"service": name, "logs": result.stdout}


@router.post("/api/wireguard/rekey")
async def rekey_wireguard(request: Request):
    subprocess.run(
        ["sudo", "bash", "-c", "wg genkey > /etc/wireguard/private.key"],
        capture_output=True, text=True, timeout=10, check=True,
    )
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
        request,
        "services.html",
        {"services": services, "active": "services", "role": request.app.state.role},
    )
