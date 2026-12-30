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
| A service moves to another cluster in the same region | [Stays](moving-buckets.md). Only who may use it changes | The values stay |

To another region or cloud it is a new, empty bucket.

**Turned down:** never deleting anything, with orphans reported and a separate approved request to delete each. It is safer, and a lot
to build and run.

## A definition is not a claim
Kubernetes deletes every object of a kind together with its definition. One renamed file or removed chart would take every tenant's buckets
and roles, or whole clusters. [It has happened to others](https://medium.com/@AhmadBabaei/we-deleted-a-crd-and-lost-our-s3-buckets-8488132b8660).

**So a hub refuses to delete any definition, any Crossplane plugin, and the namespaces that hold the buckets and clusters**
([rule](../../platform/hub/policies/definitions.yaml)). Argo CD's deploy then fails and says why.

To really remove one:
1. Remove everything made with it first, and check in the cloud that nothing is left.
2. `kubectl --context <hub> annotate crd <name> stonekey.xyz/allow-delete="<reason>"`, and the same for its other parts.
3. Merge the removal.

## Not covered yet
- **Storage that can't list old versions,** such as Garage: a bucket with files in it isn't deleted until someone empties it. Check this for a
  site's own storage before relying on it.
- **Renaming a claim, or handing its bucket to another service or tenant, without losing the data:** [agreed, not built](moving-buckets.md).
