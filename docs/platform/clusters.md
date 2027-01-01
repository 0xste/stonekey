# Spec: the hub makes the clusters

Status: **steps 1 and 2 are built.** A row that names a Kubernetes version (`kubernetes: 1.35.8`) is made by the hub. Locally that is `local-acceptance-1`. A script still registers it,
and KIND makes the others.

**This is about clusters that we run ourselves.** Managed ones are made by Crossplane, from the same row ([decision 25](../decisions/0025-the-provider-decides-how-clusters-are-made.md)).

## Goal
Your machine makes the hub. The hub makes every other cluster, repairs it and upgrades it, from its row in the
[inventory](../../platform/inventory/clusters.yaml). [Decision 19](../decisions/0019-cluster-api-makes-clusters.md) chose Cluster API for it. This spec puts it on the
local hub, with containers as machines. A real provider later changes what a machine is, not the steps.

## Proposal
1. **The row says more:** the exact Kubernetes version, and for each pool the smallest and largest number of machines, and their type. Local clusters keep today's
   three machines: control plane, platform and tenant.
2. **Publishing turns the row into Cluster API's objects,** in the GitOps repo. Argo CD on the hub applies them, and Cluster API makes the cluster.
3. **The hub registers the cluster by itself** once it answers: Argo CD's login, Crossplane's login, its key in OpenBao, and the addresses it needs. Today a
   script on the laptop does that. Then Cilium and the rest arrive as they do now.
4. **What `make up` does to a node afterwards moves into the row's objects:** the audit log, the registry and the memory setting.
5. **A changed version upgrades the cluster,** one machine at a time.

`make up CLUSTER=<name>` stays, for the first run and for tests: it makes sure there is a hub, publishes, and waits.

## Losing the hub
Cluster API keeps each cluster's root keys on the hub, and the list of its machines. **A new hub that has only Git would make a second cluster, not take back the first.**
So this has to be there from the start:
- Every hour, the hub writes Cluster API's objects and keys into OpenBao, before OpenBao's own backup. They are then encrypted and stored like every other secret.
- A new hub first restores OpenBao, then these objects, and only then lets Argo CD apply the clusters.
- The [hub drill](recovery-drills.md) checks that the clusters' machines are the same ones as before.

**Cluster API warns about this use.** `clusterctl move --to-directory` writes the objects, but it
[isn't made for backups](https://cluster-api.sigs.k8s.io/reference/clusterctl/commands/move): it expects that nothing changes meanwhile, and only moving to another hub is tested. So:
- It is skipped while any cluster is being made, repaired or upgraded, and the last good backup stays.
- Our drill has to pass before a real cluster depends on it, as the same page advises.
- If it fails, the cluster is made again from its row, and its services come back from Git. Files in buckets and values in OpenBao aren't on the cluster.

## Deleting a cluster
Removing its row deletes it. In production, and wherever else the row says `keep: true`, Argo CD refuses until that is taken away in a change of its own.

## Local only
To make containers, the local hub gets control of the machine's container runtime. Whoever controls the hub then controls everything that runs there. It stays in `local/`,
and the check that nothing local reaches a real cluster covers it.

## Order
Each step is a pull request of its own, and the old way works until the last one.
1. Cluster API on the hub, with nothing to do yet.
2. One new local cluster made from its row, still registered by the script. The cluster and tenant tests pass on it.
3. The hub registers it.
4. Backup and restore, and the drill for it.
5. Every local cluster is made this way, and the KIND file for them goes.

## How it went
On a laptop, on 30 December 2026. With 6 processors for everything the hub was overloaded most of the time. With 8 it wasn't.

| Tried | Result |
| --- | --- |
| Making it from its row | Its control plane in 0:48, everything healthy in 4:25, with 8 processors |
| The cluster test and the tenant test | The cluster test passes, on 1.35.8 and after the upgrade to 1.36.4. In the tenant test everything passes but the last check: a project stayed on the hub, because another cluster that had the same tenant was switched off. It went as soon as that one was back |
| The tenant's machine switched off | Noticed and replaced in 3:15, without anyone. It was the only one, so the example service was down for about 4 minutes |
| 1.35.8 to 1.36.4, by changing the row | **8:22, without anyone, and 0 of 522 requests failed** |
| Removing it | 0:56 |

**The first try at that upgrade went worse:** 16 minutes, with help, and 7 of 992 requests failed. Three things made the difference: two copies of the gateway, time and processor for Cluster
API, and a hub that isn't overloaded.

KIND's commands find such a cluster by its labels. Its address changes when the control plane is replaced: run `local/scripts/kubeconfig.sh <cluster>` again.

## To find out
- Whether the machines work with Podman too. Tried with Docker only.
- Whether an upgrade still goes well with several clusters, and with more than one machine for tenants.
- Whether the objects fit in one OpenBao value, or need several.

## Decided
- **Crossplane registers a new cluster.** It is on the hub already, and turns Cluster API's login into the other objects.
- **A broken machine is replaced without asking,** but never when more than 40% are broken at once, as that is rather a network problem.
- **The backup of the clusters' keys is in OpenBao,** so there is one backup to look after. The price: whoever can open it can also open every cluster.
- **Your machine makes the local hub.** A real one is made by Cluster API on a laptop too, and then manages itself ([decision 21](../decisions/0021-a-real-hub-manages-itself.md)).

## Done when
A row added to the inventory gives a working local cluster without another command, a machine switched off is replaced, a changed version upgrades it while the example service keeps
answering, and a hub that is lost and made again keeps the same clusters.
