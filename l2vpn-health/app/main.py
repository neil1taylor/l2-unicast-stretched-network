from __future__ import annotations

import secrets
from pathlib import Path
from typing import Optional

from fastapi import Depends, FastAPI, HTTPException, Request, status
from fastapi.responses import HTMLResponse, RedirectResponse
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


def _load_vmware_credentials(config_dir: str) -> Optional[tuple[str, str]]:
    """Load VMware host health API credentials for aggregator calls."""
    auth_path = Path(config_dir) / "vmware-health-auth.conf"
    if not auth_path.exists():
        return None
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

    # Determine peer device URL (browser-accessible, not tunnel IPs)
    # VPC peer: use WireGuard endpoint IP (classic VLAN, reachable via VPN/TGW)
    # VMware peer: use WireGuard endpoint IP (VPC private IP, reachable via VPN)
    if role == "vpc":
        conf = ConfigManager(config_dir=config_dir).read_config()
        peer_endpoint = conf.wireguard.peer_endpoint  # e.g. "10.134.159.122:51820"
        peer_ip = peer_endpoint.split(":")[0] if peer_endpoint else ""
        peer_url = f"https://{peer_ip}" if peer_ip else ""
    elif role == "vmware":
        conf = ConfigManager(config_dir=config_dir).read_config()
        peer_endpoint = conf.wireguard.peer_endpoint  # e.g. "192.168.20.4:51820"
        peer_ip = peer_endpoint.split(":")[0] if peer_endpoint else ""
        peer_url = f"https://{peer_ip}" if peer_ip else ""
    else:
        peer_url = ""

    app.state.config_manager = config_manager
    app.state.rollback_manager = rollback_manager
    app.state.role = role
    app.state.service_names = service_names
    app.state.vmware_api_url = vmware_api_url
    app.state.vmware_api_auth = _load_vmware_credentials(config_dir) if role == "vpc" else None
    app.state.templates = templates
    app.state.verify_auth = verify_auth
    app.state.peer_url = peer_url

    # Make role and peer_url available to all templates
    templates.env.globals["role"] = role
    templates.env.globals["peer_url"] = peer_url

    @app.get("/")
    async def root():
        return RedirectResponse(url="/dashboard")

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
