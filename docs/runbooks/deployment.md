# Platform Deployment Runbook

**Last verified against:** `e4e03e0` — [deploy-dev.sh](../../scripts/deploy-dev.sh), [teardown-dev.sh](../../scripts/teardown-dev.sh), [cdk/bin/cdk.ts](../../cdk/bin/cdk.ts), and [helm-releases/](../../helm-releases/). Re-validate this runbook when any of these sources change.

The platform team operates CDK and the shared releases. App teams deploy their own workloads following the [onboarding guide](../onboarding.md). `cdk/` is authoritative; `terraform/` is legacy. The steps below are for dev; there is no equivalent staging or production deployment script in this revision.

## Prerequisites

- AWS CLI with valid credentials for the target account and permissions for CDK bootstrap/deploy and EKS access. Use `aws sts get-caller-identity` to confirm the identity and account before running anything.
- Node.js ≥18, npm (the script uses `npx cdk`), Helm 3.x, and kubectl with access to the target EKS API.
- Run from the repository root. The script uses `AWS_REGION` or defaults to `us-east-1`. Make sure the CDK account/region resolution matches the intended target: bootstrap uses `CDK_DEFAULT_ACCOUNT` if set, otherwise the AWS caller's account; the CDK entrypoint uses `CDK_DEFAULT_ACCOUNT` and `CDK_DEFAULT_REGION` (with a `us-east-1` fallback for region).

## Environment parameters

| Environment | CDK stack | EKS cluster | Max AZs | NAT gateways | Node type | Nodes (min / desired / max) | App namespaces provisioned by CDK |
|---|---|---|---:|---:|---|---|---|
| Dev | `WorkshopPlatformDev` | `workshop-dev` | 2 | 1 | `t3.medium` | 1 / 2 / 3 | `decomposition-dev`, `decomposition-staging` |
| Staging | `WorkshopPlatformStaging` | `workshop-staging` | 2 | 1 | `t3.medium` | 2 / 3 / 5 | `decomposition-staging` |
| Prod | `WorkshopPlatformProd` | `workshop-prod` | 3 | 2 | `t3.large` | 3 / 3 / 10 | `decomposition-prod` |

The staging namespace on `workshop-dev` is not the separate staging cluster. Explicitly verify account, region, and context when targeting a non-dev environment. The stacks declare the same physical ECR repository names; do not assume that they can be deployed side by side into the same account and region without resolving those name collisions.

## Replace placeholders before use

| Placeholder | Where | Substitute |
|---|---|---|
| `admin@example.com` | [ClusterIssuer manifest](../../helm-releases/cert-manager/cluster-issuer.yaml), both issuers | A monitored ACME contact address |
| `changeme` | [Grafana values](../../helm-releases/monitoring/grafana/values.yaml) | An approved secret supplied securely at deployment; do not commit a real password |
| `ACCOUNT_ID` | [ExternalDNS values](../../helm-releases/external-dns/values.yaml), IAM role ARN | The account ID for the actual ExternalDNS IAM role, if separately deploying it |
| `example.com` | [ExternalDNS values](../../helm-releases/external-dns/values.yaml), domain filter | The approved public Route 53 domain, if separately deploying ExternalDNS |

**ExternalDNS is not installed by the dev script.** Its values target public Route 53 zones and use `policy: sync`; verify zone, IAM role, domain filter, and ownership before enabling it separately. The current CDK stacks do not set `domainName`, so they do not create the optional public hosted zone. Establish DNS separately for endpoints requiring public ACME validation.

## Dev deployment: five phases in script order

Use `./scripts/deploy-dev.sh` after preparing the inputs above. The manual equivalent below uses the same order; use approved local values for any secret-bearing inputs, and never commit them.

1. **Bootstrap CDK** for the target account and region (needed for a new account/region; the script invokes it on every run).

   ```bash
   REGION="${AWS_REGION:-us-east-1}"
   (cd cdk && npm install && npx cdk bootstrap "aws://${CDK_DEFAULT_ACCOUNT:-$(aws sts get-caller-identity --query Account --output text)}/$REGION")
   ```

2. **Deploy the dev stack.** This provisions the VPC, EKS, ECR repositories, and app namespaces with quotas and limit ranges.

   ```bash
   (cd cdk && npx cdk deploy WorkshopPlatformDev --require-approval never)
   ```

3. **Configure kubectl** and verify the dev context before Helm writes to it.

   ```bash
   aws eks update-kubeconfig --region "$REGION" --name workshop-dev --alias workshop-dev
   kubectl cluster-info
   kubectl get nodes
   ```

4. **Install Helm releases in the order below.** The ingress-nginx values request two replicas, an internet-facing NLB, and an enabled ServiceMonitor. cert-manager installs its CRDs, enables a ServiceMonitor, and is followed immediately by the two HTTP-01 ClusterIssuers. Grafana is part of the `prometheus` release, not a separate release. ArgoCD uses `configs.params.server.insecure: true` (HTTP behind the ingress) and its ingress references `letsencrypt-staging`; neither is a production exposure configuration.

   ```bash
   helm repo add ingress-nginx https://kubernetes.github.io/ingress-nginx 2>/dev/null || true
   helm repo add jetstack https://charts.jetstack.io 2>/dev/null || true
   helm repo add prometheus-community https://prometheus-community.github.io/helm-charts 2>/dev/null || true
   helm repo add argo https://argoproj.github.io/argo-helm 2>/dev/null || true
   helm repo update

   helm upgrade --install ingress-nginx ingress-nginx/ingress-nginx \
     -f helm-releases/ingress-nginx/values.yaml \
     -n ingress-nginx --create-namespace --wait --timeout 5m

   helm upgrade --install cert-manager jetstack/cert-manager \
     -f helm-releases/cert-manager/values.yaml \
     -n cert-manager --create-namespace --wait --timeout 5m
   kubectl apply -f helm-releases/cert-manager/cluster-issuer.yaml

   helm upgrade --install prometheus prometheus-community/kube-prometheus-stack \
     -f helm-releases/monitoring/prometheus/values.yaml \
     -f helm-releases/monitoring/grafana/values.yaml \
     -n monitoring --create-namespace --wait --timeout 5m

   helm upgrade --install argocd argo/argo-cd \
     -f helm-releases/argocd/values.yaml \
     -n argocd --create-namespace --wait --timeout 5m
   ```

   If a Helm step fails, stop and inspect its release and namespace events. If an early install fails on a missing `ServiceMonitor` CRD or omits its monitor, check CRD availability with `kubectl get crd servicemonitors.monitoring.coreos.com`. The script installs monitoring later and does not separately prepare its CRDs or pin chart versions; have the platform team resolve chart/CRD compatibility before resuming.

5. **Apply baseline policies** to the two app namespaces on the dev cluster (not the separate staging cluster). CDK does not apply this manifest.

   ```bash
   for NS in decomposition-dev decomposition-staging; do
     kubectl apply -f k8s/network-policies/default-deny.yaml -n "$NS" 2>/dev/null ||
       echo "  (namespace $NS may not exist yet — skipping)"
   done
   ```

   The baseline denies ingress and egress by default and allows TCP/UDP DNS on port 53, ingress from the `ingress-nginx` namespace, and scrapes from the `monitoring` namespace on TCP 8080/9090 only. The script's skip message can mask any apply error, not just a missing namespace; verify live policies below.

## Post-deploy checklist

- [ ] `kubectl config current-context` shows the intended cluster; `kubectl get nodes` shows Ready nodes.
- [ ] `helm list -A` shows the four releases deployed; `kubectl get pods -A` shows the shared workloads ready with no unexpected Pending or crash-looping pods.
- [ ] `kubectl get svc -n ingress-nginx` shows an assigned NLB address. `kubectl get clusterissuer` shows the expected issuers Ready; validate DNS and a test certificate separately (issuer readiness alone does not prove issuance).
- [ ] `kubectl get networkpolicy -n decomposition-dev` and `kubectl get networkpolicy -n decomposition-staging` both show `default-deny-all`, `allow-dns`, `allow-ingress-controller`, and `allow-prometheus-scrape`.
- [ ] Check monitoring health using the [monitoring runbook](monitoring.md). Once apps are onboarded, check their Pods/Ingress and `kubectl get applications -n argocd` for expected sync and health.
- [ ] Complete the credential handoff below before granting access.

## Secrets handoff

**ArgoCD:** An authorized operator retrieves the initial `admin` password in a private terminal. This prints the decoded password; use it only for the initial setup, rotate it after first login, and use the approved secret store for any necessary handoff. Never paste it into chat, tickets, or logs. If the initial Secret was already removed after setup, do not recreate it just for handoff.

```bash
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d; echo
```

**Grafana:** Do not hand off the repository default. Rotate the live admin credential through the approved secret-management process before granting access and verify the new login. On an existing persistent instance, changing a Helm value alone does not prove the stored password changed; verify the rotation in Grafana. See [local access instructions](monitoring.md#access).
