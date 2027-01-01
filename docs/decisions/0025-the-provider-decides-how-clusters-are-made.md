# 25. The provider decides how its clusters are made

Status: accepted. Replaces the choice of tool in [decision 19](0019-cluster-api-makes-clusters.md) for managed clusters, and the steps of [decision 21](0021-a-real-hub-manages-itself.md)
for a managed hub.

## Context
One layer of the platform has one job: provide a Kubernetes cluster for each row in the inventory. Decision 19 wanted one tool for all of them. But a cloud that runs Kubernetes
already does what Cluster API is good at: it runs the control plane, repairs machines and replaces them in order.

## Decision
The layer stays the same for everybody. How a cluster is made belongs to the provider:
- **Managed Kubernetes** (EKS, GKE) is a cloud resource like a bucket, so **Crossplane** makes it.
- **Kubernetes that we run ourselves** (local, plain machines) is made by **Cluster API**.

Each provider has one way, never both. Whichever it is, these are the same: the row, the order of an upgrade, the checks, how a cluster joins, and that git decides.

## Not chosen
- **Cluster API for all:** on managed clusters it only passes our settings on, and fewer of them. Its support for GKE is experimental, and how it compares
  versions on EKS and GKE is [a known fault](https://github.com/kubernetes-sigs/cluster-api/issues/14086) without a settled fix.
- **Crossplane for all:** it can't turn machines into a cluster.

## Consequences
- A hub whose clusters are all managed doesn't run Cluster API.
- A managed hub is made by Crossplane from a throwaway cluster, and then finds itself by name. Nothing has to be moved over.
- Making clusters gets an identity of its own, which no claim can use. On AWS the same plugin also links pods to roles, so a break-in there reaches both.
- The laptop doesn't try what makes managed clusters. That needs a cluster in the cloud.
- Crossplane's sign-in [can end during a long operation](https://github.com/crossplane-contrib/provider-upjet-aws/issues/2292), and it then says "ready" too early. So a cluster is
  only ready when our own check says so.
- Nothing of this was tried with a managed cluster yet.

Details: [What changes before any real provider](../platform/new-provider.md)
