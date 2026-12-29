# Notice when a running container misbehaves

Status: **the first version is built,** for local workload clusters, and off by default there. Not built: blocking, the hub's own
nodes, alerts, and the weekly cluster check.

## Using it
`TETRAGON=on make publish-platform` turns it on, and publishing without it turns it off. Reports are in Grafana's dashboard "Runtime
security": tenants see their own services, the platform team everyone's. Tetragon has no page or sign-in of its own.

| Report | When |
| --- | --- |
| `shell-or-package-manager` | One of those starts, also when a person opens a shell in the pod |
| `program-not-in-image` | A program runs from a folder that can be written to |
| `node-files-or-credentials` | The node's files, a Kubernetes token or `/etc/shadow` is read |
| `cloud-metadata` | It connects to the cloud's metadata address, also when the network then refuses it |

- **The rules** are in [tetragon.yaml](../../platform/hub/addons/tetragon.yaml) (the first two) and
  [rules.yaml](../../platform/tetragon/rules.yaml).
- **It runs only on nodes that run tenants,** as it only reports on their pods. It takes about 170 MB of memory there, measured on KIND.
  On a Mac with 10 GB for both clusters, running it on every node was too much.
- **Not every password is recognised.** What looks like one in a command is hidden before it is written down, but never put a
  secret in a command.

## Goal
If someone breaks into a running service, we find out within minutes, know what they ran, and can stop it.

## Where this fits

| Layer | Stops | Status |
| --- | --- | --- |
| Restricted pods, Argo CD limits per tenant | Privileged pods, reaching into another tenant | built |
| [Trusted images](image-trust.md), [Kyverno](kyverno.md) | Unknown images, unsafe settings | partly built, locally |
| [Network isolation](network-isolation.md) | Moving on to another tenant | built, locally |
| [Audit trail](audit.md) | Nothing; records who changed what in Kubernetes | built, locally |
| **Runtime security, this one** | Nothing yet; reports a trusted image that is broken into **while it runs** | built, locally |
| **Cluster setup check, this one** | A node or cluster set up unsafely | **missing** |

## Proposal: watch what runs
**[Tetragon](https://tetragon.io/)** on every node of every cluster, as a platform add-on.

| | Tetragon | [Falco](https://falco.org/) | [KubeArmor](https://kubearmor.io/) |
| --- | --- | --- | --- |
| Licence | Apache 2.0 | Apache 2.0 | Apache 2.0 |
| Watches programs, files and connections | yes | yes | yes |
| Can block, not only report | yes, in the kernel | no, needs another tool to react | yes |
| Rules for one namespace or pod label | yes | through conditions in each rule | yes |
| Ready-made alert rules | few, we write ours | **many** | some |

Falco is the better choice if we only ever want alerts. Tetragon fits better if we want to block later, with one tool.
It works without Cilium as the network.

**Start with four rules,** because too many alerts get ignored:
1. A shell or package manager starts in a tenant's container.
2. A program runs that was written after the container started.
3. A container reads the node's own files or credentials.
4. A container connects to the cloud's metadata address.

**Report first, block later.** A rule may block only after it has run for a month without a false alarm. Killing a healthy
service by mistake is its own outage.

## Proposal: check the cluster's setup
[kube-bench](https://github.com/aquasecurity/kube-bench) once a week, against the CIS benchmark, a public checklist for
safe Kubernetes. It matters most for RKE2 on bare metal, where nobody else looks after the control plane.

## Costs and risks
- **Tetragon can see every process on a node.** That is why other eBPF tooling
  was dropped. Here it is the purpose, so only the platform team may change its rules. Its image should be a copy we signed,
  which isn't built.
- **Command lines can contain passwords.** They are hidden before events leave the node.
- **Memory** is measured in the first PR, before it goes on anywhere by default.
- **On a laptop** all kind nodes share one kernel, so results there are less exact than on real nodes.
- **GKE Autopilot** [blocks such tools](https://docs.cloud.google.com/kubernetes-engine/docs/concepts/about-autopilot-privileged-workloads)
  unless they are on an approved list. We plan normal GKE clusters. Still to be tested there.

## Decided
- **Tetragon,** not Falco.
- **It is built before there are alerts.** Events show in Grafana first, and the rules get tuned before they can wake anyone.
- **The four rules above** to start with.
- **Events are kept for a day locally, and 30 days on real hubs.** A break-in is often noticed later than a day.
- **Tenants see the commands that were run,** in their own services only, with passwords hidden.
- **Report only at first.** A rule may block after a month without a false alarm.
- **Alerts go to the platform team.** Tenants see events from their own services in Grafana.
- **Off by default on laptops.** One command turns it on, and the cluster test then checks it. CI doesn't turn it on, so run that by
  hand after a change.

## First version
- **Tetragon on every node that runs tenants** in the workload clusters, off by default on a laptop, with the four rules, reporting only.
- **Events go the way logs do:** Tetragon writes them, the collector on the node adds the tenant and sends them. They wait on the
  node's disk while the hub is away. A tenant sees its own in Grafana, the platform team everyone's.
- **Not in it:** blocking, the hub's own nodes, and the weekly cluster check. Each comes after this has run for a while.

## Done when
In the cluster test, a shell started in the throwaway tenant's pod shows in Grafana with the tenant, pod and command, in
that tenant's workspace and the platform's only. Normal traffic to the example service shows nothing.
