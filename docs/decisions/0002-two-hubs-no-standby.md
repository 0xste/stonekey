# 2. Two hubs, and no standby

Status: accepted.

## Context
A hub runs Argo CD, Crossplane, OpenBao and telemetry for many clusters. Losing it, or breaking it with a change, reaches all of them.

## Decision
One hub for production and one for everything else. Neither has a standby: a lost hub is rebuilt from git and backups, within an hour.
Tenants' services never depend on a hub to keep serving.

## Not chosen
- **A hub per cluster:** many more to run and upgrade.
- **A second hub on standby:** twice the cost, and a failover to test, for something no request goes through.

## Consequences
- While a hub is down there are no deploys, new secret values or dashboards for its clusters.
- Rebuilding has to work, so it is [drilled](../platform/recovery-drills.md).
- Hub changes are tried away from production first.

Which clusters each one serves: [decision 16](0016-a-hub-serves-every-cloud.md). Details: [GitOps bridge](../platform/gitops-bridge.md), [recovery](../platform/disaster-recovery.md)
