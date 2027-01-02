# Spec: a Postgres database as a claim

Status: **agreed, and being built.** The operator, the database and the claim are there. What was tried, and where, is in [status.md](status.md).

## Goal
A team adds one file and its service has a database: reachable only by that service, with no password anywhere, and with data that outlives the service.

```yaml
# .stonekey/<service>/claims/database.yaml
kind: Postgres
spec:
  majorVersion: "18"
```

## What a team can ask for
The shape is that of [Nais](https://doc.nais.io/persistence/postgres/reference/spec), the Norwegian public sector's platform, which also runs on CloudNativePG ([source](https://github.com/nais/pgrator), MIT).

| Field | Default | On RDS and Cloud SQL |
| --- | --- | --- |
| `majorVersion` | Required. Only `"18"` for now | The same |
| `highAvailability` | Not yet, and refused until it does something | A standby in another zone |
| `resources.cpu`, `resources.memory` | `100m`, `512Mi` | The smallest size they sell that has at least this |
| `resources.diskSize` | `10Gi`. It can grow, never shrink | At least this, and their own minimum |

**Later, as Nais has them:** `pitr.windowDays` with the backups, and `extensions` from a list. A field is added when it does something, as one that changes nothing is refused ([the fast check](claims.md#the-fast-check)).

**A field has to pass [three questions](claims.md#conventions),** as for every kind of claim.
So no network, region, machine type, password or deletion setting. Service, environment and region are known from the folder.

**What comes back:** whether it is ready, and if not why; the version and size it really has; and the ConfigMap the service connects with.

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
- **The service's pod gets group 0 as well.** The add-on gives its files to root, and Postgres' tools refuse a key that everybody can read. So root's group may read the file, and the service is in that group.
  It gives no more rights than that: the service still isn't root.
- **The same authority signs the database's own certificate,** so the service can check that it talks to its own database, with a file it gets anyway.
- **The certificate is a file, read again for each new connection,** so a renewed one needs no restart.
- **A password is a limited exception,** and not for the clouds or production. It needs its own decision.
- **A database keeps one key of its own,** for encryption and for its copies, in a Kubernetes Secret. It stays in the database's namespace and on the hub, and no service uses it.

## Names
For a claim `main` of the service `api` in `acme/shop`, on top of [what every kind of claim does](claims.md#conventions):

| | |
| --- | --- |
| Server | One for each claim, never shared |
| Namespace | `acme--shop--postgres`, made with the team's first database |
| Database | Always `app` |
| Login | `acme--shop--api`. Over Postgres' 63 characters it is shortened, with a code that keeps it unique. With only `api`, another team's `api` would have a certificate for the same name |
| ConfigMap | `main-postgres`, with the variables Postgres' own tools read: `PGHOST`, `PGPORT`, `PGDATABASE`, `PGUSER`, `PGSSLMODE`, and where the certificate is: `PGSSLCERT`, `PGSSLKEY`, `PGSSLROOTCERT` |
| Certificates | An authority for each database. CloudNativePG keeps a key next to each database that can copy all of it, and with a shared authority that key would open other teams' databases too |

**A team can have several databases,** for one service or for more, up to its limit. Each is a claim of its own with a server of its own, all in the team's one namespace for databases:

| Service | Claim | Database's name there | ConfigMap |
| --- | --- | --- | --- |
| `api` | `orders` | `orders` | `orders-postgres` |
| `api` | `history` | `history` | `history-postgres` |
| `web` | `sessions` | `sessions` | `sessions-postgres` |

- **Claim names are unique in a repository.** The renderer already refuses a second one, for every kind of claim.
- **A service with two databases gives the variables a prefix,** which the chart's `envFrom` has: `HISTORY_PGHOST`. Tools don't read those by themselves, so the service passes them on.
- **A login opens only its own service's databases.** `web` can't sign in to `orders`.
- **Another service can't take a database over.** If `web` claims `orders` after `api` gave it up, it can sign in, but the tables still belong to `api`'s login. The platform team has to hand them over.
- **A secret can't be called `orders-postgres`** next to a database `orders`: both would use the same folder in the pod. The deploy is refused.

## How it is put together
As for buckets, [the thing itself is apart from who uses it](moving-buckets.md), so the data outlives the claim.

| Part | Made by | What it makes |
| --- | --- | --- |
| The operator | Argo CD installs it on every cluster, switched off. Crossplane switches it on where there is a database | Its program, and the list of namespaces it works in. The list comes from the databases there are, as a team's deploy may only write its own files |
| `StoredPostgres`, not for teams | The renderer writes it, next to the stored buckets | The team's namespace for databases, the operator's rights in it, the network rules, and the database |
| `Postgres`, the claim | The team | The access: who may sign in, the certificate in the pod's memory, and the ConfigMap |

The operator restarts when a team gets its first database on a cluster. Databases keep running meanwhile.

**A namespace is on the list only once the operator has its rights there.** With one where it has none, it stops for every team. So a `StoredPostgres` says when its namespace is ready, and never takes that back.

## Hardening CloudNativePG
As it is shipped, it may read and change every Secret on the cluster, and it makes a password for each database. What we change, all tried on 2 January 2027 unless it says so:

| | As shipped | Here |
| --- | --- | --- |
| Where it works | Everywhere | Only in the namespaces for databases. `WATCH_NAMESPACE` has to be an environment variable: in its ConfigMap it is read too late |
| Secrets | All, on the whole cluster | Only in those namespaces. None in a team's |
| Commands in a database's pod | Allowed | Refused |
| Kubernetes' admission checks | May change any | Only its own two |
| Passwords | One for each database, in a Secret | None. Its owner gets an empty one, which Postgres stores as no password, and every sign-in with a password is refused |
| Network | Open | Into a database: its own service, and the operator. Out of it: only Kubernetes' API |
| Pods | | The strictest Pod Security level, for the operator and the databases |

**Databases aren't in the team's own namespace,** so the team can't see their keys or change them.

**Each team gets a second one for them,** `acme--shop--postgres`. A database's pod has an identity that may change every `DatabaseRole` in its namespace, and that is how one makes an administrator. In a namespace
for all teams, a break-in at one database would reach the others. Tried: from one team's database, nothing of another's can be reached, read or changed.

**Still to do:**
- Check the signature of the operator's image. It is pinned by digest.
- Renew a database's authority. It lasts ten years. The database's own certificate is already replaced every 30 days.
- An alert for a database that is down or whose disk is full.
- Ask for a certificate less often. The add-on asks for a new one about every minute for each pod, as it does for every secret.

## Versions
- **The platform allows a main version once all three fully support it.** Today that is 18. It is the newest that [RDS](https://docs.aws.amazon.com/AmazonRDS/latest/PostgreSQLReleaseNotes/postgresql-release-calendar.html),
  [Cloud SQL](https://docs.cloud.google.com/sql/docs/postgres/db-versions) and [CloudNativePG](https://cloudnative-pg.io/docs/devel/supported_releases/) all fully support. CloudNativePG's own default is newer.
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
| Removal | The access ends within seconds (9 on a laptop), or when the hub is back if it is down or overloaded, and [the data stays](unclaimed.md). Claiming it again gives the same data back |
| Cost | A limit for each tenant on a cluster, in `platform/inventory/quotas.yaml`. Its databases count towards its processor, memory and pods, and there is one for disk. One that nobody claims still counts |

Without backups it stays **experimental**, and production refuses it.

## Order
1. **The sign-in, by itself:** Postgres and OpenBao in two containers, without a cluster. **Works,** tried on 2 January 2027. A password, another team's certificate and an expired one are refused. A renewed one works without a restart, and an open connection outlives its certificate.
2. **The same through CloudNativePG,** hardened as above. **Works,** tried on 2 January 2027. Another team's certificate, an administrator's login, a connection without a certificate or without encryption, and another service on the network are all refused.
3. **Built in four pull requests:** the operator with its rights and disk storage for a local cluster; `StoredPostgres`; the claim, its checks and limits; and the example service, with the list below as a test.

## Done when
Each line is a test that runs by itself, and was seen to fail when what it guards is broken.

**Without a cluster, on every pull request:**
- The operator's rights: no Secrets outside the namespaces for databases, no commands in a pod, no other admission checks. Its network rules are all there, and its image is the pinned one.
- Its list of namespaces: for no database, one, two of one team, two teams, and a database of another cluster.
- A field that isn't known, a wrong version, a smaller disk, and a claim over the limit are refused. So is any database in production.
- A new team's name that is too long for a kind on the list, or that could be a team's second namespace, is refused. A team that is already there can still deploy.
- A login that is too long is shortened, and two such logins never become the same.

**On a local cluster:**
- The example service writes a row and reads it back.
- A second database for the same service, and one for another service of the team, work next to it. The other service can't sign in to the first.
- A password is refused, also for administrators, and no Secret has one.
- Another tenant can't connect, and its certificate is refused.
- From a database's pod, nothing of another team's databases can be read or changed.
- A connection still works after the certificate was renewed.
- The database is killed, and the row is still there.
- A team gets its first database while another team's is in use, which goes on without an error.
- The claim is removed: the service can't connect any more, and the data is still there. Claimed again, the row is back.

## Later
Backups and putting one back, schema changes with Flyway ([why](claims-next.md#3-postgres)), standby copies, main version upgrades, RDS and Cloud SQL.

**Engineers looking at data.** Not decided. The candidate is [Warpgate](https://github.com/warp-tech/warpgate) as the way in, with the platform's GitHub sign-in and a record of every query, and
[pgAudit](https://github.com/pgaudit/pgaudit) in Postgres itself. To check first: whether Warpgate can sign in to a database without a stored password. Read-only by default, writing only for a limited time, and the record
is guarded like the data, as queries can hold personal details.
