# Spec: alerts

Status: **the first nine run on the local hub.** The rest is in the steps below.

## Goal
When something breaks, the people who can fix it hear about it before their users tell them.

## Proposal
**Grafana checks a short list of rules** against the logs and metrics the hub already keeps. The rules live in git and are
the same in every workspace, so each tenant's rules only see its own data.

**Alerts are written to a log at first,** because there is no chat channel yet. Grafana does this itself: each alert that
starts or stops becomes a line in Loki, for the platform team. Tenants see their own on the alerts page of their workspace.
A chat channel is one more setting later.

Every alert says what broke, for whom, and what to do next. If there is nothing to do, it isn't an alert.

| For | Alert | After |
| --- | --- | --- |
| Tenant | A service is down | 5 minutes |
| Tenant | Pods keep restarting | 5 minutes |
| Tenant | A pod can't start, and why | 10 minutes |
| Tenant | Many of its requests fail | 5 minutes |
| Tenant | A deploy is stuck | 15 minutes |
| Platform | A cluster stopped sending | 10 minutes |
| Platform | Argo CD can't reach a cluster | 10 minutes |
| Platform | Cloud resources aren't ready | 15 minutes |
| Platform | A node's disk is almost full | 10 minutes |

They are short files in [`platform/telemetry/alerts/`](../../platform/telemetry/alerts): a name, a question that only answers for
what is wrong, what to say, and what to do. **Not yet:** OpenBao locked, a late backup, and certificates about to expire.

## Decided
- **Grafana,** not Mimir's own rules with Alertmanager. It is there already, and covers logs as well as metrics.
- **Tenants get the alerts above by default.** Writing their own comes later.
- **Tenants choose their own channel later,** once we know which kind of channel we support.
- **Two levels:** *act now* and *look today*. Nobody is paged until someone is on call.
- **Outside production, only *look today*.**
- **Each hub watches the other,** and one service outside watches both before going live. A hub can't report its own end.

## In steps
1. Collect what is missing: pods' state, Argo CD, Crossplane, Envoy Gateway. **Done.**
2. The rules, written to the log: `{from="state-history"}` in Grafana's Logs. **Done.** OpenBao and certificates after that.
3. The hubs watching each other, once there are two.
4. A chat channel, once chosen.

## Limits
- What someone silences or changes in Grafana is lost when it restarts.
- While the hub is down there are no alerts, only the missing sign of life from step 3.
- The alerts log is kept as long as other logs: a day.

## Done when
On the local clusters each thing is broken on purpose. Its alert starts, appears in the right workspace and in the log, in
no other tenant's workspace, and stops once it is fixed.
