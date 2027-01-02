# Tenant guide

This guide is for service teams deploying on Stonekey. You keep a service repo with a few values files and claims. The platform renders them for every cluster your service belongs on, commits the output to a GitOps repo, and reconciles the workload and its infrastructure. You never run `helm install`, pick a cluster, or write to the GitOps repo.

**What works today:** the whole flow on local clusters, also [from a repository of its own](../platform/github-delivery.md). No real cluster runs yet. What works where is in the [checklist](../platform/status.md).

Everything you build against lives under `tenant/` in the Stonekey repo:

| Path | What it is |
| --- | --- |
| [`charts/workload/`](../../charts/workload/README.md) | The workload chart and its values reference |
| [`claims/`](../../claims/) | The claim APIs: [Bucket](../../claims/bucket/definition.yaml), [Postgres](../../claims/postgres/definition.yaml) and [Secret](../../claims/secret/definition.yaml) |
| [`tenant/example-service/`](../../tenant/example-service/README.md) | A complete service repo to copy from |

A change under `tenant/` changes what service teams see. Everything else in the repo is platform-internal and can change without touching your repo.

More on specific topics:

- [Claims](claims.md): buckets, databases and secrets, what your service gets from them, and planned claims.
- [Regions and hostnames](placement.md): global by default, regional unlock, hostnames and failover.

## The service repo

```text
.stonekey/
  <service>/                     the folder's name is the service's name
    values.yaml                  chart values for every environment
    claims/*.yaml                claims for every environment
    <env>/values.yaml            overrides for one environment
    <env>/claims/*.yaml          a claim with the same filename replaces the one above
    <env>/<region>/values.yaml   overrides for one region of that environment
    <env>/<region>/claims/*.yaml claims for one region
```

`.stonekey/` is at the top of the repository. The dot hides it in Finder and from some search tools, as with `.github/`. Each folder in it is a service, and its code can be anywhere. A service's name uses a-z, 0-9 and single dashes, and is in its object names and hostnames.
**Renaming the folder makes a new service.** The old one keeps running until the platform removes it.

The repository decides your namespace, `<org>--<repo>`, on every cluster. Neither name may contain `--`, so no other repository can end up in it. Repository names may use letters, digits and single dashes only (`--` is rejected), and `<org>/<repo>` at most 52 characters, so that namespaces such as `<org>--<repo>--postgres` fit too. A repository that was deployed before this limit may have up to 62. All services in one repository share its namespace. If you rename the repository, it keeps the namespace and hostnames it started with. The platform can reserve a cluster for some repositories.

Environments are `development`, `beta`, `acceptance` and `production`. Region folders (`<env>/<region>/`) only override; they never add a region. A region folder for a region the service isn't placed in fails the render. Placement itself goes in the values of the service or an environment, never in a region folder. See [Regions and hostnames](placement.md).

## Values

Values layer in this order, later wins:

```text
chart defaults < target overlay < service < env < env/region < platform identity
```

The target overlay (`eks`, `gke`, `rke2`, or `local` on the laptop harness) comes from the cluster, never from your repo. The platform identity layer comes last, so you can't override where the service runs or what its objects are called: `global.env`, `global.region`, `global.regions`, `global.providerRegion`, `global.placementMode`, `global.regionalUnlock`, `global.domain`, `global.geo`, `fullnameOverride` (set to the service's name) and `dns.target`.

A minimal service:

```yaml
# .stonekey/<service>/values.yaml
chart:
  name: workload                  # one of the approved charts, see below
  version: "0.2"                  # the newest 0.2.x
image:
  repositoryBase: my-org
  name: my-repo
  tag: <full commit>              # what the build tags it with
  digest: sha256:...              # from the build, see "Your image"
resources:
  requests:
    cpu: 100m
    memory: 128Mi
httpRoute:
  enabled: true
```

`chart` names one of Stonekey's approved [charts](../../charts/). Fixes arrive with your next delivery. Moving to a newer version, such as `"0.3"`, is your change, and you can try it in `.stonekey/<service>/development/values.yaml`
first. The version before the current one still works, an older one is refused.

The target overlay supplies the image registry. The chart fills in hardened defaults and fails the render with a message naming the key to fix when something is unsafe:

- At least 2 replicas, unless `availability.allowSingleReplica` is set. PDB `maxUnavailable: 1`, zone and node spread, rolling updates that never drop capacity, and a `preStop` sleep.
- CPU and memory requests are required.
- Non-root (UID/GID 2000), read-only root filesystem with a writable `/tmp`, all capabilities dropped, no privilege escalation, `RuntimeDefault` seccomp. List other directories the process writes to in `writablePaths`.
- Startup, liveness and readiness probes.
- Only `workloadType: deployment` is implemented. `statefulset`, `job` and `cronjob` fail the render for now.

The full values reference, with every key and its default, is the [chart README](../../charts/workload/README.md).

Your pods can reach each other, and nothing else: no other tenant and no internet address, unless you list it under [`network`](../platform/network-isolation.md#what-a-tenant-writes). Your namespace runs with the `restricted` Pod Security Standard, your pods run on tenant nodes only, and your Argo CD project can deploy only into your namespace. Only the kinds the chart renders are allowed; anything else is refused.

## Your image

**Only images built by the platform's workflow run,** because it signs them. Production and the local clusters refuse any other; elsewhere it
is reported. Call it from your own repository:

```yaml
jobs:
  build:
    permissions: { contents: read, packages: write, id-token: write }
    uses: <platform owner>/stonekey/.github/workflows/build.yml@main
    with:
      platforms: linux/amd64,linux/arm64   # only if it also has to run on an ARM machine, such as a Mac
```

- **It signs only what is built from your default branch.** The next step puts it in your values, or you copy the digest from the run's summary into `image.digest`.
- **The names of your repository and workflow go into a public log, for good.** Your code and image don't.
- **Each service gets about 100 requests a second from one address,** and about 1000 from everyone, on each cluster. Above that the caller gets a `429`. Lower them with [`httpRoute.limits`](../../charts/workload/README.md#httproute). A request may take 5 minutes to arrive, its body included.
  `X-Forwarded-For` has the caller's address, and only that.
- **Your services share a quota** on each cluster: 8 CPUs, 16 GB and 50 pods, and in production 32 CPUs, 64 GB and 200 pods. It counts what they request, for as many copies as they can grow to.
  A deploy that would go over it fails, and says by how much. For more, open a pull request on [`quotas.yaml`](../../platform/inventory/quotas.yaml) with the reason.
- **A service can't run as root, be privileged, or name a cloud role on its account.** Its cloud access comes from its claims.
- **Third-party images are refused.** The platform has [its own versions](../platform/kyverno.md#step-2-refuse) of common ones.
- **In your values** it is `repositoryBase: <your repository>`, and the `name` you gave the build. The registry and your organisation are filled in.
  [`greeter`](https://github.com/0xste/stonekey-example/tree/main/greeter) is a complete example.
- **For two kinds of processor** your Dockerfile has to build for the other one by itself, as Go can. The build doesn't emulate it.

### Deploying each new image

Add this job, and each build on your default branch opens a pull request with the new image. **Merging it is the deploy.**

```yaml
  deploy:
    needs: build
    if: needs.build.outputs.digest != ''
    permissions: { contents: write, pull-requests: write }
    uses: <platform owner>/stonekey/.github/workflows/image-pr.yml@main
    with: { service: <service>, digest: "${{ needs.build.outputs.digest }}" }
```

- **Once for the repository:** turn on "Allow GitHub Actions to create and approve pull requests", in Settings, Actions, General. It only opens them, and never approves or merges one.
- **With more than one person,** require an approval on your default branch. Otherwise any workflow there with write access could open a pull request and merge it itself.
- **The first time,** your values need an `image.tag` and an `image.digest`, with any value.
- **Each service has one pull request,** and a later build updates it.
- **GitHub doesn't start your own workflows on it,** as with every pull request that a workflow opens. Stonekey's check does run.

## Is it working?

| Look at | Shows | Locally |
| --- | --- | --- |
| Argo CD | What is deployed, and why a deploy fails | `make ui` |
| Grafana | Logs, metrics, traces, and [alerts](../platform/alerts.md) you get without setting anything up | `make telemetry-ui` |
| OpenBao | Your secrets' names. You enter the values here | `make secrets-ui` |

You sign in to each with GitHub. What you may do comes from your repository's `CODEOWNERS`
([who sees what](../platform/sign-in.md#who-sees-which-tenant)).

**A bad deploy:** revert the commit in your repository. That is a new deploy of the old version.

**A deploy that doesn't arrive** may be held by a [lock](../platform/locks.md): the platform has frozen that cluster or folder, for example
during an outage. The render says which lock and why.

## What your app should send

You get logs, request counts, response times, CPU and memory without doing anything. For traces, and links between them and your logs:

1. **Send traces with [OpenTelemetry](https://opentelemetry.io/docs/languages/).** The chart already sets where to (`OTEL_EXPORTER_OTLP_ENDPOINT`) and your
   service's name. In several languages you add it [without changing code](https://opentelemetry.io/docs/zero-code/).
2. **Write logs to standard output, with the trace's ID in each line.** Call it
   [`trace_id`](https://opentelemetry.io/docs/specs/otel/compatibility/logging_trace_context/), as in `{"level":"error","msg":"payment failed","trace_id":"0af7651916cd43dd8448eb211c80319c"}`.
   `traceId=...` works too. Many logging libraries can add it for you.
3. **Use OpenTelemetry's own names,** such as [`http.server.request.duration`](https://opentelemetry.io/docs/specs/semconv/http/http-metrics/). Libraries for
   common frameworks do. Put what differs per request, such as a user's ID, in a trace or a log and never in a metric: each new value is stored as a new metric.

In Grafana, open a log line and choose **Open the trace**. In a trace, open a span, one step of the request, and go to its logs. Both show only your own tenant's data.
What an app says about its cluster, namespace or pod is replaced by what the platform knows. Never put passwords or personal data in any of them.

The example service sends no traces yet.

## Rendering

`scripts/render.sh` calls `platform/render/stonekey-render.sh` from a Stonekey checkout. A repo outside the Stonekey monorepo sets `STONEKEY_ROOT` to that checkout.

```sh
make validate                      # check everything below without deploying; also scans for secrets
make render                        # every env, region and cluster; commits to the GitOps repo as stonekey-bot
PROVIDERS=kind make render         # only the local harness clusters
make diff                          # what the last render changed for this service
make log                           # render history for this service
```

The render validates placement and values for every environment before it writes anything, so an error means nothing was committed. An unknown key or a wrong type is an error too (`charts/workload/values.schema.json`). Each rendered service folder gets a `RENDER_INFO` file recording the cluster, placement, chart version and the values layers in order. In CI the same renderer runs as the render bot, and there's no separate deploy step: the commit is the deploy.

To check one values file against one target without the renderer:

```sh
helm template my-service charts/workload -f platform/targets/eks.yaml -f .stonekey/my-service/values.yaml
```

## Running against the local harness

The harness runs the whole flow on KIND clusters: a hub with Argo CD and Crossplane, and workload clusters that mimic EKS (buckets in AWS Emulator) or RKE2 (buckets in Garage). From the Stonekey repo root:

```sh
make up-prod                                               # hub + the production pair (us-east, eu-central)
cd tenant/example-service && PROVIDERS=kind make render && cd -
make status CLUSTER=local-prod-eu1                         # Argo CD apps and claims on the hub, pods on the cluster
make edge-up                                               # the global edge on localhost:8088
curl http://example-api.example-org--example-service.eu-central.prod.stonekey.localhost:8088/
curl -H 'x-client-geo: NA' http://example-api.example-org--example-service.global.prod.stonekey.localhost:8088/
```

`make up-preprod` brings up development and acceptance instead. The [local platform](../platform/local.md) page covers prerequisites and what the harness can't show.
