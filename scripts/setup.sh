#!/usr/bin/env bash
# Check the tools the labs need, then create the kind cluster.
set -euo pipefail

need=(docker kind kubectl helm)
missing=0
for t in "${need[@]}"; do
  if command -v "$t" >/dev/null 2>&1; then
    printf '  ok       %s\n' "$t"
  else
    printf '  MISSING  %s\n' "$t"; missing=1
  fi
done
[ "$missing" -eq 0 ] || { echo "Install the missing tools first (see README.md)."; exit 1; }

docker info >/dev/null 2>&1 || { echo "Docker is not running. Start Docker and try again."; exit 1; }

mem_gb=$(docker info --format '{{.MemTotal}}' | awk '{printf "%d", $1/1024/1024/1024}')
if [ "$mem_gb" -lt 8 ]; then
  echo "Warning: Docker has ${mem_gb} GB of memory. Labs 1 to 6 need at least 8 GB; Lab 7 and later need 11 GB."
fi

if kind get clusters 2>/dev/null | grep -qx aiobs; then
  echo "Cluster 'aiobs' already exists."
else
  kind create cluster --config kind/cluster.yaml --wait 120s
fi
kubectl config use-context kind-aiobs >/dev/null
kubectl get nodes
