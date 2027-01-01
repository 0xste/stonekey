# Structure, trade-offs and what is proven

## Structure

| | What it is | Owner |
| --- | --- | --- |
| **Hub** | The cluster that manages the others, one per cloud provider | Platform team |
| **Cluster** | Where services run. One entry in the inventory | Platform team |
| **Tenant** | One Git repository. `CODEOWNERS` decides who may do what | Service team |
| **Service** | A settings file. It names regions, never clusters or clouds | Service team |
| **Claim** | A request, such as "a bucket" | Service team asks, platform creates |
| **Kind of claim** | Bucket or Secret, for example, with its checks and tests | Anyone may propose one |

## Trade-offs
Reasons are in the [decisions](decisions/README.md).
- **Less freedom for teams:** one chart and a fixed list of things to claim, so one upgrade works for everybody.
- **Deleting a claim keeps its files.** They cost money until the platform team clears them.
- **The hub matters.** Services keep running without it, but nothing can be changed until it is back.
- **GitHub** handles sign-in, reviews and builds, and isn't open source.
- **Not worth it for a handful of services.** A hosted platform is cheaper then.

## Proven, on a laptop
- A service goes from a file to running, and tenants are kept apart.
- A hub that is deleted comes back from git and a backup, with its secrets and buckets, while services keep running.
- A push to another repository on GitHub is checked, and delivered to a cluster here.
- One three-machine cluster went from Kubernetes 1.35 to 1.36 unattended, in 8 minutes 22 seconds. None of 522 requests failed.

## Not proven
Any real cloud, delivery to production through GitHub, real load, several clusters upgrading in order, and running costs.

## Known limitations

- **A pod's cloud identity isn't tested.** The permissions are, on an emulator that enforces them. How a pod gets them on EKS or GKE needs a real cluster.
- **AWS Emulator keeps its buckets in memory.** They survive losing the hub, but not a restart of the emulator or this machine. Crossplane then makes them again, empty.
- **Garage doesn't support bucket tagging,** so `s3-compatible` buckets carry no ownership tags, and it serves one region (eu-central-1).
- **GCS is offline only.** The `stored-bucket-gcs` composition is rendered and schema-validated, never run.
- **Real targets are render-only.** `make render` writes their output for review; `dnsTarget` values in the inventory are placeholders.
- **Geo DNS on real targets is partial.** Route 53 geolocation alone can't do the strict next-region failover the local edge shows; GKE and RKE2 need geo records or a GSLB outside the chart ([geo.md](platform/geo.md)).
