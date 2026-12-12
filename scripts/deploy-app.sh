#!/usr/bin/env bash
#
# deploy-app.sh - deploy (or roll back) the app container on the EC2 host.
# Installed to /usr/local/bin by Terraform user data; invoked by CI via SSM.
#
#   deploy-app.sh <image-ref>   deploy image, smoke-test /health, auto-rollback on failure
#   deploy-app.sh --rollback    redeploy the previously running image
#   deploy-app.sh --status      print current / previous image
#
# Exit codes: 0 success, 1 deploy failed (previous version restored), 2 usage/config error
set -euo pipefail

CONFIG_FILE="${CONFIG_FILE:-/etc/devops-task/deploy.env}"
APP_ENV_FILE="${APP_ENV_FILE:-/etc/devops-task/app.env}"
STATE_DIR="${STATE_DIR:-/var/lib/devops-task}"
SMOKE_RETRIES="${SMOKE_RETRIES:-20}"
SMOKE_INTERVAL="${SMOKE_INTERVAL:-3}"

log() { printf '%s [deploy] %s\n' "$(date -u +%FT%TZ)" "$*"; }
die() { log "ERROR: $*"; exit 2; }

[[ -r "${CONFIG_FILE}" ]] || die "missing ${CONFIG_FILE}"
# shellcheck source=/dev/null
source "${CONFIG_FILE}"
: "${AWS_REGION:?}" "${LOG_GROUP:?}" "${HOST_PORT:?}" "${CONTAINER_NAME:?}"

CURRENT_FILE="${STATE_DIR}/current_image"
PREVIOUS_FILE="${STATE_DIR}/previous_image"
mkdir -p "${STATE_DIR}"

read_state() {
  if [[ -s "$1" ]]; then
    cat "$1"
  fi
}

start_container() {
  local image="$1" name="$2"
  docker run -d \
    --name "${name}" \
    --restart unless-stopped \
    --publish "${HOST_PORT}:8080" \
    --env-file "${APP_ENV_FILE}" \
    --read-only --tmpfs /tmp:rw,size=16m \
    --cap-drop ALL \
    --security-opt no-new-privileges:true \
    --memory 256m --cpus 0.5 \
    --stop-timeout 25 \
    --log-driver awslogs \
    --log-opt "awslogs-region=${AWS_REGION}" \
    --log-opt "awslogs-group=${LOG_GROUP}" \
    --log-opt "awslogs-stream=${HOSTNAME}/${name}" \
    --log-opt mode=non-blocking \
    --log-opt max-buffer-size=4m \
    "${image}" >/dev/null
}

smoke_test() {
  local i
  for ((i = 1; i <= SMOKE_RETRIES; i++)); do
    if curl -fsS -m 3 "http://127.0.0.1:${HOST_PORT}/health" >/dev/null 2>&1; then
      log "smoke test passed (attempt ${i})"
      return 0
    fi
    sleep "${SMOKE_INTERVAL}"
  done
  log "smoke test FAILED after ${SMOKE_RETRIES} attempts"
  return 1
}

deploy() {
  local new_image="$1" old_image backup="${CONTAINER_NAME}-previous"
  old_image="$(read_state "${CURRENT_FILE}")"
  log "deploying ${new_image} (current: ${old_image:-none})"

  # Pull first: if the pull fails nothing has changed yet.
  docker pull "${new_image}"

  docker rm -f "${backup}" >/dev/null 2>&1 || true
  if docker container inspect "${CONTAINER_NAME}" >/dev/null 2>&1; then
    # SIGTERM -> app drains in-flight requests (stop-timeout 25s)
    docker stop "${CONTAINER_NAME}" >/dev/null
    docker rename "${CONTAINER_NAME}" "${backup}"
  fi

  if start_container "${new_image}" "${CONTAINER_NAME}" && smoke_test; then
    docker rm -f "${backup}" >/dev/null 2>&1 || true
    if [[ -n "${old_image}" && "${old_image}" != "${new_image}" ]]; then
      printf '%s\n' "${old_image}" >"${PREVIOUS_FILE}"
    fi
    printf '%s\n' "${new_image}" >"${CURRENT_FILE}"
    docker image prune -af --filter "until=168h" >/dev/null 2>&1 || true
    log "deploy succeeded: ${new_image}"
    return 0
  fi

  log "deploy failed - rolling back to ${old_image:-<nothing>}"
  docker logs --tail 50 "${CONTAINER_NAME}" 2>&1 || true
  docker rm -f "${CONTAINER_NAME}" >/dev/null 2>&1 || true
  if docker container inspect "${backup}" >/dev/null 2>&1; then
    docker rename "${backup}" "${CONTAINER_NAME}"
    docker start "${CONTAINER_NAME}" >/dev/null
    smoke_test || log "WARNING: previous version is also unhealthy"
    log "rollback complete: running ${old_image}"
  fi
  return 1
}

rollback() {
  local previous
  previous="$(read_state "${PREVIOUS_FILE}")"
  [[ -n "${previous}" ]] || die "no previous image recorded in ${PREVIOUS_FILE}"
  log "manual rollback to ${previous}"
  deploy "${previous}"
}

case "${1:-}" in
  --rollback) rollback ;;
  --status)
    printf 'current:  %s\nprevious: %s\n' "$(read_state "${CURRENT_FILE}")" "$(read_state "${PREVIOUS_FILE}")"
    docker ps --filter "name=^${CONTAINER_NAME}$" --format 'running:  {{.Image}} ({{.Status}})'
    ;;
  "" | -h | --help)
    sed -n '3,10p' "$0"
    [[ -n "${1:-}" ]] || exit 2
    ;;
  -*) die "unknown option $1" ;;
  *) deploy "$1" ;;
esac
