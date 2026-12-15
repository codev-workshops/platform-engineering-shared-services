#!/usr/bin/env bash
set -euo pipefail

kind delete cluster --name quickapp-local
for container in quickapp-local-registry quickapp-local-git; do
  if docker container inspect "$container" >/dev/null 2>&1; then
    docker rm -f "$container"
  fi
done
