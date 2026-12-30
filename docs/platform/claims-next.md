# Spec: more and better claims

Status: **partly built**: bucket safety, and bucket access on AWS, with the refusal tested locally, and on Google Cloud,
checked offline only. Neither cloud has been tried for real. Not yet: anything on self-hosted storage, opening the clouds'
sign-in addresses in the network, and Postgres.

## Goal
A tenant can ask for what a normal service needs, and gets it with access already set up.

## Today
`Bucket` and `Secret` are built. `Bucket`'s only setting is `retentionDays`. The rights to use a bucket are written for S3 and Google
Cloud, but a pod there can't reach the address that gives it its identity ([network](network-isolation.md)).

## 1. Bucket access
The service that claims a bucket can read, write and delete objects in it. No other service can, in the same repository or
another. There are no stored keys where the cloud can avoid them, and nothing for the tenant to set.

The renderer writes on the claim which service owns it, and a tenant can't change that. The bucket's composition gives that
service's Kubernetes ServiceAccount the right, on that bucket only:

| Storage | How |
| --- | --- |
| Cloud Storage | [Workload Identity Federation for GKE](https://docs.cloud.google.com/kubernetes-engine/docs/concepts/workload-identity): the bucket's own policy names the ServiceAccount |
| S3 on EKS | [EKS Pod Identity](https://docs.aws.amazon.com/eks/latest/userguide/pod-identities.html): a role per service, for its buckets only. AWS recommends it; it needs AWS's agent on every node |
| S3-compatible | These have no such identity, so a key per bucket, kept in OpenBao |

- **One cloud project or account per environment.** On Google, a ServiceAccount with the same name in the same namespace is
  the same identity on every cluster of a project. In a shared project, a service in development could use its production
  bucket.
- **The network opens the sign-in address,** only for services with a claim. Check first what else that address gives away.

## 2. Bucket safety
Always on, with no tenant setting:
- **Encryption,** set explicitly.
- **No public access.**
- **Old versions, in production,** kept for 30 days. After that an overwritten or deleted object is gone for good.

**Not on self-hosted storage:** Garage, the local one, refuses the encryption and version settings, and serves nothing
without a key. Another server might support them.

**A bucket with files in it can't be deleted there yet.** Remove the claim, and the bucket and its files stay: Crossplane's AWS provider first
lists old versions, and Garage doesn't have that call. Until that is solved, empty the bucket by hand. An empty one goes by itself.

## 3. Postgres
The first claim an agent adds, once the [paved path](capabilities.md) is there, and in its own spec. Decided now: **schema changes run with
[Flyway](https://github.com/flyway/flyway), as part of the platform.** A tenant keeps its changes in its repository, as
plain SQL files, and sets up nothing else. That spec has to settle:
- when they run: before the new version starts, and a failed change stops the deploy
- that the right to change the schema is separate from the service's own
- how a new version and the old one share the database during a deploy

Not Liquibase: since 5.0 it is [no longer open source](https://www.liquibase.com/blog/liquibase-community-for-the-future-fsl).
Flyway is Apache 2.0. One company owns it too, but plain SQL files can move to another tool. Undoing a change is a paid
feature, so a bad change is fixed with a new one.

## Every new claim
Follows the Bucket's shape: one API for all providers, one composition per kind of provider, tests without a cluster, a
local stand-in, and the [data rules](data-deletion.md).

## Decided
- **One claim, one service.** Sharing a claim between services, and read-only access, come later ([roadmap](roadmap.md)).
- **Kafka topics are skipped for now.** The [draft](../../tenant/crds/kafka-topic/) stays, unbuilt.
- **Secrets** have their own spec.

## Done when
- **Without a cluster:** tests show each composition names only the owning ServiceAccount and only that bucket, and the
  safety settings are there.
- **Locally:** the example service writes to and reads from its bucket and a second service is refused, on the S3-compatible
  server, which checks keys, and on a second AWS emulator that has its checks on. The shared one has them off.
- **On a real GKE cluster:** the same, with no stored key. This needs a Google Cloud project.
- Removing the claim deletes the data ([decided](data-deletion.md)).
