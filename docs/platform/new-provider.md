# Spec: what changes before any real provider

Status: **draft.** Nothing here is built. It follows from two designs, for [AWS](https://github.com/0xste/stonekey/pull/43) and [Google Cloud](https://github.com/0xste/stonekey/pull/44). They were made apart from each other, and then aligned. One decision is [open](#open-what-makes-the-clusters).

## Goal
Adding a provider is data and a folder of its own files. Nothing in the renderer, the publisher or a tenant's files changes for it. This lists what has to be done once, before the first one.

## In short
- **The platform is told where things go:** accounts or projects, networks, zones. It creates none of the organisation's setup.
- **Each tenant has a home in each environment:** the account or project its claims live in. It is recorded, so a provider may share one between tenants or give each its own.
- **Every permission comes from `platform/access/`,** for one purpose and one home.
- **Removing a claim marks it.** Nothing but the cleanup job can delete.
- **Most of it can be built and tested on a laptop.**

## The shared design
Anything not in the last two columns is the same on both.

| | The same on both | Only on AWS | Only on Google Cloud | Why it differs |
| --- | --- | --- | --- | --- |
| **Where claims live** | Every claim has a recorded [home](#a-tenants-home), `shared` or `own`. Never in the clusters' account or project | `shared` by default, `own` where a contract asks for it | Always `own` | AWS compares a caller's tag with a bucket's. Google can't, but there a project for each tenant is free and quick to make |
| **Who makes them** | The organisation makes those for the hub and the clusters | And those for claims | The hub makes those for claims, in folders it is given | Only an organisation's main account can make AWS accounts |
| **Names** | `hub`, `clusters-<environment>`, `data-<environment>` | `data-` is an account | `data-` is a folder of projects. All have the organisation's prefix | Google's project IDs are unique worldwide |
| **Who limits the hub** | The organisation, from files we generate. The hub can't change them | Organisation policies, and a ceiling on each role | Deny rules and policies on the folders | Different tools, same job |
| **Networks** | Given to us: one for the hub, one for each environment. IPv4 inside, IPv6 at the front | One for each region | One for all regions | How each cloud builds them |
| **Control planes** | Private from the first call. The render refuses anything else, so does an organisation policy, and a check from outside gets no answer | | GKE's public DNS name is off too | |
| **Nodes** | Pools the cloud runs and repairs: `platform` and `tenant`, in three zones | | | |
| **Cilium** | Ours, on the hub too. No pod runs on a node before it | | | |
| **Web addresses** | Private. `public: true` needs the platform team's approval | CloudFront | A load balancer with Cloud Armor | On AWS a public load balancer needs public subnets |
| **Sign-in for claims** | `plan`, `apply`, `use` and `cleanup`, one for each kind of claim and home | A role for each service | The bucket's list names the pod | S3 knows only AWS roles |
| **Deleted files** | Can be restored for 30 days in production and 7 elsewhere, also after the cleanup | Old versions, and a seal that refuses a wrong expiry rule | Soft delete, which holds against a wrong rule | S3 has no soft delete |
| **Databases** | Servers are shared within a tenant, never between tenants | | | |
| **OpenBao** | Unlocked by a key in the hub's account or project. The backup is outside it, in another region | | | |
| **Images** | A cache in the hub's account or project, in front of GitHub's registry | Needs a stored GitHub login that can only read | None for public images | AWS asks for one |
| **Smallest setup,** Frankfurt, a month | Two clusters, 9 machines | About $1,870 | About $1,570 | AWS's machines cost more |

### A tenant's home
The account or project a tenant's claims live in, in one environment. In the inventory, for each provider and environment:

```yaml
homes:
  default: shared          # shared | own. AWS: shared. Google: own
  madeBy: organisation     # organisation | hub. AWS: always organisation
  shared: ["333333333333"] # one or more. A full one gets no new tenants
  own: { acme/shop: "444444444444" } # tenants with a home of their own. Empty where the hub makes them
```

The render writes it into each stored claim once, and never changes it. A tenant can't set it:

```yaml
home: { kind: shared, name: data-development, id: "333333333333" }
tenant: acme/shop
unclaimed: { since: 2027-01-10, service: assets } # only after the last claim is gone
```

**This is the one thing that can't be undone:** a bucket can't move on either cloud. From `shared` to `own`, new claims go to the new home, and what exists stays. To move one: claim a second bucket, stop writing, copy, switch, drop the old claim.

### The promises
Ten, the same on both, each with a test as the attacker. How each is kept is in the two specs.

| | Promise | AWS | Google Cloud |
| --- | --- | --- | --- |
| **1** | A service can't reach another tenant's data, even when its own permission is too wide | Yes | In part: not if the owner's own list names the wrong service |
| **2** | It can't copy data to a stranger's storage | Yes | Not with a stranger's key, unless VPC Service Controls are on |
| **3** | A stranger can't be let in, not by mistake either | Yes | Yes |
| **4** | A credential taken out of a pod is useless elsewhere | Yes | Buckets and databases. The rest needs VPC Service Controls |
| **5** | The hub can't widen its own limits | Yes | Yes |
| **6** | `apply` can't read, delete or expire stored data | Yes, with the seal | It can set an expiry, but every file can be restored |
| **7** | One plugin can't do another's work | Yes | Yes |
| **8** | No control plane is ever public | Yes | Yes |
| **9** | There are no stored cloud keys | Yes | Yes |
| **10** | Nobody in the platform can close an account or project that holds data | Yes | Yes |

This is on paper: nothing was tried on an account. **Two things no promise covers:**
- **Whoever takes over Crossplane on the hub** reaches every home of that hub's environments.
- **A wrong tenant name written by our own render.** So a separate rule on the hub compares it with the namespace.

### The handover
The form, with every field explained, is `platform/providers/<name>/handover.yaml`. Filled in, by hand or from Terraform's outputs, it is in the inventory.

```yaml
hub: { id: , regions: { eu-central: { network: , nodes: [], pods: , services: } } }
environments:
  development:
    clusters: { id: , regions: { eu-central: { network: , nodes: [], pods: , services: } } }
    homes: {}                 # above
reach: []                     # who may connect to control planes and the hub's load balancer
cloudServices: []             # private addresses of the cloud's own services
dns: { private: , public: }   # public may be empty
authority:                    # who signs certificates for private names
backup: { bucket: , region: } # not in the hub's account or project
edge: none                    # organisation | cloud | none
```

Google adds `folder` for each environment, and `billingAccount`.

### A cluster's row, and its upgrade

```yaml
- provider: eks
  cluster: eks-dev-euc1
  env: development
  region: eu-central       # the account, network and ranges come from the handover
  hub: hub-other
  kubernetes: 1.36.3       # the cloud patches by itself
  nodes: 1.36.3-20261215   # the cloud's own name for the exact version
  pools: { platform: { machine: m7i-flex.xlarge, count: 3 }, tenant: { machine: m7i-flex.xlarge, count: 3 } }
```

**An upgrade is one changed row:** control plane, platform pool, tenants' pool, each only when the one before is ready. Argo CD keeps that order. An alert comes 60 days before a version's normal support ends.

### The first hub
1. A person signs in as themselves, with rights for that day.
2. A throwaway cluster makes the hub, from the same files the hub uses later. It runs on the laptop, or on a small machine in the hub's network where there is no private way in.
3. Cilium and Argo CD are put on the hub from there.
4. The hub finds itself by name. The throwaway cluster has no right to delete, so removing it removes nothing.
5. The machine and the person's rights go.

## Open: what makes the clusters
**Does Cluster API or Crossplane make the clusters that AWS and Google run?** The same on both clouds, whichever it is. Plain machines and local clusters stay with Cluster API in either case, as Crossplane can't turn machines into a cluster.

The same with either: the row, the upgrade and its order, the checks, and how a cluster joins. Both find an existing cluster by its name.

| | Cluster API | Crossplane |
| --- | --- | --- |
| **Uniform in** | The tool, for every cluster | What an engineer sees. Two tools behind it |
| **What it does for EKS or GKE** | Passes our settings on. Its own repair and ordered upgrades work on machines it made | Passes our settings on |
| **Tried by us** | Local clusters. Not pools, and not without a ClusterClass | Buckets. No cluster yet |
| **Missing on AWS** | Deletion protection. Amazon's network plugin is always installed first | Nothing found |
| **Missing on Google** | Own key for Secrets, maintenance windows, switching the DNS cache off. [Still experimental](https://github.com/kubernetes-sigs/cluster-api-provider-gcp/issues/1168) | Nothing found |
| **Known faults** | [Compares versions as plain text](https://github.com/kubernetes-sigs/cluster-api/issues/14086), which breaks upgrades on both clouds with a ClusterClass. Pools without one aren't hit | The sign-in [can end during a long operation](https://github.com/crossplane-contrib/provider-upjet-aws/issues/2292). It says "ready" too early, until the next check |
| **Dates** | Version 1.16, in April 2027, drops what both providers still use. We would wait on 1.15 | None |
| **On a break-in** | Apart from tenants' data | On AWS, one plugin makes clusters and links pods to roles |
| **Changes decisions** | [21](../decisions/0021-a-real-hub-manages-itself.md): the hub runs on EKS or GKE | 21, and [19](../decisions/0019-cluster-api-makes-clusters.md) |

**Recommended: Crossplane for these, Cluster API for machines.** Both designs came to it separately. On clusters the cloud runs, Cluster API's strengths aren't used, and its gaps are.

**The case against it:** one tool for everything is easier to learn and to test, and the laptop would try the same one that makes real clusters. Cluster API is also right if we expect to run our own machines on a cloud.

**It can probably be changed later** without making clusters again. Not tried.

## What a provider has to bring
A provider is ready when it has all of these. A check lists what is missing, and the render refuses a provider without them.

| | What | Where |
| --- | --- | --- |
| 1 | What the organisation hands over, as a form with every field explained | `platform/providers/<name>/handover.yaml` |
| 2 | Cluster templates, private only | `platform/providers/<name>/cluster/` |
| 3 | Cilium's settings | `platform/providers/<name>/cilium.yaml` |
| 4 | How the hub and the clusters sign in to each other | `platform/providers/<name>/` |
| 5 | The address where a pod gets its token, and those of the cloud's own services | The same |
| 6 | Roles for each kind of claim: `plan`, `apply`, `use` and `cleanup` | `platform/access/<claim>/<name>.yaml` |
| 7 | A composition for each kind of claim. Without one, the claim isn't offered there | `claims/<claim>/` |
| 8 | The key that unlocks OpenBao, and storage for its backups and for telemetry | The handover |
| 9 | Chart settings | `platform/targets/<name>.yaml`, as today |
| 10 | The attacker's tests, run on a real account | The provider's spec |

## What changes
Checked in the code on 1 January 2027.

### Where things go

| | Today | Becomes |
| --- | --- | --- |
| **1. Handover** | `platform/inventory/clusters.yaml` has a Google `project` on a cluster's row, and no more | For each provider: the hub's and each environment's account or project, networks and zones. A command says what is missing |
| **2. Homes** | Nothing says where a claim lives | `homes` in the inventory: `shared` or `tenant` for each provider, and a tenant can be given its own. The renderer writes the home into each stored claim, and never changes it |
| **3. Cloud sign-in** | `ClusterProviderConfig default` is written into `composition-s3.yaml` and `cloud-role.yaml.tmpl`, and `gcp` into `composition-gcs.yaml` | One for each purpose and home, which the platform fills in. A rule on the hub refuses a composition that names another |
| **4. Names** | `BucketID()` makes up to 63 characters | At most 30, hash included. Existing buckets keep theirs, as the name is read back from the file |

### Who may do what

| | Today | Becomes |
| --- | --- | --- |
| **5. Roles** | `platform/access/` doesn't exist. Roles are in `cloud-role.yaml.tmpl` and `claims/bucket/composition.yaml` | [`platform/access/`](crossplane-rights.md) is the only source. From it come the roles, and the file the organisation applies |
| **6. A pod's token** | `cli/internal/render/network.go` opens storage, but not the address that gives out tokens. By reading it, **a bucket claim can't work on EKS or GKE** | The provider's address is opened together with the claim |
| **7. Private addresses of the cloud** | `network.go` refuses every private range | Those in the handover are allowed, and only those |
| **8. Joining a cluster** | `local/scripts/register-cluster.sh` stores administrator certificates | The hub [registers it](clusters.md#proposal), with its own identity and limited rights |
| **9. OpenBao knows a cluster** | By one public key, copied once. EKS changes its keys every week | By the address where the cluster publishes them |

### The life of a claim

| | Today | Becomes |
| --- | --- | --- |
| **10. Removing** | `storedBuckets()` in `claims.go` drops the file, and Crossplane deletes the bucket if it is empty | The file stays, with a mark: since when, and whose it was. Crossplane loses the right to delete |
| **11. Claiming again** | A new bucket of the same name | The mark goes, and it is the same bucket |
| **12. Cleaning up** | Nothing | [The job](unclaimed.md), with a role of its own |
| **13. Limits** | `platform/inventory/quotas.yaml` has processor, memory and pods | Also how many of each kind of claim |

### Clusters and the hub

| | Today | Becomes |
| --- | --- | --- |
| **14. Making clusters** | `cli/internal/publish/clusters.go` knows local ones only | It fills in the provider's templates from the row. The local one is a provider like the others. What they are written for is [open](#open-what-makes-the-clusters) |
| **15. Publishing** | `publish.go` refuses a hub that isn't local, as the files have test people and tokens in them | [Real hub](real-hub.md): local values only from `local/`, and a test that finds none in a real hub's files |
| **16. Cilium** | One setting for all in `platform/hub/addons/cilium.yaml`, and not on the hub | The provider's settings, on the hub too |
| **17. The gateway** | HTTP on a port of each machine | HTTPS behind a private load balancer. `public` is a setting of a service, and needs approval |
| **18. DNS and certificates** | None on clusters | external-dns and cert-manager. Names for several regions are written by the hub |
| **19. OpenBao and telemetry** | One copy, on a pod's disk, over HTTP | Three copies of OpenBao, the cloud's key and storage, TLS |

## Risks in both designs
- **Both rest on Cilium that the cloud doesn't support.** AWS says so. For Google no official answer was found. A network fault is then ours to fix.
- **How many objects one hub can look after** isn't measured. Both designs hit that before most cloud limits.
- **Opening OpenBao's backup without its cloud.** It is locked with the cloud's key, so the copy in a second cloud has to be encrypted again for a key that is kept offline.

## In steps
Each is one or two pull requests. **1 to 10 need no account.** The local clusters become a provider first, so every step is tested on them.

| | Step | Changes | Done when |
| --- | --- | --- | --- |
| **1** | Providers as folders, `kind` first | 14, 16 | The local files are the same as before, to the byte |
| **2** | The hub registers clusters | 8, 9 | No administrator certificate is stored, and a cluster that changes its keys still gets its secrets |
| **3** | Mark in place of delete, and claiming again | 10, 11 | On the laptop, a claim removed and claimed again has its files. As Crossplane, deleting a bucket is refused |
| **4** | Handover and homes | 1, 2, 4 | The same tenant renders into a shared home and into its own, and a changed rule moves nothing that exists |
| **5** | `platform/access/` for buckets and secrets | 5 | A role written anywhere else fails the check |
| **6** | A sign-in for each purpose and home | 3 | On an emulator that checks rights, one tenant's sign-in is refused in another's home |
| **7** | Tokens and private addresses | 6, 7 | A pod with a claim reaches the token address. One without doesn't |
| **8** | Limits for claims | 13 | One claim too many is refused before it is written |
| **9** | The cleanup job, first as a list | 12 | It lists the right ones, and stops when a render drops everything |
| **10** | A real hub's files | 15, 17, 18, 19 | Nothing local is in them, and the local hub passes its tests with the same files |
| **11** | The first provider | Its own spec | The attacker's tests pass on a real account |

**First 1, 2 and 3.** They are agreed already, don't depend on a cloud, and the others build on them. The [hardening](hardening.md) marked A has to be done before step 11.

## Questions
The two specs have their own. These are for both:

| | Question | Recommended |
| --- | --- | --- |
| **1** | Cluster API or Crossplane for the clusters AWS and Google run? | [Crossplane](#open-what-makes-the-clusters) |
| **2** | May homes differ: shared on AWS, one for each tenant on Google Cloud? | Yes. Each uses the limit its cloud can enforce |
| **3** | Are database servers never shared between tenants? | Yes. It is less pooling than asked for, and costs about $14 a month for each tenant that uses one. A restore always covers a whole server |
| **4** | Keep our own Cilium, without the clouds' support and without IPv6 for pods? | Yes. Without it we lose encryption between nodes together with rules by name |
| **5** | Are tenants' web addresses private by default, and public on request? | Yes |
| **6** | Files stay restorable, and billed, for 30 days in production and 7 elsewhere? | Yes. Data is then really gone that long after the cleanup |
| **7** | Are VPC Service Controls required on Google Cloud? | No, recommended. Promises 2 and 4 are weaker without them |
| **8** | Who keeps the offline key for OpenBao's backup? | Two people of the organisation, apart from each other |
| **9** | Which provider first? | AWS. It keeps more of the promises, and says what it thinks of our Cilium |

## Not chosen
- **The same home on both clouds.** `own` everywhere means 300 AWS accounts for 100 tenants, and a wait for each new one. `shared` everywhere gives up the one limit Google applies to every call.
- **Different tools for clusters on AWS and on Google Cloud.** It was so in the first drafts, and nothing forces it.
- **Our own words for permissions,** translated for each cloud. A right that is too wide would hide in the translation ([why](crossplane-rights.md#one-place-for-all-of-them)).
- **A provider that is half there.** It would fail for a tenant, not for us.
