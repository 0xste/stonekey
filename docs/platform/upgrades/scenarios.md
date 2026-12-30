# Upgrade scenarios, step by step

What to do when one of these happens, with as little risk as possible. All follow the same rule: **add, move, remove,** each its own change. [Overview](README.md), [part by part](parts.md).

Some steps need checks or commands that don't exist yet. They are marked **not built**. We have practised none of these on a cluster.

| | Scenario | Seen first by | Stops |
| --- | --- | --- | --- |
| [a](#a-kubernetes-removes-an-api-still-in-use) | Kubernetes removes an API still in use | The pull request | The Kubernetes step |
| [b](#b-a-stored-version-is-dropped) | A stored version is dropped | A question to the cluster | That part |
| [c](#c-a-default-changes-without-a-word) | A default changes without a word | The release notes, or the throwaway cluster | That part |
| [d](#d-a-service-cant-leave-its-machine) | A service can't leave its machine | The machine that isn't emptied | Nothing, after 15 minutes |
| [e](#e-only-production-shows-it) | Only production shows it | The first production cluster | All other production clusters |
| [f](#f-kubernetes-cant-go-back) | Kubernetes can't go back | A failed check after the step | Everything |

## a. Kubernetes removes an API still in use
**Example:** `flowcontrol.apiserver.k8s.io/v1beta3`, removed in 1.32. `v1` had been there since 1.29 ([guide](https://kubernetes.io/docs/reference/using-api/deprecation-guide/#v1-32)).

**What happens if nobody looks:** running pods go on. The next delivery of whoever still uses it is refused, and so is every controller that asks for it.

**1. Look in Git, weeks before.** No cluster is touched. In a copy of the GitOps repo, with the next version:
```sh
kubeconform -strict -summary -kubernetes-version 1.36.8 \
  -skip DNSEndpoint,EnvoyProxy,Gateway,GatewayClass,HTTPRoute,HTTPRouteFilter,ImageValidatingPolicy,ValidatingPolicy clusters/
```
A removed API says `could not find schema for FlowSchema` (tried, on a made-up file). Our own kinds, such as `Bucket`, say the same, so add them to `-skip`.
**Never use `-ignore-missing-schemas` here:** then the removed API only counts as "skipped", and the check passes (tried). `make test-manifests` does this check for the platform's own files, with the version we run and the next.

**2. Look at what isn't in Git:** controllers, scripts and people. The API server [counts them](https://kubernetes.io/blog/2020/09/03/warnings/):
```sh
kubectl get --raw /metrics | grep apiserver_requested_deprecated_apis
```
Each line names the API, and in `removed_release` the version that drops it. **We don't collect this yet.** It says 1 from the first use until the API server restarts, so a weekly job needs a week of waiting. Ask every
copy of the API server: each only knows its own requests.

**3. Find who it is.** The number doesn't say. The audit log marks such a request with `k8s.io/deprecated` ([same page](https://kubernetes.io/blog/2020/09/03/warnings/)). In Grafana, in the platform's organisation:
```
{service_name="kubernetes"} |= "k8s.io/deprecated"
```
**Ours leaves out** Argo CD, Crossplane, Kyverno, Kubernetes itself, and all reading of lists. So if this finds nothing and the number says 1, it is most likely one of those. For a day, put a rule for that one API at the
top of the audit policy. On GKE and EKS, use the cloud's own list ([GKE](https://docs.cloud.google.com/kubernetes-engine/docs/deprecations/viewing-deprecation-insights-and-recommendations),
[EKS](https://docs.aws.amazon.com/eks/latest/userguide/cluster-insights.html)).

**4. Fix it on the old version.**

| Whose is it? | Who fixes it | How |
| --- | --- | --- |
| The platform's file | Us | Change `apiVersion` in a pull request. Both versions show the same object, so nothing is made again |
| A part we install | Us | Upgrade that part first. That is why Kubernetes goes last of the parts that must know it |
| The Helm chart | Us | A new chart, and [every service rendered again with it](../upgrades.md#a-new-chart-for-every-service). **Not built:** until then a service keeps the old form until its team next delivers |
| A tenant's own object | Its owners | They get a warning in their pull request (**not built**), then an alert with the date. The platform doesn't change a tenant's repository |
| Nobody knows | Us | Audit rule from step 3 |

The new form may have new defaults or fields. The deprecation guide lists them under each API: for this one, a missing value now means 30, and a 0 stays 0.

**5. Go on when** step 1 finds nothing in the GitOps repo, step 2 shows nothing for a week, and each cluster was asked. A cluster with a finding waits; the others needn't.

**If a tenant doesn't act:** the cluster waits 7 days from the alert. After that the platform team decides ([spec](../upgrades.md)). So the alert has to come early: as soon as a version we may move to drops the API.

**If it breaks anyway:** the objects are still there, only the old door is closed. Change the `apiVersion` in Git and deliver again. No need to go back.

## b. A stored version is dropped
**Example:** the Google provider 3.0 removed `v1beta1` of many kinds. Its notes say to go by way of 2.6 and to [rewrite what is stored first](https://github.com/crossplane-contrib/provider-upjet-gcp/releases/tag/v3.0.0).
The same happened with [`TLSRoute` in Cilium 1.20](https://github.com/cilium/cilium/blob/v1.20.6/Documentation/operations/upgrade-current.inc), where the objects can't be read any more.

**Why Git doesn't show it:** Git may have said `v1beta2` for a year. An object that was saved before is still stored as `v1beta1` until somebody saves it again.

1. **Ask the cluster** which versions were ever stored:
   ```sh
   kubectl get crd -o custom-columns=NAME:.metadata.name,STORED:.status.storedVersions
   ```
2. **Compare with the new CRD.** Every version in that list has to be in it. If so, go ahead. If not, stop here.
3. **Take a copy** of the objects: `kubectl get <kind> -A -o yaml`. On the hub, also a backup.
4. **Go to the last version that knows both,** and make the new one the stored one. Usually that is the project's last release before.
5. **Rewrite every object.** Use the project's own tool if it has one: `kyverno migrate`, the Google provider's start-up step. Otherwise
   [Kubernetes can do it](https://kubernetes.io/docs/tasks/manage-kubernetes-objects/storage-version-migration/). That page says it is on by default, but the
   [list of features](https://kubernetes.io/docs/reference/command-line-tools-reference/feature-gates/) says off since 1.35. So try it on a throwaway cluster first, or save each object unchanged.
6. **Check that the old version left the list** from step 1. Only take it out by hand after every object was rewritten, as [Kubernetes describes](https://kubernetes.io/docs/tasks/extend-kubernetes/custom-resources/custom-resource-definition-versioning/#upgrade-existing-objects-to-a-new-stored-version).
7. **Upgrade.**

**Don't trust an empty list too early:** a rewrite that failed half way could still clear the old version from it, until this was [fixed in Kubernetes 1.38](https://github.com/kubernetes/kubernetes/blob/master/CHANGELOG/CHANGELOG-1.38.md). So count the
objects before and after.

**If it breaks anyway:** Kubernetes refuses a CRD that drops a version still in the list, so usually the step just fails and nothing is lost. **Never delete the CRD to get past it. That deletes every object of its kind,** and with
Crossplane possibly the real bucket.

## c. A default changes without a word
**Example:** the Google provider 3.2 applies a long `retentionPeriod` that older ones had silently dropped. From that moment nobody can delete younger objects, and if the policy is locked, [it can't be undone](https://github.com/crossplane-contrib/provider-upjet-gcp/releases/tag/v3.2.0).
Others: [`eventRecordQPS: 0` in Kubernetes 1.37](parts.md#kubernetes), [P-384 in cert-manager 1.22](parts.md#cert-manager).

No schema fails and nothing turns red. In order of cost:

1. **Read the notes** for "default", "now" and "no longer". The pull request shows them.
2. **Compare what comes out,** not what we wrote: render the old and the new chart with our values (**not built**). This finds a changed default in a chart, but not one inside a program.
3. **For a program, compare its own settings.** Loki can [print all of them](https://grafana.com/docs/loki/latest/setup/upgrade/): once with the old version, once with the new, and compare.
4. **For cloud resources, look before changing.** Take away Crossplane's right to change, upgrade the provider, and read what differs. Then give it back.
5. **Write down the value we rely on,** before the upgrade. The old version already does this, so nothing happens, and the new default no longer matters.
6. **Upgrade.** To want the new default later is a separate change, with its own way back.

**If it breaks anyway:** set the old value by name. That is faster and safer than going back a version. If it was something that can't be undone, such as a locked policy, stop the rollout for all clusters first.

## d. A service can't leave its machine
**Example:** one copy, and a budget that lets nobody leave. Or a copy that never gets healthy, so the next may never go. Kubernetes then answers `429` [until somebody steps in](https://kubernetes.io/docs/concepts/scheduling-eviction/api-eviction/), and
Cluster API [tries again every 20 seconds](https://cluster-api.sigs.k8s.io/user/guide/lifecycle/machine_deletions.html), without an end unless `nodeDrainTimeout` is set.

**Ahead of the upgrade:**
1. List who can't leave:
   ```sh
   kubectl get pdb -A -o json | jq -r '.items[] | select(.status.disruptionsAllowed == 0) | .metadata.namespace + "/" + .metadata.name'
   ```
2. **Is it unwell, or built like that?** Unwell: its owners already have an alert. Built like that: tell them what will happen, and when.
3. Our chart lets one copy leave at a time, and makes no budget for a single copy, so **with the chart as it is, only an unwell service gets here.**

**During the upgrade** (agreed, **not built**):
1. The new machine joins first, so there is room.
2. The service gets 15 minutes. That is Cluster API's `nodeDrainTimeout`.
3. Then the machine goes anyway. Owners and platform team get an alarm that names the service.
4. The rollout goes on, unless more than one service got worse.

**Before the 15 minutes are up, never** delete the budget: Argo CD brings it back, and next time it is the same. **If a service must not be moved now,** its owners ask for a [`LOCK`](../locks.md) on that cluster. It holds back everybody's
fixes there, so it has an end date.

**What can still go wrong:** a pod with a disk that only exists in one zone needs its new machine in the same zone. We have [no such services yet](../roadmap.md); one group of machines per zone is what they will need.

## e. Only production shows it
**Example:** a new version is fine with ten services and not with two hundred, or fails only with real traffic. We have no real one of ours.

1. **The rollout stops by itself:** the example service misses a request, or more than one service got worse than before. At most one region has the new version.
2. **First help the users, then look for the reason.** If the region is bad, take it out: its traffic [goes to the other region](../disaster-recovery.md).
3. **Undo the step,** if the part [can go back](README.md#what-can-go-back). It then does so by itself, and says so. If it can't, set the old behaviour by name, or fix it forward.
4. **Hold the others.** They stay on the old version, and nothing newer of this part starts. The other parts wait too: one part at a time.
5. **Keep what is needed to understand it.** Telemetry is gone after a day. Save the graphs and logs the same day.
6. **Make it fail in development.** Add the case that was missing to the upgrade test. Only then try again, from the first step.

**For a security fix that breaks production,** both ways cost something. That is a decision for a person: the message has to say what the fix is for and what it breaks.

## f. Kubernetes can't go back
**When:** after the control plane moved, something fails that has no fix ahead.

| Where | What is possible |
| --- | --- |
| **EKS** | [Back one minor version, for 7 days](https://docs.aws.amazon.com/eks/latest/userguide/rollback-cluster.html). First the machines, as they may never be newer than the control plane. Not for a cluster made at this version. Add-ons stay as they are |
| **GKE** | Only if the upgrade was [started in two steps](https://docs.cloud.google.com/kubernetes-engine/docs/how-to/upgrading-a-cluster), and before the second |
| **Made by us** | No |

**So in general:**
1. **Stop.** No second cluster, no machines. Machines on the old version work with the new control plane, so **half way is a safe place to wait.**
2. **Is it one service or the cluster?** One service: help its owners, and leave the cluster alone.
3. **Fix ahead if you can.** Most breaks are an API or a setting, and one commit away.
4. **Otherwise move the traffic** to the other region, and check that it can carry it.
5. **Make the cluster again,** on the old version. Argo CD fills it from the GitOps repo. Buckets and secrets aren't in it, so they stay. [Rebuilding](../disaster-recovery.md#a-workload-cluster) was tried on local
   clusters, with scripts. Making one from its row, and on an older version than the rest, is **not built.**
6. **Bring traffic back slowly,** and only then look for the reason.

**Ahead of it, once per version:** a cluster made again on the old version, and how long it took. A way out that was never tried doesn't count.
