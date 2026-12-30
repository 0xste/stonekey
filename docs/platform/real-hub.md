# A real hub

Status: **questions answered.** Nothing here is built.

## Goal
Publish the platform's files for a hub that isn't on a laptop, with nothing in them that is only safe there.

## Today
The files published for a hub are the local ones. A real hub would get:

| Part | What it would get | What it needs |
| --- | --- | --- |
| OpenBao | A root token that is written in this repository | A sign-in with no fixed token, and the unlock key kept outside |
| Sign-in (Dex) | Made-up people with a known password | GitHub only |
| Argo CD, Grafana, traffic map | `localhost` addresses, plain HTTP, a client secret from this repository | Their own address, HTTPS and secrets |
| Crossplane | The storage emulators | Its own identity in each cloud |
| Storage emulators | Installed | Not installed |
| Telemetry | A pod's own disk | Object storage |
| Which images may run | On a laptop, also what that laptop signed | Only what our workflow built |

So `publish-platform.sh` refuses to commit anything for a hub that isn't local.

## Proposal
1. **One set of files, two sets of values.** What differs moves into values: the local ones stay in `local/`, a real hub's come from its row
   in the inventory. A real hub never reads `local/`.
2. **Addresses come from one name.** The hub's row gets a `domain`, and the tools are `argocd.<domain>`, `grafana.<domain>`,
   `secrets.<domain>` and `sign-in.<domain>`.
3. **A test holds it:** for every real hub in the inventory, the published files contain nothing local. It extends the one that checks
   [tenants' files](../architecture.md) today.
4. **The refusal goes** when that test passes for every part in the table.

All of it can be built and checked here. Running it needs a real cluster.

## Decided
- **Nothing is reachable from the internet, only over a VPN,** with GitHub sign-in behind it. How: [private network](private-network.md).
- **A hub gets into other clouds with its own identity,** which each cloud is told to trust. No stored keys. A hub rebuilt elsewhere has a new
  identity, so trusting it is one step of the rebuild.
- **OpenBao's backups also go to a second cloud,** from the start. The unlock key is kept apart from them, outside the hub's cloud.
- **Nobody can do everything in OpenBao, day to day.** The first token is revoked after setup, and a new one is made only in an emergency.
- **A production cluster can't leave telemetry out,** as its audit log would be lost too.

## Done when
Publishing for `hub-production` gives files with nothing local in them, checked by a test, and the local hub still passes the cluster and
tenant tests with the same files.
