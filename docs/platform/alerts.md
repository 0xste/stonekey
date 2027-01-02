# Spec: alerts

Status: **the first nine run on the local hub.** Of the newer ones, OpenBao's was tried there: locked on purpose, the alert came after 7 minutes. The others are built, but nobody has
made them start on a hub yet.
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
| Tenant | A container was stopped for using too much memory | 1 minute |
| Tenant | Many of its requests fail | 5 minutes |
| Tenant | The slowest 5% of its requests take over a second, with more than 20 in 5 minutes | 10 minutes |
| Tenant | A deploy is stuck | 15 minutes |
| Tenant | A service missed its objective over a day: the allowance is used up | 5 minutes |
| Platform | A cluster stopped sending | 10 minutes |
| Platform | Argo CD can't reach a cluster | 5 minutes |
| Platform | Cloud resources aren't ready | 15 minutes |
| Platform | A node's disk is almost full | 10 minutes |
| Platform | OpenBao is down or locked | 5 minutes |
| Platform | OpenBao's hourly backup is late or failed | 70 minutes after the last one |
| Platform | One of the platform's own deploys is stuck | 30 minutes |
| Platform | A certificate on the hub has less than 14 days left, or was never made | 15 minutes |
| Platform | One of the platform's own programs was refused something | 1 minute |
| Platform | Policies or rights were changed on a cluster or the hub, not through git | 1 minute |

They are short files in [`platform/telemetry/alerts/`](../../platform/telemetry/alerts): a name, a question that only answers for
what is wrong, what to say, and what to do.

**No numbers is not good news.** Those for OpenBao, its backup and certificates also start when what they look at stops arriving, for example because the
collector on the hub is down. Most others stay quiet then.

**How the hub knows:**
- **OpenBao** is asked every minute whether it is well. It says yes only when it is unlocked.
- **Its backup** writes a line once the file is in the bucket. That line is kept with the [audit trail](audit.md).
- **Refusals and changes outside git** are in the [audit trail](audit.md). Argo CD's and Crossplane's calls are recorded for Secrets only, so other refusals of
  theirs aren't seen. On a laptop everything done by hand with `kubectl` counts as outside git, such as a test that makes a role.
- **Certificates:** cert-manager says when each one ends. It renews them 30 days before, so at 14 days that has failed for two weeks.

## What a service should reach
Over the last 24 hours, because metrics are kept for a day:
- **99.5% of requests succeed.** Failed means failed on our side (5xx).
- **95% are answered within a second.**

**To change a number:** [`services.yaml`](../../platform/telemetry/dashboards/everyone/services.yaml), at the top. All of them are there, each explained. The alert
follows by itself. They are a first guess, to be tuned.

**The allowance** is what may still go wrong. At 99.5%, 5 of every 1000 requests may fail. In every workspace, the Services dashboard shows what was
reached and how much of the allowance is left: 100% is untouched, below 0% the objective was missed. With fewer than 1000 requests in a day it
says nothing, as a handful of bad ones would use it all up.

**How it differs from "fail" and "slow":** those say that something is wrong *now* and needs you now. This one adds up the day, and finds what they
miss: 1% failing all day never reaches their 5%. It is always *look today*, and says to hold back risky changes. A long outage starts
both, first the one, then the other. It stops when the bad hours are more than a day old.

**One target for everyone.** Another one for a tenant or service takes more than a few lines, as every workspace gets the same files: the targets would
have to be stored as a metric of their own, which both questions then look up.

**What it costs:** it reads 24 hours every minute, but only about 6 series per service: some 9,000 numbers. That is worked out, not measured. At
hundreds of services, put it in a group of its own that asks every 10 minutes.

## About the platform's own
**The platform's own deploys** wait 30 minutes, as a new hub took 7 to 8 on a laptop and a real one has more to fetch. Those on a cluster that Argo CD can't reach are
left out: a cluster that is off is one alert, not ten.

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
2. The rules, written to the log: `{from="state-history"}` in Grafana's Logs. **Done.** OpenBao, its backup, certificates and what came after: **built, not tried.** Clusters the hub makes: with the first one.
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
