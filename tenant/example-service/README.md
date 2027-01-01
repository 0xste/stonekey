# example-service

An example **tenant repo** for Stonekey. It holds only intent: who the service is, its values per
environment, and the infrastructure it needs. The platform does the rest:
- rendering the common workload chart for every cluster
- placing it in the right regions
- RBAC
- syncing
- provisioning

```text
.stonekey/example-api/                  a service, named after its folder
  values.yaml                          values for every environment, and the providers it runs on
  claims/bucket.yaml                   Bucket claim (Crossplane on the hub provisions it)
  <env>/values.yaml                    it runs in this environment (development, beta, acceptance, production), and its overrides
  <env>/claims/*.yaml                  per-environment claim (same filename replaces the one above)
  <env>/<region>/values.yaml           per-region overrides (only for regions the service is placed in)
scripts/render.sh                      thin wrapper around the platform renderer
```

## The loop

```bash
make validate      # check values, claims and rendered manifests; deploys nothing
make render        # render every env/region/cluster and commit to the GitOps repo as stonekey-bot
PROVIDERS=kind make render    # kind clusters only (skips the example eks/gke/rke2 output)
                   # -> the running local clusters reconcile the commit immediately
make deploy        # same as render (kept for muscle memory)
```

That's the whole developer loop. Commits to the GitOps repo are reconciled by Argo CD on the hub
straight away; there's no separate publish step. Nobody commits to the GitOps repo by hand: it
refuses non-bot commits, as a real GitOps repo would through branch protection.

This example lives inside the Stonekey repo (`tenant/example-service`), so `scripts/render.sh` finds
the renderer ([`platform/render/stonekey-render.sh`](../../platform/render/stonekey-render.sh)) two
directories up. It renders the [workload chart](../../charts/workload/) against the
[platform inventory](../../platform/inventory/). A tenant repo of its own sets `STONEKEY_ROOT` to a
Stonekey checkout.

## Values precedence

```text
chart defaults < platform target overlay < service < env < env/region < platform identity (global.*)
```

You never choose a target overlay or a cluster. Each cluster's target (eks, gke, rke2,
or local on the laptop's kind clusters) comes from the platform inventory, and the platform identity (env, region, domain)
is applied last, so it can't be overridden.

## Regions: global by default

Every service is **global** by default: it deploys to every region of each environment in the
platform's region registry (production = us-east + eu-central, logical regions), and it gets:

| Hostname | Routes to |
|---|---|
| `example-api.example-org--example-service.us-east.<env domain>` | that region only |
| `example-api.example-org--example-service.eu-central.<env domain>` | that region only |
| `example-api.example-org--example-service.global.<env domain>` | the region that owns the client's geography; the other region only if it's down |

To run in fewer regions you have to unlock it explicitly, and the reason is kept for audit:

```yaml
# .stonekey/example-api/production/values.yaml
placement:
  regions: [eu-central]
  regionalUnlock: "EU data residency"
```

An unknown region, a missing unlock, or overrides for a region you aren't placed in all fail the
render before anything is written. More in [docs/platform/geo.md](../../docs/platform/geo.md).

## What the platform guarantees (chart defaults)

- **Availability:** at least 2 replicas, a PDB (`maxUnavailable: 1`), zone and hostname spread, rolling updates that never drop capacity, and a preStop drain.
- **Security:** non-root, read-only root filesystem (add `writablePaths` for anything else), no privilege escalation, all capabilities dropped, the RuntimeDefault seccomp profile, and no service-account token unless you ask for one.
- **Probes:** startup, liveness and readiness. **Resources:** requests are required.
- **Tenancy:** your namespace runs with the `restricted` Pod Security Standard, your pods run on tenant nodes only, and your Argo CD project can only deploy into your namespace.

## Known limits (local sandbox)

- The Bucket is real S3 *API* behaviour: AWS Emulator on EKS-like clusters, Garage on RKE2-like ones. What it can't show is in [local.md](../../docs/platform/local.md#what-local-cant-tell-you).
- Your code reads the bucket from ConfigMap `<logical>-bucket` (`BUCKET_NAME`, `STORAGE_PROVIDER`, `BUCKET_REGION`, plus `AWS_REGION` and `AWS_ENDPOINT_URL` for S3 and S3-compatible storage). Which storage backs it depends on the cluster, never on your repo.
- Each region gets its own bucket, and there's no cross-region replication. A request that fails over sees the other region's data.
