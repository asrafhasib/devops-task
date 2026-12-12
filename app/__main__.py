"""Entrypoint: `python -m app`.

Uvicorn installs SIGTERM/SIGINT handlers: on SIGTERM it stops accepting new
connections, waits up to SHUTDOWN_TIMEOUT_SECONDS for in-flight requests, runs
the FastAPI lifespan shutdown, then exits 0.
"""

import uvicorn

from app.main import settings


def main() -> None:
    uvicorn.run(
        "app.main:app",
        host="0.0.0.0",  # noqa: S104 - must listen on all interfaces inside a container
        port=settings.port,
        log_config=None,  # keep our JSON logging configuration
        access_log=False,
        proxy_headers=True,
        timeout_graceful_shutdown=settings.shutdown_timeout,
        server_header=False,
    )


if __name__ == "__main__":
    main()
