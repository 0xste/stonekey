# Spec: finish the GitOps bridge

Status: questions answered, not built yet.

## Goal
A real cluster joins the platform the way a local one does: register it with labels, and it gets
everything it should run.

## Today
Works locally: `register-cluster.sh` labels a cluster on the hub, and ApplicationSets install add-ons and
services by label ([decision 0001](../decisions/0001-gitops-bootstrap.md)). The hub's name and git address come from its row in the inventory, and the
file it starts from is in git like the rest. What is missing:
- Only KIND clusters can be registered, with a cluster-admin certificate.
- The platform's own files are only published to a local hub, and `publish-platform.sh` refuses any other: they still have the local
  test tokens, people and storage in them. Delivery commits the tenants' and nothing else.
- The committed output sits under `deploy/`, one folder deeper than locally, where nothing has been tried yet.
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
4. Crossplane on the hub creates clusters, from files in the GitOps repo: a `Cluster` API like the Bucket one,
   for the platform team only. It makes the GKE cluster and its node pools, then registers the cluster, which
   gets its add-ons and services with no further steps.
5. Only a hub is set up by hand, with one documented script. After that it is like the local one: install
   Argo CD, and the rest comes from git ([decision 0001](../decisions/0001-gitops-bootstrap.md)).

## Decided
- **GKE first.** EKS and RKE2 stay render-only until it works.
- **Crossplane creates cloud clusters,** not Cluster API or Terraform. It already runs on the hub and creates the
  buckets, so there is nothing new to operate. Cluster API's GKE support is also still
  [experimental](https://github.com/kubernetes-sigs/cluster-api-provider-gcp/blob/main/docs/book/src/managed/index.md).
- **Removing a cluster's file deletes the cluster.** That is a reviewed change by the platform team. Production
  clusters also have the provider's deletion protection on, so deleting one takes two changes: turn it off, then
  remove the file. Buckets are not part of a cluster and stay.
- **Two hubs in total:** one for production, one for everything else, so hub changes are tried away from production. Each
  serves every cloud: a pair per cloud is too much to look after. If a hub's cloud is down, services keep running and
  only changes wait. Each cluster names its hub in the inventory, and a hub takes nothing of the other's.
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
What Crossplane and the cloud provider cover, and what we have to add:

| Stage | GKE, EKS | RKE2 on bare metal |
| --- | --- | --- |
| Create, register | Crossplane | **Missing:** nothing here can build machines |
| Resize | Crossplane, with the provider's autoscaling | **Missing** |
| Repair a broken node | The provider | **Missing** |
| Upgrade Kubernetes | Provider does the work. **Ours:** control plane before nodes, one environment at a time, stop if unhealthy | **Missing** |
| Change a setting that can't be changed | Crossplane refuses. **Ours:** build a new cluster, move services, remove the old one | The same |
| Rebuild the hub | **Ours:** adopt the existing clusters, proven by a recovery drill | The same |
| Delete | Crossplane, when its file is removed from git | **Missing** |

**RKE2 later.** Its sites will be a mix, so we plan for the hardest case, bare metal. Until then those clusters are
built outside the platform and only register here. When the platform has to build them, Cluster API is the likely
tool: it manages machines, and has an [RKE2 provider](https://github.com/rancher/cluster-api-provider-rke2). That
gets its own spec. The platform's `Cluster` API stays the same in front of both.

The hub gets the right to create and delete clusters, so its access to the cloud project matters more.

## Order
1. Remove the local address, provider and folder depth from the bootstrap files and tenants' projects, publish the platform's files for any hub,
   and add the add-on labels. Tested locally.
2. The `Cluster` API, tested offline like the Bucket one.
3. A real GKE cluster, once there is a Google Cloud project to test in: a new, empty one with a budget alert.
   Tests there create and delete clusters on request, not on every PR.

## Done when
The local clusters use the same path with no local address in `platform/bootstrap/`, and an add-on can be
turned off for one cluster in the inventory. A GKE cluster created from a file in git runs the example service with
a real GCS bucket.
