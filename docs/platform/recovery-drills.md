# Spec: recovery drills

Status: **questions answered.** Built so far: OpenBao's hourly backup and putting one back, on the local hub only.

## Goal
Know that we can rebuild, and how long it takes, because we have done it.
[Outages and recovery](disaster-recovery.md) describes the steps and their order; most of them have never been run as a test.

## Proposal
Three drills, each a script that times itself:
1. **Lose a workload cluster:** rebuild it and check that the example service is back.
2. **Lose the hub:** check that services keep serving, rebuild it, and check that existing buckets are
   adopted, not replaced. OpenBao is restored from its backup, and the values entered before it are there.
3. **Lose the GitOps repo:** switch to its mirror and check that nothing on the clusters changes.

Drill 2 can't prove adoption locally today: the storage emulators run on the hub and lose their data with
it. They would have to move out of the hub first.

Monitoring tells us something broke. It restores nothing, so this doesn't depend on it.

## The hub runs the core infrastructure
Argo CD, Crossplane, OpenBao, and Grafana with its metrics, logs and traces all run there. A cluster keeps only what has to
be on it: network, gateway, Kyverno, the secrets driver and a collector. **Tenants' services keep running when the hub is
down.** What stops is deploys, new secret values and dashboards.

## Decided
- **The hub is back within 1 hour.** The first drill measures it, then we set the real target.
- **No second hub on standby.** It is rebuilt from Git and backups.
- **At most 1 hour of secret values may be lost,** so OpenBao is backed up every hour. A restore is never forced: OpenBao
  refuses a backup made with another key, and forcing one locks the server for good.
- **Backups go to an encrypted bucket in another region,** kept for 30 days. The hub can add to it, but not delete from it.
- **The backups and the unlock key have different owners in the cloud,** because together they open every tenant's secrets.
  With one person, that means two separate accounts.
- **Locally, the backups are on the hub,** and lost with it. That storage moves off the hub before drill 2.
- **OpenBao unlocks by itself** with the cloud's key service. On bare metal, people unlock it. The price: whoever controls that
  cloud key can open OpenBao.
- **The owner holds the emergency keys,** offline. With a team, that becomes 5 pieces, of which any 3 work.
- **The GitOps repo has a mirror on a second Git host,** updated on every commit. It should work much like GitHub, for example
  GitLab, so that switching to it is simple.
- **A tenant's bucket is not copied to another region** unless the tenant asks, and the [tenant contract](../tenant/claims.md#bucket)
  says so. Production keeps old versions for 30 days.
- **The last few minutes of metrics and logs may be lost** with the hub. The rest is in object storage.
- **Drills 1 and 3 run weekly, drill 2 before each platform release.** By hand until CI has the minutes.

## Done when
All three run from one command and report how long recovery took.
