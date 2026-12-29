# Spec: secrets

Status: **agreed, partly built**, on the local clusters: OpenBao with its values on disk and hourly backups, the claim and its access, values in the pod's memory,
and tenants entering them after signing in as made-up people. Not yet: GitHub itself, and everything a real hub needs
(the cloud's unlocking, three copies, TLS, backups in another region).

## Goal
A tenant can give its service a password or key without it ever being in git, the same way on every cluster.

## How it works
1. **[OpenBao](https://openbao.org/) on the hub** holds the values: an open source fork of Vault. One per hub, so
   production has its own.
2. **A `Secret` claim in git names the keys,** never the values. The claim is also the access: it lets that one service
   read that one path.
3. **The tenant enters the values** on OpenBao's own page, after [signing in](sign-in.md) with GitHub.
4. **The pod gets them as files, only in its memory,** at `/secrets/<name>/<KEY>`. The service does nothing but read them.

**Kept simple:** OpenBao's built-in storage, unlocked by the cloud's key service, and only stored values: no generated
database passwords or certificates. Locally it is one copy, unlocked by a key made on the
machine.

**A backup every hour,** and how often is a setting. In a disaster, up to an hour of new values can be lost, so production
may want it more often. Recovery drills test it.

**Why not each cloud's own store?** Nothing to run, but bare metal has none, tenants would have a different one per cloud,
and locally it needs a stand-in.

## One OpenBao per hub, or one per cluster?
Keeping each cluster's secrets on that cluster looks safer, so what does it really change?

| | One per hub, as designed | One per hub, clusters limited to their claims | One per cluster |
| --- | --- | --- | --- |
| A workload cluster is broken into | **Every tenant's values** in that environment can be read | Only what is claimed there | Only what is there |
| The hub is broken into | Everything | Everything | Everything: Argo CD there controls every cluster |
| The hub is down | Pods keep running, new values wait | The same | New values still arrive |
| A cluster is lost | A new one fills itself | The same | Restore its own backup first |
| A service in two regions | Enter a value once | Once | Once per cluster, and they can drift apart |
| To unlock, back up and upgrade | One per hub | One per hub | One per cluster, **plus one for the hub's own secrets** |

**Decided: one per hub, and a cluster can read only what is claimed on it.** The gap is real, but it comes from what a
cluster may read, not from where the values are. So the claim is also the grant, like it is for a bucket: on the hub,
Crossplane gives each claim its own rule and its own sign-in role in OpenBao, for that path, that namespace and that
cluster. There is no list of tenants to keep, a cluster without the claim is refused, and removing the claim removes the
access but not the value.

Crossplane can't do this by itself. It needs a provider, and nobody makes one for OpenBao, so this uses
[Upbound's for Vault](https://github.com/upbound/provider-vault) (Apache 2.0), whose API OpenBao kept. Tried on the local
hub: it creates and removes both, for about 360 MB of memory. Two risks: a future Vault-only change could break it, and
Upbound can withdraw old versions, which [our own copies](image-trust.md) cover.

The value's path is `<org>--<repo>/<service>/<env>/<name>`. The environment is in it because development and acceptance
share a hub, and every region of an environment reads the same value. A secret belongs to one service: services that need
the same value each get their own. Sharing one can come later.

**One site can differ later,** if it must take new values while cut off from the hub, or its secrets may not leave the
country. The claim is the same either way and only the address changes. Not built until there is one.

### How a value reaches a pod
**Decided: straight from OpenBao into the pod's memory, as files.** Not as environment variables, which leak into crash
reports and child processes, and not through a Kubernetes Secret, a stored copy that anyone with enough access to the
cluster can read. The chart's settings for both (`secretEnv`, and secrets in `envFrom`) are removed, so there is one way.

[OpenBao's own driver](https://openbao.org/docs/platform/k8s/csi/) does this, on top of the
[Secrets Store CSI driver](https://secrets-store-csi-driver.sigs.k8s.io/) (MPL 2.0 and Apache 2.0). Both run on every
tenant node.

| | A copy in the cluster (External Secrets) | Memory only (the driver) |
| --- | --- | --- |
| Stored in the cluster | Yes, in etcd and its backups | No |
| Who can read it | Any service in the same repository | Only the service that claims it: the pod signs in as itself |
| A changed value | Copied, then the pod restarts | The file changes in place, with no restart. The service reads it again when it connects |
| **The hub is down** | New pods still start | **Running pods are fine, but a new pod that needs a secret waits** |

The last row is the price, and accepted. It hurts most when the hub's region fails and the other region has to add pods.
Running three copies of OpenBao covers a lost node or zone, not a lost region. A standby in a second region would, and can
come later.

### How a tenant enters a value
No request to the platform team, and no command line:

1. The claim names the keys, and shows the path in OpenBao where the values go. The service's pods wait until they
   are all there.
2. Someone who owns `*`, or the service's folder, in the repository's `CODEOWNERS` signs in to OpenBao's page with
   GitHub, through [Dex](sign-in.md).
3. They enter the values. A new pod gets them at once, a running one within a few minutes.

They can set and replace values, and see names and dates, but **not read a value back**, and not reach another tenant.
The owner of a service's folder can't reach the repository's other services either. Whoever loses a value enters a new one, and a stolen sign-in can't collect production passwords. Tried on the local
OpenBao from its command line, not yet on its page. Until this works, only the platform team can enter values, so secrets
are not finished without it.

**Production should need a second person.** For now one `*` owner can change a value, and OpenBao logs who did. The goal is
that a production value counts only once another `*` owner approves it. Not designed yet: it needs its own spec, because
whoever approves can't see the value, only its name and who entered it.

### Secrets the hub itself needs
OpenBao runs on the hub, so whatever starts the hub can't be only in there. Two groups:

| | Examples | Kept |
| --- | --- | --- |
| **Needed to start** | Access to the GitOps repo, the key that unlocks OpenBao, access to its backups | Outside the hub: the cloud's own identity where it has one, so nothing is stored |
| **Everything else** | The GitHub app for Dex, storage keys for self-hosted sites | OpenBao, under `_hub/`, which no workload cluster can read |

**The first group is set up by hand, through `make`,** like the hub's own bootstrap. One target goes through them in order.
For each it says what the secret is for, how to create it and with which permissions, asks for it without showing it, puts
it in place and checks that it works. Run again, it skips what is already there. Nothing is written to disk or to git. The
list stays short, and a new entry needs a reason.

**On bare metal, people unlock OpenBao,** and the key is split between them: any 3 of 5, or 2 of 3 in a small team. No one
person can do it alone. In the cloud, the key service does it.

### Recovering
1. **A workload cluster is lost:** create a new one and register it. Its secrets come back by themselves.
2. **The hub is lost:** running pods keep their values, and new ones that need a secret wait. Create a hub,
   unlock OpenBao, restore its backup, then let Argo CD do the rest. Unlock and restore come first, because the rest reads its secrets from there.
3. **Hub and clusters are lost:** the same, hub first. Values entered since the last backup are lost.

Backups are encrypted with the same key that unlocks OpenBao, so a backup without that key is useless. On bare metal the
key needs a second copy in another place.

## Later: encrypted values in git
A tenant could commit a value that only the platform can decrypt, with
[Sealed Secrets](https://github.com/bitnami-labs/sealed-secrets), and the hub would copy it into OpenBao. Then a new
secret goes through review like everything else, which gives production its second person, and nobody needs OpenBao's page.
Two things to settle in its own spec:
- Encrypted values stay in git history for good. Whoever gets the decryption key can read all of them, so a leaked key
  means changing every secret.
- If a value can come from git and from the page, one of them has to win.

## Done when
Someone who owns a tenant signs in and types a secret into OpenBao, without help. The example service reads it from memory
on a local cluster, another service and another tenant are refused the same path, a changed value reaches the pod without a
restart, and running pods survive OpenBao being stopped.
