# 4. Cilium for the network, and no service mesh

Status: accepted.

## Context
Tenants must be kept apart, reach only listed addresses, and have their traffic encrypted between nodes.

## Decision
Our own Cilium on every workload cluster. No separate service mesh: we wait for Cilium's own encryption between services.

## Not chosen
- **Istio or Linkerd now:** one more large system to run, for little we don't have.
- **Each cloud's own network:** rules and maps would differ per provider.

## Consequences
- Nothing else starts on a new cluster until Cilium is up, so it always comes first.
- We own its upgrades, and a bad one can take a cluster's network down.
- It rules out GKE Autopilot and Dataplane V2, and EKS Auto Mode. A cluster's network can't be changed later.
- If encryption between services is needed sooner, Istio's ambient mode is the fallback.

Details: [Network isolation](../platform/network-isolation.md)
