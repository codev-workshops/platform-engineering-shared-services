# Platform Engineering Shared Services

Shared platform infrastructure used across all workshop demo applications. Provisions and manages the EKS cluster, networking, container registry, ingress, TLS, DNS, observability, GitOps (ArgoCD), and namespace isolation.

This repo is the **platform standard** — application teams use it as context when onboarding new services. Every microservice decomposed from a monolith must conform to the patterns defined here.

## What This Repo Manages

| Component | Tool | Description |
|-----------|------|-------------|
| EKS Cluster | AWS CDK | AWS EKS cluster with managed node groups |
| VPC/Networking | AWS CDK | VPC, subnets, security groups, NAT gateways |
| Container Registry | AWS CDK (ECR) | Per-service ECR repositories with lifecycle policies |
| Namespace Provisioning | AWS CDK (K8s) | App namespaces with resource quotas and limit ranges |
| DNS | AWS CDK + ExternalDNS | Route 53 hosted zone and automatic DNS record management |
| Ingress Controller | Helm (ingress-nginx) | NGINX Ingress Controller for L7 routing |
| TLS Certificates | Helm (cert-manager) | Automatic Let's Encrypt TLS certificates |
| Monitoring | Helm (Prometheus + Grafana) | Cluster-wide metrics and dashboards |
| GitOps | Helm (ArgoCD) | Declarative continuous delivery for Kubernetes |
| Network Policies | K8s manifests | Default-deny with explicit allow rules per namespace |

> **Note:** All CDK resources use `RemovalPolicy.DESTROY` — stack deletion removes everything with no orphaned resources.

## Project Structure

```
cdk/
├── bin/cdk.ts               # CDK app entry point (dev/staging/prod stacks)
├── lib/
│   ├── platform-stack.ts    # Main stack orchestrating all constructs
│   └── constructs/
│       ├── networking.ts    # VPC, subnets, NAT gateways, ELB tags
│       ├── eks-cluster.ts   # EKS cluster, managed node groups
│       ├── ecr-repositories.ts  # ECR repos with lifecycle policies
│       ├── dns-zone.ts      # Route 53 hosted zone
│       ├── k8s-namespaces.ts    # Namespaces with quotas and limit ranges
│       └── index.ts         # Barrel exports
├── package.json
├── tsconfig.json
└── cdk.json                 # CDK context and feature flags
terraform/                   # (legacy — being replaced by cdk/)
helm-releases/
├── ingress-nginx/           # NGINX Ingress Controller values
├── cert-manager/            # cert-manager + ClusterIssuer
├── monitoring/
│   ├── prometheus/          # Prometheus stack values
│   └── grafana/             # Grafana dashboards + values
├── external-dns/            # ExternalDNS for Route 53 (not yet managed by ArgoCD)
└── argocd/                  # Argo CD bootstrap values (+ custom health checks)
argocd/
├── root-app.yaml            # Default root Application (app-of-apps -> overlays/dev)
├── root-app-dev.yaml        # Dev root Application
├── root-app-staging.yaml    # Staging root Application
├── root-app-prod.yaml       # Prod root Application
└── apps/
    ├── base/                # Base child Applications (ingress-nginx, cert-manager, cluster-issuers, monitoring)
    └── overlays/            # Kustomize overlays per environment (dev, staging, prod)
k8s/
├── network-policies/        # Default-deny + allow templates per namespace
└── resource-quotas/         # Standard resource quota templates
scripts/
├── deploy-dev.sh            # End-to-end dev deployment (bootstrap → infra → ArgoCD app-of-apps)
└── teardown-dev.sh          # Destroy dev environment to save costs
docs/
├── architecture.md          # Platform architecture overview
├── gitops.md                # Argo CD app-of-apps layout, promotion, health checks, rollback
└── onboarding.md            # How app teams onboard to the platform
```

## Quick Start

### One-Command Deploy (Dev)

```bash
export AWS_ACCESS_KEY_ID=...
export AWS_SECRET_ACCESS_KEY=...
./scripts/deploy-dev.sh
```

This bootstraps CDK, deploys the `WorkshopPlatformDev` stack, configures kubectl, bootstraps Argo CD, and applies `argocd/root-app-dev.yaml` to reconcile all shared services via GitOps (see [`docs/gitops.md`](docs/gitops.md)). Takes ~20 minutes for a fresh cluster.

### Manual Step-by-Step

```bash
# 1. Bootstrap CDK (one-time)
cd cdk && npm install
npx cdk bootstrap

# 2. Deploy the dev stack
npx cdk deploy WorkshopPlatformDev --require-approval never

# 3. Configure kubectl
aws eks update-kubeconfig --region us-east-1 --name workshop-dev

# 4. Bootstrap Argo CD and apply the dev app-of-apps root Application
helm repo add argo https://argoproj.github.io/argo-helm
helm upgrade --install argocd argo/argo-cd \
  -f helm-releases/argocd/values.yaml \
  -n argocd --create-namespace --wait --timeout 5m
kubectl apply -f argocd/root-app-dev.yaml
```

### Teardown (Stop AWS Charges)

```bash
./scripts/teardown-dev.sh
```

## App Team Onboarding

Application teams deploy their own Helm charts into dedicated namespaces. They depend on this shared infrastructure for:

1. **EKS cluster** — compute, networking, IAM
2. **ECR** — container image registry with scan-on-push
3. **Ingress controller** — L7 routing via Ingress resources
4. **cert-manager** — automatic TLS via cert-manager annotations
5. **Monitoring** — Prometheus ServiceMonitor resources for metrics
6. **ArgoCD** — GitOps-driven deployments from app IaC repos
7. **DNS** — automatic DNS records via ExternalDNS annotations
8. **Network policies** — default-deny with explicit ingress/egress rules

See [`docs/onboarding.md`](docs/onboarding.md) for detailed instructions.

## Platform vs Service IaC Split

| Concern | Owned By | Repo |
|---------|----------|------|
| EKS cluster, VPC, shared services | Platform team | This repo (`platform-engineering-shared-services`) |
| App Helm charts, Dockerfiles, CI/CD | App team | `app_dotnet-angular-monolith-iac` (or similar) |
| ECR repositories | Platform team | This repo (CDK EcrRepositories construct) |
| ArgoCD Application manifests | App team | App IaC repo (references platform ArgoCD) |
| Namespace creation + quotas | Platform team | This repo (CDK K8sNamespaces construct) |
| Network policies (base) | Platform team | This repo (`k8s/network-policies/`) |
| Network policies (app-specific) | App team | App IaC repo (extends base policies) |

## Workshop Demo Applications Using This Platform

| App Repos | Description |
|-----------|-------------|
| `app_dotnet-angular-monolith` | .NET 8 + Angular monolith (the "before" state) |
| `app_dotnet-angular-monolith-iac` | Service-specific Helm charts, Dockerfiles, ArgoCD manifests |
