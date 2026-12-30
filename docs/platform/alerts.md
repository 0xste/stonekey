# Spec: alerts

Status: **the first nine run on the local hub.** Three more are built, but not tried on a hub yet: OpenBao, its backup and certificates.
The rest is in the steps below.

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
| Platform | Argo CD can't reach a cluster | 5 minutes |
| Platform | Cloud resources aren't ready | 15 minutes |
| Platform | A node's disk is almost full | 10 minutes |
| Platform | OpenBao is down or locked | 5 minutes |
| Platform | OpenBao's hourly backup is late or failed | 70 minutes after the last one |
| Platform | A certificate on the hub has less than 14 days left, or was never made | 15 minutes |

They are short files in [`platform/telemetry/alerts/`](../../platform/telemetry/alerts): a name, a question that only answers for
what is wrong, what to say, and what to do.

**No numbers is not good news.** The last three also start when what they look at stops arriving, for example because the
collector on the hub is down. Most others stay quiet then.

**How the hub knows:**
- **OpenBao** is asked every minute whether it is well. It says yes only when it is unlocked.
- **Its backup** writes a line once the file is in the bucket. That line is kept with the [audit trail](audit.md).
- **Certificates:** cert-manager says when each one ends. It renews them 30 days before, so at 14 days that has failed for two weeks.

**Not yet: a cluster that the hub makes, or one of its machines, stays unhealthy.** The hub makes no cluster yet, and nothing
collects this. When it [makes the first one](clusters.md#order), there are two ways:
1. **One more rule, and nothing new to run.** Argo CD applies the cluster, and already sends the health of what it applies to the
   hub's metrics. [Its own check](https://github.com/argoproj/argo-cd/blob/v3.6.7/resource_customizations/cluster.x-k8s.io/Cluster/health.lua) looks for a
   condition that Cluster API [no longer has](https://github.com/kubernetes-sigs/cluster-api/blob/v1.15.1/api/core/v1beta2/cluster_types.go), so it also
   takes a short check of our own, like the ones for Cluster API's parts. It says which cluster, not which machine. Start with this.
2. **Each machine by name.** That takes kube-state-metrics on the hub too, with
   [Cluster API's own settings](https://github.com/kubernetes-sigs/cluster-api/blob/v1.15.1/core/config/metrics/crd-metrics-config.yaml)
   for it (1,750 lines), the right to read its objects, and a job to collect it.

## Decided
- **Grafana,** not Mimir's own rules with Alertmanager. It is there already, and covers logs as well as metrics.
- **Tenants get the alerts above by default.** Writing their own comes later.
- **Tenants choose their own channel later,** once we know which kind of channel we support.
- **Two levels:** *act now* and *look today*. Nobody is paged until someone is on call.
- **Outside production, only *look today*.**
- **Each hub watches the other,** and one service outside watches both before going live. A hub can't report its own end.

## In steps
1. Collect what is missing: pods' state, Argo CD, Crossplane, Envoy Gateway. **Done.**
2. The rules, written to the log: `{from="state-history"}` in Grafana's Logs. **Done.** OpenBao, its backup and certificates: **built, not tried.** Clusters the hub makes: with the first one.
3. The hubs watching each other, once there are two.
4. A chat channel, once chosen.

## Limits
- What someone silences or changes in Grafana is lost when it restarts.
- While the hub is down there are no alerts, only the missing sign of life from step 3.
- A new hub, or one whose logs were lost, says the backup is late until the next full hour. So does a laptop that slept.
- The alerts log is kept as long as other logs: a day.

## Done when
On the local clusters each thing is broken on purpose. Its alert starts, appears in the right workspace and in the log, in
no other tenant's workspace, and stops once it is fixed.
