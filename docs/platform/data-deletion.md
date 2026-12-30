# What happens to data when a claim changes

## Decided: no claim deletes data
**Removing a claim ends the access. An empty bucket goes with it. One with files in it stays until a person empties it,** in every environment
([why](../decisions/0023-no-claim-deletes-data.md)).

| Event | A bucket | A secret |
| --- | --- | --- |
| The claim is removed or renamed, or its service or tenant is removed | Deleted if it is empty. If not, it stays, and so do its safety settings | The values stay in OpenBao |
| `retentionDays` is lowered | Older objects expire | |
| The workload cluster is lost | Stays. Claims live on the hub | The same |
| The hub is lost | Stays. The new hub finds it by its name | Restored from the backup |
| A service moves to another cluster in the same region | [Stays](moving-buckets.md). Only who may use it changes | The values stay |

To another region or cloud it is a new, empty bucket.

## A bucket that waits
The hub tries to delete it, storage refuses, and after 15 minutes the platform team gets the alert "Cloud resources aren't ready". Other
tenants aren't held up. To see them:
```sh
kubectl --context <hub> -n stonekey-buckets get storedbuckets -o custom-columns=NAME:.metadata.name,DELETING:.metadata.deletionTimestamp
```
- **Nobody needs it:** ask its owners, then let everything in it expire with a lifecycle rule in the cloud, old versions too. Once it is
  empty, it goes by itself.
- **It was a mistake:** put the claim back first. Argo CD then says it is in sync, but the bucket is still marked for deletion. So let go of
  it, without deleting it, and the claim finds it again with everything in it. That took 79 seconds on a laptop:
  ```sh
  kubectl --context <hub> -n stonekey-buckets patch buckets.s3.aws.m.upbound.io <name> --type merge -p '{"spec":{"managementPolicies":["Observe"]}}'
  ```
  On Google Cloud the kind is `buckets.storage.gcp.m.upbound.io`. That hasn't been tried.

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
- **Renaming a claim, or handing its bucket to another service or tenant, without losing the data:** [agreed, not built](moving-buckets.md).
