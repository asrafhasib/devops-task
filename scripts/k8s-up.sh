#!/usr/bin/env bash
#
# k8s-up.sh - deploy the app to Docker Desktop's built-in Kubernetes
# (context "docker-desktop", kubeadm or kind provisioner).
#
#   ./scripts/k8s-up.sh
#   APP_VERSION=1.2.0 ./scripts/k8s-up.sh
#   KUBE_CONTEXT=kind-devops-task ./scripts/k8s-up.sh   # also works on standalone kind
#
# Idempotent: safe to re-run.
set -euo pipefail

KUBE_CONTEXT="${KUBE_CONTEXT:-docker-desktop}"
NAMESPACE="${NAMESPACE:-devops-task}"
APP_VERSION="${APP_VERSION:-1.0.0}"
IMAGE="devops-task-app:${APP_VERSION}"
# ingress-nginx is archived upstream (March 2026); v1.15.1 is its final release.
INGRESS_NGINX_VERSION="${INGRESS_NGINX_VERSION:-controller-v1.15.1}"
INGRESS_NGINX_MANIFEST="${INGRESS_NGINX_MANIFEST:-https://raw.githubusercontent.com/kubernetes/ingress-nginx/${INGRESS_NGINX_VERSION}/deploy/static/provider/cloud/deploy.yaml}"
METRICS_SERVER_VERSION="${METRICS_SERVER_VERSION:-v0.8.0}"
INSTALL_INGRESS="${INSTALL_INGRESS:-true}"

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"

log() { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
die() { printf '[ERROR] %s\n' "$*" >&2; exit 1; }

for cmd in docker kubectl; do
  command -v "${cmd}" >/dev/null 2>&1 || die "${cmd} not found (see docs/RUNBOOK.md Part 1)"
done
docker info >/dev/null 2>&1 || die "Docker is not running - start Docker Desktop"

log "Using kubectl context ${KUBE_CONTEXT}"
kubectl config use-context "${KUBE_CONTEXT}" >/dev/null ||
  die "context ${KUBE_CONTEXT} not found - enable Kubernetes in Docker Desktop (RUNBOOK Part 2)"
kubectl get nodes -o wide || die "cluster not reachable (RUNBOOK Part 2, troubleshooting)"

if [[ "${INSTALL_INGRESS}" == true ]]; then
  log "Installing ingress-nginx ${INGRESS_NGINX_VERSION} (Service type LoadBalancer -> localhost:80)"
  kubectl apply -f "${INGRESS_NGINX_MANIFEST}"
  kubectl -n ingress-nginx rollout status deployment/ingress-nginx-controller --timeout=240s
fi

log "Installing metrics-server ${METRICS_SERVER_VERSION} (needed by the HPA)"
kubectl apply -f "https://github.com/kubernetes-sigs/metrics-server/releases/download/${METRICS_SERVER_VERSION}/components.yaml"
# Local kubelets use self-signed serving certificates.
if ! kubectl -n kube-system get deployment metrics-server \
  -o jsonpath='{.spec.template.spec.containers[0].args}' | grep -q -- '--kubelet-insecure-tls'; then
  kubectl -n kube-system patch deployment metrics-server --type=json \
    -p='[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--kubelet-insecure-tls"}]'
fi
kubectl -n kube-system rollout status deployment/metrics-server --timeout=180s

log "Building ${IMAGE} and making it available to the cluster nodes"
docker build --build-arg "APP_VERSION=${APP_VERSION}" -t "${IMAGE}" "${REPO_ROOT}"
"${REPO_ROOT}/scripts/load-image.sh" "${IMAGE}"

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
kubectl -n "${NAMESPACE}" get deploy,pods,svc,ingress,hpa,pdb -o wide
kubectl -n ingress-nginx get svc ingress-nginx-controller 2>/dev/null || true
printf '\nVia ingress:      curl -s http://localhost/\n'
printf 'Via port-forward: kubectl -n %s port-forward svc/devops-task-app 8082:80  then  curl -s http://localhost:8082/\n' "${NAMESPACE}"
if curl -fsS --retry 10 --retry-delay 3 --retry-all-errors http://localhost/; then
  echo
else
  echo "(ingress not reachable on localhost:80 - see RUNBOOK troubleshooting, or use port-forward)"
fi
