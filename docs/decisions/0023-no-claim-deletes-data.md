# 23. No claim deletes data

Status: accepted. Replaces what [decision 15](0015-claims-own-their-data.md) says about deleting data. Since 2 January 2027
Crossplane can't delete a bucket, so an empty one stays too, with [a mark](../platform/unclaimed.md), until the platform removes it.

## Context
Removing a claim deleted its bucket with everything in it. One wrong merge, or one broken plugin on the hub, could destroy a tenant's files for
good.

## Decision
Removing a claim ends the access and deletes an empty bucket. If there are files in it, the deletion fails and the bucket stays, with its safety
settings, until the platform team empties it.

## Not chosen
- **Deleting everything,** as before: no way back.
- **A copy kept for 7 days:** more to build, and to pay for.
- **Never deleting buckets at all:** empty ones pile up, and need a list of their own.

## Consequences
- A full bucket costs money until somebody decides. The alert keeps asking.
- A mistake can be undone, with one command.
- What the hub may do in the cloud no longer has to include deleting files.

Details: [What happens to data](../platform/data-deletion.md)
