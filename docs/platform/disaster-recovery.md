# Outages and recovery

What stops when something breaks, what keeps going, and in which order to bring it back. The targets are
[decided](recovery-drills.md#decided): a hub is back within 1 hour, and at most 1 hour of secret values may be lost.

**Three rules:**
1. **Users first.** A tenant's service in production runs in more than one region, and never needs a hub to answer a request. So
   move traffic first, and repair second.
2. **Repair in the order things depend on each other,** below. Most of what went wrong here was one step waiting for a later one.
3. **Rebuild, don't repair by hand.** Everything is in git, and what is changed by hand is put back.

## The principle: clusters are disposable, git is the source of truth

Every cluster's desired state is in the GitOps repo: the platform layer under `platform/`, per-cluster state under `_cluster/`, hub tenancy under `_hub/`, and tenant services and claims under `<org>/<repo>/<service>/`. Nothing applied by hand survives a rebuild, and nothing needs to. Self-heal reverts drift (`make test` checks it). Bucket names are derived, not stored, so a rebuilt platform re-attaches to existing cloud resources.

## What stops, and what doesn't

"Tried" is on the local clusters. Nothing has been tried on a cloud yet.

| Outage | Keeps going | Stops | What to do | Tried |
| --- | --- | --- | --- | --- |
| **A pod or a node** | The service's other copies | Nothing, with more than one copy | Nothing: Kubernetes replaces it | Pods |
| **A whole region** | Other regions, which take its traffic | Services that run only there | Nothing for traffic. Then rebuild its clusters | Yes, `make test-geo` |
| **A workload cluster** | Other regions, the hub | Services that run only there | [Rebuild it](#a-workload-cluster) | Yes |
| **A hub** | Every service, on all its clusters | Deploys, cloud resources, new secret values, dashboards, alerts. New pods that read a secret as a file wait | [Rebuild it](#a-hub) | Rebuilt. Adopting existing buckets not yet |
| **A hub and a workload cluster** | Other regions | Both of the above | The hub first: it installs everything on the cluster | Yes |
| **OpenBao** | Running pods, with the values they have | New values, new pods that read a secret as a file | Kubernetes restarts it, and it unlocks by itself. Lost its data: `make secrets-restore` | Yes |
| **Kyverno** | Running pods | Tenants' new pods are refused, so also scaling and moving | Argo CD puts it back. Never scale it to zero: that lets everything in | Yes |
| **Telemetry** | Everything else | Dashboards, alerts | Nothing is urgent. Logs wait on the nodes for up to a day, metrics for a few minutes | Logs |
| **Dex, or GitHub's sign-in** | Everything, and people already signed in | New sign-ins | Wait, or use the tool's emergency account | No |
| **The GitOps repo** | Everything that runs | Deploys and rollbacks, as both are commits | Point the hub at the mirror (not built yet), or at any clone | No |
| **The image registry** | Running pods | New pods on nodes that don't have the image | Wait. Don't restart things meanwhile | No |
| **A bad change, everywhere at once** | What the change didn't touch | What it did | Revert the commit. Argo CD doesn't wait for the failed one | For a service |

**More than one at a time:** go down this list, and stop at the first one that is broken.
1. Traffic goes to a healthy region.
2. The hub that installs the broken clusters.
3. The broken clusters, production first, one region at a time.
4. Telemetry. Nobody's service waits for it.

## The order to bring things back

Each needs the ones above it. The right column is what happens when it comes too late.

| | On a hub | Because |
| --- | --- | --- |
| 1 | The key that unlocks OpenBao, the GitOps repo, the image registry | They are outside the hub on purpose. Without the key, no secret can be read again |
| 2 | Argo CD | It installs everything below |
| 3 | Crossplane, OpenBao, Dex | Tenants' setup is made of these |
| 4 | OpenBao's sign-in for people | Tenants' setup adds roles to it, and isn't healthy without it |
| 5 | Tenants' setup and claims | Crossplane finds the existing buckets by name |
| 6 | OpenBao's values, from the last backup | Clusters that are registered first find no values, so pods that need one wait |
| 7 | The workload clusters, production first | They get everything from the hub |
| 8 | Telemetry | Last: it reports on the others |

| | On a workload cluster | Because |
| --- | --- | --- |
| 1 | Cilium | No other pod starts without a network |
| 2 | Kyverno and its policies | Tenants' pods are refused until it answers |
| 3 | The secrets driver, the gateway | A service that needs a secret or a route waits for these |
| 4 | Tenants' services | |
| 5 | The collector and the metrics tools | Last |

Argo CD tries again until each step works, so on a workload cluster this order mostly makes itself. On a hub, `make up-hub` does it,
up to step 5. Restoring the values is a person's decision.

## Step by step

### A workload cluster
1. Recreate it with the same inventory entry. Locally: `make reset CLUSTER=<name>`.
2. The hub recognises it by its labels, and installs the platform, tenants' setup and services.
3. Its claims never left the hub. Crossplane sends each bucket's settings to the new cluster.

A bucket's name doesn't contain the cluster's, so a cluster with another name in the same environment and region gets the same
buckets. Its claims are new objects on the hub, though, which is the open deletion decision below.

### A hub
Locally, `make drill-hub` does all of this and checks the result.

1. `make up-hub`. It needs nothing from the lost one but the key and the GitOps repo.
2. `make secrets-restore FROM=<backup>`, before any cluster is registered. A restore is never forced: OpenBao refuses a backup made
   with another key, and forcing one locks it for good.
3. `make register CLUSTER=<name>` for each workload cluster, production first.
4. Check that no bucket was made anew: names come from the claim, so Crossplane should find the existing ones. Tried
   locally, where all five were found again, and **not** against a real cloud.

### The local storage (local only)
AWS Emulator keeps buckets in memory, so restarting it, or this machine, deletes them. Losing the hub doesn't. Garage keeps them on a volume. Crossplane looks every minute, and has them back after
about a minute. With a real provider's usual 10 minutes, a bucket someone deleted by hand would be gone for that long.

## What has really gone wrong

All on the local clusters. The pattern: **one part waits for another that comes later,** or **something is too busy and looks broken.**

| What we saw | Why | Since then |
| --- | --- | --- |
| A new hub never became healthy | Tenants were in git already, and their setup waited for a sign-in that a later step turned on | Its own step, before the wait |
| A fix wasn't deployed for up to 20 minutes | Argo CD kept trying the broken commit first | It gives up as soon as there is a new one |
| A deploy took over two minutes to start, once in 14 commits | The hub reads git through a folder shared with the laptop, which was seconds behind. Argo CD got a broken answer, and asked again much later | The commit is announced once the hub can read it |
| Restoring secrets failed on every cluster | The server had no disk to unpack the backup on | The cluster test restores one each time |
| Argo CD restarted over and over, and deploys were late | The machine was busy, so it answered slowly, and its health check gave up on it | More patience, and less memory for the API servers. Services were never affected |
| A cluster's own network crashed after a restart | Restarting the machine reset a limit | `make up` sets it each time |
| New clusters failed to start | An image registry kept timing out | The same images from another one |
| Two apps ran on old settings after a change | They read them only when they start | They restart when their settings change |
| A tenant removed and added back within minutes got stuck | Its project was still being deleted, and waited for the new applications to go | Not fixed. Remove it again, wait until its project is gone, then add it |
| A tenant removed right after a failed deploy stayed on the hub | Argo CD finishes retrying the failed one first, which can take about 25 minutes | Not fixed, it goes by itself. The test waits for the retries to end |
| A service now and then couldn't reach another by name | Each lookup asked the internet provider's DNS server first, and that one failed | The chart tries a full name as it is first |
| A removed tenant hung | Its access went before the things that needed it for cleaning up | The project now goes last |

**So, for the next design:** ask what it waits for on an empty hub, and give a health check more time than a busy machine needs.

## Data

The design recovers *placement and wiring*, not *data*:
- **Buckets:** in production, S3 and GCS keep old versions for 30 days. Nothing is copied to another region, so a bucket lost with its
  region is lost. A copy elsewhere is up to the tenant.
- **Removing a claim never deletes files.** A bucket with something in it stays until a person empties it, and [can be given back](data-deletion.md).
- **Moving a service to another cluster in the same region keeps its bucket** ([how](moving-buckets.md)).
- **Other capabilities:** no database or Kafka capability exists yet.

## Open questions

- **Time and data targets for tenants' own data,** per environment. Those for the platform are decided.
- **Region failover per target:** designs for Route 53 (EKS) and Cloud DNS (GKE), and something for RKE2 sites.
- **Who decides** to move traffic or to restore, once there is more than one person.
