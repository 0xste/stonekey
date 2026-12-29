# Spec: scan what is running, every day

Status: **agreed**, not built yet. It is part of [only running images we can vouch for](image-trust.md#decided).

## Goal
When a serious problem is found in an image we already run, on any cluster, we know within a day, and so does the tenant
whose image it is.

## Proposal: one job on the hub
Once a day, on each hub:
1. **List every image,** for all the hub's clusters: tenants' from the GitOps repo, the platform's from Argo CD. Each image is
   scanned once, however many clusters run it.
2. **Scan them one at a time** with [Trivy](https://github.com/aquasecurity/trivy) and [Grype](https://github.com/anchore/grype).
   Their lists of known problems, about 400 MB together, are kept on a volume and updated first.
3. **Send the findings to Loki,** under the tenant that owns the image, or `platform`. They show in the Grafana workspaces
   people already have, with one dashboard: serious, and has a fix, first.

The job reads public or our own images, Argo CD's list and the repo. It can't change anything on a cluster.

## Compared

| | One job on the hub | [Trivy Operator](https://github.com/aquasecurity/trivy-operator) |
| --- | --- | --- |
| Scanners | both, as agreed | Trivy only |
| Runs on | the hub | every cluster, each with its own scan jobs |
| The same image on ten clusters | scanned once | scanned ten times |
| New image | next daily run | within minutes |
| Also checks | nothing else | unsafe settings and roles, which Kyverno partly covers |
| To maintain | a script of ours | a chart |

## Not covered
- **Kubernetes' own images.** Argo CD doesn't deploy them. The cloud looks after them on GKE and EKS; on RKE2 we do.
- **A bad image that starts between two runs.** The scan before publishing catches known problems.
- **Private images,** until the job has a credential to read them. Kyverno needs the same one.

## Decided
- **One job on the hub,** not the operator.
- **Critical and high findings are shown,** those with a fix first.
- **Tenants fix their own image, the platform team everything else.** Nothing is stopped or upgraded by itself.
- **One day of history,** as each run repeats what is still open.

## Done when
An image with a known serious problem, run by the throwaway tenant, shows in that tenant's workspace and the platform's after
one run, and in no other tenant's.
