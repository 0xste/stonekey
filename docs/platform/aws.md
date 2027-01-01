# Spec: Stonekey on AWS

Status: **draft.** Nothing here is built, and nothing was tried in an AWS account. Facts were looked up on 1 January 2027. What could not be confirmed says so. It has the same shape as the [Google Cloud design](https://github.com/0xste/stonekey/pull/44). What both need first is in [what changes before any real provider](https://github.com/0xste/stonekey/pull/45).

## Goal
Stonekey runs in new accounts of an organisation that already uses AWS. It reuses the network, guardrails, sign-in and log archive. Nothing of the platform is reachable from the internet, and one tenant can't reach what another tenant claimed.

## In short
- **Accounts:** one for the hub. For each environment, one for clusters and one for what tenants claim.
- **Tenants share the claims account of an environment** by default. A tenant can be given its own.
- **Ten promises,** the same as on Google Cloud, each with a mechanism and a test. What limits the hub is set by the organisation, from a template we generate.
- **Clusters are EKS, the hub too,** with a private control plane from the create call, and our own Cilium. Which tool makes them is [open](#what-makes-them).
- **The network is given to us.** We make none.
- **Tenants' addresses are private.** A public one is a choice, and goes through a front outside our networks.
- **Removing a claim** ends the access at once. A job cleans up later, and files can be restored for 30 more days in production.

## What it expects, and what it makes

| | The organisation hands over | Stonekey makes | How |
| --- | --- | --- | --- |
| **Accounts** | Three to start: `hub`, `clusters-development`, `data-development`. Two more for each further environment | Nothing. It never creates or closes an account | Account numbers |
| **Guardrails** | Its own policies, plus [ours](#organisation-policies) on these accounts | The text of ours | Files we generate |
| **Roles** | Runs our template once in each account, and again when it changes | The template, from `platform/access/` | CloudFormation, which needs no extra program. The same JSON can go into Terraform or OpenTofu |
| **Network** | For the hub and for each environment, in each region: a VPC (a private network) with a range nobody else uses, private subnets in three zones, a second range for pods, routes, a security group for control planes, an S3 endpoint | Internal load balancers | IDs. Own VPCs, or subnets [shared from a network account](https://docs.aws.amazon.com/eks/latest/userguide/network-reqs.html) |
| **Between networks** | A transit gateway (AWS's central router) or anything else that allows the [connections](#network) below | A check that tries them, and tries what must fail | Already in place |
| **The way out** | To the internet, with an address list | Nothing | Already in place |
| **DNS** | A private zone, and a public one if tenants may be public | Records in them | Zone IDs |
| **Backups** | A bucket in an account that isn't the hub's, in another region | Backups, which it can add, and not read or delete | Bucket name |
| **Certificates** | An authority for private names | Requests to it | Address |
| **People and logs** | Sign-in to AWS, an emergency role, and CloudTrail (AWS's record of API calls) in its log archive | Nothing. Stonekey's roles are for machines | Already in place |

**The handover is one file,** filled in by hand or from Terraform's outputs. Its fields are the same on every provider. A check reads it first and lists what is missing. Without the organisation policies it refuses production.

## Where things live

| Account | Holds | Who can act in it |
| --- | --- | --- |
| `hub` | The hub cluster, telemetry, the key that unlocks OpenBao, a cache of images | Hub programs. No tenant |
| `clusters-<environment>` | Workload clusters and their load balancers, in all regions | The `clusters` role, and each cluster's own programs |
| `data-<environment>` | Buckets, later databases and queues, and the roles tenants' services use. No network of its own | One role for each purpose, and the services |
| `data-<environment>-<hash>` | The same, for one tenant with a home of its own | The same |

- **Claims are apart from clusters,** so a cluster's admin or a node has no right on stored data, and the account can refuse every service that no claim uses.
- **The organisation makes the accounts.** AWS allows that [only from its management account](https://docs.aws.amazon.com/organizations/latest/APIReference/API_CreateAccount.html), and the hub must never act there.

### Organisation policies
Service control policies (SCPs) limit who acts in an account. Resource control policies (RCPs) limit who can reach what is in it. They [cover S3, STS, KMS, SQS and Secrets Manager](https://docs.aws.amazon.com/organizations/latest/userguide/orgs_manage_policies_rcps.html), but not IAM, RDS or EKS. Both are short: [10,240 and 5,120 characters](https://docs.aws.amazon.com/organizations/latest/userguide/orgs_reference_limits.html). Ours say:

| Where | Rule |
| --- | --- |
| All | No change to our roles, boundaries and policies except by the organisation's deployment role. No access keys, no IAM users |
| `hub`, `clusters-*` | No cluster with a public control plane, with the [condition AWS added in April 2026](https://aws.amazon.com/about-aws/whats-new/2026/04/amazon-eks-iam-condition-keys/) |
| `data-*` | Only the services claims use. No bucket policies. Public access stays blocked. Buckets only in the account's [own namespace](https://docs.aws.amazon.com/AmazonS3/latest/userguide/gpbucketnamespaces.html), so no stranger can take a name |
| `data-*` (RCP) | Only identities of the organisation can use a bucket or take on a role |

## Network
```mermaid
flowchart LR
  front["Public front,<br/>only if a tenant asks"] -.-> c
  h["<b>hub</b><br/>Hub cluster"] <--> tgw["Central router,<br/>given"] <--> c["<b>clusters-development</b><br/>Workload clusters"]
  h --> out["Way out, given"]
  c --> out
  c -- "S3 endpoint" --> s["<b>data-development</b><br/>Buckets"]
```

| From | To | For |
| --- | --- | --- |
| Hub | The control planes, 443 | Argo CD, and what makes clusters |
| Workload clusters | The hub's private load balancer, 443 | OpenBao, telemetry |
| The organisation's private network | The hub's private load balancer, 443 | People |
| Both | The way out, 443 | AWS's own addresses, registries, git |

**Everything else fails, and a check proves it.** The hub and production must each have a network of their own, and every environment should. In a shared one, a credential from development would work in the other environment too.
- **Addresses:** a small routed range for nodes and load balancers, and a second one for pods, such as `100.64.0.0/16`, that never leaves the VPC.
- **IPv4 inside.** EKS has [no pods with both kinds of address](https://docs.aws.amazon.com/eks/latest/userguide/cni-ipv6.html), and Cilium's IPv6 for AWS is [beta](https://docs.cilium.io/en/v1.20/network/concepts/ipam/eni/). IPv6 ends at the public front.

### Private control planes
EKS gives a new cluster a [public control plane unless told otherwise](https://docs.aws.amazon.com/eks/latest/userguide/cluster-endpoint.html). Three layers stop that: the render refuses a cluster that doesn't say `private`, the organisation policy refuses the call, and a check from outside gets no answer. The name resolves everywhere, to private addresses, so the hub only needs a route.

### The way out
- **S3** goes through a [gateway endpoint](https://docs.aws.amazon.com/vpc/latest/privatelink/vpc-endpoints-s3.html), which is free and works inside its own VPC only. Its policy allows our accounts' buckets and no others.
- **Other AWS services** go through the way out. Private endpoints are possible, and [cost more](#limits-and-cost). With no way out at all EKS [needs a list of them](https://docs.aws.amazon.com/eks/latest/userguide/private-clusters.html), and that isn't the first version.

### Tenants' web addresses and DNS
- **Private is the default:** a private load balancer, and a name in the private zone.
- **Public** is `public: true` in the service's file, and the platform team approves it. No gateway and no machine gets a public address. The handover says which front there is: the organisation's own, or AWS's, which is CloudFront with a [VPC origin](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/private-content-vpc-origins.html), a private connection to the load balancer.
- **CloudFront's catch:** the VPC needs an internet gateway attached, though nothing is routed through it, and an exception where AWS's switch [blocks public access to VPCs](https://docs.aws.amazon.com/vpc/latest/userguide/security-vpc-bpa-basics.html). Some organisations will refuse both, and then use their own front.
- **Names:** external-dns on a cluster may only change [names of its own region](https://docs.aws.amazon.com/Route53/latest/DeveloperGuide/specifying-rrset-conditions.html). Crossplane on the hub writes names for all regions, with health checks that move traffic without the hub.

### The first hub, from a laptop
1. A person signs in as themselves, with rights for that day.
2. A throwaway cluster makes the hub, from the same files the hub uses later. It runs where the hub's private address answers: on the laptop, with the organisation's private way in. Without one, on a small machine in the hub's network with no public address, in a shell opened with Session Manager, AWS's remote shell.
3. Cilium and Argo CD are put on the hub from the same place.
4. The hub applies its own files, and finds itself by name. The throwaway cluster has no right to delete, so taking it away removes nothing. The machine and the person's rights go.
5. **Only when a hub is made again:** it reads the IDs of the [links between pods and roles](#identity-step-by-step) from AWS, and writes them into its objects.

- **A shell only.** Forwarding a port to another host is refused: until agent 3.3.4851.0 it [let a person take the machine's own role](https://aws.amazon.com/security/security-bulletins/2026-107-aws/), and [such sessions aren't logged](https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-logging.html).
- **The same machine is the emergency way in** ([A11](hardening.md#public-networking)). Starting it needs the organisation's emergency role, and raises an alert.

## Clusters
**EKS, the hub too.** Plain machines with kubeadm would be the same on every provider. But three small ones cost about $284 a month against EKS's [$73](https://aws.amazon.com/eks/pricing/), we would repair etcd and build images ourselves, and [Pod Identity](https://docs.aws.amazon.com/eks/latest/userguide/pod-identities.html) doesn't exist there. The price of EKS: versions expire on AWS's dates, and the audit log [goes to CloudWatch](https://docs.aws.amazon.com/eks/latest/userguide/control-plane-logs.html) on best effort, with no choice of what it records. This changes one part of [decision 21](../decisions/0021-a-real-hub-manages-itself.md): the hub no longer runs on plain machines.

### What makes them
**Open, the owner decides: Cluster API or Crossplane,** and then the same on both clouds. The case for each is in [the third spec](https://github.com/0xste/stonekey/pull/45). Until then this spec keeps to Cluster API, as [decided](../decisions/0019-cluster-api-makes-clusters.md):
- **Its AWS provider,** [v2.13.1](https://github.com/kubernetes-sigs/cluster-api-provider-aws/releases), takes on the role `clusters` in the clusters account. The VPC is given by ID, and [left alone](https://cluster-api-aws.sigs.k8s.io/topics/bring-your-own-aws-infrastructure). The role can make no roles, and can't delete a cluster: that right is given for a removal and taken back, as the provider has no setting for deletion protection.
- **No ClusterClass here.** From 1.14 Cluster API [compares versions as plain text](https://github.com/kubernetes-sigs/cluster-api/issues/14086), and EKS adds an ending, as in `v1.36.3-eks-cb19647`. With a ClusterClass [the first upgrade would never start](https://github.com/kubernetes-sigs/cluster-api/blob/v1.15.1/exp/topology/desiredstate/desired_state.go#L653). Without one, and with pools, nothing breaks on our 1.15.1. Read in the code, not tried.
- **Two things are behind:** the provider is [tested with 1.13.4](https://github.com/kubernetes-sigs/cluster-api-provider-aws/blob/v2.13.1/go.mod) and not with ours, and its tests make a pool but [never upgrade one](https://github.com/kubernetes-sigs/cluster-api-provider-aws/blob/v2.13.1/test/e2e/suites/managed/upgrade_test.go#L73).
- **A date to watch:** Cluster API drops the old interface between its parts in [version 1.16, April 2027](https://github.com/kubernetes-sigs/cluster-api/blob/main/docs/book/src/reference/versions.md). The AWS provider [still uses it](https://github.com/kubernetes-sigs/cluster-api-provider-aws/issues/5448), and its move has no date. So the hub stays on 1.15 until then.

### How they are set up
- **Nodes** are node groups run by AWS, in three zones, with Amazon Linux 2023: `platform` and `tenant` on a workload cluster, one on the hub. AWS [replaces broken ones](https://docs.aws.amazon.com/eks/latest/userguide/node-repair.html).
- **A pod can't read its node's role:** the metadata service [answers one hop away only](https://docs.aws.amazon.com/eks/latest/userguide/al2023.html), and Cilium blocks the address.
- **Our own Cilium, on the hub too.** Pods get VPC addresses, because the control plane has to reach webhooks such as Kyverno's, and can't [with Cilium's own overlay](https://docs.cilium.io/en/v1.20/installation/k8s-install-helm/). Amazon's plugin is there at first, and Cluster API's provider [deletes it](https://cluster-api-aws.sigs.k8s.io/topics/eks/pod-networking). kube-proxy stays, as on the local clusters.
- **Nodes carry Cilium's taint,** so no pod runs before it. A node group [fails when nodes don't connect within 15 minutes](https://docs.aws.amazon.com/eks/latest/userguide/troubleshooting.html), so Cilium has to arrive before that.
- **Amazon [supports only its own plugin](https://docs.aws.amazon.com/eks/latest/userguide/alternate-cni-plugins.html).** A network fault is ours.

### Upgrades
- **The cluster's row has the minor version, and the exact version of the nodes.** AWS patches the control plane. A changed row upgrades the control plane, then the platform's pool, then the tenants'. Argo CD keeps that order, and [upgrades.md](upgrades.md) says which cluster is next. AWS can [take a minor version back within 7 days](https://docs.aws.amazon.com/eks/latest/userguide/rollback-cluster.html).
- **Each version has [14 months, then 12 more that are paid](https://docs.aws.amazon.com/eks/latest/userguide/kubernetes-versions.html).** Ours, 1.35, leaves the first period on **27 March 2027**, so start on 1.36, which has until 2 August 2027. An alert comes 60 days before. The paid period stays allowed: a late upgrade then costs $0.50 an hour, and isn't forced on us.

### What can't be changed later
A cluster's VPC, region, name and address family, and its network plugin without new nodes. A bucket's name, account and region. Routing the control plane's own traffic is [a one-way switch](https://docs.aws.amazon.com/eks/latest/userguide/control-plane-egress.html), and stays off.

## Isolation of what tenants claim
### Homes
A tenant's **home** is the account its claims live in, in one environment. It is `shared` or `own`. The render writes it into each claim's file, and never changes it.

| | One account for all | **Shared: one for each environment** | Own: one for each tenant and environment |
| --- | --- | --- | --- |
| **A wrong policy on a service** | Reaches everything, production too | The tag still stops it | The account stops it |
| **Breaking into the bucket plugin** | All tenants, all environments | All tenants of one environment | **The same:** one plugin has the role in every account |
| **Limits** | One set for all | One for each environment | One for each tenant |
| **A new tenant needs** | A pull request | A pull request | An account for each environment from the organisation |
| **Accounts for 100 tenants, 3 environments** | 1 | 3 | 300. AWS starts with [10, and makes 5 at once](https://docs.aws.amazon.com/organizations/latest/userguide/orgs_reference_limits.html) |

**Recommended: `shared` is the default. `own` is for a tenant whose contract or regulator asks for it.**

**The case against it.** An account is the one limit in AWS that needs no policy to be right. In a shared one, tenants are kept apart by policies we write, and the tag and the name both come from our own render. One bug there can get both wrong, and a break-in at the role plugin can set both. Either opens every tenant of that environment.

**Why it is still the choice:** an own account doesn't stop the worst case, a break-in at Crossplane. A wrong policy alone isn't enough, as AWS compares the tag too, and a rule on the hub compares the tag with the namespace, apart from the render. And each new tenant would wait for the organisation, which has to make, guard and check every account.

**From `shared` to `own`:** new claims go to the new home at once. What exists stays where it is, as [a bucket can't change accounts](https://docs.aws.amazon.com/AmazonS3/latest/userguide/BucketRestrictions.html). To move one, the tenant claims a second bucket, copies, points its service there and drops the old claim.

### The promises
The same ten as on Google Cloud, where the first two are kept only in part. Each has a [test](#tests).

| | Promise | What keeps it |
| --- | --- | --- |
| **1** | A service can't reach another tenant's data, even when its own permission is too wide | Each service's role and each bucket carry `stonekey-tenant`. A [boundary](https://docs.aws.amazon.com/IAM/latest/UserGuide/access_policies_boundaries.html), a ceiling on the role, lets it through only when they match |
| **2** | It can't copy data to a stranger's storage | The S3 endpoint's policy |
| **3** | A stranger can't be let in, not by mistake either | The RCP, and public access blocked |
| **4** | A credential taken out of a pod is useless elsewhere | The boundary allows only the environment's VPCs |
| **5** | The hub can't widen its own limits | Roles, boundary and policies belong to the organisation's deployment role |
| **6** | `apply` can't read, delete or expire stored data | It has no right to. Expiry is closed by a tag, `sealed`, which is set last |
| **7** | One plugin can't do another's work | A role for each purpose, which trusts one plugin |
| **8** | No control plane is ever public | [Three layers](#private-control-planes) |
| **9** | There are no stored cloud keys | The SCP |
| **10** | Nobody in the platform can close an account that holds data | Only the organisation can |

- **Tags work only once [access by tags](https://docs.aws.amazon.com/AmazonS3/latest/userguide/buckets-tagging-enable-abac.html) is on** for a bucket. It is off by default. Until then nothing matches, and the service has no access.
- **A create call can't be tied to the right tenant.** AWS can demand the account's namespace and [some tenant tag](https://docs.aws.amazon.com/AmazonS3/latest/userguide/buckets-tagging.html). That it is the right one is checked by the render, and by the rule on the hub.
- **The seal** is needed because a rule of one day deletes everything, and AWS can't check what a rule says. AWS [lists the tag condition](https://servicereference.us-east-1.amazonaws.com/v1/s3/s3.json) for every call on a bucket. Not tried. Until it is, a person approves changes to expiry.
- **No promise covers** a wrong tenant tag, as said above, or whoever takes over Crossplane on the hub: they reach every home of its environments.

### Pooling
- **Buckets and queues: one for each claim.** They are quick to make and cost nothing when empty. Expiry and versions are set for a whole bucket.
- **Database servers: shared within a tenant, never between tenants.** A restore or an administrator covers the whole server. The smallest costs [about $14 a month](https://pricing.us-east-1.amazonaws.com/offers/v1.0/aws/AmazonRDS/current/eu-central-1/index.json). An account starts with [40 in a region](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/CHAP_Limits.html).

## Identity, step by step
**Pod Identity** gives a pod a short-lived AWS role, by its namespace and service account. An agent on each node hands it out. There are no keys. The link between the two has an ID that AWS makes up, and a service account can have [only one](https://docs.aws.amazon.com/eks/latest/userguide/pod-identities.html). So a new hub has to [look the IDs up](https://docs.aws.amazon.com/eks/latest/APIReference/API_ListPodIdentityAssociations.html) before it can change a link.

**A claim, on the hub**
1. The tenant's file is merged and rendered. The platform, not the tenant, adds the home.
2. The bucket plugin's pod gets its own role in the `hub` account. That role can only take on other roles, from a list.
3. Through the provider config `bucket-apply--data-development` it takes on that role in that account. A rule on the hub refuses a composition that names another.
4. It makes the bucket with the tenant tag, turns on access by tags, and seals it.
5. The role plugin makes the service's role, with the boundary, the tenant tag and a policy for that one bucket. It has no right on any bucket.

**A tenant's pod**
1. Pod Identity [takes two steps itself](https://docs.aws.amazon.com/eks/latest/userguide/pod-id-assign-target-role.html): a role in the `clusters` account that can only take on services' roles, then the service's own in `data`.
2. The service's role trusts only that first role, and only with the right clusters account, namespace and service account, which AWS fills in.
3. S3 checks the organisation policy, the boundary, and the service's policy.

**The hub, to a cluster:** Argo CD and Crossplane each sign in with their own AWS role, which EKS maps to a [limited Kubernetes group](https://docs.aws.amazon.com/eks/latest/userguide/access-entries.html). [Argo CD](https://argo-cd.readthedocs.io/en/stable/operator-manual/declarative-setup/#eks) and [Crossplane's Kubernetes plugin](https://github.com/crossplane-contrib/provider-kubernetes/tree/v1.4.1/examples/namespaced/provider) both support it.

**A cluster, to OpenBao:** with its own signed tokens. EKS [changes its keys every 7 days](https://docs.aws.amazon.com/eks/latest/userguide/irsa-fetch-keys.html), so OpenBao fetches them from the address EKS publishes.

## Life of a resource

| Step | Bucket | Secret | Database, later | Who |
| --- | --- | --- | --- | --- |
| **Claim** | Made in the tenant's home, tagged and sealed | A path in OpenBao | A database on the tenant's server | `apply` |
| **Use** | Read or write objects | Read into memory | A [sign-in of 15 minutes](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/UsingWithRDS.IAMDBAuth.html), no password | `use` |
| **Detach** | The bucket leaves the service's policy, and stays | The right and the copy go. The value stays | The right to sign in goes, open connections are closed | `apply` |
| **Mark** | In git: unclaimed, since when, whose. Also as a tag | Only if the owner asked | As a bucket | The render, then `apply` |
| **Come back** | The same bucket, the right again | The same value | The same database | A new claim, merged |
| **Clean up** | A rule expires the files. A later run deletes the empty bucket | All versions | A last backup, then the database | `cleanup` |
| **Regret** | 30 days in production, 7 elsewhere | None | From the last backup | The platform team |

- **Waiting times** are those in [unclaimed.md](unclaimed.md). AWS enforces the mark for `cleanup`. The job checks the date and the approval.
- **Detaching changes the policy, and that makes it quick.** Taking away only the link between pod and role isn't enough: a pod keeps a credential for [up to 59 minutes](https://docs.aws.amazon.com/eks/latest/userguide/pod-id-assign-target-role.html). A policy is checked at each call. IAM changes take some seconds to spread, and AWS gives no upper limit.
- **Regret comes from old versions,** which are on in every environment. A deleted or overwritten file stays as one, and [expires after those days](https://docs.aws.amazon.com/AmazonS3/latest/userguide/intro-lifecycle-rules.html). After a cleanup too, so the empty bucket goes that much later.

## Hub services

| | On AWS |
| --- | --- |
| **OpenBao, unlocking** | [AWS's key service](https://openbao.org/docs/configuration/seal/awskms/), with a key in the `hub` account that organisation policy lets nobody delete |
| **OpenBao, backup** | Every hour to the handed-over bucket. A copy in a second cloud has to be encrypted again for an offline key, as one locked by AWS [can't be opened without it](https://docs.aws.amazon.com/kms/latest/developerguide/importing-keys-conceptual.html) |
| **Telemetry** | Buckets in the `hub` account, one for each store, with its own role |
| **Images** | A cache in the `hub` account, in front of [our signed copies](image-trust.md) in GitHub's registry. AWS's cache [asks for a login there](https://docs.aws.amazon.com/AmazonECR/latest/userguide/pull-through-cache.html), also for public images: a GitHub one that can only read, stored in Secrets Manager. That our signatures come through is not tried |
| **Certificates** | cert-manager. Public names are proven through DNS. Private ones come from the authority in the handover |
| **Kubernetes' own secrets** | [Encrypted by EKS](https://docs.aws.amazon.com/eks/latest/userguide/envelope-encryption.html) |

## Failure and recovery

| What fails | What happens |
| --- | --- |
| **A zone** | Everything runs in three, and goes on in two |
| **A region** | Services in two regions go on in the other. A bucket is in one region, and waits with it. A hub elsewhere needs its **network handed over beforehand** |
| **The hub** | Services run, changes wait. A new hub, from the same files, [finds clusters by name](https://github.com/kubernetes-sigs/cluster-api-provider-aws/blob/v2.13.1/pkg/cloud/services/eks/cluster.go#L50), and buckets too. So an account holds no clusters but ours. Links between pods and roles it has to look up. OpenBao comes back from its backup. Within one hour is **not confirmed** |
| **A workload cluster** | Made again from its row. It holds no data, and the services' roles already trust it |
| **The connection between the networks** | The hub loses its clusters. They go on running, without new secrets or changes |
| **All of AWS** | A hub elsewhere, from git and the second backup. Tenants' buckets aren't copied |

## What changes only for AWS
What every provider needs is in [the third spec](https://github.com/0xste/stonekey/pull/45).

| What | Today | Becomes |
| --- | --- | --- |
| **A service's role** | `cloudRole()` in `cli/internal/render/tenancy.go`: one for each cluster, trusts Pod Identity without conditions, no boundary or tags | One for each environment in the tenant's home, with conditions, boundary, path and tag |
| **Bucket names** | `BucketID()`, in the namespace all AWS customers share | The account's namespace, which leaves 34 characters in Frankfurt |
| **Bucket settings** | `composition-s3.yaml`: versions in production only, no access by tags | Both in every environment, and the seal |
| **Cluster templates** | Local ones only, with a ClusterClass | EKS, its node groups and access, as files in `platform/providers/` |
| **A hub made again** | `make up-hub` has buckets adopted by name | It also looks up the links between pods and roles |
| **Clusters in the inventory** | Placeholders in four environments and regions | One outside production first |

## Where it differs from Google Cloud, and why

| | AWS | Google Cloud | Why |
| --- | --- | --- | --- |
| **A tenant's home** | Shared, or its own on request | Its own | AWS compares a caller's tag with a bucket's, and Google can't. Only the organisation can make an AWS account, and a project also the hub |
| **Deleted files** | Old versions, and a tag that seals the expiry rule | Soft delete | S3 has no soft delete |
| **A pod with a stranger's key** | Stopped by the S3 endpoint's policy | Only stopped by VPC Service Controls | Google's private address for its APIs has no such policy |
| **Networks** | One for each region | One covers all regions | How each cloud builds them |
| **Hub to clusters** | Transit gateway | VPN, a shared network, or Network Connectivity Center | Peering doesn't reach a private control plane on Google |
| **A service's right** | A role for each service, and a link that a new hub has to look up | The bucket's list names the pod | S3 knows AWS roles only |
| **The public front** | CloudFront, outside the cluster's network | A load balancer | A public load balancer on AWS would need public subnets |
| **The image cache** | Needs a stored GitHub login | No login for public images | AWS asks for one |

## Limits and cost
Assumed: a tenant has 10 services and 10 buckets in an environment, all services on one cluster. A bucket is about 7 objects in Crossplane, a service 2.

| In one environment | 10 tenants | 100 | 1,000 |
| --- | --- | --- | --- |
| **Roles** | 100 | 1,000, the [default limit](https://docs.aws.amazon.com/IAM/latest/UserGuide/reference_iam-quotas.html) | 10,000, the highest. **A second shared account before that** |
| **Buckets** | 100 | 1,000 | 10,000, the [default limit](https://docs.aws.amazon.com/AmazonS3/latest/userguide/BucketRestrictions.html) |
| **Pod Identity links** | 100 | 1,000 | 10,000. A cluster can have [5,000](https://docs.aws.amazon.com/eks/latest/userguide/pod-identities.html), so **a second cluster at 500 tenants** |
| **Objects in Crossplane** | 900 | 9,000 | 90,000. **Not measured** |

**Role sessions:** Crossplane's AWS provider [doesn't keep Pod Identity sessions](https://github.com/crossplane-contrib/provider-upjet-aws/blob/v2.10.0/internal/clients/creds_cache.go), so each check of an object asks for a new one. 90,000 objects every 10 minutes is 150 a second, of [600 allowed](https://docs.aws.amazon.com/IAM/latest/UserGuide/reference_iam-quotas.html).

The smallest real setup: a hub and one workload cluster, three zones, no traffic. Frankfurt, US dollars, 730 hours.

| | Price | A month |
| --- | --- | --- |
| 2 control planes | [$0.10 an hour](https://aws.amazon.com/eks/pricing/) | $146 |
| 9 machines, `m7i-flex.xlarge`, 4 processors and 16 GB (3 hub, 3 platform, 3 tenant) | [$0.229 an hour](https://pricing.us-east-1.amazonaws.com/offers/v1.0/aws/AmazonEC2/current/eu-central-1/index.json) | $1,507 |
| 9 disks, 100 GB | $0.0952 per GB | $86 |
| 2 private load balancers | [$0.027 an hour](https://pricing.us-east-1.amazonaws.com/offers/v1.0/aws/AWSELB/current/eu-central-1/index.json) | $39 |
| 2 connections to a transit gateway | [$0.06 an hour, $0.02 per GB](https://pricing.us-east-1.amazonaws.com/offers/v1.0/aws/AmazonVPC/current/eu-central-1/index.json) | $88 |
| **Together** | | **About $1,870** |

- **Not included:** storage, traffic, logs, CloudFront, tax. Without a central way out, each NAT gateway is $38 and $0.052 per GB. A private endpoint for one AWS service in three zones is $26.
- **Not measured:** whether three such machines are enough for a real hub.
- **The same setup on Google Cloud** is about $1,570, mostly because its machines cost less.

## Not chosen

| | Why not |
| --- | --- |
| **One role for all services, told apart by tags only** | Far fewer roles, but one layer where there should be two. The way out if 10,000 roles get in the way |
| **A provider config for each tenant** in a shared home, with the tenant in the session | AWS would then refuse a wrong tag on a create call. It catches our mistakes, and no break-in, since the plugin picks the session. Can be added later |
| **A key for each tenant** | $1 a month each, and one more thing whose loss destroys data. For a tenant that has to hold its own |
| **Access points or bucket policies for each tenant** | A third place for rules, and within one account the role's policy and boundary do the same |
| **IRSA,** the older way to give pods a role | Each account has to trust each cluster, and a rebuilt hub would need new trust in all of them |
| **Cilium on top of Amazon's plugin, or EKS Auto Mode** | Two network plugins to debug. Auto Mode allows no other plugin |
| **Amazon's hosted Argo CD and resource controllers** | Another Argo CD than on other providers, [billed for each application](https://aws.amazon.com/eks/pricing/) |

## Tests
Each from the place of an attacker or a failure. The first ten go with the promises.
1. As a service with a policy for every bucket: another tenant's bucket is refused.
2. As a service: writing to a stranger's bucket is refused, also when it lets that service in.
3. As an identity outside the organisation, named in a role's trust: refused.
4. With a pod's credential, from outside the VPC: its own bucket is refused.
5. As the role plugin: a role without the boundary, or a changed boundary, is refused.
6. As `apply`: reading or deleting an object, shortening expiry and changing a tenant tag are refused.
7. As the bucket plugin: making a role is refused, and as an admin of a cluster, anything in `data`.
8. As the `clusters` role: a public control plane is refused. From the internet, nothing of ours answers, from the first minute.
9. As an admin of an account: making an access key is refused.
10. As any role of the platform: closing an account is refused.

Then, as on Google Cloud: detach while a pod runs, and time it. Claim again, and it is the same bucket. Restore a deleted file after the cleanup. No pod runs on a new node before Cilium. Delete the hub: every service still reads its bucket, and a new hub takes over without making or deleting anything, links between pods and roles too.

## In steps
The steps without an account are in [the third spec](https://github.com/0xste/stonekey/pull/45). AWS adds to them: the template and the organisation policies, generated, and EKS clusters as files.

**With three accounts:**
1. A throwaway cluster, to settle what is not confirmed: a node group upgraded, a cluster and its links found again by another hub, the seal, Cilium within 15 minutes, signatures through the cache.
2. The check of the handover.
3. The first hub, its removal and its return, timed.
4. A cluster outside production.
5. A bucket claim, with every attacker's test above. **No tenant before these pass.**
6. The cleanup job, first as a list.
7. Private web addresses, then public ones.
8. A second region.

## Questions for the owner

| | Question | Recommendation |
| --- | --- | --- |
| **1** | May tenants of one environment share an account for claims, with an own one where a contract asks for it? | Yes |
| **2** | Cluster API or Crossplane for the clusters AWS and Google run? | In [the third spec](https://github.com/0xste/stonekey/pull/45), with both cases. Either way the hub runs on EKS, which changes decision 21 |
| **3** | Are tenants' web addresses private by default, and public on request, through a front outside our networks? | Yes |
| **4** | Must an organisation attach our policies and apply our role template itself? | Yes, and production refuses to start without them. Otherwise the hub could widen its own limits |
| **5** | Where there is no private way in: is a temporary machine reached with Session Manager fine for the first hub? | Yes, with a shell only, and deleted afterwards |
| **6** | Are database servers shared within a tenant, and never between tenants? | Yes. It is less pooling than first planned, and costs about $14 a month for each tenant |
| **7** | Files stay restorable, and billed, for 30 days in production and 7 elsewhere? | Yes. Data is then really gone that long after the cleanup |
