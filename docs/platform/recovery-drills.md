# Spec: recovery drills

Status: **questions answered.** Built so far, on the local hub only: OpenBao's hourly backup, putting one back, and drill 2 (`make drill-hub`).

## Goal
Know that we can rebuild, and how long it takes, because we have done it.
[Outages and recovery](disaster-recovery.md) describes the steps and their order; most of them have never been run as a test.

## Proposal
Four drills, each a script that times itself. Drill 2 on a laptop took **7 min 17 s** (30 December 2026), with most images downloaded before. The value, the file and
the bucket were still there, and the example service answered all 399 requests meanwhile. A real hub has more to fetch and more tenants.
1. **Lose a workload cluster:** rebuild it and check that the example service is back.
2. **Lose the hub:** check that services keep serving, rebuild it, and check that existing buckets are
   adopted, not replaced. OpenBao is restored from its backup, and the values entered before it are there.
3. **Lose the GitOps repo:** switch to its mirror and check that nothing on the clusters changes.
4. **Lose the way in:** with the private network and the hub both down, reach a cluster's control plane, and check that it raises an alert and closes again. Only on a real cloud, before the first tenant.

Locally the storage runs next to the hub, so its buckets and OpenBao's backups are still there for drill 2.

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
All four run from one command and report how long recovery took.
