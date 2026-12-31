# Stonekey

Stonekey is a platform pattern for running services declaratively across clusters, regions and
infrastructure targets. Teams declare intent in their own repository: a small values file for the
workload, claims for the infrastructure it needs, and which environments and regions it runs in.
The platform renders that intent with hardened defaults, delivers it through GitOps, and
reconciles external resources.

Its parts:

- **Workload chart:** one hardened Helm chart for every service, with platform overlays for the `eks`, `gke` and `rke2` targets.
- **Claims:** namespaced Crossplane resources (buckets and secrets) that the platform provides on whichever cloud the cluster is in.
- **Placement:** environments and logical regions are the only selectors a team uses; global by default.
- **Renderer and GitOps:** a renderer writes plain manifests to a bot-only GitOps repo; Argo CD on a management hub syncs them to every workload cluster.
- **Local platform:** the whole stack on KIND as a test harness, with AWS Emulator, Garage and a local geo edge.

## Read next

For service teams:

- [Tenant guide](tenant/README.md): the service repo, values, rendering and the local harness.
- [Claims](tenant/claims.md) and [regions and hostnames](tenant/placement.md).
- [Workload chart values reference](../charts/workload/README.md)

For the platform:

- [Architecture overview](platform/README.md): the process end to end.
- [Architecture rules](architecture.md): what must stay true, and what to touch to add something.
- [Decisions](decisions/README.md): what we chose, what we didn't, and why.
- [Spec](platform/spec.md): the capabilities and their requirements.
- [Geo placement and routing](platform/geo.md)
- [Local platform](platform/local.md), [in-cluster platform](platform/in-cluster.md), [outages and recovery](platform/disaster-recovery.md)
- [Contributing](CONTRIBUTING.md)
