from __future__ import annotations

import subprocess

from fastapi import APIRouter, HTTPException, Request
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
        return {"status": "applied", "affected_sections": affected}
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))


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
        request,
        "config.html",
        {"config": config_dict, "active": "config", "role": request.app.state.role},
    )


@router.post("/config/stage", response_class=HTMLResponse)
async def stage_from_form(request: Request):
    form = await request.form()
    mgr = request.app.state.config_manager
    cfg = mgr.read_config()
    templates = request.app.state.templates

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
        request,
        "fragments/config_diff.html",
        {"diffs": diffs},
    )


@router.post("/config/apply", response_class=HTMLResponse)
async def apply_from_ui(request: Request):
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
            request,
            "fragments/apply_progress.html",
            {"state": "applying", "timeout": 60},
        )
    except Exception as e:
        return templates.TemplateResponse(
            request,
            "fragments/apply_progress.html",
            {"state": "error", "error": str(e)},
        )


@router.post("/config/confirm", response_class=HTMLResponse)
async def confirm_from_ui(request: Request):
    rollback = request.app.state.rollback_manager
    templates = request.app.state.templates
    rollback.confirm()
    return templates.TemplateResponse(
        request,
        "fragments/apply_progress.html",
        {"state": "confirmed"},
    )


@router.post("/config/rollback-now", response_class=HTMLResponse)
async def rollback_now(request: Request):
    mgr = request.app.state.config_manager
    rollback = request.app.state.rollback_manager
    templates = request.app.state.templates

    mgr.restore()
    rollback.confirm()

    for svc in request.app.state.service_names:
        subprocess.run(["sudo", "systemctl", "restart", svc], check=False)

    return templates.TemplateResponse(
        request,
        "fragments/apply_progress.html",
        {"state": "rolled_back"},
    )
