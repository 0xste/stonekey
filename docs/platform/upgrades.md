# Spec: platform upgrades

Status: **agreed.** The first version was agreed. This one adds the whole fleet, in order and by itself. Nothing is built yet. Alerts are
[their own design](alerts.md), and built. What can break, and how to be ahead of it: [the guides](upgrades/README.md).

## Goal
**Upgrades do themselves.** People write rules and look at what was stopped. They don't approve, start or watch an upgrade.

A new version reaches every cluster by itself, the least important ones first. A bad one stops early, and tenants notice nothing. This is for Kubernetes and for everything the
platform runs on it.

## Today
`platform/` is one folder for all clusters, so a new Envoy Gateway version reaches every cluster on a hub at the same time. Every test
starts from an empty cluster, so no upgrade is ever tested.

## The order

| | Goes | Moves on when |
| --- | --- | --- |
| 1 | **A throwaway hub,** made from `main` and then upgraded | It is healthy, and makes a cluster |
| 2 | **The hub** | Healthy, and every cluster it looks after still is |
| 3 | **Development** clusters, one by one | Its checks pass |
| 4 | **Acceptance** clusters, one by one | A day without problems |
| 5 | **Production** clusters, one by one, never two regions at once | Its checks pass, and an hour without problems |

**The hub first,** because Cluster API and Argo CD there have to know a Kubernetes version before a cluster can have it. But one hub looks after production too, so for the hub there is
no lower environment. The throwaway one takes that place. Services keep running when the hub is gone: in our drills they missed no request.

## Inside one cluster

| | Goes | How |
| --- | --- | --- |
| 1 | Control plane | One machine at a time |
| 2 | The platform's machines | Zone by zone |
| 3 | The tenants' machines | Zone by zone |

Then the cluster's checks run, with the example service being called all the time. In a zone there are two ways, set per group of machines:
- **`node`:** one machine at a time. A new one joins before the old one is emptied. The default in production.
- **`zone`:** all of a zone's machines together. Faster, and only for services that run in more than one zone. The default elsewhere.

**Cluster API does this part.** With a cluster described as a [ClusterClass](https://cluster-api.sigs.k8s.io/user/guide/configuration/cluster-class/), it [upgrades](https://cluster-api.sigs.k8s.io/user/guide/lifecycle/upgrades) the control plane before
the rest, never skips a minor version of it, and does one group of machines at a time unless told otherwise. We make one group per zone. Clusters made from their row
[start in this form](clusters.md), so this needs no change later.

## What moves it along
**One command that takes one step.** `make rollout` looks at Git and at the clusters. If the last step is healthy for long enough, it writes the next one into the GitOps repo, and otherwise does
nothing. It keeps no notes of its own, so it can stop at any time and be run by anything: by hand while we build it, then on a schedule.

- **It stops by itself** when a cluster isn't healthy, a check fails, or the example service misses requests. Nothing further on is touched.
- **A [`LOCK`](locks.md) holds a cluster back,** as it does for services.
- **One part at a time:** Kubernetes, Cilium, Argo CD, Crossplane, OpenBao, Kyverno, the gateway. The network goes last and most careful, as everything depends on it.
  **Whatever the next Kubernetes needs goes before it,** the network too. Cilium 1.20, for one, is tested up to 1.36 only, so it moves before 1.37.
- **Before Kubernetes moves,** it looks for APIs in use that the new version no longer has, and doesn't start if there are any. Whoever uses one gets an alert as soon as
  the next version is known to drop it, and then has 7 days. After that the platform team decides.

Each cluster gets its own version of each part, instead of one folder for all.

### What starts it
1. **A bot notices a new version** and proposes it in Git. The tests upgrade a throwaway cluster with it. If they pass, it is merged. A security fix is looked for every day, the rest once a month.
2. **A small job on the hub runs `make rollout` every ten minutes.** It may write to the GitOps repo, and there only change versions. If the hub is being upgraded itself, the job is gone for a moment and
   carries on afterwards, as it keeps no notes.

## Tenants stay up

| | What | Today |
| --- | --- | --- |
| Enough copies | Two at least, and only one may leave at a time | In the chart |
| On different machines and in different zones | **Different machines is a rule in production,** in the chart's defaults and refused by Kyverno otherwise. Different zones stays a wish, or losing a zone would stop new copies. Now both are wishes, so after an upgrade all copies can sit on the machine that was replaced first | Change |
| A new machine before an old one goes | Cluster API adds one first, and empties the old one politely | Tried: the example missed 7 of 992 requests, because of the gateway |
| What everybody shares has two copies too | The gateway, DNS, the policies' check | The gateway is being changed, the others are to be checked |
| **Real services are watched, not only the example** | Failed and slow requests of every service, before and after each step | New |
| Another region takes over | Never two regions at once | Decided |

**When it stops:** the example misses a request, or more than one service gets worse than before the step. One service alone doesn't stop it, or a tenant with a broken service would hold up everybody's security
fixes. Its owners get an alert. A service that has [used up its day's allowance](alerts.md) makes production wait until the next day, for three days at most.

**What we can't promise:** a service with one copy is down while it moves, and one that can't stop cleanly loses requests.

## A new chart for every service
Tenants give us settings and claims, never Kubernetes objects. So when Kubernetes takes an API away, we fix the chart, and no tenant has to do anything.

This is for fixes, `0.2.x`. A version a team can notice, such as `0.3`, is [the team's own step](../../charts/README.md#a-new-version).

1. **Every service is rendered again** with the new chart, from **the commit it was last delivered from** (it is in its `RENDER_INFO`). So nothing its team hasn't delivered yet goes along. Reading their repository is enough.
2. **The old and the new output are compared,** for every service, before anything is delivered. What Kubernetes refuses to change on something that exists, such as a Deployment's selector, stops the chart. We
   [made that mistake](upgrades/parts.md) once. **Built** for the selector: the renderer refuses it, for every delivery.
3. **It goes the same way as every part:** development, acceptance, then production one region at a time. A [`LOCK`](locks.md) holds a service back, and it stops when services get worse.

**A setting we rename keeps its old name working** until nobody uses it. Services may restart, as with any delivery. That is what two copies on different machines are for.

## Going back
- **Most platform parts** go back by reverting the commit.
- **OpenBao, Cluster API and Crossplane can't be counted on to go back** ([what can](upgrades/README.md#what-can-go-back)). Each gets a fresh backup before its step. If the step fails, it stops and calls a person.
- **Kubernetes can't be counted on to go back** a minor version. A cluster that is broken by it is made again from its row, and its region's traffic goes to the other one meanwhile.
  That is why the steps before production matter, and why two regions never go at once.

## Tested and timed
One command installs the version on `main`, upgrades one part to the new one while the example service is called without a pause, and prints how long it took and how many requests
failed. A test machine that is switched off half way has to stop the upgrade, not break it.

## Precedent
[GKE's rollout sequencing](https://docs.cloud.google.com/kubernetes-engine/docs/concepts/rollout-sequencing-custom-stages/about-rollout-sequencing) upgrades groups of clusters in order, with a waiting time
between them. It only covers GKE. [Argo CD's progressive syncs](https://argo-cd.readthedocs.io/en/stable/operator-manual/applicationset/Progressive-Syncs/) do it per application, but only look at
health, know no waiting time, and don't cover the machines.

## Decided
- **Nobody approves an upgrade, in production either.** That goes for fixes, new minor versions and the network. The steps before production and the checks take the place of an approval. This replaces the
  pull request for production in the first version.
- **New versions propose themselves:** a bot raises the version in Git, and it is merged once the tests pass, as Dependabot's changes are.
- **A person is asked only when something stopped,** and then gets one message with what, where and why.
- **The Helm chart is one of the parts, for fixes.** The platform renders every service again with the fixed chart, and its team does nothing ([how](#a-new-chart-for-every-service)). This replaces the first version, where a service
  only got a new chart with its team's next delivery.
- **A day outside production,** then production.
- **Problems are written to a log at first,** like every other [alert](alerts.md).
- **It comes after recovery drills,** and is done on the local clusters first ([order](roadmap.md)).
- **An hour between production clusters.**
- **Production starts on working days, in working hours,** by itself, when people are there if it stops. The rest at any time.
- **A step that fails is undone,** and says so. Not Kubernetes, OpenBao, Cluster API and Crossplane: those stop and call a person, with a backup from just before.
- **A service that is unhealthy and holds up a machine** is moved anyway after 15 minutes. **That raises an alarm,** for its owners and for the platform team.
- **A part goes before Kubernetes** when the next version needs it. That goes for every part.
- **A tenant who still uses a removed API has 7 days** from the alert. Then the platform team decides. That is only about what the chart can't fix: their own code that calls Kubernetes, and settings we take away.
- **Copies on different machines is forced in production,** by the chart and by Kyverno. Scheduled and one-off [jobs](jobs.md) are left out: they run once, in one place. So are local clusters, which have one machine for tenants.
- **Amazon lets Kubernetes [go back one minor version](https://docs.aws.amazon.com/eks/latest/userguide/rollback-cluster.html) for 7 days.** That is an emergency exit which a person chooses, never automatic.
  To find out first: whether Cluster API can do it, or tries to upgrade again.

## Order
1. Clusters as a ClusterClass, with a group of machines per zone.
2. The timed test for one part, Kubernetes first.
3. A version per cluster, and `make rollout` outside production.
4. Production, and the throwaway hub.
5. A new chart for every service. The comparison comes first.

## Done when
A changed version goes from the hub to the last production cluster without anybody doing anything it doesn't ask for, a broken one stops in development, the example service misses no
request, and every part above has a measured time in [status](status.md).
