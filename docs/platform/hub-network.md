# Spec: network rules on the hub

Status: **agreed.** Nothing here is built.

## Goal
On the hub, nothing can connect to anything that isn't listed. Whoever breaks into one program there, such as Grafana, gets no further over the network.

## Today
Every program on the hub can reach every other, and the internet. Each asks for a sign-in or a key, so nothing is simply open, but the network doesn't help. Tenants' clusters
[have such rules](network-isolation.md). The hub, which controls all of them, doesn't.

Tenants sign in to three tools there: Grafana, Argo CD and OpenBao. Those are the likeliest ways in.

## Proposal
**Everything closed in every namespace on the hub, in and out, with a short list of what each needs.** Plain Kubernetes `NetworkPolicy`: the local hub's network enforces it already,
so there is nothing to install.

| Program | Who may connect to it | What it may connect to |
| --- | --- | --- |
| **OpenBao** | Crossplane, the clusters' secrets drivers, people's sign-in | Dex, its backup's bucket |
| **Grafana** | People's sign-in | Dex, and the telemetry stores |
| **Telemetry stores** | Grafana and the collectors | Their own storage |
| **Collectors** | The clusters' collectors | The stores, and the numbers they read from Argo CD, Crossplane, cert-manager and OpenBao |
| **Argo CD** | People's sign-in, the collectors | Dex, the git server, the clusters' control planes, places it fetches charts from |
| **Crossplane** | The hub's control plane, the collectors | The clouds, OpenBao, the clusters' control planes |
| **Cluster API** | The hub's control plane | The clouds or the local machines, the clusters' control planes |
| **Dex** | The three tools, people's sign-in | GitHub |
| **Git server** | Argo CD | Nothing |

The hub's own control plane and DNS are open only to those that use them. Grafana's pod is one of
them today: a helper in it makes the tenants' workspaces and reads who they are from Kubernetes. Rules count for a whole pod, so that helper moves to a pod of its own, and Grafana's is closed.

- **The internet is open to four:** Dex, Argo CD, Crossplane and Cluster API. Only over HTTPS, and never to private addresses or the clouds' metadata address, except those listed.
- **Plain rules know addresses, not names.** So "GitHub only" is really "any public address over HTTPS". Rules by name need Cilium on the hub, a later step.
- **A new namespace is closed too.** A test fails when a part of the hub comes without its list, so it can't be forgotten.

## The risk
**A wrong rule can cut Argo CD off, and then it can't put it right.** So:
1. One program at a time, the least dangerous first. The tests run on the local hub after each.
2. Argo CD, the control plane and DNS come last.
3. One command, run from the laptop, removes all rules on a hub. The runbook has it, and a test uses it.

## In steps
1. **OpenBao and telemetry,** with Grafana's helper in its own pod. This closes the way from Grafana to the secrets.
2. **Dex, the git server, cert-manager, Crossplane and Cluster API.**
3. **Argo CD,** then the test for forgotten namespaces.
4. **Later: names instead of addresses,** with Cilium on the hub too.

## Tests
On the local hub, from a pod that looks like Grafana: it reaches the stores and Dex, but not OpenBao, Argo CD, the control plane, the git server or the internet. The same from the place of each other program that
people sign in to. Then the cluster and tenant tests and the hub drill, as a hub built from nothing has to come up with the rules in place.

## To find out
- Whether the control plane's calls to Crossplane's, Cluster API's and cert-manager's checks count as coming from outside. That differs between clouds.
- Whether each cloud's network enforces these rules for the hub. EKS and RKE2 have to be checked when they are used.

## Decided
- **Plain rules now, Cilium on the hub later.** Cilium would mean building the hub anew, and takes more of a laptop that is full.
- **The way out is closed too,** not only the way in. It is more to list, but it stops stolen secrets from leaving.
- **OpenBao and telemetry first, Argo CD last.**
- **A new program on the hub lists its connections** before it can be merged.

## Done when
The tests above pass on a hub built from nothing, and nothing on the hub is open that isn't on the list.
