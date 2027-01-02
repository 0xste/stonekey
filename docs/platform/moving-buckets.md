# Spec: moving a bucket is changing a reference

Status: **agreed, partly built.** The split, and moving to another cluster, work on the local clusters. Pointing at another bucket by its
ID, handing one over, and outside buckets are not built.

## The idea
**A bucket stands on its own and has an ID. A claim only points at it.** Moving a service, or handing its bucket to another tenant,
changes who points at the ID. No data moves.

## Why it is split
Before, the claim for each cluster owned the bucket: when a service moved to another cluster, the claim went, and the bucket with it.

## How it works
Two objects on the hub, where there was one:

| | The bucket | The connection |
| --- | --- | --- |
| How many | One per ID | One per service and cluster |
| Named after | Its ID | The cluster and the claim, as today |
| Makes | The bucket and its safety settings | The service's right to use it, and its ConfigMap |
| Where on the hub | A namespace only the platform writes to, in one Argo CD app for all buckets | The tenant's namespace, as today |
| Goes when | Never by itself. Without a claim it gets [a mark](unclaimed.md) | The service leaves that cluster, or drops the claim |

**The ID is the bucket's real name,** such as `acme-shop-assets-1994e650`. It is already unique, never changes, and the service sees it as
`BUCKET_NAME`. After a handover it still has the old tenant's name in it, because clouds can't rename a bucket.

**A claim finds its bucket by its owner:** Crossplane looks for the one bucket labelled with this tenant, claim, environment and region. The
claim itself says nothing about which bucket it wants, so it can't reach another tenant's.

### What each move looks like
| Move | What the tenant does | What the platform does |
| --- | --- | --- |
| To another cluster in the region | Nothing: the claim is the same | Changes the cluster. The bucket isn't touched |
| Renaming a claim, or handing the bucket to another service or tenant | Points at the ID | Approves the new owner |
| To another region or cloud | Claims a new bucket, and copies | Nothing. A bucket lives in one place, so this is a copy, not a move |

Pointing at an ID is one line in the claim. Without it, the claim gets a bucket of its own, as now:

```yaml
kind: Bucket
metadata:
  name: assets
spec:
  id: acme-shop-assets-1994e650
```

The approval is one line in `platform/inventory/buckets.yaml`:

```yaml
acme-shop-assets-1994e650: { tenant: acme/orders }
```

- **An ID is not a password.** Without that line the render refuses it, so knowing an ID gives nobody access.
- **A bucket with such a line is never deleted because its old claim went,** so the order of the steps doesn't matter.
- **The old tenant loses access** when it removes its claim.

### Something Stonekey didn't make
The same reference works. The line then says who may use it, and that it isn't ours:

```yaml
acme-finance-reports: { tenant: acme/shop, external: true, access: read }
```

Crossplane [only looks](https://docs.crossplane.io/latest/managed-resources/managed-resources/) at such a bucket (`Observe`). Whatever made
it keeps managing it, and Stonekey never changes or deletes it.

### What stays the same
**Removing the last claim [never deletes the bucket](data-deletion.md).** The tenant's claim and its ConfigMap don't change.

## Why one app for all buckets
Argo CD deletes what disappears from an app. If a bucket's file moved from one tenant's app to another's, the first could delete it before
the second takes it. In one app, a handover never touches the file.

## When
The split came before the first real bucket, so nothing had to be migrated. The next claims, such as Postgres,
should be split the same way.

## To try before building
- **Two hubs:** each must only take the buckets of its own environments ([GitOps bridge](gitops-bridge.md)).
- What a handover does to a service that is using the bucket.
- An outside bucket that doesn't exist: it should fail clearly, and make nothing.

## Decided
- **The split is built before the first real cluster.**
- **Handing a bucket to another tenant needs the old owner's yes** as well as the platform's, in the same pull request.
- **Outside buckets come later.** The design leaves room for them.
