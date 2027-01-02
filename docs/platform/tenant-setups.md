# What a tenant's setup may contain

A tenant's setup is its namespace, rights, owners, quota, network rules and image check: `_tenant.yaml` and what is next to it, on the hub and on each cluster
([layout](github-delivery.md)). The renderer makes it, and the bot delivers it. The hub and the clusters check it again.

| Layer | What it does | Where |
| --- | --- | --- |
| The delivery job | Makes the files again, and refuses any that differ | [GitHub delivery](github-delivery.md) |
| Argo CD's project `tenant-setups` | Only the kinds in a setup, only from the GitOps repository | `platform/bootstrap/root-apps.yaml` |
| The identity `argocd:tenant-setups` | Argo CD makes setups with it, and not as admin. It has rights to those kinds and no others | `tenant-setups.yaml` in `platform/hub/` and `platform/workload/` |
| Admission rules, part of Kubernetes | Everything is in a tenant's own namespace and name | `policies/tenant-setups.yaml` in the same two folders |

The account behind the identity doesn't exist, so nobody can sign in as it. Argo CD's page can't act as it either, so the page shows that a setup's objects on the hub exist and
are healthy, but doesn't open them. Use `kubectl`.

## A new kind in a setup
Add it to the project, to the identity's rights and to the rules, and publish that first. Then change the template. `platform/render/tests/setups.bats` compares
the four, and tries everything the example service renders on every kind of cluster.

## What isn't checked
- **Who a tenant's owners are.** The bot is trusted on that: the cluster can't read `CODEOWNERS`. To be looked at again before the first real tenant.
- **That a part is missing.** A setup without its quota is accepted, and Argo CD removes what leaves git.

## When a setup is refused
Its application, `<hub or cluster>--<org>--<repo>`, doesn't sync, and shows the rule's message. What was there stays as it was, and other tenants aren't held up.
