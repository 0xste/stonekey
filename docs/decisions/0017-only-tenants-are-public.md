# 17. Only tenants' web addresses are on the internet

Status: accepted.

## Context
Hubs reach every cluster, and hold every tenant's secrets, logs and deploys. One hub also serves [several clouds](0016-a-hub-serves-every-cloud.md),
so its connections leave the cloud it runs in.

## Decision
Nothing of a hub is on the internet, and no cluster's control plane is. The only thing that can be is the public way in to tenants' own services,
on the workload clusters. Hubs, clusters and people connect over one private network, NetBird, with the hub in the middle: people get to the
hub's tools, and the hub gets to the clusters.

## Not chosen
- **Public pages behind GitHub sign-in:** one mistake in a tool, and anyone can try it.
- **Each cloud's private link:** works only inside that cloud.
- **Tailscale:** the service that coordinates it is closed.

## Consequences
- Everyone who opens Argo CD, Grafana or OpenBao needs the network's app, tenants' developers too.
- The network's own sign-in page is public, but it is NetBird's and not on a hub. NetBird could add a machine to our network, so being on it
  gives no rights: everything behind it still signs in.
- One exception until that network is there: an SSH port on the hub's machine, open to the owner's address only ([Hetzner](../platform/hetzner.md)).
- GitHub can't call a hub. The hub tells GitHub how a deploy went.
- The private network is an enterprise extra: designed, not built, and not planned for now. Until then, whoever runs a real hub has to bring
  their own.

Details: [Private network](../platform/private-network.md)
