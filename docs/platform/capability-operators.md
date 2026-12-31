# Spec: capabilities that bring an operator

Status: **draft, questions open.** Nothing here is built.

## Goal
An engineer who needs something complex, such as ClickHouse with its operator, gets it into production without going around the platform. What they add can be claimed by others later.

## Today
There is no way. A service is one Deployment, images from outside are refused, and raw Kubernetes objects aren't allowed. A [capability](capabilities.md) can make cloud resources, but its form can't describe an operator, or
machines of its own.

## Proposal
**The team adds it as a capability.** Three parts, in three places:

| Where | What |
| --- | --- |
| **Hub** | Crossplane takes the claim and makes the database's object. No operator and no data here: the hub controls every cluster, and a heavy query shouldn't be able to hold it up |
| **The cluster where the service runs** | The operator, installed by the platform from git. Tenants can't reach its objects, only their claim |
| **A node group of its own, on that cluster** | The database itself, close to its service, and out of the way of others |

### What the form gets
| Field | What it says |
| --- | --- |
| `operator` | Its chart and version, pinned, and the exact rights it needs. Its images are copied to our registry, scanned and signed |
| `nodes` | The size of the machines, and the most there may be |
| `upgrades` | Which Kubernetes versions the operator supports. A cluster doesn't go to a version it doesn't support, and its owners hear about it early |

The answers on isolation, recovery and removal stay as they are, and matter more here: the cloud no longer does the backups.

### Who may use it
| Stage | In production | Who is called when it breaks |
| --- | --- | --- |
| **Experimental** | Only the team that added it, at its own risk | That team |
| **Stable** | Everybody. All its checks are proven | That team, and the platform team for the cluster below |

This is the quick way in: a team doesn't wait until it is perfect, and nobody else carries the risk. If the owners leave, it takes no new claims until it has new ones.

### What a person reviews
Machines check the rest, but **an operator's rights are always read by the platform team.** An operator usually sees the whole cluster, so its rights are what a break-in would get. Refused are:
- reading every Secret, or making roles, unless it can be held to the namespaces it serves
- running as root or on the node itself

### The last resort: a cluster for one team
For what can't be shared safely, or what only one team will ever want. The hub makes it like any other, in that team's account. Inside it the team may install what it likes. It can't switch off sign-in, the audit trail, the network rules
at its edge, image scanning or Kubernetes upgrades. Backups and being on call are the team's. The platform team approves it because of the cost, and looks again after six months.

## Not chosen
- **Raw Kubernetes files in a shared cluster:** quick once, and then every upgrade has to know about all of them.
- **On the hub, on machines of its own:** separate machines don't separate the network, the control plane or the rights.

A database outside, such as ClickHouse Cloud, needs nothing new: a [secret](secrets.md), and its address on the list of what the service may reach.

## Needed first
[What Crossplane may do](crossplane-rights.md) and the checks that need a cluster ([capabilities](capabilities.md)).

## Tests
- Two tenants claim it. Neither can reach the other's data, over the network or through the operator.
- The database is lost, and comes back from its backup with the same data.
- It is claimed until its machines are full. Other services on the cluster notice nothing.
- Another team claims an experimental one in production, and is refused.
- The operator is removed by mistake. The databases keep running, and no data is lost.

## Questions
1. **Experimental in production, for its own team only?** Suggested: yes.
2. **Only the platform team approves an operator's rights?** Suggested: yes.
3. **A cluster for one team as the only other way?** Suggested: yes, with the look after six months.
4. **Which comes first?** Suggested: Postgres on self-hosted clusters, which is planned and needs the same. Then ClickHouse as the test that somebody else can do it.
