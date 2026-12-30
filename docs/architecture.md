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
| **A kind of storage** | A composition in `capabilities/bucket/stored-bucket/`, its provider in `packages.yaml`, how a service gets access (`capabilities/bucket/composition.yaml`), its address and name in `stonekey-render.sh` and `publish-platform.sh`, and its safety rules in `crossplane-check.sh` | The claim |
| **A kind of claim** | `capabilities/<name>/` ([the form](platform/capabilities.md)), its providers and kinds in `packages.yaml`, a health check in `argocd-values.yaml`, tests | The allowlist, projects and validation: they read `capabilities/` and `tenant/apis/` |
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
