# What works where

Every PR that changes a capability updates its row here. The order of work is in the [roadmap](roadmap.md), and the
details are in the [spec](spec.md).

- ✅ built, and tested there
- 🟡 built, but only checked without a cluster of that kind
- ⛔️ not built
- ➖ not needed there

**No real cloud or RKE2 cluster has been tried yet,** so only KIND has a ✅.

| Capability | Implementation | KIND | GCP (GKE) | RKE2 | AWS (EKS) |
| --- | --- | --- | --- | --- | --- |
| **Running services** | | | | | |
| Deployments with safe defaults | `workload` Helm chart | ✅ | 🟡 | 🟡 | 🟡 |
| Continuous deployment from Git | Argo CD | ✅ | ⛔️ | ⛔️ | ⛔️ |
| Requests from outside | Envoy Gateway | ✅ | ⛔️ | ⛔️ | ⛔️ |
| Regional failover for the global hostname | Local edge; Route 53 on AWS | 🟡 [^geo] | ⛔️ | ⛔️ | 🟡 |
| Scheduled and one-off jobs | Workload chart | ⛔️ | ⛔️ | ⛔️ | ⛔️ |
| Canaries | Not decided | ⛔️ | ⛔️ | ⛔️ | ⛔️ |
| Scaling on events | KEDA | ⛔️ | ⛔️ | ⛔️ | ⛔️ |
| **Delivery** | | | | | |
| What a change does to a service, and its risk ([`make review-change`](change-review.md)) | The CLI, no cluster needed | 🟡 | 🟡 | 🟡 | 🟡 |
| A team hears of a platform change that matters to it, in an issue that follows the change ([how](change-review.md#built-the-first-version)) | GitHub Actions, the GitHub App | 🟡 | ⛔️ | ⛔️ | ⛔️ |
| Automatic delivery from a service's own repository, outside production | GitHub Actions ([how](github-delivery.md)) | 🟡 | 🟡 [^gke] | 🟡 | 🟡 |
| Automatic delivery to production, one region at a time | GitHub Actions, Argo CD | ➖ | 🟡 [^rollout] | 🟡 [^rollout] | 🟡 [^rollout] |
| Switching a service off on a laptop, and its data stays | [`make service-off`](where-a-service-runs.md#turning-one-off-on-a-laptop) | ✅ | ➖ | ➖ | ➖ |
| Freezing a tenant, region or cluster | Lock files | 🟡 | 🟡 | 🟡 | 🟡 |
| Signed tenant images: production delivery refuses an unsigned one | Cosign | 🟡 [^sign] | 🟡 [^sign] | 🟡 [^sign] | 🟡 [^sign] |
| Our own nginx for tenants, signed and with its provenance | BuildKit, Cosign | 🟡 [^sign] | 🟡 [^sign] | 🟡 [^sign] | 🟡 [^sign] |
| Our own checked copies of others' images | Cosign, Grype | ⛔️ | ⛔️ | ⛔️ | ⛔️ |
| **What a service can ask for** | | | | | |
| Buckets | Crossplane | ✅ | 🟡 | 🟡 | 🟡 |
| Only its own service can use a bucket | Workload identity | ✅ [^access] | 🟡 | ⛔️ | 🟡 |
| Encrypted, never public, old versions kept in production | Crossplane | ✅ [^access] | 🟡 | ⛔️ | 🟡 |
| Secrets | OpenBao, Secrets Store CSI driver, Crossplane | ✅ | ⛔️ [^bao] | ⛔️ [^bao] | ⛔️ [^bao] |
| Tenants enter their own secrets | OpenBao's page, Dex, access from `CODEOWNERS` | ✅ [^github] | ⛔️ | ⛔️ | ⛔️ |
| A Postgres database that stays when its file on the hub goes, without a password | CloudNativePG, Crossplane, OpenBao | 🟡 [^postgres] | ➖ | 🟡 | ➖ |
| Postgres: a team can claim a database, and only its service signs in, with its own identity | CloudNativePG, OpenBao, Secrets Store CSI driver | 🟡 [^claim] | ⛔️ | 🟡 | ⛔️ |
| Postgres: schema changes, backups, standby copies | Flyway and CloudNativePG | ⛔️ | ⛔️ | ⛔️ | ⛔️ |
| Moving a service to another cluster keeps its bucket | Crossplane | ✅ | ⛔️ | ⛔️ | ⛔️ |
| A bucket whose claim is removed stays with its files, and claiming it again gives it back ([how](data-deletion.md)) | The renderer, Crossplane | ✅ | ⛔️ | ⛔️ | ⛔️ |
| Handing a bucket to another service or tenant | Agreed ([design](moving-buckets.md)), not built | ⛔️ | ⛔️ | ⛔️ | ⛔️ |
| **Safety** | | | | | |
| Tenants kept apart in the cluster and on the hub; one's broken setup doesn't hold up another | Argo CD projects, namespaces | ✅ | 🟡 | 🟡 | 🟡 |
| Argo CD deploys a tenant with an identity that can only make that tenant's kinds, in its namespace | Argo CD impersonation, Kubernetes roles | ✅ | 🟡 | 🟡 | 🟡 |
| A tenant's setup comes from an identity that can only make the kinds in one, in tenants' own namespaces, and say what a tenant may have ([how](tenant-setups.md)) | Argo CD impersonation, Kubernetes roles and admission rules | 🟡 | 🟡 | 🟡 | 🟡 |
| Network closed by default, encrypted between nodes | Cilium | ✅ | ⛔️ | 🟡 | ⛔️ |
| The hub's own programs closed to each other, but for a list | Network rules ([design](hub-network.md)): every namespace but Kubernetes' own two | ✅ | ⛔️ | ⛔️ | ⛔️ |
| Crossplane's plugins make only their own kinds, and read only their own Secrets | Kubernetes rights, one set for each plugin | ✅ | 🟡 | 🟡 | 🟡 |
| Crossplane itself starts programs and changes Secrets only in its own namespace, and can't act as others. It can still read every Secret | Kubernetes rights and a rule on the hub | ✅ | 🟡 | 🟡 | 🟡 |
| Nothing on the hub runs with root's rights, but for what has to read the node | Pod Security, restricted in every namespace | ✅ | ⛔️ | ⛔️ | ⛔️ |
| Image policy (digest), report only | Kyverno | ✅ | 🟡 | 🟡 | 🟡 |
| Refusing a tenant's change to a platform-owned object | Kyverno | ✅ | 🟡 | 🟡 | 🟡 |
| Refusing root and privileged services, before the cluster does | chart | ✅ | 🟡 | 🟡 | 🟡 |
| A quota for each tenant, by environment; a deploy that would go over it fails before it is written | Renderer, `ResourceQuota` | ✅ | 🟡 | 🟡 | 🟡 |
| Refusing another tenant's hostname, and a cloud role on a service's account | Kyverno, and the chart before it | ✅ | 🟡 | 🟡 | 🟡 |
| Refusing unsigned images, in production and on local clusters | Kyverno | ✅ | 🟡 | 🟡 | 🟡 |
| A service doesn't see headers that a stranger forged, and its answers don't say what it runs on | Envoy Gateway | ✅ | ⛔️ | ⛔️ | ⛔️ |
| Limits on requests, for each caller and service, and on connections and slow requests | Envoy Gateway ([values](../../platform/workload/gateway/gateway.yaml)) | ✅ | ⛔️ | ⛔️ | ⛔️ |
| One sign-in for the platform's tools (OpenBao, Argo CD, Grafana, the traffic map) | Dex, with GitHub | 🟡 [^github] | ⛔️ | ⛔️ | ⛔️ |
| Watching what runs: reports only | Tetragon ([design](runtime-security.md)) | ✅ [^tetragon] | ⛔️ | ⛔️ | ⛔️ |
| The Postgres operator runs only where there is a database, and reads Secrets only in the databases' namespaces | CloudNativePG, turned on by Crossplane; its rights are ours | 🟡 [^postgres] | ➖ | 🟡 | ➖ |
| Audit trail | OpenBao, Dex, Kubernetes ([design](audit.md)) | 🟡 | ⛔️ | ⛔️ | ⛔️ |
| **Operating it** | | | | | |
| Creating clusters | Scripts on KIND; Cluster API for one local cluster so far, which the hub also registers ([design](clusters.md)) | ✅ | ⛔️ | ⛔️ | ⛔️ |
| Metrics, logs and traces | OpenTelemetry, Grafana | ✅ [^telemetry] | ⛔️ | ⛔️ | ⛔️ |
| Hourly backups of secrets, and putting one back | OpenBao | 🟡 [^bao] | ⛔️ | ⛔️ | ⛔️ |
| Recovery drill: losing the hub | `make drill-hub` | ✅ | ⛔️ | ⛔️ | ⛔️ |
| Recovery drills: losing a cluster, or the GitOps repo | Our own scripts | ⛔️ | ⛔️ | ⛔️ | ⛔️ |
| Dashboards | Ours, and the vendors' own ([list](observability.md#built-so-far)) | ✅ | ⛔️ | ⛔️ | ⛔️ |
| Alerts | Grafana ([list](alerts.md)) | 🟡 [^alerts] | ⛔️ | ⛔️ | ⛔️ |
| Platform upgrades, in steps | Agreed ([design](upgrades.md)), not built | ⛔️ | ⛔️ | ⛔️ | ⛔️ |

[^geo]: Tested before Cilium became the network, and not since.
[^gke]: The only GKE cluster in the inventory is a production one, so nothing is delivered there yet.
[^access]: On AWS-like storage. On the self-hosted kind (Garage) it isn't built ([why](claims-next.md#2-bucket-safety)).
[^bao]: The claim is the same everywhere, but OpenBao only runs on a local hub so far: one copy, no TLS, and unlocked by a key made on the machine. Its hourly backups go to storage next to the hub.
[^github]: With made-up people, and on a laptop [real GitHub accounts](local.md#signing-in-with-the-real-github) too; tried with one person in Grafana. Someone removed from `CODEOWNERS` keeps access until the next deploy; the daily check is not built.
[^tetragon]: Off by default, as it takes about 170 MB of memory on each node that runs tenants.
[^rollout]: Tried on KIND with acceptance and two production regions. No workflow runs it yet: that needs a hub GitHub can ask.
[^telemetry]: Real hubs need object storage, and a check of which cluster is sending.
[^sign]: Tried on a local cluster with an image signed on GitHub: accepted for its own tenant, refused for another. On a laptop, images made there are signed with a key made there.
[^postgres]: The operator was tried through a deploy of the platform on a cluster the hub made: it goes on for a database, and off after the last. The database was tried by hand there: a row stays with a new pod and without the file on the hub, and another team's database can't reach it. Not yet on a cluster KIND made.
[^claim]: Experimental, and production refuses it. The parts were put on a cluster by hand, as Crossplane would: the service signs in, a new certificate comes without a restart, another service is refused, and the data is there after its claim was removed and came back. Not yet through a deploy, and the checks for it in `make test` haven't run.
[^alerts]: Those for OpenBao's backup, certificates, the platform's own deploys, running out of memory, slow services, objectives, refused calls and changes outside git haven't been tried on a hub. There is none yet for clusters that the hub makes.
