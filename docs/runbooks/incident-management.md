# Platform Incident Management Runbook

**Last verified against:** `e4e03e0` — [deploy-dev.sh](../../scripts/deploy-dev.sh), [teardown-dev.sh](../../scripts/teardown-dev.sh), [cdk/bin/cdk.ts](../../cdk/bin/cdk.ts), and [helm-releases/](../../helm-releases/). Re-validate this runbook when any of these sources change.

## Declare severity and route the incident

| Severity | Definition | First escalation |
|---|---|---|
| SEV1 | Cluster or shared service outage with widespread impact, critical production path unavailable, or active data loss | Page the platform team immediately and notify affected app teams. |
| SEV2 | Significant degradation, a partial outage, or a single workload unavailable with no acceptable workaround | Notify the owning team promptly; include platform if a shared dependency or namespace control is implicated. |
| SEV3 | Limited impact with a workaround, or a non-urgent configuration issue | Open a ticket with the owning team; escalate if impact grows. |

The **platform team** owns EKS/VPC, ECR, shared Helm releases and DNS, namespace provisioning, quotas, and baseline network policies. **App teams** own workloads in their namespaces, app Helm charts, Ingresses, ArgoCD Application manifests, and app-specific network policies. Follow the established on-call channel or incident process; this repo does not define a paging roster. See [architecture](../architecture.md) and [onboarding](../onboarding.md).

1. Confirm AWS account, region, and `kubectl config current-context`. Record the start time in UTC, impacted namespaces or routes, and last changes.
2. Start with read-only checks. Use the sections below to identify the owner, agree on a reversible mitigation, and post status and impact updates. Share relevant events and logs without credentials.
3. Verify recovery from the affected client path and check health after the change. Record the cause and follow-up actions. Use the [rollback runbook](rollback.md) if reverting a change; do not tear down a stack to resolve an incident.

In the examples, set `REGION`, `CLUSTER`, and `NS` to the affected region, cluster, and namespace. Set `NODE`, `HOST`, `CERT`, or `APP` to the affected resource or hostname where used.

## EKS nodes NotReady

- **Symptoms:** One or more NotReady nodes, workload evictions, or Pods Pending across namespaces.
- **Detection:** Check node conditions and events, then compare managed node group status. Use the name returned by `list-nodegroups` for `NODEGROUP`.

  ```bash
  kubectl get nodes -o wide
  kubectl describe node "$NODE"
  kubectl get pods -A --field-selector "spec.nodeName=$NODE"
  aws eks list-nodegroups --region "$REGION" --cluster-name "$CLUSTER"
  aws eks describe-nodegroup --region "$REGION" --cluster-name "$CLUSTER" --nodegroup-name "$NODEGROUP"
  ```

- **Mitigation:** Restore healthy node capacity and investigate pressure, connectivity, or a failed node-group update. Cordon an impaired node if appropriate; before draining or replacing it, verify spare capacity, disruption budgets, and stateful workload impact.
- **Escalation:** Platform owns node groups and networking. Notify app teams about displacement; escalate to AWS support through the platform team if evidence points to a managed EKS or EC2 issue.

## ingress-nginx / NLB 5xx

- **Symptoms:** Requests through an Ingress return 502/503/504 or time out. The NLB is layer 4; investigate the HTTP response at ingress-nginx or its upstream rather than assuming the NLB generated it.
- **Detection:** Reproduce on a known route, then check NLB binding, controller logs, Ingress rules, and ready Service endpoints.

  ```bash
  curl -sS -o /dev/null -w '%{http_code}\n' "https://$HOST/"
  kubectl -n ingress-nginx get svc,pods -o wide
  kubectl -n ingress-nginx logs -l app.kubernetes.io/component=controller --since=15m --tail=100
  kubectl -n "$NS" get ingress,svc,endpointslices
  kubectl -n "$NS" describe ingress
  ```

- **Mitigation:** For one route, restore healthy app endpoints or correct its Service mapping, Ingress, or app policy. For multiple routes, check NLB listeners and target health in AWS and restore the shared controller or roll back its release if a recent change caused the issue.
- **Escalation:** App team for route-specific backend faults; platform for shared controller, node, NLB, or baseline policy issues.

## cert-manager issuance failures

- **Symptoms:** Certificate is not Ready, renewal is pending, or clients report expiry/untrusted TLS.
- **Detection:** Inspect issuer, Certificate, and ACME Order/Challenge events. Both issuers use HTTP-01 through the `nginx` ingress class.

  ```bash
  kubectl get clusterissuer letsencrypt-staging letsencrypt-prod
  kubectl -n "$NS" describe certificate "$CERT"
  kubectl -n "$NS" get certificaterequests,orders,challenges
  kubectl -n "$NS" describe challenge
  kubectl -n cert-manager logs deployment/cert-manager --since=15m
  dig +short "$HOST"
  ```

- **Mitigation:** Use `letsencrypt-staging` to test issuance; its certificates are not publicly trusted. For a publicly trusted endpoint use `letsencrypt-prod` once DNS resolves to the correct ingress and public TCP 80 reaches the HTTP-01 solver. Fix the Ingress issuer annotation, host/DNS, or solver reachability based on challenge events; do not repeatedly request production certificates while validation fails. A local-only hostname such as `argocd.workshop.local` is not a public ACME endpoint.
- **Escalation:** App team for app Ingress/TLS configuration; platform for shared issuers, cert-manager controller, DNS, or ingress routing.

## ExternalDNS sync failures

- **Symptoms:** Public records are missing, stale, or point at an old ingress.
- **Detection:** Confirm the controller actually exists; the dev script does not install it. If separately installed into another namespace, use that namespace and the discovered workload name.

  ```bash
  helm list -A
  kubectl -n external-dns get deploy,pods,serviceaccount
  kubectl -n external-dns logs deployment/external-dns --since=15m
  kubectl -n "$NS" get ingress -o wide
  dig +short "$HOST"
  ```

- **Mitigation:** If absent, route the request to platform for approved DNS provisioning. Otherwise verify the Ingress hostname/address, the configured public zone/domain filter, service account IAM role (not the placeholder `ACCOUNT_ID` ARN), and TXT ownership. Correct only the affected configuration and verify record changes. `policy: sync` can remove records; do not broaden the filter or change `txtOwnerId` as a quick fix.
- **Escalation:** App team for a wrong Ingress hostname; platform for controller installation, Route 53, IAM, DNS ownership, or unexpected deletions.

## ArgoCD OutOfSync / Degraded

- **Symptoms:** The desired Git state differs from the live resources, or applied resources are unhealthy. These statuses can occur independently.
- **Detection:** Check Application conditions and sync/health, then compare the Git revision and the app namespace events.

  ```bash
  kubectl -n argocd get applications
  kubectl -n argocd describe application "$APP"
  kubectl -n argocd get pods
  kubectl -n "$NS" get pods
  kubectl -n "$NS" get events --sort-by=.lastTimestamp
  ```

- **Mitigation:** Correct the app chart, values, revision, or image reference in Git and let reconciliation run (or sync per app policy). Revert a bad deployment using the [app rollback procedure](rollback.md#argocd-managed-app-rollback--app-team); avoid a blind force-sync or pruning before understanding the diff.
- **Escalation:** App team for its Application and workload; platform for a shared controller/repo-server failure, cluster access, or errors across unrelated apps.

## NetworkPolicy default-deny blocking app traffic

- **Symptoms:** Healthy Pods cannot reach other services or dependencies, ingress from unexpected sources fails, or scrape targets time out.
- **Detection:** Compare the source/destination pod and namespace labels, selected policies, and actual destination port; test from an affected pod using an available client, not from an unrelated debug namespace.

  ```bash
  kubectl -n "$NS" get networkpolicy
  kubectl -n "$NS" describe networkpolicy
  kubectl -n "$NS" get pods --show-labels
  kubectl -n "$NS" get svc,endpointslices
  kubectl get namespaces --show-labels
  ```

- **Mitigation:** Keep `default-deny-all`. The [baseline](../../k8s/network-policies/default-deny.yaml) allows TCP/UDP DNS on 53, ingress from `ingress-nginx`, and monitoring ingress on TCP 8080/9090 through `allow-prometheus-scrape`. Restore missing baseline policies via platform. Add narrowly scoped app policy rules in app Git for required traffic; where both source and destination Pods are isolated, verify both source egress and destination ingress.
- **Escalation:** App team for its labels, ports, dependencies, and app-specific policies; platform for baseline or cluster-wide enforcement issues.

## ResourceQuota admission or scheduling failures

- **Symptoms:** A rollout stalls with fewer replicas than expected and ReplicaSet `FailedCreate` events report `exceeded quota`. Quota denies creation at admission; an existing Pending Pod with `FailedScheduling` needs a separate scheduling/capacity check.
- **Detection:** Compare quota usage and hard limits with the chart's requests/limits and replica count, including LimitRange defaults and rollout surge.

  ```bash
  kubectl -n "$NS" describe resourcequota
  kubectl -n "$NS" describe limitrange
  kubectl -n "$NS" get deploy,rs,pods
  kubectl -n "$NS" get events --sort-by=.lastTimestamp
  ```

- **Mitigation:** Correct unreasonable requests or reduce replica/surge settings if safe. Request a platform quota adjustment through [CDK namespace config](../../cdk/bin/cdk.ts) when justified instead of patching the managed quota permanently. For existing Pending Pods, inspect pod events for node capacity, affinity, taints, or volume constraints.
- **Escalation:** App team for workload sizing and rollout changes; platform for namespace quota changes or cluster capacity.
