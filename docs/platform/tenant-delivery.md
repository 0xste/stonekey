# Design: how tenant repos get deployed

Status: see [Building it](#building-it). How it runs on GitHub today is in [its own page](github-delivery.md).

## Aim
A tenant keeps values and claims in their own repository. The platform renders and validates them, and
only then copies the result into the GitOps repo. Nothing new is hosted.

**Zero trust:** nothing is accepted because of who sent it. A deployment is accepted because the platform
checked it, at one exact commit, and the checks run again at every later layer.

## Flow
A workflow in this repository, which looks for new commits in the tenants' repositories:

1. **Fetch** `.stonekey/` at one commit SHA, through the platform's GitHub App (read access only).
2. **Render** with the existing renderer and the platform's chart, into a scratch directory.
3. **Validate** the input and the rendered output (below). Any failure stops here with the reason, and
   nothing is copied, for any environment.
4. **Copy.** The bot commits the output to the [deploy repository](github-delivery.md#the-deploy-repository). Production follows by itself (below).

Steps 1 to 3 run in a job with no write credential. Only the copy job holds one, and it accepts nothing
but the validated output. Each commit records the tenant repository, the SHA and the check results.

## What is validated
| Check | Stops | Today |
| --- | --- | --- |
| Repository is onboarded; namespace comes from GitHub | impersonating another tenant | to build |
| Only regular files of expected types, within a size limit | symlinks that read the runner's files | done, `validate.sh` |
| Values match a schema | typos and unknown keys | done, `charts/workload/values.schema.json` |
| Chart rules, placement, platform identity | unsafe or spoofed settings | done, in the chart and renderer |
| Claims are an allowed kind | arbitrary objects on the hub | done, in the renderer and the AppProject |
| **Images are pinned by digest, built from the tenant's repository by the platform's build workflow** | images built elsewhere, or by altered build steps | done, `stonekey deliver`; refused in production, only reported elsewhere |
| No secrets in values or claims | credentials kept in git for good | done, `validate.sh` |
| Within the tenant's quota | one tenant using up a cluster or the budget | done, in the renderer and as a `ResourceQuota` on the cluster |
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
    permissions: { contents: read, packages: write, id-token: write }
    uses: <platform owner>/stonekey/.github/workflows/build.yml@main
```

It builds, pushes and signs the image. The tenant controls the source and the Dockerfile, not the build
steps. Because the signature belongs to the called workflow, a tenant's own workflow cannot produce one
that passes. A second workflow, `image-pr.yml`, can then open a pull request with the new image. It is separate so that a
Dockerfile never runs next to the right to write to the repository. Signing uses Cosign without a key, which works for private
repositories too. For each image digest the platform checks that:

- the source is the repository being deployed or the platform's own ([common images](kyverno.md#step-2-refuse)), on its default branch
- the platform's workflow built it, from this repository's `main`. No other version counts, so there is no list to keep, and
  a change to the workflow reaches every tenant at once
- it ran on GitHub's runners, not a machine the tenant controls

Third-party images are refused. Use the platform's own version ([common images](kyverno.md#step-2-refuse)). The same rule runs at admission (SK-6.3).

This proves where and how an image was built, not that its source is safe. An attacker who can merge to
the tenant's default branch still gets a valid image; onboarding can check that branch is protected.

While this repository is private, only repositories of the same owner can call the workflow. Tenants in other organisations
have to wait until it is public. It holds no secrets.

### New rules
A new rule warns first and has a date when it starts to block. Security rules can be **mandatory** and
block at once. Each rule says which it is.

### Secrets
A secret found in the input is rejected. Tenants supply one with a
[secret claim](../tenant/claims.md#secret), which only names it.

## Requests to the platform
Issues, each with a form, on the platform-owned repository:

- **Quota:** everyone gets a default. A pull request to [`quotas.yaml`](../../platform/inventory/quotas.yaml) gives one tenant another, with the reason.
- **Removing a service:** a missing or empty `.stonekey/` is an error, never a removal. A service that is gone from its repository
  keeps running, and the answer on the commit says so. An issue asks to remove it. The platform then opens a pull request in the deploy repository that
  deletes the service's folder on every cluster, its `.yaml` next to each `_tenant.yaml`, its folder on the hub, and the files of its buckets in `_buckets/` and its databases in `_databases/`. A database, and a bucket with files in it, stays ([data deletion](data-deletion.md)).

These name tenants and their limits. If this repository is public, they belong in a private one.

## After the copy
Validation can be wrong or out of date, so later layers check independently: the AppProject limits what
Argo CD applies for a tenant, namespaces enforce restricted Pod Security, and admission policy (SK-6.3)
repeats the policy checks. A rendered diff cannot prove an application works; that is for progressive
delivery, for example [Kargo](https://kargo.io), later.

## Production
Nobody on the platform team approves a deploy. The tenant decides by merging to its own repository, and the platform's
checks decide whether it is safe. The bot commits production by itself once, for the same commit:
- every check passes, and the images are [signed](image-trust.md). An image without a digest, or without our signature, stops it;
- it is healthy in acceptance.

Production regions then update one after another, in the order of the inventory. The workflow goes on as soon as
one is healthy, and stops if it isn't within 15 minutes. Nothing rolls back by itself: the old pods keep serving while
new ones fail to start, and the tenant is told.

**Healthy is one question to Argo CD on the hub:** are the service's applications in that region synced to this commit, and
healthy? That covers its setup on the hub and the cluster, its claims and the rollout of its pods, on every cluster, without access to any of them.
No answer counts as unhealthy.

**The workflow may only read Argo CD's applications on the hub,** nothing else. On GKE it signs in with GitHub's identity,
so no key is stored. A hub that GitHub can't reach, such as one on bare metal, needs it the other way round: Argo CD
reports to GitHub. Not built until there is one.

**What it doesn't see:** a version that starts and passes its health checks, but answers wrongly. That reaches every
region within minutes, unless someone stops it with a lock or by cancelling the run.

To stop production, the platform team [locks it](locks.md). A newer commit replaces one that is still waiting.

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
- **Argo CD deploys a tenant as `tenant-deployers:<namespace>`,** an identity with rights to that tenant's kinds in that namespace.
  A project set up wrongly then opens nothing. The setup itself, with those rights in it, comes from
  [an identity of its own](tenant-setups.md). Only the platform's own project is deployed with Argo CD's admin rights.
- There is no tenant list: onboarding is the App installation. The workflow passes the repository it
  fetched (`REPOSITORY`), and nothing in the repository can override it.
- The workflow also passes GitHub's repository ID, which a rename doesn't change. The first render records
  it on the tenant's Namespace in `clusters/_hub/<hub>/tenants/`:
  - **Renamed repository:** keeps its first folder, namespace and hostnames, so nothing moves.
  - **Another repository with a name already in use:** refused, so whoever registers an abandoned
    organisation name can't inherit its namespace and data.
  - **Last service removed:** the record stays and the name stays reserved. The platform frees it by
    deleting the file, after dealing with the data.

## Environments
Each environment is defined separately (`.stonekey/<service>/<env>/`). A change next to those folders affects all of
them: non-production first, then production.

## Decided
- **The first tenant is [`stonekey-example`](https://github.com/0xste/stonekey-example).** `tenant/example-service` here is for tests, and isn't delivered.
- **Two repositories for the platform:** the workflow and the renderer live here, the output in the deploy repository ([why](../decisions/0024-a-repository-for-what-runs.md)).
- **Until images are signed,** a digest from the tenant's own registry is accepted outside production, except on local clusters. Production waits.
- **No approval by the platform team,** in any environment.
- **A failed deploy** shows as a status on the tenant's commit, with the reason.
- **Rolling back** is reverting the commit in the tenant's repository.
- **Tenants see their applications** in Argo CD, with the access levels from their `CODEOWNERS`.

## Building it
Each step is its own PR and is useful by itself:
1. **Non-production.** A change to a service is checked and committed to the deploy repository. **Built:**
   `stonekey deliver`. Outside production a missing signature is only reported. An image without a digest fails the check.
2. **Check the signature** of every image before production. Outside production a missing one is only reported. **Built.**
3. **Production,** one region at a time, with the check in Argo CD: `stonekey deliver rollout`. **Built, not connected:** the workflow
   runs it once there is a production hub that GitHub may ask.
4. **Tenants in other repositories,** through a GitHub App, which the owner creates. **Built** for public ones and local clusters: [delivery on GitHub](github-delivery.md).

## Keep in mind
- The deploy repository shows every tenant's settings, and it is public. It becomes private before a real tenant comes, or they agree.
