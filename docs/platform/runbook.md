# Runbook

What happens, in which order, and how long it takes. [Outages and recovery](disaster-recovery.md) says why the order is so, and what keeps running meanwhile.

**All times are from one laptop** (6 processors and 12 GB for the containers, most images downloaded before), on 29 and 30 December 2026. Expect a cloud to be slower: a managed
control plane alone can take 10 minutes or more. Nothing here was timed on a cloud yet.

## At a glance

| What | Command | Takes | Times measured |
| --- | --- | --- | --- |
| [Everything from nothing](#1-from-nothing) | `make up CLUSTER=<name>` | 15 to 17 min | 2 |
| [A lost hub](#2-the-hub-is-lost) | `make drill-hub` | 7 to 9 min | 2 |
| [A lost cluster](#3-a-cluster-is-lost) | `make reset CLUSTER=<name>` | 4 to 5 min | 4 |
| [A broken machine](#4-a-machine-breaks) | none | 3 min | 1 |
| [A new Kubernetes version](#5-a-new-kubernetes-version) | not built yet | 4 min for 3 machines | 1 |
| [A tenant's deploy](#6-a-tenant-deploys) | a commit | 6 s | 32 |
| The laptop's container machine restarts | none, then [reconnect](#7-the-laptop-restarts) | 1 min | 1 |

## 1. From nothing

`make up` does all of it. **The hub first,** since it installs everything else.

| After | On the hub | If it stops here |
| --- | --- | --- |
| 0:20 | The cluster is there | `docker ps`, and is there enough memory? |
| 1:40 | The Git server | `make images` |
| 2:00 | Argo CD. From here on it does the work | `kubectl --context kind-<hub> -n argocd get pods` |
| 2:20 | Crossplane | |
| 3:00 | OpenBao, which unlocks itself | The key: `build/openbao/unlock.key`. **Without it no secret can be read again** |
| 4:20 | cert-manager | |
| 7:00 | Telemetry, Grafana last | Nothing waits for it |
| 7:20 | Crossplane's providers | This is the longest wait: they are big downloads |
| 9:25 | Cluster API | |
| 9:50 | Tenants' setup and buckets. The hub is ready | `make status CLUSTER=<name>` |

This one was measured while tests ran on the same laptop. Without them and before Cluster API was part of it, a hub took 6:34 and 8:05. With everything to download it took about 12.

**Then a workload cluster,** in 4 to 5 minutes:

| After | On the cluster |
| --- | --- |
| 1:00 | The control plane answers |
| 1:05 | The hub knows it, and starts installing |
| 2:45 | The network (Cilium) runs, so its machines are ready |
| 3:30 | The secrets driver and the collector |
| 5:00 | The gateway |
| 6:25 | Kyverno and its policies. Tenants' pods start after this |

These are of the first cluster that [the hub made by itself](clusters.md), so they come from one run, on machines without any image. The 4 to 5 minutes are of clusters made by KIND.

**Check it:** `make test CLUSTER=<name>`. The cluster's part takes 1 minute, the tenant's 5 to 6.

## 2. The hub is lost

Services keep answering. Deploys, new secret values and dashboards stop. `make drill-hub` rehearses all of this and says what was lost.

| | Step | Takes |
| --- | --- | --- |
| 1 | `make up-hub` | 6:34 and 8:05. Longer since Cluster API, see above |
| 2 | `make secrets-restore`, to list the backups, then with `FROM=<backup>`. **Before any cluster is registered** | 0:20 |
| 3 | `make register CLUSTER=<name>`, for each cluster, production first | 0:05 each |
| 4 | `make wait CLUSTER=<name>` | 0:15 each |

- **Lost:** nothing in two drills, and the example service missed 0 of 877 requests. OpenBao is backed up every hour, so up to an hour of new secret values can be lost. Telemetry's
  history on a laptop goes with the hub.
- **Existing buckets are found again** by name, not made again.
- **After a restart, Crossplane's AWS plugins take a while:** S3 did nothing for about 100 seconds once, and usually for 30. On an overloaded hub it is minutes. The log says nothing meanwhile.
- **A hub from before plugins had their own rights** keeps the old copies running, with their wide rights. Create the DeploymentRuntimeConfig `local-fast-poll` again
  (it is in the git history of `packages.yaml`), wait until every `provider-` pod is new, then delete it and the ClusterRoleBindings that start with `crossplane:provider:`. A new hub needs none of this.
- **Before a new version of Crossplane,** compare its chart's role with ours (`platform/hub/crossplane/core/rights.yaml`), and put the new version in both. A test fails until then.
- **A cluster made by the hub survives a restart of Docker,** also when its machines get other addresses: it is reached by name, and its control plane makes its certificate again. Tried with every address
  changed: it answered after 11 seconds. A cluster from before this has to be made again once. If only your own machine can't reach it, its port changed: `local/scripts/kubeconfig.sh <cluster>`.
- **If applications stay `OutOfSync` and `Missing`,** they gave up before Crossplane was ready. `make publish-platform` or a sync in Argo CD starts them again. This happened to the buckets once, and
  they now try for longer.
- **If the hub made clusters itself,** don't delete it: a new one would make them a second time. The commands refuse, until their backup [is built](clusters.md#losing-the-hub).

## 3. A cluster is lost

Its region's services answer from the other region, if they run in one.

1. `make reset CLUSTER=<name>`. The times are those of a new cluster, above.
2. Nothing to restore: services come from Git, secrets from the hub, and buckets were never on it.
3. `make test CLUSTER=<name>`.

## 4. A machine breaks

Only for clusters made by the hub. Nobody does anything: it was noticed, removed and replaced in **3:08**. If more than 40% of a cluster's machines break at once, the hub leaves them alone, because that is
rather the network. Look there first.

## 5. A new Kubernetes version

Not built yet, see [the plan](upgrades.md). What works is a cluster that [the hub made](clusters.md), on a laptop: change
its `kubernetes:` in the [inventory](../../platform/inventory/clusters.yaml), then `make publish-platform`. The hub replaces its machines one at a time. For a control plane and two other machines that took **8:22**, without anyone and
without a failed request. Kubernetes can't go back a version.

## 6. A tenant deploys

| What | Usually | 9 of 10 within | Slowest of 32 |
| --- | --- | --- | --- |
| From the commit in the GitOps repo to the cluster | 6 s | 11 s | 23 s |
| Taken back again after a revert | under 1 s | 4 s | 11 s |
| A change by hand put back | 2 s | 4 s | 45 s |

The new pods then need their own time to start. **If a commit doesn't arrive:** is there a [`LOCK`](locks.md)? Then look at the application in Argo CD.

A tenant that is removed right after a failed deploy can take 25 minutes to go, as Argo CD first finishes trying. That is known, and harmless.

## 7. The laptop restarts

The containers come back by themselves in about a minute, but may have other addresses. So run `make registry` and `make register` for each cluster. What was in the local stand-in for S3 is gone, OpenBao's backups
included. Buckets are made again, empty.

## Not measured yet
- Anything on a cloud, and a hub with Cluster API on a quiet machine.
- Losing the GitOps repo: its mirror isn't built.
- A cluster the hub made, deleted and made again.

## Where the times come from
`make drill-hub`, `make wait` and `make test` print them. The steps inside a hub or cluster are the times Kubernetes itself noted for each part. When one of these changes by more than half, change it here.
