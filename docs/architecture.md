# Architecture

How the platform is put together, the rules that keep it easy to change, and what to touch for each kind of change. What runs where is in
[in-cluster.md](platform/in-cluster.md), and why we chose it in [decisions](decisions/README.md).

## Goals
1. **A tenant says what it needs, not where it runs.** The same files work on every cloud and on bare metal.
2. **A new cloud, region or cluster is data,** not a code change.
3. **Everything comes from git,** so a cluster or a hub can be built again.
4. **One tenant can't harm another,** and no single mistake opens a door.
5. **A laptop runs the same thing,** so most of it can be tried without a cloud.

## The parts
```
tenant's repository: values, claims, CODEOWNERS
   |  renderer: + inventory, target, chart
   v
GitOps repo  <---  publish: the platform's own files
   |  Argo CD, on the hub
   v
hub objects, and every workload cluster
   |  Crossplane, on the hub
   v
the cloud, and what it made handed back to the service's cluster
```
Each part only knows the ones above it. Tenants never see a cluster, and clusters never see a tenant's repository.

## Rules
"Held by" is what fails when the rule is broken.

| Rule | Held by |
| --- | --- |
| Nothing in the scripts depends on a provider's name. Differences live in `platform/inventory/`, `platform/targets/` and one composition per storage | architecture test 1. Exceptions in the code: the AWS role's link to a pod, and each storage's address |
| A tenant's files and the claims name no cloud | architecture test 2 |
| What the platform sets, a tenant can't override | architecture test 3 |
| What is made for a laptop never reaches a real cluster | architecture test 4 |
| Every version is exact, and everything installed comes from our repository or a pinned chart | architecture test 5 |
| A hub depends on the clusters it serves, not on the cloud it runs in, so it can be rebuilt in another one | architecture test 7 |
| When a check can't answer, the answer is no | architecture test 6, and the tenant test on a cluster |
| A tenant changes only its own space, on the hub too | `render.bats`, and real attacks in the tenant test |
| A claim is the permission: claiming a bucket or a secret is what lets a service use it | `make test-crossplane`, and the tenant test |
| A bucket belongs to a tenant, not to a cluster | `buckets.bats`, and the tenant test |
| Everything is checked before anything is written | `render.bats`, `publish.bats` |

**Not true yet:** rendering and publishing still read `local/`, for clusters on a laptop and what a real hub [lacks](platform/gitops-bridge.md). And a hub other than the local one has never run.
That is the [next step](platform/gitops-bridge.md).

## To add...
| | Touch | You shouldn't need to touch |
| --- | --- | --- |
| **A region** | `regions.yaml`, then a cluster there. Do both at once: a global service can't render for a region without a cluster | Anything else |
| **A cluster** | A row in `clusters.yaml`, then `make up CLUSTER=<name>` and render each service again | The renderer |
| **A cloud** | Its clusters, regions and domains in the inventory, and a file in `platform/targets/` with tests. Joining a real one to the hub [isn't built](platform/gitops-bridge.md) | The chart, claims, tenants' files |
| **A kind of storage** | A composition in `claims/bucket/stored-bucket/`, its provider in `packages.yaml`, how a service gets access (`claims/bucket/composition.yaml`), its address and name in `cli/internal/render/` and `publish-platform.sh`, and its safety rules in `crossplane-check.sh` | The claim |
| **A kind of claim** | `claims/<name>/` ([the form](platform/claims.md)), its providers and kinds in `packages.yaml`, a health check in `argocd-values.yaml`, tests | The allowlist, projects and validation: they read `claims/` |
| **An add-on** | One file in `platform/hub/addons/`. It goes to every cluster, unless it asks for a `without-<name>` label | Scripts |
| **A policy** | One file in `platform/workload/policies/`, and a good and a bad case in `platform/policy-tests/` | |
| **A decision** | A page in [decisions](decisions/README.md), and a test if it is easy to break by accident | |

## Architecture tests
Most tests check that something works. These check that a decision still holds. They are in `platform/render/tests/architecture.bats` and run
with `make test-render`. They find their own inputs, compare two fresh outputs instead of a stored one, and fail when they find nothing to
check. So a new cluster, claim or policy is covered without touching them.

**When one fails,** it prints the rule, the reason and what to do. Then one of two things is true:
1. **The change is wrong.** Fix the change. This is the usual case.
2. **The decision is out of date.** Change the decision, this page and the test in the same PR, and say so in its description.

Don't add an exception just to get past one. An exception needs a reason, and has to go when it is no longer needed.

**Add one** only for a rule that is written down, expensive to break and easy to break by accident. Break the rule on purpose once, and see it
fail.

## Layout

The repo is split by who it's for:

- **`tenant/` is the contract.** With `charts/` and `claims/`, it's what service teams build against: the chart values, the claim APIs and a reference service repo. A change here is a tenant-facing API change and is reviewed as one.
- **`platform/` is run by the platform team.** It covers inventory, target overlays, the renderer and what Argo CD applies to the hub and to workload clusters. Teams read it but never change it, and service repos don't change when it does.
- **`local/` is the laptop rig.** It's the KIND clusters, emulators, local edge and scripts that both sides use to run the whole flow locally. Nothing in it ships to a real target.

| Path | What it holds |
| --- | --- |
| `charts/workload/` | The workload Helm chart, the only [approved one](../charts/README.md) so far ([values reference](../charts/workload/README.md)) |
| `claims/` | What a service can ask for, one folder each: Bucket and Secret ([the form](platform/claims.md)) |
| `tenant/example-service/` | A complete service repo ([README](../tenant/example-service/README.md)) |
| `platform/inventory/` | `clusters.yaml` (clusters with their provider, target, storage and DNS target) and `regions.yaml` (logical regions, provider mapping, domains, geo routing) |
| `platform/targets/` | Target overlays `eks`, `gke`, `rke2` and `local`, with their tests |
| `cli/` | The `stonekey` command: renders, checks, delivers and reviews services, and publishes the platform. It has [its own versions](../cli/README.md) |
| `platform/render/` | `stonekey.sh`, which runs the CLI version in `cli-version`, and its tests |
| `platform/bootstrap/` | The root Applications and ApplicationSets on the hub |
| `platform/hub/` | What the hub runs: Crossplane packages, provider configs, compositions and their tests, add-on ApplicationSets |
| `platform/workload/` | What every workload cluster runs on its platform nodes (gateway, Kyverno policies, the traffic map's sign-in, the Postgres operator's rights) |
| `local/kind/` | KIND configs for the hub and the workload clusters |
| `local/values/` | Argo CD and Crossplane Helm values for the local hub |
| `local/manifests/` | The local git-server that serves `build/gitops/` to the hub |
| `local/images/` | git-server and AWS Emulator images |
| `local/emulators/` | Dex and OpenBao, on the local hub |
| `local/storage/` | AWS Emulator and Garage, the local stand-ins for storage, next to the clusters |
| `local/edge/` | The local geo edge (Envoy) |
| `local/scripts/` | Cluster registration, registry, GitOps repo setup, image builds, end-to-end and geo tests |
| `docs/` | [Tenant guide](tenant/README.md) and [platform docs](platform/README.md) |
| `build/` | Generated locally, gitignored (`build/gitops/` is what the local hub deploys. What GitHub renders is in [`stonekey-deploy`](https://github.com/0xste/stonekey-deploy)) |

## Targets

| Target | Overlay | What it is |
| --- | --- | --- |
| `eks` | `platform/targets/eks.yaml` | Managed Kubernetes on AWS. Buckets on S3, external-dns with Route 53 geolocation records. |
| `gke` | `platform/targets/gke.yaml` | Managed Kubernetes on Google Cloud. Buckets on GCS, regional DNS records only (`dns.geoProvider: none`). |
| `rke2` | `platform/targets/rke2.yaml` | Self-hosted Kubernetes (RKE2 or similar). Buckets on the site's S3-compatible store, no managed DNS. |
| `local` | `platform/targets/local.yaml` | The local KIND harness (provider `kind`), **not a deployment target**. |

Each overlay holds only what differs from the chart defaults in `charts/workload/values.yaml`. Real clusters are rendered for review and diff; only `kind` clusters are synced locally. A kind cluster uses the `local` target and mimics EKS or RKE2 through its `storage` in the inventory: `s3` uses AWS Emulator, `s3-compatible` uses Garage. GKE is checked offline only (render and schema validation).
