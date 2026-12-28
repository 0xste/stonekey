# Spec: policies with Kyverno

Status: questions answered, not built yet.

## Goal
A cluster refuses what the platform doesn't allow, even if it got past the renderer.

## Today
The renderer validates its output, Argo CD projects limit each tenant to its namespace, and tenant
namespaces enforce the `restricted` Pod Security level. Nothing on the cluster checks where an image comes
from or who built it.

## Proposal
- Kyverno on every workload cluster, on the platform nodes, as an add-on like Envoy Gateway.
- The policies live in one folder. The renderer checks its output against the same files with the Kyverno
  CLI, so a team sees the failure in its pull request instead of on the cluster.
- Start in report-only mode, fix what shows up, then block.
- Only the current policy kinds (`ValidatingPolicy`, `ImageValidatingPolicy`). Kyverno 1.20 no longer runs
  the older `ClusterPolicy` ([migration guide](https://kyverno.io/docs/guides/migration-to-cel/)).

First policies: images only from the platform registry; images pinned by digest; no change to
platform-owned objects in tenant namespaces. Signature checks follow once builds are signed, which needs
a public repository or a paid plan.

## Decided
- **If Kyverno is down,** new pods are refused in tenant namespaces and allowed in platform ones, so the
  cluster can repair itself. Running pods are not affected.
- **Exceptions** are rare and need strong reasoning. Each is a file in this repo, approved by the platform
  team, for one service and one policy. It says why the service can't comply, what the risk is, and when it
  ends. After that date the policy applies again.
- **Policies only refuse,** for now. They don't change objects, which would then no longer match git.
- **Kyverno is the default** for policies, over the basic ones built into Kubernetes: it can check image
  signatures, and the renderer can run the same policies.

## Done when
The cluster test applies one bad object per policy and each is refused, the example service still deploys,
and the renderer refuses the same objects. With Kyverno stopped, a tenant pod is refused and a platform pod
starts. An exception past its end date no longer works.
