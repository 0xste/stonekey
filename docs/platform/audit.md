# Spec: audit trail

Status: **steps 1 to 3 are built,** locally. Needs [telemetry](observability.md).

## Goal
Answer "who changed this, when, and what allowed it?" for any service on any cluster, well enough for a SOC 2 or ISO 27001
audit later.

## Today
- **Every deploy names who asked:** its commit in the deploy repository has the tenant's repository, commit and workflow run. A render on a
  laptop doesn't, as it has no run.
- **Sign-ins, and every read and change of a secret,** are in Grafana for the platform team: Explore, source "Audit",
  `{service_name="dex"}` or `{service_name="openbao"}`. They hold names and email addresses, never a secret's value.
- **What is done directly on a cluster or the hub:** changes, reads of Secrets, and going into a pod, under
  `{service_name="kubernetes"}`. What Argo CD, Crossplane and Kubernetes itself change is left out, as it follows from git. Their
  reads and changes of Secrets are kept. [The policy](../../local/kind/audit-policy.yaml) decides. Locally everyone is
  `kubernetes-admin`, so it can't say which person.
- **A command run in a pod is recorded whole.** What looks like a password is hidden before it is stored, but not every way to
  write one is recognised. So never put a secret in a command.
- **Two kinds of line start an [alert](alerts.md):** a call of the platform's own that was refused, and policies or rights changed by hand. Argo CD reverts any
  other change made by hand, quietly.

## What is recorded

| Question | Record |
| --- | --- |
| Who asked for the change | The GitOps commit names the tenant repo, its commit and the workflow run |
| When it reached a cluster | Argo CD sync events |
| Who signed in to Argo CD, Grafana or OpenBao | Dex, which all three use |
| Who entered or read a secret | OpenBao's audit log |
| Who touched a cluster directly | The Kubernetes audit log: changes, and reads of Secrets, never their values |
| What was refused | Renderer, lock and policy refusals |
| What happened to cloud resources | The cloud provider's own audit log |

## How
**Each source writes to a file or its log, and the collector on that node sends it to Loki,** like other logs. They are
stored apart from them, under `audit`, which only the platform team can search. So they can get their own
retention later, without moving anything.

- **They are not held to the platform's [quiet log levels](observability.md).** Dex records sign-ins as `info`, so it
  goes back to that level.
- **The hub has a small collector of its own** ([`audit.yaml`](../../platform/telemetry/audit.yaml)), which reads only OpenBao's, Dex's
  and the hub's Kubernetes audit logs. It has its own namespace, because reading files on a node takes more rights than `telemetry` allows. Records wait on
  the node's disk while Loki is away.
- **On GKE and EKS** the Kubernetes audit log comes from the cloud, not from a file on a node.

## Decided
- **We plan for both SOC 2 and ISO 27001.** This covers the records only. Either also needs written policies, reviews and an auditor.
- **Written to a file now, kept as long as other logs.** How long to keep them, and where, is a separate piece of work. Until
  then they are gone after a day, which is not enough for either.
- **On real targets, platform admins can't change or delete them:** they also go to write-once storage.

## In steps
1. GitOps commits name the tenant's commit and the workflow run. **Done.**
2. A collector on the hub, and the `audit` store: OpenBao and Dex. **Done.**
3. The Kubernetes audit log, on the local clusters. **Done.**
4. How long it is kept, on real hubs. **The plan:** 90 days in Loki, searched in Grafana as now. The collector also writes everything straight to
   S3 or another store, write-once, for a year: plain JSON by day and source, searched with SQL when needed. That copy doesn't depend on Loki. A
   laptop keeps a day. Needs its own spec, before the first real hub.

## Done when
A test signs in, enters a secret, deploys, and changes something by hand on a cluster. All four can be traced to who did it,
and a tenant can't see any of them.
