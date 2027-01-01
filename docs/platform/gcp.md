# Spec: Stonekey on Google Cloud

Status: **draft.** Nothing here is built or tried on a real account. Facts were looked up on 1 January 2027. What could not be confirmed says so. It has the same headings as the [spec for AWS](https://github.com/0xste/stonekey/pull/43). What both need first is in [another one](https://github.com/0xste/stonekey/pull/45).

## Goal
Stonekey runs inside an existing Google Cloud organisation, in new projects of its own. Many tenants share its clusters. What one tenant claims is out of reach of the others, and nothing but a tenant's own web address can be public.

## In short
1. The organisation hands over projects for the hub and the clusters, private networks, DNS, and a folder for each environment. The hub makes tenants' projects in those folders.
2. **One project per tenant and environment for what that tenant claims.** Clusters, networks and the hub are shared.
3. GKE Standard with private control planes and our own Cilium. No Autopilot, no Dataplane V2.
4. What makes the clusters, Cluster API or Crossplane, is **open**.
5. No stored keys: a pod's own Kubernetes identity is its Google identity.
6. Limits that hold the hub are set by the organisation, and the hub can't change them.
7. Removing a claim ends the access at once. A batch job cleans up later. Deleted files can be restored for 30 days in production and 7 elsewhere.
8. IPv4 only inside. Our own Cilium and IPv6 exclude each other on GKE today.

## What it expects, and what it makes

| The organisation hands over | How |
| --- | --- |
| A project for the hub, and one per environment for clusters | Project IDs |
| A folder for each environment's tenants, and a billing account that new projects may use. Enough project quota | Folder and account number |
| A private network for each environment, and one for the hub, with address ranges for nodes, pods and services in each region. It may be a [Shared VPC](https://docs.cloud.google.com/vpc/docs/shared-vpc). Only the hub and production must have their own | Names of networks, subnets and ranges |
| A connection between the hub's network and the others that reaches private control planes ([below](#private-control-planes)), and a way out to the internet with an address list | Already in place |
| A private DNS zone, a public one if tenants may be public, and who signs certificates for private names | Names |
| A bucket for OpenBao's backup in a project that isn't the hub's, in another region | Name and region |
| A collector for audit logs, set on the folders | Already in place |
| The rules that hold the hub, [listed here](#the-promises), and our roles | Applied by the organisation, from our files |

The handover is one file, `platform/providers/gke/handover.yaml` filled in, with the same fields as on AWS and two more: `folder` and `billingAccount`. Terraform can write it from its outputs. A check says what is missing, and whether a rule of the organisation stands in the way, such as [only DNS endpoints for GKE](https://docs.cloud.google.com/organization-policy/reference/org-policy-constraints).

| Stonekey makes | With |
| --- | --- |
| Clusters and their pools | The hub's `clusters` identity, which can make no roles and delete no cluster |
| Tenants' projects | The hub's `projects` identity, which works only in the `data-` folders |
| Buckets, later databases, and DNS records | One identity per kind of claim |

## Where things live

```text
hub                                  the hub cluster, its unlock key, telemetry storage
clusters-<environment>               the workload clusters of that environment, in all regions
data-<environment>/                  folder
  data-<environment>-<hash>          one per tenant: buckets, later databases. No network, no machines
```

- **The hub is alone in its project.** In one project, the same namespace and ServiceAccount name is [the same identity on every cluster](https://docs.cloud.google.com/kubernetes-engine/docs/concepts/workload-identity). Google's rule is to trust every cluster that shares a pool, and a pool can't be split.
- **One environment per cluster project,** for the same reason. The renderer already refuses anything else. Two regions of one environment share the identity, which is what a service in two regions needs.
- **A tenant's project is made with its first claim** in that environment. Its ID is the organisation's prefix and a hash of tenant and environment, so git has it before the project exists. IDs are [unique worldwide and never free again](https://docs.cloud.google.com/resource-manager/docs/delete-restore-projects).
- **If only the organisation may make projects,** it makes the tenants' too, and lists them under `homes` in the handover.

## Network

```mermaid
flowchart LR
  user([Users of a tenant's service]) --> front[Load balancer with Cloud Armor<br/>only if the tenant asks]
  front --> prod
  subgraph org[The organisation's private networks]
    hub[Hub network] --- prod[Production network]
    hub --- other[A network for each other environment]
  end
  prod --> api[Google's APIs, private address]
  other --> api
  hub --> api
  api --> data[(Tenants' projects)]
  org --> out[The organisation's way out]
```

No environment has a route to another. In Network Connectivity Center that is the [star layout](https://docs.cloud.google.com/network-connectivity/docs/network-connectivity-center/concepts/connectivity-topologies) with the hub's network in the centre. A network covers all regions.

### Private control planes
- **Internal address only,** from the first call that makes the cluster, with a list of ranges that may connect. Nodes have no public address.
- **Three layers:** the render refuses anything else. An organisation policy refuses it too, with a [custom constraint](https://docs.cloud.google.com/kubernetes-engine/docs/how-to/custom-org-policies) on the public and on the DNS endpoint. A check from outside gets no answer.
- **The DNS-based endpoint stays off.** It [answers on Google's public front](https://docs.cloud.google.com/kubernetes-engine/docs/concepts/network-isolation), and only identity decides who gets in. A stranger gets a refusal, not silence, so it fails check A8 in [hardening](hardening.md). From GKE 1.38 it is on by default, unless the call has settings for the address, as ours does. Google writes that about its command line.
- **Against this:** with the DNS endpoint, the hub could reach every cluster without any network between them. It is the simplest way, and Google recommends it. It would need a change to the rule, so it is a [question](#questions-for-the-owner).
- **VPC peering doesn't work between the hub and a cluster.** The control plane's address is a Private Service Connect endpoint, and those [can't be reached over peering](https://docs.cloud.google.com/vpc/docs/about-accessing-vpc-hosted-services-endpoints). Somebody [measured it on GKE 1.36.4](https://github.com/GoogleCloudPlatform/k8s-config-connector/issues/16570).
- **What does work:** the same network, Cloud VPN or Interconnect, or Network Connectivity Center with [propagated connections](https://docs.cloud.google.com/vpc/docs/about-propagated-connections) on. The last is documented for such endpoints in general. **Not confirmed for GKE's own,** so it is the first thing to try.

### The way out
- **Google's APIs:** through Private Google Access, with a private DNS zone that points `*.googleapis.com` at [`private.googleapis.com`, or `restricted.googleapis.com`](https://docs.cloud.google.com/vpc/docs/configure-private-google-access-hybrid) where VPC Service Controls are used. These are reachable only from inside. An organisation with private endpoints for them lists their addresses in the handover.
- **The internet:** only the hub (GitHub, chart sources) and services with a listed address need it. Two layers check it: Cilium by name, and the organisation's firewall. Images come through [Artifact Registry](#hub-services).

### Tenants' web addresses and DNS
**Private unless the service's file says `public: true` and the platform team approves it.** No gateway and no machine has a public address.
- **Private:** an internal load balancer and a name in the private zone.
- **Public,** by `edge` in the handover: `organisation` is a front of its own, `cloud` is a [regional external Application Load Balancer](https://docs.cloud.google.com/load-balancing/docs/https) with Cloud Armor in front of Envoy Gateway, which [can have IPv6](https://docs.cloud.google.com/load-balancing/docs/ipv6), `none` refuses it.
- **Names:** those of one region are written by external-dns on the cluster, which Google can limit to them with a [condition on the record set](https://docs.cloud.google.com/iam/docs/conditions-resource-attributes) (not tried). Names for two regions are written by Crossplane on the hub: [by location, with health checks and a fence](https://docs.cloud.google.com/dns/docs/routing-policies-overview), so European users stay in Europe ([geo](geo.md)).

### The first hub, from a laptop
1. A person signs in as themselves, with rights for that day.
2. A throwaway cluster makes the hub, from the same files the hub uses later. It runs where the hub's private address answers: on the laptop, over the organisation's private way in. Without one, on a small machine in the hub's network with no public address, in a shell through [Identity-Aware Proxy](https://docs.cloud.google.com/iap/docs/using-tcp-forwarding).
3. Cilium and Argo CD are put on the hub from the same place.
4. The hub applies its own files, and finds itself by name. The throwaway cluster has no right to delete, so taking it away removes nothing.
5. The machine and the person's rights go. Such a machine is also the emergency way in, needs the organisation's emergency role, and raises an alert.

## Clusters

### What makes them
**Open, the owner decides** ([Open 1](https://github.com/0xste/stonekey/pull/45)): one tool for both clouds, Cluster API or Crossplane. Until then this section stays as it was first written. The facts found since are in that spec.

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
- **One row in the inventory** has the Kubernetes version and the exact version of the nodes. The order is control plane, platform pool, tenants' pool. Both clouds start on 1.36.
- **Google patches the control plane by itself.** An [exclusion](https://docs.cloud.google.com/kubernetes-engine/docs/concepts/maintenance-windows-and-exclusions) stops its own upgrades of nodes and of the minor version until the version's support ends. Maintenance windows put production later in the week than the rest.
- **Late costs money, and nothing is forced before the paid support ends.** A release channel [becomes a must](https://docs.cloud.google.com/kubernetes-engine/docs/concepts/release-channels) on 14 June 2027. We use Extended: 24 months for a version, the last 10 or so for [$0.50 an hour](https://cloud.google.com/kubernetes-engine/pricing) more. An alert comes 60 days before the normal support ends.

### What can't be changed later
- **For a cluster:** [region, regional or zonal, network, subnet, private-address ranges](https://docs.cloud.google.com/kubernetes-engine/docs/concepts/configuration-overview), and the project with its identity pool.
- **The network program:** only [from the old one to Dataplane V2](https://docs.cloud.google.com/kubernetes-engine/docs/concepts/about-migrating-dataplane-v2), in preview, never back, and not with our own Cilium. So that means a new cluster.
- **For a bucket:** [its name and its project](https://docs.cloud.google.com/storage/docs/moving-buckets). That is why the next section has to be right the first time.

## Isolation of what tenants claim

### Homes
Every claim has a recorded home, which never changes. On Google it is always the tenant's own project in that environment.

| | One project per environment | **One per tenant and environment** | One per claim |
| --- | --- | --- | --- |
| **A wrong project name or a leaked token reaches** | Every tenant | One tenant | One claim |
| **Limited by** | Conditions on names and tags | The project itself, on every call | The project itself |
| **One tenant can use up** | Everybody's quota | Its own | Its own |
| **1,000 tenants, 3 environments** | 3 projects | Up to 3,000 | Tens of thousands |

**This is a choice, not a must.** Google can't compare a caller's tag with a bucket's tag, as AWS does. In a shared project each tenant would need a rule of its own, [at most 500](https://docs.cloud.google.com/iam/quotas), which only the organisation can write. And a bucket can get a tag [only after it was made](https://docs.cloud.google.com/storage/docs/tags-and-labels). Projects cost nothing by themselves, and ours use no addresses.

**The strongest case against it:** thousands of projects, a quota that Google [raises only on request](https://support.google.com/cloud/answer/6330231), and a question to every organisation that guards who makes projects.

**Another home for a tenant,** in both clouds: a bucket [can't change projects](https://docs.cloud.google.com/storage/docs/moving-buckets). So claim a second bucket, copy, stop writing for the last copy, point the service at the new one, drop the old claim. Deleted files stay behind until their days are over.

### The promises
The same ten as on AWS. The organisation applies the rules. Changing them takes [roles](https://docs.cloud.google.com/iam/docs/roles-permissions/orgpolicy) for the whole organisation, which the hub never gets. **None of it is tried.**

| | Promise | On Google |
| --- | --- | --- |
| 1 | **A service can't reach another tenant's data, even when its own permission is too wide** | **In part.** One tenant's identities have no rights in another's project. But if the owner's own list names another tenant's service by mistake, Google lets it in. The render and a rule on the hub check that |
| 2 | **It can't copy data to a stranger's storage** | An [access boundary](https://docs.cloud.google.com/iam/docs/principal-access-boundary-policies) limits pods to their environment's folder and our images. **Not kept when a pod brings a stranger's key,** unless the organisation uses [VPC Service Controls](https://docs.cloud.google.com/vpc-service-controls/quotas). Recommended, not required |
| 3 | **A stranger can't be let in,** not by mistake either | Organisation policies: only [identities of the organisation](https://docs.cloud.google.com/organization-policy/restrict-domains), no public buckets |
| 4 | **A credential taken out of a pod is useless elsewhere** | Each bucket has a [list of networks](https://docs.cloud.google.com/storage/docs/ip-filtering-overview), which an organisation policy demands. Databases have only private addresses. Other services need VPC Service Controls |
| 5 | **The hub can't widen its own limits** | Google makes `projects` the owner of each project it makes. A deny rule beats that: it can make no roles and no keys. A [custom constraint](https://docs.cloud.google.com/iam/docs/org-policy-custom-constraints) allows only our roles to be given |
| 6 | **`apply` can't read, delete or expire stored data** | A deny rule refuses files to everyone but the environment's pods and people in an emergency. An expiry rule can't be refused, but [every file can be restored](#life-of-a-resource) |
| 7 | **One plugin can't do another's work** | A service account for each purpose |
| 8 | **No control plane is ever public** | [Three layers](#private-control-planes) |
| 9 | **There are no stored keys** | An organisation policy refuses service account keys |
| 10 | **Nobody in the platform can close a project that holds data** | A [deny rule](https://docs.cloud.google.com/iam/docs/deny-permissions-support) for every identity of the hub. The same for deleting a cluster |

**What no promise covers, on both clouds:** whoever takes over Crossplane on the hub reaches every home of that hub's environments.

### Pooling
- **Buckets: no pool.** Making one takes seconds. Google's limit is [about one every two seconds for a project](https://docs.cloud.google.com/storage/quotas), and each tenant has its own.
- **Database servers: shared within a tenant, never between tenants.** Two claims of one tenant can be two databases on one server. A restore or an administrator always covers the whole server.

## Identity, step by step

**The hub:** each Crossplane plugin has its own ServiceAccount, which Google accepts as an identity. No key exists. It can do one thing: act as the service accounts for its kind of claim, an hour at a time.

**A claim**
1. The tenant's file is merged and rendered. The platform, not the tenant, adds the home.
2. The first claim makes the project, with three service accounts per kind of claim: `plan`, `apply` and `cleanup`. Their roles come from `platform/access/<kind>/gcp.yaml` ([rights](crossplane-rights.md)).
3. The plugin uses the provider config for that purpose and home, such as `bucket-apply--data-production-1f3a`, which names [the account to act as](https://github.com/crossplane-contrib/provider-upjet-gcp/blob/v3.1.0/apis/namespaced/v1beta1/types.go). If a wrong project gets into a file, Google refuses the call: that account has no rights there.
4. `apply` makes the bucket and gives the tenant's service its `use` right on that bucket.

**A tenant's pod**
1. The pod asks the node's metadata server for a token, at `169.254.169.252`, port 988. The network rule for that comes with the claim. Pods without a claim can't ask.
2. Google knows it as `<tenant>/<service>` in the cluster project's pool. There is no service account and no key.
3. The bucket accepts that one identity. Tenants' namespaces already refuse pods in the node's network, which would get the node's identity.

**The hub to a cluster:** Argo CD and Crossplane act as one service account each, as GKE [needs that for calls to another cluster](https://docs.cloud.google.com/iam/docs/federated-identity-supported-services). Kubernetes' own roles say what they may do. This replaces the stored administrator certificates.

## Life of a resource

| Step | Bucket | Secret | Database, later | Who can |
| --- | --- | --- | --- | --- |
| **Claim** | Made in the tenant's project | A path in OpenBao | A database on the tenant's server | `apply` |
| **Use** | Read or write objects | Read through the secrets driver | Sign in with the pod's identity (**not confirmed** for Cloud SQL) | The service, `use` |
| **Detach** | The right goes at once. The bucket stays | The right and the copy go. The value stays | The user and the network access go | `apply`, which has no right to delete |
| **Mark** | In git: unclaimed, since when, whose. And a tag on the bucket | In git, only if the owner asked | In git, and a tag | The render, `apply` |
| **Come back** | The same bucket, the right again | The same value | The same database | A new claim, merged |
| **Clean up** | A rule expires the files. A later run deletes the empty bucket | All versions | [A last backup, kept up to 365 days](https://docs.cloud.google.com/sql/docs/postgres/delete-instance), then the database | `cleanup`, only past its date, and only [where the tag is](https://docs.cloud.google.com/iam/docs/tags-access-control) |
| **Regret** | 30 days in production, 7 elsewhere | None | From the last backup | The platform team |

The waiting times are those in [unclaimed](unclaimed.md): 14 days and an approval in production, 24 hours elsewhere.
- **Regret comes from Google's [soft delete](https://docs.cloud.google.com/storage/docs/soft-delete):** deleted and overwritten files, and deleted buckets, can be restored. They are billed until then. It can do what versioning does for us in production today, so versioning goes.
- **It also closes a hole.** Changing a bucket's expiry rule and changing its labels is one and the same right on Google, so `apply` can't be kept from it. With soft delete fixed by [organisation policy](https://docs.cloud.google.com/storage/docs/org-policy-constraints), a wrong rule still leaves every file restorable. An alert reports each change to an expiry rule.
- **A tenant that leaves:** its empty project is listed, and the organisation closes it.

## Hub services

| | On Google Cloud |
| --- | --- |
| **OpenBao unlock** | [A Cloud KMS key](https://openbao.org/docs/configuration/seal/gcpckms/) in the hub's project, used with the pod's identity. A destroyed key can be [brought back for 30 days](https://docs.cloud.google.com/kms/docs/destroy-restore) |
| **OpenBao backup** | Hourly to the bucket in the handover, where the hub can add and not read or delete. A second copy in another cloud, encrypted again for a key that is kept offline ([recovery](disaster-recovery.md)) |
| **Which cluster is asking** | OpenBao checks a cluster's tokens with the cluster's own issuer address, not a copied public key. That this address answers without a sign-in is **not confirmed** |
| **Telemetry** | Logs, traces and metrics in buckets in the hub's project, with the pod's identity |
| **Images** | A cache: a [remote repository](https://docs.cloud.google.com/artifact-registry/docs/repositories/remote-overview) in Artifact Registry that fetches from GitHub's registry, so nodes need no internet. Private images need a stored login for that, public ones don't. Whether signatures come through is **not confirmed** |
| **Certificates** | cert-manager. Public names are proven through Cloud DNS. Private names come from the authority in the handover |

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

## What changes only for this cloud
What any provider needs is in [its own spec](https://github.com/0xste/stonekey/pull/45).

| What | Today | Becomes |
| --- | --- | --- |
| **Packages** | `platform/hub/crossplane/packages/packages.yaml`: storage only | Also projects, service accounts, keys, DNS |
| **The bucket** | `composition-gcs.yaml`: versioning in production, no soft delete | Soft delete, a list of networks, no versioning |
| **Cilium** | `platform/hub/addons/cilium.yaml`: local settings | GKE's own values, next to them |
| **Clusters in the inventory** | Two hubs, and one cluster, in production | One hub, and a cluster outside production first |

## Where it differs from AWS, and why

| | Google Cloud | AWS | Why |
| --- | --- | --- | --- |
| **A tenant's home** | Its own | Shared, or its own on request | AWS compares tags on each call, Google can't. An AWS account can be made [only by the organisation](https://docs.aws.amazon.com/organizations/latest/APIReference/API_CreateAccount.html), a project also by the hub |
| **Deleted files** | Soft delete | Old versions, and a tag that seals the expiry rule | S3 has no soft delete |
| **A pod with a stranger's key** | Only stopped by VPC Service Controls | Stopped by the storage endpoint's policy | Google's private address for its APIs has no such policy |
| **Networks** | One covers all regions | One for each region | How each cloud builds them |
| **Hub to clusters** | VPN, a shared network, or Network Connectivity Center | Transit gateway | Peering doesn't reach a private GKE control plane |
| **The public front** | A load balancer with Cloud Armor | CloudFront, outside the cluster's network | A public load balancer on AWS would need public subnets |
| **The image cache** | No login for public images | Needs a stored GitHub login that can only read | AWS asks for one |
| **A service's right** | The bucket's list names the pod | A role for each service | On Google a pod needs no role of its own |

## Limits and cost

| Tenants | What is hit first |
| --- | --- |
| **10** | Nothing. Up to 30 projects. The default project quota isn't published, so ask for it with the handover |
| **100** | Up to 300 projects, so the quota has to be raised. Cluster size is set by the pod address range |
| **1,000** | Up to 3,000 projects. Google makes [about one a second](https://docs.cloud.google.com/resource-manager/docs/limits). How much memory and how many calls Crossplane needs to keep checking them is **not measured**, and is likely the first real limit. Then a second hub ([how hubs grow](../decisions/0022-how-hubs-grow.md)) |

Smallest real setup, the same as in the AWS spec: a hub and one workload cluster, three zones, no traffic. Frankfurt, US dollars, 730 hours.

| | Price | A month |
| --- | --- | --- |
| 2 control planes | [$0.10 an hour](https://cloud.google.com/kubernetes-engine/pricing). The free tier doesn't cover regional ones | $146 |
| 9 machines, `e2-standard-4` (3 hub, 3 platform, 3 services) | [$0.1727 an hour](https://cloud.google.com/products/compute/pricing/general-purpose) | $1,134 |
| 9 disks, 100 GiB | [$0.12 per GiB](https://cloud.google.com/compute/disks-image-pricing) | $108 |
| 2 private load balancers | [$0.025 an hour](https://cloud.google.com/load-balancing/pricing), the price in Iowa | $37 |
| 2 connections between networks | [$0.10 an hour](https://cloud.google.com/network-connectivity/pricing). Nothing with a shared network | $146 |
| **Together** | AWS: about $1,870 | **About $1,570** |

Not included: storage, traffic, a public front, a way out, logs. Whether three such machines are enough for a real hub is **not measured**.

## Not chosen
- **GKE Autopilot, Dataplane V2:** no encryption together with rules by name.
- **A network per tenant:** tenants' pods share clusters, so it would separate nothing.
- **A shared project for tenants, or a pool of them:** see [homes](#homes). A tenant could never leave it without a copy.
- **A key per tenant for buckets:** Google encrypts already. A key is one more thing whose loss destroys data. If the organisation demands own keys, each project gets one.
- **The fleet feature for identity:** it stretches one pool over several projects, the opposite of what we need.

## Tests
One for each [promise](#the-promises), in that order, as the attacker. Then, as on AWS: detach while a pod runs, come back, delete the hub, no pod before Cilium. Only for Google:
- From the internet, a control plane's address and its `gke.goog` name give no answer, from the first minute.
- As `projects`, giving itself or anyone a role that isn't ours is refused, in a project it has just made.
- As `apply`, letting itself into a bucket works, and reading a file is still refused. After an expiry rule of one day, every file can be restored. Setting soft delete to zero is refused.
- The same name on a cluster of another environment gets nothing.
- An identity binding can be changed and removed. A plugin bug [left some stuck](https://github.com/crossplane-contrib/provider-upjet-gcp/issues/936) when the member had changed, and the issue was closed as stale.

## In steps
Steps without an account are in the [spec for any provider](https://github.com/0xste/stonekey/pull/45). With one, in the same order as on AWS:
1. A throwaway cluster, to settle what is not confirmed: reaching it across networks, a pool upgraded, a cluster found again by another hub, our Cilium with encryption and name rules, the token address under Cilium, the issuer address, what the `gke.goog` name answers when it is off, whether Google's services still start in a project where only our roles may be given, deleting a bucket that has only soft-deleted files.
2. The check of the handover. 3. The first hub, its removal and its return, timed. 4. A cluster outside production.
5. A tenant's project and bucket, with every attacker's test. **No tenant before these pass.**
6. The cleanup job, first as a list. 7. Private web addresses, then public ones. 8. A second region.

## Questions for the owner
1. **What makes the clusters,** on both clouds: Cluster API or Crossplane? See [above](#what-makes-them).
2. **A project per tenant and environment, made by the hub in folders it is given,** while AWS shares an account? Recommended: yes. Where that is not allowed, the organisation makes them and fills in the list.
3. **Does GKE's DNS-based endpoint stay off,** even though it would make the network between hub and clusters unnecessary? Recommended: yes, as it is on the internet.
4. **Are database servers shared only within a tenant?** Recommended: yes, on both clouds.
5. **Must an organisation use VPC Service Controls?** Recommended: no, and we say what isn't kept without them.
6. **Deleted files stay restorable, and billed, for 30 days in production and 7 elsewhere?** Recommended: yes, on both clouds.
