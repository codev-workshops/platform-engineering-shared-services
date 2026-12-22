# Platform Runbooks

| Runbook | When to use it |
|---|---|
| [Deployment](deployment.md) | Prepare an environment, deploy dev shared services, and verify readiness and credential handoff. |
| [Rollback and teardown](rollback.md) | Revert a platform or app change, or intentionally destroy dev infrastructure. |
| [Incident management](incident-management.md) | Classify impact, route to an owner, and triage a failure domain. |
| [Monitoring](monitoring.md) | Access and check the monitoring stack, onboard an app scrape target, or close alerting gaps. |

For ownership and service onboarding, see [Platform Architecture](../architecture.md) and [App Team Onboarding](../onboarding.md). Re-validate the runbooks when the deploy or teardown script, CDK entrypoint, or Helm releases change.
