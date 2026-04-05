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
        request,
        "fragments/health_card.html",
        {"devices": devices},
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
        {"devices": devices, "active": "dashboard"},
    )
