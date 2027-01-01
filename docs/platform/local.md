# Local reference platform

The local platform runs the real Stonekey flow (renderer, GitOps repo, Argo CD hub, Crossplane, workload chart, geo routing) on one machine. Only the cloud is replaced. `make help` lists every target.

KIND is a test harness, not a deployment target. Local clusters have provider `kind` and target `local` (`platform/targets/local.yaml`), and each one mimics a real target through its storage: `s3` behaves like EKS (buckets in AWS Emulator), `s3-compatible` like RKE2 (buckets in Garage, an S3-compatible server). GKE has no local equivalent; its composition is checked offline (`make test-crossplane`).

## Clusters

One management cluster and four workload clusters, all KIND, from `platform/inventory/clusters.yaml`:

| Cluster | Role | Environment | Region (logical) | Storage (mimics) |
| --- | --- | --- | --- | --- |
| `local-mgmt-1` | hub | | | |
| `local-dev-1` | workload | development | eu-west | `s3` (EKS) |
| `local-acceptance-1` | workload | acceptance | eu-central | `s3-compatible` (RKE2) |
| `local-prod-us1` | workload | production | us-east | `s3` (EKS) |
| `local-prod-eu1` | workload | production | eu-central | `s3-compatible` (RKE2) |

- **Hub:** one node (`local/kind/mgmt.yaml`), with the GitOps repo mounted. Runs Argo CD, Crossplane and git-server.
- **Workload clusters:** a control plane, a platform node and a tenant node (`local/kind/workload.yaml`). The hub makes `local-acceptance-1`, because its row names a Kubernetes version
  ([clusters.md](clusters.md)). `make up` and `make down` work the same for it.
- **Prod pair:** `local-prod-us1` and `local-prod-eu1` are the active/active pair used by the geo tests.
- **Real clusters:** the inventory also lists example `eks`, `gke` and `rke2` clusters. They're rendered into the GitOps repo for review and diff, never synced locally.

## Memory and cluster groups

The hub needs 4 to 5 GiB and each workload cluster about 1.5 GiB. With the default 14 GiB VM, run one group at a time:

```sh
make up-prod      # hub + prod pair; deletes the preprod clusters first
make up-preprod   # hub + dev + acceptance; deletes the prod pair first
make up-all       # hub + all four (may fit; not part of the tested path)
```

## Runtime

- **Container runtime:** KIND runs on Podman (`KIND_EXPERIMENTAL_PROVIDER=podman`, exported by the Makefile) with a rootful machine. `make podman-up` creates it with 8 CPUs and 14336 MiB if missing; `make podman-resize` changes an existing one and restarts the VM, which affects everything else running on it.
- **Node image:** `kindest/node:v1.35.8`, pinned by digest in `local/kind/*.yaml`.
- **Tools:** pinned in `.mise.toml` (Go, kind, kubectl, helm, bats, crossplane CLI, yq, helm-docs). The Makefile uses `mise exec` when they aren't on `PATH`.
- **Explicit kube contexts:** every `kubectl` and `helm` call names `--context kind-<cluster>`. Scripts never use the current context, so other clusters in your kubeconfig are never touched.
- **A local-only kubeconfig:** `make kubeconfig` writes `build/kubeconfig` with only the running local clusters. `KUBECONFIG=build/kubeconfig k9s` then lets `:ctx` switch only between them.
- **"Too many open files":** `make up` raises the container machine's file-watch limits, but restarting that machine (Podman, Colima) resets them and `kube-proxy` crashes. Run `make limits`; it recovers within five minutes.
- **"Certificate signed by unknown authority" on a recreated cluster:** Argo CD kept the old certificate. Seen once, after the hub's network had crashed. Run `kubectl --context kind-local-mgmt-1 -n argocd rollout restart statefulset/argocd-application-controller`.
- **Clock drift:** if the Podman VM's clock falls behind after a restart or sleep, TLS fails with "certificate not yet valid". Reset the VM clock from the host.

On Docker, set `KIND_EXPERIMENTAL_PROVIDER=docker`: the Podman VM step is skipped, so give Docker the memory yourself. CI runs the hub and `local-dev-1` this way (`.github/workflows/e2e.yml`).

## Site-specific setup: `.local/local.mk`

The repo assumes a plain network. Anything a particular machine or site needs (a proxy, a private registry mirror, extra trust, different chart values) goes in an optional, gitignored `.local/local.mk` next to the Makefile:

| Setting | Effect |
| --- | --- |
| `LOCAL_HOOK` | A script called at fixed stages: `podman-ready`, `cluster-created <cluster>`, `pre-bootstrap <cluster>` |
| `ARGOCD_EXTRA_VALUES` | Extra values files for the Argo CD chart (space-separated) |
| `CROSSPLANE_EXTRA_VALUES` | Extra values files for the Crossplane chart |
| `IMAGE_BUILD_ARGS` | Extra flags for image builds (`local/scripts/build-image.sh`, `local/scripts/emulator-image.sh`) |

Without `.local/local.mk`, none of these run.

### Signing in with the real GitHub
Four made-up people can sign in to Argo CD, Grafana and OpenBao. To add real GitHub accounts next to them:
1. Create an [OAuth app](https://github.com/settings/applications/new). Homepage `http://localhost:3000`, callback
   `http://dex.localhost:5556/callback`. Generate a client secret.
2. Run `make github-sign-in` and enter its ID, the secret, and the GitHub names of the platform's admins.

Finish signing in within 10 minutes, in one tab. Safari failed with "Missing saved oauth state"; Brave worked.

The details stay in `.local/`, which git ignores, and the secret goes to the hub as a Secret. It asks GitHub for your name, email
address, organisations and teams. An organisation may have to approve the app before its teams show up. Anyone with a GitHub account
can sign in, but sees nothing until an admin or a tenant's `CODEOWNERS` lists them. To undo it, remove
`.local/github.mk` and `.local/github-client-secret`, and run `make publish-platform`.

## The GitOps repo

- **Where:** `build/gitops/` is a plain git repo on branch `main`, created by `make gitops` and gitignored by this repo.
- **How Argo CD reads it:** it's mounted read-only into the hub at `/gitops`, and a small `git-server` (nginx with `git-http-backend`, no push) serves it at `http://git-server.stonekey-system.svc.cluster.local/gitops`. A commit is visible at once, with no push.
- **From GitHub:** `FROM_GITHUB=on make publish-platform` also deploys services from [their own repositories](github-delivery.md).
- **To keep such a setting,** put `export FROM_GITHUB := on` in `.local/local.mk`. Otherwise the next publish without it turns it off again.
- **To stop one service here:** `make service-off SERVICE=<org>/<repo>/<service>`, and `service-on` to run it again. Its claims and their data stay.
- **Who commits:** only `stonekey-bot`, enforced by a pre-commit hook. Commits come from a tenant repo's own `scripts/render.sh` (`tenant/example-service/scripts/render.sh` here, which runs `platform/render/stonekey-render.sh`) and from `make publish-platform` (`platform/render/publish-platform.sh`), which assembles the platform layer into `platform/` there and writes each workload cluster's EnvironmentConfig and ClusterProviderConfig under `platform/hub/environments/`. The hub part combines `platform/hub/` (without its tests), the XRDs and compositions from `claims/`, and the local emulators from `local/emulators/`; `platform/workload/` is copied as is. Only `*.yaml` manifests are published.
- **Refresh on commit:** a post-commit hook annotates Applications and ApplicationSets on the hub, so reconciliation starts at once.

## Registry

`stonekey-registry` (`registry:2.8.3`) listens on `localhost:5050`, joins the `kind` network, stores data in the named volume `stonekey-registry-data`, and is exposed to pods as `oci-registry.kube-system`, at the fixed address `10.96.50.50:5000`. Platform images are built with content-addressed tags:
- **git-server:** `local/scripts/build-image.sh`.
- **AWS Emulator:** `local/scripts/emulator-image.sh`. There's no published container image, so it's built from the RPM, pinned by sha256 in `local/images/aws-emulator/VERSION.lock` (aarch64 so far).
- **The platform's own images for tenants** (`platform/images/`, nginx so far): `local/scripts/sign-images.sh` copies the
  maker's image and signs it with a key it makes once, in `build/signing/`. Only the policies on KIND clusters trust that key,
  in place of our build on GitHub. After deleting the key, run `make images publish-platform` and render the tenants again.

## AWS Emulator in place of S3 (`storage: s3`)

```text
workload pod          --> aws-emulator Service (workload cluster) --+
provider-aws-s3 (hub) --> aws-emulator Service (hub, headless) -----+--> container stonekey-aws-emulator, on the clusters' network
                                                                        nginx :4566 --> aws-emulator HTTPS :9297 (loopback)
```

- **One emulator, next to the clusters** like the registry (`local/scripts/storage.sh`), so losing the hub loses no bucket. Every cluster has a Service without a selector for it, so every pod and the provider use one URL: `http://aws-emulator.aws-emulator.svc.cluster.local:4566`.
- **Auth off.** With auth on, its keys change on every start and the credentials Secret would go stale.
- **nginx in front.** The emulator serves only HTTPS with a new self-signed certificate valid for localhost on every start, and the provider has no CA or insecure setting. nginx terminates TLS on loopback and serves plain HTTP on 4566.
- **Endpoint override.** The ClusterProviderConfig sets `endpoint.source: Custom` and lists every service to redirect, including `s3control`. A service missing from that list goes to real AWS.
- **S3 Control addressing.** The SDK puts the account ID in front of the host for S3 Control (`000000000000.aws-emulator...`). The hub's Service is headless and its endpoint has that host name, so it resolves.
- **Path-style S3** (`s3_use_path_style`); the emulator rejects virtual-hosted requests.
- **State is in memory.** A restart of the emulator, or of this machine, loses every bucket. Crossplane recreates them on its next poll (one minute locally); until then the managed resources still report Ready.

## Garage as the S3-compatible store (`storage: s3-compatible`)

```text
workload pod          --> s3-compatible Service (workload cluster) --+
provider-aws-s3 (hub) --> s3-compatible Service (hub, headless) -----+--> container stonekey-s3-compatible, on the clusters' network
                                                                         nginx :3900 --> Garage :3910 (loopback)
```

- **What it stands in for:** the S3-compatible store an RKE2 site runs itself (Garage, MinIO, Ceph RGW). Garage v2.6.0 runs unmodified from its upstream image (`local/storage/garage.toml`), one instance next to the clusters, shared by every `s3-compatible` cluster.
- **One URL everywhere:** `http://s3-compatible.s3-compatible.svc.cluster.local:3900`, through a forwarding Service that `register-cluster.sh` writes into each workload cluster, the same way as the emulator.
- **Same provider, different config:** provider-aws-s3 talks to it through ClusterProviderConfig `s3-compatible`. Composition `stored-bucket-s3-compatible` sets no tags, since Garage doesn't implement bucket tagging.
- **Tag shim:** provider-aws-s3 reads bucket tags through S3 Control and sends tags on CreateBucket, neither of which Garage supports. nginx answers those reads with an empty tag set instead of letting Garage reply NoSuchBucket, which the provider would read as the bucket being gone.
- **Never updated:** the provider would see its own tags missing and send them again, dozens of times a second, so Crossplane may only create,
  watch and delete these buckets. The cluster test fails if anything on the hub is written all the time.
- **A bucket with files in it can't be deleted.** To empty one, the provider needs to list old versions, and Garage can't. It stays, and
  Crossplane keeps trying, until the files are gone.
- **One region:** Garage serves only its configured `s3_region` (eu-central-1). Every `s3-compatible` kind cluster must map to that region; `publish-platform.sh` fails otherwise.
- **State is on a volume,** so it survives a restart. `make down-all` deletes it. The access key is the same on every start, so a restart needs no bootstrap step.

## OpenBao

Holds tenants' secrets on the hub ([secrets.md](secrets.md)), one copy without TLS, with the root token `local-only`. The same URL works on every cluster, like the emulators.

- **Values are on disk,** in a volume on the hub. They survive a restart, and are lost with the hub cluster.
- **It unlocks itself** with a key that `make bootstrap-hub` makes once, in `build/openbao/` (never in git), and puts on the hub.
- **`make clean` and `make down-all` delete all of `build/`:** OpenBao's key, the image signing key, and the GitOps repo with its history. Never run `make clean` while a hub is up. If only the key is gone, `local/scripts/openbao-key.sh` gets it back from a running hub.
- **Backed up every hour** to a bucket on AWS Emulator, for 30 days. `make secrets-restore` lists the backups, and with `FROM=<backup>` it puts one back, after a backup of what is there now. The backups survive losing the hub, but not a restart of the emulator or this machine.
- **First start:** the settings under `initialize` in `local/emulators/openbao/openbao.yaml` run once, on empty storage. Changing them later does nothing to a running hub.
- **People:** all four have the password `local-only`, and any sign-in page takes them. The first page offers GitHub too, once `make github-sign-in` has run.

  | Sign in as | Who it is |
  | --- | --- |
  | `admin@example.com` | A platform admin |
  | `owner@example.com` | Owns the example service's whole repository |
  | `member@example.com` | Owns it too, through a team |
  | `stranger@example.com` | Nobody we know, so nearly everything is refused |
- **Entering a value:** `make secrets-ui`, as a tenant does ([steps](../tenant/claims.md#entering-the-values)). Not with a command in the pod: the audit log records those.

## Ingress and the global edge

- **Per workload cluster:** Envoy Gateway on the platform node and Gateway `stonekey` (`http` on 8080, NodePort 30080). The `local` target attaches tenant HTTPRoutes to its `http` listener (real targets use `https`) and sets `dns.enabled: false`. `health.stonekey.localhost/healthz` is a direct-response route used as the cluster's health signal.
- **The edge:** `make edge-up` runs one Envoy container on the `kind` network at `localhost:8088`, standing in for geo DNS. Details in [geo.md](geo.md).
- **Example:** `curl -H 'x-client-geo: EU' http://example-api.example-org--example-service.global.prod.stonekey.localhost:8088/`

## Everyday use

```sh
make up-prod                                   # hub + prod pair
cd tenant/example-service && PROVIDERS=kind make render    # render the tenant for kind clusters, commit to build/gitops/
make status CLUSTER=local-prod-eu1             # apps and Crossplane objects (hub), pods (cluster)
make ui                                        # Argo CD UI on the hub
make telemetry-ui                              # Grafana on the hub: logs, metrics and traces
make traffic-map CLUSTER=local-dev-1            # which service talks to which, for platform admins
TELEMETRY_AGENTS=on make publish-platform      # the sign-in for engineers' AI agents, not more yet; without it, publishing turns that off
make telemetry-agents                          # the way in for them
TETRAGON=on make publish-platform              # report suspicious programs in tenants' pods; without it, publishing turns that off
make kubeconfig                                # build/kubeconfig with only the local clusters
make edge-up                                   # global edge
make down CLUSTER=<c> | down-prod | down-preprod | down-hub
make down-all                                  # everything, and build/ with its keys and the GitOps history
```

Without `PROVIDERS`, the render also writes output for the example `eks`, `gke` and `rke2` clusters under `build/gitops/clusters/<provider>/`, for review only; nothing local syncs it.

## Test layers

They are in [testing.md](../testing.md).

## What local can't tell you

- **A pod's cloud identity:** what a service may do to a bucket is tested, on an emulator that enforces it. How a pod gets that identity on EKS or GKE needs a real cluster.
- **DNS:** Route 53, Cloud DNS and external-dns aren't exercised. The edge models the routing intent, not a DNS provider's fallback behaviour.
- **GCS:** the `stored-bucket-gcs` composition is rendered and validated, never run.
- **Multi-AZ:** zone spread and PDBs apply but there's one tenant node, so zone behaviour isn't shown.
- **Storage beyond buckets** hasn't been exercised through the providers.
- **x86_64:** the emulator image has only been built for aarch64.
