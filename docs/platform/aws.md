# Spec: Stonekey on AWS

Status: **draft.** Nothing here is built, and nothing was tried in an AWS account. Facts were looked up on 1 January 2027. What could not be confirmed says so.

## Goal
Stonekey runs in new accounts of an organisation that already uses AWS. It reuses the network, guardrails, sign-in and log archive. Nothing of the platform is reachable from the internet, and one tenant can't reach what another tenant claimed.

## In short
- **Accounts:** one for the hub. For each environment, one for clusters and one for what tenants claim.
- **Tenants share the claims account of an environment.** Four limits keep them apart: the account, a role per purpose, a tag that AWS compares, and a policy that names the exact resource.
- **The limits are laid down by the organisation from a template we generate.** The hub can't widen them.
- **Clusters are EKS, the hub too,** made by Cluster API, with a private control plane from the create call. Cilium replaces Amazon's network plugin.
- **The network is given to us:** a VPC (a private network) with subnets and routes. We make none.
- **Tenants' addresses are private.** A public one is a choice, and goes through an edge outside our networks.
- **Removing a claim** takes the permission away at once. A job with its own role cleans up later.

## What it expects, and what it makes

| | The organisation hands over | Stonekey makes | How |
| --- | --- | --- | --- |
| **Accounts** | Three to start: `hub`, `clusters-development`, `claims-development`. Two more for each further environment | Nothing. It never creates or closes an account | IDs in the inventory |
| **Guardrails** | Its own policies, plus [ours](#organisation-policies) attached to these accounts | The text of ours | Files we generate |
| **Roles** | Runs our template once in each account, and again when it changes | The template, from `platform/access/` | CloudFormation, which needs no extra program. The same JSON can go into Terraform or OpenTofu |
| **Network** | For the hub, and for each environment and region: a VPC with a range nobody else uses, private subnets in three zones, a second range for pods, routes, the way out, an S3 gateway endpoint | Security groups, internal load balancers | VPC and subnet IDs. Own VPCs, or subnets [shared from a network account](https://docs.aws.amazon.com/eks/latest/userguide/network-reqs.html) |
| **Between networks** | A transit gateway (AWS's central router) or anything else that allows the [four connections](#network) below | A check that tries them, and tries what must fail | Command output |
| **DNS** | A zone delegated to the hub account | Records in it | Zone ID |
| **Backups** | A bucket in an account that isn't the hub's, in another region | Backups, which it can add and can't delete | Bucket name |
| **People and logs** | Sign-in to AWS, an emergency role, and CloudTrail (AWS's record of API calls) in its log archive | Nothing. Stonekey's roles are for machines | Exists |
| **The public edge** | Only for public services: its own, or an account for CloudFront | A private load balancer to connect to | Load balancer name |

**A check reads all of this first,** and lists what is missing. Without the organisation policies it refuses production.

## Accounts

| Account | Holds | Who can act in it |
| --- | --- | --- |
| `hub` | The hub cluster, telemetry buckets, the key that unlocks OpenBao, copies of images | Hub programs. No tenant |
| `clusters-<environment>` | Workload clusters and their load balancers | Cluster API's role, and each cluster's own programs |
| `claims-<environment>` | Buckets, later databases and queues, and the roles tenants' services use | One role for each purpose, and the services |

- **Claims are apart from clusters** because a cluster's admin, a node or Cluster API's role then has no right on stored data. Limits are apart too, and the claims account can refuse every service that no claim uses.
- **One account covers all regions of its environment.** Roles are global, buckets are regional.
- **An environment can have more than one claims account.** The inventory lists them, and each tenant's file records which one it uses. That is the way out at a [limit](#limits-and-cost), and for a tenant that must be alone.
- **A bucket [can't move to another account](https://docs.aws.amazon.com/AmazonS3/latest/userguide/BucketRestrictions.html).** Its account is recorded when it is made, and never worked out again.

### Organisation policies
Service control policies (SCPs) limit who acts in an account. Resource control policies (RCPs) limit who can reach what is in it, including strangers. They [cover S3, STS, KMS, SQS and Secrets Manager](https://docs.aws.amazon.com/organizations/latest/userguide/orgs_manage_policies_rcps.html), but not IAM, RDS or EKS. Ours say:

| Where | Rule |
| --- | --- |
| All | No change to our roles, boundaries and policies except by the organisation's deployment role. No access keys or IAM users |
| `hub`, `clusters-*` | No cluster with a public control plane, with the [condition AWS added in April 2026](https://aws.amazon.com/about-aws/whats-new/2026/04/amazon-eks-iam-condition-keys/) |
| `claims-*` | Only the services claims use. No bucket policies. No bucket outside the account's [own namespace](https://docs.aws.amazon.com/AmazonS3/latest/userguide/gpbucketnamespaces.html). Public access stays blocked |
| `claims-*` (RCP) | Only identities of the organisation can use a bucket or take on a role |

They have to stay small: [10,240 characters for an SCP, 5,120 for an RCP](https://docs.aws.amazon.com/organizations/latest/userguide/orgs_reference_limits.html).

## Network
```mermaid
flowchart LR
  edge["Public edge, optional"] -. "public services only" .-> c
  h["<b>hub</b><br/>Hub cluster"] <--> tgw["Central router,<br/>given"] <--> c["<b>clusters-development</b><br/>Workload clusters"]
  h --> out["Way out, given"]
  c --> out
  c -- "S3 endpoint" --> s["<b>claims-development</b><br/>Buckets"]
```

| From | To | Port | For |
| --- | --- | --- | --- |
| Hub | The control planes' subnets | 443 | Argo CD, Crossplane, Cluster API |
| Workload clusters | The hub's internal load balancer | 443 | OpenBao, telemetry |
| The organisation's private network | The hub's internal load balancer | 443 | People |
| Both | The way out | 443 | AWS's own addresses, registries, git |

**Everything else fails, and a check proves it:** one environment to another, and anything from a cluster to the hub's control plane.

- **VPCs:** one for the hub, one for each environment and region. Clusters of one environment and region share it, so an old and a new cluster can run side by side.
- **Addresses:** a small range that is routed, for nodes and load balancers, and a second one for pods, such as `100.64.0.0/16`, that never leaves the VPC. Pods leave it with their node's address.
- **S3** is reached through a [gateway endpoint](https://docs.aws.amazon.com/vpc/latest/privatelink/vpc-endpoints-s3.html), which is free and works only inside its own VPC. Its policy allows our accounts' buckets and nothing else, so a service can't copy data to a stranger's bucket.
- **Other AWS services** go through the way out. Private endpoints for each are possible, and [cost more](#limits-and-cost). With no way out at all, EKS [needs a list of them](https://docs.aws.amazon.com/eks/latest/userguide/private-clusters.html), and that isn't the first version.
- **IPv6:** ask for subnets with both kinds of address from day one. Load balancers can use IPv6 at once. Pods can't yet: EKS has [no pods with both kinds](https://docs.aws.amazon.com/eks/latest/userguide/cni-ipv6.html), and Cilium's IPv6 for AWS is [beta](https://docs.cilium.io/en/v1.20/network/concepts/ipam/eni/). A transit gateway [doesn't attach to IPv6-only subnets](https://docs.aws.amazon.com/vpc/latest/tgw/tgw-vpc-attachments.html).

### Control planes
EKS gives a new cluster a [public control plane unless told otherwise](https://docs.aws.amazon.com/eks/latest/userguide/cluster-endpoint.html). Cluster API passes `public: false, private: true` in the [create call](https://github.com/kubernetes-sigs/cluster-api-provider-aws/blob/v2.13.1/pkg/cloud/services/eks/cluster.go), so it is never public. Three layers hold that: the render refuses a cluster without it, the organisation policy refuses the call, and a check from outside gets no answer. The private name resolves everywhere, to private addresses, so the hub needs a route and no DNS of its own for it.

### Tenants' web addresses
**Private is the default.** The gateway gets an internal load balancer, reachable from the organisation's network. **Public is one line in the service's file,** and the platform team approves it. It never means a public load balancer in our accounts. Two ways:
1. **The organisation's own edge** forwards to the internal load balancer. Nothing of ours changes.
2. **CloudFront with a [VPC origin](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/private-content-vpc-origins.html),** AWS's edge with a private connection to the load balancer, which [works across accounts](https://aws.amazon.com/about-aws/whats-new/2025/11/amazon-cloudfront-cross-account-vpc-origins/). It needs an internet gateway attached to the VPC, though nothing is routed through it. AWS's switch that blocks public access to VPCs [stops it too](https://docs.aws.amazon.com/vpc/latest/userguide/security-vpc-bpa-basics.html), so it needs an exception. Some organisations will refuse both.

### DNS
Tenants' names and the hub's tools are in the delegated zone. external-dns on each cluster writes its records with a role that may only change [names of that cluster's region](https://docs.aws.amazon.com/Route53/latest/DeveloperGuide/specifying-rrset-conditions.html). A name for all regions is changed only by the hub. Its health checks move traffic without the hub.

### The first hub, from a laptop
[Decision 21](../decisions/0021-a-real-hub-manages-itself.md) stays: a throwaway cluster makes the hub and hands itself over.
- **With a private way in** (VPN or Direct Connect), the laptop runs the throwaway cluster and reaches the control plane over it.
- **Without one,** a temporary machine in the hub's private subnets runs it. A person opens a shell there with Session Manager, AWS's remote shell, which opens no port. The machine is deleted afterwards.
- **On that machine, a shell only.** Forwarding a port to another host is refused: until agent 3.3.4851.0 it [let a person take the machine's own role](https://aws.amazon.com/security/security-bulletins/2026-107-aws/), and [such sessions aren't logged](https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-logging.html).
- **The same template is the emergency way in** ([A11](hardening.md#public-networking)). Starting it needs the organisation's emergency role and raises an alert.

## Clusters
**EKS for every cluster, the hub too.**

| | EKS | Plain machines with kubeadm |
| --- | --- | --- |
| **Control plane** | AWS runs, repairs and backs it up | Three machines each, and we do |
| **Roles for pods** | Pod Identity, built in | Pod Identity [doesn't exist there](https://docs.aws.amazon.com/eks/latest/userguide/pod-identities.html). We would publish signing keys ourselves |
| **Each, a month** | [$73](https://aws.amazon.com/eks/pricing/) | About $284, for three m7i.large and a load balancer |
| **Against it** | Versions expire on AWS's dates. The audit log [goes to CloudWatch only](https://docs.aws.amazon.com/eks/latest/userguide/control-plane-logs.html), on best effort, and we can't choose what it records | We build machine images and repair etcd |

The strongest point for plain machines is that they are the same on every provider. Cluster API already hides most of that difference, and the hub is the cluster we can least afford to repair by hand. This changes one part of decision 21: the hub no longer runs on plain machines.

- **Made by** Cluster API's AWS provider [v2.13.1](https://github.com/kubernetes-sigs/cluster-api-provider-aws/releases), whose EKS support is stable. It takes on a role in the clusters account, and can make no roles itself. The VPC is given by ID, and [left alone](https://cluster-api-aws.sigs.k8s.io/topics/bring-your-own-aws-infrastructure).
- **Nodes** are ordinary Cluster API machines with Amazon Linux 2023, in three zones. Only the machine template differs from other providers. Node groups managed by AWS are [still experimental in the provider](https://cluster-api-aws.sigs.k8s.io/topics/machinepools).
- **A pod can't read its node's role:** the metadata service answers only one network hop away, which is the provider's default, and Cilium blocks the address.
- **Cilium replaces Amazon's plugin** in the mode where pods get VPC addresses. The control plane has to reach webhooks such as Kyverno's. With Cilium's own overlay it [can't, unless they run on the host's network](https://docs.cilium.io/en/v1.20/installation/k8s-install-helm/). Cluster API's provider always creates the cluster with Amazon's plugin and then [deletes it](https://cluster-api-aws.sigs.k8s.io/topics/eks/pod-networking), so nodes stay closed to pods until Cilium runs. kube-proxy stays, as on the local clusters.
- **Cilium on the hub as well,** put there by the bootstrap before Argo CD. A hub that is built anew has nothing to migrate.
- **Amazon doesn't support Cilium.** It [supports only its own plugin](https://docs.aws.amazon.com/eks/latest/userguide/alternate-cni-plugins.html). A network fault is ours.

### Upgrades
- EKS takes a minor version and chooses the patch. Each has [14 months, then 12 more that are paid](https://docs.aws.amazon.com/eks/latest/userguide/kubernetes-versions.html). Ours, 1.35, leaves the first period on **27 March 2027**, so start on 1.36, which has until 2 August 2027.
- Control plane first, then new nodes, in the order of [upgrades.md](upgrades.md). AWS can [take a minor version back within 7 days](https://docs.aws.amazon.com/eks/latest/userguide/rollback-cluster.html).
- Keep the paid period allowed, with an alert 60 days before. A late upgrade then costs $0.50 an hour, and isn't forced on us.
- **A date to watch:** Cluster API drops the old interface between its parts in [version 1.16, April 2027](https://github.com/kubernetes-sigs/cluster-api/blob/main/docs/book/src/reference/versions.md). The AWS provider [still uses it](https://github.com/kubernetes-sigs/cluster-api-provider-aws/issues/5448), and its move has no date. So the hub stays on 1.15 until then.

### What can't be changed later
A cluster's VPC, region, name and address family, and its network plugin without new nodes. A bucket's name, account and region. Letting us route the control plane's own traffic is [a one-way switch](https://docs.aws.amazon.com/eks/latest/userguide/control-plane-egress.html), and stays off.

## Isolation of what tenants claim

| | One account for all | **One for each environment** | One for each tenant and environment | A pool of accounts |
| --- | --- | --- | --- | --- |
| **A wrong policy on a service** | Reaches everything, production too | The tag still stops it | The account stops it | As the accounts in it |
| **Breaking into the bucket plugin** | All tenants, all environments | All tenants of one environment | **The same:** one plugin holds the role in every account | The same |
| **Limits** | One set for all | One set for each environment | One for each tenant, so nobody uses up another's | In between |
| **First limit** | 10,000 roles | 10,000 roles in each environment | [10 accounts by default, 5 created at once](https://docs.aws.amazon.com/organizations/latest/userguide/orgs_reference_limits.html) | The size of the pool |
| **A new tenant needs** | A pull request | A pull request | Two or more accounts from the organisation | An account when it is full |
| **Accounts for 100 tenants, 3 environments** | 1 | 3 | 300 | Say 30 |
| **Fixed cost** | None | None | None for buckets. For databases, a network in each | Little |

**Recommended: one claims account for each environment, shared by its tenants.** A tenant gets its own only when a contract or regulator asks for it.

**The case against it.** An account is the one limit in AWS that needs no policy to be right. Here tenants are kept apart by policies we write, and the tag and the name both come from our own render. One bug there can get both wrong, and a break-in at the role plugin can set both. Either opens every tenant of that environment. With an account each, a wrong policy opens one tenant.

**Why it is still the choice:**
- An account for each tenant doesn't stop the worst case, a break-in at Crossplane. Production is a separate account either way.
- A wrong policy alone isn't enough: the boundary compares the tag too. A rule on the hub, apart from the render, compares the tag with the namespace.
- Each account needs the template, the policies and a check. At 300 that is a product of its own, and Stonekey would have to run the organisation's account factory.
- It can be undone one tenant at a time, for new resources. The reverse is as hard.

### The four limits

| | Limit | Set by | Stops |
| --- | --- | --- | --- |
| **1** | **The account,** with the organisation policies | The organisation | Another environment, and strangers |
| **2** | **A role for each purpose,** which trusts one plugin on the hub | The template | The bucket plugin making roles, the role plugin touching buckets |
| **3** | **A tag.** Each service's role carries `stonekey-tenant`, and so does each bucket. AWS compares them | The boundary, from the template | A service's policy that is too wide |
| **4** | **The exact name** in the service's own policy | Crossplane | One service reaching another's bucket in the same tenant |

Limit 3 needs [access by tags](https://docs.aws.amazon.com/AmazonS3/latest/userguide/buckets-tagging-enable-abac.html) turned on for each bucket. It is off by default. Until it is on, the tag can't match, and the service has no access: it fails closed.

**The boundary** is a ceiling on a role that the role's own policy [can't exceed](https://docs.aws.amazon.com/IAM/latest/UserGuide/access_policies_boundaries.html). Ours allows reading and writing objects only when the tags match, and only through the S3 endpoint of that environment's VPCs. So a stolen credential is useless outside them.

### How well a create call can be limited
A new resource has no tags yet, so AWS can only look at the request.

| | What AWS can enforce | What it can't |
| --- | --- | --- |
| **Bucket** | The account's own namespace, a [tenant tag in the request](https://docs.aws.amazon.com/AmazonS3/latest/userguide/buckets-tagging.html) | That it is the **right** tenant |
| **Role** | Its path, a tag, and that it carries our boundary | Whom the role trusts. The organisation policy and the boundary's network rule cover that |
| **Expiry rule on a bucket** | Nothing about its content, and a rule of one day deletes everything | So a bucket gets a `sealed` tag last, and `apply` then loses the right to change expiry, tags and versions |

The right tenant is checked by us: the render sets it from the repository, and a rule on the hub compares it with the namespace. **Not confirmed:** that the `sealed` tag works for every one of those calls. AWS documents tag conditions for the bucket in general. The first test in an account settles it, and until then a person approves changes to expiry.

### Pooled or one each
- **Buckets and queues: one for each claim.** They are quick to make and cost nothing when empty. Expiry and versions are set for a whole bucket.
- **Databases: pooled outside production.** One PostgreSQL server for each environment and region, with a database and a user for each claim. Servers cost money while idle, and an account starts with [40 in a region](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/CHAP_Limits.html). In production, one server for each tenant that claims one.

## Identity: from a claim to a permission
**Pod Identity** gives a pod a short-lived AWS role, by its namespace and service account. An agent on each node hands it out. There are no keys.

**A claim, on the hub:**
1. A tenant's pull request adds a bucket. The render writes a file with the tenant, environment and claims account. No tenant writes any of these.
2. The bucket plugin's pod gets its own role in the `hub` account. That role can only take on other roles, from a list.
3. It takes on `stonekey-bucket-apply` in `claims-development`, which trusts only that role. This is chosen by a provider config for each purpose and account. A rule on the hub refuses a composition that names another.
4. It makes the bucket in the account's namespace, with the tenant tag, turns on access by tags, and seals it.
5. The role plugin takes on `stonekey-role-apply`, and makes the service's role with the boundary, the tenant tag and a policy for that bucket. It has no right on any bucket.

**A tenant's pod:**
1. The pod runs in the `clusters` account, its role is in `claims`. Pod Identity [takes both steps itself](https://docs.aws.amazon.com/eks/latest/userguide/pod-id-assign-target-role.html): first one that can only take on services' roles, then the service's.
2. The service's role trusts only that first role, and only with the right cluster account, namespace and service account, which AWS fills in.
3. S3 checks the organisation policy, the boundary with its tag and network, and the service's policy.

**The hub, on a cluster:** Argo CD and Crossplane each sign in to the control plane with their own AWS role, which EKS maps to a [limited Kubernetes group](https://docs.aws.amazon.com/eks/latest/userguide/access-entries.html). [Argo CD](https://argo-cd.readthedocs.io/en/stable/operator-manual/declarative-setup/#eks) and [Crossplane's Kubernetes plugin](https://github.com/crossplane-contrib/provider-kubernetes/tree/v1.4.1/examples/namespaced/provider) both support it, and no cluster login is stored. Cluster API's role stays admin of the clusters it makes.

**A cluster, at OpenBao:** with its own signed tokens, which OpenBao checks against the cluster's public keys. EKS [changes those keys every 7 days](https://docs.aws.amazon.com/eks/latest/userguide/irsa-fetch-keys.html), so OpenBao has to fetch them from the address EKS publishes.

## Life of a resource

| Step | Bucket | Secret | Database, later | Who |
| --- | --- | --- | --- | --- |
| **Claim** | Bucket, tags, safety settings, seal | A path in OpenBao, as today | A database and its user, or a server | `apply`, after a merge |
| **Use** | By name and tag | Read into memory | A [sign-in of 15 minutes](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/UsingWithRDS.IAMDBAuth.html) from the service's role. No password | `use` |
| **Detach** | The bucket leaves the service's policy | The right to read goes | The right to sign in goes, and open connections are closed | `apply` |
| **Mark** | Tag `stonekey-unclaimed` with the date, and the same in git | Nothing | As a bucket | `apply` |
| **Clean up** | Files expire, a later run removes the empty bucket | Only when its owner asks | A last backup, then the database. The shared server stays | `cleanup` |
| **Come back** | The mark goes, the policy returns. Same bucket, same files | Same value | Same database | `apply` |

- **Detaching changes the policy, and that is what makes it quick.** Taking away only the link between pod and role isn't enough: a pod keeps a credential for [up to 59 minutes](https://docs.aws.amazon.com/eks/latest/userguide/pod-id-assign-target-role.html). A policy is checked at each call. IAM changes take some seconds to spread, and AWS gives no upper limit.
- **`cleanup` can only expire, and only remove an empty bucket, with the mark on it.** AWS enforces the mark. The job checks the waiting time and the approval ([unclaimed.md](unclaimed.md)).
- **A bucket's name can't be taken by a stranger,** before or after, as it ends with our account number.

## Hub services

| | On AWS |
| --- | --- |
| **OpenBao, unlocking** | [AWS's key service](https://openbao.org/docs/configuration/seal/awskms/). OpenBao's own role may use the key. Nobody may delete it, by organisation policy |
| **OpenBao, backup** | Every hour to the organisation's backup account, in another region. The hub can add and not read or delete |
| **OpenBao, second cloud** | **Open.** A backup locked by an AWS key [can't be opened without AWS](https://docs.aws.amazon.com/kms/latest/developerguide/importing-keys-conceptual.html). That copy has to be encrypted again, for a key its owner keeps offline |
| **Telemetry** | Buckets in the `hub` account, one for each store, with its own role. Today it is on the pod's disk |
| **Images** | [Our signed copies](image-trust.md) in the hub account's registry, which nodes may read. Copied to the second region |
| **Certificates** | cert-manager on each cluster, proving ownership through DNS. Public authorities list every name they sign, so private services need either a wildcard for each namespace or the organisation's own authority |
| **Kubernetes secrets** | [Encrypted by EKS](https://docs.aws.amazon.com/eks/latest/userguide/envelope-encryption.html) without doing anything |

## Failure and recovery

| What fails | What still works | The way back |
| --- | --- | --- |
| **A zone** | Everything: nodes, load balancers and control planes are in three | Cluster API replaces the nodes |
| **The hub** | Services, their roles and their buckets. Nothing they use asks the hub | The first-hub steps, then backups. Roles stay, as they live in the template |
| **A workload cluster** | Other regions | A new one beside it. The service's role already trusts any cluster of that account |
| **A region** | Services that run in two | The edge or Route 53 moves traffic. A hub in another region needs its **network handed over beforehand** |
| **The transit gateway** | Services and their buckets. Secrets already in memory | The organisation's. Deploys wait |

The goal of a hub within one hour is **not confirmed** on AWS. The first drill measures it.

## What changes in the platform

| What | Today | Becomes | For |
| --- | --- | --- | --- |
| **Accounts and networks** | `platform/inventory/clusters.yaml` has only Google's `project`, on a cluster's row | Each environment lists its accounts or projects, networks and claims accounts | Any provider |
| **A check of what is handed over** | None | One command that reads it, and tries the connections | Any provider |
| **Where roles come from** | `platform/access/` doesn't exist. Roles are in `cli/internal/render/templates/cloud-role.yaml.tmpl` and `claims/bucket/composition.yaml` | `platform/access/`, and a generated file the organisation applies | Any provider |
| **Crossplane's way into a cloud** | `ClusterProviderConfig default`, written into `composition-s3.yaml` and `cloud-role.yaml.tmpl` | One for each purpose and account, chosen by the platform | Any provider |
| **A claim's account** | Not recorded. `storedBuckets()` in `cli/internal/render/claims.go` writes one file for each bucket | In that file, with the tenant and the mark | Any provider |
| **Cleaning up** | Nothing. Removing a claim tries to delete | Detach, mark, and the job | Any provider |
| **Limits for claims** | `platform/inventory/quotas.yaml` has CPU, memory and pods | Also buckets and other claims | Any provider |
| **Publishing to a real hub** | `cli/internal/publish/publish.go` refuses any hub that isn't `kind`. `clusters.go` makes local clusters only | Real hubs, and a cluster class for each provider | Any provider |
| **Adding a cluster** | `local/scripts/register-cluster.sh`: admin certificates, local only | The hub's own cloud identity, and limited groups | Any provider |
| **OpenBao trusts a cluster** | By a fixed public key, in the same script | By the address where the cluster publishes its keys | Any provider |
| **Kubernetes version** | `platform/inventory/platform.yaml` has an exact patch | A minor version for managed clusters | Any provider |
| **Cilium** | `platform/hub/addons/cilium.yaml`: one setting for all, workload clusters only | Settings for each provider, and on the hub | Any provider |
| **Missing add-ons** | No external-dns, load balancer controller, disk driver, or cert-manager on clusters | Chosen by provider | Any provider |
| **The gateway** | `platform/workload/gateway/gateway.yaml`: HTTP on a node's port | HTTPS behind an internal load balancer | Any provider |
| **Names for all regions** | `dnsendpoint.yaml` in `charts/workload/` writes them from each cluster. Route 53 then doesn't fail over to the next region | The hub writes them, with health checks, so one cluster can't take another region's traffic | Any provider |
| **Public or private** | Every exposed service is treated alike | Private, and `public` is approved | Any provider |
| **Storage of the hub** | OpenBao and telemetry on one pod's disk | The cloud's key service and buckets | Any provider |
| **Cluster API** | `platform/cluster-api/providers.yaml` has no cloud provider | The AWS provider, and core held at 1.15 | Only AWS |
| **A service's role** | `cloudRole()` in `cli/internal/render/tenancy.go`: one for each cluster, trusts Pod Identity without conditions, no boundary or tags | One for each environment in the claims account, with conditions, boundary, path and tag | Only AWS |
| **Bucket names** | `BucketID()`: up to 63 characters, in the namespace all AWS customers share | The account's namespace, which leaves 34 characters in Frankfurt | Only AWS |
| **Bucket settings** | No access by tags. Its activation policy in `packages.yaml` leaves the kind out | On, and sealed | Only AWS |
| **Pods reaching their role** | `cli/internal/render/network.go` opens S3, and not the agent at `169.254.170.23`. By reading, **a pod can't get its role** | Port 80 on the node itself opened for services with a role. Cilium [sees the agent as the host](https://github.com/cilium/cilium/issues/34387) | Only AWS |
| **Decision 21** | The hub runs on plain machines | On EKS here | Only AWS |
| **[Rights spec](crossplane-rights.md)** | A role in each tenant's account | A role in each environment's claims account, with tenants told apart by tag | Any provider that shares an account |

## Limits and cost
Assumed: a tenant has 10 services and 10 buckets in an environment, all services on one cluster. A bucket is about 7 objects in Crossplane, a service 2.

| In one environment | 10 tenants | 100 | 1,000 |
| --- | --- | --- | --- |
| **Roles** | 100 | 1,000, the [default limit](https://docs.aws.amazon.com/IAM/latest/UserGuide/reference_iam-quotas.html) | 10,000, the highest. **A second claims account before that** |
| **Buckets** | 100 | 1,000 | 10,000, the [default limit](https://docs.aws.amazon.com/AmazonS3/latest/userguide/BucketRestrictions.html), can be raised |
| **Pod Identity links on a cluster** | 100 | 1,000 | 10,000. The limit is [5,000](https://docs.aws.amazon.com/eks/latest/userguide/pod-identities.html), so a second cluster |
| **Objects in Crossplane** | 900 | 9,000 | 90,000. **Not tested** |

- **Pod Identity links run out first,** at about 500 tenants, then roles at 1,000. A second cluster or claims account is a line in the inventory.
- **Role sessions:** Crossplane's AWS provider [doesn't keep Pod Identity sessions](https://github.com/crossplane-contrib/provider-upjet-aws/blob/v2.10.0/internal/clients/creds_cache.go) between checks, so each check of an object asks for a new one. 90,000 objects every 10 minutes is 150 a second, of [600 allowed](https://docs.aws.amazon.com/IAM/latest/UserGuide/reference_iam-quotas.html) for an account and region. With the one minute used locally it would be 1,500.
- **Provider configs** are one for each purpose and account, so a handful. Memory of a plugin is 100 to 400 MB by a comment in `packages.yaml`. No published figure was found.

**The smallest setup:** a hub and one development cluster in Frankfurt. Prices from AWS's public lists for [EKS](https://pricing.us-east-1.amazonaws.com/offers/v1.0/aws/AmazonEKS/current/eu-central-1/index.json), [machines and disks](https://pricing.us-east-1.amazonaws.com/offers/v1.0/aws/AmazonEC2/current/eu-central-1/index.json), [networks](https://pricing.us-east-1.amazonaws.com/offers/v1.0/aws/AmazonVPC/current/eu-central-1/index.json) and [load balancers](https://pricing.us-east-1.amazonaws.com/offers/v1.0/aws/AWSELB/current/eu-central-1/index.json), for 730 hours, without tax or discounts. The machine sizes are a guess.

**About $1,110 a month:** two control planes $146, three m7i.xlarge for the hub $529, three m7i.large for the cluster $264, 450 GB of disk $43, two internal load balancers $39, two connections to a transit gateway $88.

- **Comes on top:** $0.02 for each GB through the transit gateway. Without a central way out, $38 a month for each NAT gateway and $0.052 for each GB.
- **Private endpoints:** $26 a month for one AWS service in three zones. Ten services in one VPC are $263, so share them or use the way out.
- **Not known:** traffic, requests, logs (CloudWatch takes $0.50 to $0.63 for each GB, and which of the two applies to the control plane's log isn't confirmed), CloudFront, and the size of a hub with real telemetry.

## Not chosen

| | Why not |
| --- | --- |
| **An account and a network for each tenant** | See [the comparison](#isolation-of-what-tenants-claim). It stays possible for one tenant |
| **One role for all services, told apart by tags only** | Far fewer roles, but one layer where there should be two. The way out if 10,000 roles get in the way |
| **A provider config for each tenant,** with the tenant in the session | AWS would then refuse a wrong tag on a create call. It catches our mistakes, and no break-in, since the plugin picks the session. Can be added later |
| **A key for each tenant** | $1 a month each, and the same plugin would write its rules. For a tenant that has to hold its own key |
| **Access points or bucket policies for each tenant** | A third place for rules, and within one account the role's policy and boundary do the same |
| **IRSA,** the older way to give pods a role | Each account has to trust each cluster, and a rebuilt hub would need new trust in all of them |
| **Cilium on top of Amazon's plugin, or EKS Auto Mode** | Two network plugins to debug. Auto Mode allows no other plugin |
| **Amazon's hosted Argo CD and its resource controllers** | Another Argo CD than on other providers, and [billed for each application and resource](https://aws.amazon.com/eks/pricing/) |

## Tests
Each has to fail before the change. **Without an account:**
- A cluster with a public control plane, or one that doesn't say, isn't rendered.
- A claim that names an account or another tenant is refused. So is a composition that names another purpose's provider config.
- Removing a claim leaves the bucket's file, with a mark, and takes it out of the service's policy. A render that drops every claim makes the job stop.
- The generated template has a boundary on every `use` role, and no role that can change it.

**In an account:**
- **As a service** with a policy for every bucket: another tenant's bucket is refused. So is its own from outside the VPC.
- **As the bucket plugin:** reading an object, making a role, shortening expiry, changing a tenant tag and using the shared namespace are refused.
- **As the role plugin:** a role without the boundary is refused. One that trusts a stranger's account can't be used by it.
- **As `cleanup`:** a bucket in use is refused, whatever the list says.
- **As an admin of a cluster:** nothing in the claims account answers, and making a public control plane is refused.
- **From the internet:** no control plane, load balancer or hub page answers. From development, production doesn't either.
- **Detach while a pod runs:** it loses access without a restart, and the time is measured.
- **Delete the hub:** every service still reads its bucket. The hub comes back, and nobody had to change a role.

## In steps
**Without an account:**
1. `platform/access/` for buckets, with the generator and the check.
2. Accounts and networks in the inventory. Provider configs for each purpose and account.
3. Names in the account's namespace, the tenant tag, access by tags. Then detach and mark. Both on the emulator.
4. A service's role for each environment, with conditions and boundary. Open the agent's address for it.
5. OpenBao trusts clusters by address.
6. EKS clusters as files, and the refusal of a public one.
7. The template and organisation policies, generated.

**With three accounts:**

8. The check of what is handed over.
9. The first hub and the emergency way in, then the first workload cluster with Cilium.
10. The bucket claim, with every attacker's test above. **No tenant before these pass.**
11. The gateway with HTTPS, and private names.
12. The cleanup job, first as a list.
13. Recovery: delete the hub, time it. Then a second region.

## Questions for the owner

| | Question | Recommendation |
| --- | --- | --- |
| **1** | May tenants of one environment share a claims account, kept apart by role, tag and name? | Yes. An own account only where a contract asks for it |
| **2** | Does "private networking only" cover tenants' web addresses? | Private by default. Public on request, through an edge outside our networks |
| **3** | EKS for the hub too, which changes decision 21 on AWS? | Yes |
| **4** | Must an organisation attach our policies and apply our role template itself? | Yes, and production refuses to start without them. Otherwise the hub could widen its own limits |
| **5** | Where the organisation has no private way in: is a temporary machine reached with Session Manager fine for the first hub? | Yes, with a shell only, and deleted afterwards |
| **6** | Shared database servers outside production, and one for each tenant in production? | Yes. Settle it in the Postgres spec |
