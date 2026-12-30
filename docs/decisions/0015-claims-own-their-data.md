# 15. A claim owns its data, a cluster doesn't

Status: accepted, but [no claim deletes data any more](0023-no-claim-deletes-data.md).

## Context
Services move between clusters, and tenants stop needing things.

## Decision
Removing a claim deletes its data, in production too. Moving a service doesn't: a bucket is an object of its own with a fixed ID, and a claim
only points at it.

## Not chosen
- **Keeping data after its claim is gone:** nobody owns it, and it costs money forever.
- **A list of buckets to keep or adopt:** a second truth next to the claims.
- **Copying data when something moves:** slow, and it can lose writes.

## Consequences
- A mistaken removal loses the data. The review of that change is the only guard, until more are needed.
- A bucket can't leave its provider or region. That is a new bucket and a copy.
- Handing a bucket to someone else will need its owner's yes and the platform's.

Details: [What deletes data](../platform/data-deletion.md), [Moving a bucket](../platform/moving-buckets.md)
