# Spec: policies with Kyverno

Status: **steps 1 and 2 built.** Changes to platform-owned objects are refused, and so are unsigned images, in production and on local clusters.

| Step | State |
| --- | --- |
| Kyverno and the first policies, report-only | built |
| The renderer checks the same policies | not built |
| Blocking | built: `platform-owned`, `tenant-limits`, `tenant-names` and `tenant-roles` everywhere, unsigned images in production and on KIND |
| Exceptions with an end date | not built |
| Signature checks | built |

## Goal
A cluster refuses what the platform doesn't allow, even if it got past the renderer.

## Today
The renderer validates its output, Argo CD projects limit each tenant to its namespace, and tenant
namespaces enforce the `restricted` Pod Security level. Kyverno refuses a change to a platform-owned object, and an
image our build didn't sign ([where](#step-2-refuse)).

## Proposal
- Kyverno on every workload cluster, on the platform nodes, as an add-on like Envoy Gateway.
- The policies live in one folder. The renderer checks its output against the same files with the Kyverno
  CLI, so a team sees the failure in its pull request instead of on the cluster.
- Start in report-only mode, fix what shows up, then block.
- Only the current policy kinds (`ValidatingPolicy`, `ImageValidatingPolicy`). Kyverno 1.20 no longer runs
  the older `ClusterPolicy` ([migration guide](https://kyverno.io/docs/guides/migration-to-cel/)).

First policies: images pinned by digest; no change to platform-owned objects in tenant namespaces.

## Step 1, as built
- **Kyverno** 1.20.0, from `platform/hub/addons/kyverno.yaml`. Only the parts that check and report are on.
- **Policies** in `platform/workload/policies/`, for namespaces with the `stonekey.xyz/tenant` label only.
- **Reports:** `kubectl --context <cluster> -n <namespace> get policyreports`.
- **Tests:** `make test-policies` offline, and one bad object per policy in `make test`.

| Policy | What it finds |
| --- | --- |
| `image-digest` | an image without a digest. Where unsigned images are refused, `image-build` refuses it too |
| `spread`, refuses | in production, a service whose copies may run on one machine. Not jobs, and not on KIND |
| `image-build`, refuses | an image our build didn't sign, from any repository, except where they are only reported |
| `image-signature`, one per tenant, refuses in production | an image our build didn't make from the tenant's repository or the platform's |
| `tenant-limits`, refuses | limits on a service's requests that are above the platform's, or any other setting of the gateway |
| `tenant-names`, refuses | a hostname or DNS record that isn't of the tenant's own namespace, or a route without one, which would get everyone's traffic |
| `tenant-roles`, refuses | a cloud role named on a service's account. Its access comes from its claims |
| `platform-owned`, refuses | a tenant's deploy that creates or changes a quota, limit range, network policy, role, role binding, or a ConfigMap labelled `stonekey.xyz/managed-by` |

**If Kyverno is down,** the rule under Decided already applies, even in report-only mode. In tenant namespaces it
also stops new or changed Deployments, ConfigMaps and the platform-owned kinds above until Kyverno is back.

Known limits, to settle before blocking:
- **`platform-owned` only sees changes made through Argo CD,** which is a tenant's only way in. Argo CD and
  Crossplane now sign in under their own names, so the policy could go by user instead.

## Step 2: refuse
Status: **built,** and never tried on a real cluster. Unsigned images are refused in production and on local clusters.
Elsewhere they are reported, until a real cluster has run a signed one.

**Which of the two** is up to the renderer. It writes the tenant's own policy to refuse or to report, and says the same in
the namespace's label `stonekey.xyz/unsigned-images`. `image-build` refuses in every tenant namespace that isn't labelled
`reported`, so one without the label is not left open.

**The rule:** in a tenant's namespace, every container's image has a digest and a signature from the platform's build
workflow, made for that tenant's own repository or for the platform's. This covers init and debug containers too.

**How:** one small policy per tenant, a `NamespacedImageValidatingPolicy` in its namespace, written by the renderer next to
the rest of the tenant's setup. It has to be one each, because Kyverno only accepts a fixed repository name. A tenant's
Argo CD project doesn't allow policies, so a tenant can't change its own. One policy for the whole cluster, `image-build`,
checks the signature without the repository, so a namespace whose own policy is missing isn't left open.

**Tried on a local cluster** with a really signed image (Argo CD's): the right repository was allowed, in 5 seconds the
first time and at once after that. An image from another repository and an unsigned one were refused, with the reason.

**What Kyverno can't check:** that the build ran on GitHub's own machines. It knows five fields of the certificate, and
that isn't one of them. Delivery does check it, so the gap is an image built on a tenant's own machine that also got
around delivery.

| # | Question | Agreed |
| --- | --- | --- |
| 1 | Where does it refuse? | Production first. Elsewhere it reports, as delivery does, until builds are signed on GitHub. Then everywhere. |
| 2 | The registry or Kyverno's check can't be reached: do new pods start? | No, as decided below for Kyverno being down. Running pods carry on, and Kyverno remembers a good answer for an hour. The cost: during a long outage, a pod that restarts elsewhere stays down. |
| 3 | A tenant wants to run someone else's image, such as nginx? | They use the platform's own version of it (below), as it is or as a base for theirs. The maker's image is refused. |
| 4 | Do we still need `image-registry`, which only allowed the platform's registry? | No, it is removed. The signature says who built the image, which is what the registry was standing in for. |
| 5 | Does `platform-owned` refuse too? | Yes, everywhere and at once. It needs nothing from GitHub. |
| 6 | How do local clusters pass, without GitHub's signatures? | A key made on the machine signs the example image in the local registry. Only KIND clusters trust it. |

**The platform's own version of common images,** nginx first. Each is a folder in `platform/images/` with a Dockerfile that
starts from the maker's image by digest. The same build workflow builds and signs it, for this repository. A provenance
record next to the image says which commit and which original it came from. The [image rules](image-trust.md) for scanning
and for updates apply to it too.

**Order,** each its own PR:
1. `platform-owned` refuses. **Built.**
2. The signature policy, reporting only. The renderer always writes it with the namespace. **Built,**
   with the [local key](local.md#registry).
3. It refuses, as answered in 1, with three Kyverno replicas on real clusters. **Built.**
4. The platform's own nginx, with its provenance. It doesn't depend on the others. **Built,** not run on GitHub yet, and
   not scanned.

**Found out:** Kyverno reads a signature over plain HTTP only from a private IP address or a `*.localhost` name, so the
local registry has a fixed address. It looks an unsigned image up again at every check and remembers only a good answer, so
images left on a public registry soon hit its limit. **To find out before the first real production
cluster:** which credential it reads private images with. Without one it refuses every private image there.

## Decided
- **If Kyverno is down,** new pods are refused in tenant namespaces and allowed in platform ones, so the
  cluster can repair itself. Running pods are not affected.
- **Never scale Kyverno to zero.** It then removes its own rules and lets everything in. A crash or a restart keeps them, and
  tenants' new pods are refused until it is back. Tried on a local cluster; Argo CD scales it up again by itself.
- **Exceptions** are rare and need strong reasoning. Each is a file in this repo, approved by the platform
  team, for one service and one policy. It says why the service can't comply, what the risk is, and when it
  ends. After that date the policy applies again.
- **Policies only refuse,** for now. They don't change objects, which would then no longer match git.
- **Kyverno is the default** for policies, over the basic ones built into Kubernetes: it can check image
  signatures, and the renderer can run the same policies.

## Done when
The cluster test applies one bad object per policy and each is refused, the example service still deploys,
and the renderer refuses the same objects. With Kyverno stopped, a tenant pod is refused and a platform pod
starts. An exception past its end date no longer works.
