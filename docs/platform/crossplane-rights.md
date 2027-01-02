# Spec: what Crossplane may do

Status: **agreed.** On the hub, the [plugins](../../platform/hub/crossplane/rights/plugins.yaml) and [Crossplane itself](../../platform/hub/crossplane/core/rights.yaml) have their own rights. The rest isn't built.

## Goal
Whoever breaks into one part of Crossplane, or gets a bad composition merged, can do what that one kind of claim does, for one tenant in one environment. No more.

## Today
Looked up on the local hub on 30 December 2026:
- **On workload clusters, Crossplane is cluster admin.** `register-cluster.sh` gives it a certificate in the group `kubeadm:cluster-admins`. This is fixed for clusters the hub [registers](clusters.md#registering-a-cluster): there it can only make ConfigMaps and `SecretProviderClass`es, and the teams' namespaces for databases, with Secrets and databases only in those ([rule](../../platform/workload/postgres/databases.yaml)).
- **On the hub, each of its cloud and cluster plugins could read, change and delete every Secret.** This is fixed. It included the keys to all clusters, Argo CD's too, and the one that unlocks OpenBao. So a break-in at the S3 plugin is a break-in everywhere.
- **All kinds of claim share one identity** for each cloud and cluster.

With made-up data on a laptop this is acceptable. On a real hub it isn't.

## Proposal
**Many small identities, each for one purpose and only for the tenants that asked for it. None of them is admin.**

| Where | Identity | What it may do |
| --- | --- | --- |
| **Hub** | One per plugin | Its own kinds, and Secrets in its own namespace. Never those of Argo CD, OpenBao or Cluster API |
| **Workload cluster** | One per kind of claim | Only the kinds it needs, and only in namespaces of tenants with such a claim. The access comes with the claim and goes with it |
| **Cloud** | One role per kind of claim, in each tenant's account and environment | Only the calls that kind of claim needs. No stored keys: the hub's own identity takes on the role for a short time |

### Three roles for each kind of claim

| Role | Whose | What it may do |
| --- | --- | --- |
| **plan** | The platform's | Look, and nothing else. For a preview of a change, and the check for changes made by hand |
| **apply** | The platform's | Create and change. It can't read what is stored, and **can't delete it** |
| **use** | The tenant's service | What its claim asks for, such as `read` or `write`, on its own bucket only |

### One place for all of them
`platform/access/` is the only source. It has a folder for each kind of claim, and for each other part of the platform:
```text
platform/access/
  bucket/
    identity.yaml    what it is for, who uses it, for which tenants, and its Kubernetes rights
    aws.yaml         plan, apply and use, in AWS's own words
    gcp.yaml         the same three, in Google's
  argocd-page/
    identity.yaml    nothing in a cloud, so no other file
```
- **By identity, not by provider,** so one folder answers "what can this do?". No words of our own for rights: AWS and Google differ too much, and a wide right would hide in the translation.
- **Everything is generated from it:** Kubernetes and cloud roles, OpenBao's policies, Argo CD's projects. A check refuses a role that is written anywhere else.
- **The author lists actions. The generator adds the limits:** which account, region and names. An action that can't be limited needs a written reason next to it.
- **No file for a provider means not available there.** The check says so, and nothing falls back to something else.
- **Only the platform team can approve a change there.** The [form](claims.md#the-form) of a kind of claim names its identity, in place of its own list of rights.
- **Roles that come with other people's charts** are recorded as they are. An upgrade that widens one fails the check until somebody approves it.
- **Machines only.** What people may do is kept apart, except for one: an emergency admin for each hub, off by default, that raises an alert and ends after an hour.

### Removing a claim with data in it
**The access ends and the data stays.** None of these three roles can delete it. On the hub that is built: Crossplane has no right to delete a bucket there. In the cloud it comes with the roles. [What nobody claims any more](unclaimed.md) is cleaned up later by a job with a role of its own, `cleanup`.

**One hole to close:** a role that can set expiry rules can delete by setting them to a day. So `apply` can't change those on a bucket that exists. Lowering `retentionDays` then needs the platform team.

### What keeps it that way
- **A composition can't borrow another's identity.** Which one it uses is set by the platform, and a rule on the hub refuses anything else.
- **Nobody can hand out more than they have.** Kubernetes refuses that by itself. In AWS, each role Crossplane makes has to carry a permissions boundary, a ceiling that Crossplane can't change.
- **Making accounts, networks and clusters is separate** from what tenants claim, with an identity of its own.
- **Its calls are in the audit trail,** and a refused one raises an alert: it means a mistake or a break-in.

### What remains
Someone who takes over all of Crossplane, or the hub itself, still has the sum of these rights. So production gets [a hub of its own](../decisions/0022-how-hubs-grow.md).

## To find out first
- **How to take the wide rights on Secrets away.** Done for the plugins: Crossplane's own RBAC manager is off, and the roles are in git. Crossplane itself still has to read every Secret: version 2.5.0 watches them all and doesn't start without.
- **Whether rights per tenant namespace work,** or whether the plugin insists on watching the whole cluster.
- **How many identities are too many:** plugins keep a client for each, and that takes memory.

## Tests
Each has to fail before the change.
- As each plugin, reading Argo CD's and OpenBao's Secrets is refused.
- As the bucket claim on a cluster, making a Deployment, a ClusterRole or anything in another tenant's namespace is refused.
- A composition that names another kind of claim's identity is refused.
- As `apply`, reading or deleting a file, or shortening how long files are kept, is refused.
- Removing a claim with files in it leaves every file.
- Every claim that works today still works, and removing it ends the access.

## Decided
- **Rights follow purpose and tenancy:** an identity per kind of claim, which works only for tenants with a claim. On a cluster one identity serves all of those. In the cloud each tenant's account has its own.
- **All roles are described in one place,** by identity, with a file per provider.
- **Three roles for each kind of claim:** plan and apply are the platform's, use is the tenant's.
- **A claim never deletes data.** A [cleanup job](unclaimed.md) does, later.
- **A role changed by hand in the cloud is put back.** Crossplane does that by itself. The alert is ours to add.
- **All of this comes before the first real cloud,** as a condition.

## In steps
1. The hub: plugins lose the Secrets that aren't theirs. **Built.**
2. `platform/access/`, first for what we have today, with the check that finds roles elsewhere.
3. Workload clusters: an identity per kind of claim, for Bucket and Secret first.
4. AWS: roles and the boundary, together with the layout of the accounts.
