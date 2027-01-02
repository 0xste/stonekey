# Spec: a Postgres database as a claim

Status: **draft.** Nothing here is built. The sign-in without a password comes first, as the rest depends on it.

## Goal
A team adds one file and its service has a database: reachable only by that service, with no password anywhere, and with data that outlives the service.

```yaml
# .stonekey/<service>/claims/database.yaml
kind: Postgres
```

## What runs it
Crossplane picks by where the service runs, as for [buckets](claims-next.md):

| Where | What | When |
| --- | --- | --- |
| Local and self-hosted | [CloudNativePG](https://cloudnative-pg.io/), on the service's own cluster | First |
| AWS | RDS | With the first AWS account |
| Google | Cloud SQL | With the first Google project |

The claim offers only what all three can do. On the clouds, backups, patches and standby copies are theirs.

## No stored credentials
The pod proves who it is with the identity it already has:

| Where | Identity | What it gets |
| --- | --- | --- |
| Local and self-hosted | Its ServiceAccount, at OpenBao | A certificate for about an hour, which Postgres accepts |
| AWS | EKS Pod Identity | [A sign-in to RDS for 15 minutes](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/UsingWithRDS.IAMDBAuth.html) |
| Google | Workload Identity Federation | A short-lived sign-in to Cloud SQL |

- **OpenBao only signs.** It has no login to the database and no way to it over the network. Crossplane sets up who may ask, and never sees a certificate.
- **The certificate and its key are only in the pod's memory,** put there by the add-on that already does it for [secrets](secrets.md).
- **A service reads how to connect from one file** each time it connects, so a renewed sign-in needs no restart.
- **A password is a limited exception,** and not for the clouds or production. It needs its own decision.
- **CloudNativePG keeps keys of its own,** for encryption and for its copies, as Kubernetes Secrets. No service uses them.

## Versions
- **One main version everywhere, set by the platform: 18.** It is the newest that [RDS](https://docs.aws.amazon.com/AmazonRDS/latest/PostgreSQLReleaseNotes/postgresql-release-calendar.html),
  [Cloud SQL](https://docs.cloud.google.com/sql/docs/postgres/db-versions) and [CloudNativePG](https://cloudnative-pg.io/docs/devel/supported_releases/) all fully support. CloudNativePG's own default is newer, so it is pinned.
- **Small updates may differ.** Each is a fix, and waiting for the slowest would hold back security fixes.
- **No extensions** at first. Later, only those that all three have.
- **The service's login is no administrator,** as on the clouds.

## The form's answers
| | First version |
| --- | --- |
| Isolation | A server for each claim. The network lets in only its service, and a certificate is for one database |
| Security | Encrypted connections only. Passwords are refused |
| Recovery | **Not yet:** no backups. A machine that is replaced takes the data with it |
| Geo | One cluster, one region |
| Removal | The access ends at once, and [the data stays](unclaimed.md). Claiming it again gives the same data back |
| Cost | One size, and a limit for each tenant |

Without backups it stays **experimental**, and production refuses it.

## Order
1. **The sign-in, by itself:** Postgres and OpenBao in two containers, without a cluster. If it doesn't work, look for another way before anything else.
2. **The same through CloudNativePG,** and which Secrets it makes.
3. **The claim,** its composition and its rights on the cluster, with a service that uses it.

## Done when
On a local cluster:
- The example service writes a row and reads it back.
- A password is refused, also for administrators, and no Secret has one.
- Another tenant can't connect, and its certificate is refused.
- A connection still works after the certificate was renewed.
- The database is killed, and the row is still there.
- The claim is removed: the service can't connect any more, and the data is still there. Claimed again, the row is back.

## Later
Backups and putting one back, schema changes with Flyway ([why](claims-next.md#3-postgres)), standby copies, main version upgrades, RDS and Cloud SQL.
