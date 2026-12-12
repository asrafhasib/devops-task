import json
import logging

from app.config import Settings
from app.logging_config import JsonFormatter


def test_root_returns_banner(client):
    resp = client.get("/")
    assert resp.status_code == 200
    assert resp.json() == {
        "message": "Hello from DevOps Task!",
        "status": "running",
        "version": "9.9.9-test",
    }


def test_health_ok(client):
    resp = client.get("/health")
    assert resp.status_code == 200
    assert resp.json() == {"status": "ok"}


def test_metrics_exposes_prometheus_format(client):
    client.get("/")
    resp = client.get("/metrics")
    assert resp.status_code == 200
    assert resp.headers["content-type"].startswith("text/plain")
    body = resp.text
    assert 'http_requests_total{method="GET",path="/",status="200"}' in body
    assert "http_request_duration_seconds_bucket" in body
    assert "http_request_errors_total" in body
    assert 'app_info{env="test",version="9.9.9-test"} 1.0' in body


def test_error_is_counted(client):
    resp = client.get("/debug/error")
    assert resp.status_code == 500
    body = client.get("/metrics").text
    assert 'http_request_errors_total{method="GET",path="/debug/error"}' in body


def test_unknown_path_uses_single_label(client):
    assert client.get("/does-not-exist-123").status_code == 404
    body = client.get("/metrics").text
    assert 'path="unmatched"' in body
    assert "does-not-exist-123" not in body


def test_settings_from_env(monkeypatch):
    monkeypatch.setenv("PORT", "9000")
    monkeypatch.setenv("LOG_LEVEL", "debug")
    monkeypatch.setenv("APP_ENV", "staging")
    monkeypatch.setenv("ENABLE_DEBUG_ENDPOINTS", "false")
    s = Settings.from_env()
    assert s.port == 9000
    assert s.log_level == "DEBUG"
    assert s.environment == "staging"
    assert s.enable_debug_endpoints is False


def test_invalid_log_level_falls_back_to_info(monkeypatch):
    monkeypatch.setenv("LOG_LEVEL", "chatty")
    assert Settings.from_env().log_level == "INFO"


def test_json_formatter_emits_structured_fields():
    fmt = JsonFormatter("svc", "test", "1.2.3")
    record = logging.makeLogRecord(
        {"msg": "hello", "levelname": "INFO", "name": "app", "path": "/", "status": 200}
    )
    out = json.loads(fmt.format(record))
    assert out["msg"] == "hello"
    assert out["level"] == "info"
    assert out["service"] == "svc"
    assert out["path"] == "/"
    assert out["status"] == 200
