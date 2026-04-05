from fastapi import APIRouter, Request
from fastapi.responses import HTMLResponse

from app.health import collect_all, collect_managed_routes, collect_network_peers, collect_route_daemon_logs, collect_system_info, collect_vni_management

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
        request,
        "fragments/health_card.html",
        {"devices": devices},
    )


@router.get("/api/network/peers")
async def get_network_peers(request: Request):
    return collect_network_peers()


@router.get("/api/route-daemon/logs")
async def get_route_daemon_logs(request: Request, lines: int = 30):
    return {"logs": collect_route_daemon_logs(lines)}


@router.get("/network/peers", response_class=HTMLResponse)
async def network_peers_fragment(request: Request):
    peers = collect_network_peers()
    templates = request.app.state.templates
    return templates.TemplateResponse(
        request,
        "fragments/network_peers.html",
        {"peers": peers},
    )


@router.get("/api/route-daemon/routes")
async def get_managed_routes(request: Request):
    return collect_managed_routes()


@router.get("/route-daemon/routes", response_class=HTMLResponse)
async def managed_routes_fragment(request: Request):
    routes = collect_managed_routes()
    templates = request.app.state.templates
    return templates.TemplateResponse(
        request,
        "fragments/managed_routes.html",
        {"routes": routes},
    )


@router.get("/route-daemon/logs", response_class=HTMLResponse)
async def route_daemon_logs_fragment(request: Request, lines: int = 30):
    logs = collect_route_daemon_logs(lines)
    templates = request.app.state.templates
    return templates.TemplateResponse(
        request,
        "fragments/route_daemon.html",
        {"logs": logs},
    )


@router.get("/api/system")
async def get_system_info(request: Request):
    return collect_system_info()


@router.get("/system/info", response_class=HTMLResponse)
async def system_info_fragment(request: Request):
    info = collect_system_info()
    templates = request.app.state.templates
    return templates.TemplateResponse(
        request,
        "fragments/system_info.html",
        {"info": info},
    )


@router.get("/api/vni")
async def get_vni_management(request: Request):
    return collect_vni_management()


@router.get("/vni/info", response_class=HTMLResponse)
async def vni_info_fragment(request: Request):
    info = collect_vni_management()
    templates = request.app.state.templates
    return templates.TemplateResponse(
        request,
        "fragments/vni_management.html",
        {"vni": info},
    )


@router.get("/dashboard", response_class=HTMLResponse)
async def dashboard_page(request: Request):
    role = request.app.state.role
    service_names = request.app.state.service_names
    health = collect_all(role, service_names)
    templates = request.app.state.templates
    devices = {health.hostname: health}
    return templates.TemplateResponse(
        request,
        "dashboard.html",
        {"devices": devices, "active": "dashboard", "role": role},
    )


@router.get("/network", response_class=HTMLResponse)
async def network_page(request: Request):
    role = request.app.state.role
    templates = request.app.state.templates
    return templates.TemplateResponse(
        request,
        "network.html",
        {"active": "network", "role": role},
    )


@router.get("/logs", response_class=HTMLResponse)
async def logs_page(request: Request):
    role = request.app.state.role
    service_names = request.app.state.service_names
    templates = request.app.state.templates
    return templates.TemplateResponse(
        request,
        "logs.html",
        {"active": "logs", "role": role, "service_names": service_names},
    )
