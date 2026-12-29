# What happens to data when a claim changes

## Decided: the claim owns its data
**Removing a claim deletes what it made, with everything in it, in every environment.** A tenant who can add a bucket by merging a file
can remove it by merging its removal. More protection can come later, if we turn out to need it.

| Event | A bucket | A secret |
| --- | --- | --- |
| The claim is removed or renamed, or its service or tenant is removed | Deleted with everything in it, old versions too | The values stay in OpenBao |
| `retentionDays` is lowered | Older objects expire | |
| The workload cluster is lost | Stays. Claims live on the hub | The same |
| The hub is lost | Stays. The new hub finds it by its name | Restored from the backup |
| **A service moves to another cluster in the same region** | **Deleted.** Both claims mean the same bucket, and removing the old one deletes it | The values stay |

The last one is not what anybody wants. **Until there is a way to keep a bucket, don't move a service that has one, and don't replace
its cluster.** To another region or cloud it is a new, empty bucket anyway.

**Turned down:** never deleting anything, with orphans reported and a separate approved request to delete each. It is safer, and a lot
to build and run.

## Proposed: adopt and keep
Not agreed yet. Three things need an exception to the rule above: taking over a bucket that existed before Stonekey, moving a service to
another cluster, and handing a bucket to another service.

**One reviewed list in this repository**, `platform/inventory/buckets.yaml`:

```yaml
- tenant: acme/shop
  claim: assets
  env: production
  region: eu-central
  bucket: acme-legacy-assets # adopt: use this one, don't make one
  keep: true                 # when the claim goes, leave the bucket
```

- **The tenant's claim stays as it is,** and never names a cloud or a real bucket.
- **Why not in the tenant's Helm values or claim:** a tenant could then name anybody's bucket, and get read and write access to it. The
  platform team merges this list, so somebody checks whose it is.
- **Adopting starts by only looking.** Our settings would otherwise be applied at once: closing public access, or expiring objects. We
  see what would change first, and take over in a second change.
- **An adopted bucket is kept** unless the list says otherwise.
- **Moving a cluster:** add `keep`, move the service, remove the line. The new claim finds the bucket by its name, as names don't depend on
  the cluster.
- **Most of it exists:** the compositions already leave a bucket's name alone once it has one. New are the list, and `managementPolicies`
  that only look, or never delete.

**Not in it:** copying data between regions or clouds. That is a separate tool, when somebody needs it.

### Questions
1. Is the list the right place, with you approving each line? Suggested: yes.
2. Buckets only at first? Suggested: yes. Databases later, the same way.
3. Is it needed before the first real cluster, or before the first one is replaced? Suggested: before the first is replaced.
