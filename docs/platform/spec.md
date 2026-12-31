# Specification

What Stonekey has to do, as numbered requirements. Each item has a status and points at where it's implemented. **Implemented** means built and covered by a test in this repo. **Partial** means built for the local reference platform but not for a real target, or built with a known gap. **Planned** means designed but not built.

How the pieces fit together is in [README.md](README.md). Geographic placement and routing have their own page: [geo.md](geo.md).

## Principles

These shape every item below.

- **Intent, not implementation.** A field says *what* a service needs (`retentionDays: 30`), never *how* (no raw Terraform, IAM or provider passthrough).
- **The pull request is the only gate.** A supported declaration that passes validation reconciles automatically on merge, with no manual platform step. Exceptions and emergency access need explicit approval.
- **Paved road, then supported configuration, then approved exception.** If the paved road falls short of a normal requirement, fix the offering. A real departure records its reason, scope and owner, and repeated exceptions shape what the platform supports next.
- **Fewest tools, least custom code.** Prefer standards (Kubernetes APIs, Helm, Gateway API, Crossplane, Argo CD) over new abstractions.
- **Data locality and recovery from the start.** Be explicit about where data, replicas and backups live and where recovery may happen. Recovery follows the same locality rules as normal operation.
- **Triage without being an infrastructure expert, and without admin.** Generated configuration, reconciliation state and pending dependencies are inspectable. Normal production work needs no admin rights.
- **Management is separate from operations.** Tenant workloads keep serving when the management plane is down, and the management plane can be rebuilt without the failed cluster.

## SK-1 Declarative services

| ID | Requirement | Status | Where |
| --- | --- | --- | --- |
| SK-1.1 | A team deploys a service with a small values file. The platform's `workload` chart produces the Deployment, Service, ServiceAccount, PDB, HPA, HTTPRoute and DNS records. Teams never run `helm install`. | Implemented (Deployment only, see SK-1.6) | `charts/workload/` |
| SK-1.2 | Hardened availability defaults: at least 2 replicas unless `availability.allowSingleReplica`; PDB `maxUnavailable: 1` (a percentage `minAvailable` of 51% blocks every drain at 2 replicas); zone then node topology spread with `ScheduleAnyway`; rolling updates with `maxUnavailable: 0`. | Implemented | `charts/workload/values.yaml`, `templates/_helpers.tpl` (render-time validation) |
| SK-1.3 | Hardened security defaults: non-root UID/GID 2000, `seccompProfile: RuntimeDefault`, read-only root filesystem with an `emptyDir` at `/tmp` plus `writablePaths`, all capabilities dropped, no privilege escalation, ServiceAccount token automount off. | Implemented | `charts/workload/values.yaml` |
| SK-1.4 | Probes and shutdown: startup, liveness and readiness probes; a `preStop` sleep before SIGTERM; CPU requests required. | Implemented | `charts/workload/values.yaml` |
| SK-1.5 | One base chart with a target overlay per deployment target: `eks` (AWS), `gke` (Google Cloud) and `rke2` (self-hosted). The chart defaults are the shared base and each overlay holds only its deltas (registry, pull secrets, DNS); the platform Gateway `parentRefs` are a chart default. `local` is the test-harness overlay for local KIND clusters (provider `kind`), not a deployment target. The platform picks the overlay from the cluster, never the team. | Implemented (rendered and unit-tested; only `local` runs locally) | `platform/targets/`, `platform/inventory/clusters.yaml`, `platform/targets/tests/` |
| SK-1.6 | Workload types `statefulset`, `job` and `cronjob`. | Planned | They fail the render with "not implemented yet" |
| SK-1.7 | Telemetry: the chart injects OTel settings pointing at a node-local collector. | Implemented locally | Chart injects `OTEL_*`; the collector is `platform/hub/addons/telemetry-collector.yaml` |
| SK-1.8 | Invalid declarations fail at render time with an actionable message, before anything is committed. | Implemented | `charts/workload/templates/_helpers.tpl`, `charts/workload/tests/` |
| SK-1.9 | Provider differences stay in the platform. Each inventory cluster names its `provider` (`eks`, `gke`, `rke2`, `kind`), `target` and `storage` (`s3`, `gcs`, `s3-compatible`). The same tenant values and claims render for every provider with no tenant change, and per-cluster facts such as the ingress address (`dnsTarget`) come from the inventory. | Implemented | `platform/inventory/clusters.yaml`, `platform/render/stonekey-render.sh`, `platform/render/tests/render.bats` |

## SK-2 Rendered manifests and GitOps

| ID | Requirement | Status | Where |
| --- | --- | --- | --- |
| SK-2.1 | Tenant repo layout: `catalog-info.yaml` (name and repository), `deploy/base/`, `deploy/env/<env>/`, `deploy/env/<env>/<region>/`, each with `values.yaml` and optional `claims/`. Region folders only override. | Implemented | `tenant/example-service/`, `platform/render/stonekey-render.sh` |
| SK-2.2 | The platform renders the chart into plain manifests and commits them to a GitOps repo. No HelmRelease objects, no rendered artifacts in a registry: per-environment output differs, and git gives a line-level audit trail and break-glass with ordinary tooling. | Implemented | `platform/render/stonekey-render.sh` |
| SK-2.3 | Values precedence, later wins: chart defaults, target overlay, base, env, env/region, platform identity. The identity layer (`global.env`, `global.region` and `global.regions` (logical), `global.providerRegion`, `global.placementMode`, `global.regionalUnlock`, `global.domain`, `global.geo`, `global.imageRegistry` from the target, `fullnameOverride`, and `dns.target` from the cluster's inventory `dnsTarget`) comes last, so tenants can't change where they run or what their objects are called. | Implemented | `platform/render/stonekey-render.sh`, `platform/render/tests/render.bats` |
| SK-2.4 | GitOps layout `clusters/<provider>/<env>/<region>/<cluster>/<org>/<repo>/<service>/`, with claims in a `claims/` subfolder, per-cluster platform state in `_cluster/`, and hub tenancy in `clusters/_hub/<hub>/`. Teams never name a cluster; the platform can rebalance by editing the inventory and re-rendering. | Implemented | `platform/render/stonekey-render.sh`, `platform/bootstrap/root-apps.yaml` |
| SK-2.5 | Only the render bot commits to the GitOps repo. Humans change it only through break-glass review. | Implemented locally (pre-commit hook). On GitHub the output is in the deploy repository, where only the `tenants` workflow's key can push | `local/scripts/gitops-init.sh`, `.github/workflows/tenants.yml` |
| SK-2.6 | Tenancy and RBAC are generated, never hand-written, from the repository `<org>/<repo>`: one namespace `<org>--<repo>`, which no other repository can produce. There is a restricted-PSS Namespace per tenant on each workload cluster, closed to other tenants and the internet ([network-isolation.md](network-isolation.md)) and with a quota ([quotas.yaml](../../platform/inventory/quotas.yaml)), and on the hub two AppProjects per tenant. Workloads: only its namespace on its workload clusters, no cluster-scoped resources, and no ResourceQuota, LimitRange, NetworkPolicy, Role or RoleBinding. Claims: only the platform's claim APIs, in its namespace on the hub. | Implemented | `platform/render/stonekey-render.sh` |
| SK-2.7 | Every service folder records how it was produced: cluster, placement, chart version, the service's and the platform's commit, and the values layers in order (`RENDER_INFO`). | Implemented | `platform/render/stonekey-render.sh` |
| SK-2.8 | A commit reconciles within seconds: commit-triggered refresh, with polling as the fallback. | Implemented locally (post-commit hook, about 2 s measured); a webhook on a real repo is planned | `local/scripts/hooks/post-commit`, `local/scripts/e2e.sh` |
| SK-2.9 | Drift is reverted: automated sync with prune and self-heal on every Application. | Implemented | `platform/bootstrap/root-apps.yaml`, `local/scripts/e2e.sh` |
| SK-2.10 | Rendering can be limited to some providers (`PROVIDERS=kind`) without touching other providers' output, and still fails on a region nothing in the inventory can host. | Implemented | `platform/render/stonekey-render.sh`, `platform/render/tests/render.bats` |
| SK-2.11 | The same renderer writes either to a separate bot-only GitOps repo (local `build/gitops/`) or into a checkout that something else commits (`GITOPS_MODE=monorepo`, the deploy repository in CI), with the same layout. | Implemented (in CI: the example service, outside production) | `platform/render/stonekey-render.sh`, `platform/render/tests/render.bats` |
| SK-2.12 | This repo is split by audience. `tenant/` is the contract service teams build against (the workload chart, claim APIs, draft claim schemas, an example service repo), and a change there is a tenant-facing API change. `platform/` is what the platform team operates (inventory, target overlays, renderer, bootstrap, hub and workload platform layers), and changes there never require a service repo change. `local/` is the laptop rig both sides use (KIND configs, local values, emulators, edge, images, scripts) and never ships to a real target. | Implemented | `tenant/`, `platform/`, `local/`, [tenant guide](../tenant/README.md) |
| SK-2.13 | A `LOCK` file stops tenant deploys below it: its environment is held, the others go ahead, and the run fails naming the lock. | Implemented ([design](locks.md)) | `platform/render/`, `platform/render/tests/locks.bats` |

## SK-3 Infrastructure claims

| ID | Requirement | Status | Where |
| --- | --- | --- | --- |
| SK-3.1 | Teams declare external infrastructure as namespaced claims against a platform-owned, versioned schema. The platform owns the reconciliation and the provider; teams never see them. | Implemented | `capabilities/`, and for Secret `tenant/apis/` (schema) and `platform/hub/crossplane/xrds/` (composition) |
| SK-3.2 | Framework: Crossplane v2 namespaced XRDs (`apiextensions.crossplane.io/v2`, `scope: Namespaced`, no separate claim kind) with function pipelines (`function-environment-configs`, `function-go-templating`, `function-auto-ready`), all pinned. | Implemented | `platform/hub/crossplane/packages/packages.yaml` |
| SK-3.3 | Claims reconcile on the management cluster. Each hub claim is named `<cluster>--<logical>` and labelled with cluster, logical name, tenant, provider and storage, all set by the renderer and never by the tenant. The bucket behind it is a separate object, `StoredBucket`, that no cluster owns ([why](moving-buckets.md)). Each composition picks the target cluster's EnvironmentConfig by label and fails if the cluster's storage doesn't match its own. | Implemented | `platform/render/stonekey-render.sh`, `capabilities/bucket/` |
| SK-3.4 | Outputs reach the workload: the composition delivers a ConfigMap into the tenant namespace on the workload cluster through provider-kubernetes, and the chart consumes it with `envFrom`. | Implemented | `capabilities/bucket/`, `local/scripts/e2e.sh` |
| SK-3.5 | Claims are tested without a cluster: `crossplane render` and `crossplane resource validate` against fixtures, including invalid claims and missing environment data. | Implemented | `platform/hub/crossplane/tests/crossplane-check.sh`, `platform/hub/crossplane/tests/` |
| SK-3.6 | Kafka topics as a claim: teams declare topics they produce and consume; the platform handles topics, clients, ACLs and credentials. | Planned | Draft schema in `tenant/crds/kafka-topic/spec.yaml` |
| SK-3.7 | Secrets as a claim: it names the keys, the values are entered in OpenBao, and only the claiming service can read them, per environment and cluster, as files in its memory. | Implemented locally ([design](secrets.md)) | `tenant/apis/secret/`, `platform/hub/crossplane/xrds/secret/`, `local/scripts/tenant-e2e.sh` |

## SK-4 Buckets

| ID | Requirement | Status | Where |
| --- | --- | --- | --- |
| SK-4.1 | A team declares a logical bucket name, optionally `spec.lifecycle.retentionDays` (1 to 3650). Unknown fields are rejected. Only the platform's claim APIs are accepted, and a team can't choose the composition. Only the name and spec reach the hub. A service may have many buckets. | Implemented | `capabilities/bucket/definition.yaml`, `platform/render/stonekey-render.sh` |
| SK-4.2 | Physical name `<namespace>-<logical>` (lowercased, `google` replaced, cut to 54 characters, S3 and GCS reserved prefixes guarded with `sk-`) plus the first 8 hex characters of `sha256(<provider>/<env>/<logical region>/<namespace>/<logical>)`. Deterministic, collision-free across providers, environments and regions, and independent of the cluster. It is also the bucket's ID on the hub. | Implemented | `capabilities/bucket/`, `platform/hub/crossplane/tests/` |
| SK-4.3 | Sticky names: a bucket that has a file in the GitOps repo keeps its name, so changing the convention never renames or replaces it. | Implemented | `platform/render/stonekey-render.sh` |
| SK-4.4 | The physical name is surfaced in `status.bucketName` and delivered as ConfigMap `<logical>-bucket` with `BUCKET_NAME`, `STORAGE_PROVIDER` and `BUCKET_REGION` (the provider's real region), plus `AWS_REGION` and, when the storage has a custom endpoint, `AWS_ENDPOINT_URL` for `s3` and `s3-compatible`. | Implemented | `capabilities/bucket/` |
| SK-4.5 | Ownership tags: environment, namespace, logical name, managed-by. | Partial | Tags on `s3`, labels on `gcs`; none on `s3-compatible` (Garage has no bucket tagging). Service and team tags need the owning service passed into the claim |
| SK-4.6 | Environment-aware lifecycle defaults: short retention in preproduction, configurable in production. | Planned | Today no expiry is set unless the tenant sets `retentionDays` |
| SK-4.7 | Access binding: the platform grants the service's workload identity read/write on its bucket. No IAM authoring by teams. | Partial | Built for `s3`, with refusals tested on the AWS emulator, and `gcs`, checked offline only ([design](claims-next.md)). Per provider: IAM (EKS Pod Identity), Workload Identity (GKE), per-site credentials (RKE2). |
| SK-4.8 | Public access blocked, encryption set explicitly, and in production old versions kept for 30 days. No tenant setting. | Implemented (`s3` runs locally; `gcs` render and schema only; none of it on `s3-compatible`, where Garage has no such settings) | `capabilities/bucket/` |
| SK-4.9 | Removing a claim deletes the bucket only if it is empty, in every environment. A full one stays until the platform team empties it ([why, and what is next](data-deletion.md)). | Implemented | `capabilities/bucket/` |
| SK-4.10 | One Bucket API, one composition per storage behind it: `stored-bucket-s3` (S3), `stored-bucket-s3-compatible` (an S3-compatible store such as Garage, MinIO or Ceph RGW; no tags, the store's single region) and `stored-bucket-gcs` (GCS, uniform access and public access prevention). | Implemented (`s3` and `s3-compatible` run locally; `gcs` render and schema only) | `capabilities/bucket/`, `platform/hub/crossplane/tests/` |

## SK-5 Geography

Covered in [geo.md](geo.md). Regions are logical (`us-east`, `eu-central`, `eu-west`), one vocabulary across providers, mapped to each provider's real region in the registry. SK-5.1 placement is global by default, SK-5.2 opting out needs a recorded reason, SK-5.3 a platform-owned region registry, SK-5.4 regional and global hostnames, SK-5.5 strict routing by geography with failover only when unhealthy, SK-5.6 active/active production.

## SK-6 Platform plane

| ID | Requirement | Status | Where |
| --- | --- | --- | --- |
| SK-6.1 | A management cluster (hub) runs Argo CD, Crossplane and their providers (locally, AWS Emulator and Garage run next to the clusters). Workload clusters run only what must sit in their request or admission path. | Implemented locally | `local/kind/mgmt.yaml`, `local/values/`, `platform/bootstrap/` |
| SK-6.2 | Workload clusters have a tainted platform node pool for platform components; tenant pods land only on tenant nodes. | Implemented locally | `local/kind/workload.yaml`, `platform/workload/`, `local/scripts/e2e.sh` |
| SK-6.3 | Admission and mutation policy (Kyverno), event-driven autoscaling (KEDA) and a node-local OTel agent, on platform nodes. The same policies run at render time. | Partial | Kyverno refuses changes to platform-owned objects and unsigned images ([kyverno.md](kyverno.md)), and the collector runs, both locally. KEDA and render-time policies are planned |
| SK-6.4 | Clusters register with the hub by labels (env, region, provider, role), and ApplicationSets install platform components and tenant output by label. | Implemented locally | `local/scripts/register-cluster.sh`, `platform/bootstrap/root-apps.yaml` |
| SK-6.5 | Workload clusters declared as objects, created by Crossplane ([gitops-bridge.md](gitops-bridge.md)). | Planned | |
