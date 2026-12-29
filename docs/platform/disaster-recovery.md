# Disaster recovery

What the current design recovers from, and where it doesn't. RPO and RTO targets are open questions here, not commitments.

The principles in [spec.md](spec.md) make the platform responsible for recovering supported capabilities, within data-locality rules. Tenant workloads must keep running when the management plane is down, and management must be restorable without the failed cluster.

## The principle: clusters are disposable, git is the source of truth

Every cluster's desired state is in the GitOps repo: the platform layer under `platform/`, per-cluster state under `_cluster/`, hub tenancy under `_hub/`, and tenant services and claims under `<org>/<repo>/<service>/`. Nothing applied by hand survives a rebuild, and nothing needs to. Self-heal reverts drift (`make test` checks it). Bucket names are derived, not stored, so a rebuilt platform re-attaches to existing cloud resources.

## Failure modes

### A region goes down

Production is active/active. The global hostname moves a geography to the next region in its failover list only when the owning region is unhealthy; regional hostnames fail with their region. Locally this is tested end to end (`make test-geo`). On real targets, Route 53 or Cloud DNS geolocation alone can't do strict next-region failover, and a self-hosted RKE2 site needs a GSLB. Details and the data-locality trade-off are in [geo.md](geo.md).

### A workload cluster is lost

1. Recreate it with the same inventory entry. Locally: `make reset CLUSTER=<name>`, which deregisters it, deletes it, recreates it and registers it again.
2. The hub's ApplicationSets match the re-registered cluster by label and sync its platform components, tenancy and services.
3. The hub's claims never left. Crossplane's provider-kubernetes re-delivers each `<logical>-bucket` ConfigMap into the new cluster.

The cluster name is not part of the physical bucket name, so a replacement cluster with a different name in the same environment and region gets the same buckets. Its hub claims are new objects (`<cluster>--<logical>`), though, which is the open deletion decision below.

### The management cluster (hub) is lost

```mermaid
flowchart LR
  hub[(hub down)] -.->|no deploys, no reconcile| wl[workload clusters]
  wl -->|keep serving| users[clients]
```

- **Workloads keep serving.** Nothing in the request path depends on Argo CD or Crossplane. Deploys, rollbacks, drift correction and new cloud resources wait for the hub.
- **Rebuild without the failed hub:** `make up-hub`, then re-register each workload cluster (`make register CLUSTER=<c>`, or `make up CLUSTER=<c>` which skips creating a cluster that exists). Argo CD syncs everything from git again.
- **Claims and adoption:** Crossplane recomposes every claim. Physical names are deterministic and the external name is set to the derived name, so the provider observes existing buckets and adopts them instead of creating new ones. **Not yet verified** against real S3, GCS or a site's S3-compatible store; locally AWS Emulator and Garage live on the hub and their state dies with it.
- **Secrets:** restore OpenBao's latest backup (`make secrets-restore`), with the key that unlocked it, before the clusters are registered again. Locally the backups are on the hub itself, so they are lost with it.
- **On real targets:** one hub per environment tier limits a hub outage to that tier and keeps preproduction changes away from production. The hub's own state (registrations, Crossplane objects) is rebuildable from git plus cluster registration. Once Crossplane creates clusters (planned), a rebuilt hub must adopt the existing ones, not make new ones.

### The local storage restarts (local only)

AWS Emulator and Garage keep state in memory, so a restart deletes every bucket while the managed resources keep reporting Ready until the next poll. Locally providers poll every minute: about 54 s to recreate a bucket and about 62 s for its lifecycle configuration. This is the local equivalent of someone deleting a bucket out of band; with a provider's default 10-minute poll, that would go unnoticed for up to 10 minutes.

### The GitOps repo is unavailable

- **Running clusters keep running.** Argo CD can't sync new changes, but it doesn't remove what it can't fetch.
- **Recovery:** any clone has the full history. Restore it and point the repository Secret at it.
- **No deploys or rollbacks meanwhile:** both are commits. Break-glass is a reviewed change to the repo, so it waits too.

### The registry is unavailable

Running pods are unaffected. New pods on nodes without the image cached fail to start (scale-ups, rescheduling, new clusters). Locally the registry's data is a named volume (`stonekey-registry-data`) that survives `make down-all` but not `make down-all PURGE=1`.

## Data

The design recovers *placement and wiring*, not *data*:
- **Buckets:** no replication, versioning or backup is composed. A bucket lost in a region is lost.
- **Production deletion:** `forceDestroy` is off in production, so deleting a non-empty production bucket fails.
- **Elsewhere:** outside production, deleting a claim empties and deletes its bucket.
- **Open decision (SK-4.9):** moving a service between clusters in the same region creates a new hub claim and deletes the old one, which deletes the bucket outside production. The proposed fix is that claim removal never deletes cloud resources (leave `Delete` out of the bucket's `managementPolicies`), with removal a deliberate platform step.
- **Other capabilities:** no database or Kafka capability exists yet.

## Open questions

- **RPO and RTO** per capability and environment. None are set.
- **Data placement:** where primary data, replicas and backups live per capability, and which regions recovery may use.
- **Bucket protection:** versioning, replication or backups for production buckets.
- **Bucket deletion policy** (SK-4.9).
- **Geo failover per target:** Route 53 (EKS) and Cloud DNS (GKE) designs for strict next-region failover, and a GSLB for RKE2 sites.
- **Restore drill:** a hub rebuild on a real target that proves bucket adoption.
