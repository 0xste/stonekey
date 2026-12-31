# Spec: scan what is running, every day

Status: **agreed**, not built yet. It is part of [only running images we can vouch for](image-trust.md#decided).

## Goal
When a serious problem is found in an image we already run, on any cluster, we know within a day, and so does the tenant
whose image it is.

## Proposal: one job on the hub
Once a day, on each hub:
1. **List every image,** for all the hub's clusters: tenants' from the GitOps repo, the platform's from Argo CD, and
   Kubernetes' own on the hub from its pods. Each image is scanned once, however many clusters run it.
2. **Scan them one at a time** with [Grype](https://github.com/anchore/grype). Its list of known problems is kept on a volume
   and updated first.
3. **Send the findings to Loki,** under the tenant that owns the image, or `platform`. They show in the Grafana workspaces
   people already have, with one dashboard: serious, and has a fix, first.

The job reads public or our own images, Argo CD's list, the repo and the list of pods on the hub. It can't change anything on a
cluster. On a laptop it is off unless asked for, as we gave it 1.5 GB of memory and that may not be enough.

## Why one scanner
On 29 December 2026 we scanned the platform's images with Grype and [Trivy](https://github.com/aquasecurity/trivy). Different
critical and high problems that have a fix, without Kubernetes' own images:

| | |
| --- | --- |
| Found by Trivy | 97 |
| Found by Grype | 147 |
| By Trivy, and not by Grype at all | 21, none critical, mostly in Go libraries |

Two lists to compare and twice the work aren't worth those 21. Trivy was only asked for critical and high ones, so what it
missed can't be read from this.

## Compared

| | One job on the hub | [Trivy Operator](https://github.com/aquasecurity/trivy-operator) |
| --- | --- | --- |
| Scanner | Grype | Trivy |
| Runs on | the hub | every cluster, each with its own scan jobs |
| The same image on ten clusters | scanned once | scanned ten times |
| New image | next daily run | within minutes |
| Also checks | nothing else | unsafe settings and roles, which Kyverno partly covers |
| To maintain | a script of ours | a chart |

## Not covered
- **Kubernetes' own images on the other clusters.** Argo CD doesn't deploy them, and the job only sees the hub's pods. The cloud
  looks after them on GKE and EKS; on RKE2 we do.
- **A bad image that starts between two runs.** The scan before publishing catches known problems.
- **Private images,** until the job has a credential to read them. Kyverno needs the same one.

## Decided
- **One job on the hub,** not the operator.
- **Grype only,** decided on 31 December 2026. Before that it was both.
- **The hub's own Kubernetes images are included.** The fix for those is a Kubernetes upgrade.
- **Critical and high findings are shown,** those with a fix first.
- **Tenants fix their own image, the platform team everything else.** Nothing is stopped or upgraded by itself.
- **One day of history,** as each run repeats what is still open.

## Done when
An image with a known serious problem, run by the throwaway tenant, shows in that tenant's workspace and the platform's after
one run, and in no other tenant's. Every image on the list has a result, or the run says which have none: Grype gave nothing
for four large images of Crossplane's AWS plugins when we compared, and we don't know why yet.
