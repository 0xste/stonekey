# 20. A hub lives with the provider of its clusters, and for now there is one

Status: accepted. Replaces "each serving clusters on any cloud" in [decision 16](0016-a-hub-serves-every-cloud.md).

## Context
A cluster can't start a service with secrets without its hub, and the hub needs the cluster's control plane, which is
[not on the internet](0017-only-tenants-are-public.md). Between two providers, each of those would have to cross it.

## Decision
A hub runs at the same provider as the clusters it looks after, and they talk over that provider's private network. A second provider gets its own hub.
We are not at that scale: now it is one hub and one cluster, both at Hetzner.

## Not chosen
- **One hub for every cloud:** fewer hubs, but every cluster's secrets would depend on a connection between clouds.
- **The hub on a laptop, for real services:** they can't restart while it is closed. It stays the way to try things.

## Consequences
- More hubs to run once there are more providers. They are all made from the same files, so what grows is the number, not the kinds.
- With one hub, a change to the hub itself is tried on the laptop first, not on another hub. Two hubs, production and the rest, come back when a
  mistake there would cost more ([decision 2](0002-two-hubs-no-standby.md)).
- A cluster can still be somewhere else than its hub, if something connects them privately. Nothing does yet.
- A hub can still be built again at another provider: nothing it installs depends on where it runs.

Details: [Hetzner](../platform/hetzner.md)
