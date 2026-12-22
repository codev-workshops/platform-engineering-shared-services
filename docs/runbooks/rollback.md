# Platform Rollback and Teardown Runbook

**Last verified against:** `e4e03e0` — [deploy-dev.sh](../../scripts/deploy-dev.sh), [teardown-dev.sh](../../scripts/teardown-dev.sh), [cdk/bin/cdk.ts](../../cdk/bin/cdk.ts), and [helm-releases/](../../helm-releases/). Re-validate this runbook when any of these sources change.

> **DANGER — stack deletion is destructive, not a rollback.** The platform stack is designed for teardown (`RemovalPolicy.DESTROY`); ECR explicitly sets `RemovalPolicy.DESTROY` and `emptyOnDelete: true`. Teardown deletes the cluster, workloads, and ECR repositories **including their images**. Redeploying an older CDK commit can also destroy data if the diff removes or replaces resources. A Git or Helm rollback does not restore deleted images, Kubernetes state, or persistent data. Check backups and image recovery before approving destructive changes.

Confirm the AWS account, region, and `kubectl config current-context` first. Record the failing revision, impact, and known-good candidate. Roll back the smallest layer that owns the change: platform Helm release, CDK infrastructure, or application Git configuration.

## Shared Helm release rollback — platform team

Use Helm's release names, not chart names. Get the history and select a known-good revision; do not assume the preceding revision is healthy.

| Release | Namespace | Release-specific checks |
|---|---|---|
| `ingress-nginx` | `ingress-nginx` | Verify controller pods, LoadBalancer address, and a known app route through the NLB. |
| `cert-manager` | `cert-manager` | Re-apply the ClusterIssuer manifest after the rollback; check issuer readiness and certificate events. |
| `prometheus` | `monitoring` | Rolls back Prometheus, Alertmanager, and Grafana together; check Pods, PVCs, and targets. Verify that Grafana credentials have not regressed. |
| `argocd` | `argocd` | Check shared components and app sync/health; this does not revert the apps' Git revisions. |
| ExternalDNS, if separately installed | Find with `helm list -A` | Not installed by the dev script. Use the actual release and namespace; review domain filter, TXT ownership, and expected records before rollback because `policy: sync` can delete records. |

```text
helm history <release> -n <namespace>
helm rollback <release> <revision> -n <namespace> --wait --timeout 5m
helm status <release> -n <namespace>
kubectl get pods -n <namespace>
```

After rolling back cert-manager, from the repository root, use the approved manifest with the ACME email already substituted:

```bash
kubectl apply -f helm-releases/cert-manager/cluster-issuer.yaml
kubectl get clusterissuer
```

Check chart/CRD compatibility before a rollback; do not assume Helm restores CRD schemas or persistent volume contents. If there is no known-good Helm revision or the rollback is unhealthy, consult the [incident runbook](incident-management.md) before trying a more disruptive action.

## CDK infrastructure rollback — platform team

1. Identify the previously deployed good Git commit. Use a separate worktree to avoid modifying the current checkout.
2. Install that revision's dependencies, then run `cdk diff` against the existing target stack. The example targets dev; use the verified stack name for staging or prod.

   ```text
   git worktree add --detach ../platform-rollback <known-good-commit>
   cd ../platform-rollback/cdk
   npm ci
   npx cdk diff WorkshopPlatformDev
   ```

3. Stop if the diff has unexpected deletions or replacements (especially EKS, namespaces, and ECR). Obtain platform approval and confirm recovery plans for any intended destructive change. Then deploy that same reviewed revision with `npx cdk deploy WorkshopPlatformDev`; do not run `cdk destroy` first. If CloudFormation is already rolling back or the stack is in a failed rollback state, inspect stack events and resolve that state before starting another deploy.
4. Verify CloudFormation stack status and the affected resources, then check nodes, Pods, and app paths in the [deployment checklist](deployment.md#post-deploy-checklist). The CDK deploy does not independently restore Helm release revisions.

## ArgoCD-managed app rollback — app team

In the app IaC repo, revert the bad deployment commit with `git revert <bad-commit>` and merge the revert into the revision tracked by the affected Application. Verify the prior image still exists and that the rollback is compatible with any data migrations. Let automated sync reconcile it, or use the agreed manual sync workflow if automation is disabled. Check `kubectl get applications -n argocd` and the app's Pods, Ingress, and service health. Do not edit live workloads as a substitute for the Git revert; automated self-heal may undo the edit. The platform team handles controller or shared infrastructure faults, not the app revert.

## Intentional dev teardown — never for service recovery

1. Confirm the target is `workshop-dev`, use an isolated kubeconfig or verify the current context explicitly, and ensure the app teams have exported needed data and saved images outside the stack. The script tolerates a failed kubeconfig update, so an unrelated current context could otherwise receive the Helm uninstalls.
2. Run `./scripts/teardown-dev.sh` from the repository root; type **`destroy`** only after confirming the deletion. Any other input aborts.
3. The script refreshes kubeconfig on a best-effort basis, then uninstalls `argocd` → `prometheus` → `cert-manager` → `ingress-nginx`. Uninstall errors are treated as already removed, so verify cleanup rather than trusting that message.
4. It runs `npx cdk destroy WorkshopPlatformDev --force` from `cdk/`. Verify the stack was deleted in the intended account and region and check for outstanding resources or costs. The script preserves `CDKToolkit`; bootstrap assets are outside this teardown.
