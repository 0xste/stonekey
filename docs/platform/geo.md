# Geography: placement, hostnames and failover

A service says which regions it runs in, never which clusters. The platform resolves regions to clusters, gives the service a hostname per region plus one global hostname, and routes global traffic by client geography. This page covers spec items SK-5.1 to SK-5.6 ([spec.md](spec.md)).

## SK-5.1 Placement is global by default

```yaml
# .stonekey/<service>/values.yaml (or .stonekey/<service>/<env>/values.yaml)
placement:
  regions: [global]   # the default: every region the environment has in the registry
```

The renderer expands `[global]` to the environment's regions in `platform/inventory/regions.yaml`, then places the service on the first cluster per provider in each region whose `tenants` include the service's namespace (`platform/inventory/clusters.yaml`).

## SK-5.2 Opting out needs a recorded reason

```yaml
placement:
  regions: [eu-central]
  regionalUnlock: "Customer data for EU tenants stays in the EU"
```

The render fails, before anything is written, when:
- a region list other than `[global]` has no `regionalUnlock`
- `global` is mixed with explicit regions
- a region isn't in the registry for that environment
- `placement` is set in a per-region values file
- a per-region folder exists for a region the service isn't placed in
- no cluster in any provider can host the namespace in a placed region

The reason is recorded in each service's `RENDER_INFO`, so the GitOps repo's history is the audit trail. Stamping it on the rendered objects as an annotation is still to do.

Implemented in `platform/render/stonekey-render.sh` and the chart's validation (`charts/workload/templates/_helpers.tpl`); tested in `platform/render/tests/render.bats` and `charts/workload/tests/base/placement/`.

## SK-5.3 The region registry

`platform/inventory/regions.yaml` is platform-owned and readable by teams. Regions are **logical**: one placement vocabulary for every provider. Teams, hostnames, the `x-stonekey-region` header, GitOps paths and bucket names all use the logical name, so a service doesn't change when a region is served by another provider.

The registry maps each logical region to every provider's real region or site. The renderer fails if a cluster's provider has no mapping for its region, and passes the real one to the chart as `global.providerRegion` (label `stonekey.xyz/provider-region`) and to Crossplane as the bucket's region.

| Logical region | eks | gke | rke2 | kind |
| --- | --- | --- | --- | --- |
| us-east | us-east-1 | us-east1 | us-east-dc1 | us-east-1 |
| eu-central | eu-central-1 | europe-west3 | eu-central-dc1 | eu-central-1 |
| eu-west | eu-west-1 | europe-west1 | eu-west-dc1 | eu-west-1 |

The rke2 site names are examples; a self-hosted platform uses its own. The registry also lists each environment's regions, its DNS domain per provider, and the geo routing table:

| Region | Serves continents | Failover order |
| --- | --- | --- |
| us-east | NA, SA | eu-central, eu-west |
| eu-central | EU, AF | eu-west, us-east |
| eu-west | none | eu-central, us-east |
| default (any other geography) | us-east | |

Continent codes follow the Route 53 / Cloud DNS geolocation set. The registry is the only place regions are defined; the renderer, the chart (through `global.geo`) and the local edge all read it.

## SK-5.4 Regional and global hostnames

For an exposed service (`httpRoute.enabled: true`) each region renders:
- **Regional:** `<service>.<namespace>.<region>.<domain>`, with the logical region (`example-api.example-org--example-service.eu-central.prod.stonekey.localhost`). Always individually addressable, for debugging, pinning, and clients bound to a region by data rules.
- **Global:** `<service>.<namespace>.global.<domain>`. Routed by geography (SK-5.5).

`fullnameOverride` is set to the name of the service's folder by the renderer, so hostnames use the service name. The chart accepts no other hostname, and refuses a route without one. Every response carries `x-stonekey-region` with the logical region (an HTTPRoute response-header filter), so clients and on-call can see which region answered.

## SK-5.5 Strict routing by geography, failover only when unhealthy

A client is served by the region that owns its geography. Traffic moves to the next region in that region's failover list only when the owning region fails its health check. It never moves for load or latency. Regional hostnames don't fail over; they fail with their region.

```mermaid
flowchart LR
  c[EU client] -->|global hostname| edge{Geo routing}
  edge -->|healthy| eu[eu-central]
  edge -.->|eu-central unhealthy| next[next in its failover list]
```

Each target publishes DNS differently. The regional record needs the cluster's ingress address, which the renderer sets as `dns.target` from the inventory's `dnsTarget`; the example values there are placeholders.

**EKS (partial).** The chart renders an external-dns `DNSEndpoint` (`dns.geoProvider: aws`): a plain record per regional hostname, and one Route 53 geolocation record per continent (plus a default) for the global hostname. Route 53 geolocation alone doesn't fail over to the *next region*: an unhealthy geolocation record falls back to the enclosing geography and then to the default record, so EU clients would land on the default region instead of the failover list. Strict failover needs nested failover records (geolocation pointing at a failover alias) or a traffic policy.

**GKE (partial).** The chart renders only the regional record (`dns.geoProvider: none`). Cloud DNS geolocation routing policies can't be expressed through a `DNSEndpoint`, so the platform owns the global hostname outside the chart: a Cloud DNS geo routing policy (with health checks), or a global load balancer. Like Route 53, a Cloud DNS geo policy alone doesn't fail over to the next region in the list.

**RKE2 (not built).** There's no managed geo DNS, so DNS is off by default. Regional records can still be published by external-dns against the site's DNS (RFC2136, PowerDNS) by enabling `dns`. The global hostname needs a GSLB such as k8gb, or an edge proxy in front of the sites like the one Stonekey runs locally.

**Locally (implemented).** `make edge-up` runs one Envoy container on the `kind` network at `localhost:8088`, generated from the inventory and registry by `local/edge/edge-config.py`:
- Regional hostnames go to that region's workload cluster only.
- The global hostname matches on an `x-client-geo` header that stands in for GeoIP, and routes to a priority list: the owning region first, then its failover order. The edge reads that header before the cluster's gateway removes it, so a service never sees it. It also tells the gateway who calls (`x-caller-address`), which [counts requests](hardening.md#public-networking) by it.
- Active health checks hit each cluster's `health.stonekey.localhost/healthz` route on NodePort 30080 every 2 s, on every node of the cluster.
- The port is stripped from `Host` before matching (`strip_any_host_port`).

## SK-5.6 Active/active production

Production runs in us-east and eu-central at the same time, with no primary at the platform level. A service can still record a role per region as an ordinary per-region override. Locally the pair is `local-prod-us1` and `local-prod-eu1` (`make up-prod`); they also use different storage (`s3` and `s3-compatible`), so the pair exercises both an EKS-like and an RKE2-like cluster.

## Data locality and failover

Failing EU traffic over to us-east changes where requests are served. A service with residency constraints opts out of global placement (SK-5.2). The failover list is platform-wide today; a per-service "no cross-continent failover" setting doesn't exist yet. Each region gets its own buckets (the logical region is part of the bucket name hash, so the name doesn't depend on the provider), and there's no replication, so a request that fails over sees the other region's data.

## How it's tested

`make test-geo` (`local/scripts/geo-e2e.sh`), with the prod pair and the edge up:
1. waits until every edge upstream has been healthy for 10 s straight (a fresh edge treats hosts as unhealthy until checked, and a recently restarted cluster flaps)
2. each regional hostname reaches its own region
3. NA and SA reach us-east, EU and AF reach eu-central, AS and requests without a geo header reach the default region
4. stopping every node of `local-prod-us1` moves NA traffic to eu-central (about 8 s), EU traffic is unaffected, and the us-east hostname returns 503
5. restarting it brings NA traffic back (about 60 s; the wait allows 180 s)
