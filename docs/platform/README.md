# How Stonekey works

Stonekey turns a small declaration in a service repo into running workloads and cloud resources on every cluster the service belongs on. Teams write values and claims against the contract in `tenant/`. The platform owns everything from rendering onward, from `platform/`. The laptop rig in `local/` runs the same flow on KIND for both sides. The team-facing view is the [tenant guide](../tenant/README.md). The requirements are in [spec.md](spec.md); geography has its own page, [geo.md](geo.md).

## The process end to end

```mermaid
flowchart LR
  subgraph svc["Service repo (team-owned)"]
    vals[".stonekey/&lt;service&gt;/values.yaml<br/>and the same in &lt;env&gt;/ and &lt;env&gt;/&lt;region&gt;/"]
    claims["claims/*.yaml in those folders"]
  end
  subgraph contract["tenant/ (the contract)"]
    chart["charts/workload"]
    apis["claims"]
  end
  subgraph platform["platform/ (platform-operated)"]
    inv["platform/inventory/clusters.yaml + regions.yaml"]
    targets["platform/targets"]
    render["platform/render/stonekey-render.sh"]
    layer["platform/hub, platform/workload"]
  end
  gitops[("GitOps repo<br/>bot commits only")]
  subgraph hub["Management cluster (hub)"]
    argo["Argo CD<br/>ApplicationSets by cluster label"]
    xr["Claims"]
    xp["Crossplane + provider-kubernetes"]
  end
  subgraph wl["Workload cluster"]
    work["Deployment, Service, PDB,<br/>HTTPRoute, ..."]
    cm["ConfigMap &lt;name&gt;-bucket"]
  end
  cloud[("Object storage: S3, GCS or S3-compatible<br/>(AWS Emulator or Garage locally)")]

  vals --> render
  claims --> render
  inv --> render
  chart --> render
  targets --> render
  render -->|commit as stonekey-bot| gitops
  layer -->|publish| gitops
  apis -->|publish| gitops
  gitops --> argo
  argo -->|services| work
  argo -->|claims| xr
  xr --> xp -->|Bucket, lifecycle| cloud
  xp -->|Object| cm
  cm -->|envFrom| work
```

1. **Declare.** The service repo holds a folder for each service, `.stonekey/<service>/`, with Helm values and claims. `tenant/example-service` is a complete tenant; the [tenant guide](../tenant/README.md) describes the contract.
2. **Place.** The renderer reads `placement.regions` from the base and env values, expands the default `[global]` to the environment's regions, and picks a cluster per provider and logical region from the inventory. Any error fails the whole render before anything is written ([geo.md](geo.md)).
3. **Render.** Per cluster, `helm template` runs against `charts/workload` with layers target overlay from `platform/targets/` (`eks`, `gke`, `rke2`, or `local` for the KIND harness), base, env, env/region, then a platform identity layer that tenants can't override (SK-2.3). The identity carries the logical region, the provider's real region and the cluster's ingress address from the inventory.
4. **Copy claims.** Claims go to `<org>/<repo>/<service>/claims/`, renamed `<cluster>--<logical>`, labelled with cluster, logical name, tenant, provider and storage. The bucket behind a claim is its own object, `<env>/<region>/_buckets/<bucket>.yaml`, outside any cluster, so it stays when the service moves ([why](moving-buckets.md)). Claims for the same bucket name from different clusters never collide on the hub.
5. **Write tenancy.** Each workload cluster gets a restricted-PSS Namespace per tenant (`_cluster/tenants/`). The hub gets the Namespace plus two AppProjects, one for workloads on every cluster that hosts the tenant and one for claims on the hub (`clusters/_hub/<hub>/tenants/`).
6. **Commit.** Output replaces the service's previous output, orphaned tenancy is pruned, and the result is committed as `stonekey-bot`. Each service folder gets a `RENDER_INFO`. Locally the target is the separate `build/gitops/` repo; on GitHub it is the deploy repository, in the same layout ([delivery](github-delivery.md)).
7. **Reconcile.** Argo CD on the hub runs ApplicationSets that select workload clusters by label: platform components, tenant setup, services (sent to the workload cluster) and claims (kept on the hub). Tenant setup has one Application per tenant on the hub and on each cluster, so one tenant's mistake can't hold up another. Every Application syncs automatically with prune, self-heal and server-side apply. A commit triggers an immediate refresh.
8. **Provision.** Crossplane on the hub makes each `StoredBucket` with the composition for its storage (`stored-bucket-s3`, `stored-bucket-s3-compatible` or `stored-bucket-gcs`): the bucket, its safety settings and its lifecycle. For each claim it looks up the tenant's bucket, gives the service the right to use it, and writes ConfigMap `<logical>-bucket` into the tenant namespace on the workload cluster. The workload reads it with `envFrom`.

## Around it

| | What it does |
| --- | --- |
| [Sign-in](sign-in.md) | Dex, with GitHub, for every page. A tenant's `CODEOWNERS` says who gets in |
| [Secrets](secrets.md) | OpenBao on the hub. Values reach a pod's memory, and are never in git |
| [Network](network-isolation.md) | Cilium. Everything is closed unless it is listed |
| [Policies](kyverno.md) | Kyverno refuses what the platform doesn't allow, such as [unsigned images](image-trust.md) |
| [Telemetry](observability.md) | Logs, metrics and traces from every cluster, in Grafana on the hub, with [alerts](alerts.md) and an [audit trail](audit.md) |
| [Delivery](tenant-delivery.md) | From a merge in the tenant's repository to a running service, with [locks](locks.md) |
| [What an engineer sees](change-review.md) | The diff and its risk, before something changes (not built) |
| [When things break](disaster-recovery.md) | What stops, what keeps running, and how to get it back |

## The two kinds of cluster

| | Management cluster (hub) | Workload cluster |
| --- | --- | --- |
| Runs | Argo CD, Crossplane, OpenBao, Dex, telemetry and Grafana; locally also a git server and stand-ins for storage | Envoy Gateway and its proxy, and Kyverno, on platform nodes; tenant workloads on tenant nodes |
| Nodes | One (locally) | Control plane, a platform node (tainted `stonekey.xyz/platform=true:NoSchedule`), a tenant node |
| If it goes down | No deploys, no reconciliation, no new cloud resources. Running workloads keep serving. | Its region's traffic fails over (global hostname) or fails (regional hostname). |
| Planned additions | Creating workload clusters with Crossplane | KEDA |

Clusters join the hub gitops-bridge style: the hub ([how](clusters.md#registering-a-cluster)), or `local/scripts/register-cluster.sh` for a cluster KIND made, writes an Argo CD cluster Secret labelled `stonekey.xyz/{role,env,region,provider,cluster}` plus a kubeconfig Secret for provider-kubernetes. Everything else a cluster gets comes from ApplicationSets matching those labels.

## Who owns what

| Part | Owner | Holds |
| --- | --- | --- |
| Service repo (e.g. `tenant/example-service`) | Team | `.stonekey/<service>/` values and claims, a thin `scripts/render.sh` |
| `tenant/` and `charts/` in this repo | Platform, reviewed as a tenant-facing API | The `workload` chart, the claim APIs, draft claim schemas, the example service repo |
| `platform/` in this repo | Platform | Inventory and region registry, target overlays, renderer, hub and workload platform layers, bootstrap Applications |
| `local/` in this repo | Platform, used by both sides | KIND configs, local Helm values, emulators, the local edge, images and scripts for the laptop rig |
| GitOps output (`build/gitops/` locally, the deploy repository on GitHub) | Platform; the bot writes, humans only via break-glass | Rendered output and the published platform layer |

Teams never write to the GitOps repo or name a cluster or provider. The platform can move, split or rebalance clusters by editing `platform/inventory/clusters.yaml` and re-rendering; service repos don't change.

## What lives where in the GitOps repo

`make publish-platform` writes `platform/`; the renderer writes `clusters/`.

`<p>` is the provider (`eks`, `gke`, `rke2`, `kind`) and `<region>` the logical region.

| Path | Argo CD object (on the hub) | Destination |
| --- | --- | --- |
| `platform/hub/` | Application `platform-mgmt` | Hub: Crossplane packages, provider configs, compositions and the XRDs from `claims/`, an EnvironmentConfig and ClusterProviderConfig per workload cluster, AWS Emulator and Garage from `local/emulators/` (local), the add-on ApplicationSets |
| `platform/workload/` | ApplicationSet `platform-workload` | Every workload cluster: Gateway objects, policies, the traffic map's sign-in |
| `clusters/_hub/<hub>/tenants/<org>--<repo>/` | ApplicationSet `hub-tenants`, one Application per tenant | Hub: its Namespace, AppProjects, secret access and AWS roles |
| `clusters/<p>/<env>/<region>/<cluster>/_cluster/tenants/<org>--<repo>/` | ApplicationSet `tenants`, one Application per tenant | That workload cluster: its Namespace and network rules |
| `clusters/<p>/<env>/<region>/<cluster>/<org>/<repo>/<svc>/` | ApplicationSet `services` | That workload cluster: rendered workload |
| `clusters/<p>/<env>/<region>/<cluster>/<org>/<repo>/<svc>/claims/` | ApplicationSet `claims` | Hub: claims |
| `clusters/<p>/<env>/<region>/<cluster>/_databases/` | ApplicationSet `databases`, one Application per cluster | Hub: the databases themselves, in `stonekey-postgres` |
| `clusters/<p>/<env>/<region>/_buckets/` | ApplicationSet `buckets`, one Application per region | Hub: the buckets themselves, in `stonekey-buckets` |

## Further reading

- [status.md](status.md): what works, and on which kind of cluster.
- [roadmap.md](roadmap.md): what comes next, and how it gets built.
- [spec.md](spec.md): the numbered requirements and their status.
- [geo.md](geo.md): placement, hostnames, routing and failover.
- [where-a-service-runs.md](where-a-service-runs.md): each service says its providers and environments (partly built).
- [local.md](local.md): the local reference platform and its test layers.
- [in-cluster.md](in-cluster.md): components, bootstrap order, tenancy, and how local maps to real targets.
- [locks.md](locks.md): freezing part of the GitOps repo.
- [disaster-recovery.md](disaster-recovery.md): what stops in each kind of outage, and the order to bring it back.
- [runbook.md](runbook.md): the steps for each event, in order, and how long they take.
- [upgrades.md](upgrades.md): how a new version of a platform part reaches production. [Guides](upgrades/README.md): what can break, part by part, and what to do.
- [Decisions](../decisions/README.md): what we chose, what we didn't, and why.
