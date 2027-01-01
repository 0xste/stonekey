# Spec: finish the GitOps bridge

Status: questions answered, not built yet.

## Goal
A real cluster joins the platform the way a local one does: register it with labels, and it gets
everything it should run.

## Today
Works locally: the hub registers and labels the clusters it makes ([how](clusters.md#registering-a-cluster)), `register-cluster.sh` does it for the others, and ApplicationSets install add-ons and
services by label ([decision 0001](../decisions/0001-gitops-bootstrap.md)). The hub's name and git address come from its row in the inventory, and the
file it starts from is in git like the rest. What is missing:
- Only local clusters can be registered.
- The platform's own files are only published to a local hub, and `publish-platform.sh` refuses any other: they still have the local
  test tokens, people and storage in them. Delivery commits the tenants' and nothing else.
- The committed output is in the [deploy repository](github-delivery.md#the-deploy-repository), laid out as locally. A real hub hasn't tried to read it.
- Two hubs side by side: each one's files are tested, but only one hub has ever run.
- OpenBao, Dex, the gateway and Crossplane's access to the cloud exist only as local versions: plain HTTP, and test sign-ins.

All of these can be built and tested on the local clusters.

What a real GKE cluster also needs:
- **HTTPS at the gateway, and external-dns,** or no service can be reached. The chart already expects both.
- **Its own Cilium settings,** node labels, a real image registry, and a rule that lets pods reach Google's sign-in address.
- **Telemetry in object storage.** Today it is lost when a pod moves.
- **A development cluster first.** The only GKE cluster in the inventory is production.
- **Standard, not Autopilot, and without Dataplane V2.** Our own [Cilium](network-isolation.md) has to be the network from the first minute:
  it can't be changed later. Try that on a cluster that doesn't matter first.
- **A Google project per environment,** so development can never use production's buckets ([why](claims-next.md)).
- **TLS to OpenBao, and proof of which cluster sends telemetry,** as both cross a real network.

## Proposal
1. The GitOps repo address and the provider folder come from the hub's setup and the cluster's labels.
2. A cluster leaves out an optional add-on with `without: [telemetry]` in the inventory, which becomes a label (`stonekey.xyz/without-<name>`).
   If the label is lost, the cluster keeps the add-on. What protects tenants can't be left out.
3. A documented registration contract: the labels, and an identity with only the rights Argo CD and
   Crossplane need. Whatever creates the cluster fulfils it.
4. Cluster API on the hub creates clusters, from their rows in the inventory, for the platform team only
   ([decision 19](../decisions/0019-cluster-api-makes-clusters.md)). Then the cluster is registered, and gets its add-ons and services with no
   further steps.
5. Only a hub is set up by hand, with one documented script. After that it is like the local one: install
   Argo CD, and the rest comes from git ([decision 0001](../decisions/0001-gitops-bootstrap.md)).

## Decided
- **Hetzner first.** GKE, EKS and RKE2 stay render-only until it works.
- **Cluster API creates every cluster,** managed or on plain machines. Crossplane makes what tenants claim. [Hetzner](hetzner.md) is first. Google waits, as its
  support is still [experimental](https://github.com/kubernetes-sigs/cluster-api-provider-gcp/blob/main/docs/book/src/managed/index.md).
- **Removing a cluster's file deletes the cluster.** That is a reviewed change by the platform team. Production
  clusters also have the provider's deletion protection on, so deleting one takes two changes: turn it off, then
  remove the file. Buckets are not part of a cluster and stay.
- **A hub per provider, and for now one hub in total** ([decision 20](../decisions/0020-a-hub-lives-with-its-provider.md)). Each cluster names its hub in the
  inventory. If a hub is down, services keep running, and changes wait.
- **A hub can be built again in another cloud.** Nothing it installs depends on where it runs, which a test checks. It
  still needs OpenBao's backup and unlock key from outside the lost cloud ([recovery](disaster-recovery.md)).

- **A cluster is described once, in its inventory row.** The rest is made from it. The row can choose the machine type and the fewest and most
  nodes; the platform sets everything else.
- **Three zones everywhere,** so every environment behaves like production.
- **The Kubernetes version is exact, and in git.** Production gets it a day after the rest. Google still forces an upgrade once a version is too
  old.
- **One network per environment,** with its own address ranges for each cluster and no public addresses on machines. Clusters can't reach each
  other through it unless a rule says so.
- **No public control plane.** The hub reaches it over a [private network](private-network.md).

## A cluster's whole life
What Cluster API covers, and what we have to add:

| Stage | Managed, such as EKS | On machines, such as Hetzner |
| --- | --- | --- |
| Create | Cluster API | Cluster API, Kubernetes included |
| Register, add-ons | **Ours** | **Ours** |
| Resize | Cluster API | Cluster API |
| Replace a broken machine | The provider | Cluster API |
| Upgrade Kubernetes | The provider, asked by Cluster API. **Ours:** one environment at a time, stop if unhealthy | Cluster API, one machine at a time. **Ours:** the same |
| Change a setting that can't be changed | **Ours:** build a new cluster, move services, remove the old one | The same |
| Rebuild the hub | **Ours:** hand the clusters over to the new one, proven by a [drill](recovery-drills.md) | The same |
| Delete | Cluster API, when its row is removed from git | The same |

None of it is tried here yet. Bare metal comes later, also with Cluster API.

The hub gets the right to create and delete clusters, so its access to the cloud project matters more.

## Order
1. Remove the local address, provider and folder depth from the bootstrap files and tenants' projects, publish the platform's files for any hub,
   and add the add-on labels. Tested locally.
2. Cluster API, tried on the laptop with throwaway clusters.
3. The first real cluster, at [Hetzner](hetzner.md). Tests there create and delete clusters on request, not on every PR.

## Done when
The local clusters use the same path with no local address in `platform/bootstrap/`, and an add-on can be
turned off for one cluster in the inventory. A cluster at Hetzner, created from its row in git, runs the
example service with a real bucket.
