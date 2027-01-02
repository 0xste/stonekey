# What runs where

The local parts are built and tested in this repo. Parts marked **not built** describe the intended real-target design.

## Management cluster (hub)

| Component | Namespace | Installed by | Role |
| --- | --- | --- | --- |
| Argo CD (chart 10.20.14) | `argocd` | Itself (`platform/hub/addons/argocd.yaml`); first install by `make bootstrap-hub` | One instance syncing every workload cluster. Reconciliation every 60 s; ApplicationSet generators requeue every 30 s. Health check for `platform.stonekey.xyz/Bucket` (Lua, `local/values/argocd-values.yaml`). |
| Crossplane 2.5.0 | `crossplane-system` | Argo CD (`platform/hub/addons/crossplane.yaml`) | Reconciles claims (namespaced XRs) for every workload cluster. Its role is ours, not its chart's (`platform/hub/crossplane/core/`): it changes things only in its own namespace. It still has to be able to read every Secret, or it does not start. |
| git-server | `stonekey-system` | `make bootstrap-hub` (`local/manifests/git-server.yaml`) | **Local only.** Serves the mounted GitOps repo over HTTP. |
| Crossplane packages | cluster-scoped | Argo CD (`platform/hub/crossplane/packages`) | All pinned, also the family packages the AWS and Google providers share. A hub gets only what its clusters need (`stonekey.xyz/only-for`), so not provider-aws-eks and provider-gcp-storage v3.1.0 locally: provider-aws-s3, -iam and -eks v2.10.0, provider-vault v4.1.1 (for OpenBao), provider-kubernetes v1.4.1, function-environment-configs v0.9.3, function-go-templating v0.13.3, function-auto-ready v0.7.5. Each plugin runs under its own name and may only make its own kinds and read its own Secrets (`platform/hub/crossplane/rights/`); Crossplane's permissions manager is off, as it gives every plugin every Secret. Locally they poll every minute. |
| Storage ClusterProviderConfigs | cluster-scoped | Argo CD (`platform/hub/crossplane/config`) | One per storage: `default` (provider-aws-s3 to AWS Emulator, `s3`), `s3-compatible` (provider-aws-s3 to Garage), `gcp` (provider-gcp-storage, a placeholder for real GKE, not on the local hub). On a real target only these objects change: workload identity (EKS Pod Identity, GKE Workload Identity) or site credentials (RKE2), with no emulator endpoint. |
| EnvironmentConfig and provider-kubernetes ClusterProviderConfig per workload cluster | cluster-scoped | Argo CD (`platform/hub/environments/<cluster>.yaml`, written by `publish-platform.sh`) | Cluster identity for compositions (`cluster`, `env`, `region` (logical), `provider`, `providerRegion`, `storage`, `storageEndpoint` (kind only), `storageProviderConfig`, `providerConfig`), and the credentials reference used to deliver objects into that cluster. |
| XRD `Bucket` and Composition `bucket` | cluster-scoped | Argo CD (`claims/bucket/`) | A claim: finds the tenant's bucket, and gives the service access and a ConfigMap (SK-4). |
| XRD `StoredBucket` and Compositions `stored-bucket-*` | cluster-scoped, objects in `stonekey-buckets` | Argo CD (`claims/bucket/stored-bucket/`) | The bucket itself ([moving-buckets.md](moving-buckets.md)). One composition per storage, picked by the `stonekey.xyz/storage` selector. |
| XRD `Secret` and Composition `secret` | cluster-scoped | Argo CD (`claims/secret/`) | Secret claim schema, and one composition for every kind of cluster: a rule and a role in OpenBao, and what to mount on the cluster (a `SecretProviderClass`). |
| XRD `StoredPostgres` and Composition `stored-postgres` | cluster-scoped, objects in `stonekey-postgres` | Argo CD (`platform/hub/crossplane/postgres/`) | A database: its namespace, network rules and CloudNativePG's `Cluster` on the cluster, and an authority of its own in OpenBao for who may sign in. The renderer writes one for each claim. |
| XRD `Postgres` and Composition `postgres` | cluster-scoped | Argo CD (`claims/postgres/`) | A claim: who may sign in to the database, the certificate in the pod's memory, the way in over the network, and a ConfigMap. |
| XRD `PostgresOperators` and Composition `postgres-operators` | the same | the same | Turns the Postgres operator on for a cluster that has a database, and tells it which namespaces to work in. |
| Add-on ApplicationSets | `argocd` | Argo CD (`platform/hub/addons`) | Install what every workload cluster gets, by label: Cilium, Envoy Gateway, Kyverno, the Secrets Store CSI driver, CloudNativePG, the telemetry collector, kube-state-metrics and node-exporter, and Tetragon when it is on. Versions are in that folder. |
| Dex v2.46.1 | `dex` | Argo CD (`local/emulators/dex`) | People's sign-in ([sign-in.md](sign-in.md)). **Local only** as it is: four made-up people, and real GitHub accounts after `make github-sign-in`. |
| OpenBao v2.7.4 | `openbao` | Argo CD (`local/emulators/openbao`) | Tenants' secrets ([secrets.md](secrets.md)). **Local only** as it is: one copy, no TLS, a fixed root token, values on the hub's disk. On NodePort 30820. |
| Cluster API v1.15.1, its operator v0.30.1, and cert-manager v1.22.0 | `capi-*`, `cert-manager` | Argo CD (`platform/hub/addons/cluster-api.yaml`, `platform/cluster-api/`) | Makes the clusters whose row names a Kubernetes version ([clusters.md](clusters.md)). |
| Loki, Tempo, Mimir, Grafana | `telemetry` | Argo CD (`platform/telemetry`) | Logs, traces, metrics, dashboards and alerts ([observability.md](observability.md)).  |
| Grafana's helper `grafana-workspaces` | `telemetry` | Argo CD (`platform/telemetry/grafana.yaml`) | Makes each tenant's workspace in Grafana, and again when Grafana restarts. |
| Agents' front door | `telemetry` | Argo CD (`platform/telemetry/agents.yaml`) | Off unless published with `TELEMETRY_AGENTS=on`. The sign-in for engineers' AI agents: nginx, oauth2-proxy and the list of who belongs to which tenant. It reaches no telemetry yet. |
| Network rules | `argocd`, `openbao`, `telemetry`, `audit`, `dex`, `stonekey-system`, `crossplane-system`, `cert-manager`, `capi-*`, `capd-system` | Argo CD (`network.yaml` next to each) | Everything closed but for a list ([hub-network.md](hub-network.md)). |
| Audit collector | `audit` | Argo CD (`platform/telemetry/audit.yaml`) | Who did what ([audit.md](audit.md)). |

## Workload clusters

| Component | Namespace | Node pool | Role |
| --- | --- | --- | --- |
| Cilium | `kube-system` | every node; operator and Hubble relay on platform | The cluster's network: rules, encryption between nodes, and a map of traffic ([network-isolation.md](network-isolation.md)). Nothing else starts before it. |
| Envoy Gateway controller and proxy | `envoy-gateway-system` | platform | Ingress for tenant HTTPRoutes and the `/healthz` route the edge uses for region health. |
| Gateway `stonekey` and objects | `stonekey-gateway` | | Listener `http` on 8080 for `*.stonekey.localhost`, NodePort 30080. Only namespaces labelled `stonekey.xyz/gateway-access: "true"` may attach routes. |
| Secrets Store CSI driver v1.6.2 and OpenBao's provider v2.0.3 | `secrets-store` | tenant nodes | Put values from OpenBao on the hub into a pod's memory, as files ([secrets.md](secrets.md)). |
| Forwarding Services `openbao`, `aws-emulator`, `s3-compatible`, `telemetry` and `dex` | the same names | | **Local only.** Services without a selector, to the hub's NodePorts (30820, 30318, 30556), and to AWS Emulator (4566) and Garage (3900), which run next to the clusters, so both sides use the same URL. Written with the cluster's registration, and for storage on the hub by `storage.sh`. |
| Traffic map | `kube-system`, `traffic-map` | platform | Cilium's page (Hubble), and the sign-in in front of it: platform admins only, as it can't show a tenant just its own traffic. `make traffic-map CLUSTER=<c>`. |
| Kyverno | `kyverno` | platform | Refuses a tenant's change to a platform-owned object, and an image our build didn't sign, by the policies in `platform/workload/policies/` ([kyverno.md](kyverno.md)). |
| CloudNativePG 1.31.0 | `cnpg-system` | platform | Runs Postgres databases. Off until the cluster has one. Its rights are ours, not its chart's (`platform/workload/postgres/`): it reads Secrets only in the databases' namespaces, and runs no commands in pods. |
| Disks from a folder on the node | `local-path-storage` | platform | **Local only.** StorageClass `standard`, as KIND has it, for the clusters the hub makes (`platform/workload/local-storage/`). A disk goes with its node. |
| Tenant workloads | tenant namespaces | tenant | Rendered services. |
| Telemetry collector, kube-state-metrics, node-exporter | `telemetry` | collector and node-exporter on every node | Logs, metrics and traces to the hub ([observability.md](observability.md)). |
| KEDA | | platform | **Planned.** |

Platform components select `stonekey.xyz/node-pool=platform` and tolerate `stonekey.xyz/platform=true:NoSchedule`. Tenant pods don't tolerate the taint, so they land on tenant nodes; `make test` asserts it.

## Bootstrap order

The imperative steps are small:
1. `make up-hub`: create the hub, run the optional `LOCAL_HOOK` stages, apply git-server, install Argo CD, make OpenBao's key, apply the published copy of `platform/bootstrap/root-apps.yaml`, filled in from the hub's row in the inventory (repository Secret, Application `platform-mgmt`, ApplicationSets `platform-workload`, `hub-tenants`, `tenants`, `services`, `claims`), and turn on OpenBao's sign-in.
2. `make up CLUSTER=<workload>`: create the workload cluster and register it: the hub does it for a cluster it makes ([how](clusters.md#registering-a-cluster)), `register-cluster.sh` for the others.

From then on Argo CD on the hub drives everything, including its own upgrades and Crossplane ([why](../decisions/0001-gitops-bootstrap.md)). Sync waves inside `platform/` order dependencies:

| Wave | Objects |
| --- | --- |
| -2 | Dex; Crossplane (Argo CD waits until it is healthy) |
| -1 | OpenBao; one DeploymentRuntimeConfig for each plugin, and its rights |
| 0 | Crossplane Providers and Functions (their CRDs must exist before configs) |
| 1 | Provider credentials and ClusterProviderConfigs; Bucket XRD and Compositions; Gateway objects |
| 2 | OpenBao's backup |

Tenant claims carry wave -1, so a service's Bucket exists before its Deployment. Applications use `SkipDryRunOnMissingResource` and retry with backoff, so a CRD or Namespace that arrives late doesn't fail the sync.

## Tenancy and RBAC

The renderer generates both from the repository name (namespace `<org>--<repo>`) and the inventory, and commits them as the bot:
- **Workload cluster Namespace:** Pod Security `restricted`, labels `stonekey.xyz/tenant` and `stonekey.xyz/gateway-access: "true"`. Tenants can't create or relabel Namespaces, so they can't grant themselves gateway access.
- **AppProject `<namespace>.claims`:** claims only: that namespace on the hub, and only the kinds in `claims/`.
- **Hub Namespace and AppProject `<namespace>`:** sources limited to the GitOps repo; destinations limited to that namespace on each workload cluster hosting the tenant, never the hub; `clusterResourceWhitelist: []`; only the kinds the chart renders are allowed.
- **Applications:** named `<cluster>--<namespace>--<service>` (and `...--claims`) in project `<namespace>`, so a service folder can only deploy into its own namespace.

## Workload defaults

From `charts/workload`; the render fails rather than produce an unsafe workload. See SK-1.2 to SK-1.4 in [spec.md](spec.md): at least 2 replicas, PDB `maxUnavailable: 1`, zone and node spread, zero-downtime rollouts, non-root, read-only root filesystem, dropped capabilities, seccomp, startup/liveness/readiness probes, `preStop` sleep, required CPU requests, and `fullnameOverride` set to the catalog name.

## How local maps to real targets

The renderer picks the chart overlay from each cluster's `target` in the inventory, and the bucket composition from its `storage`. The `eks`, `gke` and `rke2` overlays hold only their deltas from the chart defaults; `local` is the overlay for the KIND test harness (provider `kind`) and mimics EKS or RKE2 per cluster through its storage.

| Concern | `local` (KIND test harness) | `eks` | `gke` | `rke2` |
| --- | --- | --- | --- | --- |
| Registry | `10.96.50.50:5000` for tenants' images, no pull secret. GitHub's own for what is [delivered from there](github-delivery.md) | `registry.example.com` (placeholder), pull secret `regcred` | Artifact Registry (placeholder), nodes pull with their service account | Private or air-gapped mirror (`registry.example.local`), node-level auth |
| Ingress | Gateway `stonekey`, listener `http` | Gateway `stonekey`, listener `https` (chart default) | Same as eks | Same as eks; the Gateway address comes from MetalLB or kube-vip |
| DNS | Off; the edge stands in | external-dns `DNSEndpoint`: regional record plus Route 53 geolocation records; `dns.target` from inventory `dnsTarget` | `DNSEndpoint` with the regional record only (`dns.geoProvider: none`), same `dnsTarget`; global geo records owned outside the chart | Off by default; GSLB (k8gb) or an edge for the global hostname |
| Availability | Chart defaults; tenant pods on one tenant node | Chart defaults: 2+ replicas, PDB, zone spread | Same | Same; single-node sites opt out per service |
| Observability | Chart default: OTel to the collector on the node | OTel collector per node (chart default) | Same | Same |
| Storage | `s3` (AWS Emulator, any key works) or `s3-compatible` (Garage, one fixed key), next to the clusters | `s3` with Pod Identity, checked offline only | `gcs` with Workload Identity, checked offline only | `s3-compatible` against the site's store, **not built** |
| Cluster registration | The hub itself for a cluster it makes, with a token for each. `register-cluster.sh` with KIND's admin certs for the others | The same composition, with a login from the provider, **not built** | **Not built** | **Not built** |

## Delivery on GitHub

Locally, rendering is a script that commits to a separate gitignored repo (`build/gitops/`). On GitHub, a workflow renders services from their own repositories
to the deploy repository, in the same layout ([how](github-delivery.md)). The real hubs will read that one too.

`stonekey-render.sh` already renders the example `eks`, `gke` and `rke2` clusters in the inventory into `build/gitops/clusters/<provider>/` locally, so real-target output can be reviewed and diffed today. `PROVIDERS=kind` limits a render to the local clusters.
