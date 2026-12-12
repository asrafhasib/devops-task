"""DevOps task web service.

Endpoints:
  GET /         -> service banner with version
  GET /health   -> liveness / readiness probe
  GET /metrics  -> Prometheus exposition format
"""

from __future__ import annotations

import logging
import time
from collections.abc import AsyncIterator, Awaitable, Callable
from contextlib import asynccontextmanager

from fastapi import FastAPI, Request, Response
from fastapi.responses import JSONResponse
from prometheus_client import CONTENT_TYPE_LATEST, generate_latest
from starlette.routing import Match

from app.config import Settings
from app.logging_config import configure_logging
from app.metrics import APP_INFO, ERROR_COUNT, IN_PROGRESS, REQUEST_COUNT, REQUEST_LATENCY

settings = Settings.from_env()
configure_logging(settings.log_level, settings.app_name, settings.environment, settings.app_version)
log = logging.getLogger("app")

# Requests to these paths are not logged at INFO (probe/scrape noise).
_QUIET_PATHS = {"/health", "/metrics"}


@asynccontextmanager
async def lifespan(_: FastAPI) -> AsyncIterator[None]:
    APP_INFO.labels(version=settings.app_version, env=settings.environment).set(1)
    log.info("application started", extra={"port": settings.port})
    yield
    # Runs after uvicorn has stopped accepting connections and drained
    # in-flight requests on SIGTERM.
    log.info("application shutting down gracefully")


app = FastAPI(title=settings.app_name, version=settings.app_version, lifespan=lifespan)


def _route_template(request: Request) -> str:
    """Return the matched route template (e.g. /items/{id}) to keep metric
    label cardinality bounded. Unknown paths collapse into one label."""
    for route in request.app.router.routes:
        match, _ = route.matches(request.scope)
        if match == Match.FULL:
            return getattr(route, "path", "unmatched")
    return "unmatched"


@app.middleware("http")
async def observe_requests(
    request: Request, call_next: Callable[[Request], Awaitable[Response]]
) -> Response:
    path = _route_template(request)
    method = request.method
    start = time.perf_counter()
    status = 500
    IN_PROGRESS.inc()
    try:
        response = await call_next(request)
        status = response.status_code
        return response
    except Exception:
        log.exception("unhandled exception", extra={"method": method, "path": path})
        return JSONResponse({"detail": "internal server error"}, status_code=500)
    finally:
        duration = time.perf_counter() - start
        IN_PROGRESS.dec()
        REQUEST_COUNT.labels(method=method, path=path, status=str(status)).inc()
        REQUEST_LATENCY.labels(method=method, path=path).observe(duration)
        if status >= 500:
            ERROR_COUNT.labels(method=method, path=path).inc()
        if status >= 500:
            level = logging.ERROR
        elif status >= 400:
            level = logging.WARNING
        else:
            level = logging.INFO
        if path in _QUIET_PATHS and level == logging.INFO:
            level = logging.DEBUG
        log.log(
            level,
            "request completed",
            extra={
                "method": method,
                "path": path,
                "status": status,
                "duration_ms": round(duration * 1000, 2),
                "client": request.client.host if request.client else None,
            },
        )


@app.get("/")
async def root() -> dict[str, str]:
    return {
        "message": "Hello from DevOps Task!",
        "status": "running",
        "version": settings.app_version,
    }


@app.get("/health")
async def health() -> dict[str, str]:
    return {"status": "ok"}


@app.get("/metrics")
async def metrics() -> Response:
    return Response(generate_latest(), media_type=CONTENT_TYPE_LATEST)


if settings.enable_debug_endpoints:

    @app.get("/debug/error")
    async def debug_error() -> Response:
        """Returns HTTP 500 on purpose. Used to demo alerts and dashboards.
        Only registered when ENABLE_DEBUG_ENDPOINTS=true."""
        log.error("simulated failure requested")
        return JSONResponse({"detail": "simulated error"}, status_code=500)
