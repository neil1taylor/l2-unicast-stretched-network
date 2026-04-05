from fastapi import APIRouter, HTTPException, Request

from app.health import collect_all

router = APIRouter()


@router.get("/api/health")
async def get_health(request: Request):
    role = request.app.state.role
    service_names = request.app.state.service_names
    try:
        return collect_all(role, service_names)
    except Exception as exc:
        raise HTTPException(status_code=500, detail=str(exc)) from exc
