#!/usr/bin/env bash
#
# kind-up.sh - create the local kind cluster and deploy the app.
#
#   ./scripts/kind-up.sh            # build 1.0.0, create cluster, deploy
#   APP_VERSION=1.2.0 ./scripts/kind-up.sh
#
# Idempotent: re-running skips what already exists.
set -euo pipefail

CLUSTER_NAME="${CLUSTER_NAME:-devops-task}"
NAMESPACE="${NAMESPACE:-devops-task}"
APP_VERSION="${APP_VERSION:-1.0.0}"
IMAGE="devops-task-app:${APP_VERSION}"
INGRESS_NGINX_MANIFEST="${INGRESS_NGINX_MANIFEST:-https://kind.sigs.k8s.io/examples/ingress/deploy-ingress-nginx.yaml}"
METRICS_SERVER_VERSION="${METRICS_SERVER_VERSION:-v0.8.0}"

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"

log() { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
die() { printf '[ERROR] %s\n' "$*" >&2; exit 1; }

for cmd in docker kind kubectl; do
  command -v "${cmd}" >/dev/null 2>&1 || die "${cmd} is not installed (see README: Kubernetes on kind)"
done
docker info >/dev/null 2>&1 || die "Docker is not running. Start Docker Desktop and enable WSL integration."

log "Creating kind cluster '${CLUSTER_NAME}' (if missing)"
if kind get clusters 2>/dev/null | grep -qx "${CLUSTER_NAME}"; then
  echo "cluster already exists"
else
  kind create cluster --config "${REPO_ROOT}/k8s/kind-config.yaml" --wait 120s
fi
kubectl config use-context "kind-${CLUSTER_NAME}" >/dev/null

log "Installing ingress-nginx"
kubectl apply -f "${INGRESS_NGINX_MANIFEST}"
kubectl -n ingress-nginx rollout status deployment/ingress-nginx-controller --timeout=180s

log "Installing metrics-server ${METRICS_SERVER_VERSION} (needed by the HPA)"
kubectl apply -f "https://github.com/kubernetes-sigs/metrics-server/releases/download/${METRICS_SERVER_VERSION}/components.yaml"
# kind kubelets use self-signed serving certs
if ! kubectl -n kube-system get deployment metrics-server -o jsonpath='{.spec.template.spec.containers[0].args}' | grep -q -- '--kubelet-insecure-tls'; then
  kubectl -n kube-system patch deployment metrics-server --type=json \
    -p='[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--kubelet-insecure-tls"}]'
fi
kubectl -n kube-system rollout status deployment/metrics-server --timeout=180s

log "Building ${IMAGE} and loading it into the kind nodes"
docker build --build-arg "APP_VERSION=${APP_VERSION}" -t "${IMAGE}" "${REPO_ROOT}"
kind load docker-image "${IMAGE}" --name "${CLUSTER_NAME}"

log "Creating namespace and Secret (value generated here, never committed)"
kubectl create namespace "${NAMESPACE}" --dry-run=client -o yaml | kubectl apply -f -
if ! kubectl -n "${NAMESPACE}" get secret devops-task-app-secrets >/dev/null 2>&1; then
  kubectl -n "${NAMESPACE}" create secret generic devops-task-app-secrets \
    --from-literal=API_TOKEN="$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')"
fi

log "Applying manifests (kustomize)"
kubectl apply -k "${REPO_ROOT}/k8s"
kubectl -n "${NAMESPACE}" set image deployment/devops-task-app "app=${IMAGE}"
kubectl -n "${NAMESPACE}" annotate deployment/devops-task-app \
  kubernetes.io/change-cause="deploy ${IMAGE}" --overwrite
kubectl -n "${NAMESPACE}" rollout status deployment/devops-task-app --timeout=180s

log "Done"
kubectl -n "${NAMESPACE}" get deploy,pods,svc,ingress,hpa -o wide
printf '\nTry:  curl -s http://localhost:8081/ ; curl -s http://localhost:8081/health\n'
curl -fsS --retry 10 --retry-delay 2 --retry-all-errors http://localhost:8081/ && echo
