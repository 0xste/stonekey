# Decisions

The ones that would be expensive to change, or that people ask about: what we chose, what we didn't, and what it costs. Smaller ones
are under "Decided" in each [design](../platform/README.md).

| | Decision |
| --- | --- |
| [1](0001-gitops-bootstrap.md) | Bootstrap only Argo CD; Argo CD manages the rest |
| [2](0002-two-hubs-no-standby.md) | Two hubs, and no standby |
| [3](0003-one-sign-in.md) | One sign-in, with access from `CODEOWNERS` |
| [4](0004-cilium-no-mesh.md) | Cilium for the network, and no service mesh |
| [5](0005-opentelemetry-and-grafana.md) | OpenTelemetry collects, Grafana stores and shows |
| [6](0006-dashboards-in-git.md) | Dashboards and alerts live in git, the vendors' unedited |
| [7](0007-kyverno-refuses.md) | Kyverno decides what may run, and refuses when it is down |
| [8](0008-tenant-is-a-repository.md) | A tenant is a GitHub repository |
| [9](0009-secrets-only-in-memory.md) | One OpenBao per hub, and secrets only in memory |
| [10](0010-production-without-platform-approval.md) | Tenants reach production without asking the platform |
| [11](0011-crossplane-creates-clusters.md) | Crossplane creates clusters, and git deletes them |
| [12](0012-one-repository.md) | Everything for the platform in one repository |
| [13](0013-only-images-we-built.md) | Only images our own workflow built |
| [14](0014-baseline-before-features.md) | One real cloud, recovery and upgrades before features |
| [15](0015-claims-own-their-data.md) | A claim owns its data, a cluster doesn't |
| [16](0016-a-hub-serves-every-cloud.md) | A hub serves every cloud, and can move to another |
| [17](0017-only-tenants-are-public.md) | Only tenants' web addresses are on the internet |
| [18](0018-you-set-it-up-yourself.md) | You copy this and set it up yourself |
| [19](0019-cluster-api-makes-clusters.md) | Cluster API makes clusters, Crossplane makes what tenants claim |
| [20](0020-a-hub-lives-with-its-provider.md) | A hub lives with the provider of its clusters, and for now there is one |
| [21](0021-a-real-hub-manages-itself.md) | A real hub is made from a laptop, then manages itself |
| [22](0022-how-hubs-grow.md) | How hubs grow: by provider, then production, then telemetry |
| [23](0023-no-claim-deletes-data.md) | No claim deletes data |
| [24](0024-a-repository-for-what-runs.md) | What runs on the clusters has a repository of its own |
| [25](0025-the-provider-decides-how-clusters-are-made.md) | The provider decides how its clusters are made |

**To add one:** copy the headings of the newest, keep it to one screen, and add it here. A decision that is replaced stays, with
"Status: replaced by" and a link.
