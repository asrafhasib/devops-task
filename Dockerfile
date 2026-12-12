# syntax=docker/dockerfile:1.7
#
# Multi-stage build:
#   1. builder  - python:3.11-slim (same CPython minor + Debian release as the
#                 runtime) installs pinned wheels into /install
#   2. runtime  - distroless python3 (no shell, no package manager), non-root
#
# Pin by digest in CI for full immutability, e.g.
#   docker buildx imagetools inspect python:3.11.14-slim-bookworm
# and replace the tag with tag@sha256:<digest>. Dependabot keeps both fresh.

ARG PYTHON_BUILDER_IMAGE=python:3.11.14-slim-bookworm
ARG RUNTIME_IMAGE=gcr.io/distroless/python3-debian12:nonroot

########################  builder  ########################
FROM ${PYTHON_BUILDER_IMAGE} AS builder

ENV PIP_NO_CACHE_DIR=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1 \
    PYTHONDONTWRITEBYTECODE=1

WORKDIR /build
COPY requirements.txt .
# --target puts packages in a self-contained dir we can copy into distroless.
RUN pip install --no-cache-dir --no-compile --target /install -r requirements.txt \
 && find /install -type d -name "__pycache__" -prune -exec rm -rf {} + \
 && rm -rf /install/bin

COPY app/ /build/app/
# Pre-compile bytecode at build time: the runtime filesystem is read-only.
RUN python -m compileall -q /install /build/app

########################  runtime  ########################
FROM ${RUNTIME_IMAGE} AS runtime

ARG APP_VERSION=0.0.0-dev
ARG VCS_REF=unknown
ARG BUILD_DATE=unknown

LABEL org.opencontainers.image.title="devops-task-app" \
      org.opencontainers.image.description="Small FastAPI service for the DevOps assessment" \
      org.opencontainers.image.version="${APP_VERSION}" \
      org.opencontainers.image.revision="${VCS_REF}" \
      org.opencontainers.image.created="${BUILD_DATE}" \
      org.opencontainers.image.source="https://github.com/CHANGE_ME/devops-task" \
      org.opencontainers.image.licenses="MIT" \
      org.opencontainers.image.base.name="gcr.io/distroless/python3-debian12:nonroot"

ENV PYTHONPATH=/opt/deps:/opt/service \
    PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    APP_VERSION=${APP_VERSION} \
    PORT=8080 \
    LOG_LEVEL=INFO \
    APP_ENV=production

WORKDIR /opt/service
COPY --from=builder --chown=65532:65532 /install /opt/deps
COPY --from=builder --chown=65532:65532 /build/app /opt/service/app

# distroless "nonroot" user (uid/gid 65532). Explicit numeric UID lets
# Kubernetes runAsNonRoot verify it without resolving /etc/passwd.
USER 65532:65532

EXPOSE 8080

# No shell or curl in distroless: probe with the Python interpreter itself.
HEALTHCHECK --interval=15s --timeout=3s --start-period=10s --retries=3 \
  CMD ["python3", "-c", "import os,urllib.request as u; u.urlopen('http://127.0.0.1:%s/health' % os.environ.get('PORT', '8080'), timeout=2)"]

# The distroless python image's ENTRYPOINT is python3; exec form so the
# process is PID 1 and receives SIGTERM directly.
ENTRYPOINT ["python3", "-m", "app"]
