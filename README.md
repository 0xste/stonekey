# Stonekey

A self-hosted, Heroku-style platform for your own Kubernetes clusters. A team describes its service in a small file, and Stonekey runs it on the right clusters and creates what it needs, such as buckets.

## Why
I wanted a platform that people and coding agents can both use through files and pull requests, with the same checks for both.
- **One layout:** every service, tenant and cluster has a set place in git.
- **Closed by default:** tenants can't reach each other or change the platform.
- **Checks, not tickets:** a change that passes is deployed, and one that doesn't says why.
- **Open source parts:** a service's files don't name a cloud. The delivery does depend on GitHub.

Agents wrote most of the code. The design and the decisions are mine, based on patterns I've seen.

## Example
Deleting one small file, checked with `make review-change` (shortened):

| Environment | Where | What changes | Risk |
| --- | --- | --- | --- |
| Production | eks in us-east, gke in eu-central, rke2 in eu-central | StoredBucket `assets` is removed, **but only if it is empty** | **High** |

## How it fits together
| Repository | What it is | Who changes it |
| --- | --- | --- |
| [`stonekey`](https://github.com/0xste/stonekey) (this one) | The platform: the chart, the checks, and how clusters are set up | The platform team |
| [`stonekey-example`](https://github.com/0xste/stonekey-example) | An example tenant: one service and its settings | The service's team |
| [`stonekey-deploy`](https://github.com/0xste/stonekey-deploy) | The GitOps repository: exactly what runs on each cluster | Only the bot |

```mermaid
flowchart LR
  example["stonekey-example<br/>a team pushes a change"] --> stonekey["stonekey<br/>checks and renders it"]
  stonekey -->|passed| deploy["stonekey-deploy<br/>the bot commits the result"]
  deploy -->|Argo CD pulls| clusters["your clusters"]
  stonekey -.->|passed, or what to fix| example
```

One command or button starts it: `gh workflow run tenants.yml`. [Set it up](docs/platform/github-delivery.md#turn-it-on).

## Docs
- **Structure, trade-offs and what is proven:** [docs/why.md](docs/why.md)
- **What works, and where:** [docs/platform/status.md](docs/platform/status.md)
- **For service teams:** [docs/tenant/](docs/tenant/README.md)
- **Design:** [docs/platform/](docs/platform/README.md)
- **Requirements:** [docs/platform/spec.md](docs/platform/spec.md)
- **Geography:** [docs/platform/geo.md](docs/platform/geo.md)

## Quickstart

Needs Podman (a rootful machine with 8 CPUs and 14 GiB; `make podman-up` creates one) and the tools in `.mise.toml` (`mise install`). `make test-chart` also needs the helm-unittest plugin.

Tried on ARM only. If `make up-prod` stops with "LTS/latest changed", run `REFRESH=1 make emulator-image` and start again.
`make up-prod` deletes the local development and acceptance clusters first.

```sh
make up-prod                      # hub (local-mgmt-1) + the production pair
cd tenant/example-service && PROVIDERS=kind make render && cd -    # render the example tenant (kind clusters only)
make test CLUSTER=local-prod-us1  # end to end on one cluster
make edge-up && make test-geo     # global edge and geo failover
make kubeconfig                   # build/kubeconfig with only the local clusters
make help                         # every target
```

```sh
curl http://example-api.example-org--example-service.eu-central.prod.stonekey.localhost:8088/                    # regional
curl -H 'x-client-geo: NA' http://example-api.example-org--example-service.global.prod.stonekey.localhost:8088/   # global
```

Every `kubectl` and `helm` call names an explicit `--context kind-<cluster>`, so nothing else in your kubeconfig is touched.

Anything specific to your machine or network (a proxy, a registry mirror, extra trust, extra chart values) goes in an optional, gitignored `.local/local.mk`. See [local.md](docs/platform/local.md#site-specific-setup-locallocalmk).

## Make it yours

Copy the repository, then change:
1. **Its name:** `repository` in `platform/inventory/platform.yaml`. It decides whose images your clusters trust.
2. **Who approves changes:** the owner in `.github/CODEOWNERS`.

That is enough to run it on a laptop. For real clusters, also replace the example ones in `platform/inventory/clusters.yaml`, and the domains in
`platform/inventory/regions.yaml`. A real hub can't be published yet ([what is missing](docs/platform/real-hub.md)).

## Targets

| Target | Overlay | What it is |
| --- | --- | --- |
| `eks` | `platform/targets/eks.yaml` | Managed Kubernetes on AWS. Buckets on S3, external-dns with Route 53 geolocation records. |
| `gke` | `platform/targets/gke.yaml` | Managed Kubernetes on Google Cloud. Buckets on GCS, regional DNS records only (`dns.geoProvider: none`). |
| `rke2` | `platform/targets/rke2.yaml` | Self-hosted Kubernetes (RKE2 or similar). Buckets on the site's S3-compatible store, no managed DNS. |
| `local` | `platform/targets/local.yaml` | The local KIND harness (provider `kind`), **not a deployment target**. |

Each overlay holds only what differs from the chart defaults in `charts/workload/values.yaml`. Real clusters are rendered for review and diff; only `kind` clusters are synced locally. A kind cluster uses the `local` target and mimics EKS or RKE2 through its `storage` in the inventory: `s3` uses AWS Emulator, `s3-compatible` uses Garage. GKE is checked offline only (render and schema validation).

## Clusters

| Cluster | Role | Environment / region | Storage (mimics) |
| --- | --- | --- | --- |
| `local-mgmt-1` | Hub: Argo CD, Crossplane, git-server | | |
| `local-dev-1` | Workload | development / eu-west | `s3` (EKS) |
| `local-acceptance-1` | Workload | acceptance / eu-central | `s3-compatible` (RKE2) |
| `local-prod-us1` | Workload (active/active pair) | production / us-east | `s3` (EKS) |
| `local-prod-eu1` | Workload (active/active pair) | production / eu-central | `s3-compatible` (RKE2) |

Regions are logical (`us-east`, `eu-central`, `eu-west`); `platform/inventory/regions.yaml` maps each one to every provider's real region. Workload clusters have a control plane, a tainted platform node and a tenant node. With the default VM size, run one group at a time: `make up-prod` or `make up-preprod`.

## Layout

The repo is split by who it's for:

- **`tenant/` is the contract.** With `charts/`, it's what service teams build against: the chart values, the claim APIs and a reference service repo. A change here is a tenant-facing API change and is reviewed as one.
- **`platform/` is run by the platform team.** It covers inventory, target overlays, the renderer and what Argo CD applies to the hub and to workload clusters. Teams read it but never change it, and service repos don't change when it does.
- **`local/` is the laptop rig.** It's the KIND clusters, emulators, local edge and scripts that both sides use to run the whole flow locally. Nothing in it ships to a real target.

| Path | What it holds |
| --- | --- |
| `charts/workload/` | The workload Helm chart, the only [approved one](charts/README.md) so far ([values reference](charts/workload/README.md)) |
| `capabilities/` | What a service can claim, one folder each: Bucket so far ([the form](docs/platform/capabilities.md)) |
| `tenant/apis/` | The claim API of Secret (a Crossplane XRD), until it moves to `capabilities/` |
| `tenant/crds/` | A draft for Kafka topics, not built |
| `tenant/example-service/` | A complete service repo ([README](tenant/example-service/README.md)) |
| `platform/inventory/` | `clusters.yaml` (clusters with their provider, target, storage and DNS target) and `regions.yaml` (logical regions, provider mapping, domains, geo routing) |
| `platform/targets/` | Target overlays `eks`, `gke`, `rke2` and `local`, with their tests |
| `platform/render/` | The renderer (`stonekey-render.sh`: placement, values layers, claims, tenancy, bot commit), `publish-platform.sh` and the renderer tests |
| `platform/bootstrap/` | The root Applications and ApplicationSets on the hub |
| `platform/hub/` | What the hub runs: Crossplane packages, provider configs, compositions and their tests, add-on ApplicationSets |
| `platform/workload/` | What every workload cluster runs on its platform nodes (gateway, Kyverno policies, the traffic map's sign-in) |
| `local/kind/` | KIND configs for the hub and the workload clusters |
| `local/values/` | Argo CD and Crossplane Helm values for the local hub |
| `local/manifests/` | The local git-server that serves `build/gitops/` to the hub |
| `local/images/` | git-server and AWS Emulator images |
| `local/emulators/` | Dex and OpenBao, on the local hub |
| `local/storage/` | AWS Emulator and Garage, the local stand-ins for storage, next to the clusters |
| `local/edge/` | The local geo edge (Envoy) |
| `local/scripts/` | Cluster registration, registry, GitOps repo setup, image builds, end-to-end and geo tests |
| `docs/` | [Tenant guide](docs/tenant/README.md) and [platform docs](docs/platform/README.md) |
| `build/` | Generated locally, gitignored (`build/gitops/` is what the local hub deploys. What GitHub renders is in [`stonekey-deploy`](https://github.com/0xste/stonekey-deploy)) |

## Tests

`make test-all` runs everything that needs no cluster, and `make test CLUSTER=<c>` tests a running one. All of them are in
[testing.md](docs/testing.md).

## Known limitations

- **A pod's cloud identity isn't tested.** The permissions are, on an emulator that enforces them. How a pod gets them on EKS or GKE needs a real cluster.
- **AWS Emulator keeps its buckets in memory.** They survive losing the hub, but not a restart of the emulator or this machine. Crossplane then makes them again, empty.
- **Garage doesn't support bucket tagging,** so `s3-compatible` buckets carry no ownership tags, and it serves one region (eu-central-1).
- **GCS is offline only.** The `stored-bucket-gcs` composition is rendered and schema-validated, never run.
- **Real targets are render-only.** `make render` writes their output for review; `dnsTarget` values in the inventory are placeholders.
- **Geo DNS on real targets is partial.** Route 53 geolocation alone can't do the strict next-region failover the local edge shows; GKE and RKE2 need geo records or a GSLB outside the chart ([geo.md](docs/platform/geo.md)).

## Licence

[Apache-2.0](LICENSE). Security reports: [SECURITY.md](SECURITY.md). Conduct: [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md). Contributing: [docs/CONTRIBUTING.md](docs/CONTRIBUTING.md).
