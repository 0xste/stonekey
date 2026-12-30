# Upgrade guides: what can break, and how to be ahead of it

[The spec](../upgrades.md) says how a new version travels. These pages say what can go wrong on the way.

- **This page:** the five questions for every part, and [the checks we build next](#the-checks-to-build-in-order).
- **[Part by part](parts.md):** Kubernetes, Cilium, OpenBao and the rest, each with real breaking changes.
- **[Scenarios](scenarios.md):** what to do, step by step, when one of them happens.

Status: **a guide. Nothing here runs by itself yet.** The examples come from each project's own pages, read on 30 December 2026. We have tried only what is marked **tried**.

## The five questions
Every upgrade of every part answers these, before it starts.

| | Question | The usual answer |
| --- | --- | --- |
| 1 | **What can break?** | An API or setting is removed, a default changes, stored objects become unreadable, or two parts no longer fit together |
| 2 | **How do we see it before?** | A check in the pull request that changes the version. If that can't see it, a question to the running cluster |
| 3 | **How is it fixed ahead?** | **Add, move, remove.** Add the new form next to the old one, move everything to it, and only then remove the old one. Three changes, never one |
| 4 | **What if it breaks anyway?** | The rollout stops at the first cluster. Production is untouched, as it goes last |
| 5 | **Can it go back?** | Look it up in the table below before starting, not after |

**The fix comes before the upgrade, as its own change.** It is delivered and watched on the old version, where going back is easy. Then the upgrade itself changes nothing but a version.

## What can go back

| Part | Back? |
| --- | --- |
| Envoy Gateway, Kyverno, collectors | Yes, by reverting the commit. Look at the new CRDs first: [a dropped version](scenarios.md#b-a-stored-version-is-dropped) works both ways |
| Argo CD, cert-manager | We found no page that promises it. Plan on a revert, and test it on the throwaway cluster |
| Cilium | Yes, [one minor version](https://docs.cilium.io/en/v1.20/operations/upgrade/), if nothing new was switched on meanwhile |
| Crossplane and its providers | Not safely: a new version [rewrites its stored objects](https://github.com/crossplane/crossplane/releases/tag/v2.5.0), and an old one may not read them. Fix it forward |
| Cluster API | **No.** ["Does not support version downgrades"](https://cluster-api.sigs.k8s.io/reference/versions.html) |
| OpenBao | **No.** [The old version may not read the data](https://openbao.org/docs/guides/upgrade/). Only by restoring the backup from before |
| Grafana, Loki, Tempo, Mimir | Assume not. Grafana says to [back up first](https://grafana.com/docs/grafana/latest/upgrade-guide/upgrade-v13.0/). The others may write a newer format. We keep telemetry for a day, so a fresh start costs little |
| Kubernetes, made by us | **No.** Nothing we read promises it. [Make the cluster again](scenarios.md#f-kubernetes-cant-go-back) |
| Kubernetes on EKS | [For 7 days, one minor version](https://docs.aws.amazon.com/eks/latest/userguide/rollback-cluster.html). Machines and add-ons go back separately |
| Kubernetes on GKE | Only [between the two steps](https://docs.cloud.google.com/kubernetes-engine/docs/how-to/upgrading-a-cluster) of an upgrade that was started as a two-step one |

## Which parts fit together
All of ours fit Kubernetes 1.36, the next one. **Cilium is what holds back 1.37.**

| Part, at our version | Kubernetes it is tested with |
| --- | --- |
| Cilium 1.20 | [1.33 to 1.36](https://github.com/cilium/cilium/blob/v1.20.6/Documentation/network/kubernetes/compatibility.rst) |
| Argo CD 3.6 | [1.34 to 1.37](https://argo-cd.readthedocs.io/en/release-3.6/operator-manual/tested-kubernetes-versions/) |
| Kyverno 1.20 | [1.34 to 1.37](https://kyverno.io/docs/installation/releases/) |
| Envoy Gateway 1.10 | [1.34 to 1.37](https://gateway.envoyproxy.io/news/releases/matrix/), with Gateway API 1.6.1 |
| Cluster API 1.15 | [1.34 to 1.38 for the hub, 1.32 to 1.38 for the others](https://cluster-api.sigs.k8s.io/reference/versions.html); 1.38 from 1.15.1 on, which we have |
| cert-manager 1.22 | [1.34 to 1.38](https://cert-manager.io/docs/releases/) |

So the order is: **first every part to a version that knows the next Kubernetes, then Kubernetes.**

## What exists today

| Exists | What it misses |
| --- | --- |
| `make test-manifests` checks the platform's files and the example service against Kubernetes 1.35.8, the version we run | The next version. And in the hub's and Cluster API's files, **a removed API is passed over in silence** ([tried](scenarios.md#a-kubernetes-removes-an-api-still-in-use)) |
| `platform/render/validate.sh` does the same for every tenant's delivery | The next version |
| `make test-crossplane`, `make test-policies` and `make test-chart` run the real compositions, policies and chart | They are pinned too. They do show a break once the version is raised in the pull request |
| [Nine alerts](../alerts.md), four of them for the platform | Nothing looks at deprecated APIs, stored versions or blocked machines |
| The audit log, for a day | Leaves out reads by Argo CD, Crossplane, Kyverno and Kubernetes itself. The cloud keeps its own instead of this one |
| Every test starts from an empty cluster | **No upgrade is ever tested** |
| Dependabot, for GitHub Actions, pre-commit and Dockerfiles | The versions of the platform's parts. We raise those by hand |

## The checks to build, in order
Most valuable first. "Nothing new" means only tools we already have.

| | Check | Needs | Where | What it stops |
| --- | --- | --- | --- | --- |
| 1 | **Our files against the next Kubernetes version.** The same check a second time with the next version. And instead of passing over anything without a schema, name the custom kinds we skip, so a removed API fails | Nothing new | `test-manifests` in the `Makefile`; `validate.sh` with a warning for the tenant; a test in `platform/render/tests/validate.bats` with a removed API that has to fail | The pull request that raises Kubernetes. For a tenant, nothing until then |
| 2 | **The same check over the whole GitOps repo,** as it is what really runs | Nothing new | First thing `make rollout` does before a Kubernetes step | The Kubernetes step, for a cluster with a finding |
| 3 | **Do the parts fit together?** The table above as data, and a test that our pins are inside it. Also: no minor version skipped, for parts that forbid it | Nothing new | A small YAML file next to the inventory, and a test in `architecture.bats` | The pull request that raises any part |
| 4 | **What did a new chart change?** Render the old and the new chart with our values, and show the difference. Fail if a CRD loses a version we use or have stored | Nothing new; reads the charts from the internet | A script in `platform/render/`, run in CI when a `targetRevision` changes | A lost CRD version stops the pull request. The rest is shown, for whoever looks when something stops later |
| 5 | **A real upgrade** on a throwaway cluster, from the version on `main` to the new one, with the example service being called. The only one that sees changed behaviour | Agreed in [the spec](../upgrades.md#tested-and-timed) | `local/scripts/`, run by `e2e.yml` | The pull request |
| 6 | **Stored versions.** For each CRD that changes: every version in its `status.storedVersions` is still in the new CRD | Reading CRDs on each cluster | `make rollout`, before a step with a new CRD | That part, on that cluster |
| 7 | **Can every machine be emptied?** Services with one copy, or whose budget lets nobody leave | `poddisruptionbudgets` added to the collectors in `cluster-metrics.yaml` | A rule in `platform/telemetry/alerts/everyone.yaml`, so the owners hear of it | Nothing: the machine moves after 15 minutes anyway. It gives owners time |
| 8 | **Deprecated APIs in use,** as the API server counts them. Finds what isn't in Git: controllers, scripts, people | Collecting the API server's metrics, and a right to read them | `telemetry-collector.yaml`, and a rule in `platform/telemetry/alerts/platform.yaml` | The Kubernetes step, if the next version is the one that removes it |
| 9 | **A backup from the last hour,** and that it was once restored | Asking the storage for its newest file | `make rollout`, before OpenBao and Grafana | That step |
| 10 | **A bot that reads our pins** and proposes new versions | A new tool. Checks 1 to 5 first, or it proposes what nobody tests | CI | Nothing by itself |

**1 to 4 need no cluster and come first.** Together they find what is removed or no longer fits. A change in behaviour only shows in 5. None stops a security fix for longer than it takes to read one message.
