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
            vmware_auth = request.app.state.vmware_api_auth
            async with httpx.AsyncClient(verify=False, timeout=10.0) as client:
                resp = await client.get(
                    f"{vmware_url}/api/health",
                    auth=vmware_auth,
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
