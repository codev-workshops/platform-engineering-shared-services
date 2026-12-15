#!/usr/bin/env bash
set -euo pipefail

iac=$(realpath "${1:?Usage: local-git.sh PATH_TO_QUICKAPP_IAC [SEED_REF]}")
ref=${2:-HEAD}
mirror="$iac/.git/quickapp-local-mirror"
container=quickapp-local-git
kube=(kubectl --context kind-quickapp-local -n argocd)

mkdir -p "$mirror"
if [[ ! -d "$mirror/quickapp-iac.git" ]]; then
  git init --bare --initial-branch=cd-dev "$mirror/quickapp-iac.git"
fi
git -C "$iac" push "$mirror/quickapp-iac.git" "$ref:refs/heads/cd-dev"

if ! docker container inspect "$container" >/dev/null 2>&1; then
  docker run -d --name "$container" --network kind -p 127.0.0.1:9418:9418 \
    --user "$(id -u):$(id -g)" --mount "type=bind,src=$mirror,dst=/git" \
    ghcr.io/catthehacker/ubuntu:act-24.04 git daemon --reuseaddr --verbose --base-path=/git \
    --export-all --enable=receive-pack /git
elif [[ $(docker inspect -f '{{.State.Running}}' "$container") != true ]]; then
  docker start "$container"
fi
ip=$(docker inspect -f '{{(index .NetworkSettings.Networks "kind").IPAddress}}' "$container")
"${kube[@]}" apply -f - <<EOF
apiVersion: v1
kind: Service
metadata:
  name: $container
spec:
  ports:
    - name: git
      port: 9418
---
apiVersion: discovery.k8s.io/v1
kind: EndpointSlice
metadata:
  name: $container
  labels:
    kubernetes.io/service-name: $container
addressType: IPv4
ports:
  - name: git
    port: 9418
endpoints:
  - addresses:
      - "$ip"
EOF
