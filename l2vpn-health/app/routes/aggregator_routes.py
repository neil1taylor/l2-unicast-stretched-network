from __future__ import annotations

import httpx
from fastapi import APIRouter, Request, Response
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


async def _proxy_to_vmware(request: Request, path: str, method: str = "GET") -> Response:
    """Proxy a request to the VMware host over the WireGuard tunnel."""
    vmware_url = request.app.state.vmware_api_url
    vmware_auth = request.app.state.vmware_api_auth

    if not vmware_url:
        return Response(content="VMware API URL not configured", status_code=502)

    target_url = f"{vmware_url}/{path}"

    # Forward query params
    if request.url.query:
        target_url += f"?{request.url.query}"

    # Forward relevant headers
    headers = {}
    if "HX-Request" in request.headers:
        headers["HX-Request"] = request.headers["HX-Request"]

    try:
        async with httpx.AsyncClient(verify=False, timeout=15.0) as client:
            if method == "GET":
                resp = await client.get(target_url, auth=vmware_auth, headers=headers)
            else:
                body = await request.body()
                resp = await client.request(
                    method, target_url, auth=vmware_auth, headers=headers, content=body,
                )

        content = resp.content
        content_type = resp.headers.get("content-type", "")

        # Rewrite internal links in HTML responses to use /vmware/ prefix
        if "text/html" in content_type:
            text = content.decode("utf-8", errors="replace")
            # Rewrite href="/..." and hx-get="/..." etc. but not /static/ (shared assets)
            import re
            text = re.sub(
                r'(href|hx-get|hx-post|action)="(/(?!static/|vmware/))',
                r'\1="/vmware\2',
                text,
            )
            content = text.encode("utf-8")

        return Response(
            content=content,
            status_code=resp.status_code,
            media_type=content_type,
        )
    except Exception as e:
        return Response(content=f"Cannot reach VMware host: {e}", status_code=502)


@router.get("/vmware/{path:path}")
async def proxy_vmware_get(request: Request, path: str):
    return await _proxy_to_vmware(request, path, "GET")


@router.post("/vmware/{path:path}")
async def proxy_vmware_post(request: Request, path: str):
    return await _proxy_to_vmware(request, path, "POST")
