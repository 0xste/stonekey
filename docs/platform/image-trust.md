# Spec: only run images we can vouch for

Status: **agreed, partly built.** The tenants' build signs with Cosign (not run on GitHub yet), and clusters refuse unsigned tenant
images in production and on KIND ([Kyverno](kyverno.md)). Copies and scans of other people's images are not built.

## Goal
A cluster runs an image only if the platform built it or checked it. That covers tenants' images and other people's, such
as Grafana.

## Today
Images are pinned to exact versions, and tenants' images to a digest. In tenants' namespaces Kyverno checks who built an image.
Nothing checks the platform's own images.

Signatures found on the images we use or plan to use (December 2026):

| Found | Not found |
| --- | --- |
| Argo CD, Envoy Gateway, Kyverno, Dex, OpenTelemetry Collector | Grafana, Loki, Tempo, Mimir, Crossplane and its providers |

OpenBao and KEDA publish something next to their images that still has to be looked at.

## Proposal: other people's images
Nobody can check a signature that isn't there, so we take our own copy and sign that:
1. A file in this repo lists each image, with its version and digest. Dependabot proposes updates.
2. A workflow copies it to our registry, checks the maker's signature if there is one, scans it with two scanners, and
   **signs our copy**. The signature means "the platform chose this exact image", not "Grafana made it".
3. Clusters pull only our copy, and refuse anything without a signature from our build or copy workflow
   (Kyverno).

This also ends the failed Crossplane downloads that break CI, because its packages are copied too.

## Proposal: signing while the repositories are private

| Way to sign | Cost | Catch |
| --- | --- | --- |
| GitHub's own | Public repository or Enterprise plan | Not available today |
| **Cosign without a key** | Free | Repository and workflow names go into a [public log](https://github.blog/security/supply-chain-security/safeguard-container-signing-capability-actions/), for good |
| Cosign with our own key | Free | A key to guard. Tenants build in their own repositories, which must never hold it |

**Cosign without a key.** It gives the same proof as GitHub's own, works for tenants' builds, and allows
production deploys before anything is public.

## Decided
- **Names in the public log are fine for this repository.** Only repository and workflow names appear there, no code and no
  image. Each private tenant has to agree before it builds.

- **A known serious problem blocks a new version** of someone else's image. On one already running it only reports.
- **Two scanners, not one:** [Trivy](https://github.com/aquasecurity/trivy) and [Grype](https://github.com/anchore/grype),
  because each misses things the other finds. If either finds a serious problem, the new version is blocked.
- **Running images are scanned again every day,** because problems are often found after an image ships.
  [How](image-scanning.md).
- **Copies live in GitHub's registry,** next to the tenants' images.

## Done when
On a local cluster with Kyverno, our copy of Grafana starts, the original is refused, and so is a tenant image built outside
the platform's workflow. An image with a known serious problem is not copied, whichever scanner finds it.
