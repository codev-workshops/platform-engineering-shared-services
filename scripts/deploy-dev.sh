#!/usr/bin/env bash
################################################################################
# Deploy the dev environment end-to-end:
#   1. Bootstrap CDK (first-time only)
#   2. Deploy the WorkshopPlatformDev CDK stack (VPC, EKS, ECR, namespaces)
#   3. Configure kubectl
#   4. Bootstrap Argo CD and apply the dev app-of-apps root Application
#      (pass --legacy-helm to install ingress-nginx, cert-manager, and
#      kube-prometheus-stack imperatively via Helm instead of Argo CD)
#   5. Apply network policies to app namespaces
#
# Prerequisites:
#   - AWS CLI configured with appropriate credentials
#   - Node.js >= 18 and npm
#   - helm >= 3.x
#   - kubectl
#
# Usage:
#   export AWS_ACCESS_KEY_ID=...
#   export AWS_SECRET_ACCESS_KEY=...
#   ./scripts/deploy-dev.sh
#   ./scripts/deploy-dev.sh --legacy-helm
################################################################################

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
CDK_DIR="$REPO_ROOT/cdk"
REGION="${AWS_REGION:-us-east-1}"
CLUSTER_NAME="workshop-dev"
ROOT_APP_MANIFEST="${ROOT_APP_MANIFEST:-$REPO_ROOT/argocd/root-app-dev.yaml}"
ROOT_APP_NAME="${ROOT_APP_NAME:-platform-shared-services-dev}"
ARGOCD_SYNC_TIMEOUT="${ARGOCD_SYNC_TIMEOUT:-600}"
LEGACY_HELM=false

for arg in "$@"; do
  case "$arg" in
    --legacy-helm)
      LEGACY_HELM=true
      ;;
    -h|--help)
      sed -n '2,22p' "${BASH_SOURCE[0]}"
      exit 0
      ;;
    *)
      echo "Unknown option: $arg" >&2
      exit 1
      ;;
  esac
done

echo "=========================================="
echo "  Workshop Platform — Dev Deployment"
echo "=========================================="

################################################################################
# Step 1: Bootstrap CDK
################################################################################
echo ""
echo "[1/5] Bootstrapping AWS CDK..."
cd "$CDK_DIR"
npm install
npx cdk bootstrap "aws://${CDK_DEFAULT_ACCOUNT:-$(aws sts get-caller-identity --query Account --output text)}/$REGION"
echo "  ✓ CDK bootstrapped"

################################################################################
# Step 2: Deploy CDK stack (VPC, EKS, ECR, namespaces)
################################################################################
echo ""
echo "[2/5] Deploying WorkshopPlatformDev stack (VPC, EKS, ECR, namespaces)..."
echo "  This will take 15-20 minutes for a new EKS cluster."
cd "$CDK_DIR"
npx cdk deploy WorkshopPlatformDev --require-approval never
echo "  ✓ Core infrastructure provisioned"

################################################################################
# Step 3: Configure kubectl
################################################################################
echo ""
echo "[3/5] Configuring kubectl for EKS cluster..."
aws eks update-kubeconfig \
  --region "$REGION" \
  --name "$CLUSTER_NAME" \
  --alias "$CLUSTER_NAME"
echo "  ✓ kubectl configured"
kubectl cluster-info
kubectl get nodes

################################################################################
# Step 4: Bootstrap Argo CD and deploy shared services
################################################################################
echo ""
echo "[4/5] Bootstrapping Argo CD and deploying shared services..."

helm repo add argo https://argoproj.github.io/argo-helm 2>/dev/null || true

if [ "$LEGACY_HELM" = true ]; then
  echo "  (--legacy-helm enabled: installing shared services imperatively via Helm)"
  helm repo add ingress-nginx https://kubernetes.github.io/ingress-nginx 2>/dev/null || true
  helm repo add jetstack https://charts.jetstack.io 2>/dev/null || true
  helm repo add prometheus-community https://prometheus-community.github.io/helm-charts 2>/dev/null || true
  helm repo update

  # Ingress NGINX
  echo "  Installing ingress-nginx..."
  helm upgrade --install ingress-nginx ingress-nginx/ingress-nginx \
    -f "$REPO_ROOT/helm-releases/ingress-nginx/values.yaml" \
    -n ingress-nginx --create-namespace --wait --timeout 5m

  # cert-manager
  echo "  Installing cert-manager..."
  helm upgrade --install cert-manager jetstack/cert-manager \
    -f "$REPO_ROOT/helm-releases/cert-manager/values.yaml" \
    -n cert-manager --create-namespace --wait --timeout 5m

  # Prometheus + Grafana
  echo "  Installing kube-prometheus-stack..."
  helm upgrade --install prometheus prometheus-community/kube-prometheus-stack \
    -f "$REPO_ROOT/helm-releases/monitoring/prometheus/values.yaml" \
    -f "$REPO_ROOT/helm-releases/monitoring/grafana/values.yaml" \
    -n monitoring --create-namespace --wait --timeout 5m
else
  helm repo update
fi

# Argo CD (always bootstrapped via Helm so it can manage the app-of-apps stack)
echo "  Installing Argo CD..."
helm upgrade --install argocd argo/argo-cd \
  -f "$REPO_ROOT/helm-releases/argocd/values.yaml" \
  -n argocd --create-namespace --wait --timeout 5m

if [ "$LEGACY_HELM" = false ]; then
  echo "  Applying Argo CD root Application ($ROOT_APP_MANIFEST)..."
  kubectl apply -f "$ROOT_APP_MANIFEST"

  echo "  Waiting up to ${ARGOCD_SYNC_TIMEOUT}s for Argo CD root app and child apps to sync..."
  DEADLINE=$((SECONDS + ARGOCD_SYNC_TIMEOUT))
  CHILD_APPS=(ingress-nginx cert-manager cluster-issuers kube-prometheus-stack)

  while true; do
    ALL_READY=true
    for APP in "$ROOT_APP_NAME" "${CHILD_APPS[@]}"; do
      SYNC_STATUS="$(kubectl get application "$APP" -n argocd -o jsonpath='{.status.sync.status}' 2>/dev/null || true)"
      HEALTH_STATUS="$(kubectl get application "$APP" -n argocd -o jsonpath='{.status.health.status}' 2>/dev/null || true)"
      if [ "$SYNC_STATUS" != "Synced" ] || [ "$HEALTH_STATUS" != "Healthy" ]; then
        ALL_READY=false
        break
      fi
    done

    if [ "$ALL_READY" = true ]; then
      echo "  ✓ All Argo CD Applications are Synced and Healthy"
      break
    fi

    if [ "$SECONDS" -ge "$DEADLINE" ]; then
      echo "  ERROR: Timed out waiting for Argo CD Applications to sync:" >&2
      kubectl get applications -n argocd >&2 || true
      exit 1
    fi

    sleep 10
  done
else
  echo "  ✓ Legacy Helm releases and Argo CD installed"
fi

################################################################################
# Step 5: Apply network policies to app namespaces
################################################################################
echo ""
echo "[5/5] Applying network policies to app namespaces..."
for NS in decomposition-dev decomposition-staging; do
  echo "  Applying to namespace: $NS"
  kubectl apply -f "$REPO_ROOT/k8s/network-policies/default-deny.yaml" -n "$NS" 2>/dev/null || \
    echo "  (namespace $NS may not exist yet — skipping)"
done
echo "  ✓ Network policies applied"

################################################################################
# Summary
################################################################################
echo ""
echo "=========================================="
echo "  Deployment Complete!"
echo "=========================================="
echo ""
echo "Cluster:        $CLUSTER_NAME"
echo "Region:         $REGION"
echo "kubectl config: $(kubectl config current-context)"
echo ""
echo "Argo CD Applications:"
kubectl get applications -n argocd 2>/dev/null || echo "  (no Argo CD Applications found)"
echo ""
echo "Shared services:"
kubectl get pods -A --no-headers | awk '{print "  "$1"/"$2" ("$3")"}' | head -20
echo ""
echo "Stack outputs:"
cd "$CDK_DIR"
npx cdk context --json 2>/dev/null || echo "  (run 'npx cdk outputs WorkshopPlatformDev' manually)"
echo ""
echo "ArgoCD initial admin password:"
echo "  kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d; echo"
echo ""
echo "Next steps:"
echo "  1. Push app container images to ECR"
echo "  2. Deploy app Helm charts via ArgoCD (see docs/gitops.md)"
echo "  3. See docs/onboarding.md for app team instructions"
