# Spec: locking part of the GitOps repo

Status: **built**, in the renderer, the delivery script and the local GitOps repo. Not yet: the required check that lets
people commit only `LOCK` files to a hosted repo.

## Rule
A `LOCK` file stops **tenant changes**: nothing a tenant's repository deploys can change files in that
folder or below it, until the file is removed. The platform team's own updates (`platform/`) still go
through.

| To lock | Put `LOCK` in |
| --- | --- |
| Everything | the top folder |
| A provider, environment or region | `clusters/<provider>/`, `.../<env>/`, `.../<region>/` |
| A cluster | `clusters/<provider>/<env>/<region>/<cluster>/` |
| An organisation's services on a cluster | `<cluster folder>/<org>/` |
| A namespace on a cluster | `<cluster folder>/<org>/<repo>/` |
| A service on a cluster | `<cluster folder>/<org>/<repo>/<service>/` |

Folders start with the cluster, so locking a service on every cluster takes one file per cluster.

The file must say why: `incident 42, ask Dana`. A lock without a reason still locks.

## What a tenant deploy does
The renderer compares its output with the repo before writing. If a file under a `LOCK` would be added,
changed or removed:

1. That environment is held: none of its clusters are updated, so its regions stay on one version.
2. Environments without a locked change are deployed as usual.
3. The run ends as failed and names each lock: `production held: locked at clusters/eks/production/LOCK (incident 42, ask Dana)`.

A lock added while a deploy is running stops it before it writes. A deploy that changes nothing under the lock is not affected. `publish-platform.sh` ignores locks.

## Who can lock
- **Only the platform team** adds and removes locks. Tenants have no write access to the GitOps repo, and the
  renderer refuses to write or delete a `LOCK`, also when it replaces the folder it is in.
- People may commit nothing but `LOCK` files there. Everything else stays bot-only. Locally the pre-commit
  hook checks this; a hosted repo needs a required check that does the same.
- **Urgent tenant fix:** no bypass. The platform team decides, removes the lock, deploys and puts it back, so
  all of it is in the history.
- Unlocking deploys nothing by itself. Held changes are not queued: run the deploy again.

## What a lock does not do
- **Stop Argo CD.** It keeps the locked version running and reverts manual changes.
- **Stop platform updates.** A new gateway version still reaches a locked cluster.

## Decided
- A lock on part of an environment holds all of it. Not chosen: rejecting the whole deploy, which would let a
  production freeze block development, and skipping only the locked cluster, which lets regions drift apart.
- Locks are for tenant changes, are managed by the platform team, and have no bypass.
- A lock also holds a tenant's service when the platform team re-renders it, for example for a new chart
  version. That changes what the locked service runs, so remove the lock first.

## Done when
There is one renderer test per line of the rule: a lock at each level, a held environment next to a deployed
one, an unchanged deploy, a removed service, and a `LOCK` that survives a deploy. One more shows that
`publish-platform.sh` still works under a lock, and one covers who may commit what.
