# 22. How hubs grow: by provider, then production, then telemetry

Status: accepted.

## Context
One hub does everything today: it makes and manages clusters (Cluster API, Argo CD, Crossplane, OpenBao), and it keeps everybody's telemetry. The two grow
differently. Managing grows with the number of clusters, slowly. Telemetry grows with tenants' traffic, quickly and in bursts. If they share a hub, a burst can hold up repairs, tenants sign
in next to what controls every cluster, and a broken hub takes its own dashboards with it.

## Decision
A hub is split only when there is a reason to, in this order:
1. **Now: one hub, better separated inside.** Managing clusters goes first when processor time or memory is short. On a real hub, telemetry gets machines of its own.
2. **Each provider has its own hub,** as [decided](0020-a-hub-lives-with-its-provider.md), from its first cluster there. AWS is the first, with one hub.
3. **Production gets a hub of its own,** at each provider where tenants run in production. Hub upgrades are then tried on the other one first.
4. **Telemetry gets a cluster of its own,** made by the hub from an inventory row, when it uses about half of its hub, or the first time a broken hub leaves us blind.
5. **More hubs by region or number of clusters,** much later. Argo CD can be spread over several copies first.

**Argo CD, Crossplane, Cluster API and OpenBao stay together.** Apart, they would need connections and logins between them, and a recovery would still need all four.

## Consequences
- **The number of hubs multiplies:** three providers with production apart are six, and with telemetry apart twelve clusters before any tenant has one. So each split waits for its reason.
- **Telemetry stays at its provider.** A tenant that runs at two providers has two Grafanas, and two addresses for its agents, until something shows both.
- **The first production hub depends on nothing else.** What is the same everywhere comes from git: the inventory, the policies and the versions.
- **Something outside has to say when a hub is down,** as its own alerts go with it. That is worth having before any split.
