# Spec: secrets

Status: **partly built**, on the local clusters: OpenBao, and a driver that puts values
straight into a pod's memory instead of the operator proposed below. Not yet: the claim, the
restart, and everything a real hub needs (unlocking, TLS, backups, sign-in).

## Goal
A tenant can give its service a password or key without it ever being in git, the same way on every cluster.

## Today
A secret found in a tenant's repository is refused, and there is no other way to supply one. The chart can already read
Kubernetes Secrets (`secretEnv`, `envFrom`). There is a [draft claim](../../tenant/crds/secret/).

## Proposal
1. **[OpenBao](https://openbao.org/) on the hub** holds the values: an open source fork of Vault. Each tenant has its own
   path, `<org>--<repo>/`.
2. **A `Secret` claim in git names the keys,** never the values.
3. **[External Secrets Operator](https://external-secrets.io/) on each workload cluster** copies the values into a normal
   Kubernetes Secret in the tenant's namespace. A namespace can read only its own tenant's path.
4. The service restarts when a value changes.

Pods use the copy, so they keep running when the hub is down. New and changed values wait until it is back.

## Why OpenBao, and the simpler option

| | OpenBao | Each cloud's own store |
| --- | --- | --- |
| To run | One more important service: unlocking, backups, upgrades | Nothing |
| RKE2 on bare metal | Works | Has none |
| Locally | The real thing | Needs a stand-in |
| Tenants | One place, one way in | A different one per cloud |

The operator reads both, so changing this later doesn't change the claim.

**Kept simple:** one OpenBao per hub, its built-in storage, unlocked automatically by the cloud's key service, and only
stored values: no generated database passwords or certificates. Locally it runs in development mode.

## Decided
- **OpenBao for every cluster,** central, on the management cluster. With two hubs that is one for production and one for
  everything else, so a mistake in one can't expose the other. The cloud stores would be simpler with only GKE and EKS,
  but bare metal needs one anyway.
- **Sign-in** is shared with the other tools. OpenBao can't use GitHub directly.

- **The tenant types in its values,** on OpenBao's own page. Not the platform team, and not in git.
- **A backup every day,** and how often is a setting. In a disaster, up to a day of new values can be lost, so production
  may want it more often. Recovery drills test it.

## Later: encrypted values in git
A tenant could commit a value that only the platform can decrypt, with
[Sealed Secrets](https://github.com/bitnami-labs/sealed-secrets), and
[PushSecret](https://external-secrets.io/latest/api/pushsecret/) would copy it into OpenBao. Then a new secret goes through
review like everything else, and nobody needs OpenBao's page. Two things to settle in its own spec:
- Encrypted values stay in git history for good. Whoever gets the decryption key can read all of them, so a leaked key
  means changing every secret.
- If a value can come from git and from the page, one of them has to win.

## Done when
The example service reads a secret typed into OpenBao on a local cluster, a second tenant is refused the same path, a
changed value reaches the pod, and running pods survive OpenBao being stopped.
