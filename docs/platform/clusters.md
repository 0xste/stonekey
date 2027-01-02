# Spec: the hub makes the clusters

Status: **steps 1 to 3 are built.** A row that names a Kubernetes version (`kubernetes: 1.35.8`) is made and registered by the hub. Locally that is `local-acceptance-1`. KIND makes the others,
and a script registers them.

**This is about clusters that we run ourselves.** Managed ones are made by Crossplane, from the same row ([decision 25](../decisions/0025-the-provider-decides-how-clusters-are-made.md)).

## Goal
Your machine makes the hub. The hub makes every other cluster, repairs it and upgrades it, from its row in the
[inventory](../../platform/inventory/clusters.yaml). [Decision 19](../decisions/0019-cluster-api-makes-clusters.md) chose Cluster API for it. This spec puts it on the
local hub, with containers as machines. A real provider later changes what a machine is, not the steps.

## Proposal
1. **The row says more:** the exact Kubernetes version, and for each pool the smallest and largest number of machines, and their type. Local clusters keep today's
   three machines: control plane, platform and tenant.
2. **Publishing turns the row into Cluster API's objects,** in the GitOps repo. Argo CD on the hub applies them, and Cluster API makes the cluster.
3. **The hub registers the cluster by itself** once it answers: Argo CD's login, Crossplane's login, its key in OpenBao, and the addresses it needs. For the
   clusters KIND makes, a script on the laptop does that. Then Cilium and the rest arrive as they do now.
4. **What `make up` does to a node afterwards moves into the row's objects:** the audit log, the registry and the memory setting.
5. **A changed version upgrades the cluster,** one machine at a time.

`make up CLUSTER=<name>` stays, for the first run and for tests: it makes sure there is a hub, publishes, and waits.

## Registering a cluster
Step 3. Next to the cluster, its row now also gives a `RegisteredCluster` with the cluster's name: its address, the add-ons it leaves out, and the services on the hub it needs.
A Crossplane composition makes the rest. No new program or image.

| Made | Where | By |
| --- | --- | --- |
| A login for Argo CD and one for Crossplane: an account each, and a token | The cluster | Crossplane's Kubernetes plugin, signed in with Cluster API's own login |
| Argo CD's cluster Secret with its labels, and Crossplane's kubeconfig | The hub | Crossplane itself |
| The cluster's sign-in at OpenBao, by the address where the cluster publishes its keys | OpenBao | Crossplane's Vault plugin |
| Services that lead to the hub: OpenBao, Dex, telemetry and both kinds of storage | The cluster | Crossplane's Kubernetes plugin |

**What differs per provider** comes with the cluster's own template: its address, and the `ProviderConfig` that Crossplane signs in with the first time. The composition is the same for all.

**What each login may do on the cluster:**
- **Argo CD stays administrator,** as it installs everything there, rights included.
- **Crossplane loses that.** What tenants claim can only make ConfigMaps and `SecretProviderClass`es.
- **Cluster API's login** is used for the registration only. Its `ProviderConfig` is in the namespace `clusters`, so no claim can name it.

**What is added on the hub:**

| Who | May | Limited by |
| --- | --- | --- |
| Crossplane | Write Secrets in `argocd`. It could list them already | A policy: only cluster Secrets, and only with a token in them. Argo CD runs any program that such a Secret names |
| Crossplane | In `clusters`: read the two logins | By name, for each cluster |
| Crossplane | List and watch `EndpointSlice`s and the Kubernetes plugin's `ClusterProviderConfig`s | Reading only |
| Crossplane, and its Vault plugin | Make a sign-in (`AuthBackend`) in OpenBao | |
| Its Kubernetes plugin | In `clusters`: read Cluster API's kubeconfig, and write the two logins | By name, for each cluster. Making a Secret can't be limited by name |
| OpenBao | Connect to the clusters' control planes | Port 7443, private addresses |

**On the cluster, anyone who reaches its control plane may read its public keys.** That is what they are for, and OpenBao has no login there.

**The tokens don't expire yet.** That is better than today's certificates, which nobody can take back: deleting the account ends its token. Short-lived ones need something that renews them,
and nothing installed does. So this is for local clusters only: **the first real cluster has to have short-lived ones.**

**Removing the row** removes all of it on the hub. On the cluster nothing is cleaned up, as it goes too. Buckets and values in OpenBao stay, as they belong to no cluster.
Crossplane's kubeconfig goes last, once no claim needs the cluster any more.

**If a login can't be read for a moment,** the registration fails and everything stays as it is. Without that, Argo CD's Secret would go, and with it every application of the cluster.

**If OpenBao can't reach the cluster at the moment its sign-in is made,** half of it stays behind and the registration doesn't get ready. Then: `bao auth disable <cluster>`. Crossplane makes it again.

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

**Registering,** tried on 1 January 2027 with a small second cluster, on a hub that was overloaded the whole time:

| Tried | Result |
| --- | --- |
| Registering it | 0:33 after Cluster API had its kubeconfig. Argo CD had its login after 0:05 |
| A pod there signing in at OpenBao | Works, and still does after the cluster got a new signing key, without a command |
| A claim for it | Its object arrived on the cluster with Crossplane's small login |
| Taking over `local-acceptance-1`, which the script had registered, on 2 January | 17 seconds once the hub had the new kind, and 0 of 420 requests failed. Its sign-in at OpenBao kept the old fixed key too, and had to be made again by hand: `bao auth disable <cluster>`, then delete its `AuthBackend` |
| Removing its row | Everything of it went, but after half an hour: Cluster API's parts kept restarting on the overloaded hub, so for 24 minutes Argo CD couldn't sync, and two of its machines were stopped by hand to help. Once it could, 5 minutes. The other cluster and its services weren't touched |

KIND's commands find such a cluster by its labels. Its address changes when the control plane is replaced: run `local/scripts/kubeconfig.sh <cluster>` again.

## To find out
- Whether a cluster made again under the name of one just removed gets everything. Argo CD once remembered what ran there, so `make down` restarts a part of it. Removing only the row doesn't.
- How long registering takes on a hub that isn't overloaded.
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
