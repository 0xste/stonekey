# 1. Bootstrap only Argo CD; Argo CD manages the rest

Status: accepted.

## Context
`make bootstrap-hub` installed Argo CD and Crossplane with Helm and never handed either over. Upgrading
meant rerunning Make, nothing reverted drift, and the versions sat outside the GitOps flow.

## Decision
The one imperative step installs Argo CD and applies the root Applications. Argo CD then manages itself
and installs Crossplane. This is the baseline for every management cluster.

- `platform/hub/addons/argocd.yaml` and `crossplane.yaml` are Argo CD `Application`s. Each chart version
  lives only there; the first install and the tests read it from there.
- Helm values stay in `local/values/`. The publish script copies them into the GitOps repo, and each
  `Application` reads them through a second source (`ref: values`).
- Site-specific extras (`ARGOCD_EXTRA_VALUES`, `CROSSPLANE_EXTRA_VALUES`) are published as one extra
  values file per chart, so Argo CD does not revert them.
- Clusters are described by labels on their Argo CD cluster Secret, as in the
  [GitOps Bridge](https://github.com/gitops-bridge-dev/gitops-bridge) pattern. We take the pattern, not the code.

## Consequences
- An upgrade is a pull request, tested end to end like any other change.
- Argo CD does not prune its own resources, so something removed from the chart needs a manual delete.
- A broken Argo CD upgrade cannot fix itself: rerun `make bootstrap-hub` from a good commit.
- The local Git server stays imperative, because Argo CD reads from it.
- Real `eks`, `gke` and `rke2` hubs still need something, such as Terraform, to run the same one step.

## Done when
A clean `make up` passes the end-to-end test, with `argocd` and `crossplane` Applications synced and
healthy, and a site extra value survives a sync.
