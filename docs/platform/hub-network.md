# Spec: network rules on the hub

Status: **agreed.** Built, and runs on the local hub: steps 1 to 3. `kube-system` and `local-path-storage`, which are Kubernetes' own, have no rules. A hub built from nothing with these rules hasn't been tried.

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
| **OpenBao** | Crossplane's part for OpenBao, the clusters' secrets drivers, its backup, the collectors | Dex, and the hub's control plane, which says whether the backup's token is real |
| **OpenBao's backup** | Nobody | OpenBao, its bucket |
| **Grafana** | Its helper | Dex, and the telemetry stores |
| **Grafana's helper** | Nobody | Grafana, and the hub's control plane, which knows the tenants |
| **Telemetry stores** | Grafana and the collectors | Nothing. On a real hub, their own storage |
| **Collectors** | The clusters' collectors | The stores, the numbers they read from Argo CD, Crossplane, cert-manager and OpenBao, and the hub's control plane, to find Crossplane's |
| **Argo CD's page** | People's sign-in, the collectors | Dex, the control planes of the hub and the clusters, for what it shows |
| **What deploys in Argo CD** | The collectors | The control planes of the hub and the clusters |
| **What reads git in Argo CD** | The rest of Argo CD, the collectors | The git server, GitHub and the places charts come from. No control plane, as it runs what is in the charts |
| **Crossplane** | The hub's control plane, the collectors | The clouds, OpenBao, the clusters' control planes |
| **Cluster API** | The hub's control plane | The clusters' control planes. Its operator: GitHub, for the parts it installs. A cloud's part will need the cloud |
| **cert-manager** | The hub's control plane, the collectors | The hub's control plane |
| **Dex** | The three tools, the clusters' traffic maps, people's sign-in | GitHub |
| **Git server** | Argo CD | Nothing |

The hub's own control plane and DNS are open only to those that use them. Rules count for a whole pod, so Grafana's helper, which makes the tenants' workspaces, has a pod of its own.

People reach Grafana and OpenBao with a port-forward. On KIND that starts inside the pod, so it needs no rule. A real hub's way in will need one.

The rules are in a `network.yaml` next to each program: `platform/telemetry/`, `platform/hub/argocd/`, `platform/hub/crossplane/core/`, `platform/cluster-api/` (cert-manager's too), `local/machines/` and `openbao/`, `dex/` and `git-server/` in `local/emulators/`.
Argo CD's chart has rules of its own, which are off: they let everyone in to the page, and rules can only add up.
Crossplane's plugins each have their own list. A new one reaches only the control plane until it gets one, and a test fails.

- **The internet is open to four:** Dex, Argo CD, Crossplane and Cluster API. Only over HTTPS, and never to private addresses or the clouds' metadata address, except those listed.
- **Plain rules know addresses, not names.** So "GitHub only" is really "any public address over HTTPS". The same goes for the places charts and images come from: GitHub's pages, Docker Hub and the vendors' own sites have no fixed addresses. Rules by name need Cilium on the hub, a later step.
- **Control planes are open on ports 6443 and 7443 only.** A cloud whose control plane answers on 443 at a private address needs a rule first, or Argo CD and Crossplane can't reach its clusters.
- **A new namespace is closed too.** A test fails when a part of the hub comes without its list, and another asks the hub itself for namespaces with a program and no rule, so it can't be forgotten.

## The risk
**A wrong rule can cut Argo CD off, and then it can't put it right.** So:
1. One program at a time, the least dangerous first. The tests run on the local hub after each.
2. Argo CD, the control plane and DNS come last.
3. One command, run from the laptop, removes all rules on a hub: `make open-network HUB=<hub>`. It stops Argo CD's deploys first, or they would be back at once.
   It works on local hubs so far.
4. The rule that closes Argo CD's namespace comes after its list, and goes before it, so a deploy or a step back can't leave it closed without one.

## In steps
1. **OpenBao and telemetry,** with Grafana's helper in its own pod. This closes the way from Grafana to the secrets.
2. **Dex, the git server, cert-manager, Crossplane and Cluster API.**
3. **Argo CD,** then the test for forgotten namespaces. A hub from before this step keeps the chart's five rules until somebody deletes them, as Argo CD never deletes its own parts:
   `kubectl --context <hub> -n argocd delete networkpolicy -l app.kubernetes.io/part-of=argocd`.
4. **Later: names instead of addresses,** with Cilium on the hub too.

## Tests
On the local hub, from a pod that looks like Grafana: it reaches the stores and Dex, but not OpenBao, Argo CD, the control plane, the git server or the internet. The same from the place of each other program that
people sign in to. Then the cluster and tenant tests and the hub drill, as a hub built from nothing has to come up with the rules in place.

## To find out
- Which addresses the clusters come from on a real hub. The rules let in any private address that isn't a pod's, which is right for KIND.
- Whether the control plane's calls to Crossplane's, Cluster API's and cert-manager's checks count as coming from outside. That differs between clouds.
- Whether each cloud's network enforces these rules for the hub. EKS and RKE2 have to be checked when they are used.

## Decided
- **Plain rules now, Cilium on the hub later.** Cilium would mean building the hub anew, and takes more of a laptop that is full.
- **The way out is closed too,** not only the way in. It is more to list, but it stops stolen secrets from leaving.
- **OpenBao and telemetry first, Argo CD last.**
- **A new program on the hub lists its connections** before it can be merged.

## Done when
The tests above pass on a hub built from nothing, and nothing on the hub is open that isn't on the list.
