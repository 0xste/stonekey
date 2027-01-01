# Spec: what changes before any real provider

Status: **draft.** Nothing here is built. It follows from two designs made apart from each other, for [AWS](https://github.com/0xste/stonekey/pull/43) and [Google Cloud](https://github.com/0xste/stonekey/pull/44).

## Goal
Adding a provider is data and a folder of its own files. Nothing in the renderer, the publisher or a tenant's files changes for it. This lists what has to be done once, before the first one.

## In short
- **The platform is told where things go:** accounts or projects, networks, zones. It creates none of the organisation's setup.
- **Each tenant has a home in each environment:** the account or project its claims live in. It is recorded, so a provider may share one between tenants or give each its own.
- **Every permission comes from `platform/access/`,** for one purpose and one home.
- **Removing a claim marks it.** Nothing but the cleanup job can delete.
- **Most of it can be built and tested on a laptop.**

## Where the two designs agree
Both came to these by themselves, so they are rules for any provider:
- The organisation hands over networks and guardrails. Limits that hold the platform itself are set by the organisation, and the hub can't widen them.
- The hub has an account or project of its own. Clusters have one per environment, and claims are never in the same one as clusters.
- Control planes are private from the call that makes them. The render refuses anything else.
- No stored keys: a pod signs in as itself, and so does the hub.
- Managed Kubernetes, with our own Cilium on ordinary machines.
- Tenants' web addresses are private. Public is a choice that the platform team approves.
- Access ends when the claim goes. Data stays until the cleanup.

## Where they differ, and how the platform handles both

| | AWS | Google Cloud | In the platform |
| --- | --- | --- | --- |
| **A tenant's home** | Shared by an environment's tenants | One for each tenant and environment | A rule for each provider, `shared` or `tenant`. The result is recorded |
| **Why** | A bucket can be made with a tag, and AWS compares tags at each call | A bucket gets a tag only after it is made, so a shared project is weak | |
| **Who makes a home** | The organisation | The hub, inside a folder it was given | The list of homes is the same. Who fills it in differs |
| **What makes clusters** | Cluster API | Crossplane, until Cluster API's GKE support is ready | One row in the inventory, and a folder of templates for each provider |
| **A wrong expiry rule** | Refused, by a tag that seals the bucket (not confirmed) | Can't be refused. Deleted files can be restored | Each provider says which of the two it has. A test proves it |
| **Bucket names** | 34 characters are left in Frankfurt | 63 | At most 30 for all |
| **Kubernetes version** | AWS picks the patch | Google patches control planes, nodes are exact | A minor version, and an exact one for nodes where there is one |

**The homes are the one thing that can't be undone:** a bucket can't move to another account or project on either cloud.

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
| **14. Making clusters** | `cli/internal/publish/clusters.go` knows local ones only | It fills in the provider's templates from the row. The local one is a provider like the others |
| **15. Publishing** | `publish.go` refuses a hub that isn't local, as the files have test people and tokens in them | [Real hub](real-hub.md): local values only from `local/`, and a test that finds none in a real hub's files |
| **16. Cilium** | One setting for all in `platform/hub/addons/cilium.yaml`, and not on the hub | The provider's settings, on the hub too |
| **17. The gateway** | HTTP on a port of each machine | HTTPS behind a private load balancer. `public` is a setting of a service, and needs approval |
| **18. DNS and certificates** | None on clusters | external-dns and cert-manager. Names for several regions are written by the hub |
| **19. OpenBao and telemetry** | One copy, on a pod's disk, over HTTP | Three copies of OpenBao, the cloud's key and storage, TLS |

## Also missing in both designs
- **Opening OpenBao's backup without its cloud.** It is locked with the cloud's key, so the copy in a second cloud is useless when the first is gone. It has to be encrypted again for a key that is kept offline.
- **Both rest on Cilium that the cloud doesn't support.** AWS says so. For Google no official answer was found. A network fault is then ours to fix.
- **No IPv6 for pods** on either, with our own Cilium. It ends at the load balancer.
- **How many objects one hub can look after** isn't measured. Both designs hit that before most cloud limits.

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
| **1** | May a tenant's home differ: shared on AWS, its own on Google Cloud? | Yes. Each uses the limit its cloud can enforce. One rule for both would be a project or account for every tenant, which on AWS means hundreds of accounts |
| **2** | May Crossplane make the clusters on Google Cloud? It is an exception to [decision 19](../decisions/0019-cluster-api-makes-clusters.md) | Yes, until Cluster API's GKE support is ready. If AWS comes first, this can wait |
| **3** | Keep our own Cilium, without the cloud's support and without IPv6 for pods? | Yes. Without it we lose encryption between nodes together with rules by name |
| **4** | Are tenants' web addresses private by default, and public on request? | Yes |
| **5** | Who keeps the offline key for OpenBao's backup? | Two people of the organisation, apart from each other |
| **6** | Which provider first? | AWS. Cluster API makes its clusters as decided, and nothing in the design rests on an unanswered support question as large as Google's |

## Not chosen
- **One design for both clouds.** It would be the weaker of the two everywhere.
- **Our own words for permissions,** translated for each cloud. A right that is too wide would hide in the translation ([why](crossplane-rights.md#one-place-for-all-of-them)).
- **A provider that is half there.** It would fail for a tenant, not for us.
