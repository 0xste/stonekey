# What happens to data when a claim changes

## Decided: no claim deletes data
**Removing a claim ends the access, and the bucket stays,** in every environment, with a mark that nobody claims it ([why](../decisions/0023-no-claim-deletes-data.md)).
**Claiming it again gives it back.** Later a [job](unclaimed.md) cleans up. Until that is built, a person does.

| Event | A bucket | A secret |
| --- | --- | --- |
| The claim is removed or renamed, or its service or tenant is removed | It stays, and so do its safety settings | The values stay in OpenBao |
| `retentionDays` is lowered | Older objects expire | |
| The workload cluster is lost | Stays. Claims live on the hub | The same |
| The hub is lost | Stays. The new hub finds it by its name | Restored from the backup |
| A service moves to another cluster in the same region | [Stays](moving-buckets.md). Only who may use it changes | The values stay |

To another region or cloud it is a new, empty bucket.

## Removing a bucket nobody claims
To see them, in a checkout of the deploy repository: `grep -rl stonekey.xyz/unclaimed clusters`. Git knows since when.

1. **Ask its owners.** If it was a mistake, they put the claim back, and nothing else has to be done.
2. **Let everything in it expire** with a lifecycle rule in the cloud, old versions too.
3. **Remove its file** from the deploy repository. The hub then forgets the bucket. It can't delete one, full or empty.
4. **Delete the bucket in the cloud,** which storage only allows for an empty one. Not before step 3, or the hub makes it again.

**If its file went by mistake,** put the file or the claim back. The hub finds the bucket by its name, with everything in it.

## A definition is not a claim
Kubernetes deletes every object of a kind together with its definition. One renamed file or removed chart would take every tenant's buckets
and roles, or whole clusters. [It has happened to others](https://medium.com/@AhmadBabaei/we-deleted-a-crd-and-lost-our-s3-buckets-8488132b8660).

**So a hub refuses to delete any definition, any Crossplane plugin, and the namespaces that hold the buckets and clusters**
([rule](../../platform/hub/policies/definitions.yaml)). Argo CD's deploy then fails and says why.

To really remove one:
1. Remove everything made with it first, and check in the cloud that nothing is left.
2. `kubectl --context <hub> annotate crd <name> stonekey.xyz/allow-delete="<reason>"`, and the same for its other parts.
3. Merge the removal.

### Databases
A Postgres database is on its cluster, so there the same holds ([rule](../../platform/workload/postgres/databases.yaml)): nobody can delete CloudNativePG's
definitions, a database, or a team's namespace for databases, without that annotation. On the namespace it counts for its databases too. Crossplane has no
right to delete them, so without its file on the hub a database goes on, and with the file back it is found again. Only its authority in OpenBao is a new one.

To delete a team's last database for good, after its claim and its file in the deploy repository are gone:
1. `kubectl --context <cluster> annotate ns <org>--<repo>--postgres stonekey.xyz/allow-delete="<reason>"`
2. Delete its `DatabaseRole` objects. Only the operator can finish that, and it is off when the cluster has no other database. Then take their finalizer
   away: `kubectl patch databaserole <name> --type=merge -p '{"metadata":{"finalizers":null}}'`. Otherwise the namespace never goes.
3. Delete the namespace. The disks go with it, and there is no backup.

## Not covered yet
- **Renaming a claim, or handing its bucket to another service or tenant, without losing the data:** [agreed, not built](moving-buckets.md).
