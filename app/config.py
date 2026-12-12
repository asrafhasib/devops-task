"""Runtime configuration, read exclusively from environment variables."""

from __future__ import annotations

import os
from dataclasses import dataclass

_VALID_LOG_LEVELS = {"DEBUG", "INFO", "WARNING", "ERROR", "CRITICAL"}


@dataclass(frozen=True)
class Settings:
    port: int
    log_level: str
    environment: str
    app_version: str
    app_name: str
    enable_debug_endpoints: bool
    shutdown_timeout: int

    @classmethod
    def from_env(cls) -> Settings:
        log_level = os.getenv("LOG_LEVEL", "INFO").upper()
        if log_level not in _VALID_LOG_LEVELS:
            log_level = "INFO"
        return cls(
            port=int(os.getenv("PORT", "8080")),
            log_level=log_level,
            environment=os.getenv("APP_ENV", "local"),
            app_version=os.getenv("APP_VERSION", "0.0.0-dev"),
            app_name=os.getenv("APP_NAME", "devops-task-app"),
            enable_debug_endpoints=os.getenv("ENABLE_DEBUG_ENDPOINTS", "false").lower()
            in {"1", "true", "yes"},
            shutdown_timeout=int(os.getenv("SHUTDOWN_TIMEOUT_SECONDS", "20")),
        )
