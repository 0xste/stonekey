# 11. Crossplane creates clusters, and git deletes them

Status: the tool is replaced by [decision 19](0019-cluster-api-makes-clusters.md). The rest stands.

## Context
Real clusters should join from a file in git, on more than one cloud.

## Decision
Crossplane on the hub creates them. Removing the file deletes the cluster. In production, the cloud's deletion protection has to be turned
off first, in a change of its own.

## Not chosen
- **Terraform:** a second tool with its own state, next to one that already runs.
- **Cluster API:** its GKE support is experimental. It may still come, for bare metal.
- **A separate approval for deleting:** the review of the change is the approval.

## Consequences
- The hub can create and delete clusters, so who can write to its files matters more.
- A cluster owns no data. [Buckets stand on their own](0015-claims-own-their-data.md).
- Bare metal isn't covered.
- Built only as a design so far.

Details: [GitOps bridge](../platform/gitops-bridge.md)
