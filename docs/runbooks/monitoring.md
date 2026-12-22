# Platform Monitoring Runbook

**Last verified against:** `e4e03e0` — [deploy-dev.sh](../../scripts/deploy-dev.sh), [teardown-dev.sh](../../scripts/teardown-dev.sh), [cdk/bin/cdk.ts](../../cdk/bin/cdk.ts), and [helm-releases/](../../helm-releases/). Re-validate this runbook when any of these sources change.

## Stack and limits

The dev script deploys the `kube-prometheus-stack` chart as Helm release `prometheus` in `monitoring`. It uses the repo's [Prometheus](../../helm-releases/monitoring/prometheus/values.yaml) and [Grafana](../../helm-releases/monitoring/grafana/values.yaml) values together. Prometheus collects metrics, node exporter provides host metrics, kube-state-metrics exposes Kubernetes object state, Alertmanager handles alert routing, and Grafana queries metrics for dashboards.

| Component | Repository settings |
|---|---|
| Prometheus | 7-day retention; 20Gi ReadWriteOnce PVC request. High ingest can exhaust disk before seven days. |
| Grafana | Persistence enabled; 5Gi PVC request. |
| Alertmanager | Enabled; no platform-specific routing or receivers defined in the repo. |

PVC requests are not evidence of bound storage. Check the actual PVCs and investigate the StorageClass/provisioner if they stay Pending.

## Access

Confirm `kubectl config current-context`. Use authorized local port-forwards, not public Services for monitoring. Discover the service names and ports first; the examples use typical names for this release and should be adjusted to match the live cluster.

```bash
kubectl -n monitoring get svc
# Run each needed forward in a separate terminal:
kubectl -n monitoring port-forward svc/prometheus-grafana 3000:80
kubectl -n monitoring port-forward svc/prometheus-kube-prometheus-prometheus 9090:9090
kubectl -n monitoring port-forward svc/prometheus-kube-prometheus-alertmanager 9093:9093
```

- **Grafana:** <http://localhost:3000>. Use the credential provided through the approved secret store. Rotate the `changeme` placeholder as documented in [deployment](deployment.md#secrets-handoff); do not use it for shared access.
- **Prometheus:** <http://localhost:9090>. Use **Status → Targets** for scrape failures and **Alerts** for loaded rules and current state.
- **Alertmanager:** <http://localhost:9093>. Check incoming alerts and routing; receiving alerts here does not prove notifications are delivered to an on-call team.

## Health checks

```bash
helm status prometheus -n monitoring
kubectl -n monitoring get deploy,sts,pods,svc,pvc
kubectl -n monitoring get events --sort-by=.lastTimestamp
kubectl get servicemonitors,prometheusrules -A
# While the relevant forwards above are running:
curl -fsS http://localhost:9090/-/ready
curl -fsS http://localhost:9093/-/ready
curl -fsS http://localhost:3000/api/health
```

Check that chart workloads are ready, PVCs Bound, and expected targets Up. For a down target, use the target's last scrape error to distinguish endpoints, DNS/connectivity, TLS, and HTTP failures. If the target is missing entirely, check ServiceMonitor selection before debugging connectivity.

## App-team scrape contract

1. Expose metrics from an app-owned Service on a **named Service port** (for example `http`). Set the Service's target to the app's actual metrics port and verify ready endpoints.
2. Put a `ServiceMonitor` in the app IaC chart. Match Service labels with `spec.selector`; set `spec.endpoints[].port` to the Service port **name** and `path` to the app metrics endpoint (usually `/metrics`). Check the deployed Prometheus `serviceMonitorSelector` and `serviceMonitorNamespaceSelector` and match the required labels and namespace selection; the repo does not override those chart settings. See the [onboarding example](../onboarding.md#4-create-a-helm-chart).
3. Verify the app namespace has [`allow-prometheus-scrape`](../../k8s/network-policies/default-deny.yaml) alongside default-deny. It permits TCP from the `monitoring` namespace to the **pod's destination port** 8080 or 9090 only. A different Service port is fine if the target pod port is allowed. For another pod port, coordinate a narrowly scoped app-specific policy with the app team; do not remove default-deny.
4. Verify discovery and a successful scrape in Prometheus Targets, then query `up` for the target. Useful live checks:

   ```bash
   kubectl -n monitoring get prometheus -o yaml
   kubectl -n "$NS" get servicemonitor,svc,endpointslices,networkpolicy
   ```

App teams own their metrics endpoints, ServiceMonitors, and app-specific policies. Platform owns Prometheus selection/configuration and the baseline policy.

## Gaps and recommended alerts

The repository provides no custom `PrometheusRule` resources or operational Alertmanager receivers/routes. The upstream chart may install default rules and a default routing config; inspect the running rules and routes before relying on them. The Grafana values declare a file provider but the repo supplies no dashboard files; chart-generated dashboards may still be present. Neither default chart rules nor default dashboards should be treated as evidence of team-specific monitoring coverage.

Review chart defaults first, then add or tune these rules with the platform team. Confirm that metrics are present and routed to a real, tested receiver; thresholds below are starting points, not live configuration.

| Signal | Recommended starting condition | Check before enabling |
|---|---|---|
| Node CPU | Non-idle CPU above 90% for 15 minutes | Node exporter CPU metrics; scope by node. |
| Node disk | Less than 15% free on a real filesystem for 15 minutes | Node exporter filesystem metrics; exclude pseudo/ephemeral mounts as appropriate. |
| Pod crash loops | Container remains in `CrashLoopBackOff` for 10 minutes | kube-state-metrics waiting reasons; route by namespace. |
| Certificate expiry | Certificate expires in less than 14 days | Verify cert-manager metrics are scraped, or use an external TLS probe for served certificates. |
| Ingress 5xx | More than 5% of requests return 5xx for 10 minutes with a traffic minimum | Verify ingress controller metrics and segment by route or service. |
| ArgoCD sync failures | A failed sync operation or an application remains OutOfSync for 15 minutes | Enable/verify scraping of ArgoCD metrics and exclude planned sync windows. |

Provision platform dashboards in version control and test notification delivery end to end before relying on alerting.
