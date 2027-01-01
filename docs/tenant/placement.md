# Regions and hostnames

You say which regions a service runs in, never which clusters. The platform maps each region to a cluster, gives the service a hostname per region and one global hostname, and routes global traffic by client geography.

## Providers and environments

```yaml
# .stonekey/<service>/values.yaml
placement:
  providers: [kind, eks]   # or ["*"] for all of them
```

With that list, the service runs on those providers, in the environments that have a folder next to that file. To go to a new one, add `.stonekey/<service>/<env>/values.yaml`. It may be
empty. The list will become mandatory, and until then a service without it runs everywhere.

- `kind` is always one of the providers, so that every service can be tried on a laptop.
- `production` needs `acceptance` too, because a version has to be healthy there first.
- Take one away and the service keeps running there as it was, until the platform removes it. The answer on your commit says so.

The names you can use are in the [inventory](../../platform/inventory/clusters.yaml). A wrong one fails the check, which lists the right ones.

## Global by default

```yaml
# .stonekey/<service>/values.yaml or .stonekey/<service>/<env>/values.yaml
placement:
  regions: [global]   # the default
```

`global` means every region the environment has in the platform's region registry ([`platform/inventory/regions.yaml`](../../platform/inventory/regions.yaml)):

| Environment | Regions |
| --- | --- |
| development | eu-west |
| beta | eu-west, us-east |
| acceptance | eu-central |
| production | us-east, eu-central |

Regions are logical: `us-east`, `eu-central` and `eu-west` mean the same thing on every provider. The platform maps them to each provider's real region and passes the real one to your pods as `global.providerRegion` and to your buckets as `BUCKET_REGION`.

## Running in fewer regions

Anything other than `[global]` needs a reason, which is recorded for audit in each service's `RENDER_INFO`:

```yaml
# .stonekey/<service>/production/values.yaml
placement:
  regions: [eu-central]
  regionalUnlock: "Customer data for EU tenants stays in the EU"
```

The render fails before anything is written when:

- a region list other than `[global]` has no `regionalUnlock`
- `global` is mixed with explicit regions
- a region isn't in the registry for that environment
- `placement` is set in a per-region values file
- a per-region folder exists for a region the service isn't placed in
- no cluster can host your namespace in a placed region

## Per-region overrides

A folder `.stonekey/<service>/<env>/<region>/` overrides values for that region only. It never adds the region; placement does that.

```yaml
# .stonekey/<service>/production/us-east/values.yaml
env:
  REGION_ROLE: secondary
```

## Hostnames

With `httpRoute.enabled: true`, each region gets:

- **Regional:** `<service>.<namespace>.<region>.<domain>`, served by that region only. It never fails over.
- **Global:** `<service>.<namespace>.global.<domain>`, served by the region that owns the client's geography.

The domain is per environment and comes from the registry (for example `prod.stonekey.localhost` on the local harness). `<service>` is the name of its folder. You can't choose a hostname: names are derived, so one service can never take another's. Vanity hostnames may come later as a platform feature. Every response carries an `x-stonekey-region` header naming the region that answered.

Global traffic moves to another region only when the owning region is unhealthy, never for load or latency:

| Region | Serves | Fails over to |
| --- | --- | --- |
| us-east | North and South America | eu-central, then eu-west |
| eu-central | Europe and Africa | eu-west, then us-east |
| eu-west | (no continent of its own) | eu-central, then us-east |
| Anything else | us-east | |

Failover changes where a request is served and which region's data it sees. A service with residency rules should opt out of global placement. A per-service "no cross-continent failover" setting doesn't exist yet.

How each target publishes DNS, and its current limits, is in [geo placement and routing](../platform/geo.md).
