# A private network for hubs, clusters and people

Status: **an enterprise extra, not planned for now** ([decision 17](../decisions/0017-only-tenants-are-public.md)). The questions are answered, but nothing here
is built or tried. The laptop setup doesn't need it, a real hub does.

## Goal
Nothing we run for ourselves can be reached from the internet: no cluster's control plane, no hub, no Argo CD, Grafana or OpenBao. Only
tenants' own web addresses are public. It works the same between clouds, as [a hub serves all of them](../decisions/0016-a-hub-serves-every-cloud.md).

## What has to connect
| From | To | For |
| --- | --- | --- |
| Hub | Each cluster's control plane | Argo CD and Crossplane |
| Each cluster | Its hub: OpenBao and telemetry | Secrets, logs, metrics and traces |
| People | Argo CD, Grafana, OpenBao, the traffic map, sign-in | Daily work |

## Proposal
**One encrypted network, built on [WireGuard](https://www.wireguard.com/), that hubs, clouds and people join, with the hub in the middle.**
1. **Two small gateways in each environment's network,** in different zones. They join the private network and pass traffic on to that
   environment's control planes, on their private addresses. A new cluster needs nothing installed before the hub can reach it.
2. **Closed unless listed.** Only the rows above are open, each to one port. Two clusters can't reach each other, and neither can two
   environments.
3. **Being on the network gives no rights.** Every connection still signs in: a cluster identity for hubs, GitHub for people, a token for
   secrets. Losing one layer doesn't open the other.
4. **People** install its app and sign in with GitHub. Access follows their GitHub teams.

## Not chosen
| | Why not |
| --- | --- |
| **The cloud's private link** | Works inside one cloud. Between clouds it needs a VPN as well, so that would be two things |
| **VPNs between clouds** | A pair for every two clouds, different on each, and nothing for people |
| **[GKE's DNS address](https://cloud.google.com/blog/products/containers-kubernetes/new-dns-based-endpoint-for-the-gke-control-plane/)** | No VPN needed, but it is guarded by identity alone, and it is Google only |
| **[Argo CD's agent](https://argocd-agent.readthedocs.io/stable/features/),** where clusters call the hub | Still in active development, and it only covers Argo CD, not Crossplane or OpenBao |

## Decided
- **[NetBird](https://github.com/netbirdio/netbird),** which is open source, so it can be tested here. The service that coordinates Tailscale isn't.
- **Hosted by them to start,** as it must not depend on our hubs. Running more than one copy ourselves
  [needs a paid licence](https://docs.netbird.io/selfhosted/enterprise).
- **Tenants' developers join it,** and reach only the tools' pages.
- **The hub tells GitHub if a deploy is healthy.** Today the deploy job asks the hub, which it then can't reach any more.

## Consequences
- Everyone who opens Argo CD, Grafana or OpenBao needs the app, tenants' developers too.
- The network's own sign-in has to be public, and can't depend on a hub, or nobody could get in to repair one.
- It becomes something we can't work without. If it is down, services keep running, but there are no deploys or new secret values, as when a hub
  is down.

## Done when
On local clusters, with the control plane's address closed to everything but the gateway: a deploy, a secret and telemetry all work, a person
off the network can't open Argo CD, and one cluster can't reach another.
