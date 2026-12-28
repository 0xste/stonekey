# Spec: finish the GitOps bridge

Status: questions answered, not built yet.

## Goal
A real cluster joins the platform the way a local one does: register it with labels, and it gets
everything it should run.

## Today
Works locally: `register-cluster.sh` labels a cluster on the hub, and ApplicationSets install add-ons and
services by label ([decision 0001](../decisions/0001-gitops-bootstrap.md)). What is missing:
- Only KIND clusters can be registered, with a cluster-admin certificate.
- `root-apps.yaml` has the local git server's address and `clusters/kind/` written into it.
- Every workload cluster gets every add-on. There is no way to leave one out.

## Proposal
1. The GitOps repo address and the provider folder come from the hub's setup and the cluster's labels.
2. One label per optional add-on (`stonekey.xyz/addon-<name>: "true"`), taken from the inventory.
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
- **Two hubs:** one for production, one for everything else, so hub changes are tried away from production.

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
1. Remove the local address from the bootstrap files, and add the add-on labels. Tested locally.
2. The `Cluster` API, tested offline like the Bucket one.
3. A real GKE cluster, once there is a Google Cloud project to test in: a new, empty one with a budget alert.
   Tests there create and delete clusters on request, not on every PR.

## Done when
The local clusters use the same path with no local address in `platform/bootstrap/`, and an add-on can be
turned off for one cluster in the inventory. A GKE cluster created from a file in git runs the example service with
a real GCS bucket.
