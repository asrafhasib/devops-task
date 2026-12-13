#!/usr/bin/env bash
# load-image.sh IMAGE - make a locally built image available to the cluster nodes
set -euo pipefail
IMAGE="${1:?usage: load-image.sh IMAGE}"
docker image inspect "${IMAGE}" >/dev/null 2>&1 || { echo "[ERROR] image ${IMAGE} not found locally" >&2; exit 1; }
ctx="$(kubectl config current-context)"
if [[ "${ctx}" == kind-* ]]; then
  kind load docker-image "${IMAGE}" --name "${ctx#kind-}"; exit 0
fi
mapfile -t nodes < <(kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}')
imported=0
for node in "${nodes[@]}"; do
  if docker container inspect "${node}" >/dev/null 2>&1; then
    echo "importing ${IMAGE} into node ${node}"
    docker save "${IMAGE}" | docker exec -i "${node}" ctr --namespace k8s.io images import --digests -
    imported=$((imported + 1))
  fi
done
((imported > 0)) || echo "nodes share the Docker Engine image store - ${IMAGE} is already available"
