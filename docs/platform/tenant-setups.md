# What a tenant's setup may contain

A tenant's setup is its namespace, rights, owners, quota, network rules and image check: `_tenant.yaml` and what is next to it, on the hub and on each cluster
([layout](github-delivery.md)). The renderer makes it, and the bot delivers it. The hub and the clusters check it again.

| Layer | What it does | Where |
| --- | --- | --- |
| The delivery job | Makes the files again, and refuses any that differ | [GitHub delivery](github-delivery.md) |
| Argo CD's project `tenant-setups` | Only the kinds in a setup, only from the GitOps repository | `platform/bootstrap/root-apps.yaml` |
| The identity `argocd:tenant-setups` | Argo CD makes setups with it, and not as admin. It has rights to those kinds and no others | `tenant-setups.yaml` in `platform/hub/` and `platform/workload/` |
| Admission rules, part of Kubernetes | Everything is in a tenant's own namespace and name, and says only what is listed below | `policies/tenant-setups.yaml` in the same two folders |

The account behind the identity doesn't exist, so nobody can sign in as it. Argo CD's page can't act as it either, so the page shows that a setup's objects on the hub exist and
are healthy, but doesn't open them. Use `kubectl`.

## What each part may say

| Part | Allowed |
| --- | --- |
| Argo CD's projects | From the repositories setups come from, to the tenant's own namespace, as its own identity, and only kinds for tenants. Owners look, deploy again and restart |
| Role and binding `deployer` | The tenant's kinds, for its own identity |
| Access to secrets | Owners write their own and see the names, for an hour after signing in |
| Cloud role | For the tenant's own pods, under its own name, with no rights yet: claims add those |
| Network rules | The gateway, DNS, other tenants by name, public addresses and names by port, and the cluster's storage |
| Image check | Every image of every pod, signed by what the platform's own check trusts. Where unsigned images are refused, they stay refused |

Crossplane adds settings to its objects by itself. Those may stay as they are, and a setup can't change them.

## A new kind or setting in a setup
Add it to the rules, and a kind also to the project and the identity's rights. Publish that first, then change the template. `platform/render/tests/setups.bats` compares
the four, and tries everything the example service renders on every kind of cluster.

## What isn't checked
- **Who a tenant's owners are.** The bot is trusted on that: the cluster can't read `CODEOWNERS`. To be looked at again before the first real tenant.
- **Which repository a tenant's images are built from.** A renamed repository keeps its first namespace, so its name doesn't say. The bot is trusted on this too.
- **Whether unsigned images are refused on a new cluster.** That depends on the environment, which a cluster doesn't know.
- **How large the quota is,** only that there is one for all pods.
- **That a part is missing.** A setup without its quota is accepted, and Argo CD removes what leaves git.

## When a setup is refused
Its application, `<hub or cluster>--<org>--<repo>`, doesn't sync, and shows the rule's message. What was there stays as it was, and other tenants aren't held up.
