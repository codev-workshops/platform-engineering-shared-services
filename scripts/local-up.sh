#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cluster=quickapp-local
context="kind-${cluster}"
registry=quickapp-local-registry

if ! docker container inspect "$registry" >/dev/null 2>&1; then
  docker run -d --restart=unless-stopped -p 127.0.0.1:5001:5000 --name "$registry" registry:3
elif [[ $(docker inspect -f '{{.State.Running}}' "$registry") != true ]]; then
  docker start "$registry"
fi

if ! kind get clusters | grep -Fxq "$cluster"; then
  kind create cluster --name "$cluster" --config "$root/local/kind.yaml"
fi
if [[ $(docker inspect -f '{{if index .NetworkSettings.Networks "kind"}}yes{{end}}' "$registry") != yes ]]; then
  docker network connect kind "$registry"
fi

for node in $(kind get nodes --name "$cluster"); do
  dir=/etc/containerd/certs.d/localhost:5001
  docker exec "$node" mkdir -p "$dir"
  printf '[host."http://%s:5000"]\n' "$registry" |
    docker exec -i "$node" tee "$dir/hosts.toml" >/dev/null
done

kube=(kubectl --context "$context")
chart=(helm --kube-context "$context")
"${kube[@]}" apply -f "$root/local/registry-hosting.yaml"

"${kube[@]}" apply -f https://raw.githubusercontent.com/projectcalico/calico/v3.32.0/manifests/calico.yaml
"${kube[@]}" -n kube-system rollout status daemonset/calico-node --timeout=5m
"${kube[@]}" wait --for=condition=Ready nodes --all --timeout=5m

helm repo add quickapp-ingress https://kubernetes.github.io/ingress-nginx
helm repo add quickapp-jetstack https://charts.jetstack.io
helm repo add quickapp-argo https://argoproj.github.io/argo-helm
helm repo update quickapp-ingress quickapp-jetstack quickapp-argo

"${chart[@]}" upgrade --install ingress-nginx quickapp-ingress/ingress-nginx \
  --version 4.15.1 -n ingress-nginx --create-namespace --wait --timeout 5m \
  -f "$root/helm-releases/ingress-nginx/values.yaml" -f "$root/local/ingress-values.yaml"
"${chart[@]}" upgrade --install cert-manager quickapp-jetstack/cert-manager \
  --version v1.21.3 -n cert-manager --create-namespace --wait --timeout 5m \
  -f "$root/helm-releases/cert-manager/values.yaml" -f "$root/local/cert-manager-values.yaml"
"${kube[@]}" apply -f "$root/local/cluster-issuer.yaml"
"${chart[@]}" upgrade --install argocd quickapp-argo/argo-cd \
  --version 10.20.12 -n argocd --create-namespace --wait --timeout 5m \
  -f "$root/helm-releases/argocd/values.yaml" -f "$root/local/argocd-values.yaml"

"${kube[@]}" create namespace quickapp-local --dry-run=client -o yaml | "${kube[@]}" apply -f -
"${kube[@]}" -n quickapp-local apply -f "$root/k8s/network-policies/default-deny.yaml"
"${kube[@]}" -n quickapp-local apply -f "$root/k8s/resource-quotas/standard.yaml"
