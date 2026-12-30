# The first real cluster: three machines at Hetzner

Status: **questions answered.** Parked until somebody needs it. Nothing here is built, and nothing is tried at Hetzner.

## Goal
Someone copies this repository and runs their services on one cluster of three machines at [Hetzner](https://www.hetzner.com/cloud). What services
need runs on that cluster. The hub is a second cluster next to it, with one machine
([decision 20](../decisions/0020-a-hub-lives-with-its-provider.md)).

## What fits already
- **A hub apart from the clusters it looks after,** also on another provider ([decision 16](../decisions/0016-a-hub-serves-every-cloud.md)).
- **A new provider is data:** a row in the inventory, its regions, and a file in `platform/targets/`. A test holds that.
- **Clusters without a cloud's own services:** `rke2` is one already, with storage that speaks S3.

## What is missing
| | Today | Needed |
| --- | --- | --- |
| Storage | One copy, in memory, on the hub, for tests | On the cluster: three copies on Hetzner's disks, one per machine |
| Public address | Local ports | Hetzner's load balancer in front of our gateway |
| HTTPS | None | Certificates that renew themselves |
| Joining the hub | Copies an admin's login on one laptop | A login with only the rights the hub needs |
| Hub and cluster talk | The same laptop | Over Hetzner's private network |
| OpenBao | A root token that is written in this repository | No fixed token, as a real cluster can now reach it |
| The hub itself | Files that are only safe on a laptop | [A real hub](real-hub.md) |
| Images | In the laptop's own registry, signed by the laptop | In a registry the cluster can reach, such as GitHub's, and signed there |

## Proposal: the hub makes clusters, with Cluster API
Standard Kubernetes on plain machines, made, repaired and upgraded from a file in this repository.

**[Cluster API](https://cluster-api.sigs.k8s.io) does that, for every provider. Crossplane keeps doing what tenants claim, such as buckets.** That is
[decision 19](../decisions/0019-cluster-api-makes-clusters.md).

| | Cluster API | Crossplane |
| --- | --- | --- |
| Hetzner | [Active](https://github.com/syself/cluster-api-provider-hetzner), several releases a month | Only small hobby projects |
| Turns machines into a cluster, replaces a broken one, upgrades one at a time | Yes, that is what it is for | No, only makes the machines |
| Amazon's managed clusters | [Stable](https://github.com/kubernetes-sigs/cluster-api-provider-aws/blob/main/docs/book/src/topics/eks/index.md) | Yes |
| Google's managed clusters | [Experimental](https://github.com/kubernetes-sigs/cluster-api-provider-gcp/blob/main/docs/book/src/managed/index.md), off by default | Yes |

- **A cluster stays one row in the inventory.** Its Cluster API objects are made from it, and Argo CD applies them on the hub.
- **The laptop makes the hub.** The local hub makes the real one at Hetzner and hands everything over to it, itself included. After that the laptop isn't
  needed.
- **The hub and its cluster share one Hetzner project,** as a private network doesn't reach into another. By default the cluster also gets that project's
  token, which can delete everything in it, the hub included. So as little as possible may use it there, and backups go in a project of their own.
- **A machine image per Kubernetes version.** For production the Hetzner part [asks for one of our own](https://github.com/syself/cluster-api-provider-hetzner/blob/main/docs/caph/02-topics/03-node-image.md),
  with Kubernetes already on it.

**Tried on the laptop** (30 December 2026, Cluster API 1.15.1), with containers as machines and our own Cilium settings:

| | Took |
| --- | --- |
| Three machines ready | 2 min 24 s |
| One switched off: noticed, removed and replaced by itself | 3 min 8 s |
| All three upgraded from Kubernetes 1.35 to 1.36, one at a time | 3 min 44 s |
| Deleted | 13 s |

Asked every second, the control plane didn't answer 3 times out of 178 during the repair, and once out of 209 during the upgrade. Whether the service on it missed requests
wasn't measured. Cluster API itself took about 200 MiB. Nothing of this says how Hetzner behaves, and it isn't connected to our hub yet.

## Proposal: nothing private on the internet
The hub reaches the cluster's control plane, and the cluster reaches OpenBao and telemetry on the hub, all over Hetzner's private network. Hetzner doesn't
encrypt it, so OpenBao and telemetry need TLS. The only public address is the load balancer in front of tenants' services.

**To prove at Hetzner first.** Its part of Cluster API gives every cluster a network of its own, and its control plane a public load balancer. In its code
the public side can be turned off. The hub's machine then also has to join the cluster's network, which Hetzner allows, but nothing does it for us.

**If the hub's machine fails,** services keep running. Deploys, and restarts of services with secrets, wait until it is back. OpenBao's backups go to object
storage from the start, and its key somewhere else ([recovery](disaster-recovery.md)).

## Not chosen
- **The hub on a laptop:** no extra cost, but a service with secrets can't restart while the laptop is closed.
- **The hub on the same three machines:** fewer clusters, but if they fail, so does everything needed to repair them.
- **OpenBao and telemetry on the cluster too:** no link back to the hub, but a second way to run both.

## Size
Locally, a workload cluster uses 2.7 GiB and the hub 4.4 GiB. Three copies of storage, and room for one machine to fail, come on top: 8 GB each is a
sensible start. Not measured at Hetzner.

## Decided
- **Storage, the gateway, certificates and the policies run on the cluster.** Secrets and telemetry stay on the hub, one of each to look after.
- **Buckets are copied to Hetzner's own object storage every day.** Three copies on one cluster don't survive losing the cluster.
- **Your own domain,** pointed at the load balancer by hand once, with free certificates that renew themselves.
- **No control plane has a public address.**
- **People reach the hub through an SSH tunnel to its machine,** which lets in only the owner's address, and only with a key. A VPN can take its place, such as the
  [private network for people](private-network.md).
- **Hetzner's network isn't trusted.** It keeps strangers out, but doesn't check who is calling. So everything that crosses it is encrypted and signs in, and inside
  the cluster our network rules and Cilium's encryption do the same as anywhere else.

## Done when
- **On the laptop:** the hub makes a cluster with Cluster API, and it passes the cluster and tenant tests.
- **At Hetzner:** the example service answers over HTTPS on its own domain and uses its bucket. One machine can be switched off without an outage. With
  the hub off, services keep running.
