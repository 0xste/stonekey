# Design: the platform never deletes data by side effect

Status: **proposed**, not built.

## Rule
No change to a claim, placement, cluster or tenant deletes data. Data is deleted only by a reviewed
request that names it. This holds in every environment.

## What counts as data
| Resource | Status | Deleting it loses |
| --- | --- | --- |
| Buckets and their objects | built | the objects |
| Kafka topics | planned (SK-3.6) | messages and consumer offsets |
| Secrets held for a tenant | planned | the values |
| Any later stateful claim (database, volume) | none yet | its contents |

A new claim type is not done until it follows this document. Workloads, ConfigMaps, DNS records and
routes are not data: they are rebuilt from git.

## What must not delete data
| Event | What happens instead |
| --- | --- |
| A claim is removed, or renamed (a new logical name) | the old resource becomes an orphan |
| A service moves between clusters in a region | the same physical resource is re-attached |
| A tenant is removed from the inventory | all of its resources become orphans |
| A cluster is deleted or rebuilt | nothing: claims and resources live with the hub |
| An environment or the hub is torn down | resources stay with the provider |
| A composition, naming rule or provider changes | existing names are kept (SK-4.3) |
| Argo CD prunes a hub object | the object goes, the external resource stays |

Expiry that a tenant declares (`retentionDays`) is intended deletion and stays as it is. Because
shortening it deletes data too, a PR that does so says so and needs the same approvals as a delete.

Today this is not true: outside production, removing a bucket claim empties and deletes the bucket.

## How
1. **Keep.** Leave `Delete` out of `managementPolicies` on every data resource, and never set
   `forceDestroy`. Claiming the same name again adopts the resource (names are deterministic, SK-4.2).
2. **Remember.** The renderer is the only writer of the GitOps repo. When the last claim for a physical
   name goes, it writes `_retired/<kind>/<physical-name>.yaml`: tenant, logical name, environment,
   region, storage, date and commit. A new claim for the name removes the record.
3. **Report.** A scheduled job keeps one open issue per orphan, assigned to the platform team, with a
   weekly reminder, and closes it when the orphan is re-claimed or deleted. A second check lists
   provider resources tagged as Stonekey's with neither a claim nor a record. Stores without tags
   (`s3-compatible`) rely on the record alone.
4. **Delete, as code.** A PR adds `deletions/<kind>/<physical-name>.yaml`: reason, requester, expiry, and
   `emptyFirst: true` if it holds data.
   - CI rejects it unless the resource is a recorded orphan with no live claim and the request is unexpired.
   - Production needs two approvals, the platform team and the tenant's owner (`CODEOWNERS`), neither of
     them the requester. Elsewhere one platform approval is enough.
   - On merge a job on the hub checks for a live claim again, deletes that one resource and records the
     result next to the request. The file stays in git as the audit trail.

Direct deletion in a provider console is break-glass, outside this flow.

## Not covered
Backup and restore ([disaster-recovery.md](disaster-recovery.md)), and legal erasure of individual records.

## Open questions
- Is the delete run by a small Job with delete rights only, or by a temporary Crossplane resource? Proposed: the Job.
- How does a platform team with one maintainer meet two approvals?
- Should old non-production orphans raise a delete request automatically? Never an automatic delete.

## Tests
Renderer: retire, move, re-claim, tenant removal. Compositions: no `Delete` policy and no `forceDestroy`.
End to end: removing a claim leaves the objects; an approved request deletes them; a request against a
claimed resource fails.
