#!/usr/bin/env bash
#
# k8s-rollout-demo.sh - prove a zero-downtime rolling update and a rollback.
#
#  1. builds devops-task-app:<NEW_VERSION> and loads it into kind
#  2. fires continuous requests at the ingress while the update rolls out
#  3. reports how many requests failed (expected: 0)
#  4. rolls back with `kubectl rollout undo` (again under load)
#
# Output is also written to docs/k8s-rollout-demo-output.txt for the README.
set -euo pipefail

CLUSTER_NAME="${CLUSTER_NAME:-devops-task}"
NAMESPACE="${NAMESPACE:-devops-task}"
NEW_VERSION="${NEW_VERSION:-1.1.0}"
URL="${URL:-http://localhost/}"
REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_FILE="${REPO_ROOT}/docs/k8s-rollout-demo-output.txt"
DEPLOY="deployment/devops-task-app"
K=(kubectl -n "${NAMESPACE}")

mkdir -p "${REPO_ROOT}/docs"
exec > >(tee "${OUT_FILE}") 2>&1

run() { printf '\n$ %s\n' "$*"; "$@"; }

LOAD_PID=""
RESULTS=""
cleanup() {
  if [[ -n "${LOAD_PID}" ]]; then
    kill "${LOAD_PID}" 2>/dev/null || true
  fi
  if [[ -n "${RESULTS}" ]]; then
    rm -f "${RESULTS}"
  fi
}
trap cleanup EXIT

# Sends a request every 50ms and records the HTTP status code (000 = connection error).
start_load() {
  RESULTS="$(mktemp)"
  (
    while true; do
      curl -s -o /dev/null -m 2 -w '%{http_code}\n' "${URL}" >>"${RESULTS}" || true
      sleep 0.05
    done
  ) &
  LOAD_PID=$!
}

stop_load() {
  kill "${LOAD_PID}" 2>/dev/null || true
  wait "${LOAD_PID}" 2>/dev/null || true
  LOAD_PID=""
  local total failed
  total=$(wc -l <"${RESULTS}")
  failed=$(grep -vc '^200$' "${RESULTS}" || true)
  printf '\n>>> requests sent during rollout: %s, non-200 responses: %s\n' "${total}" "${failed}"
  sort "${RESULTS}" | uniq -c
  rm -f "${RESULTS}"
  RESULTS=""
}

echo "### Build and load ${NEW_VERSION}"
run docker build -q --build-arg "APP_VERSION=${NEW_VERSION}" -t "devops-task-app:${NEW_VERSION}" "${REPO_ROOT}"
run "${REPO_ROOT}/scripts/load-image.sh" "devops-task-app:${NEW_VERSION}"

echo; echo "### Before"
printf '\n$ curl -s %s\n' "${URL}"
curl -fsS --retry 15 --retry-delay 2 --retry-all-errors "${URL}" ||
  { echo "[ERROR] ${URL} is not reachable - check the ingress (RUNBOOK 5.5) or set URL=..."; exit 1; }
echo
run "${K[@]}" get pods -o wide

echo; echo "### Rolling update to ${NEW_VERSION} under load"
start_load
sleep 2
run "${K[@]}" set image "${DEPLOY}" "app=devops-task-app:${NEW_VERSION}"
run "${K[@]}" annotate "${DEPLOY}" kubernetes.io/change-cause="update to devops-task-app:${NEW_VERSION}" --overwrite
run "${K[@]}" rollout status "${DEPLOY}" --timeout=180s
sleep 3
stop_load
run curl -s "${URL}"; echo
run "${K[@]}" rollout history "${DEPLOY}"

echo; echo "### Rollback with kubectl rollout undo under load"
start_load
sleep 2
run "${K[@]}" rollout undo "${DEPLOY}"
run "${K[@]}" rollout status "${DEPLOY}" --timeout=180s
sleep 3
stop_load
run curl -s "${URL}"; echo
run "${K[@]}" rollout history "${DEPLOY}"
run "${K[@]}" get pods -o wide

echo; echo "Saved to ${OUT_FILE}"
