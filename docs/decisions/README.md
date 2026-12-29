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

**To add one:** copy the headings of the newest, keep it to one screen, and add it here. A decision that is replaced stays, with
"Status: replaced by" and a link.
