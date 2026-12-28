# Design: how tenant repos get deployed

Status: **proposed**, not built.

## Aim
A tenant keeps values and claims in their own repository. The platform renders and validates them, and
only then copies the result into the GitOps repo. Nothing new is hosted.

**Zero trust:** nothing is accepted because of who sent it. A deployment is accepted because the platform
checked it, at one exact commit, and the checks run again at every later layer.

## Flow
A `workflow_dispatch` workflow in a platform-owned repository, run by hand, naming the tenant repository:

1. **Fetch** `deploy/` at one commit SHA, through the platform's GitHub App (read access only).
2. **Render** with the existing renderer and the platform's chart, into a scratch directory.
3. **Validate** the input and the rendered output (below). Any failure stops here with the reason, and
   nothing is copied, for any environment.
4. **Copy.** Non-production output is committed by the bot. Production output opens a promotion pull request.

Steps 1 to 3 run in a job with no write credential. Only the copy job holds one, and it accepts nothing
but the validated output. Each commit records the tenant repository, the SHA and the check results.

## What is validated
| Check | Stops | Today |
| --- | --- | --- |
| Repository is onboarded; namespace comes from GitHub | impersonating another tenant | to build |
| Only regular files of expected types, within a size limit | symlinks that read the runner's files | done, `validate.sh` |
| Values match a schema | typos and unknown keys | done, `tenant/chart/values.schema.json` |
| Chart rules, placement, platform identity | unsafe or spoofed settings | done, in the chart and renderer |
| Claims are an allowed kind | arbitrary objects on the hub | done, in the renderer and the AppProject |
| **Images are pinned by digest, built from the tenant's repository by the platform's build workflow** | images built elsewhere, or by altered build steps | digests and the build workflow done; signing untested until this repository is public; verifying to build |
| No secrets in values or claims | credentials kept in git for good | done, `validate.sh` |
| Within the tenant's quota | one tenant using up a cluster or the budget | to build |
| Rendered objects match Kubernetes schemas | manifests the API server rejects | done, `validate.sh`; custom resources without a schema are skipped |
| Claims match their API and compose | claims that never become ready | API done, `validate.sh`; composing only in CI, for examples |
| Policy, the same as admission (SK-6.3) | privileged pods, host paths, unsigned images | planned |
| Output stays in the tenant's own folder and namespace | writing over another tenant | done, `validate.sh` and the renderer |
| Changes that lose data | removed claims, shortened retention ([data deletion](data-deletion.md)) | to build |

Tenants can run the same command (`platform/render/validate.sh <service-dir>`) in their own pull requests for fast feedback. Its result is never
trusted: the platform always runs it again.

### Images
Tenants build with a **reusable workflow the platform owns**, called from their own repository:

```yaml
jobs:
  build:
    permissions: { contents: read, packages: write, id-token: write, attestations: write }
    uses: 0xste/stonekey/.github/workflows/build.yml@<commit SHA>
```

It builds, pushes and signs the image. The tenant controls the source and the Dockerfile, not the build
steps. Because the signature belongs to the called workflow, a tenant's own workflow cannot produce one
that passes ([SLSA Build Level 3](https://docs.github.com/actions/security-guides/using-artifact-attestations-and-reusable-workflows-to-achieve-slsa-v1-build-level-3)).
`gh attestation verify` checks, for each image digest:

- `--repo`: the source is the repository being deployed
- `--signer-workflow` and `--signer-digest`: the platform's workflow built it, at an approved version
- `--source-ref`: it came from the default branch
- `--deny-self-hosted-runners`: it ran on GitHub's runners, not a machine the tenant controls

Retiring a version of the workflow follows the rules below: warn first, or mandatory. Third-party images
need an entry on a platform allowlist. The same rule runs at admission (SK-6.3).

This proves where and how an image was built, not that its source is safe. An attacker who can merge to
the tenant's default branch still gets a valid image; onboarding can check that branch is protected.

The workflow must live in a **public** repository: a private one cannot be called from another
organisation. It holds no secrets, so this repository fits once it is public. A **private tenant** repository can only
sign on [GitHub Enterprise Cloud](https://github.com/actions/attest#readme); a public one can on any current plan.

### New rules
A new rule warns first and has a date when it starts to block. Security rules can be **mandatory** and
block at once. Each rule says which it is.

### Secrets
A secret found in the input is rejected. Tenants still need a way to supply one, so secret claims
(`tenant/crds/secret/`, a draft) come before the first real tenant.

## Requests to the platform
Issues, each with a form, on the platform-owned repository:

- **Quota:** everyone gets a default; an approved issue sets an override for one tenant.
- **Removing a service:** a missing or empty `deploy/` is an error, never a removal. An issue asks for it,
  and it never deletes data ([data deletion](data-deletion.md)).

These name tenants and their limits. If this repository is public, they belong in a private one.

## After the copy
Validation can be wrong or out of date, so later layers check independently: the AppProject limits what
Argo CD applies for a tenant, namespaces enforce restricted Pod Security, and admission policy (SK-6.3)
repeats the policy checks. A rendered diff cannot prove an application works; that is for progressive
delivery, for example [Kargo](https://kargo.io), later.

## Production
The promotion pull request opens only when every check passes **and the same commit is healthy in
acceptance**. Argo CD reports health as a commit status on the GitOps repo, so the workflow needs no
access to a cluster. The pull request shows the rendered diff, the results and the tenant SHA, and the
checks run again on it, so a stale one cannot merge.

The tenant decides to release by merging to their own repository. The platform's approval is the checks,
not a review of intent.

## What tenants see
Sync and health in the Argo CD UI, limited to their own project; metrics and logs in Grafana. A deployment
that **fails validation never reaches Argo CD**, so the workflow also publishes each result as a metric,
and Grafana shows the tenant, the commit and the reason.

## Break-glass
The GitOps repo is the source of truth, including for [disaster recovery](disaster-recovery.md): clusters
rebuild from it without any tenant repository or this workflow. The platform team can commit to it
directly when needed. The next render would undo that, so a bypass also pauses rendering for the service
until the tenant repository matches.

## Naming
- Folder `<org>/<repo>/<service>`; namespace `<org>--<repo>`, because a namespace can't contain `/`. One
  namespace per repository. GitHub organisations can't contain `--`, so two repositories never share one. A
  repository name with `--` is rejected. The Argo CD project has the same name as the namespace.
- There is no tenant list: onboarding is the App installation. The workflow passes the repository it
  fetched (`REPOSITORY`), and `catalog-info.yaml` can't override it.
- The workflow also passes GitHub's repository ID, which a rename doesn't change. The first render records
  it on the tenant's Namespace in `clusters/<provider>/_hub/tenants/`:
  - **Renamed repository:** keeps its first folder, namespace and hostnames, so nothing moves.
  - **Another repository with a name already in use:** refused, so whoever registers an abandoned
    organisation name can't inherit its namespace and data.
  - **Last service removed:** the record stays and the name stays reserved. The platform frees it by
    deleting the file, after dealing with the data.

## Environments
Each environment is defined separately (`deploy/env/<env>/`). A change to `deploy/base/` affects all of
them: non-production is committed, production goes into the promotion pull request.

## Open
- Does a promotion pull request merge itself once its checks pass, or does someone press the button?
  Proposed: a person, until the image and policy checks exist.
- Polling for new commits instead of running by hand.
- Tenants in other organisations need a sign-in for Argo CD and Grafana. Which identity provider?
