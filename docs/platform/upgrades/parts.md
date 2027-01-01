# Upgrades, part by part

The [five questions](README.md#the-five-questions) for each part, at the versions we run. **Every example is a real one,** linked to where the project says so. Going back is in
[one table](README.md#what-can-go-back) for all.

Where the table below has no link, it is our own advice. "Touches us" says if we would have noticed. **"Before"** is the check to run ahead. Most are by hand today: [which become automatic](README.md#the-checks-to-build-in-order).

| Part | Ours | Versions that may be skipped | What has to go first |
| --- | --- | --- | --- |
| [Kubernetes](#kubernetes) | 1.35.8 | None for the control plane. Machines may be [three behind](https://kubernetes.io/releases/version-skew-policy/), never ahead | Every other part, to a version that knows it. Then control plane, then machines |
| [Cilium](#cilium) | 1.20.6 | None. First the latest patch of the old one | Its own pre-flight check; the Gateway API CRDs if it uses them |
| [Argo CD](#argo-cd) | 3.6.7 | Allowed, but read [each page](https://argo-cd.readthedocs.io/en/stable/operator-manual/upgrading/overview/) in between | Nothing |
| [Crossplane](#crossplane) | 2.5.0 | **None:** each one migrates its stored objects | Crossplane, then providers, then functions, one at a time |
| [OpenBao](#openbao) | 2.7.4 | We found no rule. We go one by one | A backup. Then the standby copies, the active one last |
| [Kyverno](#kyverno) | 1.20.0 | Allowed, but read each page in between | CRDs. The CLI in `.mise.toml` in the same change |
| [Envoy Gateway](#envoy-gateway-and-the-gateway-api) | 1.10.1 | We found no rule. We go one by one | **The CRDs before the controller** |
| [cert-manager](#cert-manager) | 1.22.0 | None: [one minor at a time](https://cert-manager.io/docs/installation/upgrade/) | CRDs, which its chart brings with our settings |
| [Cluster API](#cluster-api) | 1.15.1, operator 0.30.1 | [Up to three](https://cluster-api.sigs.k8s.io/reference/versions.html) | cert-manager, the operator, then all three providers together |
| [Telemetry](#telemetry) | Below | Loki: possible, not advised. Mimir 3.2: only from 3.1 | Stores before collectors |
| [Our chart and claims](#our-own-chart-and-claims) | 0.2.2, `v1alpha1` | Ours to decide: none | The API before whoever uses it |

## Kubernetes
Notes: [what is removed when](https://kubernetes.io/docs/reference/using-api/deprecation-guide/), [allowed differences](https://kubernetes.io/releases/version-skew-policy/), and the changelogs of
[1.36](https://github.com/kubernetes/kubernetes/blob/master/CHANGELOG/CHANGELOG-1.36.md), [1.37](https://github.com/kubernetes/kubernetes/blob/master/CHANGELOG/CHANGELOG-1.37.md) and
[1.38](https://github.com/kubernetes/kubernetes/blob/master/CHANGELOG/CHANGELOG-1.38.md).

| Real change | Touches us | Before | Fix ahead |
| --- | --- | --- | --- |
| **1.32 removed** `flowcontrol.apiserver.k8s.io/v1beta3` ([guide](https://kubernetes.io/docs/reference/using-api/deprecation-guide/#v1-32)). It is the last removal that page lists | No | The schema check with the new version: [scenario a](scenarios.md#a-kubernetes-removes-an-api-still-in-use) | `v1` had worked since 1.29, so both could be used for three versions |
| **1.36 switched off `gitRepo` volumes,** with no way to switch them on again ([changelog](https://github.com/kubernetes/kubernetes/blob/master/CHANGELOG/CHANGELOG-1.36.md)) | No: a tenant's namespace refuses this kind of volume already | **The schema check doesn't see it** (tried: such a pod passes for 1.36 and 1.38). Search the GitOps repo: `grep -rn 'gitRepo:' .` | An init container that fetches the files |
| **1.37 reads `eventRecordQPS: 0` as "no limit",** where it was the default before ([changelog](https://github.com/kubernetes/kubernetes/blob/master/CHANGELOG/CHANGELOG-1.37.md)) | No, we don't set it | Search the machines' settings | Write the number you mean |

**Our own files already fit.** `make test-manifests` with 1.36.8 and with 1.38.0 instead of 1.35.8 found nothing wrong (tried). That covers the platform and the example service, not a tenant.

**Managed clusters help.** GKE [pauses its own upgrades](https://docs.cloud.google.com/kubernetes-engine/docs/deprecations/viewing-deprecation-insights-and-recommendations) while a removed API is in use. EKS
[lists them](https://docs.aws.amazon.com/eks/latest/userguide/cluster-insights.html), but only Kubernetes' own, not those of CRDs.

## Cilium
Notes: [upgrade guide](https://docs.cilium.io/en/v1.20/operations/upgrade/), [changes in 1.20](https://github.com/cilium/cilium/blob/v1.20.6/Documentation/operations/upgrade-current.inc), and
[what is coming](https://github.com/cilium/cilium/blob/main/Documentation/operations/upgrade-next.inc).

Its guide requires a **pre-flight check:** the new version is installed next to the old one, without doing anything, to load its images and test the policies. We don't have it. Set `upgradeCompatibility` to the
version first installed, so an old cluster keeps its old defaults. We don't set it either.

| Real change | Touches us | Before | Fix ahead |
| --- | --- | --- | --- |
| **1.20: a rule with `toServices` and `toPorts` blocks** when that service doesn't exist or, without a selector, has no backends. Before, it let traffic to **any** address on that port through ([notes](https://github.com/cilium/cilium/blob/v1.20.6/Documentation/operations/upgrade-current.inc)) | **Yes, the kind of rule.** The renderer writes one for the storage of local clusters | List such rules, and check that each service exists | Make the service first. Nothing else: the new behaviour is the right one |
| **1.20 needs Gateway API 1.6.1.** With the standard CRDs, stored `TLSRoute` objects [can't be read any more](https://github.com/cilium/cilium/blob/v1.20.6/Documentation/operations/upgrade-current.inc) | No, we have no `TLSRoute` | `kubectl get tlsroutes -A` | [Scenario b](scenarios.md#b-a-stored-version-is-dropped) |
| **Next version: mutual authentication is removed** ([draft notes](https://github.com/cilium/cilium/blob/main/Documentation/operations/upgrade-next.inc)) | No, we use WireGuard | Search the policies for `authentication:` | Move to encryption, then remove the setting |

During the upgrade, connections go on, but [what passes through its proxy is interrupted](https://docs.cilium.io/en/v1.20/operations/upgrade/). For us that is any rule that looks at names or paths.

## Argo CD
Notes: [overview](https://argo-cd.readthedocs.io/en/stable/operator-manual/upgrading/overview/), with a page for each version.

| Real change | Touches us | Before | Fix ahead |
| --- | --- | --- | --- |
| **3.5 renders charts with Helm 4,** so a chart nobody changed can come out differently, mostly around `null` ([page](https://argo-cd.readthedocs.io/en/stable/operator-manual/upgrading/3.4-3.5/)) | Past it now. **We do set values to `null`,** for the collector | Render every chart with both Helm versions and compare: check 4 | Say in our values what we want, instead of relying on `null` |
| **3.7 refuses a webhook without a secret** ([draft page](https://github.com/argoproj/argo-cd/blob/master/docs/operator-manual/upgrading/3.6-3.7.md)). It still looks for changes on its own, only later | To be checked for a real hub | Is a webhook set, and has it a secret? | Set the secret on both sides first |

**Argo CD upgrades itself,** so a broken one can't repair itself. The hub is then set right from outside, with the script that made it. That is why the throwaway hub goes first.

## Crossplane
Notes: [upgrade guide](https://docs.crossplane.io/latest/guides/upgrade-crossplane/) and the [release notes](https://github.com/crossplane/crossplane/releases). Providers have their own.

| Real change | Touches us | Before | Fix ahead |
| --- | --- | --- | --- |
| **2.5 keeps `status.crossplane` for itself** and overwrites what an own API has there ([notes](https://github.com/crossplane/crossplane/releases/tag/v2.5.0)) | No, none of ours has it | Search the XRDs | A second field, move the readers, drop the first |
| **2.4 restarts every provider and function,** as each package gets a new revision ([notes](https://github.com/crossplane/crossplane/releases/tag/v2.4.0)) | Past it now | Read the notes | Nothing to fix. Buckets and pods stay, only changes to them wait |
| **Google provider 3.0 removed old API versions,** and stored objects had to be rewritten first, by way of 2.6 ([notes](https://github.com/crossplane-contrib/provider-upjet-gcp/releases/tag/v3.0.0)) | No, nothing on Google runs yet. What we use is still served in 3.1 and 3.2 | Compare the CRDs: check 4 | [Scenario b](scenarios.md#b-a-stored-version-is-dropped) |
| **Google provider 3.2 applies a long `retentionPeriod` that older ones dropped.** From then on nothing younger can be deleted ([notes](https://github.com/crossplane-contrib/provider-upjet-gcp/releases/tag/v3.2.0)) | No, we don't set it | Search the compositions | [Scenario c](scenarios.md#c-a-default-changes-without-a-word) |

**Low risk for buckets:** a composition can tell Crossplane only to look and not to change, with [`managementPolicies`](https://docs.crossplane.io/latest/managed-resources/managed-resources/). Upgrade the provider like that on one cluster, read
what it would change, then give it its rights back.

## OpenBao
Notes: [upgrade guide](https://openbao.org/docs/guides/upgrade/), [with several copies](https://openbao.org/docs/guides/upgrade/ha/), [2.7 release notes](https://openbao.org/community/release-notes/2-7-0/).

| Real change | Touches us | Before | Fix ahead |
| --- | --- | --- | --- |
| **2.7 no longer has the clouds' key services built in** (`awskms`, `gcpckms` and others). They are separate plugins now ([notes](https://openbao.org/community/release-notes/2-7-0/)) | **Yes, for the first real hub.** [The design](../secrets.md) unlocks it with the cloud's key service. Our local one uses a key of its own | Start the new version with the real settings and a copy of a backup. We expect that it can't unlock without the plugin | Install the plugin on 2.6, where [both exist](https://github.com/openbao/openbao/releases/tag/v2.6.0). Use it, then upgrade |
| **2.7 removed the `file` storage** ([notes](https://openbao.org/community/release-notes/2-7-0/)), announced in 2.6 | No, we use `raft` | Look at `storage` in its settings | Move the data with `bao operator migrate`, on the old version |

**Always a backup first,** as there is no way back without it. A pod that already has its secrets keeps them while OpenBao is away. A new pod waits.

## Kyverno
Notes: [upgrade guide](https://kyverno.io/docs/installation/upgrading/), [releases](https://github.com/kyverno/kyverno/releases).

| Real change | Touches us | Before | Fix ahead |
| --- | --- | --- | --- |
| **1.20 no longer runs the old policies** (`ClusterPolicy` and others). They can be read, but enforce nothing ([guide](https://kyverno.io/docs/installation/upgrading/)) | No, we only have the new kinds | `kubectl get clusterpolicies,policies.kyverno.io -A` has to be empty | The new policy next to the old one, first only reporting. Compare, then block with the new, then remove the old |
| **1.20 stores policies as `v1`** instead of `v1beta1` ([guide](https://kyverno.io/docs/installation/upgrading/)) | Not yet. It will when `v1beta1` goes | `status.storedVersions` of its CRDs | `kyverno migrate --resource validatingpolicies.policies.kyverno.io`, after the upgrade |

**The danger is a policy that quietly stops.** Everything looks healthy, and nothing is refused. So after each step something forbidden is tried, and has to be refused. Its chart refuses to upgrade while old
policies exist; we didn't check if that also works through Argo CD, which only renders the chart.

## Envoy Gateway and the Gateway API
Notes: [releases](https://gateway.envoyproxy.io/news/releases/), [which versions fit](https://gateway.envoyproxy.io/news/releases/matrix/), [upgrading](https://gateway.envoyproxy.io/docs/install/install-helm/),
[Gateway API's CRDs](https://gateway-api.sigs.k8s.io/guides/crd-management/).

| Real change | Touches us | Before | Fix ahead |
| --- | --- | --- | --- |
| **1.9 reads `TCPRoute` and `UDPRoute` only as `v1`.** Without the new CRDs [they are skipped silently](https://github.com/envoyproxy/gateway/blob/v1.10.1/release-notes/v1.9.0.yaml) | No, we have only `HTTPRoute` | `kubectl get tcproutes,udproutes -A` | Move the routes to `v1`, then the CRDs, then the controller |
| **1.10 adds `Retry-After` to answers with "too many requests",** and checks health with the protocol the service really uses ([notes](https://github.com/envoyproxy/gateway/blob/v1.10.1/release-notes/v1.10.0.yaml)) | Not today: we have no rate limits | Read the notes | Set the old behaviour by name, upgrade, then drop the setting on its own |

**Helm doesn't update CRDs, Argo CD does.** The [guide's step by hand](https://gateway.envoyproxy.io/docs/install/install-helm/) isn't needed here. Two parts bring an opinion on the Gateway API: Cilium and Envoy Gateway
have to want the same version. Today both want 1.6.1. The next Cilium [wants 1.7](https://github.com/cilium/cilium/blob/main/Documentation/operations/upgrade-next.inc).

The CRDs come with [a guard](https://github.com/kubernetes-sigs/gateway-api/blob/v1.6.1/config/crd/standard/gateway.networking.k8s.io_vap_safeupgrades.yaml) that refuses versions from before 1.5, so a revert that far fails.

## cert-manager
Notes: [upgrade guide](https://cert-manager.io/docs/installation/upgrade/), [1.21 to 1.22](https://cert-manager.io/docs/releases/upgrading/upgrading-1.21-1.22/).

Only the hub has it, for Cluster API's own certificates. Tenants don't use it.

| Real change | Touches us | Before | Fix ahead |
| --- | --- | --- | --- |
| **1.22 makes ECDSA keys with P-384** where no size is given; it was P-256 ([page](https://cert-manager.io/docs/releases/upgrading/upgrading-1.21-1.22/)). It shows only at the next renewal, weeks later | No, we set no such key | `kubectl get certificates -A -o yaml`, and look for `ECDSA` without a `size` | Write `size: 256`, upgrade, then change it on purpose |

After the step, renew one certificate by hand. A healthy pod proves little here: the break comes at the next renewal.

## Cluster API
Notes: [versions and support](https://cluster-api.sigs.k8s.io/reference/versions.html), [upgrading](https://cluster-api.sigs.k8s.io/user/guide/providers/upgrade.html),
[1.15 release](https://github.com/kubernetes-sigs/cluster-api/releases/tag/v1.15.0), [the operator's releases](https://github.com/kubernetes-sigs/cluster-api-operator/releases).

| Real change | Touches us | Before | Fix ahead |
| --- | --- | --- | --- |
| **1.16 stops serving `v1beta1`,** planned for April 2027 ([table](https://cluster-api.sigs.k8s.io/reference/versions.html)) | **Not if we start with `v1beta2`.** We have no cluster objects yet | Search the GitOps repo for `cluster.x-k8s.io/v1beta1`, and `status.storedVersions` | Write only `v1beta2` from the first cluster on |
| **1.15 switches on `ClusterTopology` by default** ([release](https://github.com/kubernetes-sigs/cluster-api/releases/tag/v1.15.0)) | Yes, and we want it: [the spec](../upgrades.md#inside-one-cluster) uses a ClusterClass | Read the notes | Nothing |

We found no breaking change for users in the operator's 0.30 notes. **While Cluster API is being upgraded, no cluster is made, changed or repaired.** Services don't notice. The provider for each cloud has its own versions,
and has to fit Cluster API's.

## Telemetry
Ours is one process each: Loki 3.7.11, Tempo 3.1.2, Mimir 3.2.7, Grafana 13.4.1, collectors 0.167.0. Notes: [Loki](https://grafana.com/docs/loki/latest/setup/upgrade/),
[Tempo](https://grafana.com/docs/tempo/latest/set-up-for-tracing/setup-tempo/upgrade/), [Mimir 3.2](https://github.com/grafana/mimir/blob/mimir-3.2.7/docs/sources/mimir/release-notes/v3.2.md),
[Grafana 13](https://grafana.com/docs/grafana/latest/upgrade-guide/upgrade-v13.0/), [collector](https://github.com/open-telemetry/opentelemetry-collector-contrib/blob/v0.167.0/CHANGELOG.md),
[its chart](https://github.com/open-telemetry/opentelemetry-helm-charts/blob/opentelemetry-collector-0.185.0/charts/opentelemetry-collector/UPGRADING.md).

| Real change | Touches us | Before | Fix ahead |
| --- | --- | --- | --- |
| **Tempo 3.1 writes a new block format,** and doesn't start if told to write the oldest ([guide](https://grafana.com/docs/tempo/latest/set-up-for-tracing/setup-tempo/upgrade/)) | Past it now, and we set no format | Start the new version with our settings on the throwaway cluster | Keep the old format by name, upgrade, then drop the setting. That keeps the way back open |
| **Mimir 3.2 needs every part at 3.1 first** ([notes](https://github.com/grafana/mimir/blob/mimir-3.2.7/docs/sources/mimir/release-notes/v3.2.md)) | No, ours is one process, and past it | [Check 3](README.md#the-checks-to-build-in-order) | Go by way of 3.1 |
| **Grafana 13 switched off addressing data sources by number** ([guide](https://grafana.com/docs/grafana/latest/upgrade-guide/upgrade-v13.0/)) | No, ours have a `uid` | Search scripts for `/api/datasources/` with a number | Use the `uid`, which the old version knows too |
| **The collector's core image lost `jaeger` and `zipkin`** in 0.167, and the chart's own defaults then don't start ([chart](https://github.com/open-telemetry/opentelemetry-helm-charts/blob/opentelemetry-collector-0.185.0/charts/opentelemetry-collector/UPGRADING.md)) | No, we remove both | Run the new collector's `validate` on our settings | Name the receivers we use |
| **A stored name changes.** `container.image.tag` became the list `container.image.tags` in chart 0.179 ([chart](https://github.com/open-telemetry/opentelemetry-helm-charts/blob/opentelemetry-collector-0.185.0/charts/opentelemetry-collector/UPGRADING.md)) | An alert or panel on an old name goes quiet | `make check-dashboards` finds panels without data. **For alerts nothing does** | Ask for both names, `old or new`, until a day has passed |

**An alert without data looks like good news.** After a telemetry step, make one alert fire on purpose.

## Our own chart and claims
Agreed: every service gets a new chart by itself, [rendered again by the platform](../upgrades.md#a-new-chart-for-every-service). Until that is built, only with its team's next delivery. A claim's API changes for everybody at once, as soon as the hub has it.

| Real change | Touches us | Before | Fix ahead |
| --- | --- | --- | --- |
| **The chart changed `app.kubernetes.io/name`** from the chart's name to the service's (commit `8827934`). It is in the Deployment's selector, and that [can't be changed](https://kubernetes.io/docs/concepts/workloads/controllers/deployment/#label-selector-updates). It was called a fix, and the chart kept its version | **Yes,** for any service delivered before it: its next delivery is refused | Compare the fixed fields of the old and the new render: check 4 | A second Deployment next to the first, move the traffic, remove the old. Or don't change it |
| **The chart dropped `secretEnv`** (commit `fe27ec8`) | Yes, on purpose | The chart refuses values it doesn't know, so it shows in the tenant's pull request | Offer the claim first, name who still uses the old one, then remove it |
| **Taking `serviceAccountName` out of a manifest** doesn't go back to the default account. Kubernetes keeps the old name in the outdated `serviceAccount` field, so once that account is removed, no new pod starts | **Did, on the local hub:** Grafana had no pod after its helper got a pod of its own. A hub built from nothing never shows it | Try each step on a hub that already runs, not only on a new one | Write `serviceAccountName: default` |

**Claims have had no breaking change since they have users,** as there is only `v1alpha1` and no tenant in production. The rules for the first one, from
[Crossplane's page](https://docs.crossplane.io/latest/composition/composite-resource-definitions/):
- Between two versions, no field may change. A new optional one is fine. A new required one isn't.
- Only one version can be the one the compositions use, so the XRD and its compositions change together.
- Add `v1beta1`, serve both, let the renderer write the new one, and drop the old one when nothing is [stored in it](scenarios.md#b-a-stored-version-is-dropped).
- **Never rename or remove a kind to change it.** [Every object of that kind goes with it](../data-deletion.md#a-definition-is-not-a-claim), so a hub refuses.
