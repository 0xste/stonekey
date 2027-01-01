# Spec: Stonekey on Google Cloud

Status: **draft.** Nothing here is built or tried on a real account. Facts were looked up on 1 January 2027. What could not be confirmed says so.

## Goal
Stonekey runs inside an existing Google Cloud organisation, in new projects of its own. Many tenants share its clusters. What one tenant claims is out of reach of the others, and nothing but a tenant's own web address can be public.

## In short
1. The organisation hands over one folder, private networks, DNS and a billing account. Stonekey makes everything inside the folder.
2. One project for the hub, one per environment for clusters, and **one per tenant and environment for what that tenant claims**.
3. GKE Standard with private control planes and our own Cilium. No Autopilot, no Dataplane V2.
4. **Crossplane makes these clusters, not Cluster API,** until Cluster API's GKE support is ready. This is an exception to [decision 19](../decisions/0019-cluster-api-makes-clusters.md).
5. No stored keys: a pod's own Kubernetes identity is its Google identity.
6. Removing a claim ends the access at once. A batch job cleans up later, and Google keeps deleted files for 30 more days in production.
7. IPv4 only inside. Our own Cilium and IPv6 exclude each other on GKE today.

## What it expects, and what it makes

| The organisation hands over | How |
| --- | --- |
| A folder, with its own organisation policies already on it | Folder number |
| A billing account that new projects may use, and enough project quota | Account number, and the right to link projects to it |
| Three private networks: for the hub, for production, for everything else. Each in a [Shared VPC](https://docs.cloud.google.com/vpc/docs/shared-vpc) host project, with subnets and address ranges for nodes, pods and services in each region | Network and subnet names. GKE gets [its roles in the host project](https://docs.cloud.google.com/kubernetes-engine/docs/how-to/cluster-shared-vpc) |
| A connection between them that reaches private control planes ([below](#private-control-planes)) | Already in place |
| A way out to the internet with an address list: a central firewall, or Cloud NAT | Already in place |
| Private DNS zones, and one public zone if tenants may be public | Zone names |
| A collector for audit logs, set on the folder | Already in place |
| Three rules only it can set: how long deleted files are kept, who may shut down a project, and [where pods may reach](#isolation-of-what-tenants-claim) | Made by the organisation, from our files |

| Stonekey makes | With |
| --- | --- |
| The hub's project and the first hub | The laptop, once |
| Cluster projects, clusters and nodes | The hub's `clusters` identity |
| Tenants' projects | The hub's `projects` identity, which can make and set up projects in the folder, and can't reach a cluster |
| Buckets, keys, roles and DNS records in them | One identity per kind of claim |

The handover is one file in the inventory. An organisation that uses Terraform writes it from its outputs; Stonekey doesn't read Terraform's state. If only the organisation may make projects, it makes the tenants' too and lists them there.

## Projects

```text
folder (handed over)
  hub                       the hub cluster, its unlock key, OpenBao's backups, telemetry storage
  clusters-<environment>    the workload clusters of that environment, in all regions
  data-<environment>/       folder
    <one per tenant>        buckets, later databases. No network, no machines
```

- **The hub is alone in its project.** In one project, the same namespace and ServiceAccount name is [the same identity on every cluster](https://docs.cloud.google.com/kubernetes-engine/docs/concepts/workload-identity). Google's rule is to trust every cluster that shares a pool, and a pool can't be split.
- **One environment per cluster project,** for the same reason. The renderer already refuses anything else. Two regions of one environment share the identity, which is what a service in two regions needs.
- **A tenant's project is made with its first claim** in that environment, not with the tenant. Its ID is a prefix and a short hash, as IDs are [unique worldwide and never free again](https://docs.cloud.google.com/resource-manager/docs/delete-restore-projects).
- **A deny rule on the folder** [refuses to shut down a project](https://docs.cloud.google.com/iam/docs/deny-permissions-support) to everybody but the cleanup job, also to whoever made it.

## Network

```mermaid
flowchart LR
  user([Users of a tenant's service]) --> front[Load balancer with Cloud Armor<br/>only if the tenant asks]
  front --> prod
  subgraph org[The organisation's private networks]
    hub[Hub network] --- prod[Production network]
    hub --- other[Other environments' network]
  end
  prod --> api[Google's APIs, private address]
  other --> api
  hub --> api
  api --> data[(Tenants' projects)]
  org --> out[The organisation's way out]
```

Production and the other environments have no route to each other. In Network Connectivity Center that is the [star layout](https://docs.cloud.google.com/network-connectivity/docs/network-connectivity-center/concepts/connectivity-topologies) with the hub network in the centre.

### Private control planes
- **Internal address only,** from the first call that makes the cluster, with a list of ranges that may connect. Nodes have no public address.
- **The DNS-based endpoint stays off.** It [answers on Google's public front](https://docs.cloud.google.com/kubernetes-engine/docs/concepts/network-isolation), and only identity decides who gets in. A stranger gets a refusal, not silence, so it fails check A8 in [hardening](hardening.md). From GKE 1.38 it is on by default when no setting is given, so the render has to turn it off by name.
- **Against this:** with the DNS endpoint, the hub could reach every cluster without any network between them. It is the simplest way, Google recommends it, and it will be the default. It would need a change to the rule, so it is a [question](#questions-for-the-owner).
- **VPC peering doesn't work between the hub and a cluster.** The control plane's address is a Private Service Connect endpoint, and those [can't be reached over peering](https://docs.cloud.google.com/vpc/docs/about-accessing-vpc-hosted-services-endpoints). Somebody [measured it on GKE 1.36.4](https://github.com/GoogleCloudPlatform/k8s-config-connector/issues/16570).
- **What does work:** the same network, Cloud VPN or Interconnect, or Network Connectivity Center with [propagated connections](https://docs.cloud.google.com/vpc/docs/about-propagated-connections) on. The last is documented for such endpoints in general. **Not confirmed for GKE's own,** so it is the first thing to try.

### Google's APIs, and the way out
Nodes reach them through Private Google Access, with a private DNS zone that points `*.googleapis.com` at [`private.googleapis.com`, or `restricted.googleapis.com`](https://docs.cloud.google.com/vpc/docs/configure-private-google-access-hybrid) where VPC Service Controls are used. These are Google's addresses, reachable only from inside. An organisation that uses a Private Service Connect endpoint for this has a normal private address there, which our network rules refuse today.

**The way out.** Only the hub (GitHub, chart sources) and services with a listed address need the internet. Images come through [Artifact Registry](#hub-services). Two layers check it: Cilium by name, and the organisation's firewall. Without a central way out, each network gets a Cloud NAT.

### Tenants' web addresses
**Private unless the service asks for public, and the platform team approves it.** "Private networking only" then holds for everything that is ours.
- **Private:** an internal load balancer and a name in the private zone.
- **Public:** a [regional external Application Load Balancer](https://docs.cloud.google.com/load-balancing/docs/https) with Cloud Armor, in front of Envoy Gateway. Only the load balancer has a public address. It [can have IPv6 too](https://docs.cloud.google.com/load-balancing/docs/ipv6), from a subnet with public IPv6 ranges. An organisation with a front of its own uses that.
- **Two regions:** Cloud DNS [by location, with health checks and a fence](https://docs.cloud.google.com/dns/docs/routing-policies-overview), so European users stay in Europe ([geo](geo.md)). external-dns [can't write such records](https://github.com/kubernetes-sigs/external-dns/pull/6821) yet, so Crossplane does.

### The first hub, from a laptop
1. A person signs in as themselves, with rights on the folder for that day.
2. A local KIND cluster with Crossplane makes the hub's project and the hub, from the same files the hub uses later.
3. The laptop reaches the hub through the organisation's own VPN. Without one: a small machine in the hub's network without a public address, reached through [Identity-Aware Proxy](https://docs.cloud.google.com/iap/docs/using-tcp-forwarding). The control plane stays closed. The machine goes afterwards.
4. Argo CD starts and reads git. The hub takes over its own resources by name, so nothing has to be moved. The person's rights and the KIND cluster go.

## Clusters

### What makes them

| | Cluster API, GKE | Cluster API, plain machines | Crossplane, GKE |
| --- | --- | --- | --- |
| State | [Experimental](https://github.com/kubernetes-sigs/cluster-api-provider-gcp/blob/main/docs/book/src/managed/index.md), off by default. The [list for a stable release](https://github.com/kubernetes-sigs/cluster-api-provider-gcp/issues/1168) is open | Not experimental | Released, `v1beta1` and later |
| With what we run | [Loops without end](https://github.com/kubernetes-sigs/cluster-api/issues/14086) with Cluster API 1.14 or newer. We run 1.15.1 | No such problem known | One more package of a provider we have |
| Missing in v1.14.0 | DNS endpoint switch, own key for Secrets, deletion protection, maintenance windows, exact GKE patch | | [Has all of these](https://github.com/crossplane-contrib/provider-upjet-gcp/blob/v3.1.0/package/crds/container.gcp.m.upbound.io_clusters.yaml) |
| We run ourselves | Nothing | Control planes, etcd, machine images | Nothing |

**Recommendation: Crossplane, with an identity of its own that no claim can use.** Same inventory row, other files. We go back to Cluster API when its GKE support is no longer experimental, works with the version we run, and has the missing settings.

**Against this:** there are then two ways of making clusters, and decision 19 was made to have one. Plain machines would keep it, and could have IPv6. But they mean running etcd and building images on a cloud that does both for us.

### How they are set up
- **GKE Standard, regional, three zones.** Autopilot always uses Dataplane V2.
- **Our own Cilium.** Dataplane V2 has [no rules on layer 7](https://docs.cloud.google.com/kubernetes-engine/docs/how-to/configure-cilium-network-policy), and its rules by name [can't be combined with encryption between nodes](https://docs.cloud.google.com/kubernetes-engine/docs/how-to/fqdn-network-policies). We need both.
- **Against this:** GKE doesn't support replacing its network program, says [a forum answer from 2023](https://discuss.google.dev/t/what-cni-plugin-is-used-in-gke-and-are-there-alternatives/137099). No official page was found that says so or allows it. So Google may refuse to help with network faults. Cilium [documents and tests it](https://docs.cilium.io/en/stable/installation/k8s-install-helm/), IPv4 only. Nodes start with a taint that only Cilium removes, so no pod runs without rules.
- **Off at creation:** Google's managed Prometheus, which [starts before Cilium and causes double pod addresses](https://github.com/cilium/cilium/issues/49879), and [NodeLocal DNSCache](https://docs.cloud.google.com/kubernetes-engine/docs/how-to/nodelocal-dns-cache), on by default, which would take DNS past Cilium unless it is [redirected](https://docs.cilium.io/en/stable/network/kubernetes/local-redirect-policy/).
- **Secrets in etcd** are encrypted with a key from Cloud KMS (hardening B4). Nodes' own Google identity may pull images, and write logs and metrics.
- **No IPv6 inside.** GKE gives it to pods [only with Dataplane V2](https://docs.cloud.google.com/kubernetes-engine/docs/concepts/alias-ips), and Cloud NAT and Private Google Access don't carry it for such clusters. It ends at the public load balancer. Cilium [tracks it](https://github.com/cilium/cilium/issues/37143).

### Upgrades
- **A release channel becomes a must:** the choice to have none [is removed on 14 June 2027](https://docs.cloud.google.com/kubernetes-engine/docs/concepts/release-channels). We use Regular.
- **Google patches the control plane by itself.** An [exclusion](https://docs.cloud.google.com/kubernetes-engine/docs/concepts/maintenance-windows-and-exclusions) stops new minor versions and all node upgrades until the version's support ends. Stopping patches too is possible for 90 days at most.
- **So git holds the minor version and the exact node version.** The control plane's patch is Google's. Maintenance windows put production later in the week than the rest.

### What can't be changed later
- **For a cluster:** [region, regional or zonal, network, subnet, private-address ranges](https://docs.cloud.google.com/kubernetes-engine/docs/concepts/configuration-overview), and the project with its identity pool.
- **The network program:** only [from the old one to Dataplane V2](https://docs.cloud.google.com/kubernetes-engine/docs/concepts/about-migrating-dataplane-v2), in preview, never back, and not with our own Cilium. So that means a new cluster.
- **For a bucket:** [its name and its project](https://docs.cloud.google.com/storage/docs/moving-buckets). That is why the next section has to be right the first time.

## Isolation of what tenants claim

| | One project per environment | A pool, several tenants each | **One per tenant and environment** | One per claim |
| --- | --- | --- | --- | --- |
| **A wrong name or a leaked token reaches** | Every tenant | The tenants in it | One tenant | One claim |
| **Limited by** | Conditions on names and tags | The same | The project itself | The project itself |
| **Does that hold when something is made?** | Not proven, see below | Not proven | Yes | Yes |
| **One tenant can use up** | Everybody's quota | Its neighbours' | Its own | Its own |
| **Cost and audit per tenant** | By label | By label | By project | By project |
| **1,000 tenants, 3 environments** | 3 projects | Tens | Up to 3,000 | Tens of thousands |

Why limits inside one shared project are weak on Google:
- **By name:** Google documents conditions on the names of [objects and existing buckets](https://docs.cloud.google.com/storage/docs/access-control/iam). Whether they limit **making** a bucket is not confirmed. Listing can't be limited by name.
- **By tag:** a bucket can get a tag [only after it was made](https://docs.cloud.google.com/storage/docs/tags-and-labels). So there is always a moment without one.
- **By organisation policy:** it [can check a new bucket's name](https://docs.cloud.google.com/storage/docs/custom-constraints), but for the whole project, not per caller.
- **By key:** a key per tenant protects reading, not making or deleting. Losing the key loses the data.
- **By number:** one role for one identity can have [at most 20 different conditions](https://docs.cloud.google.com/iam/quotas).

**Recommendation: one project per tenant and environment.** It is the one limit Google applies to every call, also for kinds of claim we haven't thought of. Tenants still share clusters, networks, gateways and the hub. Their projects cost nothing by themselves, and have no network, so they use no addresses.

**The strongest case against it:** it doesn't stop whoever takes over Crossplane on the hub, as Crossplane can act in all of these projects. It stops mistakes, leaked tokens and noisy neighbours. The price is thousands of projects, a quota that Google [raises only on request](https://support.google.com/cloud/answer/6330231), and a question to every organisation that guards who makes projects. A pool would be cheaper to run, but [a bucket can't change projects](https://docs.cloud.google.com/storage/docs/moving-buckets), so a tenant could never leave it.

Three more fences, all around the same projects:
- **Where pods may reach.** Cilium opens `storage.googleapis.com`, which is every bucket in the world. A [principal access boundary](https://docs.cloud.google.com/iam/docs/principal-access-boundary-policies) limits the identities of a cluster project to that project, our images and the `data-<environment>` folder, so a pod can't copy data to a stranger's bucket with its own identity.
- **VPC Service Controls,** if the organisation uses them: one perimeter per environment. It also stops a pod that brings a stranger's credentials. The limit is [40,000 projects](https://docs.cloud.google.com/vpc-service-controls/quotas), and rules for GKE identities are in preview. Recommended, not required.
- **Organisation policies on the folder:** no public buckets, no service account keys, allowed regions, and how long deleted files are kept.

### Pooling
- **Buckets: no pool.** Making one takes seconds. Google's limit is [about one every two seconds for a project](https://docs.cloud.google.com/storage/quotas), and each tenant has its own.
- **Database servers: shared within a tenant's project, never between tenants.** Two claims of one tenant can be two databases on one server. A restore or an administrator always covers the whole server.

## Identity, step by step

**The hub:** each Crossplane plugin has its own ServiceAccount, which Google accepts as an identity. No key exists. That identity can do one thing: act as the service accounts for its kind of claim, an hour at a time.

**A claim**
1. The tenant's file is merged and rendered. The platform, not the tenant, adds the project.
2. The first claim makes the project, with three service accounts per kind of claim: `plan`, `apply` and `cleanup`. They come from `platform/access/<kind>/gcp.yaml` ([rights](crossplane-rights.md)).
3. The plugin uses a `ProviderConfig` for that tenant and environment, which names the project and [the account to act as](https://github.com/crossplane-contrib/provider-upjet-gcp/blob/v3.1.0/apis/namespaced/v1beta1/types.go). If a wrong project gets into a file, Google refuses the call: that account has no rights there.
4. `apply` makes the bucket and gives the tenant's service its `use` right on that bucket.

**A tenant's pod**
1. The pod asks the node's metadata server for a token, at `169.254.169.252`, port 988. The network rule for that comes with the claim. Pods without a claim can't ask.
2. Google knows it as `<tenant>/<service>` in the cluster project's pool. There is no service account and no key.
3. The bucket accepts that one identity. Tenants' namespaces already refuse pods in the node's network, which would get the node's identity.

**The hub to a cluster:** Argo CD and Crossplane act as one service account each, as GKE [needs that for calls to another cluster](https://docs.cloud.google.com/iam/docs/federated-identity-supported-services). Google lets them in, and Kubernetes' own roles say what they may do. This replaces the stored administrator certificates.

## Life of a resource

| Step | Bucket | Secret | Database, later | Who can |
| --- | --- | --- | --- | --- |
| **Claim** | Made in the tenant's project | A path in OpenBao | A database on the tenant's server | `apply` |
| **Use** | Read or write objects | Read through the secrets driver | Sign in with the pod's identity (**not confirmed** for Cloud SQL) | The service, `use` |
| **Detach** | The right goes at once. The bucket stays | The right and the copy go. The value stays | The user and the network access go | `apply`, which has no right to delete |
| **Mark** | In git: unclaimed, since when, whose | The same, only if the owner asked | The same | The render |
| **Come back** | The same bucket, the right again | The same value | The same database | A new claim, merged |
| **Clean up** | A rule expires the files. A later run deletes the empty bucket | All versions | [A last backup, kept up to 365 days](https://docs.cloud.google.com/sql/docs/postgres/delete-instance), then the database | `cleanup`, only past its date |
| **Regret** | 30 days in production, 7 elsewhere | None | From the last backup | The platform team |

The waiting times are those in [unclaimed](unclaimed.md): 14 days and an approval in production, 24 hours elsewhere.
- **Regret comes from Google's [soft delete](https://docs.cloud.google.com/storage/docs/soft-delete):** deleted and overwritten files, and deleted buckets, can be restored for 3 to 90 days. They are billed until then. It can do what versioning does for us in production today, so versioning goes.
- **It also closes a hole.** Changing a bucket's expiry rule and changing its labels is one and the same right on Google, so `apply` can't be kept from it. With soft delete fixed by [organisation policy](https://docs.cloud.google.com/storage/docs/org-policy-constraints), a wrong rule still leaves every file restorable. An alert reports each change to an expiry rule.
- **A tenant that leaves:** once its last resource is cleaned up, its project is shut down. Google keeps it for [30 days](https://docs.cloud.google.com/resource-manager/docs/delete-restore-projects), and it counts towards the quota until then.

## Hub services

| | On Google Cloud |
| --- | --- |
| **OpenBao unlock** | [A Cloud KMS key](https://openbao.org/docs/configuration/seal/gcpckms/) in the hub's project, used with the pod's identity. A destroyed key can be [brought back for 30 days](https://docs.cloud.google.com/kms/docs/destroy-restore) |
| **OpenBao backup** | Hourly to a bucket, where the backup job can add files and not delete. A second copy in another cloud, and a way to unlock without Google ([recovery](disaster-recovery.md)) |
| **Which cluster is asking** | OpenBao checks a cluster's tokens with the cluster's own issuer address, not a copied public key. That this address answers without a sign-in is **not confirmed** |
| **Telemetry** | Logs, traces and metrics in buckets in the hub's project, with the pod's identity |
| **Images** | A [remote repository](https://docs.cloud.google.com/artifact-registry/docs/repositories/remote-overview) in Artifact Registry fetches from GitHub's registry, so nodes need no internet. Whether signatures come through is **not confirmed** |
| **Certificates** | cert-manager proves ownership through Cloud DNS. Names inside get certificates from a private authority |

## Failure and recovery

| What fails | What happens |
| --- | --- |
| **A zone** | Everything runs in three, and goes on in two |
| **A region** | Services in two regions go on in the other. A bucket is in one region, and waits with it |
| **The hub** | Services run, changes wait. A new hub takes over clusters and buckets by name. OpenBao comes back from its backup |
| **A workload cluster** | Made again from its row. It holds no data |
| **A tenant's project, shut down by mistake** | The deny rule refuses it. If it happens anyway: restored within 30 days, its buckets only within their soft delete time |
| **All of Google Cloud** | A hub elsewhere, from git and the second backup. Tenants' buckets aren't copied |
| **The connection between the networks** | The hub loses its clusters. They go on running, without new secrets or changes |

## What changes in the platform

| What | Today | Becomes | Where |
| --- | --- | --- | --- |
| **What is handed over** | Nothing. Only a project per cluster in `platform/inventory/clusters.yaml` | A file with folder, networks, zones and tenants' projects | Any provider |
| **Whose cloud login a claim uses** | One per kind of storage, for all tenants: `cli/internal/publish/clusters.go`, `platform/hub/crossplane/config/provider-configs.yaml`, fixed by name in `claims/bucket/stored-bucket/composition-*.yaml` | One per tenant and environment, chosen by the platform | Any provider |
| **Roles** | `platform/access/` doesn't exist | `plan`, `apply`, `use` and `cleanup`, and identities for making projects and clusters | Any provider |
| **Removal** | `cli/internal/render/claims.go`: taking the file out deletes an empty bucket | The file gets a mark and stays. Crossplane has no right to delete data | Any provider |
| **How a cluster joins** | `local/scripts/register-cluster.sh`: stored administrator certificates, copied public key | Short-lived cloud identity, limited rights, the cluster's issuer address | Any provider |
| **Who makes clusters** | `cli/internal/publish/clusters.go` makes local ones only | One set of files per provider, from the same row | Any provider |
| **Private control plane** | Nothing checks it | The render refuses anything else, and a check from outside gets no answer | Any provider |
| **Kubernetes version** | One exact version in `platform/inventory/platform.yaml` | Minor version, and an exact one for nodes, where the cloud patches control planes | Any managed cloud |
| **Cloud limits per tenant** | `platform/inventory/quotas.yaml`: processor, memory, pods | Also number of buckets and databases | Any provider |
| **Pod gets a token** | `cli/internal/render/network.go` doesn't open the address, so a claim can't work | Opened with the claim, one address per provider | Any provider |
| **Private address for the cloud's APIs** | `network.go` refuses private ranges | The address from the handover file is allowed | Any provider |
| **OpenBao, telemetry, sign-in between clusters** | Plain HTTP, and a fixed test token | TLS, and the pod's identity | Any provider |
| **Packages** | `platform/hub/crossplane/packages/packages.yaml`: storage only | Also projects, service accounts, clusters, keys, DNS | Only Google |
| **The bucket** | `composition-gcs.yaml`: versioning in production, no soft delete | Soft delete, no versioning | Only Google |
| **Cilium** | `platform/hub/addons/cilium.yaml`: local settings | GKE's own values, next to them | Only Google |
| **Clusters in the inventory** | Two hubs, and one cluster, in production | One hub, and a cluster outside production first | Only Google |
| **Decision 19** | Cluster API makes every cluster | An exception for GKE, with the way back | Only Google |

## Limits and cost

| Tenants | What is hit first |
| --- | --- |
| **10** | Nothing. Up to 30 projects. The default project quota isn't published, so ask for it with the handover |
| **100** | Up to 300 projects, so the quota has to be raised. Cluster size is set by the pod address range |
| **1,000** | Up to 3,000 projects. Google makes [about one a second](https://docs.cloud.google.com/resource-manager/docs/limits). How much memory and how many calls Crossplane needs to keep checking them is **not measured**, and is likely the first real limit. Then a second hub ([how hubs grow](../decisions/0022-how-hubs-grow.md)) |

Smallest real setup: a hub and one workload cluster, three zones, no traffic. Prices for Iowa in US dollars for 730 hours. Frankfurt's are **not looked up**.

| | Price | A month |
| --- | --- | --- |
| 2 control planes | [$0.10 an hour](https://cloud.google.com/kubernetes-engine/pricing). The free tier doesn't cover regional ones | $146 |
| 9 machines, `e2-standard-4` (3 hub, 3 platform, 3 services) | [$0.134 an hour](https://cloud.google.com/products/compute/pricing/general-purpose) | $881 |
| 9 disks, 100 GiB | [$0.000137 per GiB an hour](https://cloud.google.com/compute/disks-image-pricing) | $90 |
| 2 load balancers: one internal, one public | [$0.025 an hour, and $0.008 per GiB](https://cloud.google.com/load-balancing/pricing) | $37 |
| 2 Cloud NATs, if there is no central way out | [$0.0014 an hour per machine, $0.005 per address, $0.045 per GiB](https://cloud.google.com/nat/pricing) | $16 |
| Keys | [$0.06 a month each](https://cloud.google.com/kms/pricing) | Under $1 |
| **Together** | | **About $1,170** |

Not included: storage, traffic, Cloud Armor, logs, the organisation's network. Whether three such machines are enough for a real hub is **not measured**. A database server of 2 processors and 8 GiB with a standby would add [about $202](https://cloud.google.com/sql/pricing), which is why servers are shared within a tenant.

## Not chosen
- **GKE Autopilot, Dataplane V2:** no encryption together with rules by name.
- **A network per tenant:** tenants' pods share clusters, so it would separate nothing.
- **A key per tenant for buckets:** Google encrypts already. A key is one more thing whose loss destroys data. If the organisation demands own keys, each project gets one.
- **The fleet feature for identity:** it stretches one pool over several projects, the opposite of what we need.

## Tests
- From the internet, a control plane's address and its `gke.goog` name give no answer, from the first minute.
- As tenant A's `apply`, making a bucket in tenant B's project is refused. So is reading or deleting a file in its own.
- As tenant A's pod: B's bucket is refused, a stranger's bucket is refused even when it lets that pod in, and without a claim there is no token at all. The same name on a cluster of another environment gets nothing.
- No pod runs on a new node before Cilium does.
- Removing a claim: access is gone within minutes, every file is still there. Claimed again, the same bucket.
- An expiry rule of one day, set by `apply`: every file can be restored. Setting soft delete to zero is refused.
- The hub is deleted: services run, and a new hub takes everything over without making or deleting anything.
- An identity binding can be changed and removed. A plugin bug [left some stuck](https://github.com/crossplane-contrib/provider-upjet-gcp/issues/936) when the member had changed, and the issue was closed as stale.

## In steps
**Without an account:**
1. The handover file and tenants' projects in the inventory, with checks in the render.
2. `platform/access/` for the bucket, with Google's file.
3. One `ProviderConfig` per tenant and environment, and compositions that use it.
4. The mark for unclaimed buckets, soft delete, and no right to delete.
5. Network rules for the token address and the APIs' private address.
6. GKE clusters as files from the inventory row, with Cilium's values, the checks for private control planes, and decision 19's exception.

**With an account:**
7. A throwaway cluster, to settle what is not confirmed: reaching it across networks, our Cilium with encryption and name rules, the token address under Cilium, the issuer address, what the `gke.goog` name answers when it is off, conditions on making a bucket, deleting a bucket that has only soft-deleted files.
8. The first hub from a laptop, and its removal and return.
9. A cluster outside production, joined without stored keys.
10. A tenant's project and bucket, with the tests above. Then the access boundary and, where used, the perimeter.
11. The cleanup job. Then the private web address, and the public one.

## Questions for the owner
1. **May Crossplane make GKE clusters until Cluster API can?** Recommended: yes, with the conditions for going back written into decision 19.
2. **A project per tenant and environment, made by Stonekey in a folder it is given?** Recommended: yes. Where that is not allowed, the organisation makes them and fills in the list.
3. **Does GKE's DNS-based endpoint stay off,** even though it would make the network between hub and clusters unnecessary? Recommended: yes, as it is on the internet.
4. **May a tenant's web address be public at all?** Recommended: private by default, public on request with the platform team's approval.
5. **Is IPv4 only inside acceptable on Google,** with IPv6 at the public front? Recommended: yes. The other way is to give up our own Cilium.
6. **Deleted files stay restorable, and billed, for 30 days in production and 7 elsewhere?** Recommended: yes, in place of versioning. Data is then really gone 30 days after the cleanup.
