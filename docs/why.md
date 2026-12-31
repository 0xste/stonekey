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
- Secrets are restored from a backup.
- One three-machine cluster went from Kubernetes 1.35 to 1.36 unattended, in 8 minutes 22 seconds. None of 522 requests failed.

## Not proven
Any real cloud, delivery through GitHub, real load, several clusters upgrading in order, and running costs.
