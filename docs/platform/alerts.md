# Spec: alerts

Status: **agreed**, not built yet. Needs [telemetry](observability.md), which runs locally.

## Goal
When something breaks, the people who can fix it hear about it before their users tell them.

## Proposal
**Grafana checks a short list of rules** against the logs and metrics the hub already keeps. The rules live in git and are
the same in every workspace, so each tenant's rules only see its own data.

**Alerts are written to a log at first,** because there is no chat channel yet. Grafana does this itself: each alert that
starts or stops becomes a line in Loki, for the platform team. Tenants see their own on the alerts page of their workspace.
A chat channel is one more setting later.

Every alert says what broke, for whom, and what to do next. If there is nothing to do, it isn't an alert.

| For | Alert | Measured with |
| --- | --- | --- |
| Tenant | Its service is down, or its pods keep restarting | the collector, more settings |
| Tenant | Many of its requests fail | Envoy Gateway, not collected yet |
| Tenant | Its deploy is stuck | Argo CD, not collected yet |
| Platform | Argo CD can't sync, or a claim isn't ready | Argo CD and Crossplane, not collected yet |
| Platform | OpenBao is locked, or its backup is late | not measured yet |
| Platform | A certificate is about to expire | not measured yet |
| Platform | A cluster stopped sending, or its logs are being dropped | the collector, partly |

## Decided
- **Grafana,** not Mimir's own rules with Alertmanager. It is there already, and covers logs as well as metrics.
- **Tenants get the three alerts above by default.** Writing their own comes later.
- **Tenants choose their own channel later,** once we know which kind of channel we support.
- **Two levels:** *act now* and *look today*. Nobody is paged until someone is on call.
- **Outside production, only *look today*.**
- **Each hub watches the other,** and one service outside watches both before going live. A hub can't report its own end.

## In steps
1. Collect what is missing: pods' state, Argo CD, Crossplane, Envoy Gateway.
2. The rules, written to the log. OpenBao and certificates after that.
3. The hubs watching each other, once there are two.
4. A chat channel, once chosen.

## Limits
- What someone silences or changes in Grafana is lost when it restarts.
- While the hub is down there are no alerts, only the missing sign of life from step 3.
- The alerts log is kept as long as other logs: a day.

## Done when
On the local clusters each thing is broken on purpose. Its alert starts, appears in the right workspace and in the log, in
no other tenant's workspace, and stops once it is fixed.
