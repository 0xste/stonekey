# 21. A real hub is made from a laptop, then manages itself

Status: accepted, for a hub on plain machines. A managed one is made by Crossplane, and nothing has to be moved ([decision 25](0025-the-provider-decides-how-clusters-are-made.md)).

## Context
Cluster API on the hub makes every other cluster ([decision 19](0019-cluster-api-makes-clusters.md)). Something has to make the hub first.

## Decision
For a real hub, the way Cluster API describes as *bootstrap and pivot*:
1. A small throwaway cluster on a laptop, with Cluster API on it, makes the hub.
2. Cluster API is installed on the hub, and `clusterctl move` hands everything over to it.
3. The throwaway cluster is deleted. From then on the hub replaces its own machines and upgrades itself.

The local hub is one container, so `make up-hub` makes it directly.

## Precedent
- [Cluster API: Bootstrap & Pivot](https://cluster-api.sigs.k8s.io/reference/clusterctl/commands/move#bootstrap--pivot) has these steps. It is the use `clusterctl move` was made
  for, and the only one the project's own tests cover.
- [Hetzner's provider](https://github.com/syself/cluster-api-provider-hetzner/blob/main/docs/caph/01-getting-started/02-quickstart/02-management-cluster-setup.md) calls a temporary
  local cluster that makes the real one "a common practice".

## Not chosen
- **Making the hub by hand, and again for each upgrade:** fine on a laptop. A real hub makes all other clusters, so an upgrade shouldn't take it away.
- **A cloud's managed Kubernetes for the hub:** also common, and the cloud then looks after it.

## Consequences
- A hub that is lost completely can't make itself again. It takes the laptop steps once more, and then the backups ([clusters](../platform/clusters.md#losing-the-hub)).
- A hub that repairs itself needs three control plane machines.
- Not built, and not tried.
