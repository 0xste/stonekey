# Spec: policies with Kyverno

Status: **step 1 built**, report-only. Kyverno is on every workload cluster and reports; it refuses nothing yet.

| Step | State |
| --- | --- |
| Kyverno and the first policies, report-only | built |
| The renderer checks the same policies | not built |
| Blocking | not built |
| Exceptions with an end date | not built |
| Signature checks | not built, needs signed images |

## Goal
A cluster refuses what the platform doesn't allow, even if it got past the renderer.

## Today
The renderer validates its output, Argo CD projects limit each tenant to its namespace, and tenant
namespaces enforce the `restricted` Pod Security level. Kyverno reports where images come from, but refuses
nothing, and nothing checks who built an image.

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

## Step 1, as built
- **Kyverno** 1.20.0, from `platform/hub/addons/kyverno.yaml`. Only the parts that check and report are on.
- **Policies** in `platform/workload/policies/`, for namespaces with the `stonekey.xyz/tenant` label only.
- **Reports:** `kubectl --context <cluster> -n <namespace> get policyreports`.
- **Tests:** `make test-policies` offline, and one bad object per policy in `make test`.

| Policy | Reports |
| --- | --- |
| `image-registry` | an image from any registry but the platform's |
| `image-digest` | an image without a digest |
| `platform-owned` | a tenant's deploy that creates or changes a quota, limit range, network policy, role, role binding, or a ConfigMap labelled `stonekey.xyz/managed-by` |

**If Kyverno is down,** the rule under Decided already applies, even in report-only mode. In tenant namespaces it
also stops new or changed Deployments, ConfigMaps and the platform-owned kinds above until Kyverno is back.

Known limits, to settle before blocking:
- **The example service breaks both image policies.** Locally it runs a Docker Hub image by tag.
- **`platform-owned` only sees changes made through Argo CD,** which is a tenant's only way in. On local clusters
  Argo CD and Crossplane share one admin identity, so the user can't tell them apart.
- **A report can fade.** If a change also strips the platform's label, the report says `fail` until the next
  background scan. The event stays longer. Blocking refuses the change itself.
- **The registries are placeholders,** repeated from the chart and target overlays.
- **One replica.** Real clusters need three.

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
