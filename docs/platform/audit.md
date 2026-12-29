# Spec: audit trail

Status: **agreed**, not built yet. Needs [telemetry](observability.md), which runs locally.

## Goal
Answer "who changed this, when, and what allowed it?" for any service on any cluster, well enough for a SOC 2 or ISO 27001
audit later.

## Today
The GitOps repo's history shows every change, but its author is always the bot, and a local render's
commit doesn't name the tenant commit it came from. Changes made directly on a cluster are reverted by
Argo CD, and nobody is told. OpenBao records every read and change of a secret, but only in its pod's own log. Nothing
records who signed in.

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
- **The hub needs a collector too.** Today only workload clusters have one, and OpenBao, Dex and Argo CD run on the hub.
- **On GKE and EKS** the Kubernetes audit log comes from the cloud, not from a file on a node.

## Decided
- **We plan for both SOC 2 and ISO 27001.** This covers the records only. Either also needs written policies, reviews and an auditor.
- **Written to a file now, kept as long as other logs.** How long to keep them, and where, is a separate piece of work. Until
  then they are gone after a day, which is not enough for either.
- **On real targets, platform admins can't change or delete them:** they also go to write-once storage.

## In steps
1. GitOps commits name the tenant's commit and the workflow run. Needs no new part.
2. A collector on the hub, and the `audit` store: OpenBao and Dex.
3. The Kubernetes audit log, on the local clusters.
4. Retention per kind of log, and write-once storage. Needs its own spec, before the first real hub.

## Done when
A test signs in, enters a secret, deploys, and changes something by hand on a cluster. All four can be traced to who did it,
and a tenant can't see any of them.
