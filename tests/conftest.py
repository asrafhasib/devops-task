import os

# Must be set before app.main is imported (settings are read at import time).
os.environ.setdefault("APP_VERSION", "9.9.9-test")
os.environ.setdefault("APP_ENV", "test")
os.environ.setdefault("ENABLE_DEBUG_ENDPOINTS", "true")

import pytest
from fastapi.testclient import TestClient

from app.main import app


@pytest.fixture()
def client():
    with TestClient(app) as c:
        yield c
