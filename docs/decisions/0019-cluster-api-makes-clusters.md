# 19. Cluster API makes clusters, Crossplane makes what tenants claim

Status: replaced for managed clusters by [decision 25](0025-the-provider-decides-how-clusters-are-made.md). The rest stands. Replaces the choice of tool in [decision 11](0011-crossplane-creates-clusters.md).

## Context
The first real cluster is three plain machines at Hetzner, so something has to turn machines into a cluster, repair it and upgrade it. The hub should
do that for managed clusters too, the same way.

## Decision
Cluster API on the hub makes every cluster, from its row in the inventory. Crossplane stays for claims, such as buckets. Git still decides: removing
a cluster's row deletes it, and in production deletion has to be allowed first, in a change of its own.

On plain machines it installs standard Kubernetes, with kubeadm.

## Not chosen
- **Crossplane for clusters:** for Hetzner it has only small hobby projects, and they stop at the machines.
- **k3s, RKE2 or Talos on the machines:** the k3s part of Cluster API calls itself early stage, RKE2's has no example for Hetzner, and the makers of Talos
  [stopped developing theirs](https://github.com/siderolabs/cluster-api-control-plane-provider-talos). kubeadm is part of Cluster API itself, the Hetzner
  examples use it, and so do our local clusters.
- **Terraform, or a tool run by hand:** nothing repairs the cluster afterwards.

## Consequences
- One more thing runs on the hub, and has to be kept up to date.
- Google's managed clusters are still experimental in it. They wait until that changes, or somebody needs one.
- kubeadm takes more memory than k3s, and needs a machine image of our own, with Kubernetes on it, for each version.
- [Tried once](../platform/hetzner.md) on a laptop, where it worked. Not built into the hub.

Details: [Hetzner](../platform/hetzner.md)
