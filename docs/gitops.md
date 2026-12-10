# GitOps Deployment with Argo CD (App-of-Apps)

Shared platform services (`ingress-nginx`, `cert-manager`, `cluster-issuers`, and `kube-prometheus-stack`) are deployed declaratively using an **Argo CD app-of-apps** hierarchy managed with Kustomize overlays.

Argo CD itself is bootstrapped once via Helm in `scripts/deploy-dev.sh`, after which the environment's root `Application` reconciles all child shared-service Applications from Git.

## Directory Layout

```
argocd/
├── root-app.yaml                     # Default root Application (points at overlays/dev)
├── root-app-dev.yaml                 # Dev root Application (targetRevision: main)
├── root-app-staging.yaml             # Staging root Application (pinned tag)
├── root-app-prod.yaml                # Prod root Application (pinned tag)
└── apps/
    ├── base/
    │   ├── kustomization.yaml        # Lists all managed child Application manifests
    │   ├── ingress-nginx.yaml        # Multi-source Helm + Git values Application (wave 0)
    │   ├── cert-manager.yaml         # Multi-source Helm + Git values Application (wave 1)
    │   ├── cluster-issuers.yaml      # Git directory Application for ClusterIssuers (wave 2)
    │   └── kube-prometheus-stack.yaml # Multi-source Helm + Git values Application (wave 3)
    └── overlays/
        ├── dev/kustomization.yaml    # Dev overrides (main, 1 replica, letsencrypt-staging)
        ├── staging/kustomization.yaml # Staging overrides (pinned tag, 2 replicas, letsencrypt-staging)
        └── prod/kustomization.yaml   # Prod overrides (pinned tag, HA replicas, letsencrypt-prod)
```

> **Note on `external-dns`:** `helm-releases/external-dns/values.yaml` contains placeholder values (`ACCOUNT_ID`, `example.com`) and is not installed today. It is intentionally omitted from `argocd/apps/base/kustomization.yaml` until real AWS account/domain configuration is supplied.

## How Multi-Source Applications Work

Helm-based child Applications (`ingress-nginx`, `cert-manager`, `kube-prometheus-stack`) use Argo CD multi-source definitions (`spec.sources`):

1. **Source 0 (Helm chart):** pulls the upstream chart at a pinned chart version from its official Helm repository and references `$values/helm-releases/<service>/values.yaml`.
2. **Source 1 (`ref: values`):** points back at this Git repository so base Helm values remain version-controlled in-repo.

Environment overlays (`argocd/apps/overlays/<env>/kustomization.yaml`) apply JSON 6902 patches to:
- Pin the Git `targetRevision` (`main` in dev; release tags in staging/prod).
- Override Helm values via `spec.sources[0].helm.valuesObject` (replica counts, resource requests/limits, Prometheus retention, and `cert-manager` default `ClusterIssuer`).
- Set the destination cluster `spec.destination.server` when targeting remote clusters.

## Sync Waves and Self-Healing

Child Applications use `argocd.argoproj.io/sync-wave` annotations to enforce installation order:

| Sync Wave | Application | Namespace | Purpose |
|-----------|-------------|-----------|---------|
| `0` | `ingress-nginx` | `ingress-nginx` | L7 NGINX Ingress Controller |
| `1` | `cert-manager` | `cert-manager` | TLS certificate controller and CRDs (`installCRDs: true`) |
| `2` | `cluster-issuers` | `cert-manager` | Applies `helm-releases/cert-manager/cluster-issuer.yaml` after CRDs exist |
| `3` | `kube-prometheus-stack` | `monitoring` | Prometheus, Alertmanager, and Grafana |

Every root and child `Application` is configured with:
- `syncPolicy.automated.prune: true` — deletes resources removed from Git.
- `syncPolicy.automated.selfHeal: true` — reverts out-of-band `kubectl edit`/`kubectl apply` drift automatically.
- `syncPolicy.syncOptions`: `CreateNamespace=true` and `ServerSideApply=true` (required for large CRDs such as `cert-manager` and `kube-prometheus-stack`).
- `syncPolicy.retry`: up to 5 retries with exponential backoff (`5s` initial, factor `2`, max `3m`) to handle transient CRD registration or webhook startup races.
- `revisionHistoryLimit: 10` — retains recent sync history for `argocd app rollback`.

## Health Checks

- Standard Kubernetes resources (`Deployment`, `Service`, `StatefulSet`, `DaemonSet`, `Ingress`) rely on Argo CD's built-in health assessments.
- `cert-manager.io/ClusterIssuer` has no built-in Argo CD health check, so `helm-releases/argocd/values.yaml` registers a custom Lua health check under `configs.cm["resource.customizations.health.cert-manager.io_ClusterIssuer"]`. It inspects the `Ready` condition and reports `Healthy`, `Degraded`, or `Progressing`, ensuring `cluster-issuers` health accurately reflects ACME registration readiness.

## Bootstrap

Running `./scripts/deploy-dev.sh` bootstraps Argo CD via Helm and applies `argocd/root-app-dev.yaml`, then waits for the root and child Applications to become `Synced` and `Healthy`:

```bash
./scripts/deploy-dev.sh
```

To bootstrap another environment manually after Argo CD is installed:

```bash
kubectl apply -f argocd/root-app-staging.yaml
# or
kubectl apply -f argocd/root-app-prod.yaml
```

To fall back to the legacy imperative Helm installs for local debugging:

```bash
./scripts/deploy-dev.sh --legacy-helm
```

## Adding a New Shared Service

1. Add the service's base Helm values under `helm-releases/<service>/values.yaml` (or plain manifests if not a Helm chart).
2. Create an `Application` manifest in `argocd/apps/base/<service>.yaml` with:
   - `argocd.argoproj.io/sync-wave` set appropriately.
   - `resources-finalizer.argocd.argoproj.io` finalizer.
   - `automated.prune: true`, `automated.selfHeal: true`, `CreateNamespace=true`, `ServerSideApply=true`, and `retry`.
3. Add `<service>.yaml` to `argocd/apps/base/kustomization.yaml`.
4. Add environment-specific patches (target revision, replica/resource overrides, destination server) in `argocd/apps/overlays/{dev,staging,prod}/kustomization.yaml`.
5. Validate the rendered manifests locally before opening a PR:

```bash
kubectl kustomize argocd/apps/overlays/dev
kubectl kustomize argocd/apps/overlays/staging
kubectl kustomize argocd/apps/overlays/prod
```

## Environment Promotion

| Environment | Root App | Git `targetRevision` | Default TLS Issuer |
|-------------|----------|----------------------|--------------------|
| `dev` | `argocd/root-app-dev.yaml` | `main` | `letsencrypt-staging` |
| `staging` | `argocd/root-app-staging.yaml` | Pinned RC tag (e.g. `v1.0.0-rc.1`) | `letsencrypt-staging` |
| `prod` | `argocd/root-app-prod.yaml` | Pinned release tag (e.g. `v1.0.0`) | `letsencrypt-prod` |

Promotion workflow:
1. Merge changes to `main`; the `dev` cluster auto-syncs immediately.
2. Verify health and behavior in `dev`, then create a release candidate tag (e.g. `git tag v1.1.0-rc.1 && git push origin v1.1.0-rc.1`).
3. Update `targetRevision` in `argocd/root-app-staging.yaml` and `argocd/apps/overlays/staging/kustomization.yaml` via PR.
4. After staging verification, tag the release (`v1.1.0`) and update `targetRevision` in `argocd/root-app-prod.yaml` and `argocd/apps/overlays/prod/kustomization.yaml` via PR.

## Rollback Procedure

### Preferred: Git Revert

Git is the single source of truth. To roll back a bad change:

```bash
git revert <bad-commit-sha>
git push origin main
```

For `staging` or `prod`, open a PR reverting the `targetRevision` tag in `argocd/root-app-<env>.yaml` and `argocd/apps/overlays/<env>/kustomization.yaml` to the previous known-good tag. Because `selfHeal: true` is enabled, Argo CD automatically reconciles the cluster back to the reverted state.

### Emergency: Argo CD CLI Revision Rollback

Because every Application retains `revisionHistoryLimit: 10`, you can roll back an individual Helm-backed Application immediately via the Argo CD CLI:

```bash
# Inspect deployment history and find the target revision ID
argocd app history ingress-nginx

# Temporarily disable auto-sync so selfHeal does not immediately re-sync HEAD
argocd app set ingress-nginx --sync-policy none

# Roll back to a previous history ID
argocd app rollback ingress-nginx <history-id>
```

Once stabilized, revert the offending commit in Git and re-enable automated sync:

```bash
argocd app set ingress-nginx --sync-policy automated --auto-prune --self-heal
```
